import Foundation
import SQLite3
import Darwin

struct DailyQuota: Equatable {
    struct Rise: Equatable {
        let previous: WeeklyPoint
        let current: WeeklyPoint
        let restored: Bool

        init?(previous: WeeklyPoint, current: WeeklyPoint) {
            guard current.time > previous.time, current.time - previous.time < 86400,
                  current.left > previous.left, !current.continues(previous) else { return nil }
            self.previous = previous
            self.current = current
            // Regular expiry and small fluctuations in the same cycle are not early refills.
            restored = current.left == 100 && previous.reset - current.time > 60
        }
    }

    let first: WeeklyPoint
    let last: WeeklyPoint
    let minimum: Int
    let maximum: Int
    let rise: Rise?
    // The chart shows only one rise, but two announcements can fall on the same day.
    private(set) var recoveries: [Rise] = []

    // Different desktop sessions can record the same window. Only compare
    // adjacent observations in time, never the order in which files were read.
    init?(samples: [WeeklyPoint], previous: WeeklyPoint?) {
        let points = samples.sorted {
            if $0.time != $1.time { return $0.time < $1.time }
            if $0.reset != $1.reset { return $0.reset < $1.reset }
            return $0.left > $1.left
        }
        guard let first = points.first, let last = points.last else { return nil }
        self.first = first
        self.last = last
        var low = last.left, high = last.left
        var prior = previous
        var change: Rise?
        for point in points {
            low = min(low, point.left)
            high = max(high, point.left)
            defer { prior = point }
            guard let prior, let rise = Rise(previous: prior, current: point) else { continue }
            if rise.restored { recoveries.append(rise) }
            if rise.restored || change?.restored != true { change = rise }
        }
        minimum = low
        maximum = high
        rise = change
    }
}

struct UsageDay: Equatable {
    let date: Date
    let tokens: Int64?
    var cost = CostTotal()
    var quota: DailyQuota?

    var label: String {
        let d = Calendar.autoupdatingCurrent.dateComponents([.month, .day], from: date)
        return String(format: "%02d/%02d", d.month!, d.day!)
    }
}

struct UsageTrend: Equatable {
    let days: [UsageDay]
    let partial: Bool
    let quotaRecovery: Date?
    var precedingQuota: DailyQuota? = nil
    private var recoveryPoints: [DailyQuota.Rise] { days.flatMap { $0.quota?.recoveries ?? [] } }
    var weeklyRecoveries: [Date] { recoveryPoints.map { Date(timeIntervalSince1970: $0.current.time) } }

    // Only statistics need the observation just before the first visible day.
    // Keep the chart, token totals and announcement matching on their original range.
    var statisticalRecoveries: [DailyQuota.Rise] {
        guard let prefix = precedingQuota else { return recoveryPoints }
        var points = prefix.recoveries
        if let first = days.first?.quota?.first,
           let rise = DailyQuota.Rise(previous: prefix.last, current: first), rise.restored {
            points.append(rise)
        }
        return points + recoveryPoints
    }

    var total: Int64 { days.compactMap(\.tokens).reduce(0, +) }
    var spend: EstimatedSpend {
        let month = days.reduce(into: CostTotal()) { $0.merge($1.cost) }
        return EstimatedSpend(today: days.last?.cost ?? CostTotal(), month: month,
                              snapshot: nil, partial: partial)
    }
    static func short(_ count: Int64) -> String {
        for (scale, unit) in [(1_000_000_000, "B"), (1_000_000, "M"), (1_000, "K")] where count >= scale {
            let value = Double(count) / Double(scale)
            return String(format: value < 100 ? "%.1f" : "%.0f", value) + unit
        }
        return String(count)
    }
}

private struct TurnContext: Decodable {
    struct Context: Decodable { let model: String?; let service_tier: String? }
    let type: String
    let payload: Context
}

struct TokenEvent: Decodable {
    struct Usage: Decodable {
        let total_tokens: Int64
        let input_tokens, cached_input_tokens, output_tokens: Int64?
    }
    struct Info: Decodable {
        let total_token_usage: Usage
        let last_token_usage: Usage?
    }
    struct Payload: Decodable {
        let type: String
        let info: Info?
    }
    let type: String
    let timestamp: String
    let payload: Payload

    var recorded: Date? {
        guard type == "event_msg", payload.type == "token_count" else { return nil }
        return (try? Date(timestamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(timestamp, strategy: .iso8601))
    }

    // A fork can start with an inherited total. Keep this rule shared by
    // the real-time cost reader and the durable daily rollup.
    func increment(previous: inout Int64?) -> Int64? {
        guard let info = payload.info, info.total_token_usage.total_tokens >= 0 else { return nil }
        let total = info.total_token_usage.total_tokens
        let last = info.last_token_usage?.total_tokens
        let change = previous.map { total >= $0 ? total - $0 : (last ?? 0) } ?? (last ?? 0)
        previous = total
        let delta = min(change, last ?? change)
        return delta > 0 && delta < 1_000_000_000 ? delta : nil
    }
}

// The first scan is on demand. Keep only metadata, numeric samples and
// daily sums between reads, never raw lines. Keep this work off the main actor.
actor UsageHistory {
    private struct Cursor {
        let inode: UInt64
        var size: Int64 = 0
        var modified: Date = .distantPast
        var offset: Int64 = 0
        var lastTotal: Int64?
        var model: String?
        var sums: [Date: Int64] = [:]
        var costs: [Date: CostTotal] = [:]
        var weekly: [Int: WeeklyPoint] = [:]
        var dailySamples: [Date: [WeeklyPoint]] = [:]
        var recoverySamples: [QuotaSnapshot] = []
    }
    struct Log {
        let id: String
        let path: String
        let created: Date
        let mainSession: Bool
        let updated: Int64
    }
    private var cache: [String: Cursor] = [:]
    private var calendar = Calendar.current
    private let decoder = JSONDecoder()
    private let home: URL
    private let costCache: CostCache?
    private lazy var pricing = ModelPricing(catalog: costCache?.catalog)

    init(home: URL, costCache: CostCache? = nil) {
        self.home = home
        self.costCache = costCache
    }

    func spend(at now: Date, codexBarRunning: Bool) throws -> EstimatedSpend {
        let cached = costCache?.read(home: home, at: now, pricing: pricing)
        if codexBarRunning, let current = cached?.current(at: now) { return current }
        let local = try read(at: now)
        return cached?.supplement(local) ?? local.spend
    }

    func logs(since start: Date) throws -> [Log] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let file = home.appendingPathComponent("state_5.sqlite")
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw ReadFailure.missing }
        sqlite3_busy_timeout(db, 350)
        let sql = """
            SELECT id, rollout_path, created_at, source = 'vscode' AND attached_thread_parent_id IS NULL, updated_at
            FROM threads
            WHERE originator = 'Codex Desktop' AND updated_at >= ?1 AND tokens_used > 0
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw ReadFailure.schema }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(start.timeIntervalSince1970))
        var result: [Log] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                guard let id = sqlite3_column_text(stmt, 0), let path = sqlite3_column_text(stmt, 1) else { continue }
                result.append(Log(id: String(cString: id), path: String(cString: path),
                                  created: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                                  mainSession: sqlite3_column_int(stmt, 3) == 1,
                                  updated: sqlite3_column_int64(stmt, 4)))
            case SQLITE_DONE: return result
            default: throw ReadFailure.locked
            }
        }
    }

    func read(at now: Date, saved: SavedHistory? = nil) throws -> UsageTrend {
        if calendar.timeZone != Calendar.current.timeZone {
            calendar = .current
            cache.removeAll()
        }
        let today = calendar.startOfDay(for: now)
        let dates = (-29...0).map { calendar.date(byAdding: .day, value: $0, to: today)! }
        let start = dates[0]
        let roots = ["sessions", "archived_sessions"].map {
            home.appendingPathComponent($0).resolvingSymlinksInPath().path + "/"
        }
        var sums: [Date: Int64] = [:]
        var costs: [Date: CostTotal] = [:]
        var samples: [Date: [WeeklyPoint]] = [:]
        var next: [String: Cursor] = [:]
        var partial = saved?.partial ?? false
        for log in try logs(since: start) {
            let url = URL(fileURLWithPath: log.path).resolvingSymlinksInPath()
            guard roots.contains(where: { url.path.hasPrefix($0) }),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  SessionReader.matchesRollout(url, thread: log.id),
                  let inode = attrs[.systemFileNumber] as? UInt64,
                  let size = attrs[.size] as? Int64,
                  let modified = attrs[.modificationDate] as? Date else {
                if saved?.contains(log.id) != true { partial = true }
                continue
            }
            var cursor = cache[log.id] ?? Cursor(inode: inode)
            if cursor.inode != inode || size < cursor.size || (size == cursor.size && modified != cursor.modified) {
                cursor = Cursor(inode: inode)
            }
            if size > cursor.size {
                guard scan(url, before: size, since: max(start, log.created), now: now,
                           mainSession: log.mainSession, cursor: &cursor) else {
                    partial = true
                    continue
                }
                cursor.size = size
                cursor.modified = modified
            }
            cursor.sums = cursor.sums.filter { $0.key >= start }
            cursor.costs = cursor.costs.filter { $0.key >= start }
            cursor.weekly = cursor.weekly.filter { $0.value.time >= now.timeIntervalSince1970 - PaceProfile.horizon }
            cursor.dailySamples = cursor.dailySamples.filter { $0.key >= start }
            cursor.recoverySamples.removeAll { now.timeIntervalSince($0.recorded) >= 48 * 3600 }
            next[log.id] = cursor
            for (date, value) in cursor.sums { sums[date, default: 0] += value }
            for (date, value) in cursor.costs { costs[date, default: CostTotal()].merge(value) }
            for (date, points) in cursor.dailySamples {
                samples[date, default: []].append(contentsOf: points)
            }
        }
        cache = next
        saved?.merge(excluding: Set(next.keys), sums: &sums, samples: &samples)
        var previous: WeeklyPoint?
        return UsageTrend(days: dates.map { date in
            let points = samples[date, default: []].filter { $0.time <= now.timeIntervalSince1970 }
            let quota = DailyQuota(samples: points, previous: previous)
            previous = quota?.last
            return UsageDay(date: date, tokens: sums[date], cost: costs[date] ?? CostTotal(), quota: quota)
        }, partial: partial, quotaRecovery: latestRecovery(at: now),
           precedingQuota: saved?.precedingQuota)
    }

    // A recovery in the last day may need a baseline up to one day earlier.
    // Merge sessions by event time before comparing snapshots. The minute
    // samples used for pacing can miss a brief 100% reading.
    private func latestRecovery(at now: Date) -> Date? {
        let samples = cache.values.flatMap(\.recoverySamples)
            .filter { $0.recorded <= now }.sorted { $0.recorded < $1.recorded }
        var previous = [Int: QuotaSnapshot]()
        var latest: Date?
        for sample in samples {
            // Some records contain only the short window or only the weekly one.
            for window in sample.windows {
                let old = previous.updateValue(sample, forKey: window.minutes)
                guard window.remaining == 100, now.timeIntervalSince(sample.recorded) < 24 * 3600 else { continue }
                let next = QuotaSnapshot(recorded: sample.recorded, windows: [window])
                if let date = ResetForecast.recovery(from: old, to: next) { latest = date }
            }
        }
        return latest
    }

    // Reuse the existing incremental scan; never reopen logs on a UI tick.
    func estimate(for point: WeeklyPoint) -> WeeklyEstimate? {
        var minutes = [Int: WeeklyPoint]()
        for cursor in cache.values {
            minutes.merge(cursor.weekly) { $0.time > $1.time ? $0 : $1 }
        }
        let samples = minutes.values.sorted { $0.time < $1.time }
        return PaceProfile(history: samples, point: point)?.prediction()
    }

    private func scan(_ url: URL, before size: Int64, since start: Date, now: Date,
                      mainSession: Bool, cursor: inout Cursor) -> Bool {
        guard let file = fopen(url.path, "rb") else { return false }
        defer { fclose(file) }
        guard fseeko(file, cursor.offset, SEEK_SET) == 0 else { return false }
        let capacity: Int32 = 32768
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: Int(capacity))
        defer { buffer.deallocate() }
        var offset = cursor.offset
        // Skip oversized lines (e.g. attachments) without allocating their full size.
        // Commit only newline-terminated records so a concurrent append is safe.
        while offset < size, fgets(buffer, capacity, file) != nil {
            let length = strlen(buffer)
            let whole = offset == cursor.offset
            offset += Int64(length)
            guard length > 0, buffer[length - 1] == 10 else { continue }
            cursor.offset = offset
            guard whole else { continue }
            if strstr(buffer, "\"turn_context\"") != nil,
               let context = try? decoder.decode(TurnContext.self, from: Data(bytes: buffer, count: length)),
               context.type == "turn_context" {
                // Do not reuse prices across model switches or unsupported service tiers.
                let tier = context.payload.service_tier ?? "default"
                cursor.model = ["default", "standard"].contains(tier) ? context.payload.model : nil
                continue
            }
            guard strstr(buffer, "\"token_count\"") != nil else { continue }
            let data = Data(bytes: buffer, count: length)
            guard let event = try? decoder.decode(TokenEvent.self, from: data),
                  let time = event.recorded,
                  time <= now.addingTimeInterval(60) else { continue }
            // Limits can change even when the token delta is zero or info is absent.
            if mainSession, time >= start,
               let limits = (try? decoder.decode(UsageEvent.self, from: data))?.payload.rate_limits,
               limits.limit_id == nil || limits.limit_id == "codex" {
                let windows = [limits.primary?.value, limits.secondary?.value].compactMap { $0 }
                if !windows.isEmpty, now.timeIntervalSince(time) < 48 * 3600 {
                    cursor.recoverySamples.append(QuotaSnapshot(recorded: time, windows: windows))
                }
                if let week = windows.first(where: { $0.minutes == 10080 }),
                   week.reset > time, week.reset.timeIntervalSince(time) <= 604860 {
                    // The daily range must include short-lived readings within a minute.
                    let point = WeeklyPoint(week, at: time)
                    cursor.dailySamples[calendar.startOfDay(for: time), default: []].append(point)
                    if now.timeIntervalSince(time) <= PaceProfile.horizon {
                        let minute = Int(point.time / 60)
                        if (cursor.weekly[minute]?.time ?? 0) < point.time {
                            cursor.weekly[minute] = point
                        }
                    }
                }
            }
            guard let delta = event.increment(previous: &cursor.lastTotal), time >= start,
                  let info = event.payload.info else { continue }
            let day = calendar.startOfDay(for: time)
            cursor.sums[day, default: 0] += delta
            var amount: Double?
            if let model = cursor.model, let usage = info.last_token_usage, delta == usage.total_tokens,
               let input = usage.input_tokens, let cached = usage.cached_input_tokens,
               let output = usage.output_tokens {
                amount = pricing.cost(model: model, input: input, cached: cached, output: output)
            }
            cursor.costs[day, default: CostTotal()].add(amount)
        }
        return ferror(file) == 0
    }
}
