import Foundation

/// A file or a folder that the app keeps in Application Support or in Caches.
///
/// The installed app, and the app on iPhone and iPad, have the plain path. Every other build of the Mac app has the same
/// path in a folder named after its bundle id (`MacAppBuild`). A new file goes in this list (`AppFileTests` reads the
/// sources and fails for a path made elsewhere).
public enum AppFile: String, CaseIterable, Sendable {
    // Application Support
    case daemon = "Fondation"
    case shortcuts = "FondationUltra/keybindings.json"
    case browserCaptures = "FondationUltra/BrowserArtifacts"
    case account = "FondationAccount"
    // Caches
    case artifacts = "FondationArtifacts"
    case automationReports = "FondationAutomationReports"
    case forgeLists = "fondation-forge-lists"
    case markdownMedia = "fondation-markdown-media"
    case projectIcons = "fondation-project-icons"
    case relayLog = "relay-tunnel.log"
    case snapshots = "Fondation/SnapShots"
    case usageLimits = "usage-limits"
    case worktrees = "FondationUltra/worktree-cache"

    var parent: FileManager.SearchPathDirectory {
        switch self {
        case .daemon, .shortcuts, .browserCaptures, .account: .applicationSupportDirectory
        default: .cachesDirectory
        }
    }

    /// `suffix` ends the name of a file that exists once per daemon (`usage-limits-<daemon>.json`).
    public func url(_ suffix: String = "", bundleId: String? = Bundle.main.bundleIdentifier) -> URL {
        let base = FileManager.default.urls(for: parent, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let own = MacAppBuild.mark(bundleId).map { base.appendingPathComponent($0, isDirectory: true) } ?? base
        return own.appendingPathComponent(rawValue + suffix)
    }
}
