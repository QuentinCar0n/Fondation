@testable import FondationKit
import Foundation
import Testing

/// While the first message of a new chat moves, the lists and the changes are read once, after it (#26).
@MainActor
@Suite(.serialized)
struct ListsAfterFirstMessageTests {
    private let store: FondationStoreViewModel

    init() {
        store = FondationStoreViewModel(baseURL: URL(string: "http://lists-later.invalid")!)
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [ListsStub.self]
        store.session = URLSession(configuration: c)
        ListsStub.reset()
    }

    private func begin(_ time: Duration) -> OutboxMessage {
        store.listsLater.time = time
        var m = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: "Hello")
        m.create = .init(projectId: "p", title: "Hello", provider: "claude-default")
        store.beginThread(for: m)
        return m
    }

    private func event(_ thread: String, run: String = "running", approvals: Int = 0) async {
        await store.handleWireFrameJSON("""
        {"protocol_version":2,"request_id":null,"payload":{"frame":"event_delta","seq":1,"event":{"type":"thread_upserted",
        "id":"\(thread)","project_id":"p","title":"T","provider_instance_id":"claude-default","runtime_mode":"auto",
        "interaction_mode":"default","run_state":{"kind":"\(run)"},"last_seq":1,"pending_approvals":\(approvals),
        "diff_added":0,"diff_removed":0,"updated_at_ms":2}}}
        """)
    }

    /// Until `path` was asked for `n` times, 5 s at most.
    private func asked(_ path: String, _ n: Int = 1) async -> Bool {
        for _ in 0..<500 {
            if ListsStub.count(path) >= n { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func theListsAndTheChangesAreReadOnce() async {
        let m = begin(.seconds(60))
        store.creatingAccepted(m.threadId)
        let page = "/api/threads/\(m.threadId)"
        for n in 1...3 {
            await event(m.threadId)
            #expect(await asked(page, n), "the page of the chat does not wait")
        }
        #expect(ListsStub.count("/api/shell") == 0 && ListsStub.count(page + "/diff") == 0)
        store.listsLater.timer?.cancel() // its time is over
        #expect(await asked("/api/shell"))
        #expect(await asked(page + "/diff"))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(ListsStub.count("/api/shell") == 1 && ListsStub.count(page + "/diff") == 1)
        await event(m.threadId)
        #expect(await asked("/api/shell", 2), "later news come at once")
    }

    @Test func theNewChatAsksForTheListsTheSameWay() async {
        let m = begin(.seconds(60))
        #expect(OutboxSendOutcome.of(status: await store.outboxCreate(m).status) == .sent)
        await event(m.threadId)
        #expect(await asked("/api/threads/\(m.threadId)"))
        #expect(ListsStub.count("/api/shell") == 0)
        store.listsLater.timer?.cancel()
        #expect(await asked("/api/shell"))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(ListsStub.count("/api/shell") == 1)
    }

    @Test(arguments: [("awaiting_input", 0), ("running", 1), ("failed", 0), ("paused_usage_limit", 0)])
    func whatAPersonHasToAnswerDoesNotWait(run: String, approvals: Int) async {
        let m = begin(.seconds(60))
        store.creatingAccepted(m.threadId)
        await event("another")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(ListsStub.count("/api/shell") == 0)
        await event("another", run: run, approvals: approvals)
        #expect(await asked("/api/shell"), "another chat")
        await event(m.threadId, run: run, approvals: approvals)
        #expect(await asked("/api/shell", 2), "the new chat")
    }

    enum End: CaseIterable { case stays, left, takenBack, refused, noConnection }

    /// Lists that stay old are worse than a late frame.
    @Test(arguments: End.allCases) func theTimeEndsWhateverHappensToTheChat(_ end: End) async {
        let m = begin(.milliseconds(300))
        store.requestRefresh { $0.shell = true }
        await Task.yield()
        switch end {
        case .stays: break
        case .left: store.selectedThreadId = nil; store.currentPage = nil
        case .takenBack: store.dropCreating(m.threadId)
        case .refused: store.creatingAccepted(m.threadId); store.dropFirstMessage(m.threadId)
        case .noConnection: ListsStub.fail(true)
        }
        #expect(await asked("/api/shell"))
        ListsStub.fail(false)
        let before = ListsStub.count("/api/shell")
        store.requestRefresh { $0.shell = true }
        #expect(await asked("/api/shell", before + 1), "and it is over")
    }
}

final class ListsStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var paths: [String] = []
    nonisolated(unsafe) private static var failing = false

    static func reset() { lock.withLock { paths = []; failing = false } }
    static func fail(_ on: Bool) { lock.withLock { failing = on } }
    static func count(_ path: String) -> Int { lock.withLock { paths.filter { $0 == path }.count } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url?.path ?? "", post = request.httpMethod == "POST"
        let failing = Self.lock.withLock { Self.paths.append(path); return Self.failing }
        if failing { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        var body = Data("[]".utf8)
        if path == "/api/shell" {
            body = Data(#"{"environment":{"environment_id":"e","name":"Mac","hostname":"mac","os":"macos","arch":"arm64","always_on":false,"protocol_version":1,"daemon_version":"1","idle_rss_kb":1,"routes":[]},"projects":[],"active_threads":[],"settled_count":0,"cursor_seq":1}"#.utf8)
        } else if path.hasPrefix("/api/threads/"), path.split(separator: "/").count == 3 {
            let id = path.split(separator: "/")[2]
            body = Data(#"{"thread":{"id":"\#(id)","project_id":"p","title":"T","provider_instance_id":"claude-default","runtime_mode":"auto","interaction_mode":"default","run_state":{"kind":"running"},"last_seq":1,"pending_approvals":0,"diff_added":0,"diff_removed":0,"updated_at_ms":2},"items":[],"has_earlier":false,"gap_before_ordinal":null,"total_items":0}"#.utf8)
        } else if post { body = Data("{}".utf8) }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
