import Foundation
import Testing
@testable import FondationKit

/// Opening a chat from the Mac sidebar shows its messages at once, not an empty page while the
/// daemon answers (RecentThreadPages, FondationAPI+ThreadPageCache.swift). The stub holds the
/// daemon's answer, so each test looks at what is on screen in between.
@MainActor
@Suite(.serialized) struct RecentThreadPagesTests {
    static let base = URL(string: "http://recent-pages.stub")!

    static func page(_ thread: String, items: Int = 2, lastSeq: Int = 0) -> Data {
        var summary = ChatReliabilityClientTests.threadJSON(thread)
        summary["last_seq"] = lastSeq
        let rows = (1...items).map { ChatReliabilityClientTests.itemJSON("\(thread)\($0)", thread: thread, ordinal: UInt64($0)) }
        return try! JSONSerialization.data(withJSONObject: [
            "thread": summary, "items": rows, "has_earlier": false, "gap_before_ordinal": NSNull(), "total_items": items,
        ] as [String: Any])
    }

    func store() -> FondationStoreViewModel {
        let s = FondationStoreViewModel(baseURL: Self.base)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [HeldPageStub.self]
        s.session = URLSession(configuration: cfg)
        return s
    }

    @Test func aChatOpenedBeforeShowsAtOnceWhenOpenedAgain() async {
        HeldPageStub.reset(["A": Self.page("A"), "B": Self.page("B")])
        let s = store()
        await s.loadThread("A", includeDiff: false)
        await s.loadThread("B", includeDiff: false)
        HeldPageStub.set("A", Self.page("A", items: 3))
        HeldPageStub.hold("A")
        let open = Task { await s.loadThread("A", includeDiff: false) }
        await HeldPageStub.waitUntilAsked("A", times: 2)
        #expect(s.currentPage?.thread.id == "A", "no empty page while the daemon answers")
        #expect(s.currentPage?.items.map(\.id) == ["A1", "A2"])
        HeldPageStub.release("A")
        await open.value
        #expect(s.currentPage?.items.map(\.id) == ["A1", "A2", "A3"], "the daemon's page replaces the copy")
        #expect(!s.currentPageIsCached)
    }

    static func summary(_ id: String, run: String = "idle", lastSeq: Int) -> ThreadSummary {
        var json = ChatReliabilityClientTests.threadJSON(id, run: run)
        json["last_seq"] = lastSeq
        return try! JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func aChatNeverOpenedShowsAtOnceAfterThePointerRestedOnItsRow() async {
        HeldPageStub.reset(["A": Self.page("A"), "C": Self.page("C", lastSeq: 4)])
        let s = store()
        await s.loadThread("A", includeDiff: false)
        await s.prefetchThread(Self.summary("C", lastSeq: 4))
        #expect(s.selectedThreadId == "A" && s.currentPage?.thread.id == "A", "the open chat stays")
        // The copy is current: hovering again asks nothing. A newer event on the thread does.
        await s.prefetchThread(Self.summary("C", lastSeq: 4))
        #expect(HeldPageStub.timesAsked("C") == 1)
        await s.prefetchThread(Self.summary("C", lastSeq: 5))
        #expect(HeldPageStub.timesAsked("C") == 2)
        HeldPageStub.hold("C")
        let open = Task { await s.loadThread("C", includeDiff: false) }
        await HeldPageStub.waitUntilAsked("C", times: 3)
        #expect(s.currentPage?.items.map(\.id) == ["C1", "C2"])
        HeldPageStub.release("C")
        await open.value
    }

    @Test func aPageStillOnItsWayWhenTheChatIsClickedShowsOnArrival() async {
        HeldPageStub.reset(["A": Self.page("A"), "C": Self.page("C")])
        let s = store()
        await s.loadThread("A", includeDiff: false)
        HeldPageStub.hold("C")
        let hover = Task { await s.prefetchThread(Self.summary("C", lastSeq: 1)) }
        await HeldPageStub.waitUntilAsked("C", times: 1)
        s.selectedThreadId = "C" // clicked; its own request has not answered
        HeldPageStub.release("C")
        await hover.value
        #expect(s.currentPage?.thread.id == "C")
    }

    /// Turns cut by a checkpoint revert never come back from the copy, whether the app saw the
    /// event (the copy is forgotten) or missed it (the daemon's page wins over the copy).
    @Test func cutTurnsDoNotComeBackFromTheCopy() async {
        HeldPageStub.reset(["A": Self.page("A", items: 4), "B": Self.page("B")])
        let s = store()
        await s.loadThread("A", includeDiff: false)
        await s.loadThread("B", includeDiff: false)
        HeldPageStub.set("A", Self.page("A", items: 2))
        await s.loadThread("A", includeDiff: false)
        #expect(s.currentPage?.items.map(\.id) == ["A1", "A2"])
        await s.loadThread("B", includeDiff: false)
        #expect(s.recentPages.page("A") != nil)
        s.applyTruncation(threadId: "A", from: 2)
        #expect(s.recentPages.page("A") == nil)
    }

    @Test func copiesOfADeletedChatOrAnotherDaemonAreForgotten() async {
        HeldPageStub.reset(["A": Self.page("A"), "B": Self.page("B")])
        let s = store()
        await s.loadThread("A", includeDiff: false)
        await s.loadThread("B", includeDiff: false)
        HeldPageStub.set("A", nil)
        await s.loadThread("A", includeDiff: false)
        #expect(s.selectedThreadId == nil && s.currentPage == nil)
        #expect(s.recentPages.page("A") == nil)
        #expect(s.recentPages.page("B") != nil)
        s.reconnect(to: URL(string: "http://recent-pages-other.stub")!)
        s.stopSync()
        #expect(s.recentPages.page("B") == nil)
    }

    @Test func theCopyShowsTheRunStateTheSidebarKnows() async throws {
        HeldPageStub.reset(["A": Self.page("A", lastSeq: 1), "B": Self.page("B")])
        let s = store()
        await s.loadThread("A", includeDiff: false)
        await s.loadThread("B", includeDiff: false)
        var shell = try #require(JSONSerialization.jsonObject(with: ActiveThreadsPagingTests.shellJSON([])) as? [String: Any])
        shell["active_threads"] = [ChatReliabilityClientTests.threadJSON("A", run: "running").merging(["last_seq": 9]) { $1 }]
        s.shell = try JSONDecoder().decode(ShellSnapshot.self, from: JSONSerialization.data(withJSONObject: shell))
        #expect(s.showCachedPage(threadId: "A"))
        #expect(s.currentPage?.thread.runState.kind == "running")
        #expect(s.currentPage?.items.count == 2)
    }

    @Test func theCopiesAreBoundedAndAnOlderPageNeverReplacesANewerOne() throws {
        var kept = RecentThreadPages()
        func page(_ id: String, items: Int = 1, lastSeq: Int = 0) throws -> TimelinePage {
            try JSONDecoder().decode(TimelinePage.self, from: Self.page(id, items: items, lastSeq: lastSeq))
        }
        for i in 0..<RecentThreadPages.capacity { kept.keep(try page("t\(i)")) }
        kept.keep(try page("t0")) // used again: t1 is now the oldest
        kept.keep(try page("new"))
        #expect(kept.page("t1") == nil && kept.page("t0") != nil && kept.page("new") != nil)
        kept.keep(try page("new", items: 3, lastSeq: 7))
        kept.keep(try page("new", items: 2, lastSeq: 6))
        #expect(kept.page("new")?.items.count == 3)
        kept.keep(try page("long", items: ThreadPageCache.maxItems + 30))
        #expect(kept.page("long")?.items.count == ThreadPageCache.maxItems)
    }
}

/// Answers `api/threads/<id>` from a table; a held thread gets its answer only when released.
final class HeldPageStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pages: [String: Data] = [:]
    nonisolated(unsafe) private static var held: Set<String> = []
    nonisolated(unsafe) private static var waiting: [String: [HeldPageStub]] = [:]
    nonisolated(unsafe) private static var asked: [String: Int] = [:]

    static func reset(_ pages: [String: Data]) {
        lock.withLock { self.pages = pages; held = []; waiting = [:]; asked = [:] }
    }

    static func set(_ thread: String, _ page: Data?) { lock.withLock { pages[thread] = page } }
    static func hold(_ thread: String) { lock.withLock { _ = held.insert(thread) } }
    static func timesAsked(_ thread: String) -> Int { lock.withLock { asked[thread] ?? 0 } }

    static func release(_ thread: String) {
        let list = lock.withLock { () -> [HeldPageStub] in
            held.remove(thread)
            return waiting.removeValue(forKey: thread) ?? []
        }
        for p in list { p.answer(thread) }
    }

    /// Waits (at most 5 s) for the request number `times` for this thread's page.
    static func waitUntilAsked(_ thread: String, times: Int) async {
        for _ in 0..<500 where timesAsked(thread) < times { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(timesAsked(thread) >= times)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let parts = (request.url?.path ?? "").split(separator: "/").map(String.init)
        // Exactly api/threads/<id>: the thread's other routes (follow-ups, diff) are not the page.
        let thread = parts.count == 3 && parts[1] == "threads" ? parts[2] : ""
        let wait = Self.lock.withLock { () -> Bool in
            Self.asked[thread, default: 0] += 1
            guard Self.held.contains(thread) else { return false }
            Self.waiting[thread, default: []].append(self)
            return true
        }
        if !wait { answer(thread) }
    }

    private func answer(_ thread: String) {
        let page = Self.lock.withLock { Self.pages[thread] }
        let resp = HTTPURLResponse(url: request.url!, statusCode: page == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: page ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
}
