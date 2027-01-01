import Foundation
import CryptoKit
import SQLite3
import Darwin

// The history database belongs to the menu app, never to CODEX_HOME.
// Source keys allow replacing one contribution without storing its path or messages.
private func historyKey(_ text: String) -> String {
    let hex = Array("0123456789abcdef".utf8)
    var result = [UInt8]()
    for byte in SHA256.hash(data: Data(text.utf8)) {
        result.append(hex[Int(byte >> 4)])
        result.append(hex[Int(byte & 15)])
    }
    return String(decoding: result, as: UTF8.self)
}

private struct Observation: Codable {
    let time: Double
    let minutes: Int
    let remaining: Int
    let reset: Int64

    init(_ window: QuotaWindow, at time: Date) {
        self.time = time.timeIntervalSince1970
        minutes = window.minutes
        remaining = window.remaining
        reset = Int64(window.reset.timeIntervalSince1970)
    }

    var weekly: WeeklyPoint? {
        guard minutes == 10080, Double(reset) > time, Double(reset) - time <= 604860 else { return nil }
        return WeeklyPoint(time: time, reset: Double(reset), left: remaining)
    }
}

private struct DayContribution: Codable {
    var tokens: Int64?
    var changes: [Observation] = []
    // Preserve the time of the last actual reading, even on a flat day.
    var last: [Int: Observation] = [:]

    mutating func add(_ sample: Observation) {
        let previous = last[sample.minutes]
        if previous?.remaining != sample.remaining || previous?.reset != sample.reset {
            changes.append(sample)
        }
        last[sample.minutes] = sample
    }
}

struct SavedHistory {
    fileprivate(set) var precedingQuota: DailyQuota?
    fileprivate var days: [String: [Date: DayContribution]] = [:]
    fileprivate var scanned = Set<String>()
    fileprivate var live: [Date: [WeeklyPoint]] = [:]
    var partial = false

    init(partial: Bool = false) { self.partial = partial }

    func contains(_ id: String) -> Bool { scanned.contains(historyKey(id)) }

    func merge(excluding current: Set<String>, sums: inout [Date: Int64], samples: inout [Date: [WeeklyPoint]]) {
        let excluded = Set(current.map(historyKey))
        for (source, rows) in days where !excluded.contains(source) {
            for (day, row) in rows {
                if let tokens = row.tokens { sums[day, default: 0] += tokens }
                samples[day, default: []] += row.changes.compactMap(\.weekly)
                if let last = row.last[10080]?.weekly { samples[day, default: []].append(last) }
            }
        }
        for (day, points) in live { samples[day, default: []] += points }
    }

    func cachedTrend(at now: Date) -> UsageTrend? {
        var sums: [Date: Int64] = [:], samples: [Date: [WeeklyPoint]] = [:]
        merge(excluding: [], sums: &sums, samples: &samples)
        guard !sums.isEmpty || samples.values.contains(where: { !$0.isEmpty }) else { return nil }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        var previous: WeeklyPoint?
        let days = (-29...0).map { index -> UsageDay in
            let day = calendar.date(byAdding: .day, value: index, to: today)!
            let quota = DailyQuota(samples: samples[day, default: []].filter { $0.time <= now.timeIntervalSince1970 },
                                   previous: previous)
            previous = quota?.last
            return UsageDay(date: day, tokens: sums[day], quota: quota)
        }
        return UsageTrend(days: days, partial: partial, quotaRecovery: nil,
                          precedingQuota: precedingQuota)
    }
}

private struct Checkpoint: Codable {
    let inode: UInt64
    let modified: Date
    let size: Int64
    let compressed: Bool
    var timeZone: String?
    var offset: Int64 = 0
    var total: Int64?
}

private struct HistoryFile {
    let log: UsageHistory.Log
    let url: URL
    let key: String
    var state: Checkpoint

    init(_ log: UsageHistory.Log, roots: [String]) throws {
        self.log = log
        key = historyKey(log.id)
        let indexed = URL(fileURLWithPath: log.path)
        let raw = indexed.pathExtension == "zst" ? indexed.deletingPathExtension() : indexed
        let compressed = !FileManager.default.fileExists(atPath: raw.path)
        let file = compressed ? raw.appendingPathExtension("zst") : raw
        let resolved = file.resolvingSymlinksInPath()
        guard roots.contains(where: { resolved.path.hasPrefix($0) }),
              resolved.lastPathComponent == file.lastPathComponent,
              raw.pathExtension == "jsonl", !log.id.isEmpty,
              let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let inode = attrs[.systemFileNumber] as? UInt64,
              let modified = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? Int64, size > 0 else { throw ReadFailure.missing }
        let stem = raw.deletingPathExtension().lastPathComponent
        if !stem.hasSuffix("-" + log.id) {
            guard stem.hasPrefix("rollout-"), let split = stem.lastIndex(of: "_"),
                  stem[..<split].hasSuffix("-" + log.id),
                  UUID(uuidString: String(stem[stem.index(after: split)...])) != nil else { throw ReadFailure.schema }
        }
        url = resolved
        state = Checkpoint(inode: inode, modified: modified, size: size, compressed: compressed)
    }

    // Decode only token_count events. A failed stream is never committed.
    func scan(since start: Date, now: Date, calendar: Calendar) throws -> (Checkpoint, [Date: DayContribution]) {
        let file = state.compressed ? lightsOpenArchive(url.path) : fopen(url.path, "rb")
        guard let file else { throw ReadFailure.missing }
        defer { fclose(file) }
        if state.offset > 0, fseeko(file, state.offset, SEEK_SET) != 0 { throw ReadFailure.locked }
        var next = state
        let decoder = JSONDecoder()
        var days: [Date: DayContribution] = [:]
        let capacity = 256 * 1024
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        var position = state.offset
        let first = max(start, log.created)
        while state.compressed || position < state.size {
            if Task.isCancelled { throw CancellationError() }
            let header = position == 0
            guard fgets(buffer, header ? Int32(capacity) : 32768, file) != nil else { break }
            let length = strlen(buffer)
            let whole = position == next.offset
            position += Int64(length)
            if header && state.compressed {
                struct Header: Decodable {
                    struct Meta: Decodable { let id: String }
                    let type: String
                    let payload: Meta
                }
                let data = Data(bytes: buffer, count: length)
                guard let meta = try? decoder.decode(Header.self, from: data),
                      meta.type == "session_meta", meta.payload.id == log.id else { throw ReadFailure.schema }
            }
            guard length > 0, buffer[length - 1] == 10 else { continue }
            next.offset = position
            guard whole, length < 32768, strstr(buffer, "\"token_count\"") != nil else { continue }
            let data = Data(bytes: buffer, count: length)
            guard let event = try? decoder.decode(TokenEvent.self, from: data),
                  let time = event.recorded, time <= now.addingTimeInterval(60) else { continue }
            let delta = event.increment(previous: &next.total)
            guard time >= first else { continue }
            let day = calendar.startOfDay(for: time)
            if let delta {
                let sum = (days[day]?.tokens ?? 0) + delta
                days[day, default: DayContribution()].tokens = sum
            }
            if log.mainSession, let limits = (try? decoder.decode(UsageEvent.self, from: data))?.payload.rate_limits,
               limits.limit_id == nil || limits.limit_id == "codex" {
                for window in [limits.primary?.value, limits.secondary?.value].compactMap({ $0 }) where window.reset > time {
                    days[day, default: DayContribution()].add(Observation(window, at: time))
                }
            }
        }
        guard ferror(file) == 0, !state.compressed || (position > 0 && position == next.offset) else { throw ReadFailure.locked }
        return (next, days)
    }
}

// Serialized by HistoryStore. Each source checkpoint and its daily deltas
// are committed together, so a restart can safely resume in the middle.
private final class HistoryDatabase {
    private var db: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var cutoff: Date?
    private var latest: [Int: Observation] = [:]

    init(_ url: URL) throws {
        let dir = url.deletingLastPathComponent()
        guard dir.resolvingSymlinksInPath().path == dir.path else { throw ReadFailure.missing }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let path = url.path + suffix
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) == nil else { throw ReadFailure.missing }
        }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK
        else { throw ReadFailure.locked }
        sqlite3_busy_timeout(db, 500)
        try execute("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS files(source TEXT PRIMARY KEY, updated INTEGER, state BLOB NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS daily(source TEXT, day INTEGER, summary BLOB NOT NULL,
                PRIMARY KEY(source,day)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS quota(minutes INTEGER, time REAL, percent INTEGER, reset INTEGER,
                PRIMARY KEY(minutes,time)) WITHOUT ROWID;
            """)
    }

    deinit { sqlite3_close(db) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw ReadFailure.locked }
    }

    private func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func query(_ sql: String, data: Data? = nil, row: (OpaquePointer) throws -> Void = { _ in }) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw ReadFailure.schema }
        defer { sqlite3_finalize(stmt) }
        if let data {
            let result = data.withUnsafeBytes {
                sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard result == SQLITE_OK else { throw ReadFailure.locked }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try row(stmt)
            case SQLITE_DONE: return
            default: throw ReadFailure.locked
            }
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ stmt: OpaquePointer, _ column: Int32) throws -> T {
        guard let blob = sqlite3_column_blob(stmt, column) else { throw ReadFailure.schema }
        return try decoder.decode(type, from: Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, column))))
    }

    func prune(before start: Date) throws {
        guard cutoff != start else { return }
        let t = Int64(start.timeIntervalSince1970)
        try transaction {
            try execute("DELETE FROM daily WHERE day < \(t); DELETE FROM quota WHERE time < \(t); DELETE FROM files WHERE updated < \(t)")
        }
        latest.removeAll()
        cutoff = start
    }

    func record(_ snapshot: QuotaSnapshot, since start: Date, now: Date) throws {
        guard snapshot.recorded >= start, snapshot.recorded <= now else { return }
        for window in snapshot.windows where window.reset > snapshot.recorded {
            let sample = Observation(window, at: snapshot.recorded)
            if latest[window.minutes] == nil {
                try query("SELECT time, percent, reset FROM quota WHERE minutes=\(window.minutes) ORDER BY time DESC LIMIT 1") { s in
                    let old = QuotaWindow(minutes: window.minutes, remaining: Int(sqlite3_column_int(s, 1)),
                                          reset: Date(timeIntervalSince1970: sqlite3_column_double(s, 2)))
                    latest[window.minutes] = Observation(old, at: Date(timeIntervalSince1970: sqlite3_column_double(s, 0)))
                }
            }
            if let old = latest[window.minutes] {
                guard sample.time > old.time else { continue }
                if old.remaining == sample.remaining && old.reset == sample.reset {
                    latest[window.minutes] = sample
                    continue
                }
            }
            try execute("INSERT OR IGNORE INTO quota VALUES(\(sample.minutes),\(sample.time),\(sample.remaining),\(sample.reset))")
            latest[window.minutes] = sample
        }
    }

    func plan(_ file: inout HistoryFile, calendar: Calendar) throws -> Bool {
        file.state.timeZone = calendar.timeZone.identifier
        var old: Checkpoint?
        try query("SELECT state FROM files WHERE source='\(file.key)'") { old = try decode(Checkpoint.self, $0, 0) }
        if let old, old.timeZone == file.state.timeZone, old.inode == file.state.inode,
           old.compressed == file.state.compressed {
            if old.size == file.state.size && old.modified == file.state.modified { return false }
            if !old.compressed && file.state.size > old.size {
                file.state.offset = old.offset
                file.state.total = old.total
            }
        }
        return true
    }

    func commit(_ file: HistoryFile, _ state: Checkpoint, _ days: [Date: DayContribution], since start: Date) throws {
        // Keys are SHA-256 hex and all other interpolated values are numeric.
        let key = file.key
        try transaction {
            if file.state.offset == 0 { try execute("DELETE FROM daily WHERE source='\(key)'") }
            for (day, delta) in days where day >= max(start, cutoff ?? start) {
                let stamp = Int64(day.timeIntervalSince1970)
                var result = delta
                if file.state.offset > 0 {
                    try query("SELECT summary FROM daily WHERE source='\(key)' AND day=\(stamp)") { s in
                        var prior = try decode(DayContribution.self, s, 0)
                        if let tokens = delta.tokens { prior.tokens = (prior.tokens ?? 0) + tokens }
                        for point in delta.changes { prior.add(point) }
                        prior.last.merge(delta.last) { _, new in new }
                        result = prior
                    }
                }
                try query("INSERT OR REPLACE INTO daily VALUES('\(key)',\(stamp),?1)", data: encoder.encode(result))
            }
            try query("INSERT OR REPLACE INTO files VALUES('\(key)',\(file.log.updated),?1)", data: encoder.encode(state))
        }
    }

    func load(since start: Date, now: Date, calendar: Calendar) throws -> SavedHistory {
        var result = SavedHistory()
        let t = Int64(start.timeIntervalSince1970)
        // A fully scanned file can contain only inherited counts or no usable
        // observations. That is distinct from a file we could not read.
        try query("SELECT source FROM files WHERE updated>=\(t)") { s in
            result.scanned.insert(String(cString: sqlite3_column_text(s, 0)))
        }
        // Cover the Beijing date boundary and the preceding observation for a cross-day refill.
        var preceding: [WeeklyPoint] = []
        let prefix = Int64(calendar.date(byAdding: .day, value: -2, to: start)!.timeIntervalSince1970)
        try query("SELECT source, day, summary FROM daily WHERE day>=\(prefix)") { s in
            let key = String(cString: sqlite3_column_text(s, 0))
            let day = Date(timeIntervalSince1970: sqlite3_column_double(s, 1))
            let row = try decode(DayContribution.self, s, 2)
            if day < start {
                preceding += row.changes.compactMap(\.weekly)
                if let last = row.last[10080]?.weekly { preceding.append(last) }
            } else {
                result.days[key, default: [:]][day] = row
            }
        }
        try query("SELECT time,percent,reset FROM quota WHERE minutes=10080 AND time>=\(prefix) AND time<=\(now.timeIntervalSince1970)") { s in
            let time = sqlite3_column_double(s, 0)
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: time))
            let reset = sqlite3_column_double(s, 2)
            if reset > time && reset - time <= 604860 {
                let point = WeeklyPoint(time: time, reset: reset, left: Int(sqlite3_column_int(s, 1)))
                if day < start { preceding.append(point) }
                else { result.live[day, default: []].append(point) }
            }
        }
        result.precedingQuota = DailyQuota(samples: preceding, previous: nil)
        return result
    }
}

// All database writes are serialized. Decompression runs outside the actor,
// keeping live quota updates and cached chart reads available during import.
actor HistoryStore {
    static let local: HistoryStore? = {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return nil }
        return HistoryStore(home: SessionReader.local.home,
            directory: bundle.deletingLastPathComponent().appendingPathComponent(".codex-lights-data"))
    }()

    private let directory: URL
    private let home: URL
    private var database: HistoryDatabase?
    private var zone = ""
    private var scanning = false
    private var incomplete = false
    private var lastScan: Date?

    init(home: URL, directory: URL) {
        self.home = home
        self.directory = directory
    }

    private func open(at now: Date, calendar: Calendar) throws -> (HistoryDatabase, Date) {
        let start = calendar.date(byAdding: .day, value: -89, to: calendar.startOfDay(for: now))!
        if zone != calendar.timeZone.identifier || database == nil {
            let key = historyKey(home.resolvingSymlinksInPath().path)
            let db = try HistoryDatabase(directory.appendingPathComponent("history-" + key + ".sqlite"))
            database = db
            zone = calendar.timeZone.identifier
            lastScan = nil
        }
        guard let db = database else { throw ReadFailure.missing }
        try db.prune(before: start)
        return (db, start)
    }

    func saved(at now: Date) throws -> SavedHistory {
        let calendar = Calendar.current
        let (db, _) = try open(at: now, calendar: calendar)
        let start = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now))!
        var result = try db.load(since: start, now: now, calendar: calendar)
        result.partial = scanning || incomplete
        return result
    }

    func update(_ snapshot: QuotaSnapshot?, at now: Date, index: UsageHistory, force: Bool = false) async throws {
        let calendar = Calendar.current
        let (db, start) = try open(at: now, calendar: calendar)
        if let snapshot { try db.record(snapshot, since: start, now: now) }
        guard !scanning else { return }
        if !force, let lastScan, calendar.isDate(lastScan, inSameDayAs: now),
           abs(now.timeIntervalSince(lastScan)) < 300 { return }
        scanning = true
        defer { scanning = false }
        incomplete = true
        let logs = try await index.logs(since: start)
        let roots = ["sessions", "archived_sessions"].map {
            home.appendingPathComponent($0).resolvingSymlinksInPath().path + "/"
        }
        var failed = false
        // Prioritize the visible 30 days, then finish the older records.
        for log in logs.sorted(by: { $0.updated > $1.updated }) {
            try Task.checkCancellation()
            guard zone == calendar.timeZone.identifier else { return }
            do {
                var file = try HistoryFile(log, roots: roots)
                guard try db.plan(&file, calendar: calendar) else { continue }
                if !file.state.compressed, !SessionReader.matchesRollout(file.url, thread: log.id) {
                    throw ReadFailure.schema
                }
                let (state, days) = try await Task.detached(priority: .utility) { [file] in
                    try file.scan(since: start, now: now, calendar: calendar)
                }.value
                guard database === db else { return }
                if let current = try? HistoryFile(log, roots: roots),
                   current.state.inode == state.inode,
                   (current.state.size == state.size && current.state.modified == state.modified ||
                    !state.compressed && current.state.size > state.size),
                   current.state.compressed == state.compressed {
                    try db.commit(file, state, days, since: start)
                } else { failed = true }
            } catch {
                // Keep the last good contribution and retry the file on the next pass.
                failed = true
            }
        }
        incomplete = failed
        lastScan = now
    }
}
