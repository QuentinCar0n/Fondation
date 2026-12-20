import Darwin
import Foundation
import OSLog

/// Registers the daemon the app spawned (`DaemonSupervisor.spawnDaemon`, "Keep reachable" off)
/// with Fondation Computer Helper, which serves the iMessage requests (`imessage_*`) to the
/// app's own child only when the app registered it (final-fix-2 I1, maintainer ruling).
///
/// One request per attempt on the helper's socket (`<data dir>/computer.sock`), one JSON line:
/// `{"id":…,"tool":"app_register_child","args":{"pid":N}}`. No token: the helper authenticates
/// this request by the app's code signature (audit token of the connection: team M968YV4J8W,
/// `com.ultra.fondation.mac`, the bundle's main executable), reads the child's pid version
/// itself and checks that the child is this app process's own `Contents/Helpers/fondationd`.
/// `computer.token` is the daemon's (rewritten at each daemon start) and is not used here.
///
/// The helper keeps registrations in memory only and may start after the daemon, or restart:
/// the app tries again every `retryDelay` (backing off to `refreshInterval`) while the helper is
/// unreachable, and registers again every `refreshInterval` once it answered, until the child
/// exits. Registering again is idempotent (the helper replaces the app's entry). Fails closed:
/// without a registration the helper refuses the child's `imessage_*` requests.
enum DaemonHelperRegistration {
    static let tool = "app_register_child"
    static let retryDelay: Duration = .seconds(1)
    static let refreshInterval: Duration = .seconds(15)
    /// Socket send and receive timeout of one attempt.
    static let ioTimeoutSeconds = 3

    enum Outcome: Equatable, Sendable {
        case registered
        /// The helper answered with a refusal (a fixed word: `app_only`, `app_child`, ...).
        case refused(String)
        /// No helper on the socket, or no usable reply.
        case unreachable
    }

    private static let log = Logger(subsystem: "com.ultra.fondation.mac", category: "bots")
    @MainActor private static var task: Task<Void, Never>?

    /// The spawned child. `Process.isRunning` turns false when Foundation reaps the child, and a
    /// pid cannot be reused before its parent reaps it, so while `isRunning` is true the pid still
    /// names this child (a pid number alone could name a later process after the child exited).
    private final class Child: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
        var isRunning: Bool { process.isRunning }
    }

    /// Starts registering the spawned `process`, replacing the registration loop of a previous child.
    @MainActor static func start(process: Process, dataDir: URL) {
        task?.cancel()
        let child = Child(process)
        let childPid = process.processIdentifier
        let socketPath = dataDir.appendingPathComponent("computer.sock").path
        task = Task.detached(priority: .utility) {
            await keepRegistered(child: child, childPid: childPid, socketPath: socketPath)
        }
    }

    private static func keepRegistered(child: Child, childPid: pid_t, socketPath: String) async {
        var delay = retryDelay
        var last: Outcome?
        while !Task.isCancelled, child.isRunning {
            let outcome = await attempt(childPid: childPid, socketPath: socketPath, stillOurs: { child.isRunning })
            if outcome != last {
                switch outcome {
                // Notice, not info: `log show` keeps notice messages by default (p3.md step 13).
                case .registered: log.notice("daemon_helper_registered")
                case .refused(let reason): log.error("daemon_helper_registration_refused reason=\(reason, privacy: .public)")
                case .unreachable: log.notice("daemon_helper_unreachable")
                }
                last = outcome
            }
            switch outcome {
            case .registered, .refused:
                delay = retryDelay
                try? await Task.sleep(for: refreshInterval)
            case .unreachable:
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, refreshInterval)
            }
        }
    }

    /// One attempt, off the Swift concurrency pool (blocking socket calls). `stillOurs` is checked
    /// again right before sending, so a child that exited meanwhile is never registered.
    static func attempt(
        childPid: pid_t, socketPath: String, stillOurs: @escaping @Sendable () -> Bool = { true }
    ) async -> Outcome {
        await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
            DispatchQueue.global(qos: .utility).async {
                guard stillOurs() else { return cont.resume(returning: .unreachable) }
                cont.resume(returning: exchange(childPid: childPid, socketPath: socketPath))
            }
        }
    }

    static func requestLine(childPid: pid_t) -> String {
        #"{"id":"app-register-\#(childPid)","tool":"\#(tool)","args":{"pid":\#(childPid)}}"# + "\n"
    }

    /// The reply line: `{"ok":true,...}` or `{"ok":false,"error":{"code":…,"message":…}}`.
    static func outcome(ofReply line: String) -> Outcome {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let ok = object["ok"] as? Bool else { return .unreachable }
        if ok { return .registered }
        let message = (object["error"] as? [String: Any])?["message"] as? String ?? ""
        // Fixed words only: anything else is not logged as is.
        let word = message.utf8.count <= 32 && message.allSatisfy({ $0.isLetter || $0 == "_" }) ? message : "other"
        return .refused(word)
    }

    private static func exchange(childPid: pid_t, socketPath: String) -> Outcome {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < capacity else { return .unreachable }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unreachable }
        defer { close(fd) }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: ioTimeoutSeconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return .unreachable }

        let request = Array(requestLine(childPid: childPid).utf8)
        var sent = 0
        while sent < request.count {
            let n = request[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { return .unreachable }
            sent += n
        }
        var reply: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 1024)
        while !reply.contains(UInt8(ascii: "\n")), reply.count < 64 * 1024 {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { break }
            reply += chunk[0..<n]
        }
        guard let end = reply.firstIndex(of: UInt8(ascii: "\n")),
              let line = String(bytes: reply[..<end], encoding: .utf8) else { return .unreachable }
        return outcome(ofReply: line)
    }
}
