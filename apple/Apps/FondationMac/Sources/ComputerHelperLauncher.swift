import AppKit
import OSLog

/// Starts Fondation Computer Helper (the app that sees and drives the screen for bots) once bots
/// are in use: when a bot exists, when New bot opens, and when the permissions screen finds it
/// stopped. A user without bots never gets the helper (nor its login item). The daemon also
/// relaunches the helper when it stops answering; both paths are harmless when it already runs
/// (Launch Services keeps one instance).
enum ComputerHelperLauncher {
    static let helperPath = "Contents/Helpers/FondationComputerHelper.app"
    private static let log = Logger(subsystem: "com.ultra.fondation.mac", category: "bots")

    /// No effect in a build without the helper inside the app (development builds), or with
    /// `FONDATION_NO_HELPER_LAUNCH=1` (isolated captures must not start the real helper).
    /// At most one attempt every 10 s: the permissions screen asks on each poll.
    @MainActor private static var lastAttempt: ContinuousClock.Instant?

    @MainActor static func launchIfBundled() {
        if launchesBlocked { return }
        let now = ContinuousClock.now
        if let lastAttempt, now - lastAttempt < .seconds(10) { return }
        lastAttempt = now
        open(arguments: [])
    }

    static let bundleIdentifier = "com.ultra.fondation.computer-helper"
    /// The helper's own prompts (`PermissionRequests` in the helper): object `screen-recording`,
    /// `accessibility` or `input-monitoring`.
    static let requestPermissionNotification = Notification.Name("com.ultra.fondation.computer-helper.request-permission")

    private static var launchesBlocked: Bool {
        ProcessInfo.processInfo.environment["FONDATION_NO_HELPER_LAUNCH"] == "1"
    }

    /// The helper inside this copy of Fondation, nil in a development build without it.
    static var bundledURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent(helperPath, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return url
    }

    static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    /// Shows the helper's own system prompt for one permission (macOS keeps them per binary, so
    /// only the helper can ask for itself and add itself to the list in System Settings). A
    /// running helper gets the distributed notification; a stopped one starts with
    /// `request-permission <kind>`.
    @MainActor static func requestPermission(_ kind: String) {
        if isRunning {
            DistributedNotificationCenter.default().postNotificationName(
                requestPermissionNotification, object: kind, userInfo: nil, deliverImmediately: true)
        } else if !launchesBlocked {
            lastAttempt = ContinuousClock.now
            open(arguments: ["request-permission", kind])
        }
    }

    /// Quits the helper and starts it again, so a Screen Recording grant applies (a running
    /// process does not see it). Waits up to 4 s for it to quit before forcing it.
    @MainActor static func relaunch() async {
        guard !launchesBlocked else { return }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        running.forEach { $0.terminate() }
        for _ in 0..<20 where running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(200))
        }
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
        try? await Task.sleep(for: .milliseconds(300))
        lastAttempt = ContinuousClock.now
        open(arguments: [])
        log.info("computer_helper_relaunched")
    }

    @MainActor private static func open(arguments: [String]) {
        guard let url = bundledURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.arguments = arguments
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            if let error {
                log.error("computer_helper_launch_failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
