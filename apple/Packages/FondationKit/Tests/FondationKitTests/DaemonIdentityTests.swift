import Foundation
import Testing
@testable import FondationKit

struct DaemonIdentityTests {
    #if os(macOS)
    @Test func theMacsDaemonOnAnotherPortIsTheSameDaemon() {
        let a = URL(string: "http://127.0.0.1:50338")!
        #expect(DaemonIdentity.same(a, URL(string: "http://127.0.0.1:61022")!))
        #expect(DaemonIdentity.same(a, URL(string: "http://localhost:7433")!))
        #expect(FondationStoreViewModel.shellCacheURL(for: a) == FondationStoreViewModel.shellCacheURL(for: URL(string: "http://127.0.0.1:61022")!))
        #expect(ThreadPageCache.directory(for: a) == ThreadPageCache.directory(for: URL(string: "http://127.0.0.1:1")!))
    }

    /// Every cache that is named after its daemon. A new one belongs in this list.
    static let caches: [(name: String, installed: String, url: @Sendable (URL, String?) -> URL)] = [
        ("chat list", "fondation-shell-cache-v3-http___127_0_0_1.json", { FondationStoreViewModel.shellCacheURL(for: $0, bundleId: $1) }),
        ("providers", "fondation-providers-cache-v1-http___127_0_0_1.json", { FondationStoreViewModel.providersCacheURL(for: $0, bundleId: $1) }),
        ("chats", "http___127_0_0_1", { ThreadPageCache.directory(for: $0, bundleId: $1) }),
    ]

    @Test func eachBuildOfTheMacAppKeepsItsOwnCache() {
        let daemon = URL(string: "http://127.0.0.1:50338")!
        for cache in Self.caches {
            let builds = ["com.ultra.fondation.mac", "com.ultra.fondation.mac.e2e", nil].map { cache.url(daemon, $0) }
            #expect(builds[0].lastPathComponent == cache.installed, "\(cache.name): an update still opens on the chats")
            #expect(Set(builds).count == builds.count, "\(cache.name)")
        }
    }
    #else
    @Test func eachFondationConnectMachineKeepsItsLoopbackPort() {
        #expect(!DaemonIdentity.same(URL(string: "http://127.0.0.1:50338")!, URL(string: "http://127.0.0.1:61022")!))
    }
    #endif

    @Test func otherMachinesStayApart() {
        #expect(!DaemonIdentity.same(URL(string: "http://mac-studio.local:7433")!, URL(string: "http://mac-studio.local:7434")!))
        #expect(!DaemonIdentity.same(URL(string: "http://100.64.0.2:7433")!, URL(string: "http://100.64.0.3:7433")!))
        #expect(!DaemonIdentity.same(URL(string: "http://127.0.0.1:1/a")!, URL(string: "http://127.0.0.1:1/b")!))
        // Remote keys are unchanged, so their caches survive this change.
        #expect(DaemonIdentity.key(URL(string: "https://Relay.example/d/abc")!) == "https://relay.example/d/abc")
    }

    #if os(macOS)
    @MainActor @Test func aRelaunchOnAnotherPortKeepsTheOpenThreadAndTheShell() throws {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1/relaunch-\(UUID().uuidString.prefix(6))")!)
        store.selectedThreadId = "thr_open"
        store.currentPage = StreamApplyTests.page([StreamApplyTests.item("i1", ordinal: 1)])
        let moved = URL(string: store.baseURL.absoluteString.replacingOccurrences(of: ":1/", with: ":2/"))!
        store.reconnect(to: moved)
        store.stopSync()
        #expect(store.selectedThreadId == "thr_open")
        #expect(store.currentPage != nil) // the conversation stays on screen, no skeleton
        #expect(store.baseURL == moved)
    }
    #endif
}
