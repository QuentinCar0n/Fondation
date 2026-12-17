import Foundation

/// "Keep reachable when Fondation is closed" (T3 parity: T3 installs its server as a boot
/// service with `KeepAlive`). A per-user LaunchAgent runs the daemon embedded in this app,
/// independent of the UI: Fondation Connect stays online after the app quits or crashes, at
/// login, and after a daemon crash (launchd restarts it within 5 s). The app adopts that daemon
/// on launch (same data directory, same identity, see `DaemonSupervisor`), and the phone can
/// open the app remotely through it (`POST /api/host/app/open`).
///
/// The agent costs the daemon's idle footprint (about 85 MB, no CPU at rest).
@MainActor
enum KeepReachableAgent {
    static let label = "com.ultra.fondation.daemon"

    static var plistURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var helperURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fondationd") }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    /// The helper is embedded in release builds only (debug builds use a development daemon).
    static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: helperURL.path) }

    private static var domain: String { "gui/\(getuid())" }

    static func plist(port: Int, dataDir: URL) throws -> Data {
        let log = dataDir.appendingPathComponent("fondationd.log").path
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [helperURL.path, "up", "--port", "\(port)", "--data-dir", dataDir.path],
            // FONDATION_BOTS_LOCAL_TOKEN: the app sends the API token on loopback (I11). The
            // daemon requires it by default; "1" keeps the opt-out (0) from ever applying.
            "EnvironmentVariables": ["FONDATION_EMBEDDED": "1", "FONDATION_LAUNCHED_BY": "agent", "FONDATION_BOTS_LOCAL_TOKEN": "1"],
            "WorkingDirectory": NSHomeDirectory(),
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 5,
            "ExitTimeOut": 30,
            "ProcessType": "Interactive",
            "StandardOutPath": log,
            "StandardErrorPath": log,
        ]
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    /// Runs launchctl off the main actor and returns its exit status (-1 when it cannot start).
    /// `bootout` can take seconds (up to `ExitTimeOut`), so this never blocks the main thread:
    /// the process reports its exit through `terminationHandler`, which resumes the continuation
    /// exactly once (`run()` throwing means the handler never fires, so that path resumes
    /// instead). Output goes to /dev/null: no pipe exists, so none can fill up and stall it.
    @discardableResult
    private nonisolated static func launchctl(_ args: [String]) async -> Int32 {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = makeTerminationHandler(resuming: continuation)
            do {
                try p.run()
            } catch {
                p.terminationHandler = nil
                continuation.resume(returning: -1)
            }
        }
    }

    /// `terminationHandler` runs on a background queue: built in a nonisolated context and
    /// `@Sendable`, so it is never inferred main-actor isolated (that traps at run time).
    private nonisolated static func makeTerminationHandler(
        resuming continuation: CheckedContinuation<Int32, Never>
    ) -> @Sendable (Process) -> Void {
        { proc in continuation.resume(returning: proc.terminationStatus) }
    }

    /// Launch point of the agent's daemon: rotates an oversized `fondationd.log` off the main
    /// actor (launchd reopens StandardOutPath at every spawn, the old daemon keeps the renamed
    /// file until it exits).
    private nonisolated static func rotateLog() async {
        DaemonLogRotation.rotateIfNeeded(in: DaemonSupervisor.appDataDirectory)
    }

    /// Installs and starts the agent, handing the daemon over from the app. Returns an error
    /// message, or nil once the agent's daemon answers on `port`.
    static func install(port: Int) async -> String? {
        guard isAvailable else { return "Available in the installed Fondation app only." }
        let dataDir = DaemonSupervisor.appDataDirectory
        do {
            try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try plist(port: port, dataDir: dataDir).write(to: plistURL, options: .atomic)
        } catch {
            return "Could not write the login item: \(error.localizedDescription)"
        }
        // One daemon per data directory: stop the app's own child first, then let launchd run it.
        DaemonSupervisor.current?.shutdownIfOwned()
        for _ in 0..<40 where !DaemonSupervisor.isPortFree(port) {
            try? await Task.sleep(for: .milliseconds(125))
        }
        await launchctl(["bootout", "\(domain)/\(label)"])
        await rotateLog()
        let rc = await launchctl(["bootstrap", domain, plistURL.path])
        if rc != 0 {
            // Already loaded (same plist): kick it so it runs this binary.
            await launchctl(["kickstart", "-k", "\(domain)/\(label)"])
        }
        let ownId = DaemonSupervisor.storedEnvironmentId(in: dataDir)
        for _ in 0..<60 {
            if let id = await DaemonSupervisor.healthEnvironmentId(port: port), ownId == nil || id == ownId { return nil }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return "The background daemon did not start. See fondationd.log."
    }

    /// Restarts the agent's daemon so it runs the binary now on disk ("Update everything").
    /// Returns true once the daemon answers on `port` again with this data directory's id.
    static func restartDaemon(port: Int) async -> Bool {
        guard isInstalled else { return false }
        await rotateLog()
        if await launchctl(["kickstart", "-k", "\(domain)/\(label)"]) != 0 {
            // Not loaded (agent file present but booted out): load it again.
            await launchctl(["bootstrap", domain, plistURL.path])
        }
        let ownId = DaemonSupervisor.storedEnvironmentId(in: DaemonSupervisor.appDataDirectory)
        for _ in 0..<80 {
            try? await Task.sleep(for: .milliseconds(250))
            if let id = await DaemonSupervisor.healthEnvironmentId(port: port), ownId == nil || id == ownId { return true }
        }
        return false
    }

    /// Stops and removes the agent; the app starts its own daemon again.
    static func uninstall() async {
        await launchctl(["bootout", "\(domain)/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
        _ = await DaemonSupervisor.current?.ensureDaemonRunning()
    }
}
