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
        if ProcessInfo.processInfo.environment["FONDATION_NO_HELPER_LAUNCH"] == "1" { return }
        let now = ContinuousClock.now
        if let lastAttempt, now - lastAttempt < .seconds(10) { return }
        lastAttempt = now
        let url = Bundle.main.bundleURL.appendingPathComponent(helperPath, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            if let error {
                log.error("computer_helper_launch_failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
