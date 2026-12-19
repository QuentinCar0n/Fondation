import Foundation

/// How the helper app starts: its transport, its files and the auth of each transport.
public enum HelperLaunch {
    public enum Mode: Sendable, Equatable {
        /// Default: a login item serving `computer.sock`, token read from `computer.token`.
        case socket
        /// `--stdio`: one JSON line per request on stdin, one reply per line on stdout
        /// (`ProcessHelperClient`, which sends an empty token).
        case stdio
        /// Inside a bot's VM (P4, `GuestMode.isGuest()`): no Unix socket; the helper connects
        /// to the host over vsock (`GuestClient`) and serves the requests the host relays,
        /// without a token (the host helper checked it and strips it).
        case guest
    }

    public static let stdioFlag = "--stdio"

    /// `arguments` is `CommandLine.arguments` (the program path first, never a flag).
    /// `--stdio` counts only with a real parent holding the pipes: a parent pid of 1 means
    /// Launch Services started the app (`open --args --stdio`), which gets the socket mode
    /// and its token.
    /// `guest`: the helper runs in a bot's VM with the guest marker installed
    /// (`GuestMode.isGuest()`); `--stdio` with a real parent still wins (dev and tests).
    public static func mode(arguments: [String], parentPid: pid_t = getppid(), guest: Bool = false)
        -> Mode
    {
        if arguments.dropFirst().contains(stdioFlag) && parentPid != 1 { return .stdio }
        return guest ? .guest : .socket
    }

    /// The Mac app daemon's data directory, `<Application Support>/Fondation`.
    public static func computerDir(applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent("Fondation", isDirectory: true)
    }

    public static func socketPath(applicationSupport: URL) -> String {
        computerDir(applicationSupport: applicationSupport)
            .appendingPathComponent("computer.sock").path
    }

    /// Remote desktop socket (`DesktopServer`, spec 2026-12-16 section 5.1), next to
    /// `computer.sock`. Socket mode only.
    public static func desktopSocketPath(applicationSupport: URL) -> String {
        computerDir(applicationSupport: applicationSupport)
            .appendingPathComponent("desktop.sock").path
    }

    public static func tokenPath(applicationSupport: URL) -> String {
        computerDir(applicationSupport: applicationSupport)
            .appendingPathComponent("computer.token").path
    }

    /// `NeverCaptureStore` file: the last `never_capture` list, kept across restarts.
    public static func neverCapturePath(applicationSupport: URL) -> String {
        computerDir(applicationSupport: applicationSupport)
            .appendingPathComponent(NeverCaptureStore.fileName).path
    }

    /// The app daemon's `daemon.lock`: `imessage_*` are served only to the process holding
    /// its POSIX lock (`DaemonLockFile`, `DaemonPeerCheck.holdsDaemonLock`).
    public static func daemonLockPath(applicationSupport: URL) -> String {
        computerDir(applicationSupport: applicationSupport)
            .appendingPathComponent(DaemonLockFile.fileName).path
    }

    /// `InstanceLock` file: one socket helper per data folder.
    public static func lockPath(applicationSupport: URL) -> String {
        computerDir(applicationSupport: applicationSupport)
            .appendingPathComponent("computer.lock").path
    }

    /// `~/Library/Application Support` of the user (the helper is not sandboxed).
    public static var applicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    /// Socket: the token file is read again at every request (the daemon rewrites it at each
    /// start); a missing or empty file refuses everything. Stdio: only the empty token. Guest:
    /// only the empty token too; the only peer is the host helper, over the vsock connection
    /// the guest opened itself.
    public static func auth(for mode: Mode, tokenPath: String) -> HelperAuth {
        switch mode {
        case .socket: return .token { TokenAuth.readTokenFile(at: tokenPath) }
        case .stdio, .guest: return .stdioNoToken
        }
    }

    /// Stdio loop: each non-blank line goes through the router, its reply is written as one
    /// line. Lines are answered in order (the process client sends one request at a time).
    /// Returns when `lines` ends (the daemon closed stdin).
    public static func serve<Lines: AsyncSequence>(
        lines: Lines, router: RequestRouter, write: @Sendable (String) -> Void
    ) async where Lines.Element == String {
        do {
            for try await line in lines {
                if line.allSatisfy(\.isWhitespace) { continue }
                let reply = await router.handle(line: line)
                write(reply.replacingOccurrences(of: "\n", with: ""))
            }
        } catch {
            return
        }
    }

    /// Names of the permissions `status` reports missing, in a fixed order. The helper never
    /// asks for them: the user grants them in System Settings.
    public static func missingPermissions(_ status: HelperStatusDTO) -> [String] {
        var missing: [String] = []
        if !status.accessibility { missing.append("accessibility") }
        if !status.screenRecording { missing.append("screenRecording") }
        if !status.inputMonitoring { missing.append("inputMonitoring") }
        return missing
    }
}

/// Whether the app registers itself as a login item (`SMAppService.mainApp`) at launch.
public enum LoginItemPlan {
    /// Mirror of `SMAppService.Status`, so the decision is testable without ServiceManagement.
    public enum Status: Sendable, Equatable {
        case notRegistered, enabled, requiresApproval, notFound
    }

    /// Registers only when absent. `requiresApproval` waits for the user in System Settings:
    /// registering again would only repeat the system notice.
    /// A local SwiftPM build (`.build/`): the daily cache sweep deletes that folder, which
    /// would leave a login item pointing nowhere.
    public static func isDevBundle(path: String) -> Bool {
        path.contains("/.build/")
    }

    public static func shouldRegister(_ status: Status) -> Bool {
        switch status {
        case .notRegistered, .notFound: return true
        case .enabled, .requiresApproval: return false
        }
    }
}
