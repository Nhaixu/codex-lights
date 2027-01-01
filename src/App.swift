import AppKit
import ServiceManagement
import SwiftUI

private final class HostingView: NSHostingView<Widget> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private extension NSScreen {
    var positionID: String {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue()
            else { return localizedName }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

@MainActor
private final class Controller: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let presence = CodexPresence()
    private let model = Dashboard()
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let statusPopover = NSPopover()
    private var popoverTarget: MenuLights.Target?
    private var localClickMonitor: Any?
    private var outsideClickMonitor: Any?
    private var lastQuotaPoll = Date.distantPast
    private var lastUsagePoll = Date.distantPast
    private let quotaReader = QuotaReader(reader: .local)
    private var displayedLights: MenuLights?
    private var hoveredTarget: MenuLights.Target?
    private var appearanceObservation: NSKeyValueObservation?
    private var systemAppearanceObservation: NSKeyValueObservation?
    private var visibility = PanelVisibility(manuallyHidden: UserDefaults.standard.bool(forKey: PanelVisibility.hiddenKey))
    private var busy = false
    private var lastPoll = Date.distantPast
    private var position = PanelPosition(stored: UserDefaults.standard.dictionary(forKey: PanelPosition.key))
    private var dragStart: NSPoint?
    private var hoverArea: NSTrackingArea?
    private var hoverTimer: Timer?
    private var menuTracking = false
    private var openStatusMenu: NSMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let automatic = CommandLine.arguments.contains("--from-codex")
        presence.observe { running, initial in
            if !running && (!initial || automatic) { NSApp.terminate(nil) }
        }
        panel.title = "Codex 会话"
        panel.isFloatingPanel = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = HostingView(rootView: Widget(model: model))
        host.sizingOptions = []
        panel.contentView = host
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(menuTrackingChanged(_:)),
                                  name: NSMenu.didBeginTrackingNotification, object: nil)
        notifications.addObserver(self, selector: #selector(menuTrackingChanged(_:)),
                                  name: NSMenu.didEndTrackingNotification, object: nil)

        model.changed = { [weak self] in self?.layout() }
        model.refresh = { [weak self] in self?.poll(); self?.pollQuota() }
        model.refreshQuota = { [weak self] in
            self?.pollQuota(manual: true)
            self?.checkResets(manual: true)
        }
        model.hide = { [weak self] in self?.hideManually() }
        model.dragChanged = { [weak self] in self?.dragChanged($0) }
        status.button?.imagePosition = .imageOnly
        status.button?.target = self
        status.button?.action = #selector(statusClicked(_:))
        status.button?.sendAction(on: [.leftMouseDown, .rightMouseUp])
        status.button?.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self, userInfo: nil))
        appearanceObservation = status.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateStatusLights() }
        }
        statusPopover.delegate = self
        statusPopover.behavior = .transient
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appExited(_:)),
                                                         name: NSWorkspace.didTerminateApplicationNotification,
                                                         object: nil)
        // Switching lights closes and immediately reopens this same popover.
        statusPopover.animates = false
        followSystemAppearance()
        layout()
        model.refresh()
        model.resetForecast = ResetReader.cached(from: ResetReader.cacheURL)
        checkResets()
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(tick),
                          userInfo: nil, repeats: true)
        timer.tolerance = 0.12
        RunLoop.main.add(timer, forMode: .common)
    }

    private func followSystemAppearance() {
        // The menu bar may follow the wallpaper. Use the app appearance for both popovers.
        systemAppearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.statusPopover.appearance = NSApp.effectiveAppearance }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return false
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        layout()
    }

    private func updateHoverArea() {
        guard let host = panel.contentView else { return }
        // Crossing from the grip into the lights must trigger a fresh enter event.
        let rect = model.hoverRect(in: host.bounds, flipped: host.isFlipped)
        guard hoverArea?.rect != rect else { return }
        if let hoverArea { host.removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        host.addTrackingArea(area)
        hoverArea = area
    }

    private var pointerInHoverArea: Bool {
        model.hoverRect(in: panel.frame).contains(NSEvent.mouseLocation)
    }

    @objc private func mouseEntered(_ event: NSEvent) {
        if event.window === status.button?.window { mouseMoved(event) }
        else { scheduleHover(inside: true) }
    }

    @objc private func mouseExited(_ event: NSEvent) {
        if event.window === status.button?.window { setStatusHover(nil) }
        else { scheduleHover(inside: false) }
    }

    @objc private func mouseMoved(_ event: NSEvent) {
        guard let button = status.button, event.window === button.window else { return }
        setStatusHover(hitTarget(for: button, event: event))
    }

    private func setStatusHover(_ target: MenuLights.Target?) {
        guard hoveredTarget != target else { return }
        hoveredTarget = target
        updateStatusLights()
    }

    @objc private func menuTrackingChanged(_ note: Notification) {
        guard note.object as? NSMenu !== openStatusMenu else { return }
        menuTracking = note.name == NSMenu.didBeginTrackingNotification
        scheduleHover(inside: pointerInHoverArea)
    }

    private func scheduleHover(inside: Bool) {
        hoverTimer?.invalidate()
        guard panel.isVisible, !menuTracking, dragStart == nil, model.compact == inside else { return }
        hoverTimer = Timer.scheduledTimer(timeInterval: inside ? 0.15 : 0.30, target: self,
                                          selector: #selector(applyHover(_:)), userInfo: inside, repeats: false)
    }

    @objc private func applyHover(_ timer: Timer) {
        guard let inside = timer.userInfo as? Bool, panel.isVisible, !menuTracking,
              model.compact == inside, pointerInHoverArea == inside else { return }
        // Do not resize the window while its drag handle or a control is held.
        if NSEvent.pressedMouseButtons != 0 {
            scheduleHover(inside: inside)
            return
        }
        model.toggleCompact()
    }

    private func dragChanged(_ dragging: Bool) {
        if dragging {
            hoverTimer?.invalidate()
            dragStart = panel.frame.origin
            return
        }
        guard let origin = dragStart else { return }
        dragStart = nil
        if panel.frame.origin != origin, let screen = panel.screen ?? NSScreen.main {
            let moved = PanelPosition(display: screen.positionID, frame: panel.frame, visible: screen.visibleFrame)
            position = moved
            UserDefaults.standard.set(moved.stored, forKey: PanelPosition.key)
        }
        layout()
        scheduleHover(inside: pointerInHoverArea)
    }

    private func layout() {
        guard dragStart == nil else { return }
        if model.compact && model.isIdle && panel.isVisible { hide() }
        let savedScreen = position.flatMap { saved in NSScreen.screens.first { $0.positionID == saved.display } }
        guard let screen = savedScreen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = model.size
        if position == nil {
            let initial = NSRect(x: visible.maxX - 22 - size.width, y: visible.midY + 185 - size.height,
                                 width: size.width, height: size.height)
            position = PanelPosition(display: screen.positionID, frame: initial, visible: visible)
        }
        guard let frame = position?.frame(size: size, in: visible) else { return }
        panel.level = model.pinned ? .floating : .normal
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
        updateHoverArea()
        updateStatusLights()
    }

    private func updateStatusLights() {
        guard let button = status.button else { return }
        var lights = model.menuLights
        // The menu bar can have a different appearance from the app or the popover.
        lights.darkBar = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        lights.hovered = hoveredTarget
        let summary = model.menuTaskSummary + "\n" + model.quotaSummary
        if button.toolTip != summary { button.toolTip = summary }
        button.setAccessibilityLabel("Codex 会话 · \(summary)")
        guard displayedLights != lights else { return }
        let renderer = ImageRenderer(content: lights)
        renderer.scale = 2
        guard let image = renderer.nsImage else { return }
        image.isTemplate = false
        image.accessibilityDescription = summary
        button.image = image
        displayedLights = lights
    }

    @objc private func tick() {
        let now = Date()
        if abs(now.timeIntervalSince(lastPoll)) >= 2.9 { poll() }
        if abs(now.timeIntervalSince(lastQuotaPoll)) >= (model.quotaRetrying ? 2.9 : 14.9) { pollQuota() }
        checkResets()
    }

    private func checkResets(manual: Bool = false) {
        guard !model.checkingResets, model.resetForecast.due(at: Date(), manual: manual) else { return }
        model.checkingResets = true
        Task(priority: .utility) {
            let report = await ResetReader.fetch(previous: model.resetForecast)
            model.resetForecast = report
            model.checkingResets = false
            ResetReader.save(report, to: ResetReader.cacheURL)
        }
    }

    private func pollQuota(opening: Bool = false, manual: Bool = false) {
        // Retrying a missing quota sample shouldn't rescan 30 days of usage each time.
        let usageDue = abs(Date().timeIntervalSince(lastUsagePoll)) >= 14.9
        if opening || (statusPopover.isShown && popoverTarget == .quota &&
                       (manual || usageDue || model.spendUnavailable || model.trendUnavailable)) {
            lastUsagePoll = Date()
            model.loadSpend()
            model.loadTrend()
        }
        guard !model.readingQuota else { return }
        model.readingQuota = true
        lastQuotaPoll = Date()
        Task(priority: .utility) { [weak self, quotaReader] in
            let result = await quotaReader.read(at: Date())
            guard let self else { return }
            self.model.applyQuota(result.snapshot, at: Date(), cachedIndex: result.cachedIndex, manual: manual)
            self.updateStatusLights()
        }
    }

    @objc private func appExited(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == Dashboard.codexBarID,
              statusPopover.isShown, popoverTarget == .quota else { return }
        model.loadSpend()
    }

    @objc private func poll() {
        guard !busy else { return }
        busy = true
        lastPoll = Date()
        let period = model.period
        let cutoff = period.cutoff(lastPoll)
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try SessionReader.local.read(since: cutoff) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.busy = false
                guard period == self.model.period else { self.poll(); return }
                self.model.applySessions(result, at: Date())
                self.layout()
                self.updateVisibility()
            }
        }
    }

    private func updateVisibility() {
        guard model.error == nil, dragStart == nil, !menuTracking else { return }
        switch visibility.update(items: model.items, unreadAvailable: model.unreadAvailable) {
        case .show:
            if !panel.isVisible { panel.orderFrontRegardless() }
        case .hide:
            hide()
        case .unchanged:
            break
        }
    }

    @objc private func statusClicked(_ button: NSStatusBarButton) {
        if let target = statusTarget(for: button, event: NSApp.currentEvent) {
            toggleDetails(target, from: button)
            return
        }
        statusPopover.close()
        let menu = controlsMenu()
        openStatusMenu = menu
        button.highlight(true)
        defer {
            button.highlight(false)
            openStatusMenu = nil
        }
        let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
        menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: bottom), in: button)
    }

    // Right-click and Control-click still open the system settings menu.
    private func statusTarget(for button: NSStatusBarButton, event: NSEvent?) -> MenuLights.Target? {
        if event?.type == .rightMouseUp || event?.type == .rightMouseDown ||
            event?.modifierFlags.contains(.control) == true { return nil }
        guard let event, event.type == .leftMouseUp || event.type == .leftMouseDown else {
            return .tasks
        }
        return hitTarget(for: button, event: event)
    }

    private func hitTarget(for button: NSStatusBarButton, event: NSEvent) -> MenuLights.Target {
        guard let lights = displayedLights, let width = button.image?.size.width else {
            return .tasks
        }
        let x = button.convert(event.locationInWindow, from: nil).x - button.bounds.midX + width / 2
        return lights.target(at: x)
    }

    private func toggleDetails(_ target: MenuLights.Target, from button: NSStatusBarButton) {
        if statusPopover.isShown {
            let sameTarget = popoverTarget == target
            statusPopover.close()
            if sameTarget { return }
        }
        popoverTarget = target
        let lights = displayedLights ?? model.menuLights
        let width = button.image?.size.width ?? button.bounds.width
        let origin = button.bounds.midX - width / 2
        let segment = lights.segment(target)
        var anchor = button.bounds
        anchor.origin.x = origin + segment.x
        anchor.size.width = segment.width
        switch target {
        case .quota:
            pollQuota(opening: true)
            let available = (button.window?.screen?.visibleFrame.height ?? 760) - 32
            present(QuotaDetails(model: model, heightLimit: max(280, available)), from: button, anchor: anchor)
        case .tasks:
            let list = TaskDetails(model: model, refresh: { [weak self] in self?.poll() }) {
                [weak self] session in
                self?.statusPopover.close()
                self?.model.open(session)
            }
            present(list, from: button, anchor: anchor)
        }
    }

    private func present<Content: View>(_ content: Content, from button: NSStatusBarButton, anchor: NSRect) {
        let host = NSHostingController(rootView: content)
        host.sizingOptions = [.preferredContentSize]
        statusPopover.contentViewController = host
        statusPopover.show(relativeTo: anchor, of: button, preferredEdge: .minY)
    }

    // A menu-bar app may never become active, so .transient alone misses
    // clicks in other apps. Observe mouse buttons only while the popover is open.
    func popoverDidShow(_ notification: Notification) {
        if let window = statusPopover.contentViewController?.view.window {
            NotificationCenter.default.addObserver(self, selector: #selector(popoverLostFocus(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(popoverLostFocus(_:)),
                                                         name: NSWorkspace.didActivateApplicationNotification, object: nil)
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: buttons) { [weak self] event in
            self?.dismissIfOutside(event)
            return event
        }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: buttons) { [weak self] _ in
            self?.statusPopover.close()
        }
    }

    @objc private func popoverLostFocus(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.processIdentifier == ProcessInfo.processInfo.processIdentifier { return }
        statusPopover.close()
    }

    private func dismissIfOutside(_ event: NSEvent) {
        guard statusPopover.isShown else { return }
        if let window = event.window {
            if window === statusPopover.contentViewController?.view.window { return }
            // The button handles toggling and switching segments itself.
            if let button = status.button, window === button.window,
               button.bounds.contains(button.convert(event.locationInWindow, from: nil)) { return }
        }
        statusPopover.close()
    }

    func popoverDidClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.didActivateApplicationNotification, object: nil)
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        localClickMonitor = nil
        outsideClickMonitor = nil
        popoverTarget = nil
    }

    private func controlsMenu() -> NSMenu {
        let menu = NSMenu(title: "会话灯设置")
        func add(_ text: String, _ selector: Selector, key: String = "") {
            let item = menu.addItem(withTitle: text, action: selector, keyEquivalent: key)
            item.target = self
        }
        if visibility.manuallyHidden || (!panel.isVisible && !model.isIdle) {
            add("显示会话浮窗", #selector(showManually))
        } else if panel.isVisible {
            add("隐藏会话浮窗", #selector(hideManually))
        }
        if !visibility.manuallyHidden && (model.compact || !model.isIdle) {
            add(model.compact ? "展开列表" : "收起为计数条", #selector(compact))
        }
        add(model.pinned ? "取消置顶" : "置顶显示", #selector(pin))
        add("移回屏幕右侧", #selector(resetPosition))
        menu.addItem(.separator())
        menu.addVersionInfo(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        add("退出 Codex 会话灯", #selector(quit), key: "q")
        return menu
    }

    private func show() {
        guard !visibility.manuallyHidden else { return }
        layout()
        if !model.compact || !model.isIdle { panel.orderFrontRegardless() }
        poll()
    }
    private func hide() {
        hoverTimer?.invalidate()
        dragStart = nil
        panel.orderOut(nil)
        model.compact = true
    }
    @objc private func hideManually() {
        UserDefaults.standard.set(true, forKey: PanelVisibility.hiddenKey)
        visibility = PanelVisibility(manuallyHidden: true)
        hide()
    }
    @objc private func showManually() {
        UserDefaults.standard.removeObject(forKey: PanelVisibility.hiddenKey)
        visibility = PanelVisibility()
        show()
    }
    @objc private func compact() { model.toggleCompact(); show() }
    @objc private func pin() { model.togglePin(); show() }
    @objc private func resetPosition() {
        UserDefaults.standard.removeObject(forKey: PanelPosition.key)
        position = nil
        show()
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

@main
struct CodexLights {
    private static func manageWatcher(_ mode: String) throws {
        let agent = SMAppService.agent(plistName: "local.personaltool.codex-lights.watcher.plist")
        let current = agent.status
        if mode == "--enable-follow", current == .notRegistered || current == .notFound {
            try agent.register()
        } else if mode == "--disable-follow", current == .enabled || current == .requiresApproval {
            try agent.unregister()
        }
        switch agent.status {
        case .enabled: print("enabled")
        case .requiresApproval: print("requires approval")
        case .notRegistered: print("not registered")
        case .notFound: print("service not found")
        @unknown default: print("unknown status")
        }
    }

    @MainActor static func main() {
        if let mode = CommandLine.arguments.dropFirst().first,
           ["--enable-follow", "--disable-follow", "--follow-status"].contains(mode) {
            do { try manageWatcher(mode) }
            catch { print(error as NSError); exit(1) }
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = Controller()
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}
