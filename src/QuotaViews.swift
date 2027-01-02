import SwiftUI

private func quotaTint(_ percent: Int?, bar: Bool = false) -> Color {
    guard let percent else { return .secondary }
    if percent == 0 { return LightsPalette.red }
    if percent < 10 { return LightsPalette.amber }
    return bar ? LightsPalette.fill : .primary
}

struct QuotaPercent: View {
    let remaining: Int?
    let size: CGFloat

    var body: some View {
        (Text(remaining.map(String.init) ?? "—") +
            Text(remaining == nil ? "" : "%").font(.system(size: size >= 30 ? size * 0.69 : size, weight: .semibold)))
            .font(.system(size: size, weight: .semibold)).monospacedDigit()
            .tracking(size >= 30 ? -1.4 : 0)
            .foregroundStyle(quotaTint(remaining))
            .fixedSize()
    }
}

private struct QuotaBar: View {
    let remaining: Int?
    var body: some View {
        GeometryReader { bounds in
            Capsule().fill(Color.primary.opacity(0.13))
                .overlay(alignment: .leading) {
                    if let remaining {
                        Capsule().fill(quotaTint(remaining, bar: true))
                            .frame(width: bounds.size.width * CGFloat(remaining) / 100)
                    }
                }
        }
        .accessibilityHidden(true)
    }
}

struct QuotaStrip: View {
    static let height: CGFloat = 34
    let remaining: Int?

    var body: some View {
        HStack(spacing: 11) {
            Text("剩余额度").font(.system(size: 12)).foregroundStyle(Color.primary.opacity(0.78))
            QuotaBar(remaining: remaining).frame(height: 5)
            QuotaPercent(remaining: remaining, size: 12).frame(width: 36, alignment: .trailing)
        }
        .frame(height: Self.height)
        .padding(.horizontal, 5)
        .overlay(alignment: .top) { Divider().background(Color.primary.opacity(0.07)) }
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    func statusDetailStyle() -> some View {
        self
            .font(.system(size: 12)).monospacedDigit()
            .padding(.horizontal, 17)
            .frame(width: 318)
            .fixedSize(horizontal: false, vertical: true)
            // Let NSPopover supply the native translucent background, including its arrow.
            .tint(LightsPalette.blue)
    }
}

struct StatusHeader: View {
    let title: String
    var light: Light? = nil
    var count: String? = nil
    var note: String? = nil
    var noteHelp: String? = nil
    var busy = false
    var refreshHelp = "仅读取本机最新记录"
    let refresh: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if let light, let count {
                Text(count)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(light.tint)
                    .padding(.horizontal, 6).frame(minWidth: 20, minHeight: 18)
                    .background(light.tint.opacity(0.14), in: Capsule())
            }
            Spacer()
            if let note { Text(note).foregroundStyle(.secondary).help(noteHelp ?? note) }
            Button(action: refresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .medium))
                    .symbolEffect(.pulse, isActive: busy)
                    .frame(width: 21, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(LightsPalette.blue)
            .accessibilityLabel(busy ? "正在刷新" : "刷新")
            .disabled(busy)
            .help(refreshHelp)
        }
        .font(.system(size: 11.5)).frame(height: 42)
    }
}

// The compact row only reflects the current public signal.
struct ResetSummary {
    static func beijingRange(_ day: DateInterval, includeTime: Bool = false) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "zh_CN")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = includeTime ? "M月d日 HH:mm" : "M月d日"
        let start = format.string(from: day.start)
        let end = format.string(from: includeTime ? day.end : day.end.addingTimeInterval(-1))
        return start == end ? start : "\(start)～\(end)"
    }

    let status: String
    let lead: String?
    let source: String?
    let url: URL?
    let pending: Bool

    init(signal: ResetNotice?, now: Date, hasNews: Bool, checking: Bool) {
        guard let signal, signal.kind != .completed else {
            status = hasNews ? "暂无预告" : (checking ? "查询中…" : "预告未知")
            lead = nil
            source = nil
            url = nil
            pending = false
            return
        }
        let post = ResetNotice.post(signal.link.absoluteString)
        let author = post?.1 ?? "公开来源"
        url = post?.0
        source = signal.kind == .hint ? "查看原帖" : author
        pending = (signal.target ?? .distantFuture) <= now
        let time = signal.target.map { QuotaWindow.stamp($0) + (signal.isDeadline == true ? " 前" : "") }
        switch signal.kind {
        case .announced:
            status = pending ? "已到期 · 待确认" : "已预告"
            lead = time ?? signal.estimatedDay.map { "预计 \(Self.beijingRange($0))" }
                ?? signal.day ?? "具体时间待确认"
        case .hint:
            status = pending ? "已到期 · 待确认" : "有新线索"
            lead = time.map { "\(author) · \($0)" } ?? "\(author) 发布相关动态"
        case .rolling, .completed, .incident:
            status = signal.label
            lead = QuotaWindow.stamp(signal.posted)
        }
    }
}

private struct ResetPanelState {
    var showMethod = false
    var showSources = false
    var showEvidence = false
    var source: ResetSource?
    var timeline = TrendSelection()
}

private struct ResetTimeline: View {
    let stats: ResetStatistics
    @Binding var selection: TrendSelection
    @FocusState private var focus: Date?

    private var active: Date? { selection.locked ?? selection.hovered }

    private func stamp(_ date: Date, time: Bool = false) -> String {
        let parts = ResetStatistics.calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return time ? String(format: "%02d:%02d", parts.hour!, parts.minute!)
                    : String(format: "%02d/%02d", parts.month!, parts.day!)
    }

    private var diamond: some View {
        RoundedRectangle(cornerRadius: 1).fill(LightsPalette.green)
            .frame(width: 6, height: 6).rotationEffect(.degrees(45))
    }

    private func marker(_ date: Date) -> some View {
        let count = stats.entries[date]?.count ?? 0
        return Button {
            selection.toggle(date)
            selection.hovered = nil
        } label: {
            ZStack {
                if count == 0 {
                    Circle().fill(Color.secondary.opacity(0.55)).frame(width: 3, height: 3)
                } else {
                    diamond
                    if count > 1 { diamond.offset(y: -9) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(date == active ? LightsPalette.blue.opacity(0.22) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focused($focus, equals: date)
        .accessibilityLabel("\(stamp(date))，\(count) 次重置")
        .accessibilityAddTraits(date == selection.locked ? .isSelected : [])
        .onHover { inside in
            if inside && selection.locked == nil { selection.hovered = date }
            else if selection.hovered == date { selection.hovered = nil }
        }
    }

    private func tooltip(_ date: Date) -> some View {
        let list = stats.entries[date] ?? []
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(stamp(date)).fontWeight(.semibold)
                Spacer()
                if selection.locked != nil {
                    Button { selection = TrendSelection() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain).accessibilityLabel("解除锁定")
                } else { Text("点击锁定").foregroundStyle(.secondary) }
            }
            if list.isEmpty { Text("当天无提前重置记录").foregroundStyle(.secondary) }
            ForEach(list.indices, id: \.self) { i in
                HStack {
                    Text(stamp(list[i].date, time: true))
                    Spacer()
                    Text(list[i].change).foregroundStyle(LightsPalette.green)
                }
                Text(list[i].gap).foregroundStyle(.secondary).font(.system(size: 10))
            }
        }
        .font(.system(size: 11)).padding(9).frame(width: 182).fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .shadow(color: .black.opacity(0.2), radius: 5, y: 2)
        .allowsHitTesting(selection.locked != nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(stats.days, id: \.self) { date in marker(date) }
                }
                .background(Divider().padding(.horizontal, 4))
                .overlay(alignment: .bottomLeading) {
                    if let active, let index = stats.days.firstIndex(of: active) {
                        let center = (CGFloat(index) + 0.5) * geo.size.width / CGFloat(stats.days.count)
                        tooltip(active).offset(x: max(0, min(geo.size.width - 182, center - 91)), y: -29)
                    }
                }
            }.frame(height: 27)
            HStack {
                Text(stamp(stats.days[0]))
                Spacer()
                diamond
                Text("提前恢复至 100%")
                Spacer()
                Text(stamp(stats.days[29]))
            }.font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end, .escape]) { key in
            guard let index = stats.days.firstIndex(where: { $0 == focus }) else { return .ignored }
            switch key.key {
            case .leftArrow: focus = stats.days[max(0, index - 1)]
            case .rightArrow: focus = stats.days[min(stats.days.count - 1, index + 1)]
            case .home: focus = stats.days.first
            case .end: focus = stats.days.last
            case .escape: selection = TrendSelection(); return .handled
            default: return .ignored
            }
            selection.locked = nil
            selection.hovered = focus
            return .handled
        }
        .onChange(of: stats.days.first) { selection = TrendSelection() }
    }
}

private extension ResetSource {
    var detail: (name: String, purpose: String, page: String) {
        switch self {
        case .tracker: return ("Retro AI", "公开重置记录和原帖", "https://retroaitracker.com/codex-resets")
        case .radar: return ("Reset Radar", "核对公开重置事件", "https://codexreset.today/api/")
        case .signals: return ("社交动态", "Tibo 等公开账号的最新线索", "https://codexreset.ai/developers/")
        case .resets, .forecast: return ("CodexReset", "已公布的重置安排", "https://codexreset.ai/developers/")
        case .releases: return ("OpenAI 新闻", "模型发布动态", "https://openai.com/news/")
        case .status: return ("服务状态", "服务故障公告", "https://status.openai.com/")
        }
    }
}

private struct ResetPrediction: View {
    @Binding var panel: ResetPanelState
    @ObservedObject var model: Dashboard
    @Binding var expanded: Bool
    private let blue = LightsPalette.blue
    private var report: ResetForecast { model.resetForecast }
    private var now: Date { model.now }

    var body: some View {
        let assessment = ResetAssessment(report: report, now: now, observed: model.quotaRecovery,
                                         weeklyRecoveries: model.weeklyRecoveries)
        let signal = assessment.signal
        let summary = ResetSummary(signal: signal, now: now,
                                   hasNews: assessment.hasNews, checking: model.checkingResets)
        let tint: Color = switch signal?.kind {
        case .announced: summary.pending ? LightsPalette.amber : LightsPalette.green
        case .hint, .rolling: LightsPalette.amber
        default: .secondary
        }
        return VStack(alignment: .leading, spacing: 6) {
            Button { expanded.toggle(); panel.timeline = TrendSelection() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.fill").foregroundStyle(blue).font(.system(size: 12))
                    Text("提前重置").font(.system(size: 12.5, weight: .semibold))
                    Image(systemName: expanded ? "info.circle.fill" : "info.circle")
                        .foregroundStyle(expanded ? blue : .secondary)
                    Spacer(minLength: 1)
                    if signal != nil { Circle().fill(tint).frame(width: 6, height: 6) }
                    Text(summary.status).font(.system(size: 11.5, weight: .medium)).foregroundStyle(tint)
                }
                .lineLimit(1).minimumScaleFactor(0.82).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "收起重置详情" : "查看本机重置统计、近期事件和数据来源")
            .accessibilityValue(expanded ? "已展开" : "已收起")
            if let lead = summary.lead {
                HStack(spacing: 6) {
                    Text(signal?.kind == .announced && signal?.target != nil ? "预计 " + lead + "重置" : lead)
                        .font(.system(size: 13, weight: .semibold))
                        .help(signal?.kind == .announced ? signal?.target.map(timingHelp) ?? lead : lead)
                    Spacer(minLength: 1)
                    if let url = summary.url, let source = summary.source {
                        Link(destination: url) {
                            HStack(spacing: 2) {
                                Text(source)
                                Image(systemName: "arrow.up.right").font(.system(size: 10.5))
                            }
                        }
                        .buttonStyle(.plain).foregroundStyle(blue).help("查看公开原帖")
                    }
                }
                .lineLimit(1).minimumScaleFactor(0.85)
                .opacity(sourcesDelayed && signal.map { isCached($0) } == true ? 0.7 : 1)
                if let signal, signal.kind == .announced, let target = signal.target, target > now {
                    let remaining = ResetStatistics.duration(target.timeIntervalSince(now))
                    Text((signal.isDeadline == true ? "距预计截止时间 " : "距预计重置 ") + remaining)
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                } else if signal?.estimatedDay != nil && signal?.target == nil {
                    Text("北京时间 · 具体时刻待确认").font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            if expanded { details(assessment) }
        }
        .padding(.vertical, 11)
    }

    private func isCached(_ signal: ResetNotice) -> Bool {
        !report.feeds.contains { $0.current(now) && !report.failed.contains($0.source) && $0.notices.contains(signal) }
    }

    private var checkTime: String {
        if model.checkingResets { return "检查中…" }
        guard let stamp = report.checked else { return "尚未检查" }
        let minutes = max(0, Int(now.timeIntervalSince(stamp) / 60))
        if !report.feeds.contains(where: { $0.current(now) }) { return "来源不可用" }
        if ResetSource.activeSources.allSatisfy({ report.failed.contains($0) }) { return "使用缓存" }
        if sourcesDelayed { return "部分来源延迟" }
        if minutes < 1 { return "刚刚检查" }
        if minutes < 60 { return "\(minutes) 分钟前检查" }
        return "\(minutes / 60) 小时前检查"
    }

    private func line(_ title: String, _ value: String, tint: Color = Color.primary.opacity(0.88)) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 1)
            Text(value).foregroundStyle(tint)
        }
        .lineLimit(1).minimumScaleFactor(0.86).font(.system(size: 11.5))
        .accessibilityElement(children: .combine)
    }

    private func timingHelp(_ time: Date) -> String {
        if time <= now { return "已到预告时间，等待发放确认。请以本机读数为准。" }
        if let quota = model.quota, let window = quota.lowest(at: now) {
            if time >= window.reset { return "预告时间晚于当前周期结束，预计本周期用不上。" }
            if case .early(let end) = model.pace(for: window, recorded: quota.recorded) {
                return time < end ? "预告时间早于预计用完时间。适用套餐与实际到账仍需确认。" : "预计会先用完额度，预告时间在此之后。"
            }
        }
        return "已有公开预告，时间按本地时区显示。适用范围请查看原帖。"
    }

    private func statistic(_ title: String, _ number: String?, unit: String) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(number ?? "—").font(.system(size: 18, weight: .semibold))
                if number != nil { Text(unit).font(.system(size: 11)) }
            }
        }
        .frame(maxWidth: .infinity)
        .lineLimit(1).minimumScaleFactor(0.8)
        .accessibilityElement(children: .combine)
    }

    private func statistics(_ stats: ResetStatistics) -> some View {
        let ready = model.trend != nil
        let average = stats.averageDays.map { $0 < 0.05 ? "<0.1" : String(format: "%.1f", $0) }
        return VStack(alignment: .leading, spacing: 6) {
            Button { panel.showMethod.toggle(); panel.timeline = TrendSelection() } label: {
                HStack {
                    Text("重置统计").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Image(systemName: panel.showMethod ? "info.circle.fill" : "info.circle")
                        .foregroundStyle(panel.showMethod ? blue : .secondary)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("查看统计口径")
            .accessibilityValue(panel.showMethod ? "已展开" : "已收起")
            HStack(spacing: 0) {
                statistic("近 7 天", ready ? String(stats.week) : nil, unit: "次")
                Divider().frame(height: 30)
                statistic("近 30 天", ready ? String(stats.month) : nil, unit: "次")
                Divider().frame(height: 30)
                statistic("平均间隔", ready ? average : nil, unit: "天")
            }
            if ready {
                ResetTimeline(stats: stats, selection: $panel.timeline).zIndex(1)
            }
            Group {
                if !ready && !model.trendUnavailable {
                    Text("正在读取本机记录…")
                } else if ready && stats.month == 0 && !model.trendUnavailable && model.trend?.partial != true {
                    Text("近 30 天未观察到本机提前重置。")
                } else if stats.month == 1 {
                    Text("近 30 天仅 1 次恢复，暂无法计算平均间隔。")
                }
                if panel.showMethod {
                    Text("按北京时间统计含今天的近 7、30 个自然日。仅计本机周额度提前恢复至 100% 的次数，同一次只计一次，双菱形表示同日多次，排除常规到期。平均间隔取近 30 天相邻两次恢复的时间差均值，至少需要两次记录。")
                }
            }
            .font(.system(size: 10.5)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func updates(_ assessment: ResetAssessment) -> some View {
        if let url = assessment.tiboPauseURL, let post = assessment.last {
            Link(destination: url) { line("Tibo 动态", "原帖 ↗", tint: blue) }
                .buttonStyle(.plain)
            Text("近期暂无更多重置计划").font(.system(size: 14, weight: .semibold))
                .help("Tibo 表示短期内这是最后一次重置，未说明具体时长。")
            Text(QuotaWindow.stamp(post.posted)).foregroundStyle(.secondary)
        } else if let notice = assessment.tibo, notice.link != assessment.signal?.link,
                  let (url, _) = ResetNotice.post(notice.link.absoluteString) {
            Link(destination: url) { line("Tibo 动态", notice.label + " ↗", tint: blue) }
                .buttonStyle(.plain)
        }
        if let signal = assessment.signal, signal.target == nil, let day = signal.estimatedDay {
            Text("北京时间 \(ResetSummary.beijingRange(day, includeTime: true))，具体时刻待确认。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if !assessment.events.isEmpty {
            line("近期事件", assessment.events.joined(separator: " · "))
                .help(assessment.events.joined(separator: "\n"))
        }
        if assessment.tiboPauseURL != nil || (assessment.tibo != nil && assessment.tibo?.link != assessment.signal?.link)
            || assessment.signal?.estimatedDay != nil || !assessment.events.isEmpty {
            Divider().padding(.vertical, 2)
        }
    }

    private func record(_ stats: ResetStatistics, _ last: ResetNotice?) -> some View {
        let date = stats.latest ?? last?.posted
        let elapsed = stats.elapsed(publicReset: last?.posted)
        return VStack(spacing: 4) {
            HStack {
                Text("上次重置").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(date == nil || elapsed == "刚刚" ? elapsed : elapsed + "前")
                    .font(.system(size: 13, weight: .semibold))
            }
            Button { panel.showEvidence.toggle(); panel.timeline = TrendSelection() } label: {
                HStack {
                    Text(date.map(QuotaWindow.stamp) ?? "—").foregroundStyle(.secondary)
                    Spacer()
                    Text(stats.latest != nil ? "✓ 本机已恢复" : last != nil ? "公开记录" : "暂无记录")
                        .foregroundStyle(stats.latest != nil ? LightsPalette.green : .secondary)
                    if date != nil {
                        Image(systemName: panel.showEvidence ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(date == nil)
            .help("查看公开消息、本机首次观察时间及额度变化")
            .accessibilityValue(panel.showEvidence ? "已展开" : "已收起")
            if panel.showEvidence && date != nil {
                VStack(spacing: 5) {
                    if let last, let (url, _) = ResetNotice.post(last.link.absoluteString) {
                        Link(destination: url) { line("最近公开消息", "\(QuotaWindow.stamp(last.posted)) ↗", tint: blue) }
                            .buttonStyle(.plain)
                    }
                    if let event = stats.lastEntry {
                        line("本机首次观察", QuotaWindow.stamp(event.date))
                        line("周额度变化", event.change)
                    }
                }
                .padding(8).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
            }
        }
    }

    private func details(_ assessment: ResetAssessment) -> some View {
        let stats = model.resetStatistics
        return VStack(alignment: .leading, spacing: 6) {
            updates(assessment)
            record(stats, assessment.last)
            Divider().padding(.vertical, 2)
            statistics(stats)
            Divider().padding(.vertical, 2)
            sources(assessment)
        }
        .font(.system(size: 11.5)).tint(blue)
        .padding(10).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, -5).padding(.top, 3)
    }

    private var sourcesDelayed: Bool {
        report.checked != nil && ResetSource.activeSources.contains { report.availability($0, at: now) != .current }
    }

    private func sourceRow(_ source: ResetSource) -> some View {
        let info = source.detail
        let state = report.availability(source, at: now)
        let stamp = report.feeds.first { $0.source == source }.map { QuotaWindow.stamp($0.updated) }
        let color = state == .current ? LightsPalette.green : LightsPalette.amber
        return VStack(alignment: .leading, spacing: 4) {
            Button { panel.source = panel.source == source ? nil : source } label: {
                HStack(spacing: 5) {
                    Circle().fill(color).frame(width: 6, height: 6)
                    Text(info.name)
                    Spacer(minLength: 1)
                    Text(state == .current ? (stamp ?? "") + (source.isRSS || source == .status ? " 获取" : " 更新") : state.rawValue)
                        .foregroundStyle(state == .current ? Color.secondary : color)
                    Image(systemName: panel.source == source ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                }.lineLimit(1).minimumScaleFactor(0.85).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if panel.source == source {
                Text(info.purpose).foregroundStyle(.secondary)
                if state == .cached || state == .delayed {
                    Text((state == .cached ? "本次未更新，使用缓存" : "记录已过期，已停止使用") + " · " + (stamp ?? ""))
                        .fixedSize(horizontal: false, vertical: true)
                } else if state == .missing {
                    Text("本次未取得有效记录。").foregroundStyle(.secondary)
                }
                Link("查看来源 ↗", destination: URL(string: info.page)!).foregroundStyle(blue)
            }
        }.font(.system(size: 11))
    }

    @ViewBuilder private func sources(_ assessment: ResetAssessment) -> some View {
        if model.trendUnavailable || model.trend?.partial == true {
            Text(model.trend == nil ? "本机记录暂不可用" : "部分本机记录暂不可用，仅统计可读记录。")
                .font(.system(size: 10.5)).foregroundStyle(LightsPalette.amber)
        }
        Button { panel.showSources.toggle(); panel.timeline = TrendSelection() } label: {
            HStack {
                Text("数据来源")
                Image(systemName: panel.showSources ? "info.circle.fill" : "info.circle")
                Spacer()
                Text(checkTime).foregroundStyle(sourcesDelayed ? LightsPalette.amber : Color.secondary)
            }.foregroundStyle(blue).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(panel.showSources ? "已展开" : "已收起")
        if panel.showSources {
            ForEach(ResetSource.activeSources, id: \.self) { source in sourceRow(source) }
            if let incident = assessment.incident, incident.link.scheme == "https", incident.link.host == "status.openai.com" {
                Link("Codex 服务异常 · 查看 OpenAI 状态 ↗", destination: incident.link)
            }
            if let release = assessment.release, release.link.scheme == "https", release.link.host == "openai.com" {
                Link("\(release.name) 发布 · OpenAI ↗", destination: release.link)
            }
            Divider()
            HStack {
                Text("最近检查 " + (report.checked.map(QuotaWindow.stamp) ?? "—")).foregroundStyle(.secondary)
                Spacer()
                Button("重新检查 ↻", action: model.refreshQuota)
                    .buttonStyle(.plain).foregroundStyle(blue)
                    .disabled(model.checkingResets || !report.due(at: now, manual: true))
                    .help("公开数据每分钟最多刷新一次")
            }.font(.system(size: 11))
        }
    }
}

struct QuotaDetails: View {
    @ObservedObject var model: Dashboard
    var heightLimit: CGFloat = 720
    @State private var expanded = false
    @State private var resetPanel = ResetPanelState()
    @State private var costInfo: String?
    @State private var spendExpanded = false
    @State private var paceExpanded = false
    // Keep the same selection when opening details switches ViewThatFits to scrolling.
    @State private var chartSelection = TrendSelection()
    @State private var quotaHelp = false

    var body: some View {
        // Keep the normal popover at its natural height. Allow scrolling on
        // smaller screens and when multiple quota windows or details are open.
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }.frame(height: heightLimit)
        }
        .frame(maxHeight: heightLimit)
        .statusDetailStyle()
        .task(id: model.weeklyPoint) { await model.updateEstimate() }
    }

    private var content: some View {
        let windows = model.quota?.active(at: model.now) ?? []
        return VStack(alignment: .leading, spacing: 0) {
            StatusHeader(title: "Codex 额度", note: model.quotaFreshness,
                         noteHelp: model.quotaSummary, busy: model.readingQuota,
                         refreshHelp: "刷新本机额度和公开预告，公开数据每分钟最多刷新一次",
                         refresh: model.refreshQuota)
            if windows.isEmpty {
                Text(model.quotaSummary)
                    .frame(maxWidth: .infinity, minHeight: 72).foregroundStyle(.secondary)
            } else if let snapshot = model.quota {
                ForEach(windows.indices, id: \.self) { i in
                    if i > 0 { Divider() }
                    section(windows[i], recorded: snapshot.recorded)
                }
            }
            Divider()
            ResetPrediction(panel: $resetPanel, model: model, expanded: $expanded)
            Divider()
            HStack(spacing: 16) {
                amount("今日预估", model.spend?.today)
                Divider().frame(height: 36)
                amount("近 30 天预估", model.spend?.month)
            }
            .padding(.top, 12).padding(.bottom, 5)
            .opacity(model.spendUnavailable ? 0.65 : 1)
            .help(spendHint)
            if costInfo != nil {
                Text(spendHint)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 11)
            }
            SpendChart(spend: model.spend, loading: model.readingSpend,
                       unavailable: model.spendUnavailable, expanded: $spendExpanded,
                       selection: $chartSelection)
                .padding(.bottom, spendExpanded ? 11 : 5)
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "chart.bar.fill").foregroundStyle(.secondary)
                Text("近 30 天用量").font(.system(size: 12.5, weight: .semibold))
                if model.trendUnavailable && model.trend != nil {
                    Text("上次结果").font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            .frame(height: 35)
            .accessibilityAddTraits(.isHeader)
            if let trend = model.trend {
                UsageChart(trend: trend, selection: $chartSelection, quotaHelp: $quotaHelp)
                    .padding(.bottom, 13).opacity(model.trendUnavailable ? 0.65 : 1)
            } else {
                HStack {
                    if model.readingTrend { ProgressView().controlSize(.small) }
                    Text(model.readingTrend ? "正在汇总本机用量…" : "读取失败，正在自动重试")
                }
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 103).padding(.bottom, 13)
            }
        }
    }

    private var spendHint: String {
        if model.spendUnavailable {
            return model.spend == nil ? "读取失败，正在自动重试" : "读取失败，显示上次预估"
        }
        return model.spend?.hint ?? (model.readingSpend ? "正在读取本机用量…" : "暂无可计价的本机记录")
    }

    private func amount(_ label: String, _ total: CostTotal?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Button { costInfo = costInfo == label ? nil : label } label: {
                HStack(spacing: 4) {
                    Text(label)
                    Image(systemName: costInfo == label ? "info.circle.fill" : "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(costInfo == label ? LightsPalette.blue : Color.secondary)
                }
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label)费用说明")
            .accessibilityHint(spendHint)
            Text(total?.text ?? (model.readingSpend ? "…" : "—"))
                .font(.system(size: 19, weight: .semibold)).tracking(-0.55)
                .lineLimit(1).minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ window: QuotaWindow, recorded: Date) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(window.label.replacingOccurrences(of: "额度", with: "剩余"))
                        .foregroundStyle(.secondary)
                    QuotaPercent(remaining: window.remaining, size: 40)
                        .opacity(model.quotaRetrying ? 0.65 : 1)
                }
                Spacer(minLength: 2)
                VStack(alignment: .trailing, spacing: 5) {
                    Text(window.resetLabel(at: model.now))
                        .font(.system(size: 13, weight: .semibold))
                    Text(QuotaWindow.stamp(window.reset))
                        .foregroundStyle(.secondary).font(.system(size: 11.5))
                }
                .padding(.bottom, 4)
                .help("\(window.countdown(at: model.now))后自动重置")
            }
            .lineLimit(1).minimumScaleFactor(0.85)
            QuotaBar(remaining: window.remaining).frame(height: 7)
                .opacity(model.quotaRetrying ? 0.65 : 1)
            forecast(window, recorded: recorded)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 4).padding(.bottom, 13)
    }

    @ViewBuilder private func forecast(_ window: QuotaWindow, recorded: Date) -> some View {
        let pace = model.pace(for: window, recorded: recorded)
        switch pace {
        case .tooSoon:
            Label("记录不足，暂时无法预测", systemImage: "clock").foregroundStyle(.secondary)
        case .stale:
            Label("等待最新记录，暂不预测", systemImage: "clock").foregroundStyle(.secondary)
        case .empty:
            Label("本周期额度已用尽", systemImage: "clock").foregroundStyle(LightsPalette.red)
        case .enough, .early:
            if let estimate = model.weeklyEstimate, estimate.matches(window, at: recorded) {
                VStack(alignment: .leading, spacing: 8) {
                    Button { paceExpanded.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "clock")
                            Text(paceLabel(estimate)).lineLimit(1).minimumScaleFactor(0.85)
                            Image(systemName: paceExpanded ? "info.circle.fill" : "info.circle")
                                .font(.system(size: 11))
                        }
                        .fontWeight(.medium)
                        .foregroundStyle(estimate.lower == nil ? Color.secondary : LightsPalette.amber)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(paceExpanded ? "已展开" : "已收起")
                    .help(estimate.estimate.map { "综合估计 · \(QuotaWindow.stamp($0)) 用尽。点击查看不同用量情景。" }
                          ?? "点击查看持续使用和日常作息下的估计")
                    if paceExpanded { paceDetails(estimate) }
                }
            } else if window.minutes == 10080 && model.readingTrend && model.trend == nil {
                Label("正在分析历史用量…", systemImage: "clock").foregroundStyle(.secondary)
            } else if case .early(let end) = pace {
                let left = Self.approximate(end.timeIntervalSince(model.now))
                Label("按本轮均速还能用 \(left)", systemImage: "clock")
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .fontWeight(.medium).foregroundStyle(LightsPalette.amber)
                    .help("按本周期平均消耗速度，预计 \(QuotaWindow.stamp(end)) 用完。")
            } else {
                Label("预计可用到下次重置", systemImage: "clock")
                    .foregroundStyle(.secondary).help("按本周期平均消耗速度估算")
            }
        }
    }

    private func paceLabel(_ estimate: WeeklyEstimate) -> String {
        guard let lower = estimate.lower else { return "预计可用到下次重置" }
        let a = lower.timeIntervalSince(model.now)
        guard a > 0 else { return "近期强度变化较大，等待新记录" }
        guard let upper = estimate.upper else {
            let short = Self.approximate(a)
            if estimate.sustained == lower { return "按近期强度约 \(short) 用完" }
            return "预计可用 \(short)～下次重置"
        }
        let b = upper.timeIntervalSince(model.now)
        let scale = b < 7200 ? 60.0 : 3600.0
        let unit = scale == 60 ? "分钟" : "小时"
        let low = Int(a / scale), high = Int(ceil(b / scale))
        if low == 0 && b >= 7200 { return "预计还能用不到 1 小时至约 \(high) 小时" }
        guard low > 0, b - a >= scale else {
            return "预计还能用 " + Self.approximate((estimate.estimate ?? lower).timeIntervalSince(model.now))
        }
        return "预计还能用 \(low)～\(high) \(unit)"
    }

    private func paceDetails(_ estimate: WeeklyEstimate) -> some View {
        func duration(_ end: Date?) -> String {
            guard let end else { return "可用到重置" }
            guard end > model.now else { return "等待最新记录" }
            return "约 " + Self.approximate(end.timeIntervalSince(model.now))
        }
        func row(_ title: String, _ value: String) -> some View {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(value).lineLimit(1).minimumScaleFactor(0.85)
            }
        }
        return VStack(alignment: .leading, spacing: 5) {
            row("综合估计", duration(estimate.estimate))
            row("持续近期强度", estimate.recentRate == nil ? "样本不足" : duration(estimate.sustained))
            row("按日常作息", duration(estimate.usual))
            row("当前消耗趋势", estimate.direction)
                .help(String(format: "按作息估算，平均每天消耗 %.1f 个百分点", estimate.dailyRate))
            if let rate = estimate.recentRate {
                row("近期每小时消耗", String(format: "%.1f 个百分点", rate))
            }
            if let end = estimate.estimate {
                Text("预计 \(QuotaWindow.stamp(end)) 用尽，比常规重置早\(Self.approximate(estimate.sample.reset - end.timeIntervalSince1970, compact: true))。")
                    .foregroundStyle(.secondary)
            }
            Divider()
            Text("参考近 14 天作息和最近 1、3、6 小时的消耗。区间仅比较使用强度，实际时间可能超出范围，未计入提前重置。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11.5)).padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, -5)
    }

    private static func approximate(_ interval: TimeInterval, compact: Bool = false) -> String {
        let hours = interval / 3600
        if hours < 1.0 / 60 { return "不到 1 分钟" }
        if hours < 1 { return "\(Int(hours * 60)) 分钟" }
        if compact {
            return hours >= 36 ? "约 \(Int((hours / 24).rounded())) 天" : "约 \(Int(hours.rounded())) 小时"
        }
        let h = Int(hours)
        if h >= 24 { return "\(h / 24) 天" + (h % 24 == 0 ? "" : " \(h % 24) 小时") }
        let minutes = Int(hours * 60) % 60
        return "\(h) 小时" + (minutes == 0 ? "" : " \(minutes) 分钟")
    }
}

struct TrendSelection {
    var locked: Date?
    var hovered: Date?

    func active(in days: [UsageDay]) -> UsageDay {
        days.first { $0.date == hovered } ?? days.first { $0.date == locked } ?? days.last!
    }

    mutating func toggle(_ date: Date) {
        locked = locked == date ? nil : date
    }
}

private extension DailyQuota {
    static func time(_ point: WeeklyPoint) -> String {
        let date = Date(timeIntervalSince1970: point.time)
        let parts = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour!, parts.minute!)
    }

    func note(afterGap gap: Int) -> String {
        guard let rise else {
            if first.left == 100, gap > 0 {
                return "\(Self.time(first)) 首次读到 100%，此前 \(gap) 天没有额度记录。"
            }
            return "当天最后一次记录于 \(Self.time(last))，剩余 \(last.left)%。"
        }
        let at = Self.time(rise.current)
        if rise.restored { return "\(at) 剩余额度从 \(rise.previous.left)% 恢复至 100%。" }
        let changed = abs(rise.current.reset - rise.previous.reset) > 120
        return "\(at) 读到 \(rise.current.left)%，上一条为 \(rise.previous.left)%。"
            + (changed ? "重置时间已变化。" : "重置时间未变。")
    }
}

private struct SpendChart: View {
    let spend: EstimatedSpend?
    let loading: Bool
    let unavailable: Bool
    @Binding var expanded: Bool
    @Binding var selection: TrendSelection

    var body: some View {
        let days = spend?.days ?? []
        let chosen = days.isEmpty ? nil : selection.active(in: days)
        VStack(spacing: 5) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 11)
                    Text("每日预估")
                    Spacer()
                    if expanded, let chosen {
                        if unavailable { Text("上次结果").foregroundStyle(.secondary) }
                        Text("\(chosen.label) · \(chosen.cost.text)").monospacedDigit()
                    }
                }
                .frame(height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(LightsPalette.spend)
            .accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded {
                if let chosen, spend?.month.dollars != nil {
                    TrendColumns(days: days, active: chosen.date, selection: $selection, kind: .spend)
                        .overlay(alignment: .bottom) { Divider() }
                        .opacity(unavailable ? 0.65 : 1)
                    HStack {
                        Text(days[0].label)
                        Spacer()
                        Text(days[(days.count - 1) / 2].label)
                        Spacer()
                        Text(days[days.count - 1].label)
                    }
                    .foregroundStyle(.secondary)
                } else {
                    Text(loading ? "正在读取本机用量…" : unavailable ? "读取失败，正在自动重试" : "近 30 天暂无可计价的本机记录")
                        .foregroundStyle(.secondary).frame(height: 48)
                }
            }
        }
        .font(.system(size: 11.5))
    }
}

private struct UsageChart: View {
    let trend: UsageTrend
    @Binding var selection: TrendSelection
    @Binding var quotaHelp: Bool
    private let blue = LightsPalette.blue
    private let helpText = "蓝点是当天最后一次记录的周剩余额度。绿色菱形标记本机读到提前恢复至 100% 的日期。缺记录处断开，0% 表示已用尽。点击任一天查看当天范围。"

    var body: some View {
        let days = trend.days
        let chosen = selection.active(in: days)
        let locked = days.first { $0.date == selection.locked }
        VStack(alignment: .leading, spacing: 6) {
            if trend.total > 0 {
                HStack {
                    Text("本机合计")
                    Text("\(UsageTrend.short(trend.total)) tokens").foregroundStyle(blue)
                    Spacer()
                    Text("\(chosen.label) · \(chosen.tokens.map(UsageTrend.short) ?? "—")")
                        .help(chosen.tokens.map { "\($0.formatted()) tokens" } ?? "无本机记录")
                }
                .accessibilityElement(children: .combine)
                TrendColumns(days: days, active: chosen.date, selection: $selection, kind: .tokens)
                    .overlay(alignment: .bottom) { Divider() }
                axis(trend.partial ? "仅含可读记录" : days[14].label)
                    .help("按本机自然日统计 Codex 桌面会话和子任务。缺失的记录显示为 —，不代表用量为零。")
            } else {
                Text("近 30 天暂无本机用量记录")
                    .font(.system(size: 12)).frame(maxWidth: .infinity, minHeight: 103)
            }
            Divider().padding(.vertical, 6)
            HStack(spacing: 5) {
                Image(systemName: "chart.xyaxis.line").font(.system(size: 13))
                Text("近 30 天额度").font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary).accessibilityAddTraits(.isHeader)
                Button { quotaHelp.toggle() } label: {
                    Image(systemName: quotaHelp ? "info.circle.fill" : "info.circle")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain).accessibilityLabel("额度统计说明").help(helpText)
                Spacer(minLength: 0)
                Image(systemName: "diamond.fill").font(.system(size: 7)).foregroundStyle(LightsPalette.green)
                Text("恢复至 100%").font(.system(size: 10.5))
            }
            if quotaHelp {
                Text(helpText).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 5) {
                Text("周额度剩余")
                Text(chosen.quota.map { "\($0.last.left)%" } ?? "—")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(blue)
                Spacer()
                if chosen.date == locked?.date {
                    Image(systemName: "pin.fill").foregroundStyle(blue).accessibilityLabel("已锁定")
                }
                Text("\(chosen.label) · \(chosen.quota.map { DailyQuota.time($0.last) } ?? "无记录")")
            }
            .accessibilityElement(children: .combine)
            QuotaPlot(days: days, active: chosen.date)
                .frame(height: 79)
                .overlay { TrendColumns(days: days, active: chosen.date, selection: $selection, kind: .quota) }
            axis("\(days.compactMap(\.quota).count) 天有记录")
            if let locked { details(locked) }
        }
        .foregroundStyle(.secondary).font(.system(size: 11))
    }

    private func axis(_ middle: String) -> some View {
        HStack {
            Text(trend.days[0].label)
            Spacer()
            Text(middle)
            Spacer()
            Text(trend.days[29].label)
        }
    }

    private func details(_ day: UsageDay) -> some View {
        let gap = trend.days.prefix { $0.date < day.date }.reversed().prefix { $0.quota == nil }.count
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("\(day.label) · 已锁定").fontWeight(.semibold).foregroundStyle(.primary)
                Spacer()
                Button("取消锁定") { selection.locked = nil }.buttonStyle(.plain).foregroundStyle(blue)
            }
            if let quota = day.quota {
                HStack {
                    Text("最低 \(quota.minimum)%")
                    Spacer()
                    Text("最高 \(quota.maximum)%")
                    Spacer()
                    Text("末次 \(quota.last.left)%")
                }
                .foregroundStyle(.primary)
            }
            Text(day.quota?.note(afterGap: gap) ?? "当天没有周额度记录，无法根据 token 用量推算。")
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(9).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, -4).padding(.top, 3)
    }
}

// Equal-width hit areas include days without readings. All plots use the
// same dates, even when their data coverage differs.
private struct TrendColumns: View {
    let days: [UsageDay]
    let active: Date
    @Binding var selection: TrendSelection
    enum Kind { case tokens, spend, quota }
    let kind: Kind

    private func value(_ day: UsageDay) -> Double? {
        switch kind {
        case .tokens: return day.tokens.map { Double($0) }
        case .spend: return day.cost.dollars
        case .quota: return nil
        }
    }

    private func label(_ day: UsageDay) -> String {
        if kind == .spend { return "\(day.label) · 预估费用 \(day.cost.text)" }
        return "\(day.label) · \(day.tokens.map { "\($0) tokens" } ?? "用量无记录") · \(day.quota.map { "周额度剩余 \($0.last.left)%" } ?? "额度无记录")"
    }

    @FocusState private var focus: Date?

    var body: some View {
        let peak = days.compactMap(value).max() ?? 0
        let height: CGFloat = kind == .spend ? 48 : kind == .tokens ? 63 : 79
        let tint = kind == .spend ? LightsPalette.spend : LightsPalette.blue
        let fill = kind == .spend ? tint : LightsPalette.fill
        let muted = kind == .spend ? tint : LightsPalette.chart
        HStack(alignment: .bottom, spacing: 0) {
            ForEach(days, id: \.date) { day in
                let highlighted = day.date == active
                Button { selection.toggle(day.date) } label: {
                    Color.clear
                        .overlay(alignment: .bottom) {
                            if let amount = value(day) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(highlighted ? fill : muted.opacity(0.55))
                                    .frame(height: max(1.5, peak > 0 ? (height - 1) * (amount / peak) : 0))
                                    .padding(.horizontal, 1.5)
                            }
                        }
                        .background(highlighted ? tint.opacity(0.09) : .clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label(day))
                .accessibilityAddTraits(day.date == selection.locked ? .isSelected : [])
                .focused($focus, equals: day.date)
                .onHover { inside in
                    if inside { selection.hovered = day.date }
                    else if selection.hovered == day.date { selection.hovered = nil }
                }
            }
        }
        .frame(height: height)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end, .escape]) { key in
            guard let index = days.firstIndex(where: { $0.date == focus }) else { return .ignored }
            switch key.key {
            case .leftArrow: focus = days[max(index - 1, 0)].date
            case .rightArrow: focus = days[min(index + 1, days.count - 1)].date
            case .home: focus = days.first?.date
            case .end: focus = days.last?.date
            case .escape: selection = TrendSelection(); return .handled
            default: return .ignored
            }
            selection.hovered = focus
            return .handled
        }
        .onChange(of: focus) { old, new in
            if new == nil && selection.hovered == old { selection.hovered = nil }
        }
    }
}

private struct QuotaPlot: View {
    let days: [UsageDay]
    let active: Date

    var body: some View {
        Canvas { context, size in
            let step = size.width / CGFloat(days.count)
            let top: CGFloat = 9, bottom = size.height - 9
            let line = LightsPalette.fill
            let green = LightsPalette.green
            func position(_ index: Int, _ percent: Int) -> CGPoint {
                CGPoint(x: step * (CGFloat(index) + 0.5), y: bottom - (bottom - top) * CGFloat(percent) / 100)
            }
            for percent in [0, 50, 100] {
                let y = position(0, percent).y
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(grid, with: .color(.primary.opacity(0.13)),
                               style: StrokeStyle(lineWidth: 0.8, dash: percent == 50 ? [3, 3] : []))
            }
            context.draw(Text("100%").font(.system(size: 8)), at: .zero, anchor: .topLeading)
            context.draw(Text("0%").font(.system(size: 8)), at: CGPoint(x: 0, y: size.height), anchor: .bottomLeading)

            // Split first so neither the line nor its fill bridges a missing date.
            let runs = days.indices.split { days[$0].quota == nil }
            for run in runs {
                let points = run.map { position($0, days[$0].quota!.last.left) }
                var path = Path()
                path.addLines(points)
                context.stroke(path, with: .color(line), style: StrokeStyle(lineWidth: 1.7, lineJoin: .round))
                path.addLine(to: CGPoint(x: points.last!.x, y: bottom))
                path.addLine(to: CGPoint(x: points.first!.x, y: bottom))
                path.closeSubpath()
                context.fill(path, with: .linearGradient(Gradient(colors: [line.opacity(0.25), line.opacity(0.015)]),
                                                          startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: bottom)))
                for (index, p) in zip(run, points) {
                    let chosen = days[index].date == active
                    let radius: CGFloat = chosen ? 3.4 : 1.8
                    let dot = Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
                    if chosen { context.stroke(dot, with: .color(Color(nsColor: .windowBackgroundColor)), lineWidth: 2) }
                    context.fill(dot, with: .color(line))
                    if days[index].quota?.rise?.restored == true {
                        var stem = Path()
                        stem.move(to: CGPoint(x: p.x, y: top))
                        stem.addLine(to: CGPoint(x: p.x, y: max(top, p.y - radius)))
                        context.stroke(stem, with: .color(green), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                        var diamond = Path()
                        diamond.addLines([CGPoint(x: p.x, y: top - 4), CGPoint(x: p.x + 4, y: top),
                                          CGPoint(x: p.x, y: top + 4), CGPoint(x: p.x - 4, y: top)])
                        diamond.closeSubpath()
                        context.fill(diamond, with: .color(green))
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}
