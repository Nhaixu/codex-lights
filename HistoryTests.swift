import Foundation
import SQLite3

extension Tests {
    static func testDurableHistory(in fixture: URL, now: Date) async throws {
        let home = fixture.appendingPathComponent("journal-" + UUID().uuidString)
        let dir = home.appendingPathComponent("sessions")
        let storage = home.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let thread = UUID().uuidString
        let log = dir.appendingPathComponent("rollout-test-\(thread)_\(UUID().uuidString).jsonl")
        let archive = log.appendingPathExtension("zst")
        let indexURL = home.appendingPathComponent("state_5.sqlite")
        let cal = Calendar.current
        func day(_ offset: Int) -> Date {
            cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: now))!.addingTimeInterval(60)
        }
        let index = UsageHistory(home: home)
        func store() -> HistoryStore { HistoryStore(home: home, directory: storage) }
        var db: OpaquePointer?
        precondition(sqlite3_open(indexURL.path, &db) == SQLITE_OK)
        let sql = """
            CREATE TABLE threads(id TEXT, rollout_path TEXT, created_at INTEGER, updated_at INTEGER,
              source TEXT, attached_thread_parent_id TEXT, originator TEXT, tokens_used INTEGER);
            INSERT INTO threads VALUES ('\(thread)','\(log.path.replacingOccurrences(of: "'", with: "''"))',0,
              \(Int(now.timeIntervalSince1970)),'vscode',NULL,'Codex Desktop',1);
            """
        precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        func count(_ table: String) throws -> Int {
            let file = try FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "sqlite" }!
            var handle: OpaquePointer?
            precondition(sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
            defer { sqlite3_close(handle) }
            var stmt: OpaquePointer?
            precondition(sqlite3_prepare_v2(handle, "SELECT count(*) FROM " + table, -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            precondition(sqlite3_step(stmt) == SQLITE_ROW)
            return Int(sqlite3_column_int64(stmt, 0))
        }
        func compress(_ text: String) throws {
            let raw = Data(text.utf8)
            var packed = Data(count: ZSTD_compressBound(raw.count))
            let length = packed.withUnsafeMutableBytes { target in
                raw.withUnsafeBytes { ZSTD_compress(target.baseAddress, target.count, $0.baseAddress, $0.count, 1) }
            }
            precondition(ZSTD_isError(length) == 0)
            try packed.prefix(length).write(to: archive, options: .atomic)
        }
        func event(_ date: Date, _ total: Int, _ used: Int) -> String {
            let iso = ISO8601DateFormatter().string(from: date)
            let reset = Int(date.timeIntervalSince1970) + 3600
            return """
            {"type":"event_msg","timestamp":"\(iso)","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\(total)},"last_token_usage":{"total_tokens":10}},"rate_limits":{"limit_id":"codex","primary":{"window_minutes":10080,"used_percent":\(used),"resets_at":\(reset)}}}}
            """ + "\n"
        }
        let header = #"{"type":"session_meta","payload":{"id":"\#(thread)"}}"# + "\n"
        let records = header + String(repeating: "a", count: 280000) + "\n" + event(day(-90), 90, 1)
            + event(day(-89), 100, 2) + event(day(-8), 110, 100) + event(day(-8), 110, 100)
        try compress(records)
        let first = store()
        try await first.update(nil, at: now, index: index)
        let loaded = try await first.saved(at: now)
        let trend = try await index.read(at: now, saved: loaded)
        let daily = try count("daily")
        precondition(daily == 2 && !trend.partial && trend.total == 10 && trend.days[21].quota?.last.left == 0)
        try await store().update(nil, at: now, index: index)
        let cached = try await store().saved(at: now)
        precondition(cached.cachedTrend(at: now)?.total == 10)
        print("PASS  Zstandard initial import, archived days, zero, fork dedup, restart and 90-day cutoff")

        func quota(_ seconds: Int, _ left: Int, reset: Int = 3600) -> QuotaSnapshot {
            QuotaSnapshot(recorded: now.addingTimeInterval(Double(seconds)),
                windows: [QuotaWindow(minutes: 10080, remaining: left, reset: now.addingTimeInterval(Double(reset)))])
        }
        try await first.update(quota(-60, 50), at: now, index: index)
        try await first.update(quota(-45, 50), at: now, index: index)
        try await store().update(quota(-30, 50), at: now, index: index)
        try await first.update(quota(-15, 45), at: now, index: index)
        try await first.update(quota(0, 45, reset: 5000), at: now, index: index)
        let changes = try count("quota")
        precondition(changes == 3)
        print("PASS  unchanged quota across polls and restart, changed percent and changed reset only")

        // Reopen with only the stored readings. The 100% sample is already in the past.
        let restored = now.addingTimeInterval(30)
        let later = now.addingTimeInterval(90)
        try await first.update(quota(30, 100, reset: 604800), at: restored, index: index)
        try await first.update(quota(90, 93, reset: 604800), at: later, index: index)
        let restarted = try await store().saved(at: later)
        let freshIndex = UsageHistory(home: home)
        let merged = try await freshIndex.read(at: later, saved: restarted)
        let post = ResetNotice(kind: .announced, posted: now, target: nil,
                               link: URL(string: "https://x.com/thsottiaux/status/123")!, author: "Tibo",
                               estimatedDay: DateInterval(start: now, duration: 86400))
        let report = ResetForecast(feeds: [ResetFeed(source: .tracker, updated: later, notices: [post])])
        for savedTrend in [restarted.cachedTrend(at: later)!, merged] {
            let check = ResetAssessment(report: report, now: later, weeklyRecoveries: savedTrend.weeklyRecoveries)
            precondition(check.signal == nil && check.restored == restored && check.last == nil)
            let stats = ResetStatistics(rises: savedTrend.statisticalRecoveries, now: later)
            precondition(stats.lastEntry?.previous == 45)
            precondition(stats.latest == restored && stats.month == 1 && stats.week == 1)
        }
        print("PASS  early weekly refill survives restart at 93% with cached and merged history")

        let extra = event(day(-1), 120, 40)
        try (records + extra).write(to: log, atomically: true, encoding: .utf8)
        try await store().update(nil, at: now, index: index)
        let uncompressed = try await first.saved(at: now)
        let both = try await index.read(at: now, saved: uncompressed)
        precondition(both.total == 20 && both.days[28].tokens == 10)
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        let append = event(day(-1).addingTimeInterval(30), 130, 41)
        try handle.write(contentsOf: Data(append.dropLast().utf8))
        try await store().update(nil, at: now, index: index)
        let partial = try await first.saved(at: now)
        precondition(partial.cachedTrend(at: now)?.total == 20)
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()
        try await store().update(nil, at: now, index: index)
        let complete = try await first.saved(at: now)
        precondition(complete.cachedTrend(at: now)?.total == 30)
        try compress(records + extra + append)
        try FileManager.default.moveItem(at: log, to: dir.appendingPathComponent("offline"))
        try await store().update(nil, at: now, index: index)
        let moved = try await first.saved(at: now)
        precondition(moved.cachedTrend(at: now)?.total == 30)
        print("PASS  increment after downtime, incomplete line retry, raw to compressed handover without double counting")

        let packed = try Data(contentsOf: archive)
        try packed.dropLast(5).write(to: archive, options: .atomic)
        try await first.update(nil, at: now, index: index, force: true)
        let failed = try await first.saved(at: now)
        precondition(failed.partial && failed.cachedTrend(at: now)?.total == 30)
        try compress(records.replacingOccurrences(of: thread, with: UUID().uuidString))
        try await first.update(nil, at: now, index: index, force: true)
        let invalid = try await first.saved(at: now)
        precondition(invalid.partial && invalid.cachedTrend(at: now)?.total == 30)
        try FileManager.default.moveItem(at: archive, to: dir.appendingPathComponent("offline.zst"))
        try await first.update(nil, at: day(1), index: index)
        let kept = try await first.saved(at: day(1))
        let remaining = try count("daily")
        precondition(kept.cachedTrend(at: day(1))?.total == 30 && remaining == 2)
        try await first.update(nil, at: day(90), index: index)
        let expired = try count("daily") + count("quota") + count("files")
        precondition(expired == 0)
        print("PASS  damaged, mismatched and removed logs preserve history until rolling expiry")
    }
}
