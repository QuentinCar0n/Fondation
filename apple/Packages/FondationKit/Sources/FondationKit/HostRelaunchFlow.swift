import Foundation
import Observation

/// State of the Mac as the daemon reports it (`GET /api/host/app`, crate fondation-remote,
/// host_app.rs).
public struct HostAppStatus: Decodable, Equatable, Sendable {
    public var appRunning: Bool
    public var keepReachable: Bool
    /// Older daemons do not send it: no relaunch route then.
    public var canRelaunch: Bool
    /// "launchd" (keep-reachable LaunchAgent) or "reexec" (the daemon starts itself again).
    public var daemonRestartVia: String?
    public var relaunch: HostRelaunchProgress?

    public init(appRunning: Bool, keepReachable: Bool = false, canRelaunch: Bool = true,
                daemonRestartVia: String? = nil, relaunch: HostRelaunchProgress? = nil) {
        self.appRunning = appRunning
        self.keepReachable = keepReachable
        self.canRelaunch = canRelaunch
        self.daemonRestartVia = daemonRestartVia
        self.relaunch = relaunch
    }

    enum CodingKeys: String, CodingKey {
        case appRunning = "app_running", keepReachable = "keep_reachable", canRelaunch = "can_relaunch"
        case daemonRestartVia = "daemon_restart_via", relaunch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appRunning = try c.decodeIfPresent(Bool.self, forKey: .appRunning) ?? false
        keepReachable = try c.decodeIfPresent(Bool.self, forKey: .keepReachable) ?? false
        canRelaunch = try c.decodeIfPresent(Bool.self, forKey: .canRelaunch) ?? false
        daemonRestartVia = try c.decodeIfPresent(String.self, forKey: .daemonRestartVia)
        relaunch = try c.decodeIfPresent(HostRelaunchProgress.self, forKey: .relaunch)
    }
}

/// The last relaunch the daemon ran (`relaunch` of `GET /api/host/app`).
public struct HostRelaunchProgress: Decodable, Equatable, Sendable {
    public var id: UInt64
    public var target: String
    /// quitting | force_killing | opening | waiting | restarting | done | failed
    public var stage: String
    public var forced: Bool
    public var message: String?

    public init(id: UInt64, target: String, stage: String, forced: Bool = false, message: String? = nil) {
        self.id = id
        self.target = target
        self.stage = stage
        self.forced = forced
        self.message = message
    }

    public var isFinished: Bool { stage == "done" || stage == "failed" }
}

/// HTTP to the daemon, injectable so tests never reach a real Mac.
public protocol HostRelaunchTransport: Sendable {
    /// Status code and body; throws when the daemon does not answer.
    func send(_ request: URLRequest) async throws -> (Int, Data)
}

public struct URLSessionHostRelaunchTransport: HostRelaunchTransport {
    public init() {}
    public func send(_ request: URLRequest) async throws -> (Int, Data) {
        let (data, resp) = try await DaemonClient.shared.data(for: request)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

/// "Relaunch Mac app" and "Restart Fondation service" from a phone, with live progress.
///
/// Sends `POST /api/host/relaunch` through the current connection (same guard and Noise
/// channel as every route: only paired devices get through), then polls `GET /api/host/app`:
/// - app: until the daemon reports the relaunch finished. When the app owned the daemon, the
///   daemon goes away with the app and comes back fresh (no relaunch on record): the app
///   running again then means done.
/// - daemon: until a fresh daemon answers (the old one keeps the relaunch on record until it
///   stops), then asks the caller to reconnect.
@MainActor
@Observable
public final class HostRelaunchFlow {
    public enum Target: String, Sendable { case app, daemon }

    public enum Step: Equatable, Sendable {
        case idle
        case requesting(Target)
        case quitting
        case forceKilling
        case opening
        case waitingForApp
        case restartingService
        /// The daemon went away (expected during a restart): waiting for it to answer again.
        case reconnecting(Target)
        case done(Target, forced: Bool)
        case failed(Target, String)
    }

    public private(set) var step: Step = .idle
    /// Last status read from the daemon.
    public private(set) var status: HostAppStatus?
    /// Seconds since the relaunch started.
    public private(set) var elapsed = 0

    private let transport: HostRelaunchTransport
    private let pollInterval: Duration
    private let timeout: Duration
    private var task: Task<Void, Never>?

    public init(transport: HostRelaunchTransport = URLSessionHostRelaunchTransport(),
                pollInterval: Duration = .milliseconds(750), timeout: Duration = .seconds(60)) {
        self.transport = transport
        self.pollInterval = pollInterval
        self.timeout = timeout
    }

    public var isRunning: Bool {
        switch step {
        case .idle, .done, .failed: false
        default: true
        }
    }

    /// The daemon answered and says the Mac app is closed.
    public var appNotRunning: Bool { status.map { !$0.appRunning } ?? false }

    #if DEBUG
    /// Design renders only: shows a given state without a daemon.
    public func showForDesign(step: Step, status: HostAppStatus?, elapsed: Int = 0) {
        self.step = step
        self.status = status
        self.elapsed = elapsed
    }
    #endif

    public func reset() {
        task?.cancel()
        task = nil
        step = .idle
        elapsed = 0
    }

    /// Reads the Mac state (no side effect). Nil status when the daemon does not answer.
    public func refresh(base: URL) async {
        status = await fetchStatus(base)
    }

    /// Starts a relaunch. `onReconnected` runs once the daemon answers again after it went
    /// away (daemon restart, or an app that owned its daemon), so the caller reconnects at once.
    public func start(_ target: Target, base: URL, onReconnected: @escaping @MainActor () -> Void = {}) {
        task?.cancel()
        task = Task { await self.run(target, base: base, onReconnected: onReconnected) }
    }

    /// Runs a relaunch to its end (tests await this one).
    public func run(_ target: Target, base: URL, onReconnected: @escaping @MainActor () -> Void = {}) async {
        step = .requesting(target)
        elapsed = 0
        var req = URLRequest(url: base.appendingPathComponent("api/host/relaunch"))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["target": target.rawValue])
        guard let (code, data) = try? await transport.send(req) else {
            step = .failed(target, "Can't reach the Mac. Check that it is awake and online.")
            return
        }
        guard code == 202 else {
            step = .failed(target, Self.refusalMessage(code: code, data: data))
            return
        }
        let id = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
            .flatMap { $0["id"] as? NSNumber }?.uint64Value
        step = target == .app ? .quitting : .restartingService
        await poll(target, id: id, base: base, onReconnected: onReconnected)
    }

    private func poll(_ target: Target, id: UInt64?, base: URL, onReconnected: @MainActor () -> Void) async {
        let clock = ContinuousClock()
        let start = clock.now
        var wentAway = false
        while !Task.isCancelled {
            try? await Task.sleep(for: pollInterval)
            if Task.isCancelled { return }
            elapsed = Int((clock.now - start).components.seconds)
            guard let s = await fetchStatus(base) else {
                wentAway = true
                step = .reconnecting(target)
                if clock.now - start >= timeout { break }
                continue
            }
            status = s
            let mine = s.relaunch.flatMap { r in id == nil || r.id == id ? r : nil }
            if let r = mine {
                switch r.stage {
                case "done":
                    step = .done(target, forced: r.forced)
                    if wentAway { onReconnected() }
                    return
                case "failed":
                    step = .failed(target, r.message ?? (target == .app ? "Fondation did not restart on the Mac." : "The service did not restart."))
                    return
                case "force_killing": step = .forceKilling
                case "opening": step = .opening
                case "waiting": step = .waitingForApp
                case "restarting": step = .restartingService
                default: step = target == .app ? .quitting : .restartingService
                }
            } else {
                // A fresh daemon (no relaunch of ours on record): the old one stopped.
                if target == .daemon || (wentAway && s.appRunning) {
                    step = .done(target, forced: false)
                    onReconnected()
                    return
                }
                if wentAway { step = .waitingForApp }
            }
            if clock.now - start >= timeout { break }
        }
        if Task.isCancelled { return }
        step = .failed(target, target == .app
            ? "Fondation did not come back on the Mac in time."
            : "The service did not come back in time. Check the Mac.")
    }

    private func fetchStatus(_ base: URL) async -> HostAppStatus? {
        var req = URLRequest(url: base.appendingPathComponent("api/host/app"))
        req.timeoutInterval = 6
        guard let (code, data) = try? await transport.send(req), code == 200 else { return nil }
        return try? JSONDecoder().decode(HostAppStatus.self, from: data)
    }

    static func refusalMessage(code: Int, data: Data) -> String {
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let m = obj?["message"] as? String, !m.isEmpty { return m }
        switch code {
        case 404, 405: return "This Mac's Fondation is too old to relaunch remotely. Update it first."
        case 401, 403: return "This device is not allowed to control the Mac."
        case 409: return "A relaunch is already under way."
        case 429: return "Fondation was relaunched a moment ago. Try again shortly."
        default:
            let text = String(decoding: data, as: UTF8.self)
            return text.isEmpty ? "The Mac refused the relaunch (\(code))." : text
        }
    }
}
