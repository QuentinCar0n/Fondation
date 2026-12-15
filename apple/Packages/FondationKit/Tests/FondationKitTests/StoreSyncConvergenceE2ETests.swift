import Foundation
import Testing
@testable import FondationKit

/// Two stores (the Mac app and the phone) on one real daemon: every change made through one
/// store must reach the other through the event stream within about a second, and both must
/// show the same projects and threads (titles, pin, manual order, settled, archived, snoozed)
/// as the daemon itself. Also checks a store that was offline (phone in the background) during
/// changes. Skipped unless FONDATION_TEST_FONDATIOND points at a fondationd binary; the daemon
/// runs on a free port with a throwaway data directory.
@MainActor
@Suite(.serialized) struct StoreSyncConvergenceE2ETests {
    typealias Daemon = StoreReconnectE2ETests.Daemon
    let env = ProcessInfo.processInfo.environment
    static let limit: TimeInterval = 1.5

    /// What both clients render from: everything that changes a list row or its place.
    static func fingerprint(shell: ShellSnapshot?, settled: [ThreadSummary], archived: Set<String>) -> String {
        guard let shell else { return "nil" }
        var out = shell.projects.map { "P \($0.id) \($0.name)" }.sorted()
        out += shell.activeThreads.map {
            "T \($0.id) \($0.title) p=\($0.projectId) pin=\($0.pinned == true) po=\($0.pinOrder.map(String.init) ?? "-") ao=\($0.activeOrder.map(String.init) ?? "-") snz=\($0.snoozedUntilMs != nil)"
        }.sorted()
        out.append("settledCount \(shell.settledCount)")
        out += settled.map { "S \($0.id) \($0.title)" }.sorted()
        out += archived.sorted().map { "A \($0)" }
        // Display order of each section, as both apps compute it.
        let visible = shell.activeThreads.filter { $0.isSideChat != true && !archived.contains($0.id) }
        out.append("pinned " + ThreadListOrder.pinned(visible.filter { $0.pinned == true }).map(\.id).joined(separator: ","))
        out.append("active " + ThreadListOrder.active(visible.filter { $0.pinned != true }).map(\.id).joined(separator: ","))
        out.append("projects " + ThreadListOrder.projectsByActivity(shell, settled: settled).map(\.id).joined(separator: ","))
        return out.joined(separator: "\n")
    }

    static func fingerprint(_ s: FondationStoreViewModel) -> String {
        fingerprint(shell: s.shell, settled: s.settledThreads, archived: s.archivedThreadIds)
    }

    /// The daemon's own answer, read the way a fresh client would.
    func truth(_ base: URL) async throws -> String {
        let (d, _) = try await URLSession.shared.data(from: base.appendingPathComponent("api/shell"))
        let shell = try JSONDecoder().decode(ShellSnapshot.self, from: d)
        let (sd, _) = try await URLSession.shared.data(from: base.appendingPathComponent("api/shell/archived"))
        let settled = try JSONDecoder().decode([ThreadSummary].self, from: sd)
        let (ad, _) = try await URLSession.shared.data(from: base.appendingPathComponent("api/threads/archived"))
        let ids = ((try JSONSerialization.jsonObject(with: ad) as? [String: Any])?["thread_ids"] as? [String]) ?? []
        return Self.fingerprint(shell: shell, settled: settled, archived: Set(ids))
    }

    /// Waits until `store` shows what the daemon has; returns the seconds it took, nil on timeout.
    func converge(_ store: FondationStoreViewModel, _ base: URL, _ timeout: TimeInterval = limit) async throws -> TimeInterval? {
        let want = try await truth(base)
        let t0 = Date()
        while Date().timeIntervalSince(t0) < timeout {
            if Self.fingerprint(store) == want { return Date().timeIntervalSince(t0) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    func diff(_ store: FondationStoreViewModel, _ base: URL) async -> String {
        let want = (try? await truth(base)) ?? ""
        let have = Self.fingerprint(store)
        let a = Set(want.split(separator: "\n")), b = Set(have.split(separator: "\n"))
        return "missing: \(a.subtracting(b).sorted()) extra: \(b.subtracting(a).sorted())"
    }

    func post(_ base: URL, _ path: String, _ body: [String: Any]) async throws {
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        #expect((200..<300).contains(code), "\(path) answered \(code)")
    }

    @Test func everyChangeReachesTheOtherClient() async throws {
        guard let bin = env["FONDATION_TEST_FONDATIOND"] else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-sync-e2e-\(UUID().uuidString)")
        let root = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let daemon = Daemon(binary: bin, dir: dir, port: StoreReconnectE2ETests.freePort())
        defer { daemon.kill(); try? FileManager.default.removeItem(at: dir) }
        try daemon.start()
        let base = URL(string: "http://127.0.0.1:\(daemon.port)")!
        let mac = FondationStoreViewModel(baseURL: base)
        let phone = FondationStoreViewModel(baseURL: base)
        mac.startSync(); phone.startSync()
        defer { mac.stopSync(); phone.stopSync() }
        for s in [mac, phone] {
            let t0 = Date()
            while !(s.isConnected && s.isRealtimeStreaming), Date().timeIntervalSince(t0) < 15 {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(s.isRealtimeStreaming, "never connected: \(s.lastError ?? "-")")
            // Both apps show the Settled shelf and know the archived ids.
            await s.refreshSettledThreads()
            await s.refreshArchivedThreadIds()
        }

        var times: [String: Int] = [:]
        // `by` makes the change; the other store must follow through its event stream only.
        func step(_ name: String, by actor: FondationStoreViewModel, _ change: () async throws -> Void) async throws {
            try await change()
            let other = actor === mac ? phone : mac
            for (label, s) in [("actor", actor), ("other", other)] {
                let t = try await converge(s, base)
                if t == nil {
                    let d = await diff(s, base)
                    Issue.record("\(name): \(label) did not converge: \(d)")
                }
                if label == "other" { times[name] = t.map { Int($0 * 1000) } ?? -1 }
            }
        }

        try await step("create project", by: mac) { await mac.createProject(name: "Alpha", rootPath: root.path) }
        let pid = try #require(mac.shell?.projects.first { $0.name == "Alpha" }?.id)
        try await step("create project 2", by: phone) { await phone.createProject(name: "Beta", rootPath: root.path) }
        let pid2 = try #require(phone.shell?.projects.first { $0.name == "Beta" }?.id)
        try await step("rename project", by: phone) { await phone.updateProject(pid, name: "Alpha renamed") }

        var tids: [String] = []
        for i in 0..<4 {
            let by = i % 2 == 0 ? mac : phone
            try await step("create thread \(i)", by: by) {
                tids.append(await by.createThread(projectId: pid, title: "Thread \(i)", provider: "replay"))
            }
        }
        try await step("rename thread", by: mac) { await mac.updateThread(threadId: tids[0], title: "First, renamed") }
        try await step("pin", by: phone) {
            await phone.updateThread(threadId: tids[1], pinned: true)
            await phone.updateThread(threadId: tids[2], pinned: true)
        }
        try await step("reorder pinned", by: mac) { _ = await mac.reorderThreads(section: "pinned", threadIds: [tids[2], tids[1]]) }
        try await step("reorder active", by: phone) { _ = await phone.reorderThreads(section: "active", threadIds: [tids[3], tids[0]]) }
        try await step("unpin", by: mac) { await mac.updateThread(threadId: tids[2], pinned: false) }
        try await step("settle", by: phone) { await phone.settleThread(tids[0]) }
        try await step("unsettle", by: mac) { await mac.settleThread(tids[0], settled: false) }
        try await step("settle again", by: mac) { await mac.settleThread(tids[3]) }
        try await step("snooze", by: phone) { await phone.snoozeThread(tids[1], until: Date().addingTimeInterval(3600)) }
        try await step("wake", by: mac) { await mac.snoozeThread(tids[1], until: nil) }
        try await step("archive", by: mac) { _ = await mac.archiveThreads([tids[2]]) }
        try await step("unarchive", by: phone) { _ = await phone.archiveThreads([tids[2]], archived: false) }
        try await step("archive settled", by: phone) { _ = await phone.archiveSettledThreads() }
        try await step("move thread", by: mac) {
            try await post(base, "api/shell/threads/\(tids[1])/move", ["project_id": pid2])
            await mac.refreshShell()
        }
        try await step("delete thread", by: phone) { await phone.deleteThread(tids[2]) }

        // The phone goes to the background: no stream while the Mac changes things.
        phone.stopSync()
        await mac.updateThread(threadId: tids[1], title: "Renamed while the phone slept")
        await mac.settleThread(tids[1])
        let t4 = await mac.createThread(projectId: pid2, title: "Created while the phone slept", provider: "replay")
        await mac.updateThread(threadId: t4, pinned: true)
        _ = await mac.deleteProject(pid)
        let t0 = Date()
        phone.startSync()
        let back = try await converge(phone, base, 5)
        if back == nil {
            let d = await diff(phone, base)
            Issue.record("phone after background: \(d)")
        }
        times["after background"] = back == nil ? -1 : Int(Date().timeIntervalSince(t0) * 1000)
        // And the stream works again afterwards.
        try await step("delete project", by: phone) { _ = await phone.deleteProject(pid2) }

        print("store sync convergence (ms): \(times.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
    }
}
