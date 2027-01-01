import Foundation
import SQLite3

enum QuotaPace: Equatable {
    case tooSoon, stale, enough, empty
    case early(Date)
}

struct QuotaWindow: Equatable {
    let minutes: Int
    let remaining: Int
    let reset: Date

    var label: String {
        switch minutes {
        case 10080: return "每周额度"
        case 1440: return "每日额度"
        case let m where m % 60 == 0: return "\(m / 60) 小时额度"
        default: return "\(minutes) 分钟额度"
        }
    }

    static func stamp(_ date: Date) -> String {
        let d = Calendar.autoupdatingCurrent.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(format: "%d月%d日 %02d:%02d", d.month!, d.day!, d.hour!, d.minute!)
    }

    func countdown(at now: Date) -> String {
        let seconds = reset.timeIntervalSince(now)
        guard seconds > 0 else { return "等待更新" }
        let m = Int(seconds / 60)
        if m >= 1440 { return "\(m / 1440) 天 \(m % 1440 / 60) 小时" }
        if m >= 60 { return "\(m / 60) 小时 \(m % 60) 分钟" }
        return m > 0 ? "\(m) 分钟" : "不到 1 分钟"
    }

    func resetLabel(at now: Date) -> String {
        guard reset > now else { return "等待重置确认" }
        guard reset.timeIntervalSince(now) >= 60 else { return "即将重置" }
        return "\(countdown(at: now))后重置"
    }

    // Keep the same freshness checks for both the learned weekly profile and the fallback.
    func pace(recorded: Date, now: Date, profile: WeeklyEstimate? = nil) -> QuotaPace {
        let duration = Double(minutes) * 60
        let elapsed = duration - reset.timeIntervalSince(recorded)
        guard reset > now, elapsed >= 0, recorded <= now.addingTimeInterval(60) else { return .tooSoon }
        if remaining == 0 { return .empty }
        guard now.timeIntervalSince(recorded) <= min(3600, duration / 10) else { return .stale }
        guard elapsed >= min(3600, duration / 20) else { return .tooSoon }
        if let profile, profile.matches(self, at: recorded) {
            guard let date = profile.estimate else { return .enough }
            return date > now ? .early(date) : .stale
        }
        let used = Double(100 - remaining)
        if used == 0 { return .enough }
        let end = recorded.addingTimeInterval(elapsed * Double(remaining) / used)
        guard end > now else { return .stale }
        return end < reset ? .early(end) : .enough
    }
}

struct QuotaSnapshot: Equatable {
    let recorded: Date
    let windows: [QuotaWindow]

    func freshness(at now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(recorded) / 60)
        if minutes < 1 { return "刚刚更新" }
        if minutes < 60 { return "\(minutes) 分钟前更新" }
        if minutes < 1440 { return "\(minutes / 60) 小时前更新" }
        return "\(minutes / 1440) 天前更新"
    }

    func active(at now: Date) -> [QuotaWindow] {
        windows.filter { $0.reset > now }
    }

    func lowest(at now: Date) -> QuotaWindow? {
        active(at: now).min { $0.remaining < $1.remaining }
    }

    func summary(at now: Date) -> String {
        let lines = active(at: now).map { "\($0.label)剩余 \($0.remaining)% · \($0.countdown(at: now))后重置" }
        return (lines + ["额度记录于 \(QuotaWindow.stamp(recorded))"]).joined(separator: "\n")
    }
}

struct UsageEvent: Decodable {
    struct Window: Decodable {
        let used_percent: Double?
        let window_minutes: Int?
        let resets_at: Int64?

        var value: QuotaWindow? {
            guard let used = used_percent, (0...100).contains(used),
                  let minutes = window_minutes, minutes > 0, let reset = resets_at, reset > 0 else { return nil }
            return QuotaWindow(minutes: minutes, remaining: Int((100 - used).rounded()),
                               reset: Date(timeIntervalSince1970: Double(reset)))
        }
    }
    struct Limits: Decodable {
        let limit_id: String?
        let primary: Window?
        let secondary: Window?
    }
    struct Payload: Decodable {
        let type: String
        let rate_limits: Limits?
    }
    let type: String
    let timestamp: String
    let payload: Payload
}

// Never keep a SQLite transaction open while scanning logs. If the index is
// unavailable, revalidate the last known paths on every read until it recovers.
actor QuotaReader {
    private let reader: SessionReader
    private var previousPaths: [(String, String)] = []

    init(reader: SessionReader) { self.reader = reader }

    func read(at now: Date) -> (snapshot: QuotaSnapshot?, cachedIndex: Bool) {
        let paths = reader.quotaPaths()
        if let paths { previousPaths = paths }
        return (reader.quota(at: now, paths: previousPaths), paths == nil)
    }
}

extension SessionReader {
    fileprivate func quotaPaths() -> [(String, String)]? {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        let file = home.appendingPathComponent("state_5.sqlite")
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(handle, 350)
        let sql = """
            SELECT id, rollout_path FROM threads
            WHERE originator = 'Codex Desktop' AND source = 'vscode'
              AND attached_thread_parent_id IS NULL AND archived = 0
            ORDER BY updated_at DESC LIMIT 8
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        var paths: [(String, String)] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return nil }
            if let thread = sqlite3_column_text(stmt, 0), let path = sqlite3_column_text(stmt, 1) {
                paths.append((String(cString: thread), String(cString: path)))
            }
        }
        return paths
    }

    func quota(at now: Date) -> QuotaSnapshot? {
        guard let paths = quotaPaths() else { return nil }
        return quota(at: now, paths: paths)
    }

    // The quota is shared across conversations. Choose one complete sample by event
    // timestamp. A rename or a fresh message can bump an older thread's updated_at.
    fileprivate func quota(at now: Date, paths: [(String, String)]) -> QuotaSnapshot? {
        let decoder = JSONDecoder()
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        let newline = Data([10])
        let key = Data(#""rate_limits""#.utf8)
        var latest: QuotaSnapshot?
        for (id, path) in paths {
            guard let data = rolloutTail(path: path, thread: id) else { continue }
            // Walk backwards only until the first usable event, even for large rollouts.
            var end = data.endIndex
            while end > data.startIndex {
                let start = data.range(of: newline, options: .backwards, in: data.startIndex..<end)?.upperBound
                    ?? data.startIndex
                let line = data[start..<end]
                end = start - 1
                guard line.count < 32768, line.range(of: key) != nil,
                      let event = try? decoder.decode(UsageEvent.self, from: line),
                      event.type == "event_msg", event.payload.type == "token_count",
                      let limits = event.payload.rate_limits,
                      limits.limit_id == "codex" || limits.limit_id == nil,
                      let date = precise.date(from: event.timestamp) ?? plain.date(from: event.timestamp),
                      date <= now.addingTimeInterval(60) else { continue }
                let windows = [limits.primary?.value, limits.secondary?.value].compactMap { $0 }
                guard !windows.isEmpty else { continue }
                if date > (latest?.recorded ?? .distantPast) {
                    latest = QuotaSnapshot(recorded: date, windows: windows.sorted { $0.minutes < $1.minutes })
                }
                break
            }
        }
        return latest
    }
}
