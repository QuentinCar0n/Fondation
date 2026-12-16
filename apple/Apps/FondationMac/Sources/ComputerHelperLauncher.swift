import AppKit
import OSLog

/// Starts Fondation Computer Helper (the app that sees and drives the screen for bots) when the
/// app starts, so a fresh install does not answer the first bot action with `helper_unavailable`.
/// The daemon also relaunches the helper when it stops answering; both paths are harmless when it
/// already runs (Launch Services keeps one instance).
enum ComputerHelperLauncher {
    static let helperPath = "Contents/Helpers/FondationComputerHelper.app"
    private static let log = Logger(subsystem: "com.ultra.fondation.mac", category: "bots")

    /// No effect in a build without the helper inside the app (development builds), or with
    /// `FONDATION_NO_HELPER_LAUNCH=1` (isolated captures must not start the real helper).
    static func launchIfBundled() {
        if ProcessInfo.processInfo.environment["FONDATION_NO_HELPER_LAUNCH"] == "1" { return }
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
