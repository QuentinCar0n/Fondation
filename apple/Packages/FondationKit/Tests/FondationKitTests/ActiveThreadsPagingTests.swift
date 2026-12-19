import Foundation
import Testing
@testable import FondationKit

/// Active threads past the shell's cap (audit C10): `/api/shell/active` decode, merge and dedupe,
/// paging stop condition, and the store paging after a shell refresh.
@MainActor
@Suite(.serialized) struct ActiveThreadsPagingTests {
    static let base = URL(string: "http://active-paging.stub")!

    nonisolated static func threadJSON(_ id: String) -> [String: Any] {
        ["id": id, "project_id": "p1", "title": id, "provider_instance_id": "replay",
         "runtime_mode": "auto", "interaction_mode": "default", "run_state": ["kind": "idle"],
         "updated_at_ms": 1, "last_seq": 0, "pending_approvals": 0, "diff_added": 0, "diff_removed": 0]
    }

    nonisolated static func shellJSON(_ ids: [String]) -> Data {
        let env: [String: Any] = ["environment_id": "e1", "name": "stub", "hostname": "h", "os": "macos", "arch": "arm64",
                                  "always_on": false, "protocol_version": 1, "daemon_version": "0", "idle_rss_kb": 0, "routes": []]
        return try! JSONSerialization.data(withJSONObject: [
            "environment": env, "projects": [], "active_threads": ids.map(threadJSON),
            "settled_count": 0, "cursor_seq": 0,
        ] as [String: Any])
    }

    static func shell(_ ids: [String]) -> ShellSnapshot {
        try! JSONDecoder().decode(ShellSnapshot.self, from: shellJSON(ids))
    }

    static func thread(_ id: String) -> ThreadSummary {
        let data = try! JSONSerialization.data(withJSONObject: threadJSON(id))
        return try! JSONDecoder().decode(ThreadSummary.self, from: data)
    }

    nonisolated static func pageJSON(_ ids: [String], total: Int, offset: Int) -> Data {
        try! JSONSerialization.data(withJSONObject: ["threads": ids.map(threadJSON), "total": total, "offset": offset] as [String: Any])
    }

    nonisolated static func ids(_ range: Range<Int>) -> [String] { range.map { "t\($0)" } }

    func store() -> FondationStoreViewModel {
        let s = FondationStoreViewModel(baseURL: Self.base)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ActivePagingStub.self]
        s.session = URLSession(configuration: cfg)
        return s
    }

    /// A daemon with `total` active threads: the shell carries the first 1000, the route the rest.
    nonisolated static func daemon(total: Int) -> @Sendable (ActivePagingStub.Sent) -> (Int, Data) {
        { sent in
            switch sent.path {
            case "/api/shell":
                return (200, shellJSON(ids(0..<min(total, FondationStoreViewModel.shellActiveCap))))
            case "/api/shell/active":
                let offset = Int(sent.query["offset"] ?? "0") ?? 0
                let limit = Int(sent.query["limit"] ?? "200") ?? 200
                let lo = min(offset, total), hi = min(offset + limit, total)
                return (200, pageJSON(ids(lo..<hi), total: total, offset: offset))
            default:
                return (404, Data())
            }
        }
    }

    // MARK: Decode

    @Test func decodesTheActiveRoute() throws {
        let page = try JSONDecoder().decode(ActiveThreadsPage.self, from: Self.pageJSON(["a", "b"], total: 1002, offset: 1000))
        #expect(page.threads.map(\.id) == ["a", "b"])
        #expect(page.total == 1002)
        #expect(page.offset == 1000)
        let bare = try JSONDecoder().decode(ActiveThreadsPage.self, from: Data(#"{"threads":[]}"#.utf8))
        #expect(bare.threads.isEmpty && bare.total == nil && bare.offset == nil)
    }

    // MARK: Merge

    @Test func mergeAppendsAfterTheShellOnceEach() {
        let snap = Self.shell(["a", "b"])
        let merged = FondationStoreViewModel.mergingActive(snap, extras: [Self.thread("b"), Self.thread("c"), Self.thread("c"), Self.thread("d")])
        #expect(merged.activeThreads.map(\.id) == ["a", "b", "c", "d"])
    }

    @Test func mergeDropsClosedThreadsAndKeepsTheShellWhenNothingIsNew() {
        let snap = Self.shell(["a"])
        let merged = FondationStoreViewModel.mergingActive(snap, extras: [Self.thread("x"), Self.thread("y")], excluding: ["x"])
        #expect(merged.activeThreads.map(\.id) == ["a", "y"])
        #expect(FondationStoreViewModel.mergingActive(snap, extras: [Self.thread("a")]) == snap)
    }

    // MARK: Stop condition

    @Test func pagingStopsAtTheTotalAnEmptyPageOrAShortPage() {
        typealias S = FondationStoreViewModel
        #expect(S.nextActiveOffset(offset: 1000, received: 500, limit: 500, total: 2000) == 1500)
        #expect(S.nextActiveOffset(offset: 1500, received: 500, limit: 500, total: 2000) == nil)
        #expect(S.nextActiveOffset(offset: 1000, received: 0, limit: 500, total: 5000) == nil)
        #expect(S.nextActiveOffset(offset: 1000, received: 500, limit: 500, total: nil) == 1500)
        #expect(S.nextActiveOffset(offset: 1000, received: 20, limit: 500, total: nil) == nil)
    }

    @Test func onlyAShellAtTheCapPages() {
        #expect(!FondationStoreViewModel.needsActivePaging(Self.shell(Self.ids(0..<999))))
        #expect(FondationStoreViewModel.needsActivePaging(Self.shell(Self.ids(0..<1000))))
    }

    // MARK: Store

    @Test func aShellAtTheCapPagesTheRestIntoTheActiveList() async {
        ActivePagingStub.reset(Self.daemon(total: 1700))
        let s = store()
        await s.refreshShell()
        await s.activePaging.task?.value
        let ids = s.shell?.activeThreads.map(\.id) ?? []
        #expect(ids.count == 1700)
        #expect(ids == Self.ids(0..<1700), "the shell's order, then the pages'")
        let offsets = ActivePagingStub.sent().filter { $0.path == "/api/shell/active" }.map { $0.query["offset"] }
        #expect(offsets == ["1000", "1500"])
    }

    @Test func aShellUnderTheCapNeverPages() async {
        ActivePagingStub.reset(Self.daemon(total: 30))
        let s = store()
        await s.refreshShell()
        await s.activePaging.task?.value
        #expect(s.shell?.activeThreads.count == 30)
        #expect(!ActivePagingStub.sent().contains { $0.path == "/api/shell/active" })
    }

    @Test func aRefreshedShellKeepsThePagedThreadsWhileTheNextRunReadsThem() async {
        ActivePagingStub.reset(Self.daemon(total: 1200))
        let s = store()
        await s.refreshShell()
        await s.activePaging.task?.value
        #expect(s.shell?.activeThreads.count == 1200)
        await s.refreshShell()
        #expect(s.shell?.activeThreads.count == 1200, "no flicker down to the shell's 1000")
        await s.activePaging.task?.value
        #expect(s.shell?.activeThreads.count == 1200)
    }

    @Test func aFailedPageKeepsThreadsReadBefore() async {
        ActivePagingStub.reset(Self.daemon(total: 1200))
        let s = store()
        await s.refreshShell()
        await s.activePaging.task?.value
        let full = Self.daemon(total: 1200)
        ActivePagingStub.reset { $0.path == "/api/shell/active" ? (503, Data()) : full($0) }
        await s.refreshShell()
        await s.activePaging.task?.value
        #expect(s.shell?.activeThreads.count == 1200)
    }

    @Test func environmentSwitchCancelsPagingAndForgetsThePagedThreads() async {
        ActivePagingStub.reset(Self.daemon(total: 1500))
        let s = store()
        await s.refreshShell()
        let inFlight = s.activePaging.task
        #expect(inFlight != nil)
        ActivePagingStub.reset { _ in (404, Data()) }
        s.reconnect(to: URL(string: "http://active-paging-other.stub")!)
        s.stopSync()
        await inFlight?.value
        #expect(s.activePaging.task == nil)
        #expect(s.activePaging.extras.isEmpty)
        #expect((s.shell?.activeThreads.count ?? 0) <= 1000, "nothing of the old daemon's pages lands")
    }
}

/// HTTP stub of this suite, with the query of each request.
final class ActivePagingStub: URLProtocol, @unchecked Sendable {
    struct Sent { let path: String; let query: [String: String] }
    nonisolated(unsafe) static var handler: @Sendable (Sent) -> (Int, Data) = { _ in (404, Data()) }
    nonisolated(unsafe) static var requests: [Sent] = []
    static let lock = NSLock()

    static func reset(_ handler: @escaping @Sendable (Sent) -> (Int, Data)) {
        lock.withLock { self.handler = handler; requests = [] }
    }

    static func sent() -> [Sent] { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var query: [String: String] = [:]
        if let url = request.url, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for i in items { query[i.name] = i.value ?? "" }
        }
        let sent = Sent(path: request.url?.path ?? "", query: query)
        let (code, data) = Self.lock.withLock {
            Self.requests.append(sent)
            return Self.handler(sent)
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
