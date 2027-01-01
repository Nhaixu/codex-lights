import AppKit

// Only a transition between zero and one or more desktop processes matters.
// Opening a window, switching apps or closing the widget is not a host launch.
@MainActor
final class CodexPresence {
    private nonisolated static let hostID = "com.openai.codex"
    private var observation: NSKeyValueObservation?
    private var previous: Bool?

    func observe(_ changed: @escaping (_ running: Bool, _ initial: Bool) -> Void) {
        observation = NSWorkspace.shared.observe(\.runningApplications, options: [.initial, .new]) {
            [weak self] workspace, _ in
            let running = workspace.runningApplications.contains {
                $0.bundleIdentifier == Self.hostID && !$0.isTerminated
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.previous != running else { return }
                let initial = self.previous == nil
                self.previous = running
                changed(running, initial)
            }
        }
    }
}
