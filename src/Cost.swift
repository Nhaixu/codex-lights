import Foundation
import SQLite3

struct CostTotal: Equatable {
    private(set) var dollars: Double?
    private(set) var skipped = 0

    mutating func add(_ amount: Double?) {
        guard let amount, amount.isFinite, amount >= 0 else { skipped += 1; return }
        dollars = (dollars ?? 0) + amount
    }

    mutating func merge(_ other: CostTotal) {
        if let value = other.dollars { add(value) }
        skipped += other.skipped
    }

    var text: String {
        dollars?.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US"))
            .precision(.fractionLength(2))) ?? "—"
    }
}

struct EstimatedSpend: Equatable {
    let days: [UsageDay]
    var today: CostTotal { days.last?.cost ?? CostTotal() }
    var month: CostTotal { days.reduce(into: CostTotal()) { $0.merge($1.cost) } }
    let snapshot: Date?
    let partial: Bool
    var combined = false

    var hint: String {
        let source = snapshot.map {
            combined ? "本机日志与 CodexBar 历史记录 · 缓存于 \(QuotaWindow.stamp($0))"
                     : "CodexBar 本机缓存 · \(QuotaWindow.stamp($0))"
        } ?? "本机 Codex 会话日志"
        var lines = [source, "按模型 API 单价估算，含今天在内的 30 个自然日。金额不代表实际扣费。"]
        if month.skipped > 0 { lines.append("近 30 天有 \(month.skipped) 条记录缺少单价或明细，未计入。") }
        if partial { lines.append("部分会话日志不可用，仅汇总可读记录。") }
        return lines.joined(separator: "\n")
    }
}

struct CachedCosts {
    let days: [Date: CostTotal]
    let stamp: Date

    func current(at now: Date) -> EstimatedSpend? {
        let today = Calendar.current.startOfDay(for: now)
        guard stamp >= today, now.timeIntervalSince(stamp) <= 3600, days[today] != nil else { return nil }
        let series = UsageTrend.dates(ending: today, calendar: .current).map {
            UsageDay(date: $0, tokens: nil, cost: days[$0] ?? CostTotal())
        }
        return EstimatedSpend(days: series, snapshot: stamp, partial: false)
    }

    // Keep completed days when CodexBar stops refreshing. Never add two
    // sources for one day, including the day that contains the last snapshot.
    func supplement(_ trend: UsageTrend) -> EstimatedSpend {
        let boundary = Calendar.current.startOfDay(for: stamp)
        var series = trend.days
        var combined = false
        for index in series.indices {
            let date = series[index].date
            guard date < boundary, let cached = days[date], cached.dollars != nil else { continue }
            series[index].cost = cached
            combined = true
        }
        return EstimatedSpend(days: series, snapshot: combined ? stamp : nil,
                              partial: trend.partial, combined: combined)
    }
}

// Prices are USD per million tokens. Select the context tier per request,
// before aggregating. Cached input is a subset of input, as is reasoning of output.
struct ModelPricing {
    struct Rate: Decodable {
        let input: Double
        let cache_read: Double?
        let output: Double
    }
    private struct Tier: Decodable {
        struct Threshold: Decodable { let type: String; let size: Int64 }
        let tier: Threshold
        let rate: Rate
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            tier = try container.decode(Threshold.self, forKey: .tier)
            rate = try Rate(from: decoder)
        }
        private enum CodingKeys: CodingKey { case tier }
    }
    private struct Plan {
        let base: Rate
        let tiers: [(Int64, Rate)]
    }
    private var plans: [String: Plan] = [:]

    init(catalog: URL?) {
        // Offline fallback for models verified in this Mac's 2026-12-17 price catalog.
        let sol = Plan(base: Rate(input: 2, cache_read: 0.1, output: 10),
                       tiers: [(272000, Rate(input: 4, cache_read: 0.2, output: 15))])
        let astra = Plan(base: Rate(input: 8, cache_read: 0.4, output: 40),
                         tiers: [(272000, Rate(input: 16, cache_read: 0.8, output: 60))])
        plans = ["gpt-6.1-sol": sol, "gpt-6.2-sol": sol, "gpt-6.2-astra": astra, "gpt-6.3-astra": astra]
        typealias Object = [String: Any]
        guard let catalog, let data = try? Data(contentsOf: catalog),
              let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let catalog = root["catalog"] as? Object, let providers = catalog["providers"] as? Object,
              let openAI = providers["openai"] as? Object, let models = openAI["models"] as? Object else { return }
        let decoder = JSONDecoder()
        for (id, model) in models {
            guard let cost = (model as? Object)?["cost"] as? Object,
                  let bytes = try? JSONSerialization.data(withJSONObject: cost),
                  let base = try? decoder.decode(Rate.self, from: bytes) else { continue }
            var tiers: [(Int64, Rate)] = []
            if let items = cost["tiers"] as? [Object] {
                for item in items {
                    guard let bytes = try? JSONSerialization.data(withJSONObject: item),
                          let row = try? decoder.decode(Tier.self, from: bytes),
                          row.tier.type == "context" else { continue }
                    tiers.append((row.tier.size, row.rate))
                }
            }
            plans[id] = Plan(base: base, tiers: tiers.sorted { $0.0 < $1.0 })
        }
    }

    func cost(model: String, input: Int64, cached: Int64, output: Int64) -> Double? {
        guard let plan = plans[model], input >= 0, cached >= 0, cached <= input, output >= 0 else { return nil }
        let rate = plan.tiers.last(where: { input > $0.0 })?.1 ?? plan.base
        guard cached == 0 || rate.cache_read != nil else { return nil }
        return (Double(input - cached) * rate.input + Double(cached) * (rate.cache_read ?? 0)
                + Double(output) * rate.output) / 1_000_000
    }
}

// Read only the local CodexBar accounting rows for this CODEX_HOME. No CLI,
// credentials, account actions or network access are required.
struct CostCache {
    let root: URL
    static let local = CostCache(root: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/CodexBar"))
    var catalog: URL { root.appendingPathComponent("model-pricing/models-dev-v1.json") }

    private struct Row: Decodable {
        let day: String
        let pricingModel: String
        let pricingMode: String
        let input, cached, output: Int64
    }

    func read(home: URL, at now: Date, pricing: ModelPricing) -> CachedCosts? {
        let url = root.appendingPathComponent("cost-usage/cost-usage.sqlite")
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        guard let start = calendar.date(byAdding: .day, value: -29, to: today) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let first = formatter.string(from: start), last = formatter.string(from: today)

        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 250)
        var statement: OpaquePointer?
        let query = """
            SELECT u.payload, f.updated_at_ms FROM files f JOIN usage_rows u ON f.id=u.file_id
            WHERE f.home=?1 AND f.scan_complete=1 AND f.mtime_ms>=?2
            """
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let folder = home.appendingPathComponent("sessions").standardizedFileURL.path
        sqlite3_bind_text(statement, 1, folder, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_int64(statement, 2, Int64(start.timeIntervalSince1970 * 1000))
        let decoder = JSONDecoder()
        var amounts: [String: CostTotal] = [:]
        var updated: Int64 = 0
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else { return nil }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            guard let row = try? decoder.decode(Row.self, from: data) else { return nil }
            guard row.day >= first && row.day <= last else { continue }
            updated = max(updated, sqlite3_column_int64(statement, 1))
            let amount = row.pricingMode == "standard"
                ? pricing.cost(model: row.pricingModel, input: row.input, cached: row.cached, output: row.output) : nil
            amounts[row.day, default: CostTotal()].add(amount)
        }
        let stamp = Date(timeIntervalSince1970: Double(updated) / 1000)
        guard stamp >= start, stamp <= now.addingTimeInterval(60),
              amounts.values.contains(where: { $0.dollars != nil }) else { return nil }
        var days: [Date: CostTotal] = [:]
        for (key, value) in amounts {
            guard let day = formatter.date(from: key) else { return nil }
            days[day] = value
        }
        return CachedCosts(days: days, stamp: stamp)
    }
}
