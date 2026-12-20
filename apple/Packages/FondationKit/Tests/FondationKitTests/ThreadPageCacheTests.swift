import Foundation
import Testing
@testable import FondationKit

/// Offline-first thread opening (ThreadPageCache, FondationAPI+ThreadPageCache.swift) and the
/// reasons shown under "Can't reach <machine>" (ConnectionTrouble).
@MainActor
@Suite(.serialized)
struct ThreadPageCacheTests {
    static let base = URL(string: "http://127.0.0.1:59999")!

    static func withTempRoot(_ body: () throws -> Void) rethrows {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tpc-\(UUID().uuidString)")
        ThreadPageCache.rootOverride = dir
        defer {
            ThreadPageCache.rootOverride = nil
            try? FileManager.default.removeItem(at: dir)
        }
        try body()
    }

    static func page(_ count: Int) -> TimelinePage {
        let items = (1...count).map { StreamApplyTests.item("i\($0)", ordinal: UInt64($0)) }
        return StreamApplyTests.page(items)
    }

    @Test func savesAndLoadsAPagePerDaemonAndThread() throws {
        try Self.withTempRoot {
            ThreadPageCache.write(Self.page(3), base: Self.base)
            let loaded = try #require(ThreadPageCache.load(base: Self.base, threadId: "t1"))
            #expect(loaded.items.map(\.id) == ["i1", "i2", "i3"])
            #expect(loaded.thread.title == "t1")
            // Another daemon never sees this copy (the Mac's own daemon on another port is the same one, #8).
            #expect(ThreadPageCache.load(base: URL(string: "http://mac-studio.local:7433")!, threadId: "t1") == nil)
            #expect(ThreadPageCache.load(base: Self.base, threadId: "t2") == nil)
        }
    }

    @Test func keepsOnlyTheNewestItems() {
        let trimmed = ThreadPageCache.trimmed(Self.page(10), maxItems: 4)
        #expect(trimmed.items.map(\.id) == ["i7", "i8", "i9", "i10"])
        #expect(trimmed.hasEarlier)
        #expect(trimmed.gapBeforeOrdinal == 7)
        let small = Self.page(3)
        #expect(ThreadPageCache.trimmed(small, maxItems: 4) == small)
    }

    @Test func removeForgetsTheThread() {
        Self.withTempRoot {
            ThreadPageCache.write(Self.page(2), base: Self.base)
            ThreadPageCache.remove(base: Self.base, threadId: "t1")
            ThreadPageCache.drain()
            #expect(ThreadPageCache.load(base: Self.base, threadId: "t1") == nil)
        }
    }

    @Test func storeShowsTheCachedPageAtOnceAndTheDaemonPageReplacesIt() {
        Self.withTempRoot {
            ThreadPageCache.write(Self.page(2), base: Self.base)
            let store = FondationStoreViewModel(baseURL: Self.base)
            #expect(store.showCachedPage(threadId: "t1"))
            #expect(store.currentPage?.items.count == 2)
            #expect(store.currentPageIsCached)
            #expect(store.currentPage?.thread.title == "t1")
            // A page from the daemon (or the stream) is live, no longer the cached copy.
            store.currentPage = Self.page(3)
            #expect(!store.currentPageIsCached)
            // A thread already on screen is not replaced by its older copy.
            #expect(!store.showCachedPage(threadId: "t1"))
            #expect(store.currentPage?.items.count == 3)
            #expect(!store.showCachedPage(threadId: "missing"))
        }
    }

    @Test func troubleReasons() {
        let m = "MacBook Pro"
        #expect(ConnectionTrouble.classify(machine: m, networkAvailable: false, relayFailure: "x", requestError: "y") == .noNetwork)
        #expect(ConnectionTrouble.classify(machine: m, networkAvailable: true,
                                           relayFailure: "MacBook Pro is not reachable right now.", requestError: nil) == .macUnreachable(m))
        #expect(ConnectionTrouble.classify(machine: m, networkAvailable: true, relayFailure: "Relay is offline.", requestError: nil) == .relayDown)
        #expect(ConnectionTrouble.classify(machine: m, networkAvailable: true, relayFailure: nil,
                                           requestError: "Could not connect to the server.") == .notRunning(m))
        #expect(ConnectionTrouble.classify(machine: m, networkAvailable: true, relayFailure: nil,
                                           requestError: "The request timed out.") == .macUnreachable(m))
        #expect(ConnectionTrouble.classify(machine: m, networkAvailable: true, relayFailure: nil, requestError: nil) == nil)
        #expect(ConnectionTrouble.macUnreachable(m).message.contains("asleep"))
    }
}
