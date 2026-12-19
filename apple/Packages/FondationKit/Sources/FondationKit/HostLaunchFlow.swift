import Foundation
import Observation

/// "Start Fondation on <Mac>" from another device, with live progress.
///
/// The Mac keeps a daemon reachable when the app is closed ("Keep reachable when Fondation is
/// closed": a LaunchAgent with KeepAlive). This flow (1) reaches that daemon through the
/// end-to-end tunnel, (2) asks it to open Fondation.app (`POST /api/host/app/open`), then
/// (3) polls `GET /api/host/app` until the app runs. Only approved devices get through the
/// Noise channel, so only they can start it.
@MainActor
@Observable
public final class HostLaunchFlow {
    public enum Step: Equatable, Sendable {
        case idle
        case reaching
        case opening
        case waitingForApp
        case done
        /// The Mac does not answer: asleep, off, or not kept reachable.
        case unreachable
        case failed(String)
    }

    public private(set) var step: Step = .idle
    /// Elapsed seconds of the current step, for the progress label.
    public private(set) var elapsed = 0
    /// Last known state of the Mac app, when the daemon answered.
    public private(set) var appRunning: Bool?
    public private(set) var keepReachable: Bool?

    private var task: Task<Void, Never>?

    public init() {}

    public var isRunning: Bool {
        switch step { case .reaching, .opening, .waitingForApp: true; default: false }
    }

    public func cancel() {
        task?.cancel()
        task = nil
        step = .idle
    }

    /// Reads the Mac app state through an open tunnel (no side effect).
    public func refresh(host: AccountHostRecord) async {
        guard let base = AccountStore.shared.tunnelBaseURL(hostID: host.id),
              AccountStore.shared.tunnelPhases[host.id] == .online,
              let s = await Self.status(base) else { return }
        appRunning = s.app
        keepReachable = s.keep
    }

    public func start(host: AccountHostRecord) {
        task?.cancel()
        task = Task { await self.run(host) }
    }

    private func run(_ host: AccountHostRecord) async {
        let account = AccountStore.shared
        step = .reaching
        elapsed = 0
        guard let base = try? account.openTunnel(to: host) else {
            step = .failed("This machine's certificate does not verify.")
            return
        }
        // 1. Reach the daemon (the tunnel retries on its own; give it 25 s).
        var online = false
        for i in 0..<50 where !Task.isCancelled {
            if account.tunnelPhases[host.id] == .online { online = true; break }
            if i % 10 == 9 { _ = try? account.openTunnel(to: host) }
            try? await Task.sleep(for: .milliseconds(500))
            elapsed = (i + 1) / 2
        }
        guard !Task.isCancelled else { return }
        guard online else { step = .unreachable; return }
        guard let s = await Self.status(base) else {
            step = .failed("This Mac's Fondation is too old to be started remotely.")
            return
        }
        keepReachable = s.keep
        if s.app { appRunning = true; step = .done; return }
        // 2. Open the app.
        step = .opening
        elapsed = 0
        var req = URLRequest(url: base.appendingPathComponent("api/host/app/open"))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req) else {
            step = .failed("The Mac did not answer.")
            return
        }
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            step = .failed(String(decoding: data, as: UTF8.self).isEmpty ? "Could not open Fondation." : String(decoding: data, as: UTF8.self))
            return
        }
        // 3. Wait for the app to run.
        step = .waitingForApp
        for i in 0..<40 where !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(750))
            elapsed = Int(Double(i + 1) * 0.75)
            if let s = await Self.status(base), s.app {
                appRunning = true
                step = .done
                return
            }
        }
        if !Task.isCancelled { step = .failed("Fondation did not open on the Mac.") }
    }

    private static func status(_ base: URL) async -> (app: Bool, keep: Bool)? {
        var req = URLRequest(url: base.appendingPathComponent("api/host/app"))
        req.timeoutInterval = 8
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (obj["app_running"] as? Bool ?? false, obj["keep_reachable"] as? Bool ?? false)
    }
}
