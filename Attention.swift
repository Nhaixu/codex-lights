import Foundation
import SQLite3

extension SessionReader {
    func failureState(status: String, error: String) -> SessionState? {
        let info = (try? JSONSerialization.jsonObject(with: Data(error.utf8))) as? [String: Any]
        let message = (info?["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let code = info?["codexErrorInfo"] as? String ?? ""
        let cancellations = ["usercancelled", "usercanceled", "userinterrupted", "cancelled", "canceled", "interrupted"]
        if cancellations.contains(code.lowercased()) ||
            message.range(of: #"(aborted|interrupted|cancell?ed|stopped) by (the )?user|user (aborted|interrupted|cancell?ed|stopped)|用户(主动|手动)?(停止|中断|取消)"#,
                          options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        if status == "failed" { return .failed }
        // Codex records the Stop button as an interruption without an error.
        guard status == "interrupted", !message.isEmpty || !code.isEmpty ||
              info?["codexErrorInfo"] is [String: Any] else { return nil }
        return .interrupted
    }

    // Read newest first. A reply only resolves the exact question it follows.
    // When a reply starts a new turn, follow just that batch back through
    // consecutive replies. An unrelated new turn supersedes the old questions.
    func pendingQuestion(_ db: OpaquePointer, thread: String, turn: String) throws
        -> (state: SessionState, time: Int64)? {
        let query = """
            SELECT item_id, created_at_ms / 1000, item_type,
                   CASE WHEN item_type = 'agentMessage' THEN json_extract(item_json, '$.questions')
                        ELSE item_json END
            FROM history.thread_items
            WHERE thread_id = ?1 AND turn_id = ?2 AND (
                (item_type = 'agentMessage' AND json_valid(item_json)
                    AND json_array_length(item_json, '$.questions') > 0)
                OR (item_type IN ('userMessage', 'steeringUserMessage')
                    AND instr(item_json, '<send_user_message_question_reply>') > 0))
            ORDER BY rollout_ordinal DESC
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { throw ReadFailure.schema }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, thread, -1, transient)
        var current = turn
        var answered = [String: Set<Int>]()
        while true {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 2, current, -1, transient)
            var linked = Set<String>()
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw ReadFailure.locked }
                guard let json = sqlite3_column_text(stmt, 3),
                      let item = try? JSONSerialization.jsonObject(
                        with: Data(bytes: json, count: Int(sqlite3_column_bytes(stmt, 3))))
                else { continue }
                let type = String(cString: sqlite3_column_text(stmt, 2))
                if type != "agentMessage" {
                    guard let item = item as? [String: Any] else { continue }
                    for (id, index) in Self.replies(item, steering: type == "steeringUserMessage") {
                        if current != turn && answered[id] == nil { continue }
                        answered[id, default: []].insert(index)
                        linked.insert(id)
                    }
                    continue
                }
                let id = String(cString: sqlite3_column_text(stmt, 0))
                linked.remove(id)
                guard let questions = item as? [[String: Any]] else { continue }
                let indices = answered[id] ?? []
                guard current == turn || !indices.isDisjoint(with: questions.indices) else { continue }
                for (index, question) in questions.enumerated() where !indices.contains(index) {
                    let choices = question["options"] as? [Any]
                    return (choices?.isEmpty == false ? .approval : .input, sqlite3_column_int64(stmt, 1))
                }
            }
            guard !linked.isEmpty, let previous = try previousCompleted(db, thread: thread, before: current)
            else { return nil }
            answered = answered.filter { linked.contains($0.key) }
            current = previous
        }
    }

    private func previousCompleted(_ db: OpaquePointer, thread: String, before turn: String) throws -> String? {
        let sql = """
            SELECT turn_id, status FROM history.thread_turns
            WHERE thread_id = ?1 AND rollout_ordinal < (
                SELECT rollout_ordinal FROM history.thread_turns WHERE thread_id = ?1 AND turn_id = ?2)
            ORDER BY rollout_ordinal DESC LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw ReadFailure.schema }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, thread, -1, transient)
        sqlite3_bind_text(stmt, 2, turn, -1, transient)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            guard String(cString: sqlite3_column_text(stmt, 1)) == "completed" else { return nil }
            return String(cString: sqlite3_column_text(stmt, 0))
        case SQLITE_DONE: return nil
        default: throw ReadFailure.locked
        }
    }

    private static func replies(_ item: [String: Any], steering: Bool) -> [(String, Int)] {
        if steering, item["status"] as? String != "accepted", item["steerAcknowledged"] as? Bool != true {
            return []
        }
        let start = "<send_user_message_question_reply>", end = "</send_user_message_question_reply>"
        guard let parts = item[steering ? "input" : "content"] as? [[String: Any]] else { return [] }
        let text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(start), text.hasSuffix(end),
              let body = try? JSONSerialization.jsonObject(with: Data(text.dropFirst(start.count).dropLast(end.count).utf8))
        else { return [] }
        let rows = body as? [Any] ?? [body]
        return rows.compactMap { row in
            guard let key = (row as? [String: Any])?["questionItemId"] as? String,
                  let parts = try? JSONSerialization.jsonObject(with: Data(key.utf8)) as? [Any],
                  parts.count == 3, parts[0] as? String == "request_user_input_async",
                  let id = parts[1] as? String, let index = parts[2] as? Int, index >= 0 else { return nil }
            return (id, index)
        }
    }

    private func rolloutFile(path: String, thread: String) -> URL? {
        guard !path.isEmpty else { return nil }
        let root = home.appendingPathComponent("sessions").resolvingSymlinksInPath()
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/"),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              Self.matchesRollout(file, thread: thread) else { return nil }
        return file
    }

    // Quota polling only needs the most recent records.
    func rolloutTail(path: String, offset: Int64 = 0, thread: String) -> Data? {
        guard offset >= 0, let file = rolloutFile(path: path, thread: thread),
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end > UInt64(offset) else { return nil }
        let length = min(end - UInt64(offset), 256 * 1024)
        guard (try? handle.seek(toOffset: end - length)) != nil else { return nil }
        return try? handle.read(upToCount: Int(length))
    }

    func pendingRequest(path: String, offset: Int64, thread: String, turn: String) -> SessionState? {
        guard offset >= 0, let file = rolloutFile(path: path, thread: thread) else { return nil }
        return requests.read(file, offset: UInt64(offset), thread: thread, turn: turn)
    }
}

// One cursor per running desktop thread. Never cache a message, tool input or output.
final class RequestLog: @unchecked Sendable {
    private struct Cursor {
        let turn: String
        let start: UInt64
        let inode: UInt64
        var size: UInt64
        var modified: Date
        var offset: UInt64
        var pending = PendingRequests()
    }

    private let lock = NSLock()
    private var cursors = [String: Cursor]()

    func retain(threads: Set<String>) {
        lock.withLock { cursors = cursors.filter { threads.contains($0.key) } }
    }

    func read(_ file: URL, offset: UInt64, thread: String, turn: String) -> SessionState? {
        lock.lock()
        defer { lock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let inode = attrs[.systemFileNumber] as? UInt64,
              let size = attrs[.size] as? UInt64, size > offset,
              let modified = attrs[.modificationDate] as? Date else {
            cursors[thread] = nil
            return nil
        }
        var cursor = Cursor(turn: turn, start: offset, inode: inode, size: size, modified: modified, offset: offset)
        if let old = cursors[thread], old.turn == turn, old.start == offset, old.inode == inode,
           size > old.size || (size == old.size && modified == old.modified) {
            cursor = old
            cursor.size = size
            cursor.modified = modified
        }
        if cursor.offset == size { return cursor.pending.state }
        guard let handle = try? FileHandle(forReadingFrom: file) else { return cursor.pending.state }
        defer { try? handle.close() }
        // A turn may contain megabytes of images or tool output. Skip oversized
        // lines, never a whole prefix of the turn or an adjacent request.
        var line = Data()
        var oversized = false
        var position = cursor.offset
        do {
            try handle.seek(toOffset: position)
            while position < size {
                let count = Int(min(size - position, 64 * 1024))
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else {
                    return cursor.pending.state
                }
                var start = chunk.startIndex
                while start < chunk.endIndex {
                    let end = chunk[start...].firstIndex(of: 10) ?? chunk.endIndex
                    if line.count + end - start > 1024 * 1024 { oversized = true }
                    if !oversized { line.append(chunk[start..<end]) }
                    if end == chunk.endIndex { break }
                    if !oversized { cursor.pending.consume(line, thread: thread, turn: turn) }
                    line.removeAll(keepingCapacity: true)
                    oversized = false
                    start = end + 1
                    cursor.offset = position + UInt64(start)
                }
                position += UInt64(chunk.count)
            }
        } catch { return cursor.pending.state }
        cursors[thread] = cursor
        // A writer may pause before the newline. Show complete JSON now but
        // re-read that last line on append instead of committing a partial record.
        if !oversized && !line.isEmpty { cursor.pending.consume(line, thread: thread, turn: turn) }
        return cursor.pending.state
    }
}

private struct PendingRequests {
    private var calls = [String: SessionState]()
    private var waitingOnApproval = false
    private var ended = false
    var state: SessionState? {
        waitingOnApproval || calls.values.contains(.approval) ? .approval : calls.values.first
    }

    private mutating func requestApproval(_ id: String) {
        waitingOnApproval = false
        calls[id] = .approval
    }

    private static func identifier(_ value: Any?) -> String? {
        if let string = value as? String, !string.isEmpty { return string }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.stringValue }
        return nil
    }

    mutating func consume(_ line: Data, thread: String, turn: String) {
        guard !ended, !line.isEmpty else { return }
        let prefix = String(decoding: line.prefix(256), as: UTF8.self)
        guard !prefix.contains(#""type":"token_count""#), !prefix.contains(#""type":"item_completed""#),
              prefix.contains("event_msg") || prefix.contains("function_call") ||
              prefix.contains("custom_tool_call") || prefix.contains("\"method\""),
              let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if let method = record["method"] as? String, let params = record["params"] as? [String: Any] {
            guard params["threadId"] as? String == thread,
                  (params["turnId"] as? String ?? turn) == turn else { return }
            // A status flag and its matching RPC can describe the same prompt.
            // Once the request is known, track it by ID rather than double-counting.
            if method == "thread/status/changed", let status = params["status"] as? [String: Any] {
                let flags = status["activeFlags"] as? [String] ?? []
                waitingOnApproval = status["type"] as? String == "active" &&
                    flags.contains("waitingOnApproval") && !calls.values.contains(.approval)
            } else if method == "serverRequest/resolved", let id = Self.identifier(params["requestId"]) {
                calls["rpc:" + id] = nil
            } else if let id = Self.identifier(record["id"]) {
                switch method {
                case "item/commandExecution/requestApproval", "item/fileChange/requestApproval",
                     "item/permissions/requestApproval", "mcpServer/elicitation/request":
                    requestApproval("rpc:" + id)
                case "item/tool/requestUserInput", "tool/requestUserInput":
                    let questions = params["questions"] as? [[String: Any]] ?? []
                    let choices = questions.contains { ($0["options"] as? [Any])?.isEmpty == false }
                    if choices { requestApproval("rpc:" + id) }
                    else { calls["rpc:" + id] = .input }
                default: break
                }
            }
            return
        }
        guard let event = record["payload"] as? [String: Any], let type = event["type"] as? String,
              (event["thread_id"] as? String ?? thread) == thread else { return }
        let kind = record["type"] as? String
        if let id = event["turn_id"] as? String, id != turn {
            if kind == "event_msg" && type == "task_started" { finish() }
            return
        }
        if kind == "event_msg", type == "task_complete" || type == "turn_aborted" {
            finish()
            return
        }
        guard let id = ["call_id", "request_id", "id", "approval_id", "elicitation_id"]
            .compactMap({ Self.identifier(event[$0]) }).first else { return }
        switch (kind, type) {
        case ("response_item", "function_call"), ("response_item", "custom_tool_call"):
            switch event["name"] as? String {
            case "request_user_input": calls[id] = .input
            case "request_permissions": requestApproval(id)
            default: break
            }
        case ("event_msg", "request_user_input"): calls[id] = .input
        case ("event_msg", "exec_approval_request"), ("event_msg", "apply_patch_approval_request"),
             ("event_msg", "request_permissions"), ("event_msg", "elicitation_request"):
            requestApproval(id)
        case ("response_item", "function_call_output"), ("response_item", "custom_tool_call_output"),
             ("event_msg", "exec_command_begin"), ("event_msg", "exec_command_end"),
             ("event_msg", "patch_apply_begin"), ("event_msg", "patch_apply_end"),
             ("event_msg", "request_user_input_response"), ("event_msg", "elicitation_response"),
             ("event_msg", "elicitation_abandoned"), ("event_msg", "request_permissions_response"),
             ("event_msg", "exec_approval_response"), ("event_msg", "apply_patch_approval_response"):
            calls[id] = nil
        default: break
        }
    }

    private mutating func finish() {
        ended = true
        waitingOnApproval = false
        calls.removeAll()
    }
}
