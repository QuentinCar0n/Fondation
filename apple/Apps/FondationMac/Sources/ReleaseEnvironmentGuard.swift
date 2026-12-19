import Foundation
import Darwin

/// Test and demo hooks of the app are read from `FONDATION_*` environment variables (captures,
/// forced states, fake servers, replay fixtures). Release builds remove them from the process
/// environment at launch, before any view or store reads them, so a shipped app never runs a
/// test path by accident; the embedded daemon inherits the cleaned environment.
///
/// Kept in Release: `FONDATION_DAEMON_URL` (explicit daemon), `FONDATION_ACCOUNT_URL`, and the two
/// switches that turn bot features off in isolated copies (`FONDATION_NO_STOP_HOTKEY`,
/// `FONDATION_NO_HELPER_LAUNCH`).
/// `FONDATION_ALLOW_TEST_HOOKS=1` keeps every variable (explicit opt-in for diagnostics).
/// Debug builds keep everything.
enum ReleaseEnvironmentGuard {
    static let keptInRelease: Set<String> = [
        "FONDATION_DAEMON_URL", "FONDATION_ACCOUNT_URL",
        // The explicit daemon's API token (I11): its token file, or its data directory.
        "FONDATION_DAEMON_TOKEN_FILE", "FONDATION_DAEMON_DATA_DIR",
        // They only turn features off: an isolated copy must never take the global stop shortcut
        // or start the real Computer Helper.
        "FONDATION_NO_STOP_HOTKEY", "FONDATION_NO_HELPER_LAUNCH",
    ]

    static func apply() {
        #if !DEBUG
        let env = ProcessInfo.processInfo.environment
        guard env["FONDATION_ALLOW_TEST_HOOKS"] != "1" else { return }
        for key in env.keys where key.hasPrefix("FONDATION_") && !keptInRelease.contains(key) {
            unsetenv(key)
        }
        #endif
    }
}
