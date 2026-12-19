import XCTest
@testable import FondationKit

/// Client side of a daemon restart (pilot 2026-12-15, bug 4), measured against a throwaway
/// daemon on its own port and data directory. Opt-in, since it launches `fondationd`:
///
///     FONDATION_RESTART_E2E_BIN=<path/to/fondationd> swift test --filter DaemonRestartReconnectTests
///
/// Each trial stops the daemon with SIGTERM (what `launchctl kickstart -k` sends), waits like
/// launchd before starting it again, creates a thread on the new daemon before the app is back,
/// then measures how long after the daemon answers `/api/health` the store streams events again,
/// and checks the store resynced (the thread made while it was away is in its shell).
@MainActor
final class DaemonRestartReconnectTests: XCTestCase {
    private let port = 47812

    private func launch(_ bin: String, _ dir: URL) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["--data-dir", dir.path, "up", "--port", String(port)]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }

    private func healthy() async -> Bool {
        guard let (_, r) = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/api/health")!) else { return false }
        return (r as? HTTPURLResponse)?.statusCode == 200
    }

    private func waitUntil(_ seconds: Double, _ what: String, _ cond: () async -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await cond() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out: \(what)")
        throw CancellationError()
    }

    private func createProjectAndThread(_ projectId: String, _ threadId: String, root: String) async throws {
        func dispatch(_ command: [String: Any]) async throws {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/dispatch")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["idempotency_key": UUID().uuidString, "command": command])
            let (_, r) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((r as? HTTPURLResponse)?.statusCode, 200)
        }
        if projectId == "prj_reconnect" {
            try await dispatch(["type": "create_project", "project_id": projectId, "name": "Reconnect", "root_path": root])
        }
        try await dispatch(["type": "create_thread", "thread_id": threadId, "project_id": "prj_reconnect", "title": "Made while away",
                            "provider_instance_id": "replay", "model_id": NSNull(), "runtime_mode": "auto",
                            "interaction_mode": "default", "use_worktree": false, "base_branch": NSNull(),
                            "parent_thread_id": NSNull(), "link_origin": NSNull(), "is_side_chat": false])
    }

    func testStoreStreamsAgainRightAfterTheDaemonRestarts() async throws {
        guard let bin = ProcessInfo.processInfo.environment["FONDATION_RESTART_E2E_BIN"] else {
            throw XCTSkip("Set FONDATION_RESTART_E2E_BIN to a fondationd binary to run this measurement.")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-reconnect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("repo"), withIntermediateDirectories: true)
        var daemon = try launch(bin, dir)
        defer { daemon.terminate(); daemon.waitUntilExit() }
        try await waitUntil(20, "first daemon up") { await healthy() }
        try await createProjectAndThread("prj_reconnect", "thr_before", root: dir.appendingPathComponent("repo").path)

        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:\(port)")!)
        store.startSync()
        defer { store.stopSync() }
        try await waitUntil(15, "store streaming") { store.isRealtimeStreaming }

        var lags: [Double] = []
        for trial in 0..<5 {
            daemon.terminate()
            daemon.waitUntilExit()
            try await waitUntil(5, "store notices the drop") { !store.isRealtimeStreaming }
            // launchd starts the job again after its throttle; a kickstart is about this fast.
            try await Task.sleep(for: .milliseconds(200 + trial * 300))
            daemon = try launch(bin, dir)
            try await waitUntil(20, "daemon back") { await healthy() }
            let back = Date()
            let tid = "thr_away_\(trial)"
            try await createProjectAndThread("prj_existing", tid, root: "")
            try await waitUntil(10, "store streaming again") { store.isRealtimeStreaming }
            lags.append(Date().timeIntervalSince(back))
            try await waitUntil(5, "resynced shell has \(tid)") {
                store.shell?.activeThreads.contains { $0.id == tid } == true
            }
        }
        let report = lags.map { String(format: "%.0f ms", $0 * 1000) }.joined(separator: ", ")
        print("[restart-reconnect] store streaming again after the daemon was back: \(report)")
        XCTAssertLessThan(lags.max() ?? 99, 2.0, report)
    }
}
