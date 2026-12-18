import Foundation
import Darwin
import FondationKit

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
///
/// One daemon per data directory: the daemon holds `daemon.lock` in its data directory and
/// writes `daemon.json` (pid and port) once it listens. The app never starts a second daemon
/// next to a live one: a daemon that listens but answers slowly is waited for (about 12 s, off
/// the main actor), and a child that exits with `dataDirLockedExitCode` means another daemon
/// owns the directory, so the app connects to the port named in `daemon.json`.
@MainActor
final class DaemonSupervisor {
    private var process: Process?
    private var sleepAssertion: NSObjectProtocol?
    /// The app's supervisor (Settings hands the daemon over to the keep-reachable agent).
    static weak var current: DaemonSupervisor?

    /// Called on the main actor after a daemon that exited on its own was started again, with
    /// its base URL (the port can differ). Meant for `store.reconnect(to:)`.
    var onDaemonRelaunched: (@MainActor (URL) -> Void)?
    /// The daemon that owns the data directory is alive but did not answer in time: the returned
    /// URL is right, nothing was started, the store keeps retrying.
    private(set) var isDaemonBusy = false
    /// Too many fast consecutive exits: automatic relaunch stopped until the next explicit
    /// `ensureDaemonRunning` (the "Restart daemon" button).
    private(set) var gaveUpRelaunching = false

    /// Launch in flight, shared by concurrent callers so two children are never started.
    private var ensureTask: Task<URL?, Never>?
    /// Children the app itself asked to stop: their exit is not a crash.
    private var requestedExitPIDs: Set<Int32> = []
    private var relaunchTask: Task<Void, Never>?
    private var consecutiveFailures = 0
    private var childStartedAt: ContinuousClock.Instant?

    init() {
        if Self.current == nil { Self.current = self }
        Self.registerLocalDaemonToken() // I11: the store sends this daemon's API token
        DaemonLogRotation.startPeriodicCap(in: Self.appDataDirectory)
    }

    nonisolated static let preferredPort = 7480
    private nonisolated static let portDefaultsKey = "fondation.app.daemonPort"
    /// `fondationd up` exit code when another daemon holds the data directory lock
    /// (`EXIT_DATA_DIR_LOCKED` in crates/fondationd/src/data_dir_lock.rs).
    nonisolated static let dataDirLockedExitCode: Int32 = 75
    /// Sidecar the daemon writes in its data directory once it listens: `{"pid", "port"}`.
    nonisolated static let sidecarFileName = "daemon.json"
    /// A child that stayed up this long was healthy: the next exit starts a fresh backoff.
    private nonisolated static let stableUptime: Duration = .seconds(60)
    /// Relaunch delays 1, 2, 4, 8, 16, 30, 30, 30 s, then give up.
    private nonisolated static let maxFastFailures = 8
    private nonisolated static let maxBackoffSeconds = 30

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
        // Asked for by the app or the user: automatic relaunch starts from a fresh backoff.
        consecutiveFailures = 0
        gaveUpRelaunching = false
        return await ensureDaemon()
    }

    private func ensureDaemon() async -> URL? {
        #if DEBUG
        return await ensureDevelopmentDaemon(port: 7433)
        #else
        if let explicit = Self.explicitDaemonURL { return explicit }
        // The steps below suspend: concurrent callers (launch, "Restart daemon", the automatic
        // relaunch) share one attempt instead of each starting a child.
        if let running = ensureTask { return await running.value }
        let task = Task { await self.ensureAppDaemon() }
        ensureTask = task
        let url = await task.value
        ensureTask = nil
        return url
        #endif
    }

    // MARK: Release: app-owned daemon

    private func ensureAppDaemon() async -> URL? {
        let dataDir = Self.appDataDirectory
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let saved = UserDefaults.standard.integer(forKey: Self.portDefaultsKey)
        let preferred = saved > 0 ? saved : Self.preferredPort
        let ownId = Self.storedEnvironmentId(in: dataDir)
        isDaemonBusy = false

        // 1. The daemon that owns the data directory says where it is (`daemon.json`, live pid).
        switch await Self.adoptSidecarDaemon(in: dataDir) {
        case .healthy(let port): return remember(port: port)
        case .busy(let port):
            isDaemonBusy = true
            return Self.url(port: port)
        case .none: break
        }

        // 2. No sidecar (a daemon from before `daemon.json`, or one still starting): the
        //    remembered port. Listening but slow is waited for, never doubled.
        var preferredTaken = false
        if let ownId {
            switch await Self.waitForDaemon(port: preferred, goneAfter: .zero) {
            case .healthy(let id) where id == ownId:
                return remember(port: preferred)
            case .healthy, .foreign:
                preferredTaken = true // another program or another daemon: leave it alone
            case .busy:
                // A port we already confirmed as ours and that still listens is our daemon,
                // busy: connect to it and start nothing.
                if saved > 0 {
                    isDaemonBusy = true
                    return Self.url(port: preferred)
                }
                preferredTaken = true
            case .gone: break
            }
        }

        // 3. Keep-reachable agent installed: launchd owns the daemon. A child of ours would take
        //    the data directory and make launchd fail every ThrottleInterval, so restart the
        //    agent's daemon instead and wait for it.
        if KeepReachableAgent.isInstalled {
            let port = Self.agentPort() ?? preferred
            if port != preferred || ownId == nil {
                switch await Self.waitForDaemon(port: port, goneAfter: .zero) {
                case .healthy(let id) where ownId == nil || id == ownId:
                    return remember(port: port)
                case .busy:
                    isDaemonBusy = true
                    return Self.url(port: port)
                case .healthy, .foreign, .gone: break
                }
            }
            if await KeepReachableAgent.restartDaemon(port: port) { return remember(port: port) }
            if case .healthy(let adopted) = await Self.adoptSidecarDaemon(in: dataDir) {
                return remember(port: adopted)
            }
            return nil
        }

        // 4. Nothing owns the data directory: start our child.
        guard let binary = locateDaemonBinary() else { return nil }
        // The previous daemon can take a moment to exit after the app quits: wait up to 3 s for it.
        var free = Self.isPortFree(preferred)
        if !preferredTaken {
            for _ in 0..<12 where !free {
                try? await Task.sleep(for: .milliseconds(250))
                free = Self.isPortFree(preferred)
            }
        }
        // Remembered only once the daemon answers on it: a failed launch keeps the previous port.
        let port = free ? preferred : (Self.freePort() ?? preferred)
        guard let proc = spawnDaemon(binary: binary, port: port, dataDir: dataDir) else { return nil }
        // Wait until the daemon answers with the identity of our data directory.
        for _ in 0..<150 {
            try? await Task.sleep(for: .milliseconds(100))
            if !proc.isRunning {
                // Another daemon took the data directory first: connect to that one.
                guard proc.terminationReason == .exit,
                      proc.terminationStatus == Self.dataDirLockedExitCode else { return nil }
                return await adoptAfterLockedExit(in: dataDir)
            }
            if let id = await Self.healthEnvironmentId(port: port, timeout: 1.5),
               id == Self.storedEnvironmentId(in: dataDir) {
                return remember(port: port)
            }
        }
        // Still starting (long migration): right URL, not remembered yet. `daemon.json` names it
        // on the next launch.
        return Self.url(port: port)
    }

    /// The port becomes the remembered one only after a successful health check on it.
    private func remember(port: Int) -> URL {
        UserDefaults.standard.set(port, forKey: Self.portDefaultsKey)
        return Self.url(port: port)
    }

    private func spawnDaemon(binary: URL, port: Int, dataDir: URL) -> Process? {
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["up", "--port", "\(port)", "--data-dir", dataDir.path]
        var env = ProcessInfo.processInfo.environment
        env["FONDATION_EMBEDDED"] = "1"
        // The bot actions that widen what a bot may do need the API token even on loopback
        // (I11): this app sends it (`LocalDaemonAuth`). The daemon requires it by default; "1"
        // is written so an inherited FONDATION_BOTS_LOCAL_TOKEN=0 never turns it off.
        env["FONDATION_BOTS_LOCAL_TOKEN"] = "1"
        proc.environment = env
        let logURL = dataDir.appendingPathComponent(DaemonLogRotation.fileName)
        // Launch point: a previous daemon no longer writes here (or keeps writing to the renamed
        // file through its own fd), so renaming an oversized log is safe.
        DaemonLogRotation.rotateIfNeeded(in: dataDir)
        // O_APPEND (unlike `FileHandle(forWritingTo:)`): every write lands at the current end of
        // file, so the periodic copy-then-truncate in `DaemonLogRotation` cannot leave a sparse
        // hole behind the child's next write.
        let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        let log = fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
        proc.standardOutput = log ?? FileHandle.nullDevice
        proc.standardError = log ?? FileHandle.nullDevice
        proc.terminationHandler = Self.makeTerminationHandler(for: self)
        do {
            try proc.run()
        } catch {
            return nil
        }
        process = proc
        childStartedAt = ContinuousClock.now
        // The helper serves iMessage to this child only once the app registered it.
        DaemonHelperRegistration.start(process: proc, dataDir: dataDir)
        return proc
    }

    /// Our child lost the data directory to a daemon that is starting or running: wait for its
    /// `daemon.json` and connect to the port it names.
    private func adoptAfterLockedExit(in dataDir: URL) async -> URL? {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        while clock.now < deadline {
            switch await Self.adoptSidecarDaemon(in: dataDir) {
            case .healthy(let port): return remember(port: port)
            case .busy(let port):
                isDaemonBusy = true
                return Self.url(port: port)
            case .none: try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return nil
    }

    /// Port of the keep-reachable agent's daemon, from its launchd plist.
    private static func agentPort() -> Int? {
        guard let data = try? Data(contentsOf: KeepReachableAgent.plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let args = plist["ProgramArguments"] as? [String],
              let flag = args.firstIndex(of: "--port"), args.indices.contains(flag + 1) else { return nil }
        return Int(args[flag + 1])
    }

    // MARK: Child supervision

    /// `Process.terminationHandler` runs on a background queue. The closure is built in a
    /// nonisolated context so it can never be inferred main-actor isolated (that inference
    /// crashes the isolation check at run time); it reads plain values from the process and hops
    /// to the main actor explicitly.
    private nonisolated static func makeTerminationHandler(for supervisor: DaemonSupervisor) -> @Sendable (Process) -> Void {
        { [weak supervisor] proc in
            let pid = proc.processIdentifier
            let status = proc.terminationStatus
            let exitedNormally = proc.terminationReason == .exit
            Task { @MainActor [weak supervisor] in
                supervisor?.childDidExit(pid: pid, status: status, exitedNormally: exitedNormally)
            }
        }
    }

    private func childDidExit(pid: Int32, status: Int32, exitedNormally: Bool) {
        let requested = requestedExitPIDs.remove(pid) != nil
        // A child the app already let go of (restart, hand-over to the agent, quit) is not ours
        // to relaunch.
        guard process?.processIdentifier == pid else { return }
        process = nil
        if requested { return }
        // Another daemon owns the data directory: the launch that started this child adopts it.
        if exitedNormally, status == Self.dataDirLockedExitCode { return }
        scheduleRelaunch()
    }

    private func scheduleRelaunch() {
        guard relaunchTask == nil else { return }
        if let started = childStartedAt, ContinuousClock.now - started >= Self.stableUptime {
            consecutiveFailures = 0
        }
        relaunchTask = Task { [weak self] in
            await self?.relaunchLoop()
            self?.relaunchTask = nil
        }
    }

    private func relaunchLoop() async {
        while !Task.isCancelled {
            guard consecutiveFailures < Self.maxFastFailures else {
                gaveUpRelaunching = true
                return
            }
            let delay = min(Self.maxBackoffSeconds, 1 << consecutiveFailures)
            consecutiveFailures += 1
            try? await Task.sleep(for: .seconds(delay))
            if Task.isCancelled { return }
            if let url = await ensureDaemon() {
                onDaemonRelaunched?(url)
                return
            }
        }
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
            let port = Self.agentPort() ?? (saved > 0 ? saved : Self.preferredPort)
            if await KeepReachableAgent.restartDaemon(port: port) { return remember(port: port) }
        }
        #endif
        if let p = process, p.isRunning {
            requestedExitPIDs.insert(p.processIdentifier)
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
        relaunchTask?.cancel()
        relaunchTask = nil
        if let p = process, p.isRunning {
            requestedExitPIDs.insert(p.processIdentifier)
            p.terminate()
        }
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

    /// `environment_id` reported by `/api/health` on 127.0.0.1:port, nil when nothing answers in
    /// `timeout`. Nil does not mean "dead": use `probe` to tell a slow daemon from a closed port.
    nonisolated static func healthEnvironmentId(port: Int, timeout: TimeInterval = 0.6) async -> String? {
        if case .healthy(let id) = await probe(port: port, timeout: timeout) { return id }
        return nil
    }

    /// What answers on 127.0.0.1:port.
    enum DaemonProbe: Sendable {
        /// A Fondation daemon, with its `environment_id`.
        case healthy(String)
        /// Something else answers HTTP there.
        case foreign
        /// The port accepts connections but `/api/health` did not answer in time (busy daemon).
        case unresponsive
        /// Connection refused: nothing listens.
        case notListening
    }

    nonisolated static func probe(port: Int, timeout: TimeInterval) async -> DaemonProbe {
        guard isListening(port: port),
              let url = URL(string: "http://127.0.0.1:\(port)/api/health") else { return .notListening }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await DaemonClient.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .foreign }
            return .healthy(obj["environment_id"] as? String ?? "")
        } catch let error as URLError where error.code == .cannotConnectToHost {
            return .notListening
        } catch {
            return .unresponsive
        }
    }

    enum DaemonWait: Sendable {
        case healthy(String)
        case foreign
        /// Still listening at the end of the budget, still no answer.
        case busy
        /// Nothing listened for `goneAfter`.
        case gone
    }

    /// Probes until the daemon answers, for `budget` at most. Runs off the main actor
    /// (nonisolated async). A closed port ends the wait after `goneAfter`; a port that listens
    /// keeps it going, so a slow daemon is never mistaken for a dead one.
    nonisolated static func waitForDaemon(port: Int, budget: Duration = .seconds(12), goneAfter: Duration) async -> DaemonWait {
        let clock = ContinuousClock()
        let deadline = clock.now + budget
        var refusedSince: ContinuousClock.Instant?
        while true {
            let remaining = deadline - clock.now
            guard remaining > .zero, !Task.isCancelled else { return .busy }
            let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
            switch await probe(port: port, timeout: min(3, max(0.6, seconds))) {
            case .healthy(let id): return .healthy(id)
            case .foreign: return .foreign
            case .notListening:
                let since = refusedSince ?? clock.now
                refusedSince = since
                if clock.now - since >= goneAfter { return .gone }
                try? await Task.sleep(for: .milliseconds(200))
            case .unresponsive:
                refusedSince = nil
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    struct DaemonSidecar: Sendable {
        let pid: Int32
        let port: Int
    }

    /// `daemon.json` of a data directory when the pid it names is alive (`kill(pid, 0)`).
    nonisolated static func liveSidecar(in dataDir: URL) -> DaemonSidecar? {
        guard let data = try? Data(contentsOf: dataDir.appendingPathComponent(sidecarFileName)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = (obj["pid"] as? NSNumber)?.int32Value, pid > 1,
              let port = (obj["port"] as? NSNumber)?.intValue, (1...65535).contains(port) else { return nil }
        // EPERM: the process exists, owned by someone else.
        guard kill(pid, 0) == 0 || errno == EPERM else { return nil }
        return DaemonSidecar(pid: pid, port: port)
    }

    private enum Adoption: Sendable {
        case healthy(Int)
        case busy(Int)
        case none
    }

    /// The daemon named by `daemon.json`, waited for when it is slow. `.none` when there is no
    /// live sidecar, or when its port stays closed (a pid reused after a crash).
    private nonisolated static func adoptSidecarDaemon(in dataDir: URL) async -> Adoption {
        guard let sidecar = liveSidecar(in: dataDir) else { return .none }
        switch await waitForDaemon(port: sidecar.port, goneAfter: .seconds(1)) {
        case .healthy(let id):
            let ownId = storedEnvironmentId(in: dataDir)
            return ownId == nil || ownId == id ? .healthy(sidecar.port) : .none
        case .busy: return .busy(sidecar.port)
        case .foreign, .gone: return .none
        }
    }

    /// True when 127.0.0.1:port accepts a TCP connection (or holds it pending: full backlog).
    nonisolated static func isListening(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(clamping: port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        // No verdict in 300 ms on loopback: the port is held, its owner is not accepting yet.
        guard poll(&pfd, 1, 300) > 0 else { return true }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
        return soError == 0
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

/// Size cap for `fondationd.log`, written by the app's child (`DaemonSupervisor.spawnDaemon`)
/// and by the keep-reachable agent (launchd `StandardOutPath`/`StandardErrorPath`).
///
/// Two paths:
/// - At launch points (before the app starts a child, before it bootstraps or kickstarts the
///   agent): over `rotateBytes`, the log is renamed to `.1` (`.1` to `.2`, the old `.2` is
///   dropped). Renaming never disturbs a live writer: its fd follows the renamed file until it
///   exits, and the next daemon opens a fresh `fondationd.log`.
/// - A daemon under launchd can run for weeks without a launch point. Every hour, off the main
///   actor, a log over `hardCapBytes` is copied to `.1` and then truncated in place. Truncating
///   a file a live process writes to is acceptable here only because every writer opens it
///   with O_APPEND (launchd opens StandardOutPath append-only, the app's child gets an O_APPEND
///   fd from `spawnDaemon`): each write goes to the current end of file, so after truncation
///   the daemon simply continues at offset 0 instead of at its old offset (which would leave a
///   sparse hole of the old size). Lines written between the copy and the truncation are lost;
///   that is the accepted cost of a hard cap reached only in pathological cases.
enum DaemonLogRotation {
    static let fileName = "fondationd.log"
    /// Rotate at a launch point above 10 MiB.
    static let rotateBytes: UInt64 = 10 << 20
    /// Copy-then-truncate a live log above 50 MiB.
    static let hardCapBytes: UInt64 = 50 << 20
    /// Generations kept besides the live file: `.1` and `.2`.
    static let generations = 2
    static let checkInterval: Duration = .seconds(3600)

    /// Serializes the launch-point rename and the periodic copy-then-truncate.
    private static let lock = NSLock()
    /// Guarded by `lock`.
    nonisolated(unsafe) private static var watchStarted = false

    /// Renames an oversized log out of the way. Call only right before a daemon (re)starts.
    static func rotateIfNeeded(in dataDir: URL) {
        lock.lock()
        defer { lock.unlock() }
        let log = dataDir.appendingPathComponent(fileName)
        guard size(of: log) > rotateBytes else { return }
        shiftGenerations(of: log)
        _ = rename(log.path, generation(1, of: log).path)
    }

    /// Starts the hourly hard-cap check once per app process.
    static func startPeriodicCap(in dataDir: URL) {
        lock.lock()
        let first = !watchStarted
        watchStarted = true
        lock.unlock()
        guard first else { return }
        Task.detached(priority: .background) {
            while !Task.isCancelled {
                try? await Task.sleep(for: checkInterval)
                capLiveLog(in: dataDir)
            }
        }
    }

    /// Copy-then-truncate when the log is over the hard cap (see the type comment for why
    /// truncating under a live O_APPEND writer is safe).
    static func capLiveLog(in dataDir: URL) {
        lock.lock()
        defer { lock.unlock() }
        let log = dataDir.appendingPathComponent(fileName)
        guard size(of: log) > hardCapBytes else { return }
        shiftGenerations(of: log)
        // APFS clones the file (copy-on-write): cheap even at 50 MiB.
        guard (try? FileManager.default.copyItem(at: log, to: generation(1, of: log))) != nil else { return }
        _ = truncate(log.path, 0)
    }

    private static func size(of url: URL) -> UInt64 {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return 0 }
        return UInt64(max(0, st.st_size))
    }

    private static func generation(_ n: Int, of log: URL) -> URL {
        log.deletingLastPathComponent().appendingPathComponent("\(log.lastPathComponent).\(n)")
    }

    /// `.n-1` to `.n`, ..., `.1` to `.2`: rename(2) replaces the oldest atomically, so `.1` is
    /// free afterwards.
    private static func shiftGenerations(of log: URL) {
        for n in stride(from: generations, to: 1, by: -1) {
            let from = generation(n - 1, of: log)
            let to = generation(n, of: log)
            _ = rename(from.path, to.path)
        }
        // Single generation configured, or a stale `.1` left behind: make room for the new `.1`.
        unlink(generation(1, of: log).path)
    }
}
