import Foundation
import Testing
@testable import FondationKit

/// iOS navigates by pushed routes and sets `draftRequested`: switching environment (the cached
/// shell of the new daemon is shown first) must not select that cache's latest thread, which
/// turned the "New chat" screen, or the chat on screen, into another chat.
@MainActor
@Suite struct DraftSelectionTests {
    private static let shellJSON = """
    {"environment":{"environment_id":"env_test","name":"Mac","hostname":"Mac","os":"macos","arch":"aarch64","always_on":false,
    "protocol_version":2,"daemon_version":"0.1.0","idle_rss_kb":1,"routes":[],"tailscale_ip":null,"quic_port":1,"capabilities":[]},
    "projects":[{"id":"prj_a","name":"A","monogram":"A","root_path":"/tmp/a","default_branch":"main","default_runtime_mode":"auto",
    "default_provider_instance_id":"replay","default_model_id":null,"setup_script":null,"auto_pull":false,"updated_at_ms":1}],
    "active_threads":[{"id":"thr_cached","project_id":"prj_a","parent_thread_id":null,"link_origin":null,"title":"Cached",
    "branch":"main","worktree_path":null,"provider_instance_id":"replay","model_id":null,"provider_session_id":null,
    "runtime_mode":"full_access","interaction_mode":"default","run_state":{"kind":"idle"},"settled_at_ms":null,
    "snoozed_until_ms":null,"pinned":false,"group_name":null,"is_side_chat":false,"queued_turns":0,"last_seq":1,
    "pending_approvals":0,"diff_added":0,"diff_removed":0,"updated_at_ms":1}],"settled_count":0,"cursor_seq":1}
    """

    /// Writes the cache file the store reads for `url` (same layout as `writeShellCache`).
    private func seedCache(for url: URL) throws {
        let snapshot = try JSONDecoder().decode(ShellSnapshot.self, from: Data(Self.shellJSON.utf8))
        struct Entry: Encodable { let baseURL: String; let snapshot: ShellSnapshot }
        let data = try JSONEncoder().encode(Entry(baseURL: url.absoluteString, snapshot: snapshot))
        try data.write(to: FondationStoreViewModel.shellCacheURL(for: url), options: .atomic)
    }

    @Test func environmentSwitchKeepsTheDraftWhenRequested() throws {
        let other = URL(string: "http://127.0.0.1:2/draft-test-\(UUID().uuidString.prefix(6))")!
        try seedCache(for: other)
        defer { try? FileManager.default.removeItem(at: FondationStoreViewModel.shellCacheURL(for: other)) }
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.draftRequested = true
        store.selectedThreadId = nil
        store.reconnect(to: other)
        store.stopSync()
        #expect(store.shell?.activeThreads.first?.id == "thr_cached")
        #expect(store.selectedThreadId == nil)
    }

    @Test func environmentSwitchKeepsTheOpenThreadWhenRequested() throws {
        let other = URL(string: "http://127.0.0.1:2/open-test-\(UUID().uuidString.prefix(6))")!
        try seedCache(for: other)
        defer { try? FileManager.default.removeItem(at: FondationStoreViewModel.shellCacheURL(for: other)) }
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.draftRequested = true
        store.selectedThreadId = "thr_on_screen"
        store.reconnect(to: other)
        store.stopSync()
        #expect(store.selectedThreadId == "thr_on_screen")
    }

    /// Without a draft request (Mac launch), the cache still preselects its latest thread.
    @Test func environmentSwitchAutoSelectsWithoutDraft() throws {
        let other = URL(string: "http://127.0.0.1:2/auto-test-\(UUID().uuidString.prefix(6))")!
        try seedCache(for: other)
        defer { try? FileManager.default.removeItem(at: FondationStoreViewModel.shellCacheURL(for: other)) }
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.reconnect(to: other)
        store.stopSync()
        #expect(store.selectedThreadId == "thr_cached")
    }
}
