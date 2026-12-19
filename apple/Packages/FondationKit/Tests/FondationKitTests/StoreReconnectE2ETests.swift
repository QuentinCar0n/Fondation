import Foundation
import Testing
@testable import FondationKit

/// The store against a real daemon that is killed and restarted: the event stream must come
/// back on its own, quickly, and show the events that happened while it was down.
/// Skipped unless FONDATION_TEST_FONDATIOND points at a fondationd binary. The daemon runs on
/// a free port with a throwaway data directory; it never touches the user's daemon.
/// Optional FONDATION_TEST_RESTARTS (default 3).
@MainActor
@Suite(.serialized) struct StoreReconnectE2ETests {
    let env = ProcessInfo.processInfo.environment

    final class Daemon {
        let binary: String, dir: URL, port: Int
        var proc: Process?
        init(binary: String, dir: URL, port: Int) { self.binary = binary; self.dir = dir; self.port = port }
        func start() throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: binary)
            p.arguments = ["--data-dir", dir.path, "up", "--port", String(port)]
            var e = ProcessInfo.processInfo.environment
            e["FONDATION_DIRECT_DISABLED"] = "1"
            // No Computer Helper: its socket client would rewrite the real computer.token and
            // cut the user's daemon off its helper.
            e["FONDATION_COMPUTER_HELPER"] = "none"
            p.environment = e
            let log = dir.appendingPathComponent("daemon.log")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
            let h = try FileHandle(forWritingTo: log)
            h.seekToEndOfFile()
            p.standardOutput = h
            p.standardError = h
            try p.run()
            proc = p
        }
        func kill() {
            guard let p = proc else { return }
            Darwin.kill(p.processIdentifier, SIGKILL)
            p.waitUntilExit()
            proc = nil
        }
    }

    static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        a.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return Int(UInt16(bigEndian: a.sin_port))
    }

    /// Polls `cond` every 50 ms; returns the seconds it took, nil on timeout.
    func waitFor(_ timeout: TimeInterval, _ cond: () -> Bool) async -> TimeInterval? {
        let t0 = Date()
        while Date().timeIntervalSince(t0) < timeout {
            if cond() { return Date().timeIntervalSince(t0) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    func createProject(_ base: URL, name: String) async throws {
        // Sent by another client, so only the store's event stream can tell it about it.
        var r = URLRequest(url: base.appendingPathComponent("api/dispatch"))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": ["type": "create_project", "project_id": "prj_\(UUID().uuidString.prefix(8).lowercased())",
                        "name": name, "root_path": FileManager.default.temporaryDirectory.path],
        ])
        _ = try await URLSession.shared.data(for: r)
    }

    @Test func eventStreamComesBackAfterTheDaemonRestarts() async throws {
        guard let bin = env["FONDATION_TEST_FONDATIOND"] else { return }
        let restarts = Int(env["FONDATION_TEST_RESTARTS"] ?? "3") ?? 3
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-store-e2e-\(UUID().uuidString)")
        let daemon = Daemon(binary: bin, dir: dir, port: Self.freePort())
        defer { daemon.kill(); try? FileManager.default.removeItem(at: dir) }
        try daemon.start()
        let base = URL(string: "http://127.0.0.1:\(daemon.port)")!
        let store = FondationStoreViewModel(baseURL: base)
        store.startSync()
        defer { store.stopSync() }
        let first = await waitFor(15) { store.isConnected && store.isRealtimeStreaming }
        #expect(first != nil, "never connected: connected=\(store.isConnected) streaming=\(store.isRealtimeStreaming) error=\(store.lastError ?? "-")")

        var times: [TimeInterval] = []
        for i in 0..<restarts {
            daemon.kill()
            let noticed = await waitFor(10) { !store.isRealtimeStreaming }
            #expect(noticed != nil, "a dead daemon still looks live")
            try? await Task.sleep(for: .seconds(1)) // down for a while: the backoff grows
            try daemon.start()
            let t0 = Date()
            let back = await waitFor(15) { store.isConnected && store.isRealtimeStreaming && !store.shellIsStale }
            #expect(back != nil, "restart \(i): no reconnect")
            times.append(Date().timeIntervalSince(t0))
            // An event after the reconnect reaches the store through the new stream.
            let name = "after-restart-\(i)"
            try await createProject(base, name: name)
            let seen = await waitFor(5) { store.shell?.projects.contains { $0.name == name } == true }
            #expect(seen != nil, "restart \(i): event lost after reconnect")
        }
        let ms = times.map { Int($0 * 1000) }
        print("store reconnect after daemon restart (ms): \(ms), max \(ms.max() ?? 0)")
        #expect((times.max() ?? 0) < 3.5, "reconnect too slow: \(ms)")
    }

    /// What the phone does on return from the background and when the tunnel loses its
    /// session: the store must read a fresh shell and confirm its stream quickly, and a cut
    /// stream that comes right back must never show the state as stale ("Reconnecting").
    @Test func kickAndStreamLossStayFastAndQuiet() async throws {
        guard let bin = env["FONDATION_TEST_FONDATIOND"] else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-store-kick-\(UUID().uuidString)")
        let daemon = Daemon(binary: bin, dir: dir, port: Self.freePort())
        defer { daemon.kill(); try? FileManager.default.removeItem(at: dir) }
        try daemon.start()
        let base = URL(string: "http://127.0.0.1:\(daemon.port)")!
        let store = FondationStoreViewModel(baseURL: base)
        let t0 = Date()
        store.startSync()
        defer { store.stopSync() }
        let first = await waitFor(15) { store.isConnected && store.isRealtimeStreaming }
        #expect(first != nil)
        print("store first shell and stream (ms): \(Int(Date().timeIntervalSince(t0) * 1000))")

        // Back from the background: a project created meanwhile must show up fast.
        var kicks: [Int] = []
        for i in 0..<5 {
            let name = "while-away-\(i)"
            store.stopSync()
            try await createProject(base, name: name)
            store.startSync()
            let k0 = Date()
            let seen = await waitFor(5) { store.shell?.projects.contains { $0.name == name } == true && store.isRealtimeStreaming }
            #expect(seen != nil, "kick \(i): stale shell")
            kicks.append(Int(Date().timeIntervalSince(k0) * 1000))
        }
        print("store fresh shell after restart of sync (ms): \(kicks)")
        #expect((kicks.max() ?? 0) < 300, "fresh shell too slow: \(kicks)")

        // The stream is cut (a lost tunnel session): no stale flash, back quickly.
        var cuts: [Int] = []
        for i in 0..<5 {
            var sawStale = false
            store.cutStreamForTesting()
            // Watch for the whole grace period: the state must never turn stale.
            _ = await waitFor(Double(FondationStoreViewModel.staleGraceSeconds) + 0.5) {
                if store.shellIsStale { sawStale = true }
                return false
            }
            #expect(!sawStale, "cut \(i): a stream that came back showed the state as stale")
            #expect(store.isRealtimeStreaming && store.isConnected)
            if let ms = store.lastReconnectMs { cuts.append(ms) }
            // An event after the cut reaches the store through the new stream.
            let name = "after-cut-\(i)"
            try await createProject(base, name: name)
            let seen = await waitFor(3) { store.shell?.projects.contains { $0.name == name } == true }
            #expect(seen != nil, "cut \(i): event lost")
        }
        print("store stream back after a cut (ms): \(cuts)")
        #expect((cuts.max() ?? 0) < 300, "stream reconnect too slow: \(cuts)")
    }
}
