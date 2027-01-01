import AppKit

// A separate per-user launch agent. It never opens the session databases.
@main
struct Watcher {
    @MainActor static func main() {
        guard let executable = Bundle.main.executableURL else { exit(1) }
        let bundle = executable.resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        guard Bundle(url: bundle)?.bundleIdentifier == "local.personaltool.codex-lights" else { exit(1) }

        let presence = CodexPresence()
        presence.observe { running, _ in
            guard running else { return }
            let existing = NSRunningApplication.runningApplications(withBundleIdentifier: "local.personaltool.codex-lights")
            guard !existing.contains(where: { !$0.isTerminated && $0.executableURL?.lastPathComponent == "CodexLights" }) else { return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.arguments = ["--from-codex"]
            NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { _, error in
                if let error { NSLog("Codex Lights launch failed: %@", error.localizedDescription) }
            }
        }
        withExtendedLifetime(presence) { RunLoop.main.run() }
    }
}
