import Foundation

// The immutable input is the same in production and in chronological replay.
// Only weekly percentage observations are used, never token or price estimates.
struct WeeklyPoint: Equatable {
    let time: TimeInterval
    let reset: TimeInterval
    let left: Int

    init(time: TimeInterval, reset: TimeInterval, left: Int) {
        self.time = time
        self.reset = reset
        self.left = left
    }

    init(_ window: QuotaWindow, at date: Date) {
        self.init(time: date.timeIntervalSince1970, reset: window.reset.timeIntervalSince1970, left: window.remaining)
    }

    // The reset timestamp in consecutive messages can drift by a few seconds.
    func continues(_ older: WeeklyPoint) -> Bool {
        time > older.time && abs(reset - older.reset) <= 120 && left <= older.left + 1
    }
}

struct WeeklyEstimate: Equatable {
    let sample: WeeklyPoint
    let usual: Date?
    let sustained: Date?
    let estimate: Date?
    let lower: Date?
    let upper: Date?
    let direction: String
    let recentRate: Double?
    let dailyRate: Double

    func matches(_ window: QuotaWindow, at date: Date) -> Bool {
        window.minutes == 10080 && sample == WeeklyPoint(window, at: date)
    }
}

// Integrate a local-time consumption curve. Short bursts gradually give way to
// the user's usual rhythm. Compare scenarios, not a statistical confidence interval.
struct PaceProfile {
    struct Settings {
        let recentDays: Double
        let cycle: Double
        let persistence: Double
        static let standard = Settings(recentDays: 0.75, cycle: 0.5, persistence: 2)
    }

    static let horizon: Double = 14 * 86400
    private static let hour = 3600.0
    let point: WeeklyPoint
    let tail: Double
    let elapsed: Double
    let recent: Double?
    let mean: Double
    let twoDays: Double
    let rhythm: [Double]
    let localTime: Double
    let strength: Double

    // Points are sorted in time order, with at most one observation per minute.
    init?(history: [WeeklyPoint], point: WeeklyPoint, timezone: TimeZone = .current) {
        let hour = Self.hour
        let tail = (point.reset - point.time) / hour
        let elapsed = 168 - tail
        guard tail > 0, elapsed >= 1, point.left > 0 && point.left < 100 else { return nil }
        let origin = point.time - Self.horizon
        let offset = Double(timezone.secondsFromGMT(for: Date(timeIntervalSince1970: point.time)))
        var totals = [Double](repeating: 0, count: 24)
        var spans = totals
        var longUse = 0.0, longSpan = 0.0
        var recentUse = [Double](repeating: 0, count: 3)
        var recentSpan = recentUse
        let periods = [1.0, 3, 6]
        var previous: WeeklyPoint?
        var low = 100

        func ingest(_ current: WeeklyPoint) {
            defer { previous = current }
            guard let prev = previous, current.continues(prev) else {
                low = current.left
                recentUse = [0, 0, 0]
                recentSpan = [0, 0, 0]
                return
            }
            // A one-point bounce from simultaneous sessions must not be charged twice.
            let used = Double(max(0, low - current.left))
            low = min(low, current.left)
            let span = (current.time - prev.time) / hour
            guard span <= 24, span <= 2 || used <= 2 else { return }
            let rate = used / span
            let age = (point.time - current.time) / hour
            if age < 48 {
                let duration = min(48 - age, span)
                longSpan += duration
                longUse += duration * rate
            }
            for k in periods.indices where age < periods[k] {
                let duration = min(periods[k] - age, span)
                recentSpan[k] += duration
                recentUse[k] += rate * duration
            }
            // Split intervals at local hour boundaries, including observed idle time.
            var cursor = (prev.time + offset) / hour
            let stop = (current.time + offset) / hour
            while cursor < stop {
                let h = Int(cursor.rounded(.down))
                let edge = min(Double(h + 1), stop)
                totals[h % 24] += rate * (edge - cursor)
                spans[h % 24] += edge - cursor
                cursor = edge
            }
        }
        for entry in history where entry.time >= origin && entry.time < point.time {
            ingest(entry)
        }
        ingest(point)
        let coverage = spans.reduce(0,+)
        let volume = totals.reduce(0,+)
        guard coverage >= 48, volume >= 8 else { return nil }
        let mean = volume / coverage
        // Shrink sparse hours toward the full-history mean before smoothing.
        let rates = (0..<24).map { (totals[$0] + 2 * mean) / (spans[$0] + 2) }
        var shape = [Double]()
        for i in rates.indices {
            shape.append((rates[(i+23)%24] + 2*rates[i] + rates[(i+1)%24]) / 4)
        }
        let daily = shape.reduce(0,+) / 24
        var weight = 0.0, sum = 0.0
        var fast = 0
        for i in periods.indices where recentSpan[i] >= 0.8 * periods[i] {
            let w = [0.25, 0.40, 0.35][i]
            let speed = recentUse[i] / recentSpan[i]
            sum += speed * w
            weight += w
            if speed > mean * 1.35 { fast += 1 }
        }
        self.point = point
        self.elapsed = elapsed
        self.tail = tail
        self.localTime = (point.time + offset) / hour
        self.mean = mean
        self.rhythm = shape.map { $0 / daily }
        self.twoDays = longSpan >= 24 ? longUse / longSpan : mean
        self.recent = weight > 0 ? sum / weight : nil
        self.strength = fast >= 2 ? 0.8 : (weight >= 0.5 ? 0.45 : 0.2)
    }

    private func base(_ settings: Settings) -> Double {
        let history = mean + (twoDays - mean) * settings.recentDays
        let cycleRate = Double(100 - point.left) / elapsed
        let weight = settings.cycle * min(1, elapsed / 18)
        return history * (1 - weight) + cycleRate * weight
    }

    private func integrate(_ settings: Settings, through horizon: Double,
                           burst: Double) -> (hours: Double?, used: Double) {
        let normal = base(settings)
        var elapsed = 0.0, used = 0.0
        let limit = min(horizon, tail)
        while elapsed < limit {
            let h = Int(floor(localTime + elapsed))
            let end = min(limit, Double(h + 1) - localTime)
            guard end > elapsed else { break }
            let blend = burst * exp(-(elapsed + end) / (2 * settings.persistence))
            let rate = normal * rhythm[h % 24] * (1 - blend) + (recent ?? normal) * blend
            let delta = rate * (end - elapsed)
            if rate > 0 && used + delta >= Double(point.left) {
                let hours = elapsed + (Double(point.left) - used) / rate
                return (hours < tail ? hours : nil, Double(point.left))
            }
            elapsed = end
            used += delta
        }
        return (nil, used)
    }

    func consumption(hours: Double, settings: Settings = .standard) -> Double {
        integrate(settings, through: hours, burst: recent == nil ? 0 : strength).used
    }

    func prediction(settings: Settings = .standard) -> WeeklyEstimate {
        let rate = base(settings)
        let burst = recent == nil ? 0 : strength
        func date(_ hours: Double?) -> Date? {
            guard let hours, hours < tail else { return nil }
            return Date(timeIntervalSince1970: point.time + hours * Self.hour)
        }
        let end = integrate(settings, through: tail, burst: burst).hours
        let habit = integrate(settings, through: tail, burst: 0).hours
        let fast = recent.flatMap { $0 > 0 ? Double(point.left) / $0 : nil }
        let trend: String
        if let recent {
            trend = recent > rate * 1.35 ? "加快" : (recent < rate * 0.65 ? "放缓" : "平稳")
        } else {
            trend = "近期记录不足"
        }
        // Include both use patterns. nil means the allowance lasts until the scheduled reset.
        var scenarios = [end ?? tail, habit ?? tail]
        if recent != nil { scenarios.append(min(fast ?? tail, tail)) }
        return WeeklyEstimate(sample: point, usual: date(habit), sustained: date(fast), estimate: date(end),
                              lower: date(scenarios.min()), upper: date(scenarios.max()),
                              direction: trend, recentRate: recent, dailyRate: rate * 24)
    }
}
