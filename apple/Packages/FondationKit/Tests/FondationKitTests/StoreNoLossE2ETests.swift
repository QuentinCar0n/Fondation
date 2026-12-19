import Foundation
import Testing
@testable import FondationKit

/// No message lost, none shown twice: a thread is open in the store while another client sends
/// turns, and between turns the event stream is cut (a lost tunnel session, a network change) or
/// the daemon is killed and started again. At the end the store's transcript must be exactly the
/// daemon's: every message once, in order, with no hole and no duplicate ordinal.
///
/// Skipped unless FONDATION_TEST_FONDATIOND points at a fondationd binary. The daemon runs on a
/// free port with a throwaway data directory (kept across its restarts) and the built-in
/// deterministic `replay` provider; it never touches the user's daemon.
/// Optional FONDATION_TEST_NO_LOSS_TURNS (default 12).
@MainActor
@Suite(.serialized) struct StoreNoLossE2ETests {
    typealias Daemon = StoreReconnectE2ETests.Daemon
    let env = ProcessInfo.processInfo.environment

    func healthy(_ base: URL) async -> Bool {
        guard let (_, r) = try? await URLSession.shared.data(from: base.appendingPathComponent("api/health")) else { return false }
        return (r as? HTTPURLResponse)?.statusCode == 200
    }

    func waitFor(_ timeout: TimeInterval, _ cond: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if await cond() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// A command sent by another client: only the store's event stream can tell it about it.
    func dispatch(_ base: URL, _ command: [String: Any]) async throws {
        var r = URLRequest(url: base.appendingPathComponent("api/dispatch"))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["idempotency_key": "k_\(UUID().uuidString)", "command": command])
        let (_, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        #expect((200..<300).contains(code), "\(command["type"] ?? "?") answered \(code)")
    }

    /// The whole transcript (one page large enough for the test thread).
    func daemonPage(_ base: URL, _ tid: String) async -> TimelinePage? {
        var comps = URLComponents(url: base.appendingPathComponent("api/threads/\(tid)"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "limit", value: "500")]
        guard let (d, _) = try? await URLSession.shared.data(from: comps.url!) else { return nil }
        return try? JSONDecoder().decode(TimelinePage.self, from: d)
    }

    static func userTexts(_ page: TimelinePage?) -> [String] {
        (page?.items ?? []).filter { $0.kind.type == "user_message" }.compactMap { $0.kind.text }
    }

    /// The order and identity of what a transcript shows (ids, ordinals, user texts).
    static func signature(_ page: TimelinePage?) -> String {
        (page?.items ?? []).map { "\($0.ordinal) \($0.id) \($0.kind.type)" }.joined(separator: "\n")
    }

    @Test func noMessageLostOrDuplicatedAcrossCutsAndRestarts() async throws {
        guard let bin = env["FONDATION_TEST_FONDATIOND"] else { return }
        let turns = Int(env["FONDATION_TEST_NO_LOSS_TURNS"] ?? "12") ?? 12
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-noloss-\(UUID().uuidString)")
        let root = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let daemon = Daemon(binary: bin, dir: dir.appendingPathComponent("data"), port: StoreReconnectE2ETests.freePort())
        defer { daemon.kill(); try? FileManager.default.removeItem(at: dir) }
        try daemon.start()
        let base = URL(string: "http://127.0.0.1:\(daemon.port)")!
        #expect(await waitFor(20) { await healthy(base) }, "daemon never came up")

        let tid = "thr_noloss"
        try await dispatch(base, ["type": "create_project", "project_id": "prj_noloss", "name": "No loss", "root_path": root.path])
        try await dispatch(base, ["type": "create_thread", "thread_id": tid, "project_id": "prj_noloss", "title": "No loss",
                                  "provider_instance_id": "replay", "model_id": NSNull(), "runtime_mode": "auto",
                                  "interaction_mode": "default", "use_worktree": false, "base_branch": NSNull(),
                                  "parent_thread_id": NSNull(), "link_origin": NSNull(), "is_side_chat": false])

        let store = FondationStoreViewModel(baseURL: base)
        store.startSync()
        defer { store.stopSync() }
        #expect(await waitFor(15) { store.isConnected && store.isRealtimeStreaming }, "store never streamed")
        await store.loadThread(tid, includeDiff: false)

        var sent: [String] = []
        var cuts = 0, restarts = 0
        for i in 0..<turns {
            switch i % 4 {
            case 1:
                // A lost session: the stream drops and comes back on its own.
                store.cutStreamForTesting()
                cuts += 1
            case 3:
                // The daemon dies (crash, update) and launchd starts it again.
                daemon.kill()
                #expect(await waitFor(10) { !store.isRealtimeStreaming }, "turn \(i): a dead daemon still looks live")
                try daemon.start()
                #expect(await waitFor(20) { await healthy(base) }, "turn \(i): daemon did not come back")
                restarts += 1
            default:
                break
            }
            let text = "no-loss message \(i)"
            try await dispatch(base, ["type": "send_turn", "thread_id": tid, "run_id": "run_noloss_\(i)", "text": text,
                                      "attachments": [], "model_id": NSNull(), "provider_instance_id": NSNull(),
                                      "runtime_mode": NSNull(), "interaction_mode": NSNull(), "model_options": NSNull()])
            sent.append(text)
            // Next turn once this one is over on the daemon.
            let done = await waitFor(20) {
                guard let p = await daemonPage(base, tid) else { return false }
                let rs = p.thread.runState
                return Self.userTexts(p).contains(text) && ["completed", "idle"].contains(rs.kind)
                    && (rs.runId == nil || rs.runId == "run_noloss_\(i)")
            }
            #expect(done, "turn \(i) never finished on the daemon")
        }

        // The store converges to the daemon's transcript.
        let truth = await daemonPage(base, tid)
        #expect(truth?.hasEarlier == false, "the test thread must fit in one page")
        let converged = await waitFor(10) { Self.signature(store.currentPage) == Self.signature(truth) }
        let have = Self.signature(store.currentPage).split(separator: "\n").map(String.init)
        let want = Self.signature(truth).split(separator: "\n").map(String.init)
        #expect(converged, "store differs from daemon. missing: \(Set(want).subtracting(have).sorted()) extra: \(Set(have).subtracting(want).sorted())")

        let items = store.currentPage?.items ?? []
        // Every message exactly once, in the order sent.
        #expect(Self.userTexts(store.currentPage) == sent)
        // No duplicate row, no hole, no ordinal shown twice.
        #expect(Set(items.map(\.id)).count == items.count, "duplicate item ids")
        let ordinals = items.map(\.ordinal)
        #expect(ordinals == Array(ordinals.sorted()) && Set(ordinals).count == ordinals.count, "ordinals out of order or repeated")
        if let first = ordinals.first { #expect(ordinals == Array(first..<(first + UInt64(ordinals.count))), "hole in ordinals: \(ordinals)") }
        print("[no-loss] turns=\(turns) cuts=\(cuts) restarts=\(restarts) items=\(items.count) converged=\(converged)")
    }
}
