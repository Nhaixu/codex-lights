import Foundation
import SQLite3

enum Light: String, CaseIterable {
    case done, attention

    var label: String {
        switch self {
        case .done: return "已完成"
        case .attention: return "待处理"
        }
    }

    var description: String { self == .done ? "已完成且未读" : label }
}

enum SessionState: String {
    case completed = "已完成未读"
    case failed = "运行失败"
    case interrupted = "异常中止"
    case input = "待输入"
    case approval = "待确认"
}

enum Period: String, CaseIterable {
    case today = "今天"
    case week = "近 7 天"

    func cutoff(_ now: Date, calendar: Calendar = .autoupdatingCurrent) -> Date {
        let midnight = calendar.startOfDay(for: now)
        return self == .today ? midnight : calendar.date(byAdding: .day, value: -6, to: midnight)!
    }
}

struct Session: Identifiable, Equatable {
    let id: String
    let name: String
    let project: String
    let state: SessionState
    let time: Date

    var light: Light { state == .completed ? .done : .attention }

    var link: URL? {
        guard UUID(uuidString: id) != nil else { return nil }
        return URL(string: "codex://threads/\(id)")
    }

    func stamp(at now: Date) -> String {
        if light == .attention { return state.rawValue }
        let cal = Calendar.autoupdatingCurrent
        let d = cal.dateComponents([.month, .day, .hour, .minute], from: time)
        let hm = String(format: "%02d:%02d", d.hour!, d.minute!)
        return cal.isDate(time, inSameDayAs: now) ? hm : "\(d.month!)/\(d.day!) " + hm
    }
}

struct PanelVisibility {
    enum Change { case show, hide, unchanged }
    static let hiddenKey = "panelManuallyHidden"
    let manuallyHidden: Bool
    private var hadTasks: Bool?

    init(manuallyHidden: Bool = false) {
        self.manuallyHidden = manuallyHidden
    }

    // Only automatic visibility follows changes in task activity.
    mutating func update(items: [Session], unreadAvailable: Bool) -> Change {
        guard !manuallyHidden else { return .unchanged }
        let hasTasks = !items.isEmpty
        guard hasTasks || unreadAvailable, hadTasks != hasTasks else { return .unchanged }
        hadTasks = hasTasks
        return hasTasks ? .show : .hide
    }
}

enum ReadFailure: String, Error {
    case missing = "未找到本机 Codex 记录"
    case locked = "暂时无法读取，正在重试"
    case schema = "无法识别本机 Codex 记录"
}

struct SessionReader {
    let home: URL
    let requests = RequestLog()

    static let local: SessionReader = {
        let dir = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        return SessionReader(home: dir)
    }()

    // Callers verify the resolved directory and regular-file type before opening.
    // Some indexed rollouts end with <thread>_<uuid>.jsonl. Verify the thread
    // against the first record as well; the trailing UUID is not the thread ID.
    static func matchesRollout(_ file: URL, thread: String) -> Bool {
        let name = file.lastPathComponent
        guard !thread.isEmpty, file.pathExtension == "jsonl" else { return false }
        if name.hasSuffix("-\(thread).jsonl") { return true }
        let stem = file.deletingPathExtension().lastPathComponent
        guard stem.hasPrefix("rollout-"), let separator = stem.lastIndex(of: "_"),
              stem[..<separator].hasSuffix("-\(thread)"),
              UUID(uuidString: String(stem[stem.index(after: separator)...])) != nil,
              let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        struct Header: Decodable {
            struct Meta: Decodable { let id: String }
            let type: String
            let payload: Meta
        }
        guard let bytes = try? handle.read(upToCount: 256 * 1024),
              let end = bytes.firstIndex(of: 10),
              let header = try? JSONDecoder().decode(Header.self, from: bytes[..<end]) else { return false }
        return header.type == "session_meta" && header.payload.id == thread
    }

    // The latest ordinal decides the state. Renames and project moves can bump
    // threads.updated_at independently of the actual completion time.
    private static let query = """
        SELECT t.id, t.name, t.cwd, r.status, COALESCE(r.completed_at, r.started_at),
               r.turn_id, t.rollout_path, r.rollout_byte_offset, r.error_json
        FROM threads t JOIN history.thread_turns r ON r.rowid = (
            SELECT rowid FROM history.thread_turns WHERE thread_id = t.id
            ORDER BY rollout_ordinal DESC LIMIT 1
        )
        WHERE t.archived = 0 AND t.attached_thread_parent_id IS NULL
          AND t.originator = 'Codex Desktop' AND t.source = 'vscode'
          AND (r.status IN ('inProgress', 'completed') OR
               (r.status IN ('failed', 'interrupted') AND
                COALESCE(r.completed_at, r.started_at) >= ?1))
        """

    // Match the desktop sidebar's unread set. Older per-turn receipts can
    // survive after a thread has already been marked read in the desktop app.
    private func desktopUnreadIDs() -> Set<String>? {
        let file = home.appendingPathComponent(".codex-global-state.sqlite")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 350)
        let sql = "SELECT value FROM settings WHERE key = 'electron-thread-read-state-v1'"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        struct ReadState: Decodable {
            let version: Int
            let unreadByIdentity: [String: [String: [String]]]
        }
        var ids = Set<String>()
        var found = false
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let value = sqlite3_column_text(statement, 0),
                      let state = try? JSONDecoder().decode(ReadState.self, from: Data(String(cString: value).utf8)),
                      state.version == 1 else { return nil }
                found = true
                for hosts in state.unreadByIdentity.values {
                    for (key, threads) in hosts where key.hasPrefix("local:") {
                        ids.formUnion(threads)
                    }
                }
            case SQLITE_DONE: return found ? ids : nil
            default: return nil
            }
        }
    }

    func read(since cutoff: Date) throws -> (items: [Session], unreadAvailable: Bool) {
        let state = home.appendingPathComponent("state_5.sqlite")
        let history = home.appendingPathComponent("thread_history_1.sqlite")
        guard [state, history].allSatisfy({ FileManager.default.fileExists(atPath: $0.path) })
            else { throw ReadFailure.missing }

        let unread = desktopUnreadIDs()
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        let result = sqlite3_open_v2(state.path, &handle, flags, nil)
        defer { sqlite3_close(handle) }
        guard result == SQLITE_OK, let db = handle else { throw ReadFailure.locked }
        sqlite3_busy_timeout(db, 350)
        sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil)

        var attach: OpaquePointer?
        guard sqlite3_prepare_v2(db, "ATTACH DATABASE ?1 AS history", -1, &attach, nil) == SQLITE_OK
            else { throw ReadFailure.locked }
        let attached = (history.absoluteString + "?mode=ro").withCString { uri in
            defer { sqlite3_finalize(attach) }
            sqlite3_bind_text(attach, 1, uri, -1, nil)
            return sqlite3_step(attach)
        }
        guard attached == SQLITE_DONE, sqlite3_db_readonly(db, "main") == 1,
              sqlite3_db_readonly(db, "history") == 1 else { throw ReadFailure.locked }

        var stmt: OpaquePointer?
        let prepare = sqlite3_prepare_v2(db, Self.query, -1, &stmt, nil)
        guard prepare == SQLITE_OK else {
            throw prepare == SQLITE_ERROR ? ReadFailure.schema : ReadFailure.locked
        }
        defer { sqlite3_finalize(stmt) }
        let since = Int64(cutoff.timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 1, since)
        func text(_ column: Int32) -> String {
            sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? ""
        }
        var sessions: [Session] = []
        var running = Set<String>()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                let id = text(0)
                var stamp = sqlite3_column_int64(stmt, 4)
                let state: SessionState
                switch text(3) {
                case "failed", "interrupted":
                    guard let failure = failureState(status: text(3), error: text(8)) else { continue }
                    state = failure
                case "inProgress", "completed":
                    let active = text(3) == "inProgress"
                    var request: SessionState?
                    if active, sqlite3_column_type(stmt, 7) != SQLITE_NULL {
                        running.insert(id)
                        request = pendingRequest(path: text(6), offset: sqlite3_column_int64(stmt, 7),
                                                 thread: id, turn: text(5))
                    }
                    // Async questions can still be actionable after a final answer.
                    // Only the normal completed/unread fallback is time-limited.
                    if request == .approval {
                        state = .approval
                    } else if let question = try pendingQuestion(db, thread: id, turn: text(5)) {
                        state = question.state
                        stamp = question.time
                    } else if let request {
                        state = request
                    } else if !active, stamp >= since, unread?.contains(id) == true {
                        state = .completed
                    } else { continue }
                default: continue
                }
                guard stamp > 0 else { continue }
                let title = text(1).trimmingCharacters(in: .whitespacesAndNewlines)
                sessions.append(Session(id: id, name: title.isEmpty ? "未命名会话" : title,
                    project: (text(2) as NSString).lastPathComponent, state: state,
                    time: Date(timeIntervalSince1970: Double(stamp))))
            case SQLITE_DONE:
                requests.retain(threads: running)
                sessions.sort {
                    if $0.light != $1.light { return $0.light == .attention }
                    if $0.time != $1.time { return $0.time > $1.time }
                    return $0.id < $1.id
                }
                return (sessions, unread != nil)
            default: throw ReadFailure.locked
            }
        }
    }
}
