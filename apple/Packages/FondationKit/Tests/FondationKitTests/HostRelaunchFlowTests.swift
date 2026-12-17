import Foundation
import XCTest
@testable import FondationKit

/// Scripted daemon: answers the relaunch POST once, then one status (or an outage) per poll.
private final class ScriptedDaemon: HostRelaunchTransport, @unchecked Sendable {
    enum Reply { case json(Int, Any), down }
    private let lock = NSLock()
    private var post: Reply
    private var statuses: [Reply]
    private(set) var posts: [[String: Any]] = []

    init(post: Reply, statuses: [Reply]) {
        self.post = post
        self.statuses = statuses
    }

    func send(_ request: URLRequest) async throws -> (Int, Data) {
        let reply: Reply = lock.withLock {
            if request.httpMethod == "POST" {
                if let body = request.httpBody, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    posts.append(obj)
                }
                return post
            }
            return statuses.count > 1 ? statuses.removeFirst() : (statuses.first ?? .down)
        }
        switch reply {
        case .down: throw URLError(.cannotConnectToHost)
        case .json(let code, let obj): return (code, try JSONSerialization.data(withJSONObject: obj))
        }
    }
}

private func status(app: Bool, relaunch: [String: Any]? = nil) -> ScriptedDaemon.Reply {
    var obj: [String: Any] = ["app_running": app, "keep_reachable": true, "can_relaunch": true, "daemon_restart_via": "launchd"]
    obj["relaunch"] = relaunch ?? NSNull()
    return .json(200, obj)
}

private func stage(_ id: Int, _ target: String, _ stage: String, forced: Bool = false, message: String? = nil) -> [String: Any] {
    var r: [String: Any] = ["id": id, "target": target, "stage": stage, "forced": forced]
    if let message { r["message"] = message }
    return r
}

@MainActor
final class HostRelaunchFlowTests: XCTestCase {
    private let base = URL(string: "http://127.0.0.1:1")!

    private func flow(_ daemon: ScriptedDaemon) -> HostRelaunchFlow {
        HostRelaunchFlow(transport: daemon, pollInterval: .milliseconds(1), timeout: .seconds(2))
    }

    func testDecodesStatusAndToleratesOlderDaemons() throws {
        let full = #"{"app_running":false,"keep_reachable":true,"can_relaunch":true,"daemon_restart_via":"reexec","relaunch":{"id":3,"target":"app","stage":"force_killing","forced":true,"started_at_ms":1}}"#
        let s = try JSONDecoder().decode(HostAppStatus.self, from: Data(full.utf8))
        XCTAssertFalse(s.appRunning)
        XCTAssertEqual(s.daemonRestartVia, "reexec")
        XCTAssertEqual(s.relaunch, HostRelaunchProgress(id: 3, target: "app", stage: "force_killing", forced: true))
        // A daemon from before the relaunch route: no can_relaunch, no relaunch.
        let old = try JSONDecoder().decode(HostAppStatus.self, from: Data(#"{"app_running":true,"keep_reachable":false}"#.utf8))
        XCTAssertFalse(old.canRelaunch)
        XCTAssertNil(old.relaunch)
    }

    func testAppRelaunchFollowsTheStagesToDone() async {
        let daemon = ScriptedDaemon(post: .json(202, ["accepted": true, "id": 7, "target": "app"]), statuses: [
            status(app: true, relaunch: stage(7, "app", "quitting")),
            status(app: false, relaunch: stage(7, "app", "force_killing", forced: true)),
            status(app: false, relaunch: stage(7, "app", "opening", forced: true)),
            status(app: true, relaunch: stage(7, "app", "done", forced: true)),
        ])
        let f = flow(daemon)
        var reconnected = 0
        await f.run(.app, base: base) { reconnected += 1 }
        XCTAssertEqual(f.step, .done(.app, forced: true))
        XCTAssertEqual(daemon.posts.first?["target"] as? String, "app")
        XCTAssertEqual(reconnected, 0, "the daemon never went away")
        XCTAssertFalse(f.isRunning)
    }

    func testAppThatOwnedTheDaemonComesBackWithAFreshDaemon() async {
        // The app stops its own daemon when it quits: outage, then a fresh daemon with no
        // relaunch on record and the app running.
        let daemon = ScriptedDaemon(post: .json(202, ["accepted": true, "id": 1, "target": "app"]), statuses: [
            status(app: true, relaunch: stage(1, "app", "quitting")),
            .down, .down,
            status(app: true),
        ])
        let f = flow(daemon)
        var reconnected = 0
        await f.run(.app, base: base) { reconnected += 1 }
        XCTAssertEqual(f.step, .done(.app, forced: false))
        XCTAssertEqual(reconnected, 1)
    }

    func testFailedRelaunchShowsTheDaemonMessage() async {
        let daemon = ScriptedDaemon(post: .json(202, ["accepted": true, "id": 2, "target": "app"]), statuses: [
            status(app: false, relaunch: stage(2, "app", "failed", message: "Fondation did not open on the Mac.")),
        ])
        let f = flow(daemon)
        await f.run(.app, base: base)
        XCTAssertEqual(f.step, .failed(.app, "Fondation did not open on the Mac."))
    }

    func testDaemonRestartWaitsForAFreshDaemonThenReconnects() async {
        let daemon = ScriptedDaemon(post: .json(202, ["accepted": true, "id": 4, "target": "daemon", "restart_via": "launchd"]), statuses: [
            status(app: true, relaunch: stage(4, "daemon", "restarting")),
            .down, .down, .down,
            status(app: true),
        ])
        let f = flow(daemon)
        var reconnected = 0
        await f.run(.daemon, base: base) { reconnected += 1 }
        XCTAssertEqual(f.step, .done(.daemon, forced: false))
        XCTAssertEqual(reconnected, 1)
    }

    func testRefusalsAreReadable() async {
        let busy = ScriptedDaemon(post: .json(429, ["error": "cooldown", "message": "Fondation was relaunched a moment ago. Try again shortly.", "retry_after_s": 12]), statuses: [])
        let f = flow(busy)
        await f.run(.daemon, base: base)
        XCTAssertEqual(f.step, .failed(.daemon, "Fondation was relaunched a moment ago. Try again shortly."))

        let old = ScriptedDaemon(post: .json(404, [:]), statuses: [])
        let g = flow(old)
        await g.run(.app, base: base)
        XCTAssertEqual(g.step, .failed(.app, "This Mac's Fondation is too old to relaunch remotely. Update it first."))

        let unreachable = ScriptedDaemon(post: .down, statuses: [])
        let h = flow(unreachable)
        await h.run(.app, base: base)
        XCTAssertEqual(h.step, .failed(.app, "Can't reach the Mac. Check that it is awake and online."))
    }

    func testGivesUpWhenTheDaemonNeverComesBack() async {
        let daemon = ScriptedDaemon(post: .json(202, ["accepted": true, "id": 5, "target": "daemon"]), statuses: [.down])
        let f = HostRelaunchFlow(transport: daemon, pollInterval: .milliseconds(5), timeout: .milliseconds(60))
        await f.run(.daemon, base: base)
        XCTAssertEqual(f.step, .failed(.daemon, "The service did not come back in time. Check the Mac."))
    }

    func testRefreshReportsAClosedApp() async {
        let f = flow(ScriptedDaemon(post: .down, statuses: [status(app: false)]))
        await f.refresh(base: base)
        XCTAssertTrue(f.appNotRunning)
        let g = flow(ScriptedDaemon(post: .down, statuses: [.down]))
        await g.refresh(base: base)
        XCTAssertNil(g.status)
        XCTAssertFalse(g.appNotRunning, "unknown is not 'not running'")
    }
}
