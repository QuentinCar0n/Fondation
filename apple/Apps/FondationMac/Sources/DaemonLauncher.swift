import Foundation
import Darwin

/// Supervises the local `fondationd` Rust daemon and macOS Keep-Awake activity assertion.
///
/// Release builds run the daemon embedded in the app (`Contents/Helpers/fondationd`) with the
/// app's own data directory (`~/Library/Application Support/Fondation`) on a port of its own
/// (preferred 7480, otherwise any free port, remembered). An existing daemon is reused only when
/// its environment id matches the identity stored in that data directory, so the app never
/// attaches to another daemon (a development or demo daemon, a CLI install) by accident.
/// `FONDATION_DAEMON_URL` (environment or user default) points the app at a daemon explicitly.
///
/// Debug builds keep the development flow: daemon on :7433, binary from `FONDATION_DEV_DAEMON`
/// (path to a locally built fondationd) or the usual install locations.
@MainActor
final class DaemonSupervisor {
    private var process: Process?
    private var sleepAssertion: NSObjectProtocol?
    /// The app's supervisor (Settings hands the daemon over to the keep-reachable agent).
    static weak var current: DaemonSupervisor?

    init() { if Self.current == nil { Self.current = self } }

    nonisolated static let preferredPort = 7480
    private nonisolated static let portDefaultsKey = "fondation.app.daemonPort"

    /// Data directory of the daemon the app owns.
    nonisolated static var appDataDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Fondation", isDirectory: true)
    }

    /// Explicit daemon chosen by the user or a launch environment.
    nonisolated static var explicitDaemonURL: URL? {
        (ProcessInfo.processInfo.environment["FONDATION_DAEMON_URL"] ?? UserDefaults.standard.string(forKey: "FONDATION_DAEMON_URL"))
            .flatMap(URL.init(string:))
    }

    /// Makes sure a daemon is reachable and returns its base URL (nil when none could be started).
    @discardableResult
    func ensureDaemonRunning() async -> URL? {
        Self.current = self
        #if DEBUG
        return await ensureDevelopmentDaemon(port: 7433)
        #else
        if let explicit = Self.explicitDaemonURL { return explicit }
        return await ensureAppDaemon()
        #endif
    }

    // MARK: Release: app-owned daemon

    private func ensureAppDaemon() async -> URL? {
        let dataDir = Self.appDataDirectory
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let saved = UserDefaults.standard.integer(forKey: Self.portDefaultsKey)
        let preferred = saved > 0 ? saved : Self.preferredPort
        let ownId = Self.storedEnvironmentId(in: dataDir)

        // Already running (previous app session, or `fondationd service` with this data dir)?
        if let ownId, let runningId = await Self.healthEnvironmentId(port: preferred), runningId == ownId {
            return Self.url(port: preferred)
        }
        guard let binary = locateDaemonBinary() else { return nil }
        // The previous daemon can take a moment to exit after the app quits: wait up to 3 s for it.
        var free = Self.isPortFree(preferred)
        for _ in 0..<12 where !free {
            try? await Task.sleep(nanoseconds: 250_000_000)
            free = Self.isPortFree(preferred)
        }
        let port = free ? preferred : (Self.freePort() ?? preferred)
        UserDefaults.standard.set(port, forKey: Self.portDefaultsKey)

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["up", "--port", "\(port)", "--data-dir", dataDir.path]
        var env = ProcessInfo.processInfo.environment
        env["FONDATION_EMBEDDED"] = "1"
        proc.environment = env
        let logURL = dataDir.appendingPathComponent("fondationd.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try? FileHandle(forWritingTo: logURL)
        log?.seekToEndOfFile()
        proc.standardOutput = log ?? FileHandle.nullDevice
        proc.standardError = log ?? FileHandle.nullDevice
        do {
            try proc.run()
            process = proc
        } catch {
            return nil
        }
        // Wait until the daemon answers with the identity of our data directory.
        for _ in 0..<50 {
            try? await Task.sleep(for: .milliseconds(100))
            if let id = await Self.healthEnvironmentId(port: port),
               id == Self.storedEnvironmentId(in: dataDir) {
                return Self.url(port: port)
            }
            if !proc.isRunning { return nil }
        }
        return Self.url(port: port)
    }

    // MARK: Debug: development daemon

    private func ensureDevelopmentDaemon(port: Int) async -> URL? {
        let url = Self.explicitDaemonURL ?? Self.url(port: port)
        if await Self.healthEnvironmentId(port: url.port ?? port) != nil { return url }
        guard Self.explicitDaemonURL == nil, let binary = locateDaemonBinary() else { return url }
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["up", "--port", "\(port)"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            process = proc
            try? await Task.sleep(for: .milliseconds(250))
        } catch {
            // The user can still connect manually or run fondationd in a terminal.
        }
        return url
    }

    /// "Update everything" (sidebar footer): stops the daemon this app started so that
    /// `ensureDaemonRunning` launches the binary now on disk. A daemon the app did not start
    /// (reused from an earlier session, a `fondationd service`) is left running.
    @discardableResult
    func restartOwnedDaemon() async -> URL? {
        #if !DEBUG
        // Keep-reachable agent installed: launchd owns the daemon, so restart it through launchd.
        if process == nil, Self.explicitDaemonURL == nil, KeepReachableAgent.isInstalled {
            let saved = UserDefaults.standard.integer(forKey: Self.portDefaultsKey)
            let port = saved > 0 ? saved : Self.preferredPort
            if await KeepReachableAgent.restartDaemon(port: port) { return Self.url(port: port) }
        }
        #endif
        if let p = process, p.isRunning {
            p.terminate()
            for _ in 0..<40 where p.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            process = nil
        }
        return await ensureDaemonRunning()
    }

    /// Command that starts the app's daemon by hand (T3 "Copy relaunch command", shown when the
    /// server is not back after a restart).
    nonisolated static var relaunchCommand: String {
        #if DEBUG
        let dev = ProcessInfo.processInfo.environment["FONDATION_DEV_DAEMON"] ?? ""
        return "\(dev.isEmpty ? "fondationd" : "'\(dev)'") up --port 7433"
        #else
        if let explicit = explicitDaemonURL { return "fondationd up --port \(explicit.port ?? preferredPort)" }
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fondationd").path
        let saved = UserDefaults.standard.integer(forKey: portDefaultsKey)
        return "'\(binary)' up --port \(saved > 0 ? saved : preferredPort) --data-dir '\(appDataDirectory.path)'"
        #endif
    }

    // MARK: Keep-Awake

    func updateKeepAwake(isWorking: Bool, enabled: Bool) {
        if isWorking && enabled {
            if sleepAssertion == nil {
                sleepAssertion = ProcessInfo.processInfo.beginActivity(
                    options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                    reason: "Fondation agents are actively running"
                )
            }
        } else if let token = sleepAssertion {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertion = nil
        }
    }

    func shutdownIfOwned() {
        if let token = sleepAssertion {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertion = nil
        }
        process?.terminate()
        process = nil
    }

    // MARK: Helpers

    nonisolated static func url(port: Int) -> URL { URL(string: "http://127.0.0.1:\(port)")! }

    /// `environment_id` from `identity.json` in a daemon data directory.
    nonisolated static func storedEnvironmentId(in dataDir: URL) -> String? {
        guard let data = try? Data(contentsOf: dataDir.appendingPathComponent("identity.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["environment_id"] as? String
    }

    /// `environment_id` reported by `/api/health` on 127.0.0.1:port, nil when nothing answers.
    nonisolated static func healthEnvironmentId(port: Int) async -> String? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/health") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 0.6
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["environment_id"] as? String ?? ""
    }

    nonisolated static func isPortFree(_ port: Int) -> Bool { bind(port: port) != nil }

    /// A port the kernel reports free (bind to port 0).
    nonisolated static func freePort() -> Int? { bind(port: 0) }

    private nonisolated static func bind(port: Int) -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // Same as the daemon's listener (tokio sets SO_REUSEADDR): a port left in TIME_WAIT by the
        // previous app session counts as free, so the remembered port survives a quick relaunch.
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { return nil }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    private func locateDaemonBinary() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fondationd")]
        #if DEBUG
        // Development: a locally built daemon, e.g. FONDATION_DEV_DAEMON=$PWD/target/release/fondationd
        if let dev = ProcessInfo.processInfo.environment["FONDATION_DEV_DAEMON"], !dev.isEmpty {
            candidates.insert(URL(fileURLWithPath: dev), at: 0)
        }
        candidates += [URL(fileURLWithPath: "/usr/local/bin/fondationd"), URL(fileURLWithPath: "/opt/homebrew/bin/fondationd")]
        #endif
        return candidates.first(where: { fm.isExecutableFile(atPath: $0.path) })
    }
}
