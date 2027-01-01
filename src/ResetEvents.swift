import Foundation

extension ResetNotice {
    // Only interpret a pause in a confirmed reset post, never as a new signal.
    static func pause(in text: String, kind: Kind, author: String) -> Bool? {
        guard kind == .completed, author == "Tibo" else { return nil }
        let lower = text.lowercased()
        let statement = #/(?:^|[.!:,\n“"])\s*(?:(?:this|that)(?: is|['’]s| will be) (?:the )?)?(?:the )?last (?:one|reset) for (?:a (?:little )?bit|a while|now)\s*(?:[.,!;”"]|$)/#
        let noMore = #/(?:^|[.!:,\n“"])\s*no more resets? (?:for (?:now|a bit|a while)|planned for now)\s*(?:[.,!;”"]|$)/#
        return lower.contains(statement) || lower.contains(noMore) ? true : nil
    }

    static func excludesReset(_ text: String) -> Bool {
        ["banked", "reset card", "reset credit", "redeem", "重置卡", "no reset", "not a reset",
         "no global reset", "not resetting", "won't reset", "won’t reset", "not landing",
         "cancelled", "canceled"].contains(where: text.lowercased().contains)
    }

    // A calendar day can match a local recovery, but is never a delivery deadline.
    static func estimateDay(in text: String, day: String?, posted: Date, author: String) -> DateInterval? {
        let lower = text.lowercased()
        var calendar = Calendar(identifier: .gregorian)
        switch lower.firstMatch(of: #/\b(pst|pdt|pt|utc|gmt|pacific time)\b/#)?.1 {
        case "utc", "gmt": calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        case "pst": calendar.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
        case "pdt": calendar.timeZone = TimeZone(secondsFromGMT: -7 * 3600)!
        case "pt", "pacific time": calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        default:
            guard author == "Tibo", !lower.contains(#/\b(?:[ecm][sd]?t|jst|cet|bst|ist)\b/#) else { return nil }
            calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        }
        let date: Date
        if let day {
            let parts = day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
            guard components.isValidDate(in: calendar), let value = calendar.date(from: components) else { return nil }
            date = value
        } else {
            // Keep reset-first wording authoritative. Only accept a leading day
            // when it directly introduces the reset, not an unrelated sentence.
            let resetFirst = #/\bresets?\b[^.!?\n]{0,60}\b(today|tomorrow)\b/#
            let dayFirst = #/\b(today|tomorrow)\b(?:\s*[=:：＝]\s*|,?\s+we(?:\s+will|['’]ll)\s+)(?:a\s+)?(?:codex\s+)?resets?\b(?!\s*(?:\?|？|cards?\b|credits?\b))/#
            let relative = lower.firstMatch(of: resetFirst)?.1 ?? lower.firstMatch(of: dayFirst).flatMap { match in
                guard !excludesReset(lower), !lower.contains(#/\bnot\s+(?:today|tomorrow)\b/#) else { return nil }
                return match.1
            }
            guard let relative,
                  !lower.contains("day after tomorrow"),
                  let value = calendar.date(byAdding: .day, value: relative == "tomorrow" ? 1 : 0, to: posted)
            else { return nil }
            date = value
        }
        return calendar.dateInterval(of: .day, for: date)
    }

    func matchesWeeklyRecovery(_ date: Date) -> Bool {
        guard kind == .announced, date > posted else { return false }
        if let target {
            // A deadline permits earlier delivery. An exact appointment does not.
            let start = isDeadline == true ? (deadlineStart ?? posted) : target
            return date >= start && date.timeIntervalSince(target) < 6 * 3600
        }
        guard let day = estimatedDay else { return false }
        return date >= day.start && date < day.end
    }

    // Resolve "tomorrow" on the author's clock. Never invent a timezone or
    // interpret a date-only notice as an exact delivery time.
    static func deadline(in text: String, posted: Date) -> Date? {
        let text = text.lowercased()
        guard !excludesReset(text),
              let match = text.firstMatch(of: #/\breset(?:s)?(?:\s+(?:is|will|are))?\s+(?:landing|lands|land|coming|arriving|rolling out)\s+(today|tomorrow)\s+by\s+([0-9]{1,2})(?::([0-9]{2}))?\s*(am|pm)\s+(pst|pdt|pt|utc|gmt)\b/#),
              let hour = Int(match.2), (1...12).contains(hour),
              let minute = Int(match.3 ?? "00"), minute < 60 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        switch match.5 {
        case "pst": cal.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
        case "pdt": cal.timeZone = TimeZone(secondsFromGMT: -7 * 3600)!
        case "pt": cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        default: cal.timeZone = TimeZone(secondsFromGMT: 0)!
        }
        let h = hour % 12 + (match.4 == "pm" ? 12 : 0)
        guard let day = cal.date(byAdding: .day, value: match.1 == "tomorrow" ? 1 : 0, to: posted),
              let time = cal.date(bySettingHour: h, minute: minute, second: 0, of: day),
              time >= posted else { return nil }
        return time
    }
}

struct ModelRelease: Codable, Equatable {
    let name: String
    let posted: Date
    let link: URL

    static func parse(title: String, link: String, posted: Date) -> Self? {
        guard let url = URL(string: link), url.scheme == "https", url.host == "openai.com",
              url.port == nil, url.user == nil, url.password == nil, url.path.hasPrefix("/index/"),
              let match = title.replacingOccurrences(of: "‑", with: "-").firstMatch(
                of: #/^(?:Introducing |Announcing |Meet |Launching )((?:GPT-[A-Za-z0-9.-]+|Codex)(?: [Pp]ro| [Mm]ini| [Cc]odex)?)\b/#.ignoresCase()),
              match.1.count <= 28 else { return nil }
        return Self(name: String(match.1), posted: posted, link: url)
    }
}

struct ResetStatistics {
    struct Entry {
        let date: Date
        let previous: Int
        let interval: TimeInterval?

        var change: String { "\(previous)% → 100%" }
        var gap: String {
            guard let interval else { return "近 30 天内首条记录" }
            return "距上次重置 " + ResetStatistics.duration(interval)
        }
    }

    static func duration(_ interval: TimeInterval) -> String {
        let m = Int(interval / 60)
        guard m > 0 else { return "不到 1 分钟" }
        let parts = [(m / 1440, "天"), (m / 60 % 24, "小时"), (m % 60, "分钟")]
        return parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " ")
    }

    static let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return value
    }()
    let days: [Date]
    let entries: [Date: [Entry]]
    let lastEntry: Entry?
    var latest: Date? { lastEntry?.date }
    let week: Int
    let month: Int
    let averageDays: Double?
    private let now: Date

    init(rises: [DailyQuota.Rise], now: Date) {
        self.now = now
        let calendar = Self.calendar
        let today = calendar.startOfDay(for: now)
        days = (-29...0).map { calendar.date(byAdding: .day, value: $0, to: today)! }
        let start = calendar.date(byAdding: .day, value: -29, to: today)!
        let weekStart = calendar.date(byAdding: .day, value: -6, to: today)!
        // Polling and log replay can observe the same cycle at different times.
        // Match the two-minute timestamp tolerance used by WeeklyPoint.continues.
        var cycles: [TimeInterval] = []
        var events: [Entry] = []
        for rise in rises.sorted(by: { $0.current.time < $1.current.time }) where rise.restored {
            let point = rise.current
            let date = Date(timeIntervalSince1970: point.time)
            guard date <= now, !cycles.contains(where: { abs($0 - point.reset) <= 120 }) else { continue }
            cycles.append(point.reset)
            if date >= start {
                events.append(Entry(date: date, previous: rise.previous.left, interval: events.last.map { date.timeIntervalSince($0.date) }))
            }
        }
        entries = Dictionary(grouping: events) { calendar.startOfDay(for: $0.date) }
        lastEntry = events.last
        week = events.filter { $0.date >= weekStart }.count
        month = events.count
        if month >= 2, let first = events.first, let last = events.last {
            averageDays = last.date.timeIntervalSince(first.date) / Double(month - 1) / 86400
        } else { averageDays = nil }
    }

    func elapsed(publicReset: Date?) -> String {
        guard let date = latest ?? publicReset else { return "暂无记录" }
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes < 60 { return minutes == 0 ? "刚刚" : "\(minutes) 分钟" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) 小时" }
        return "\(hours / 24) 天 \(hours % 24) 小时"
    }
}

struct ResetAssessment {
    let now: Date
    let signal: ResetNotice?
    let last: ResetNotice?
    let restored: Date?
    let tibo: ResetNotice?
    let tiboPauseURL: URL?
    let incident: ResetNotice?
    let release: ModelRelease?
    let occasion: (name: String, start: Date)?
    let hasNews: Bool
    let hasTiboSource: Bool
    let hasEventSource: Bool

    init(report: ResetForecast, now: Date, observed: Date? = nil, weeklyRecoveries: [Date] = []) {
        self.now = now
        let recent = report.recent(now)
        let completed = recent.first { $0.kind == .completed }
        last = completed
        let current = report.signal(at: now)
        let weekly = weeklyRecoveries.filter { $0 <= now }
        let confirmed = current.flatMap { notice in weekly.filter(notice.matchesWeeklyRecovery).max() }
        let publicRecovery = report.recovery(at: now, observed: observed)
        let recentWeekly = weekly.filter { now.timeIntervalSince($0) < 86400 }.max()
        restored = confirmed ?? recentWeekly ?? publicRecovery
        let pending = report.pending(at: now).filter { notice in
            guard let confirmed else { return true }
            return notice.posted > confirmed && notice.link.lastPathComponent != current?.link.lastPathComponent
        }
        if confirmed != nil {
            signal = pending.first { $0.kind == .announced } ?? pending.first
        } else if let current, current.kind == .rolling, let publicRecovery, publicRecovery >= current.posted {
            signal = nil
        } else {
            signal = current
        }
        incident = recent.first { $0.kind == .incident }
        hasNews = report.hasNews(at: now)
        hasTiboSource = [.signals, .tracker, .radar].contains { report.feed($0, at: now) != nil }
        let releases = report.feed(.releases, at: now)
        hasEventSource = releases != nil
        if let launch = releases?.release, launch.posted > (completed?.posted ?? .distantPast),
           now.timeIntervalSince(launch.posted) <= 48 * 3600 {
            release = launch
        } else { release = nil }
        occasion = Self.occasion(at: now, after: completed?.posted)
        // A generic x.com/i link alone is insufficient to attribute a post to Tibo.
        if let signal, signal.author == "Tibo" {
            tibo = signal
        } else {
            tibo = pending.first { $0.author == "Tibo" }
        }
        // Mirrors can omit the quote. Match by post ID and keep the original completion intact.
        if signal == nil, tibo == nil, let completed, completed.posted <= now,
           now.timeIntervalSince(completed.posted) < 48 * 3600,
           !recent.contains(where: { $0.kind != .incident && $0.posted > completed.posted }),
           let pause = recent.first(where: {
               $0.mentionsPause == true && $0.kind == .completed &&
               $0.link.lastPathComponent == completed.link.lastPathComponent
           }), let (url, author) = ResetNotice.post(pause.link.absoluteString), author == "Tibo" {
            tiboPauseURL = url
        } else {
            tiboPauseURL = nil
        }
    }

    var events: [String] {
        [occasion?.name, release.map { "\($0.name) 发布" }, incident.map { _ in "Codex 服务异常" }].compactMap { $0 }
    }

    // A completed public reset on that day consumes the reminder.
    private static func occasion(at now: Date, after last: Date?) -> (String, Date)? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let dates = [1130: "ChatGPT 周年", 1211: "OpenAI 周年", 1225: "圣诞节", 101: "元旦"]
        let today = cal.startOfDay(for: now)
        for offset in 0...3 {
            guard let day = cal.date(byAdding: .day, value: offset, to: today),
                  day.timeIntervalSince(now) <= 48 * 3600, day > (last ?? .distantPast) else { continue }
            let key = cal.component(.month, from: day) * 100 + cal.component(.day, from: day)
            if let name = dates[key] { return (name, day) }
        }
        return nil
    }
}

// Read only the fields needed for public notices. Neither RSS bodies nor
// article text are persisted. Never follow item URLs while refreshing.
final class ResetRSS: NSObject, XMLParserDelegate {
    private let source: ResetSource
    private let now: Date
    private var channel = false
    private var count = 0
    private var item: [String: String]?
    private var field: String?
    private var notices: [ResetNotice] = []
    private var excluded = Set<String>()
    private var release: ModelRelease?
    private let dates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter
    }()

    private init(source: ResetSource, now: Date) {
        self.source = source
        self.now = now
    }

    static func read(_ bytes: Data, source: ResetSource, now: Date) -> ResetFeed? {
        guard bytes.count <= 2_000_000, bytes.range(of: Data("<!DOCTYPE".utf8)) == nil else { return nil }
        let reader = ResetRSS(source: source, now: now)
        let parser = XMLParser(data: bytes)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.channel, reader.count > 0 else { return nil }
        return ResetFeed(source: source, updated: now, notices: reader.notices,
                         excludedPostIDs: reader.excluded.sorted(), release: reader.release)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        if name == "channel" { channel = true }
        if name == "item" { item = [:] }
        if item != nil && ["title", "link", "pubDate", "category", "description"].contains(name) { field = name }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if let field { item?[field, default: ""] += string }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == field { field = nil }
        guard name == "item", let values = item else { return }
        item = nil
        guard let stamp = values["pubDate"], let date = dates.date(from: stamp), date <= now else { return }
        count += 1
        if source == .releases {
            guard now.timeIntervalSince(date) <= 48 * 3600, date > (release?.posted ?? .distantPast),
                  let title = values["title"], let link = values["link"],
                  let event = ModelRelease.parse(title: title, link: link, posted: date) else { return }
            release = event
            return
        }
        guard let category = values["category"], category.hasPrefix("Codex · "),
              let body = values["description"], let marker = body.range(of: "Original post: "),
              let (url, author) = ResetNotice.post(String(body[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)),
              author != "X" else { return }
        let quote = String(body[..<marker.lowerBound]).components(separatedBy: ". Not a completed reset.").first ?? ""
        if category.lowercased().contains("banked") || ResetNotice.excludesReset(quote) {
            excluded.insert(url.lastPathComponent)
            return
        }
        let kind: ResetNotice.Kind
        switch category {
        case "Codex · Announced": kind = .announced
        case "Codex · Completed": kind = .completed
        default: return
        }
        guard !notices.contains(where: { $0.kind == kind && $0.posted >= date }) else { return }
        notices.removeAll { $0.kind == kind }
        let deadline = kind == .announced ? ResetNotice.deadline(in: quote, posted: date) : nil
        let estimate = kind == .announced
            ? ResetNotice.estimateDay(in: quote, day: nil, posted: date, author: author) : nil
        notices.append(ResetNotice(kind: kind, posted: date, target: deadline,
                                   link: url, author: author, isDeadline: deadline != nil,
                                   estimatedDay: deadline == nil ? estimate : nil,
                                   deadlineStart: deadline == nil ? nil : estimate?.start,
                                   mentionsPause: ResetNotice.pause(in: quote, kind: kind, author: author)))
    }
}
