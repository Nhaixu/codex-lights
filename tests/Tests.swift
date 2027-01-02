import AppKit
import Foundation
import SQLite3

@main
struct Tests {
    static func testVisibility() {
        func item(_ state: SessionState) -> Session {
            Session(id: state.rawValue, name: state.rawValue, project: "", state: state, time: Date())
        }
        let blocked = item(.input), unread = item(.completed)
        precondition(Light.allCases == [.done, .attention])
        var panel = PanelVisibility()
        precondition(panel.update(items: [], unreadAvailable: false) == .unchanged)
        precondition(panel.update(items: [], unreadAvailable: true) == .hide)
        precondition(panel.update(items: [], unreadAvailable: true) == .unchanged)
        precondition(panel.update(items: [blocked], unreadAvailable: false) == .show)
        precondition(panel.update(items: [blocked, unread], unreadAvailable: true) == .unchanged)
        precondition(panel.update(items: [unread], unreadAvailable: true) == .unchanged)
        precondition(panel.update(items: [], unreadAvailable: false) == .unchanged)
        precondition(panel.update(items: [], unreadAvailable: true) == .hide)
        precondition(panel.update(items: [unread], unreadAvailable: true) == .show)
        precondition(panel.update(items: [], unreadAvailable: true) == .hide)
        precondition(panel.update(items: [blocked], unreadAvailable: true) == .show)
        print("PASS  two lights, hidden at zero, attention and unread, unavailable read state")

        var hidden = PanelVisibility(manuallyHidden: true)
        precondition(hidden.update(items: [blocked], unreadAvailable: true) == .unchanged)
        precondition(hidden.update(items: [], unreadAvailable: true) == .unchanged)
        precondition(hidden.update(items: [unread], unreadAvailable: true) == .unchanged)
        precondition(hidden.update(items: [blocked], unreadAvailable: false) == .unchanged)
        var resumed = PanelVisibility()
        precondition(resumed.update(items: [unread], unreadAvailable: true) == .show)
        precondition(resumed.update(items: [], unreadAvailable: true) == .hide)
        precondition(resumed.update(items: [blocked], unreadAvailable: true) == .show)
        print("PASS  manual hide survives zero, new tasks and partial reads until automatic visibility resumes")
    }

    @MainActor static func testCombinedMenu() {
        let model = Dashboard(), now = Date()
        func item(_ id: String, _ state: SessionState) -> Session {
            Session(id: id, name: id, project: "", state: state, time: now)
        }
        let done = [item("a", .completed), item("b", .completed), item("c", .completed)]
        let pending = [item("d", .input), item("e", .approval)]
        precondition(model.menuLights.totalText == "—")
        model.applySessions(.success((pending, false)), at: now)
        precondition(model.menuLights.totalText == "—" && model.menuLights.taskLight == .attention)
        precondition(model.menuGroups.map(\.tasks) == [pending])
        model.applySessions(.success(([done[0], pending[0], done[1], pending[1], done[2]], true)), at: now)
        model.filter = .done
        precondition(model.visible == done && model.lights == [.done, .attention])
        precondition(model.menuGroups.map(\.tasks) == [pending, done])
        precondition(model.menuLights.totalText == "5" && model.menuLights.taskLight == .attention)
        precondition(model.menuTaskSummary == "待处理 2 · 已完成未读 3")
        model.applySessions(.failure(ReadFailure.locked), at: now)
        precondition(model.menuLights.totalText == "5" && !model.menuLights.staleLights.isEmpty)
        model.applySessions(.success((pending, true)), at: now)
        precondition(model.menuLights.totalText == "2" && model.menuLights.taskLight == .attention)
        let pair = Array(done.prefix(2))
        model.applySessions(.success((pair, true)), at: now)
        precondition(model.menuLights.totalText == "2" && model.menuLights.taskLight == .done)
        precondition(model.menuGroups.map(\.tasks) == [pair])
        model.applySessions(.success(([], true)), at: now)
        precondition(model.menuLights.totalText == "0" && model.menuLights.taskLight == .done)
        precondition(model.menuGroups.isEmpty && model.menuLights.staleLights.isEmpty)
        let menu = MenuLights(unread: 9, attention: 1, remaining: 100)
        let edge = menu.segment(.tasks).width
        precondition(menu.totalText == "10" && edge == menu.segment(.quota).x)
        precondition(menu.target(at: edge - 1) == .tasks && menu.target(at: edge) == .quota)
        print("PASS  combined menu count, priority, groups, floating filter and quota boundary")
    }

    static func testPosition() throws {
        let display = CGRect(x: -1600, y: 90, width: 1600, height: 860)
        let bar = CGRect(x: -1592, y: 96, width: 38, height: 106)
        let position = PanelPosition(display: "external", frame: bar, visible: display)
        let data = try PropertyListSerialization.data(fromPropertyList: position.stored, format: .binary, options: 0)
        let preferences = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let restored = PanelPosition(stored: preferences)!
        precondition(restored == position)
        let expanded = CGSize(width: 312, height: 369)
        precondition(display.contains(restored.frame(size: expanded, in: display)))
        precondition(restored.frame(size: bar.size, in: display) == bar)
        let smaller = CGRect(x: 0, y: 0, width: 1024, height: 700)
        precondition(smaller.contains(restored.frame(size: bar.size, in: smaller)))
        let movedScreen = display.offsetBy(dx: 1600, dy: -90)
        precondition(restored.frame(size: bar.size, in: movedScreen) == bar.offsetBy(dx: 1600, dy: -90))
        let list = CGRect(x: -420, y: 330, width: 312, height: 194)
        let fromList = PanelPosition(display: "external", frame: list, visible: display)
        let compact = fromList.frame(size: bar.size, in: display)
        precondition(compact.maxX == list.maxX && compact.maxY == list.maxY)
        precondition(PanelPosition(stored: nil) == nil)
        precondition(PanelPosition(stored: ["display": "test", "right": 12, "top": Double.nan]) == nil)
        print("PASS  position restore, screen changes, edge clamping, compact/expanded anchor and invalid data")
    }

    static func testPace(_ now: Date) {
        func pace(_ remaining: Int, elapsed: Double = 60, age: Double = 0) -> QuotaPace {
            let recorded = now.addingTimeInterval(-age)
            let reset = recorded.addingTimeInterval((168 - elapsed) * 3600)
            return QuotaWindow(minutes: 10080, remaining: remaining, reset: reset).pace(recorded: recorded, now: now)
        }
        precondition(pace(40) == .early(now.addingTimeInterval(40 * 3600)))
        precondition(pace(76) == .enough && pace(100) == .enough)
        precondition(pace(0) == .empty && pace(55, elapsed: 0.25) == .tooSoon)
        precondition(pace(40, age: 3800) == .stale)
        print("PASS  weekly pace, exhausted, insufficient and stale records")
    }

    static func testPaceProfile(_ now: Date) {
        let t = now.timeIntervalSince1970
        let reset = t + 96 * 3600
        let zone = TimeZone(secondsFromGMT: 8 * 3600)!
        let history = (0..<72).map { i in
            WeeklyPoint(time: t - Double(72 - i) * 3600, reset: reset + Double(i % 3), left: 100 - i)
        }
        let point = WeeklyPoint(time: t, reset: reset, left: 28)
        let profile = PaceProfile(history: history, point: point, timezone: zone)!
        let uniform = profile.prediction()
        precondition(abs(uniform.estimate!.timeIntervalSince(now) - 28*3600) < 1)
        precondition(abs(profile.consumption(hours: 24) - 24) < 0.01)
        precondition(uniform.direction == "平稳")
        let future = WeeklyPoint(time: t+300, reset: reset, left: 1)
        let replay = PaceProfile(history: history + [future], point: point, timezone: zone)
        precondition(replay?.prediction() == uniform)
        precondition(PaceProfile(history: Array(history.suffix(12)), point: point) == nil)
        let burst = WeeklyPoint(time: t, reset: reset, left: 20)
        let fast = PaceProfile(history: history, point: burst, timezone: zone)!.prediction()
        precondition(fast.direction == "加快" && fast.sustained! < fast.estimate!)
        precondition(fast.lower == fast.sustained && fast.upper == fast.usual)
        let window = QuotaWindow(minutes: 10080, remaining: 20, reset: Date(timeIntervalSince1970: reset))
        precondition(window.pace(recorded:now, now:now, profile:fast) == .early(fast.estimate!))
        precondition(window.pace(recorded:now, now:now, profile:uniform) == window.pace(recorded:now, now:now))
        precondition(window.pace(recorded:now, now:now.addingTimeInterval(3601), profile:fast) == .stale)
        let restarted = WeeklyPoint(time:t,reset:t+166*3600,left:98)
        let fresh = PaceProfile(history:history, point:restarted)
        precondition(fresh != nil && fresh?.recent == nil)
        let short = QuotaWindow(minutes:300,remaining:20,reset:window.reset)
        precondition(!fast.matches(short, at:now))
        let evening = (0..<72).map { i in
            WeeklyPoint(time:t-Double(72-i)*3600, reset:reset, left:100-24*(i/24)-2*min(12,i%24))
        }
        let regular = PaceProfile(history:evening, point:point, timezone:zone)!
        precondition(regular.consumption(hours:12) > 12)
        print("PASS  hourly rhythm, sustained burst, exact sample matching, no look-ahead, sparse history and reset")
    }

    static func testPaceLog(home: URL, log: URL, now: Date) async throws {
        let history = UsageHistory(home:home)
        let iso = ISO8601DateFormatter()
        let reset = Int(now.timeIntervalSince1970) + 96*3600
        let lines = (0..<72).map { i in
            let stamp = iso.string(from:now.addingTimeInterval(-Double(72-i)*3600))
            return """
            {"type":"event_msg","timestamp":"\(stamp)","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","primary":{"window_minutes":10080,"used_percent":\(i),"resets_at":\(reset)}}}}
            """
        }
        try (lines.joined(separator:"\n") + "\n").write(to:log,atomically:true,encoding:.utf8)
        let point = WeeklyPoint(time:now.timeIntervalSince1970, reset:Double(reset), left:28)
        let usage = try await history.read(at:now)
        let forecast = await history.estimate(for:point)
        precondition(usage.total == 0 && forecast?.direction == "平稳")
        try Data("broken\n".utf8).write(to:log,options:.atomic)
        _ = try await history.read(at:now)
        let removed = await history.estimate(for:point)
        precondition(removed == nil)
        print("PASS  weekly samples without token deltas, no charges, file replacement removes stale history")
    }

    @MainActor static func testRecoveryHistory(home: URL, log: URL, earlier: URL, now: Date) async throws {
        let iso = ISO8601DateFormatter()
        let restored = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60 - 7200 + 8)
        let previous = restored.addingTimeInterval(-9000)
        let cycle = restored.addingTimeInterval(7 * 86400)
        func sample(_ time: Date, _ left: Int, _ reset: Date, id: String = "codex") -> String {
            """
            {"type":"event_msg","timestamp":"\(iso.string(from: time))","payload":{"type":"token_count","rate_limits":{"limit_id":"\(id)","secondary":{"window_minutes":10080,"used_percent":\(100-left),"resets_at":\(Int(reset.timeIntervalSince1970))}}}}
            """ + "\n"
        }
        let short = sample(restored.addingTimeInterval(-1), 95, restored.addingTimeInterval(300))
            .replacingOccurrences(of: "10080", with: "300")
        let after = short + sample(restored, 100, cycle) + sample(restored.addingTimeInterval(20), 99, cycle)
            + sample(now, 93, cycle)
        try after.write(to: log, atomically: true, encoding: .utf8)
        try sample(previous, 50, restored.addingTimeInterval(86400)).write(to: earlier, atomically: true, encoding: .utf8)
        let model = Dashboard()
        model.applyQuota(SessionReader(home: home).quota(at: now), at: now)
        precondition(model.remaining == 93 && model.quotaRecovery == nil)
        let history = UsageHistory(home: home)
        model.trend = try await history.read(at: now)
        precondition(model.quotaRecovery == restored && model.remaining == 93 && model.trend?.total == 0)
        let checked = try await UsageHistory(home: home).read(at: now)
        precondition(checked.quotaRecovery == restored)
        precondition(checked.weeklyRecoveries == [restored])
        let expired = try await history.read(at: restored.addingTimeInterval(86400))
        precondition(expired.quotaRecovery == nil)
        for baseline in ["", sample(previous, 50, restored), sample(previous, 50, cycle, id: "other"),
                         sample(restored.addingTimeInterval(-86400), 50, cycle)] {
            try baseline.write(to: earlier, atomically: true, encoding: .utf8)
            let normal = try await UsageHistory(home: home).read(at: now)
            precondition(normal.quotaRecovery == nil)
            precondition(normal.weeklyRecoveries.isEmpty)
        }
        print("PASS  restart at 93%, cross-session 50 to 100, same-minute use, expiry, missing baseline and regular reset")
    }

    static func testQuotaTrend(home: URL, log: URL, other: URL, now: Date) async throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let iso = ISO8601DateFormatter()
        func at(_ days: Int) -> Date {
            calendar.date(byAdding: .day, value: -days, to: today)!.addingTimeInterval(3600)
        }
        func sample(_ time: Date, _ left: Int, duration: Int = 10080, offset: Int = 3600) -> String {
            let reset = Int(time.timeIntervalSince1970) + offset
            return """
                {"type":"event_msg","timestamp":"\(iso.string(from: time))","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","primary":{"window_minutes":\(duration),"used_percent":\(100-left),"resets_at":\(reset)}}}}
                """ + "\n"
        }
        let history = UsageHistory(home: home)
        let day = at(17)
        let lines = sample(at(30), 50) + sample(at(29), 0) + sample(at(28), 100, duration: 300)
            + sample(day, 50) + sample(day.addingTimeInterval(50), 63)
            + sample(at(2), 9) + sample(at(2).addingTimeInterval(20), 55) + sample(at(2).addingTimeInterval(40), 48)
        try lines.write(to: log, atomically: true, encoding: .utf8)
        let invalid = sample(at(15), 100, offset: 0) + sample(at(16), 100, offset: 700000)
            + sample(at(18), 88).replacingOccurrences(of: "codex", with: "other")
        try (invalid + sample(day.addingTimeInterval(20), 100)).write(to: other, atomically: true, encoding: .utf8)
        let first = try await history.read(at: now)
        precondition(first.total == 0 && first.quotaRecovery == nil && first.days.count == 30)
        precondition(first.days.compactMap(\.quota).count == 3)
        precondition(first.days[0].quota?.last.left == 0 && first.days[1].quota == nil)
        let recovered = first.days[12].quota!
        precondition(recovered.minimum == 50 && recovered.maximum == 100 && recovered.last.left == 63)
        precondition(recovered.rise?.restored == true && recovered.rise?.previous.left == 50)
        precondition(recovered.rise?.current.time == day.timeIntervalSince1970 + 20)
        let rise = first.days[27].quota!
        precondition(rise.minimum == 9 && rise.maximum == 55 && rise.last.left == 48 && rise.rise?.restored == false)
        let full = WeeklyPoint(time: 120, reset: 600000, left: 100)
        let expiring = WeeklyPoint(time: 60, reset: 120, left: 5)
        let jitter = WeeklyPoint(time: 100, reset: 600001, left: 99)
        precondition(DailyQuota(samples: [full], previous: expiring)?.rise?.restored == false)
        precondition(DailyQuota(samples: [full], previous: jitter)?.rise == nil)
        precondition(DailyQuota(samples: [full], previous: nil)?.rise == nil)
        let repeated = try await history.read(at: now)
        precondition(repeated == first)
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(sample(at(2).addingTimeInterval(60), 40).utf8))
        try handle.close()
        let updated = try await history.read(at: now)
        precondition(updated.days[27].quota?.last.left == 40)
        try Data().write(to: other, options: .atomic)
        let replaced = try await history.read(at: now)
        precondition(replaced.days[12].quota?.maximum == 63 && replaced.days[12].quota?.rise?.restored == false)
        let tomorrow = try await history.read(at: calendar.date(byAdding: .day, value: 1, to: now)!)
        precondition(tomorrow.days[0].quota == nil && tomorrow.days.compactMap(\.quota).count == 2)
        print("PASS  30-day quota, same-minute recovery across logs, partial increase, gaps, zero, append, replacement and expiry")

        var pick = TrendSelection()
        precondition(pick.active(in: first.days).date == today)
        pick.toggle(first.days[12].date)
        pick.hovered = first.days[0].date
        precondition(pick.active(in: first.days).quota?.last.left == 0)
        pick.hovered = nil
        precondition(pick.active(in: first.days).quota?.last.left == 63)
        precondition(pick.active(in: tomorrow.days).date == first.days[12].date)
        pick.toggle(first.days[12].date)
        precondition(pick.locked == nil && pick.active(in: first.days).date == today)
        pick.toggle(first.days[1].date)
        precondition(pick.active(in: first.days).quota == nil)
        print("PASS  shared chart selection, hover over lock, rollover, deselect and missing date")
    }

    static func testTrend(home: URL, log: URL, now: Date) async throws {
        let history = UsageHistory(home: home)
        let midnight = Calendar.current.startOfDay(for: now)
        func sample(_ total: Int, _ last: Int, _ date: Date) -> String {
            let timestamp = ISO8601DateFormatter().string(from: date)
            return """
                {"timestamp":"\(timestamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\(total)},"last_token_usage":{"total_tokens":\(last)}}}}
                """
        }
        let yesterday = sample(910, 10, midnight.addingTimeInterval(-20))
        let today = sample(940, 30, midnight).replacingOccurrences(of: "Z", with: ".100Z")
        let event = try JSONDecoder().decode(TokenEvent.self, from: Data(today.utf8))
        guard let recorded = event.recorded else { preconditionFailure("Missing fractional ISO 8601 timestamp") }
        precondition(abs(recorded.timeIntervalSince(midnight) - 0.1) < 0.000001)
        let partial = sample(945, 5, now)
        let content = [String(repeating: "x", count: 80000), "broken", yesterday, today, today, partial]
        try content.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let first = try await history.read(at: now)
        precondition(first.days.count == 30 && first.total == 40 && first.partial,
                     "days=\(first.days.count), total=\(first.total), partial=\(first.partial)")
        precondition(first.days[27].tokens == nil && first.days[28].tokens == 10 && first.days[29].tokens == 30)
        precondition(first.days.allSatisfy { $0.quota == nil })
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()
        let second = try await history.read(at: now)
        let again = try await history.read(at: now)
        precondition(second.total == 45 && second == again)
        try (sample(7, 7, now) + "\n").write(to: log, atomically: true, encoding: .utf8)
        let replaced = try await history.read(at: now)
        precondition(replaced.total == 7)
        let expired = try await history.read(at: now.addingTimeInterval(31 * 86400))
        precondition(expired.total == 0)
        print("PASS  30-day trend, missing logs, fork baseline, duplicate, day boundary, append, replace and expiry")
    }

    @MainActor static func testPrices(home: URL, log: URL, now: Date, write: (String, String) -> Void) async throws {
        let prices = ModelPricing(catalog: nil)
        let model = "gpt-6.3-astra"
        precondition(prices.cost(model: "unknown", input: 1, cached: 0, output: 0) == nil)
        precondition(prices.cost(model: model, input: 1, cached: 2, output: 0) == nil)
        precondition(prices.cost(model: model, input: 272000, cached: 100000, output: 1000) == 1.456)
        precondition(prices.cost(model: model, input: 300000, cached: 100000, output: 1000) == 3.34)
        let today = Calendar.current.startOfDay(for: now)
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today)!
        let context = #"{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}"#
        func line(_ total: Int, _ time: Date) -> String {
            let stamp = ISO8601DateFormatter().string(from: time)
            return """
                {"timestamp":"\(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\(total)},"last_token_usage":{"input_tokens":300000,"cached_input_tokens":100000,"output_tokens":1000,"reasoning_output_tokens":500,"total_tokens":301000}}}}
                """
        }
        let lines = [context, line(301000, yesterday), line(602000, today), line(602000, today),
                     context.replacingOccurrences(of: model, with: "unknown"), line(903000, now), ""]
        try lines.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let local = try await UsageHistory(home: home).read(at: now)
        precondition(local.spend.today.text == "$3.34" && local.spend.month.text == "$6.68")
        precondition(local.spend.today.skipped == 1 && CostTotal().text == "—")
        var prior = CostTotal(), current = CostTotal()
        prior.add(1230.71)
        current.add(10)
        let cached = CachedCosts(days: [yesterday: prior, today: current], stamp: now)
        precondition(cached.current(at: now)?.month.text == "$1,240.71")
        precondition(cached.current(at: now.addingTimeInterval(3601)) == nil)
        let mixed = cached.supplement(local)
        precondition(mixed.combined && mixed.today.text == "$3.34" && mixed.month.text == "$1,234.05")
        let fresh = cached.current(at: now)!
        precondition(fresh.days.map(\.date) == local.days.map(\.date) && fresh.days.count == 30)
        precondition(fresh.days[27].cost.text == "—" && fresh.days[29].cost == current)
        var selection = TrendSelection(locked: yesterday)
        precondition(selection.active(in: mixed.days).cost == prior)
        selection.hovered = today
        precondition(selection.active(in: mixed.days).cost == local.spend.today)
        selection.hovered = nil
        precondition(selection.active(in: fresh.days).cost == prior)
        var zero = CostTotal()
        zero.add(0)
        let free = CachedCosts(days: [today: zero], stamp: now).current(at: now)!
        precondition(free.today.text == "$0.00" && free.days[28].cost.dollars == nil)
        print("PASS  daily estimates align with usage, cache fallback, shared selection, missing and zero")
        print("PASS  USD, cache tiers, daily/month totals, no double counts, missing prices and expired snapshot")

        // A just-written cache should stop supplying today as soon as CodexBar exits.
        try FileManager.default.createDirectory(at: home.appendingPathComponent("cost-usage"), withIntermediateDirectories: true)
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let folder = log.deletingLastPathComponent().path.replacingOccurrences(of: "'", with: "''")
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd"
        write("cost-usage/cost-usage.sqlite", """
            DROP TABLE IF EXISTS usage_rows;
            DROP TABLE IF EXISTS files;
            CREATE TABLE files(id INT, home TEXT, updated_at_ms INT, scan_complete INT, mtime_ms INT);
            CREATE TABLE usage_rows(file_id INT, payload TEXT);
            INSERT INTO files VALUES(1,'\(folder)',\(ms),1,\(ms));
            INSERT INTO usage_rows VALUES
              (1,'{"day":"\(date.string(from: yesterday))","pricingModel":"\(model)","pricingMode":"standard","input":0,"cached":0,"output":200000}'),
              (1,'{"day":"\(date.string(from: today))","pricingModel":"\(model)","pricingMode":"standard","input":0,"cached":0,"output":250000}');
            """)
        let history = UsageHistory(home: home, costCache: CostCache(root: home))
        let running = try await history.spend(at: now, codexBarRunning: true)
        let stopped = try await history.spend(at: now, codexBarRunning: false)
        precondition(running.today.text == "$10.00" && running.month.text == "$18.00")
        precondition(stopped.today.text == "$3.34" && stopped.month.text == "$11.34")
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((context + "\n" + line(1204000, now) + "\n").utf8))
        try handle.close()
        let next = try await history.spend(at: now, codexBarRunning: false)
        precondition(next.today.text == "$6.68" && next.month.text == "$14.68")
        print("PASS  quit bypasses fresh cache, preserves prior days and includes new local usage")
    }

    static func testResets(in fixture: URL) throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let posted = ISO8601DateFormatter().string(from: now)
        let later = ISO8601DateFormatter().string(from: now.addingTimeInterval(7200))
        let earlier = ISO8601DateFormatter().string(from: now.addingTimeInterval(-300))
        let post = "https://x.com/thsottiaux/status/123"
        func feed(_ source: ResetSource, _ fields: String) -> ResetFeed? {
            ResetFeed.parse(Data("{\"generated_at\":\"\(posted)\",\(fields)}".utf8), source: source, now: now)
        }
        let plan = feed(.resets, """
            "events":[],"scheduled":{"url":"\(post)","certainty":"announced","announced_at":"\(earlier)","scheduled_for":"\(later)"}
            """)!
        let hint = feed(.signals, """
            "x":{"as_of":"\(posted)","stale":false,"items":[
              {"t":"\(earlier)","resolved":false,"strength":1,"text":"A reset soon?","url":"\(post)"},
              {"t":"\(posted)","resolved":false,"strength":1,"text":"Reset landed.","url":"https://x.com/i/status/124"}]}
            """)!
        let completed = feed(.radar, """
            "events":[{"source_url":"https://x.com/thsottiaux/status/125","credit_kind":"cycle","type":"public-social-confirmed",
                       "confirmation_track":"official","published_at":"\(posted)"}]
            """)!
        let banked = feed(.radar, """
            "events":[{"source_url":"https://x.com/i/status/123","credit_kind":"banked","type":"public-social-confirmed",
                       "confirmation_track":"official","published_at":"\(posted)"}]
            """)!
        let incident = feed(.status, """
            "incidents":[{"name":"Codex unavailable","status":"investigating","updated_at":"\(posted)","id":"abc123"}]
            """)!
        precondition(ResetForecast(feeds: [hint]).signal(at: now)?.kind == .hint)
        precondition(ResetForecast(feeds: [plan, hint]).signal(at: now)?.target == now.addingTimeInterval(7200))
        precondition(ResetForecast(feeds: [plan, hint, banked]).signal(at: now) == nil)
        precondition(ResetForecast(feeds: [incident]).signal(at: now) == nil)
        precondition(ResetNotice.post("https://x.com.example.org/thsottiaux/status/123") == nil)
        precondition(ResetNotice.post("codex://threads/123") == nil)
        let report = ResetForecast(feeds: [plan, hint, completed, incident], checked: now)
        precondition(report.signal(at: now) == nil && ResetAssessment(report: report, now: now).last?.kind == .completed)
        precondition(report.signal(at: now.addingTimeInterval(10801)) == nil)
        precondition(!report.due(at: now.addingTimeInterval(899)) && report.due(at: now.addingTimeInterval(900)))
        precondition(!report.due(at: now.addingTimeInterval(59), manual: true))
        precondition(report.due(at: now.addingTimeInterval(60), manual: true))
        let offline = report.updated(with: [], at: now.addingTimeInterval(900))
        precondition(offline.failed.count == ResetSource.activeSources.count && offline.feed(.resets, at: now) == plan)
        precondition(report.updated(with: [], at: now.addingTimeInterval(21601)).feeds.isEmpty)
        precondition(ResetForecast().availability(.tracker, at: now) == .unchecked)
        precondition(report.availability(.resets, at: now) == .current)
        precondition(report.availability(.resets, at: now.addingTimeInterval(10801)) == .delayed)
        precondition(offline.availability(.resets, at: now) == .cached)
        precondition(offline.availability(.tracker, at: now) == .missing)
        print("PASS  reset source availability, stale feeds and cache fallback")
        let old = ResetNotice(kind: .announced, posted: now.addingTimeInterval(-86400),
                              target: now.addingTimeInterval(-21601), link: URL(string: post)!, author: "Tibo")
        let stale = ResetFeed(source: .resets, updated: now, notices: [old])
        precondition(ResetForecast(feeds: [stale]).signal(at: now) == nil)
        func quota(_ stamp: Date, _ percent: Int, _ seconds: Double) -> QuotaSnapshot {
            QuotaSnapshot(recorded: stamp, windows: [QuotaWindow(minutes: 10080, remaining: percent,
                                                                reset: now.addingTimeInterval(seconds))])
        }
        let before = quota(now.addingTimeInterval(-300), 21, 14400)
        let after = quota(now, 100, 604800)
        let restored = ResetForecast.recovery(from: before, to: after)
        precondition(report.recovery(at: now, observed: restored) == now)
        precondition(ResetForecast(feeds: [plan]).recovery(at: now, observed: restored) == nil)
        precondition(ResetForecast.recovery(from: quota(now.addingTimeInterval(-10), 5, 0), to: after) == nil)
        precondition(ResetForecast.recovery(from: before, to: quota(now, 21, 604800)) == nil)
        let url = fixture.appendingPathComponent("forecast-cache.json")
        ResetReader.save(report, to: url)
        let migrated = ResetReader.cached(from: url)
        precondition(migrated.feeds == report.feeds && migrated.due(at: now))
        ResetReader.save(offline, to: url)
        precondition(ResetReader.cached(from: url) == offline)
        var legacy = offline
        legacy.failed.append(.forecast)
        legacy.feeds.append(ResetFeed(source: .forecast, updated: now, notices: []))
        ResetReader.save(legacy, to: url)
        precondition(ResetReader.cached(from: url) == offline && !ResetSource.activeSources.contains(.forecast))
        try Data("invalid".utf8).write(to: url)
        precondition(ResetReader.cached(from: url).feeds.isEmpty)
        print("PASS  reset schedules, hints, banked exclusions, public vs local recovery, refresh and cache")
    }

    static func testResetSummary() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let link = URL(string: "https://x.com/thsottiaux/status/123")!
        func summary(_ event: ResetNotice?, news: Bool = true) -> ResetSummary {
            ResetSummary(signal: event, now: now, hasNews: news, checking: false)
        }
        let quiet = summary(nil)
        precondition(quiet.status == "暂无预告" && quiet.lead == nil && quiet.url == nil)
        precondition(summary(nil, news: false).status == "预告未知")
        let hint = ResetNotice(kind: .hint, posted: now, target: nil, link: link, author: "Tibo")
        precondition(summary(hint).status == "有新线索" && summary(hint).lead == "Tibo 发布相关动态")
        let deadline = now.addingTimeInterval(3000)
        let scheduled = ResetNotice(kind: .announced, posted: now, target: deadline, link: link,
                                    author: "Tibo", isDeadline: true)
        precondition(summary(scheduled).lead == QuotaWindow.stamp(deadline) + " 前")
        precondition(summary(scheduled).url == link && summary(scheduled).source == "Tibo")
        let past = ResetNotice(kind: .announced, posted: now.addingTimeInterval(-7200), target: now,
                               link: link, author: "Tibo")
        precondition(summary(past).pending && summary(past).status.contains("待确认"))
        let complete = ResetNotice(kind: .completed, posted: now, target: nil, link: link, author: "Tibo")
        let done = summary(complete)
        precondition(done.status == "暂无预告" && done.lead == nil && done.url == nil && done.source == nil)
        let rolling = ResetNotice(kind: .rolling, posted: now.addingTimeInterval(-300), target: nil, link: link, author: "Tibo")
        func assess(_ notices: [ResetNotice], observed: Date? = nil) -> ResetAssessment {
            let feed = ResetFeed(source: .tracker, updated: now, notices: notices)
            return ResetAssessment(report: ResetForecast(feeds: [feed]), now: now, observed: observed)
        }
        precondition(assess([rolling]).signal == rolling)
        let recovered = assess([rolling], observed: now)
        precondition(recovered.signal == nil && recovered.restored == now && recovered.last == nil)
        let pastOnly = assess([rolling, complete])
        precondition(pastOnly.signal == nil && pastOnly.last == complete && pastOnly.restored == nil)
        let duplicate = ResetNotice(kind: .rolling, posted: now, target: nil, link: link, author: "Tibo")
        precondition(assess([duplicate, complete]).signal == nil)
        let history = assess([rolling, complete], observed: now)
        precondition(history.signal == nil && history.last == complete && history.restored == now)
        let prior = ResetNotice(kind: .completed, posted: now.addingTimeInterval(-600), target: nil, link: link, author: "Tibo")
        for notice in [hint, scheduled] {
            let next = assess([prior, notice], observed: now.addingTimeInterval(-500))
            precondition(next.signal == notice && next.last == prior && next.restored != nil)
            precondition(summary(next.signal).lead == summary(notice).lead)
        }
        print("PASS  compact forecasts, pending delivery, completed history and subsequent notices")
    }

    static func testResetCountdown() {
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        let week = QuotaWindow(minutes: 10080, remaining: 95, reset: reset)
        func label(_ seconds: Int) -> String {
            week.resetLabel(at: reset.addingTimeInterval(-Double(seconds)))
        }
        precondition(label(6 * 86400 + 14 * 3600 + 1800) == "6 天 14 小时后重置")
        precondition(label(86400) == "1 天 0 小时后重置")
        precondition(label(86399) == "23 小时 59 分钟后重置")
        precondition(label(3600) == "1 小时 0 分钟后重置")
        precondition(label(3599) == "59 分钟后重置" && label(3539) == "58 分钟后重置")
        precondition(label(60) == "1 分钟后重置" && label(59) == "即将重置")
        precondition(label(0) == "等待重置确认")
        print("PASS  regular quota countdown, minute changes and reset boundaries")
    }

    @MainActor static func testLocalConfirmation() {
        let iso = ISO8601DateFormatter()
        let now = iso.date(from: "2026-12-30T01:56:32Z")!
        let posted = iso.date(from: "2026-12-29T00:58:05Z")!
        let day = DateInterval(start: iso.date(from: "2026-12-29T08:00:00Z")!, duration: 86400)
        let url = URL(string: "https://x.com/thsottiaux/status/123")!
        let last = ResetNotice(kind: .completed, posted: posted.addingTimeInterval(-3500), target: nil, link: url, author: "Tibo")
        let notice = ResetNotice(kind: .announced, posted: posted, target: nil, link: url, author: "Tibo", estimatedDay: day)
        func assess(_ dates: [Date], extra: [ResetNotice] = [], at time: Date = now) -> ResetAssessment {
            let feed = ResetFeed(source: .tracker, updated: time, notices: [last, notice] + extra)
            return ResetAssessment(report: ResetForecast(feeds: [feed]), now: time, weeklyRecoveries: dates)
        }
        let model = Dashboard()
        func sample(_ minutes: Int, _ left: Int, _ time: Date, _ reset: Date) {
            let window = QuotaWindow(minutes: minutes, remaining: left, reset: reset)
            model.applyQuota(QuotaSnapshot(recorded: time, windows: [window]), at: time)
        }
        sample(300, 20, now.addingTimeInterval(-90), now.addingTimeInterval(3600))
        sample(300, 100, now.addingTimeInterval(-80), now.addingTimeInterval(7200))
        precondition(model.weeklyRecoveries.isEmpty && assess(model.weeklyRecoveries).signal == notice)
        sample(10080, 91, now.addingTimeInterval(-60), now.addingTimeInterval(518400))
        sample(10080, 100, now, now.addingTimeInterval(604800))
        let matched = assess(model.weeklyRecoveries)
        precondition(matched.signal == nil && matched.tibo == nil && matched.restored == now && matched.last == last)
        precondition(ResetSummary(signal: matched.signal, now: now, hasNews: matched.hasNews, checking: false).status == "暂无预告")
        precondition(assess([posted.addingTimeInterval(2200)]).signal == notice)
        precondition(assess([day.end], at: day.end).signal == notice)
        precondition(assess([day.start], at: day.end.addingTimeInterval(1)).signal == nil)
        let next = ResetNotice(kind: .announced, posted: now.addingTimeInterval(1), target: nil,
                               link: URL(string: "https://x.com/thsottiaux/status/456")!, author: "Tibo")
        let newer = assess([now], extra: [next], at: now.addingTimeInterval(2))
        precondition(newer.signal == next && newer.tibo == next && newer.restored == now)
        print("PASS  weekly only, forecast window, public history, expired legacy delivery and newer announcement")
    }

    static func testResetStatistics() {
        let iso = ISO8601DateFormatter()
        let now = iso.date(from: "2026-12-30T02:10:00Z")!
        func point(_ stamp: String) -> WeeklyPoint {
            let value = iso.date(from: stamp)!.timeIntervalSince1970
            return WeeklyPoint(time: value, reset: value + 604800, left: 100)
        }
        func statsFor(_ points: [WeeklyPoint]) -> ResetStatistics {
            let rises = points.map { point in
                DailyQuota.Rise(previous: WeeklyPoint(time: point.time - 60, reset: point.reset - 1800, left: 81),
                                current: point)!
            }
            return ResetStatistics(rises: rises, now: now)
        }
        let first = point("2026-11-30T16:00:00Z")
        let week = point("2026-12-23T16:00:00Z")
        let latest = point("2026-12-30T01:56:00Z")
        let duplicate = WeeklyPoint(time: latest.time + 40, reset: latest.reset + 2, left: 100)
        let outside = point("2026-11-30T15:59:59Z")
        let future = point("2026-12-30T03:00:00Z")
        let stats = statsFor([duplicate, future, latest, first, week, week])
        precondition(stats.week == 2 && stats.month == 3)
        precondition(stats.averageDays == (latest.time - first.time) / 2 / 86400)
        let previous = now.addingTimeInterval(-26 * 3600)
        precondition(stats.elapsed(publicReset: previous) == "14 分钟")
        let empty = statsFor([outside, future])
        precondition(empty.month == 0 && empty.week == 0 && empty.averageDays == nil)
        precondition(empty.elapsed(publicReset: previous) == "1 天 2 小时")
        precondition(empty.elapsed(publicReset: nil) == "暂无记录")
        let single = statsFor([point("2026-12-23T15:59:59Z")])
        precondition(single.week == 0 && single.month == 1 && single.averageDays == nil)
        precondition(single.elapsed(publicReset: now) == "6 天 10 小时")
        let before = WeeklyPoint(time: first.time - 3600, reset: first.reset - 86400, left: 60)
        let edge = UsageTrend(days: [UsageDay(date: Date(timeIntervalSince1970: first.time), tokens: 8,
                                             quota: DailyQuota(samples: [first], previous: nil))],
                              partial: false, quotaRecovery: nil,
                              precedingQuota: DailyQuota(samples: [before], previous: nil))
        precondition(edge.statisticalRecoveries.map(\.current) == [first] && edge.weeklyRecoveries.isEmpty && edge.total == 8)
        precondition(stats.days.count == 30 && stats.entries.values.flatMap { $0 }.count == stats.month)
        precondition(stats.entries[stats.days[0]]?.first?.interval == nil)
        precondition(stats.entries[stats.days[23]]?.count == 1 && stats.entries[stats.days[28]] == nil)
        let twice = statsFor([latest, duplicate, point("2026-12-29T18:36:00Z")])
        precondition(twice.entries[twice.days[29]]?.count == 2 && twice.lastEntry?.change == "81% → 100%")
        precondition(twice.lastEntry?.gap == "距上次重置 7 小时 20 分钟")
        print("PASS  Beijing 7/30 day boundaries, unique weekly resets, interval mean and local-first elapsed")
    }

    static func testResetDates() throws {
        let iso = ISO8601DateFormatter()
        let now = iso.date(from: "2026-12-29T00:58:05Z")!
        let link = "https://x.com/thsottiaux/status/123"
        let xml = """
        <rss><channel><item><pubDate>Tue, 29 Dec 2026 00:58:05 GMT</pubDate>
        <category>Codex · Announced</category>
        <description>Announced: “We will reset again tomorrow”. Not a completed reset. Original post: \(link)</description>
        </item></channel></rss>
        """
        let feed = ResetFeed.parse(Data(xml.utf8), source: .tracker, now: now)!
        let bytes = try JSONEncoder().encode(ResetForecast(feeds: [feed]))
        let report = try JSONDecoder().decode(ResetForecast.self, from: bytes)
        let signal = report.signal(at: now)!
        let summary = ResetSummary(signal: signal, now: now, hasNews: true, checking: false)
        precondition(summary.lead == "预计 12月29日～12月30日" && !summary.pending && signal.target == nil)
        precondition(ResetSummary.beijingRange(signal.estimatedDay!, includeTime: true) == "12月29日 16:00～12月30日 16:00")
        precondition(ResetAssessment(report: report, now: now).signal == signal)
        let undated = ResetNotice(kind: .announced, posted: now.addingTimeInterval(1), target: nil,
                                  link: signal.link, author: signal.author)
        let duplicate = ResetFeed(source: .radar, updated: now, notices: [undated])
        let combined = ResetForecast(feeds: [duplicate, feed])
        precondition(combined.signal(at: now)?.estimatedDay == signal.estimatedDay)
        let json = """
        {"generated_at":"2026-12-29T00:58:05Z","events":[],"scheduled":{"url":"\(link)",
        "announced_at":"2026-12-29T00:58:05Z","certainty":"announced","day":"2026-12-31"}}
        """
        let scheduled = ResetFeed.parse(Data(json.utf8), source: .resets, now: now)!.notices[0]
        precondition(ResetSummary.beijingRange(scheduled.estimatedDay!) == "12月31日～1月1日")
        func estimate(_ text: String, _ date: String? = nil, author: String = "Tibo") -> DateInterval? {
            ResetNotice.estimateDay(in: text, day: date, posted: now, author: author)
        }
        precondition(estimate("Reset today")?.start == iso.date(from: "2026-12-28T08:00:00Z"))
        precondition(estimate("Reset tomorrow UTC")?.start == iso.date(from: "2026-12-30T00:00:00Z"))
        precondition(estimate("", "2027-03-14")?.duration == 23 * 3600)
        precondition(estimate("", "2027-07-01")?.start == iso.date(from: "2027-07-01T07:00:00Z"))
        precondition(estimate("", "2027-02-29") == nil && estimate("Reset soon") == nil)
        precondition(estimate("Reset tomorrow", author: "X") == nil)
        print("PASS  Beijing reset date range, cache, year boundary, DST and date-only notice")
    }

    static func testDateFirstReset() throws {
        let iso = ISO8601DateFormatter()
        let posted = iso.date(from: "2026-12-31T05:36:44Z")!
        let now = iso.date(from: "2026-12-31T08:12:00Z")!
        let xml = """
        <rss><channel><item><pubDate>Thu, 31 Dec 2026 05:36:44 GMT</pubDate>
        <category>Codex · Announced</category>
        <description>Announced: “Tomorrow = Reset”. Not a completed reset. Original post: https://x.com/thsottiaux/status/2138509638547222619</description>
        </item></channel></rss>
        """
        let feed = ResetFeed.parse(Data(xml.utf8), source: .tracker, now: now)!
        let cached = try JSONEncoder().encode(ResetForecast(feeds: [feed]))
        let report = try JSONDecoder().decode(ResetForecast.self, from: cached)
        let signal = report.signal(at: now)!
        let day = signal.estimatedDay!
        let summary = ResetSummary(signal: signal, now: now, hasNews: true, checking: false)
        precondition(signal.posted == posted && signal.target == nil && !summary.pending)
        precondition(summary.lead == "预计 12月31日～1月1日")
        precondition(ResetSummary.beijingRange(day, includeTime: true) == "12月31日 16:00～1月1日 16:00")
        precondition(!signal.matchesWeeklyRecovery(day.start.addingTimeInterval(-1)))
        precondition(signal.matchesWeeklyRecovery(day.start) && !signal.matchesWeeklyRecovery(day.end))
        precondition(ResetAssessment(report: report, now: now, weeklyRecoveries: [now]).signal == nil)
        func estimate(_ text: String, author: String = "Tibo") -> DateInterval? {
            ResetNotice.estimateDay(in: text, day: nil, posted: posted, author: author)
        }
        for text in ["Tomorrow=Reset", "TOMORROW: RESET", "Tomorrow we will reset", "Tomorrow, we’ll reset"] {
            precondition(estimate(text) == day)
        }
        precondition(estimate("Today = Reset") == estimate("Reset today"))
        precondition(estimate("Tomorrow = Reset UTC") == estimate("Reset tomorrow UTC"))
        precondition(estimate("Tomorrow = Reset", author: "X") == nil)
        for text in ["Tomorrow = No reset", "Tomorrow we won't reset", "Not tomorrow = reset",
                     "Tomorrow = Reset?", "Day after tomorrow = reset", "Tomorrow = reset card",
                     "Tomorrow we will discuss the reset", "Tomorrow is a holiday. Reset soon."] {
            precondition(estimate(text) == nil, text)
        }
        print("PASS  date-first reset, Pacific year boundary, Beijing display, cache, recovery and exclusions")
    }

    static func testTiboPause() throws {
        let posted = ISO8601DateFormatter().date(from: "2026-12-30T01:37:03Z")!
        let post = "https://x.com/thsottiaux/status/2138086935554113935"
        let quote = "OK. We're going, will be propagated by 6pm PST. Last one for a bit, make it count and happy holidays to you all."
        func tracker(_ text: String, link: String = post, category: String = "Completed") -> ResetFeed {
            let xml = """
            <rss><channel><item><pubDate>Wed, 30 Dec 2026 01:37:03 GMT</pubDate>
            <category>Codex · \(category)</category>
            <description>\(category): “\(text)”. Original post: \(link)</description></item></channel></rss>
            """
            return ResetFeed.parse(Data(xml.utf8), source: .tracker, now: posted)!
        }
        let bytes = try JSONEncoder().encode(ResetForecast(feeds: [tracker(quote)]))
        let report = try JSONDecoder().decode(ResetForecast.self, from: bytes)
        let now = posted.addingTimeInterval(1800)
        let check = ResetAssessment(report: report, now: now, weeklyRecoveries: [now])
        precondition(check.tiboPauseURL?.absoluteString == post && check.last?.posted == posted)
        precondition(check.signal == nil && check.restored == now && check.tibo == nil)
        precondition(ResetSummary(signal: check.signal, now: now, hasNews: true, checking: false).status == "暂无预告")
        precondition(!String(decoding: bytes, as: UTF8.self).contains("happy holidays"))
        for feed in [tracker("Reset completed."), tracker("Not the last one for a bit."),
                     tracker("Last one for a bit?"), tracker(quote, link: post.replacingOccurrences(of: "thsottiaux", with: "openai")),
                     tracker(quote, link: "https://x.com/i/status/123"), tracker(quote, category: "Announced"),
                     tracker(quote, category: "Banked")] {
            precondition(ResetAssessment(report: ResetForecast(feeds: [feed]), now: now).tiboPauseURL == nil)
        }
        let json = """
        {"generated_at":"2026-12-30T01:37:03Z","events":[{"credit_kind":"cycle","confirmation_track":"official",
        "type":"public-social-confirmed","published_at":"2026-12-30T01:37:03Z","source_url":"\(post)",
        "summary":"Reset completed. No more resets for now."}]}
        """
        let radar = ResetFeed.parse(Data(json.utf8), source: .radar, now: now)!
        precondition(ResetAssessment(report: ResetForecast(feeds: [radar]), now: now).tiboPauseURL != nil)
        for kind in [ResetNotice.Kind.announced, .hint, .completed, .rolling] {
            let newer = ResetNotice(kind: kind, posted: now, target: nil,
                                    link: URL(string: "https://x.com/thsottiaux/status/456")!, author: "Tibo")
            let update = ResetFeed(source: .radar, updated: now, notices: [newer])
            let result = ResetAssessment(report: ResetForecast(feeds: report.feeds + [update]), now: now)
            precondition(result.tiboPauseURL == nil)
            if kind == .announced || kind == .hint { precondition(result.tibo == newer && result.signal == newer) }
        }
        let later = posted.addingTimeInterval(48 * 3600)
        let refreshed = ResetFeed(source: .tracker, updated: later, notices: report.feeds[0].notices)
        precondition(ResetAssessment(report: ResetForecast(feeds: [refreshed]), now: later).tiboPauseURL == nil)
        print("PASS  Tibo pause, post URL, cache, author, newer notices, expiration and unchanged summary")
    }

    static func testResetSignals() {
        let iso = ISO8601DateFormatter()
        let now = iso.date(from: "2026-12-19T16:00:00Z")!
        let due = iso.date(from: "2026-12-20T00:00:00Z")!
        let url = URL(string: "https://x.com/thsottiaux/status/123")!
        func rss(_ source: ResetSource, _ row: String) -> ResetFeed? {
            let xml = "<rss><channel><item><pubDate>Sat, 19 Dec 2026 05:41:43 GMT</pubDate>\(row)</item></channel></rss>"
            return ResetFeed.parse(Data(xml.utf8), source: source, now: now)
        }
        func tracker(_ text: String, category: String = "Codex · Announced") -> ResetFeed {
            rss(.tracker, "<category>\(category)</category><description>\(text). Not a completed reset. Original post: \(url)</description>")!
        }
        let text = "Reset landing tomorrow by 4pm PST."
        let news = tracker(text)
        precondition(news.notices.first?.estimatedDay == nil)
        precondition(news.notices.first?.target == due && news.notices.first?.isDeadline == true)
        precondition(!news.notices[0].matchesWeeklyRecovery(iso.date(from: "2026-12-19T06:00:00Z")!))
        precondition(news.notices[0].matchesWeeklyRecovery(now))
        precondition(!news.notices[0].matchesWeeklyRecovery(due.addingTimeInterval(6 * 3600)))
        precondition(ResetNotice.deadline(in: "Reset landing tomorrow by 4pm", posted: now) == nil)
        precondition(ResetNotice.deadline(in: "Reset landing tomorrow by 4pm PDT", posted: now) ==
                     iso.date(from: "2026-12-20T23:00:00Z"))
        precondition(tracker("No reset landing tomorrow by 4pm PST").notices.isEmpty)
        precondition(tracker(text, category: "Claude · Announced").notices.isEmpty)
        let signals = ResetFeed.parse(Data("""
          {"x":{"stale":false,"as_of":"2026-12-19T15:59:00Z","items":[
          {"t":"2026-12-19T05:41:43Z","strength":0,"resolved":false,"text":"\(text)","url":"https://x.com/i/status/123"}]}}
          """.utf8), source: .signals, now: now)!
        func assess(_ feeds: [ResetFeed], _ at: Date? = nil) -> ResetAssessment {
            ResetAssessment(report: ResetForecast(feeds: feeds), now: at ?? now)
        }
        precondition(assess([signals]).tibo == nil && assess([signals]).signal?.kind == .hint)
        let direct = assess([signals, news])
        precondition(direct.signal?.kind == .announced && direct.signal?.target == due)
        precondition(direct.tibo?.target == due)
        let excluded = tracker("Banked reset", category: "Codex · Banked")
        precondition(assess([signals, news, excluded]).signal == nil)
        let event = ResetNotice(kind: .announced, posted: news.notices[0].posted, target: now.addingTimeInterval(36*3600),
                                link: url, author: "Tibo")
        let scheduled = ResetFeed(source: .resets, updated: now, notices: [event])
        let tomorrow = assess([scheduled])
        precondition(tomorrow.signal == event)
        let arrived = ResetFeed(source: .tracker, updated: due, notices: news.notices)
        precondition(ResetSummary(signal: assess([arrived], due).signal, now: due, hasNews: true, checking: false).pending)
        let later = due.addingTimeInterval(6*3600)
        let expired = ResetFeed(source: .tracker, updated: later, notices: news.notices)
        precondition(assess([expired], later).signal == nil)
        let reset = ResetNotice(kind: .completed, posted: now.addingTimeInterval(-600), target: nil,
                                link: URL(string: "https://x.com/thsottiaux/status/456")!, author: "Tibo")
        let done = ResetFeed(source: .radar, updated: now, notices: [reset])
        let after = assess([signals, news, done])
        precondition(after.signal == nil && after.last == reset && after.tibo == nil)
        precondition(after.hasNews && after.events.isEmpty)
        let quiet = ResetFeed(source: .resets, updated: now, notices: [])
        let launch = rss(.releases, "<title><![CDATA[Introducing GPT-7.5 with tools]]></title><link>https://openai.com/index/demo/</link>")!
        precondition(launch.release?.name == "GPT-7.5" && assess([quiet,launch]).release == launch.release)
        precondition(assess([done,launch]).release == nil)
        precondition(rss(.releases, "<title>Introducing GPT-7.5</title><link>https://openai.com.example.org/index/a/</link>")?.release == nil)
        let birthday = iso.date(from: "2026-12-09T20:00:00Z")!
        let calendar = assess([ResetFeed(source: .tracker, updated: birthday, notices: [])], birthday)
        precondition(calendar.events == ["OpenAI 周年"])
        precondition(!assess([]).hasNews)
        precondition(!assess([news], now.addingTimeInterval(10801)).hasNews)
        print("PASS  Pacific deadlines, zero-weight hints, time windows, release, holiday, exclusions and expiry")
    }

    @MainActor static func testRetry(reader: SessionReader, now: Date, log: URL, update: String) async throws {
        let model = Dashboard()
        let source = QuotaReader(reader: reader)
        let cutoff = Period.today.cutoff(now)
        let later = now.addingTimeInterval(3)
        let next = later.addingTimeInterval(3)
        model.applySessions(.failure(ReadFailure.locked), at: now)
        model.applyQuota(nil, at: now)
        precondition(model.menuLights.unread == nil && model.remaining == nil && !model.isIdle)
        let tasks = try reader.read(since: cutoff)
        let first = await source.read(at: now)
        model.applySessions(.success(tasks), at: now)
        model.applyQuota(first.snapshot, at: now)
        precondition(model.menuLights.unread == 1 && model.remaining == 41 && !first.cachedIndex)
        let good = model.menuLights

        // Keep a write lock only on the disposable fixture, never on the user's database.
        let state = reader.home.appendingPathComponent("state_5.sqlite")
        var db: OpaquePointer?
        precondition(sqlite3_open_v2(state.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "PRAGMA journal_mode=DELETE; BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
        let failed = Result { try reader.read(since: cutoff) }
        precondition(reader.quota(at: later) == nil)
        for _ in 0..<2 {
            model.applySessions(failed, at: later)
            model.applyQuota(nil, at: later, manual: true)
        }
        precondition(model.items == tasks.items && model.synced == now && model.unreadSynced == now)
        precondition(model.menuLights.unread == 1 && model.menuLights.staleLights.contains(.done))
        precondition(model.remaining == 41 && model.menuLights.staleQuota && model.quota == first.snapshot)
        precondition(model.taskSummary.contains(QuotaWindow.stamp(now)) && model.quotaFreshness!.contains("重试"))
        try update.write(to: log, atomically: true, encoding: .utf8)
        let fromLogs = await source.read(at: later)
        model.applyQuota(fromLogs.snapshot, at: later, cachedIndex: fromLogs.cachedIndex)
        precondition(fromLogs.cachedIndex && model.remaining == 2 && model.quotaRetrying)
        precondition(sqlite3_exec(db, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        let recovered = await source.read(at: next)
        model.applyQuota(recovered.snapshot, at: next, cachedIndex: recovered.cachedIndex)
        model.applySessions(.success(try reader.read(since: cutoff)), at: next)
        precondition(!model.quotaRetrying && model.remaining == 2 && model.menuLights.staleLights.isEmpty)
        precondition(model.synced == next && model.error == nil && model.menuLights.unread == good.unread)

        let red = Session(id: "pending", name: "new", project: "", state: .input, time: next)
        model.applySessions(.success(([red], false)), at: next.addingTimeInterval(3))
        precondition(model.items == [red] + tasks.items && model.unreadSynced == next)
        precondition(model.menuLights.staleLights == [.done] && model.menuLights.attention == 1)
        model.applySessions(.failure(ReadFailure.locked), at: next.addingTimeInterval(6))
        precondition(model.menuLights.staleLights == [.done, .attention] && model.menuLights.attention == 1)
        let changed = Session(id: tasks.items[0].id, name: "ask", project: "", state: .approval, time: next)
        model.applySessions(.success(([changed], false)), at: next.addingTimeInterval(9))
        precondition(model.items == [changed] && model.menuLights.unread == 0)
        model.applySessions(.success(([], true)), at: next.addingTimeInterval(12))
        precondition(model.isIdle && model.menuLights.unread == 0 && model.lights == [.done])
        model.applySessions(.failure(ReadFailure.locked), at: next.addingTimeInterval(15))
        precondition(model.menuLights.unread == 0 && !model.isIdle)
        model.changePeriod(.week)
        precondition(model.menuLights.unread == nil && model.unreadSynced == nil)

        model.applyQuota(first.snapshot, at: next)
        precondition(model.remaining == 2 && model.quotaRetrying)
        let reset = next.addingTimeInterval(60)
        let zero = QuotaSnapshot(recorded: next, windows: [.init(minutes: 300, remaining: 0, reset: reset)])
        model.applyQuota(zero, at: next)
        precondition(model.remaining == 0 && !model.quotaRetrying)
        model.applyQuota(nil, at: next)
        precondition(model.remaining == 0 && model.menuLights.staleQuota)
        model.applyQuota(nil, at: reset)
        precondition(model.remaining == nil)
        print("PASS  SQLite lock, retained rows and counts, live log fallback, partial reads, recovery, zero and expiry")
    }

    static func testApprovalLog(reader: SessionReader, log: URL, thread: String) throws {
        func pending(_ turn: String = "next", offset: Int64 = 0) -> SessionState? {
            reader.pendingRequest(path: log.path, offset: offset, thread: thread, turn: turn)
        }
        func replace(_ text: String) throws {
            try text.write(to: log, atomically: true, encoding: .utf8)
        }
        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: log)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }
        let exec = #"{"type":"event_msg","payload":{"type":"exec_approval_request","turn_id":"next","call_id":"c"}}"#
        let patch = #"{"type":"event_msg","payload":{"type":"apply_patch_approval_request","call_id":"p"}}"#
        let begin = #"{"type":"event_msg","payload":{"type":"exec_command_begin","call_id":"c"}}"#
        let denied = #"{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"p","output":"rejected"}}"#
        let noise = #"{"type":"response_item","payload":{"type":"message","text":""# +
            String(repeating: "x", count: 1_100_000) + #""}}"#
        try replace([exec, noise, ""].joined(separator: "\n"))
        precondition(pending() == .approval) // cold start, request outside the old tail
        try append(patch + "\n" + begin + "\n")
        precondition(pending() == .approval)
        try append(String(denied.prefix(40)))
        precondition(pending() == .approval)
        try append(String(denied.dropFirst(40)) + "\n")
        precondition(pending() == nil)
        try append(exec + "\n")
        precondition(pending() == .approval)
        try append(#"{"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"next"}}"# + "\n")
        precondition(pending() == nil)
        try replace(patch + "\n")
        precondition(pending() == .approval)
        try replace(begin + "\n")
        precondition(pending() == nil)
        try replace(exec + "\n" + patch + "\n" + denied + "\n")
        precondition(pending() == .approval)
        precondition(pending("another", offset: Int64(exec.utf8.count + 1)) == nil)
        print("PASS  approvals across long logs, partial writes, concurrent decisions, stop, replacement and turn offsets")

        let method = #"{"id":7,"method":"item/commandExecution/requestApproval","params":{"threadId":"\#(thread)","turnId":"next"}}"#
        let clear = #"{"method":"serverRequest/resolved","params":{"threadId":"\#(thread)","requestId":7}}"#
        try replace(method.replacingOccurrences(of: thread, with: "another") + "\n" +
                    method.replacingOccurrences(of: "next", with: "old") + "\n")
        precondition(pending() == nil)
        try append(method + "\n")
        precondition(pending() == .approval)
        try append(clear.replacingOccurrences(of: ":7", with: ":8") + "\n")
        precondition(pending() == .approval)
        try append(clear + "\n")
        precondition(pending() == nil)
        let mcp = #"{"type":"event_msg","payload":{"type":"elicitation_request","id":12}}"#
        try append(mcp + "\n")
        precondition(pending() == .approval)
        try append(#"{"type":"event_msg","payload":{"type":"elicitation_abandoned","id":12}}"# + "\n")
        precondition(pending() == nil)
        let waiting = #"{"method":"thread/status/changed","params":{"threadId":"\#(thread)","status":{"type":"active","activeFlags":["waitingOnApproval"]}}}"#
        try append(waiting + "\n")
        precondition(pending() == .approval)
        try append(waiting.replacingOccurrences(of: #""waitingOnApproval""#, with: "") + "\n")
        precondition(pending() == nil)
        try append(waiting + "\n" + method + "\n" + clear + "\n")
        precondition(pending() == nil)
        try append(method + "\n" + waiting + "\n" + clear + "\n")
        precondition(pending() == nil)
        try append(#"{"method":"item/autoApprovalReview/started","params":{"threadId":"\#(thread)","turnId":"next"}}"# + "\n")
        precondition(pending() == nil)
        print("PASS  scoped approvals, status flags, numeric IDs, unrelated results and abandoned MCP requests")
    }

    @MainActor static func testVersionInfo() {
        let menu = NSMenu()
        menu.addItem(.separator())
        for missing in [nil, "", "  \n"] as [String?] {
            menu.addVersionInfo(missing)
            precondition(menu.numberOfItems == 1)
        }
        menu.addVersionInfo(" 2.7.3\n")
        let item = menu.items[1]
        precondition(menu.numberOfItems == 2 && item.title == "Codex Lights 2.7.3")
        precondition(!item.isEnabled && item.action == nil && item.keyEquivalent.isEmpty)
        print("PASS  version menu info, whitespace, missing version and disabled action")
    }

    static func main() async throws {
        testVersionInfo()
        testVisibility()
        testCombinedMenu()
        try testPosition()
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let fixture = base.appendingPathComponent(".build/mock data")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        try testResets(in: fixture)
        testResetSignals()
        try testTiboPause()
        testResetSummary()
        testResetCountdown()
        testLocalConfirmation()
        testResetStatistics()
        try testResetDates()
        try testDateFirstReset()
        let reader = SessionReader(home: fixture)
        precondition(reader.failureState(status: "interrupted", error: #"{"message":"Turn aborted by user"}"#) == nil)
        precondition(reader.failureState(status: "interrupted", error: #"{"codexErrorInfo":"userCancelled"}"#) == nil)
        let now = Date(timeIntervalSince1970: 1_797_499_361)
        try await testDurableHistory(in: fixture, now: now)
        let since = Period.today.cutoff(now)
        let t = Int(since.timeIntervalSince1970)

        func write(_ path: String, _ sql: String) {
            var db: OpaquePointer?
            precondition(sqlite3_open(fixture.appendingPathComponent(path).path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }

        let a = "00000000-0000-4000-8000-000000000001"
        write("state_5.sqlite", """
            DROP TABLE IF EXISTS threads;
            CREATE TABLE threads(id TEXT, name TEXT, cwd TEXT, source TEXT, originator TEXT, archived INT, attached_thread_parent_id TEXT);
            INSERT INTO threads VALUES
            ('\(a)','A','/work/test','vscode','Codex Desktop',0,NULL),
            ('b','B','','vscode','Codex Desktop',0,NULL),
            ('c',NULL,'','vscode','Codex Desktop',0,NULL),
            ('d',NULL,'','vscode','Codex Desktop',0,NULL),
            ('e','E','','vscode','Codex Desktop',1,NULL),
            ('f','F','','subagent','Codex Desktop',0,NULL),
            ('g','G','','vscode','other',0,NULL),
            ('h','H','','vscode','Codex Desktop',0,'b'),
            ('i','I','','vscode','Codex Desktop',0,NULL);
            ALTER TABLE threads ADD COLUMN rollout_path TEXT;
            """)
        func history(_ sql: String) { write("thread_history_1.sqlite", sql) }
        history("""
            DROP TABLE IF EXISTS thread_turns;
            CREATE TABLE thread_turns(thread_id TEXT, rollout_ordinal INT, status TEXT, started_at INT, completed_at INT);
            INSERT INTO thread_turns VALUES
            ('\(a)',1,'inProgress',\(t-61),NULL),
            ('b',1,'inProgress',\(t-300),NULL),('b',2,'completed',\(t-3),\(t)),
            ('c',1,'completed',\(t-20),\(t-1)),
            ('d',1,'inProgress',\(t),NULL),('d',2,'failed',\(t),\(t+1)),
            ('e',1,'inProgress',\(t),NULL),
            ('f',1,'inProgress',\(t),NULL),
            ('g',1,'inProgress',\(t),NULL),
            ('h',1,'inProgress',\(t),NULL),
            ('i',1,'completed',\(t),\(t+1)),('i',2,'interrupted',\(t),\(t+2));
            ALTER TABLE thread_turns ADD COLUMN turn_id TEXT DEFAULT 'first';
            ALTER TABLE thread_turns ADD COLUMN error_json TEXT;
            ALTER TABLE thread_turns ADD COLUMN rollout_byte_offset INTEGER DEFAULT 0;
            DROP TABLE IF EXISTS thread_items;
            CREATE TABLE thread_items(thread_id TEXT,turn_id TEXT,item_id TEXT,item_type TEXT,rollout_ordinal INT,created_at_ms INT,item_json TEXT);
            """)

        func setUnread(_ ids: [String]) {
            let state: [String: Any] = [
                "version": 1,
                "unreadByIdentity": ["account": ["local:test": ids, "durable:remote": ["b"]]]
            ]
            let json = String(decoding: try! JSONSerialization.data(withJSONObject: state), as: UTF8.self)
            write(".codex-global-state.sqlite", """
                CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT);
                INSERT OR REPLACE INTO settings VALUES ('electron-thread-read-state-v1','\(json)');
                """)
        }
        func today() throws -> [Session] { try reader.read(since: since).items }
        setUnread(["b","c","d","e","f","h","i"])
        var items = try today()
        precondition(items.map(\.name) == ["未命名会话","B"])
        precondition(items.map(\.state) == [.failed,.completed])
        precondition(items.map(\.light) == [.attention,.done])
        precondition(items[1].link == nil)
        precondition(items[0].stamp(at: since) == "运行失败")
        let week = try reader.read(since: Period.week.cutoff(now)).items
        precondition(week.map(\.id) == ["d","b","c"])
        history("UPDATE thread_turns SET error_json='{\"message\":\"stream disconnected\"}' WHERE status='interrupted'")
        items = try today()
        precondition(items.map(\.state) == [.interrupted,.failed,.completed])
        history("UPDATE thread_turns SET error_json=NULL WHERE status='interrupted'")
        history("INSERT INTO thread_turns(thread_id, rollout_ordinal, status, started_at, turn_id) VALUES ('d',3,'inProgress',\(t),'retry')")
        print("PASS  failed, interrupted with error, manual stop, retry and no stale interrupted results")

        history("INSERT INTO thread_items VALUES ('\(a)','first','q1','agentMessage',1,\(t*1000),'{\"delivery\":\"async\",\"questions\":[{\"options\":null},{\"options\":[\"A\",\"B\"]}]}')")
        func answer(_ key: String, _ n: Int, in turn: String = "first", ordinal: Int = 2) {
            let body = #"<send_user_message_question_reply>[{"questionItemId":"[\"request_user_input_async\",\"\#(key)\",\#(n)]"}]</send_user_message_question_reply>"#
            let payload = String(decoding: try! JSONSerialization.data(withJSONObject: ["content":[["text":body]]]), as: UTF8.self)
            history("INSERT INTO thread_items VALUES ('\(a)','\(turn)','r','userMessage',\(ordinal),\(t*1000),'\(payload)')")
        }
        answer("other", 0)
        items = try today()
        precondition(items.count == 2 && items[0].light == .attention)
        precondition(items[0].project == "test" && items[0].link?.absoluteString == "codex://threads/\(a)")
        answer("q1", 1)
        items = try today()
        precondition(items[0].state == .input)
        answer("q1", 0)
        items = try today()
        precondition(items.map(\.id) == ["b"])
        history("INSERT INTO thread_items VALUES ('\(a)','first','q2','agentMessage',3,\(t*1000),'{\"delivery\":\"async\",\"questions\":[{\"options\":[\"A\",\"B\"]}]}')")
        items = try today()
        precondition(items[0].state == .approval)
        print("PASS  structured input, confirmation, partial and unrelated replies")
        history("UPDATE thread_turns SET status='completed',completed_at=\(t+22) WHERE thread_id='\(a)'")
        setUnread([a,"b","b"])
        items = try today()
        precondition(items.map(\.state) == [.approval,.completed] && items[0].id == a)
        setUnread([])
        items = try reader.read(since: since.addingTimeInterval(86400)).items
        precondition(items.map(\.state) == [.approval])
        setUnread([a,"b","b"])
        answer("q2", 0, ordinal: 4)
        items = try today()
        precondition(items.map(\.light) == [.done,.done])
        setUnread([a])
        items = try today()
        precondition(items.map(\.id) == [a])
        setUnread(["d","i"])
        let read = try reader.read(since: since)
        precondition(read.unreadAvailable && read.items.isEmpty)
        var panel = PanelVisibility()
        precondition(panel.update(items: read.items, unreadAvailable: read.unreadAvailable) == .hide)
        print("PASS  manual stop and ordinary running hidden even if marked unread")

        history("""
            INSERT INTO thread_items VALUES ('\(a)','first','q3','agentMessage',5,\(t*1000),'{"delivery":"async","questions":[{"options":["A"]},{"options":null}]}');
            INSERT INTO thread_items VALUES ('\(a)','first','text','userMessage',6,\(t*1000),'{"content":[{"text":"ordinary follow-up"}]}');
            """)
        items = try today()
        precondition(items.map(\.state) == [.approval])
        history("INSERT INTO thread_turns(thread_id,rollout_ordinal,status,started_at,turn_id) VALUES ('\(a)',2,'inProgress',\(t+23),'reply')")
        answer("q3", 0, in: "reply", ordinal: 7)
        items = try today()
        precondition(items.map(\.state) == [.input])
        history("UPDATE thread_turns SET status='completed',completed_at=\(t+24) WHERE thread_id='\(a)' AND turn_id='reply'")
        items = try today()
        precondition(items.map(\.state) == [.input])
        answer("q3", 1, in: "reply", ordinal: 8)
        items = try today()
        precondition(items.isEmpty)
        history("INSERT INTO thread_items VALUES ('\(a)','reply','q4','agentMessage',9,\(t*1000),'{\"questions\":[{\"options\":null}]}')")
        items = try today()
        precondition(items.map(\.state) == [.input])
        history("UPDATE thread_turns SET status='interrupted' WHERE thread_id='\(a)' AND turn_id='reply'")
        items = try today()
        precondition(items.isEmpty)
        history("UPDATE thread_turns SET status='completed' WHERE thread_id='\(a)' AND turn_id='reply'")
        print("PASS  questions after completion, read and unread, midnight, cross-turn partial replies and stop")

        history("INSERT INTO thread_turns(thread_id,rollout_ordinal,status,started_at,turn_id) VALUES ('\(a)',3,'inProgress',\(t+25),'next')")
        write(".codex-global-state.sqlite", "UPDATE settings SET value='broken'")
        let broken = try reader.read(since: since)
        precondition(!broken.unreadAvailable && broken.items.isEmpty)
        setUnread([a])
        items = try today()
        precondition(items.isEmpty)
        let dir = fixture.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("rollout-test-\(a).jsonl")
        write("state_5.sqlite", "UPDATE threads SET rollout_path='\(log.path.replacingOccurrences(of: "'", with: "''"))' WHERE id='\(a)'")
        let request = #"{"type":"response_item","payload":{"type":"function_call","name":"request_permissions","call_id":"p"}}"#
        try request.write(to: log, atomically: true, encoding: .utf8)
        history("INSERT INTO thread_items VALUES ('\(a)','next','q5','agentMessage',10,\(t*1000),'{\"questions\":[{\"options\":null}]}')")
        items = try today()
        precondition(items.map(\.state) == [.approval])
        let result = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"p"}}"#
        try (request + "\n" + result).write(to: log, atomically: true, encoding: .utf8)
        items = try today()
        precondition(items.map(\.state) == [.input])
        answer("q5", 0, in: "next", ordinal: 11)
        items = try today()
        precondition(items.isEmpty)
        let prompt = #"{"type":"event_msg","payload":{"type":"request_user_input","call_id":"choice","turn_id":"next"}}"#
        let answer = #"{"type":"event_msg","payload":{"type":"request_user_input_response","call_id":"choice"}}"#
        try prompt.write(to: log, atomically: true, encoding: .utf8)
        items = try today()
        precondition(items.map(\.state) == [.input])
        try (prompt + "\n" + answer).write(to: log, atomically: true, encoding: .utf8)
        items = try today()
        precondition(items.isEmpty)
        let automatic = #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"p","arguments":{"sandbox_permissions":"require_escalated"}}}"#
        try automatic.write(to: log, atomically: true, encoding: .utf8)
        items = try today()
        precondition(items.isEmpty)
        print("PASS  no stale question on follow-up, pending permission and resolution")
        try testApprovalLog(reader: reader, log: log, thread: a)
        history("UPDATE thread_turns SET status='completed',completed_at=\(t+30) WHERE thread_id='\(a)' AND rollout_ordinal=3")
        items = try today()
        precondition(items.map(\.id) == [a] && items[0].light == .done)
        print("PASS  unread, read, remote exclusion, unavailable state, follow-up and completion, time range, links")

        write("state_5.sqlite", "ALTER TABLE threads ADD COLUMN updated_at INT DEFAULT 0")
        precondition(reader.quota(at: now) == nil)
        let older = dir.appendingPathComponent("rollout-test-b.jsonl")
        write("state_5.sqlite", "UPDATE threads SET rollout_path='\(older.path.replacingOccurrences(of: "'", with: "''"))',updated_at=99 WHERE id='b'")
        let weekReset = Int(now.timeIntervalSince1970) + 2 * 86400
        let shortReset = Int(now.timeIntervalSince1970) + 120
        func event(_ age: Double, used: Int, short: String = "null", id: String = "codex") -> String {
            let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-age))
            return """
                {"type":"event_msg","timestamp":"\(stamp)","payload":{"type":"token_count","rate_limits":{"limit_id":"\(id)","primary":{"window_minutes":10080,"used_percent":\(used),"resets_at":\(weekReset)},"secondary":\(short)}}}
                """
        }
        try event(130, used: 5).write(to: older, atomically: true, encoding: .utf8)
        let weekOnly = event(50, used: 59).replacingOccurrences(of: "Z", with: ".012Z")
        let lines = [weekOnly, event(20, used: 90, id: "other"), #"{"type":"event_msg","payload":{"rate_limits":"#]
        try lines.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let sample = reader.quota(at: now)!
        precondition(sample.windows.count == 1 && sample.lowest(at: now)?.remaining == 41)
        precondition(sample.lowest(at: now)?.countdown(at: now) == "2 天 0 小时")
        try await testRetry(reader: reader, now: now, log: log, update: event(10, used: 98))
        let short = #"{"used_percent":92,"window_minutes":300,"resets_at":\#(shortReset)}"#
        try event(5, used: 59, short: short).write(to: log, atomically: true, encoding: .utf8)
        let dual = reader.quota(at: now)!
        precondition(dual.windows.map(\.label) == ["5 小时额度", "每周额度"])
        precondition(dual.lowest(at: now)?.remaining == 8)
        precondition(dual.lowest(at: now.addingTimeInterval(120))?.remaining == 41)
        precondition(dual.lowest(at: now.addingTimeInterval(2 * 86400)) == nil)
        try event(2, used: 100).write(to: log, atomically: true, encoding: .utf8)
        precondition(reader.quota(at: now)?.lowest(at: now)?.remaining == 0)
        try event(1, used: 0).write(to: log, atomically: true, encoding: .utf8)
        precondition(reader.quota(at: now)?.lowest(at: now)?.remaining == 100)
        print("PASS  quota by event time, partial data, other buckets, two windows, expiry and 0/100 percent")
        testPace(now)
        testPaceProfile(now)
        write("state_5.sqlite", """
            ALTER TABLE threads ADD COLUMN tokens_used INT DEFAULT 0;
            ALTER TABLE threads ADD COLUMN created_at INT DEFAULT 0;
            UPDATE threads SET tokens_used=99, updated_at=\(t + 1) WHERE id IN ('\(a)', 'c');
            UPDATE threads SET rollout_path='absent' WHERE id='c';
            """)
        try await testPaceLog(home: fixture, log: log, now: now)
        write("state_5.sqlite", "UPDATE threads SET tokens_used=99, updated_at=\(t + 1) WHERE id='b'")
        try await testRecoveryHistory(home: fixture, log: log, earlier: older, now: now)
        try await testQuotaTrend(home: fixture, log: log, other: older, now: now)
        write("state_5.sqlite", "UPDATE threads SET tokens_used=0, updated_at=99 WHERE id='b'")
        try await testTrend(home: fixture, log: log, now: now)
        try await testPrices(home: fixture, log: log, now: now, write: write)

        // An indexed rollout can have another UUID after the thread ID.
        let suffix = "00000000-0000-4000-8000-000000000002"
        let extended = dir.appendingPathComponent("rollout-test-\(a)_\(suffix).jsonl")
        let first = #"{"type":"session_meta","payload":{"id":"\#(a)"}}"#
        let priced = event(20, used: 96).replacingOccurrences(of: #""type":"token_count""#, with:
            #""type":"token_count","info":{"total_token_usage":{"total_tokens":301000},"last_token_usage":{"total_tokens":301000,"input_tokens":300000,"cached_input_tokens":100000,"output_tokens":1000}}"#)
        let model = #"{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}"#
        let records = [first, model, priced, request, ""].joined(separator: "\n")
        try event(3700, used: 95).write(to: older, atomically: true, encoding: .utf8)
        try records.write(to: extended, atomically: true, encoding: .utf8)
        write("state_5.sqlite", "UPDATE threads SET rollout_path='\(extended.path.replacingOccurrences(of: "'", with: "''"))' WHERE id='\(a)'")
        precondition(reader.quota(at: now)?.lowest(at: now)?.remaining == 4)
        precondition(reader.pendingRequest(path: extended.path, offset: 0, thread: a, turn: "next") == .approval)
        let historyWithSuffix = UsageHistory(home: fixture)
        let totals = try await historyWithSuffix.read(at: now)
        precondition(totals.total == 301000 && totals.spend.today.text == "$3.34")
        precondition(!SessionReader.matchesRollout(extended, thread: suffix))
        try records.replacingOccurrences(of: a, with: suffix).write(to: extended, atomically: true, encoding: .utf8)
        precondition(reader.quota(at: now)?.lowest(at: now)?.remaining == 5)
        let rejected = try await historyWithSuffix.read(at: now)
        precondition(rejected.total == 0)
        try priced.write(to: extended, atomically: true, encoding: .utf8)
        precondition(reader.rolloutTail(path: extended.path, thread: a) == nil)
        print("PASS  extended rollout name, recent quota, usage, cost, pending approval and header mismatch")
    }
}
