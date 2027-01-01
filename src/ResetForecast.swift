import Foundation

// Public observations never modify the quota, the spending estimate or the pace calculation.
enum ResetSource: String, Codable, CaseIterable {
    case forecast, resets, signals, radar, status, tracker, releases

    // Decode old caches containing the retired forecast source, but never fetch it.
    static let activeSources = allCases.filter { $0 != .forecast }

    var isRSS: Bool { self == .tracker || self == .releases }

    var url: URL {
        switch self {
        case .forecast, .resets, .signals:
            return URL(string: "https://codexreset.ai/api/v1/\(rawValue).json")!
        case .radar: return URL(string: "https://codexreset.today/reset-events.json")!
        case .status: return URL(string: "https://status.openai.com/api/v2/incidents.json")!
        case .tracker: return URL(string: "https://retroaitracker.com/resets/rss.xml")!
        case .releases: return URL(string: "https://openai.com/news/rss.xml")!
        }
    }
}

struct ResetNotice: Codable, Equatable {
    enum Kind: String, Codable { case hint, announced, rolling, completed, incident }
    let kind: Kind
    let posted: Date
    let target: Date?
    let link: URL
    let author: String
    var day: String? = nil
    var isDeadline: Bool? = nil
    var estimatedDay: DateInterval? = nil
    var deadlineStart: Date? = nil
    // Optional for caches saved before this detail was available.
    var mentionsPause: Bool? = nil

    var label: String {
        switch kind {
        case .hint: return author == "Tibo" ? "Tibo 有暗示" : "有重置线索"
        case .announced: return target.map { "预告 · \(QuotaWindow.stamp($0))" } ?? "已预告"
        case .rolling: return "已宣布 · 待确认"
        case .completed: return "公开重置已完成"
        case .incident: return "服务异常"
        }
    }

    // Only link to a public post, never to arbitrary URLs supplied by a feed.
    static func post(_ raw: String?) -> (URL, String)? {
        guard let raw, let url = URL(string: raw), url.scheme == "https",
              let host = url.host?.lowercased(), ["x.com", "twitter.com", "www.x.com"].contains(host),
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.pathComponents
        guard parts.count == 4, parts[2] == "status", let id = UInt64(parts[3]), id > 0 else { return nil }
        let authors = ["thsottiaux": "Tibo", "openaidevs": "OpenAI Devs", "openai": "OpenAI", "i": "X"]
        guard let name = authors[parts[1].lowercased()],
              let clean = URL(string: "https://x.com/\(parts[1])/status/\(id)") else { return nil }
        return (clean, name)
    }
}

struct ResetFeed: Codable, Equatable {
    let source: ResetSource
    let updated: Date
    let notices: [ResetNotice]
    var excludedPostIDs: [String] = []
    var release: ModelRelease? = nil

    func current(_ now: Date) -> Bool {
        let age = now.timeIntervalSince(updated)
        return age >= -300 && age <= 3 * 3600
    }

    private typealias Object = [String: Any]

    static func parse(_ data: Data, source: ResetSource, now: Date) -> ResetFeed? {
        if source.isRSS { return ResetRSS.read(data, source: source, now: now) }
        guard data.count <= 1_000_000,
              let json = try? JSONSerialization.jsonObject(with: data) as? Object else { return nil }
        func date(_ value: Any?) -> Date? {
            guard let s = value as? String else { return nil }
            return (try? Date(s, strategy: .iso8601.time(includingFractionalSeconds: true)))
                ?? (try? Date(s, strategy: .iso8601))
        }
        var updated = date(json["generated_at"])
        var notices: [ResetNotice] = []
        var excluded = Set<String>()
        func exclude(_ value: Any?) {
            if let (url, _) = ResetNotice.post(value as? String) { excluded.insert(url.lastPathComponent) }
        }
        func add(_ kind: ResetNotice.Kind, posted: Any?, target: Any? = nil, day: String? = nil,
                 by: Bool = false, link: Any?, text: String) {
            guard let time = date(posted), time <= now.addingTimeInterval(300),
                  let (url, author) = ResetNotice.post(link as? String) else { return }
            let lower = text.lowercased()
            guard !ResetNotice.excludesReset(lower)
            else { exclude(link); return }
            let calendarDay = day.flatMap { $0.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil ? $0 : nil }
            let deadline = kind == .hint || kind == .announced ? ResetNotice.deadline(in: lower, posted: time) : nil
            let exact = date(target) ?? deadline
            let estimate = kind == .announced && (exact == nil || by || deadline != nil)
                ? ResetNotice.estimateDay(in: lower, day: calendarDay, posted: time, author: author) : nil
            notices.append(ResetNotice(kind: kind, posted: time, target: exact, link: url,
                                       author: author, day: calendarDay, isDeadline: by || deadline != nil,
                                       estimatedDay: exact == nil ? estimate : nil,
                                       deadlineStart: exact == nil ? nil : estimate?.start,
                                       mentionsPause: ResetNotice.pause(in: lower, kind: kind, author: author)))
        }
        switch source {
        case .forecast: return nil
        case .resets:
            guard let events = json["events"] as? [Object] else { return nil }
            for row in events where row["kind"] as? String == "banked" { exclude(row["url"]) }
            if let schedule = json["scheduled"] as? Object,
               let certainty = schedule["certainty"] as? String, ["announced", "hinted"].contains(certainty) {
                let text = ["kind", "credit_kind", "summary", "text", "when_text"].compactMap { schedule[$0] as? String }
                add(certainty == "announced" ? .announced : .hint, posted: schedule["announced_at"],
                    target: schedule["scheduled_for"], day: schedule["day"] as? String ?? schedule["scheduled_for"] as? String,
                    link: schedule["url"], text: text.joined(separator: " "))
            }
            let pendingID = notices.first?.link.lastPathComponent
            for row in events where row["kind"] as? String == "regular" && row["seeded"] as? Bool != true {
                let done = date(row["delivered_at"]) != nil
                if !done, let pendingID, ResetNotice.post(row["url"] as? String)?.0.lastPathComponent == pendingID {
                    continue
                }
                add(done ? .completed : .rolling, posted: done ? row["delivered_at"] : (row["announced_at"] as? String ?? row["ts"]),
                    link: done ? (row["delivered_source_url"] as? String ?? row["url"] as? String) : row["url"],
                    text: row["summary"] as? String ?? "")
            }
        case .signals:
            guard let x = json["x"] as? Object, x["stale"] as? Bool == false,
                  let items = x["items"] as? [Object], let stamp = date(x["as_of"]) else { return nil }
            updated = stamp
            for row in items {
                guard let text = (row["text"] as? String)?.lowercased(), text.contains("reset") else { continue }
                if text.contains("banked") || text.contains("reset card") { exclude(row["url"]); continue }
                guard row["resolved"] as? Bool == false,
                      !["landed", "all done", "is done", "propagated", "have been reset"].contains(where: text.contains)
                else { continue }
                // The feed sometimes assigns zero weight even to explicit deadlines.
                // Anonymous X links remain hints unless another source identifies the post.
                let timed = date(row["t"]).flatMap { ResetNotice.deadline(in: text, posted: $0) } != nil
                guard timed || (row["strength"] as? Double ?? 0) > 0 else { continue }
                let known = ResetNotice.post(row["url"] as? String)?.1
                add(timed && known != "X" ? .announced : .hint, posted: row["t"], link: row["url"], text: text)
            }
        case .radar:
            guard let events = json["events"] as? [Object] else { return nil }
            for row in events where row["credit_kind"] as? String == "banked" { exclude(row["source_url"]) }
            for row in events where row["credit_kind"] as? String == "cycle" {
                let verified = row["confirmation_track"] as? String == "official"
                let text = row["summary"] as? String ?? ""
                switch row["type"] as? String {
                case "public-social-confirmed" where verified:
                    add(.completed, posted: row["published_at"], link: row["source_url"], text: text)
                case "upcoming-reset-announced":
                    add(verified ? .announced : .hint, posted: row["published_at"],
                        target: row["announced_deadline_utc"], by: true, link: row["source_url"], text: text)
                default: break
                }
            }
        case .tracker, .releases: return nil  // RSS handled before JSON decoding.
        case .status:
            guard let incidents = json["incidents"] as? [Object] else { return nil }
            updated = now
            for row in incidents {
                guard let title = row["name"] as? String, title.localizedCaseInsensitiveContains("codex"),
                      let state = row["status"] as? String, ["investigating","identified","monitoring"].contains(state),
                      let stamp = date(row["updated_at"]), let id = row["id"] as? String,
                      id.range(of: "^[A-Za-z0-9_-]{5,60}$", options: .regularExpression) != nil,
                      let url = URL(string: "https://status.openai.com/incidents/\(id)") else { continue }
                notices.append(ResetNotice(kind: .incident, posted: stamp, target: nil, link: url, author: "OpenAI Status"))
            }
        }
        guard let updated, updated <= now.addingTimeInterval(300) else { return nil }
        // Keep the latest item per kind, not the body of the response or the post.
        var seen = Set<ResetNotice.Kind>()
        let recent = notices.sorted { $0.posted > $1.posted }.filter { seen.insert($0.kind).inserted }
        return ResetFeed(source: source, updated: updated, notices: recent,
                         excludedPostIDs: excluded.sorted())
    }
}

struct ResetForecast: Codable, Equatable {
    var feeds: [ResetFeed] = []
    var checked: Date?
    var failed: [ResetSource] = []

    func feed(_ source: ResetSource, at now: Date) -> ResetFeed? {
        feeds.first { $0.source == source && $0.current(now) }
    }

    func recent(_ now: Date) -> [ResetNotice] {
        let valid = feeds.filter { $0.current(now) }
        let excluded = Set(valid.flatMap(\.excludedPostIDs))
        return valid.flatMap(\.notices).filter { !excluded.contains($0.link.lastPathComponent) }
            .sorted {
                if $0.posted != $1.posted { return $0.posted > $1.posted }
                // Two sources can report the same post as both rolling and completed.
                return $0.kind == .completed && $1.kind != .completed
            }
    }

    enum Availability: String {
        case current = "正常", cached = "使用缓存", delayed = "已过期", missing = "未更新", unchecked = "尚未检查"
    }

    func availability(_ source: ResetSource, at now: Date) -> Availability {
        guard let feed = feeds.first(where: { $0.source == source }) else {
            return checked == nil && !failed.contains(source) ? .unchecked : .missing
        }
        guard feed.current(now) else { return .delayed }
        return failed.contains(source) ? .cached : .current
    }

    func hasNews(at now: Date) -> Bool {
        [.resets, .radar, .tracker].contains { feed($0, at: now) != nil }
    }

    func pending(at now: Date) -> [ResetNotice] {
        let events = recent(now).filter { $0.kind != .incident }
        // A subsequent delivery supersedes an earlier hint, including reposts.
        let latestReset = events.first { $0.kind == .completed || $0.kind == .rolling }
        return events.filter { event in
            guard event.kind == .announced || event.kind == .hint else { return false }
            if let latestReset, event.posted <= latestReset.posted {
                // Another feed may classify this same announcement as a rollout.
                guard latestReset.kind == .rolling, event.kind == .announced,
                      latestReset.link.lastPathComponent == event.link.lastPathComponent,
                      !events.contains(where: { $0.kind == .completed && $0.posted >= event.posted })
                else { return false }
            }
            if let target = event.target {
                return target >= event.posted && target.timeIntervalSince(now) <= 7 * 86400 &&
                       now.timeIntervalSince(target) < 6 * 3600
            }
            return now.timeIntervalSince(event.posted) <= (event.kind == .hint ? 24 : 48) * 3600
        }
    }

    func signal(at now: Date) -> ResetNotice? {
        let pending = pending(at: now)
        if let scheduled = pending.first(where: { $0.kind == .announced }) ?? pending.first {
            let samePost = pending.filter {
                $0.kind == scheduled.kind && $0.link.lastPathComponent == scheduled.link.lastPathComponent
            }
            if let timed = samePost.first(where: { $0.target != nil && $0.author != "X" }) { return timed }
            var result = scheduled
            if result.target == nil && result.estimatedDay == nil && result.day == nil {
                result.estimatedDay = samePost.compactMap(\.estimatedDay).first
            }
            return result
        }
        // Select the latest delivery before checking its kind. Filtering for
        // rolling first would bring an older announcement back after completion.
        guard let event = latestDelivery(at: now), event.kind == .rolling else { return nil }
        return event
    }

    private func latestDelivery(at now: Date) -> ResetNotice? {
        recent(now).first {
            ($0.kind == .completed || $0.kind == .rolling) && now.timeIntervalSince($0.posted) < 24 * 3600
        }
    }

    func recovery(at now: Date, observed: Date?) -> Date? {
        // A newer forecast must not replace the evidence for a past recovery.
        guard let observed, observed <= now, now.timeIntervalSince(observed) < 24 * 3600,
              let event = latestDelivery(at: now),
              observed.timeIntervalSince(event.posted) >= -6 * 3600 else { return nil }
        return observed
    }

    static func recovery(from previous: QuotaSnapshot?, to next: QuotaSnapshot?) -> Date? {
        guard let previous, let next, next.recorded > previous.recorded,
              next.recorded.timeIntervalSince(previous.recorded) < 24 * 3600 else { return nil }
        let restored = previous.windows.contains { old in
            old.remaining < 100 && old.reset.timeIntervalSince(next.recorded) > 60 &&
            next.windows.contains { $0.minutes == old.minutes && $0.remaining == 100 && $0.reset > next.recorded }
        }
        return restored ? next.recorded : nil
    }

    func due(at now: Date, manual: Bool = false) -> Bool {
        guard let checked else { return true }
        let age = now.timeIntervalSince(checked)
        return age < -60 || age >= (manual ? 60 : 900)
    }

    func updated(with received: [ResetFeed], at now: Date) -> ResetForecast {
        var result = ResetForecast(checked: now)
        for source in ResetSource.activeSources {
            if let item = received.first(where: { $0.source == source && $0.current(now) }) {
                result.feeds.append(item)
            } else {
                result.failed.append(source)
                if let saved = feed(source, at: now) { result.feeds.append(saved) }
            }
        }
        return result
    }
}

// Public GETs are always independent of the account, its activity and its quota.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum ResetReader {
    // Outside the signed bundle. Cache only public summaries and timestamps.
    static var cacheURL: URL? {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return nil }
        let directory = bundle.deletingLastPathComponent().appendingPathComponent(".build", isDirectory: true)
        guard directory.resolvingSymlinksInPath().path == directory.path else { return nil }
        let file = directory.appendingPathComponent("reset-forecast.json")
        return file.resolvingSymlinksInPath().path == file.path ? file : nil
    }

    static func cached(from url: URL?) -> ResetForecast {
        guard let url, let bytes = try? Data(contentsOf: url),
              var snapshot = try? JSONDecoder().decode(ResetForecast.self, from: bytes) else { return ResetForecast() }
        snapshot.feeds.removeAll { $0.source == .forecast }
        snapshot.failed.removeAll { $0 == .forecast }
        // A cache from an older build has never checked the newly added sources.
        let attempted = Set(snapshot.feeds.map(\.source) + snapshot.failed)
        if !attempted.isSuperset(of: ResetSource.activeSources) { snapshot.checked = nil }
        return snapshot
    }

    static func save(_ report: ResetForecast, to url: URL?) {
        guard let url, let data = try? JSONEncoder().encode(report) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func fetch(previous: ResetForecast) async -> ResetForecast {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var received: [ResetFeed] = []
        await withTaskGroup(of: ResetFeed?.self) { group in
            for source in ResetSource.activeSources {
                group.addTask {
                    var request = URLRequest(url: source.url)
                    request.setValue(source.isRSS ? "application/rss+xml, application/xml, text/xml" : "application/json",
                                     forHTTPHeaderField: "Accept")
                    request.setValue("CodexLights/1.0", forHTTPHeaderField: "User-Agent")
                    guard let (data, response) = try? await session.data(for: request),
                          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
                    return ResetFeed.parse(data, source: source, now: Date())
                }
            }
            for await item in group { if let item { received.append(item) } }
        }
        return previous.updated(with: received, at: Date())
    }
}
