import SwiftUI
import AppKit

// Resolve against the current appearance, including when an open menu changes theme.
enum LightsPalette {
    static let blue = adaptive(0x006BCF, 0x7AC4FF)
    static let fill = adaptive(0x0A84FF, 0x63B5FF)
    static let green = adaptive(0x087B4E, 0x68DDAD)
    static let amber = adaptive(0xB15205, 0xFFBD74)
    static let red = adaptive(0xC13E32, 0xFF9589)
    static let chart = adaptive(0x4177AB, 0x83BCE3)
    static let spend = adaptive(0x6945B7, 0xB39DFF)

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
}

extension Light {
    var tint: Color { self == .done ? LightsPalette.green : LightsPalette.red }

    var icon: String {
        switch self {
        case .done: return "checkmark.circle"
        case .attention: return "exclamationmark.circle"
        }
    }
}

extension NSMenu {
    @MainActor
    func addVersionInfo(_ shortVersion: String?) {
        guard let version = shortVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty else { return }
        let item = addItem(withTitle: "Codex Lights \(version)", action: nil, keyEquivalent: "")
        item.isEnabled = false
    }
}

struct MenuLights: View, Equatable {
    let unread: Int?
    let attention: Int?
    let remaining: Int?
    var staleLights: Set<Light> = []
    var staleQuota = false
    var darkBar = true
    var hovered: Target?

    enum Target: Equatable { case tasks, quota }

    func text(_ light: Light) -> String {
        (light == .done ? unread : attention).map(String.init) ?? "—"
    }
    var taskLight: Light { (attention ?? 0) > 0 ? .attention : .done }
    var totalText: String {
        guard let unread, let attention else { return "—" }
        return String(unread + attention)
    }

    // The rendered image, hit testing and popover anchors use the same point sizes.
    func segment(_ target: Target) -> (x: CGFloat, width: CGFloat) {
        let counter = 27 + 7.5 * CGFloat(totalText.count)
        switch target {
        case .tasks: return (0, counter)
        case .quota: return (counter, remaining == 100 ? 59 : 52)
        }
    }

    func target(at x: CGFloat) -> Target {
        x < segment(.quota).x ? .tasks : .quota
    }

    private var ink: Color { darkBar ? .white : Color(red: 0.09, green: 0.13, blue: 0.19) }
    private var quotaInk: Color {
        guard let remaining else { return ink.opacity(0.65) }
        if remaining < 10 {
            return darkBar ? Color(red: 1, green: 0.74, blue: 0.44) : Color(red: 0.68, green: 0.28, blue: 0.02)
        }
        if remaining <= 20 {
            return darkBar ? Color(red: 1, green: 0.87, blue: 0.46) : Color(red: 0.53, green: 0.36, blue: 0)
        }
        return ink
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 4) {
                symbol(taskLight).opacity(staleLights.contains(taskLight) ? 0.6 : 1)
                Text(totalText).font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(ink).opacity(staleLights.isEmpty ? 1 : 0.6)
            }
            .padding(.leading, 4.5)
            .frame(width: segment(.tasks).width, height: 20, alignment: .leading)
            .background(highlight(.tasks))
            HStack(spacing: 4) {
                ring
                Text(remaining.map { "\($0)%" } ?? "—")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(quotaInk)
            }
            .padding(.leading, 4.5)
            .frame(width: segment(.quota).width, height: 20, alignment: .leading)
            .opacity(staleQuota ? 0.6 : 1)
            .background(highlight(.quota))
        }
        .monospacedDigit().lineLimit(1).fixedSize()
        .environment(\.layoutDirection, .leftToRight)
    }

    private func highlight(_ target: Target) -> some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(ink.opacity(hovered == target ? (darkBar ? 0.13 : 0.08) : 0))
    }

    private func symbol(_ light: Light) -> some View {
        let done = light == .done
        let green = darkBar ? Color(red: 0.41, green: 0.96, blue: 0.74) : Color(red: 0.03, green: 0.50, blue: 0.32)
        let red = darkBar ? Color(red: 1, green: 0.59, blue: 0.58) : Color(red: 0.80, green: 0.19, blue: 0.24)
        let mark = done ? Color(red: 0.08, green: 0.29, blue: 0.29) : Color(red: 0.40, green: 0.12, blue: 0.19)
        return Circle().fill(done ? green : red)
            .frame(width: 13, height: 13)
            .overlay {
                Image(systemName: done ? "checkmark" : "exclamationmark")
                    .font(.system(size: done ? 8 : 9, weight: .heavy))
                    .foregroundStyle(darkBar ? mark : .white)
            }
    }

    private var ring: some View {
        let line = StrokeStyle(lineWidth: 1.9, lineCap: .round)
        return ZStack {
            Circle().stroke(ink.opacity(darkBar ? 0.32 : 0.27), style: line)
            if let remaining, remaining > 0 {
                Circle().trim(from: 0, to: CGFloat(remaining) / 100)
                    .stroke(quotaInk, style: line)
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: 11, height: 11).padding(1)
    }
}

@MainActor
final class Dashboard: ObservableObject {
    static let gripHeight: CGFloat = 26

    @Published var items: [Session] = []
    @Published var now = Date()
    @Published var synced: Date?
    @Published private(set) var unreadSynced: Date?
    @Published var unreadAvailable = true
    @Published var error: String?
    @Published var filter: Light?
    @Published var period: Period = .today
    @Published var compact = true
    @Published var pinned = true
    @Published var quota: QuotaSnapshot?
    @Published private(set) var weeklyEstimate: WeeklyEstimate?

    var weeklyPoint: WeeklyPoint? {
        guard !readingTrend, !quotaRetrying, let quota,
              let week = quota.active(at: now).first(where: { $0.minutes == 10080 }),
              (1..<100).contains(week.remaining) else { return nil }
        return WeeklyPoint(week, at: quota.recorded)
    }

    func updateEstimate() async {
        guard let sample = weeklyPoint else { return }
        let result = await history.estimate(for: sample)
        guard !Task.isCancelled, weeklyPoint == sample else { return }
        weeklyEstimate = result
    }

    func pace(for window: QuotaWindow, recorded: Date) -> QuotaPace {
        quotaRetrying ? .stale : window.pace(recorded: recorded, now: now, profile: weeklyEstimate)
    }

    @Published private(set) var quotaRetrying = false
    @Published var readingQuota = false
    @Published var quotaFeedback: (at: Date, text: String)?

    private func retryNote(_ date: Date) -> String {
        let time = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())
        return "重试中 · \(time)"
    }

    func applySessions(_ result: Result<(items: [Session], unreadAvailable: Bool), Error>, at time: Date) {
        now = time
        switch result {
        case .failure(let failure):
            error = (failure as? ReadFailure)?.rawValue ?? "读取失败"
        case .success(let snapshot):
            var next = snapshot.items
            if snapshot.unreadAvailable {
                unreadSynced = time
            } else if unreadSynced != nil {
                // A fresh request for input supersedes a cached completion for that thread.
                let current = Set(next.map(\.id))
                next += items.filter { $0.light == .done && !current.contains($0.id) }
            }
            if items != next { items = next }
            unreadAvailable = snapshot.unreadAvailable
            synced = time
            error = nil
            if let filter, !lights.contains(filter) { self.filter = lights.first }
        }
    }

    func cachedSince(_ light: Light) -> Date? {
        switch light {
        case .done: return error != nil || !unreadAvailable ? unreadSynced : nil
        case .attention: return error != nil ? synced : nil
        }
    }

    var menuTaskNote: String {
        if let time = cachedSince(.done) ?? cachedSince(.attention) { return retryNote(time) }
        if !unreadAvailable { return "未读状态暂不可用" }
        return period.rawValue
    }

    var menuTaskSummary: String {
        let counts = menuLights
        return taskSummary("待处理 \(counts.text(.attention)) · 已完成未读 \(counts.text(.done))")
    }

    var taskSummary: String {
        let counts = menuLights
        return taskSummary(lights.map { "\($0.description) \(counts.text($0))" }.joined(separator: " · "))
    }

    private func taskSummary(_ counts: String) -> String {
        var lines = [counts]
        if let error { lines.append(error) }
        else if !unreadAvailable { lines.append("未读状态暂不可用，正在重试") }
        for light in lights {
            if let date = cachedSince(light) {
                lines.append("\(light.label)上次更新于 \(QuotaWindow.stamp(date))")
            }
        }
        return lines.joined(separator: "\n")
    }

    func applyQuota(_ result: QuotaSnapshot?, at time: Date, cachedIndex: Bool = false, manual: Bool = false) {
        now = time
        readingQuota = false
        // Share the existing poll even while the popover is closed. Backfill
        // runs independently of the menu and also retries a missing index.
        if let store = HistoryStore.local {
            Task(priority: .utility) { [history] in
                do { try await store.update(result, at: time, index: history) }
                catch { NSLog("会话灯暂时无法更新本机历史，下一次轮询重试") }
            }
        }
        // A briefly unreadable log can make an older sample appear to be the newest.
        guard let result, result.recorded >= (quota?.recorded ?? .distantPast) else {
            quotaRetrying = true
            quotaFeedback = nil
            return
        }
        quotaRetrying = cachedIndex
        if let date = ResetForecast.recovery(from: quota, to: result) {
            liveRecovery = date
            if let prior = quota, let old = prior.windows.first(where: { $0.minutes == 10080 }),
               let week = result.windows.first(where: { $0.minutes == 10080 && $0.reset > date }),
               let rise = DailyQuota.Rise(previous: WeeklyPoint(old, at: prior.recorded),
                               current: WeeklyPoint(week, at: date)), rise.restored {
                liveWeeklyRecovery = rise
            }
        }
        let changed = result.recorded != quota?.recorded
        if manual {
            quotaFeedback = (time, changed ? "已读取新记录" : "已检查 · 暂无新记录")
        } else if changed || cachedIndex {
            quotaFeedback = nil
        }
        quota = result
    }

    var quotaFreshness: String? {
        if quotaRetrying { return quota.map { retryNote($0.recorded) } ?? "正在重试" }
        if let feedback = quotaFeedback, now.timeIntervalSince(feedback.at) < 3 { return feedback.text }
        return quota?.freshness(at: now)
    }
    @Published var resetForecast = ResetForecast()
    @Published var checkingResets = false
    @Published private var liveRecovery: Date?
    private var liveWeeklyRecovery: DailyQuota.Rise?
    var weeklyRecoveries: [Date] {
        var dates = trend?.weeklyRecoveries ?? []
        if let liveWeeklyRecovery { dates.append(Date(timeIntervalSince1970: liveWeeklyRecovery.current.time)) }
        return dates
    }
    var resetStatistics: ResetStatistics {
        ResetStatistics(rises: (trend?.statisticalRecoveries ?? []) + [liveWeeklyRecovery].compactMap { $0 }, now: now)
    }
    var quotaRecovery: Date? {
        [liveRecovery, trend?.quotaRecovery].compactMap { $0 }.max()
    }
    @Published var trend: UsageTrend?
    @Published private(set) var trendUnavailable = false
    @Published var readingTrend = false
    @Published var spend: EstimatedSpend?
    @Published private(set) var spendUnavailable = false
    @Published var readingSpend = false
    private let history = UsageHistory(home: SessionReader.local.home, costCache: .local)
    private var spendDate: Date?
    static let codexBarID = "com.steipete.codexbar"
    private var codexBarRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.codexBarID)
            .contains { !$0.isTerminated }
    }

    func loadSpend() {
        guard !readingSpend else { return }
        let time = Date()
        if let spendDate, !Calendar.current.isDate(spendDate, inSameDayAs: time) { spend = nil }
        readingSpend = true
        Task(priority: .utility) {
            let running = codexBarRunning
            let estimate = try? await history.spend(at: time, codexBarRunning: running)
            // If it quit during the read, discard the in-flight cached result.
            if running && !codexBarRunning {
                readingSpend = false
                loadSpend()
                return
            }
            spendUnavailable = estimate == nil
            if let estimate {
                spend = estimate
                spendDate = time
            }
            readingSpend = false
        }
    }

    func loadTrend() {
        guard !readingTrend else { return }
        if let last = trend?.days.last, !Calendar.current.isDateInToday(last.date) { trend = nil }
        readingTrend = true
        Task(priority: .utility) {
            let now = Date()
            var saved: SavedHistory?
            do { saved = try await HistoryStore.local?.saved(at: now) }
            catch {
                // A transient database error must not replace a complete chart
                // with totals from the uncompressed logs alone.
                if trend != nil {
                    trendUnavailable = true
                    readingTrend = false
                    return
                }
                saved = SavedHistory(partial: true)
            }
            if trend == nil, let cached = saved?.cachedTrend(at: now) {
                trend = cached
                trendUnavailable = true
            }
            let result = try? await history.read(at: now, saved: saved)
            trendUnavailable = result == nil
            if let result { trend = result }
            readingTrend = false
        }
    }

    var changed: () -> Void = {}
    var refresh: () -> Void = {}
    var refreshQuota: () -> Void = {}
    var hide: () -> Void = {}
    var dragChanged: (Bool) -> Void = { _ in }

    // The floating panel keeps its independent counters and category filter.
    var lights: [Light] { count(.attention) > 0 ? [.done, .attention] : [.done] }
    var menuGroups: [(light: Light, tasks: [Session])] {
        [Light.attention, .done].compactMap { light in
            let tasks = items.filter { $0.light == light }
            return tasks.isEmpty ? nil : (light, tasks)
        }
    }
    var isIdle: Bool { synced != nil && error == nil && unreadAvailable && items.isEmpty }
    var defaultList: Light { count(.done) == 0 && count(.attention) > 0 ? .attention : .done }
    func count(_ light: Light) -> Int { items.filter { $0.light == light }.count }
    func countText(_ light: Light) -> String { menuLights.text(light) }
    var remaining: Int? { quota?.lowest(at: now)?.remaining }
    var quotaSummary: String {
        guard let quota else { return readingQuota ? "正在读取额度…" : "暂无本机额度记录" }
        guard remaining != nil else { return "已到重置时间，等待新的额度记录" }
        return quota.summary(at: now) + (quotaRetrying ? "\n读取不完整，正在自动重试" : "")
    }
    var menuLights: MenuLights {
        MenuLights(unread: unreadSynced == nil ? nil : count(.done),
                   attention: synced == nil ? nil : count(.attention), remaining: remaining,
                   staleLights: Set(Light.allCases.filter { cachedSince($0) != nil }),
                   staleQuota: quotaRetrying && remaining != nil)
    }
    var emptyMessage: String {
        if let error { return error }
        if synced == nil { return "正在读取会话…" }
        if filter == .done { return unreadAvailable ? "暂无已完成且未读的会话" : "无法读取未读状态" }
        return filter.map { "暂无\($0.label)的会话" } ?? "暂无未读或待处理的会话"
    }
    var visible: [Session] { items.filter { filter == nil || $0.light == filter } }
    var size: NSSize {
        if compact { return NSSize(width: 38, height: Self.gripHeight + 27 * CGFloat(lights.count) + 26) }
        return NSSize(width: 312, height: 124 + QuotaStrip.height + 35 * CGFloat(max(2, min(visible.count, 7))))
    }

    func hoverRect(in bounds: NSRect, flipped: Bool = false) -> NSRect {
        guard compact else { return bounds }
        return bounds.divided(atDistance: Self.gripHeight, from: flipped ? .minYEdge : .maxYEdge).remainder
    }

    func toggle(_ light: Light) {
        filter = filter == light ? nil : light
        changed()
    }

    func changePeriod(_ value: Period) {
        guard value != period else { return }
        period = value
        filter = nil
        items = []
        synced = nil
        unreadSynced = nil
        unreadAvailable = true
        error = nil
        changed()
        refresh()
    }

    func toggleCompact() {
        if compact { filter = defaultList }
        compact.toggle()
        changed()
    }

    func togglePin() {
        pinned.toggle()
        changed()
    }

    func open(_ row: Session) {
        guard let url = row.link, NSWorkspace.shared.open(url) else {
            let alert = NSAlert()
            alert.messageText = "无法打开会话"
            alert.informativeText = "请检查 Codex 客户端是否可用。"
            alert.runModal()
            return
        }
    }
}

private struct DragArea: NSViewRepresentable {
    let onDrag: (Bool) -> Void

    final class Handle: NSView {
        var onDrag: (Bool) -> Void = { _ in }
        private var grabPoint: NSPoint?
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            grabPoint = event.locationInWindow
            onDrag(true)
        }
        override func mouseDragged(with event: NSEvent) {
            guard let window, let grabPoint else { return }
            let cursor = window.convertPoint(toScreen: event.locationInWindow)
            window.setFrameOrigin(NSPoint(x: cursor.x - grabPoint.x, y: cursor.y - grabPoint.y))
        }
        override func mouseUp(with event: NSEvent) {
            guard grabPoint != nil else { return }
            grabPoint = nil
            onDrag(false)
        }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ nsView: Handle, context: Context) { nsView.onDrag = onDrag }
}

struct IconButton: View {
    let icon: String
    let tip: String
    var lit = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.primary.opacity(hover || lit ? 0.96 : 0.62))
                .frame(width: 25, height: 25)
                .background(Color.primary.opacity(hover ? 0.11 : 0), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(tip).accessibilityLabel(tip)
        .onHover { hover = $0 }
    }
}

private struct Lamp: View {
    let light: Light
    let count: String
    var small = false
    var selected = false
    var faded = false
    var body: some View {
        HStack(spacing: small ? 4 : 6) {
            Circle().fill(light.tint)
                .frame(width: 7, height: 7)
                .shadow(color: light.tint.opacity(0.55), radius: 4)
            if !small {
                Text(light.label).font(.system(size: 12, weight: .medium))
            }
            Text("\(count)").font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
        }
        .foregroundStyle(light.tint)
        .lineLimit(1).minimumScaleFactor(small ? 0.7 : 0.8)
        .frame(maxWidth: .infinity, minHeight: small ? 27 : 29)
        .background(light.tint.opacity(small ? 0 : selected ? 0.19 : 0.095),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(light.tint.opacity(selected ? 0.65 : 0), lineWidth: 1))
        .opacity(faded ? 0.58 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(light.description) \(count)")
    }
}

// Both groups share one scroll view, independent of the floating window's filter.
struct TaskDetails: View {
    @ObservedObject var model: Dashboard
    let refresh: () -> Void
    let open: (Session) -> Void
    private let groupHeight: CGFloat = 22

    private func groupHeader(_ light: Light, count: Int) -> some View {
        HStack(spacing: 6) {
            Circle().fill(light.tint).frame(width: 7, height: 7)
            Text(light == .attention ? "待处理" : "已完成未读")
            Text("\(count)").monospacedDigit()
            Spacer()
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(light.tint)
        .frame(height: groupHeight)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    var body: some View {
        if model.isIdle {
            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Light.done.tint)
                    .accessibilityHidden(true)
                StatusHeader(title: "暂无未读或待处理的会话", refresh: refresh)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .padding(.horizontal, 12)
            .frame(width: 230)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            taskList
        }
    }

    private var taskList: some View {
        let lights = model.menuLights
        let groups = model.menuGroups
        return VStack(alignment: .leading, spacing: 0) {
            StatusHeader(title: "Codex 会话", light: lights.taskLight, count: lights.totalText,
                         note: model.menuTaskNote, noteHelp: model.menuTaskSummary, refresh: refresh)
            Divider()
            if groups.isEmpty {
                Text(model.error ?? (model.synced == nil ? "正在读取会话…" : "未读状态暂不可用"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(groups, id: \.light) { group in
                            groupHeader(group.light, count: group.tasks.count)
                            ForEach(group.tasks) { item in
                                TaskDetailRow(item: item, now: model.now) { open(item) }
                            }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: TaskDetailRow.height * CGFloat(min(7, model.items.count)) + groupHeight * CGFloat(groups.count))
                .padding(.horizontal, -8)
                .padding(.vertical, 4)
            }
        }
        .statusDetailStyle()
    }
}

private struct TaskDetailRow: View {
    static let height: CGFloat = 44
    let item: Session
    let now: Date
    let open: () -> Void
    @State private var hover = false

    private var icon: String {
        switch item.state {
        case .completed: return "checkmark"
        case .approval: return "hand.raised"
        case .input: return "text.bubble"
        case .failed, .interrupted: return "exclamationmark.triangle"
        }
    }

    var body: some View {
        let light = item.light
        let name = item.name.split(whereSeparator: \.isNewline).joined(separator: " ")
        let stamp = item.stamp(at: now)
        let context = [item.project, stamp].filter { !$0.isEmpty }.joined(separator: " · ")
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(light.tint)
                    .frame(width: 28, height: 28)
                    .background(light.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.96))
                    HStack(spacing: 6) {
                        if !item.project.isEmpty {
                            Text(item.project).truncationMode(.middle)
                            Text("·")
                        }
                        Text(stamp).fixedSize()
                            .foregroundStyle(light == .attention ? light.tint : Color.primary.opacity(0.66))
                    }
                    .font(.system(size: 11.5)).foregroundStyle(Color.primary.opacity(0.66))
                }
                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(hover ? 0.95 : 0.4))
            }
            .padding(.horizontal, 8).frame(height: Self.height)
            .background(Color.primary.opacity(hover ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel("\(name)，\(context)")
        .help("\(name)\n\(context)\n点击回到 Codex 会话")
    }
}

private struct SessionRow: View {
    let item: Session
    let now: Date
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        let light = item.light
        let date = item.time.formatted(date: .abbreviated, time: .standard)
        Button(action: open) {
            HStack(spacing: 9) {
                Image(systemName: light.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(light.tint)
                    .frame(width: 15)
                Text(item.name)
                    .foregroundStyle(Color.primary.opacity(light == .attention || hover ? 1 : 0.88))
                    .font(.system(size: 13, weight: light == .attention ? .medium : .regular))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if hover && light == .done {
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.84))
                } else {
                    Text(item.stamp(at: now)).font(.system(size: 12, design: .rounded)).monospacedDigit()
                        .foregroundColor(light == .attention ? light.tint : Color.primary.opacity(0.6))
                        .fixedSize()
                }
            }
            .padding(.horizontal, 9).frame(height: 32)
            .background(hover ? Color.primary.opacity(0.105) :
                        (light == .done ? .clear : light.tint.opacity(0.065)),
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).frame(height: 35)
        .onHover { hover = $0 }
        .accessibilityLabel("\(item.name)，\(light.description)，\(item.stamp(at: now))")
        .help("\(item.name)\n\(item.project)  ·  \(item.state.rawValue)  ·  \(date)\n点击回到 Codex 会话")
    }
}

struct Widget: View {
    @ObservedObject var model: Dashboard

    var body: some View {
        let r: CGFloat = model.compact ? 19 : 17
        Group {
            if model.compact {
                compact
            } else {
                VStack(spacing: 0) {
                    header.frame(height: 45)
                    counters.frame(height: 32)
                    rows.padding(.top, 7)
                    QuotaStrip(remaining: model.remaining)
                        .opacity(model.quotaRetrying ? 0.6 : 1).help(model.quotaSummary)
                    footer.frame(height: 40)
                }
            }
        }
        .frame(width: model.size.width, height: model.size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: r, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: r, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: r, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1).allowsHitTesting(false))
        .environment(\.locale, Locale(identifier: "zh_CN"))
    }

    private var header: some View {
        HStack(spacing: 2) {
            HStack(spacing: 8) {
                Image(systemName: "terminal.fill").font(.system(size: 17))
                Text("Codex 会话").font(.system(size: 14, weight: .semibold))
                Spacer()
            }
            .foregroundStyle(Color.primary.opacity(0.96)).frame(maxHeight: .infinity)
            .overlay(DragArea { model.dragChanged($0) }.help("拖动悬浮窗"))
            IconButton(icon: model.pinned ? "pin.fill" : "pin", tip: model.pinned ? "取消置顶" : "置顶",
                       lit: model.pinned, action: model.togglePin)
            IconButton(icon: "chevron.up", tip: "收起为计数条", action: model.toggleCompact)
            IconButton(icon: "xmark", tip: "隐藏到菜单栏", action: model.hide)
        }.padding(.leading, 16).padding(.trailing, 10)
    }

    private var compact: some View {
        VStack(spacing: 0) {
            Image(systemName: "circle.grid.2x2.fill").font(.system(size: 9))
                .foregroundStyle(Color.primary.opacity(0.48)).frame(maxWidth: .infinity)
                .frame(height: Dashboard.gripHeight)
                .overlay(DragArea { model.dragChanged($0) }.help("拖动计数条"))
            Button(action: model.toggleCompact) {
                VStack(spacing: 0) {
                    if model.error != nil && model.synced == nil {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(LightsPalette.amber).accessibilityLabel("读取异常")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ForEach(model.lights, id: \.self) { light in
                            Lamp(light: light, count: model.countText(light), small: true,
                                 faded: model.cachedSince(light) != nil)
                                .padding(.horizontal, 3).frame(height: 27)
                        }
                    }
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.72)).frame(height: 26)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(model.taskSummary)
        }
    }

    private var counters: some View {
        HStack(spacing: 6) {
            ForEach(model.lights, id: \.self) { light in
                Button { model.toggle(light) } label: {
                    Lamp(light: light, count: model.countText(light), selected: model.filter == light,
                         faded: model.cachedSince(light) != nil || (model.filter != nil && model.filter != light))
                }
                .buttonStyle(.plain)
                .help(model.filter == light ? "再次点击显示全部" : "只看\(light.description)的会话")
            }
        }.padding(.horizontal, 12)
    }

    @ViewBuilder private var rows: some View {
        let list = model.visible
        if list.isEmpty {
            Text(model.emptyMessage)
                .font(.system(size: 13)).foregroundStyle(Color.primary.opacity(0.62))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(list) { row in
                        SessionRow(item: row, now: model.now) { model.open(row) }
                    }
                }.padding(.horizontal, 11)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(model.filter)
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(Period.allCases, id: \.self) { period in
                    Button(period.rawValue) { model.changePeriod(period) }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(model.period.rawValue)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("时间范围适用于已完成和异常结束的会话，待输入和待确认不受限制")
            Spacer()
            if model.error != nil {
                Text(model.synced == nil ? "正在重试" : "更新失败 · 上次结果")
                    .foregroundStyle(LightsPalette.amber).help(model.taskSummary)
            } else if !model.unreadAvailable {
                Text(model.unreadSynced == nil ? "未读状态暂不可用" : "未读数为上次结果")
                    .foregroundStyle(LightsPalette.amber).help(model.taskSummary)
            } else if let sync = model.synced {
                Text("会话更新于 \(sync.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second()))")
                    .monospacedDigit()
            }
            IconButton(icon: "arrow.clockwise", tip: "立即刷新", action: model.refresh)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(Color.primary.opacity(0.63))
        .padding(.leading, 5)
        .overlay(alignment: .top) { Divider().background(Color.primary.opacity(0.07)) }
        .padding(.horizontal, 12)
    }
}
