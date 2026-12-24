import Foundation
import Testing
@testable import FondationKit

/// Client side of the chat reliability audit (docs/audits/2026-12-17-chat-reliability-audit.md, part D):
/// lossy page decode (D13), late pages (D12), earlier windows (D14), after-action reloads that never
/// change the open thread (D1), steer without attachments (D3), send results reset (D5), page load
/// retry and error state (D11), environment switch (D16).
@MainActor
@Suite(.serialized) struct ChatReliabilityClientTests {
    static let base = URL(string: "http://chat-reliability.stub")!

    // MARK: Fixtures

    static func threadJSON(_ id: String, run: String = "idle") -> [String: Any] {
        ["id": id, "project_id": "p1", "title": id, "provider_instance_id": "replay",
         "runtime_mode": "auto", "interaction_mode": "default", "run_state": ["kind": run],
         "updated_at_ms": 1, "last_seq": 0, "pending_approvals": 0, "diff_added": 0, "diff_removed": 0]
    }

    static func itemJSON(_ id: String, thread: String = "t1", ordinal: UInt64, updated: Int64 = 1, text: String = "x") -> [String: Any] {
        ["id": id, "thread_id": thread, "run_id": "r1", "ordinal": ordinal, "created_at_ms": 0, "updated_at_ms": updated,
         "kind": ["type": "assistant_message", "text": text, "streaming": false]]
    }

    static func pageJSON(_ thread: String, run: String = "idle", items: [Any], hasEarlier: Bool = false) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "thread": threadJSON(thread, run: run), "items": items, "has_earlier": hasEarlier,
            "gap_before_ordinal": NSNull(), "total_items": items.count,
        ] as [String: Any])
    }

    static func page(_ thread: String, run: String = "idle", _ items: [[String: Any]], hasEarlier: Bool = false) -> TimelinePage {
        try! JSONDecoder().decode(TimelinePage.self, from: pageJSON(thread, run: run, items: items, hasEarlier: hasEarlier))
    }

    func store() -> FondationStoreViewModel {
        let s = FondationStoreViewModel(baseURL: Self.base)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ChatReliabilityStub.self]
        s.session = URLSession(configuration: cfg)
        return s
    }

    static func dispatched() -> [[String: Any]] {
        ChatReliabilityStub.sent().filter { $0.path == "/api/dispatch" }.compactMap {
            (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["command"] as? [String: Any]
        }
    }

    // MARK: D13 lossy decode

    @Test func aPageSkipsTheItemsItCannotReadInsteadOfFailing() throws {
        let bad: [String: Any] = ["id": "bad", "thread_id": "t1", "run_id": "r1", "ordinal": 2, "created_at_ms": 0,
                                  "updated_at_ms": 1, "kind": ["type": 42]]
        let data = Self.pageJSON("t1", items: [Self.itemJSON("a", ordinal: 1), bad, "not an item", NSNull(), Self.itemJSON("c", ordinal: 3)])
        let page = try JSONDecoder().decode(TimelinePage.self, from: data)
        #expect(page.items.map(\.id) == ["a", "c"])
        #expect(page.thread.id == "t1")
        let lossy = try JSONDecoder().decode(LossyTurnItems.self, from: try JSONSerialization.data(withJSONObject: [bad, Self.itemJSON("z", ordinal: 9)]))
        #expect(lossy.skipped == 1 && lossy.items.map(\.id) == ["z"])
    }

    @Test func aStreamedItemThatDoesNotDecodeIsSkippedNotRefetched() {
        let s = store()
        s.selectedThreadId = "t1"
        s.currentPage = Self.page("t1", [Self.itemJSON("a", ordinal: 1)])
        let event: [String: Any] = ["id": "bad", "thread_id": "t1", "run_id": "r1", "ordinal": 2, "created_at_ms": 0,
                                    "updated_at_ms": 1, "kind": ["type": 42]]
        #expect(s.applyStreamedItem(event), "a refetch would not read it either")
        #expect(s.currentPage?.items.map(\.id) == ["a"])
    }

    // MARK: D12 late page

    @Test func aLatePageKeepsTheItemsTheStreamAppendedAfterIt() {
        let shown = Self.page("t1", [Self.itemJSON("a", ordinal: 1), Self.itemJSON("b", ordinal: 2), Self.itemJSON("c", ordinal: 3, updated: 5)])
        let fetched = Self.page("t1", [Self.itemJSON("a", ordinal: 1), Self.itemJSON("b", ordinal: 2)])
        let kept = FondationStoreViewModel.keepingNewerItems(fetched, over: shown)
        #expect(kept.items.map(\.id) == ["a", "b", "c"])
        #expect(kept.totalItems >= 3)
        // Same page as shown: nothing changes.
        #expect(FondationStoreViewModel.keepingNewerItems(fetched, over: fetched) == fetched)
    }

    /// A checkpoint revert made on another device (`thread_truncated`): the cut items leave the page,
    /// and the reload that follows does not bring them back as items the stream appended.
    @Test func aTruncationElsewhereIsNotUndoneByTheReload() {
        let s = store()
        s.selectedThreadId = "t1"
        s.currentPage = Self.page("t1", (1...4).map { Self.itemJSON("i\($0)", ordinal: UInt64($0)) })
        s.applyTruncation(threadId: "t1", from: 3)
        #expect(s.currentPage?.items.map(\.id) == ["i1", "i2"])
        let fetched = Self.page("t1", [Self.itemJSON("i1", ordinal: 1), Self.itemJSON("i2", ordinal: 2)])
        #expect(FondationStoreViewModel.keepingNewerItems(fetched, over: s.currentPage).items.map(\.id) == ["i1", "i2"])
        s.applyTruncation(threadId: "other", from: 1)
        #expect(s.currentPage?.items.count == 2, "another thread's cut leaves this page alone")
    }

    // MARK: D14 earlier windows

    @Test func theSameEarlierWindowMergedTwiceIsNotDuplicated() {
        let shown = Self.page("t1", [Self.itemJSON("c", ordinal: 3), Self.itemJSON("d", ordinal: 4)], hasEarlier: true)
        let earlier = Self.page("t1", [Self.itemJSON("a", ordinal: 1), Self.itemJSON("b", ordinal: 2)])
        let once = FondationStoreViewModel.mergingEarlier(earlier, into: shown)
        let twice = FondationStoreViewModel.mergingEarlier(earlier, into: once)
        #expect(once.items.map(\.id) == ["a", "b", "c", "d"])
        #expect(twice.items.map(\.id) == ["a", "b", "c", "d"])
        #expect(!twice.hasEarlier, "the earliest window says whether there is more")
        // An overlapping window: ordinals already shown keep the shown copy.
        let overlap = Self.page("t1", [Self.itemJSON("b", ordinal: 2), Self.itemJSON("c", ordinal: 3, text: "old")])
        let merged = FondationStoreViewModel.mergingEarlier(overlap, into: once)
        #expect(merged.items.map(\.ordinal) == [1, 2, 3, 4])
        #expect(merged.items.first { $0.id == "c" }?.kind.text == "x")
    }

    // MARK: D1 after-action reloads

    @Test func aReloadAfterAnActionNeverChangesTheOpenThread() async {
        ChatReliabilityStub.reset { sent in
            if sent.path == "/api/dispatch" { return (200, Data("{}".utf8)) }
            if sent.path.hasPrefix("/api/threads/") { return (200, Self.pageJSON(String(sent.path.split(separator: "/")[2]), items: [])) }
            return (404, Data())
        }
        let s = store()
        s.selectedThreadId = "B"
        await s.loadThread("A", includeDiff: false, select: false)
        #expect(s.selectedThreadId == "B")
        #expect(!ChatReliabilityStub.sent().contains { $0.path == "/api/threads/A" }, "A is not shown: nothing to refresh")
        // A message sent to A (outbox, earlier send) while B is open.
        await s.sendTurn(text: "hello", threadId: "A")
        #expect(s.selectedThreadId == "B")
        await s.cancelRun(threadId: "A")
        await s.respondApproval(threadId: "A", requestId: "req", mode: "once")
        #expect(s.selectedThreadId == "B")
        // Navigation still selects.
        await s.loadThread("A", includeDiff: false)
        #expect(s.selectedThreadId == "A")
        #expect(s.currentPage?.thread.id == "A")
    }

    @Test func aChatOpenedFromAnywhereShowsItsMessages() async {
        ChatReliabilityStub.reset { sent in
            guard sent.path.hasPrefix("/api/threads/") else { return (404, Data()) }
            let id = String(sent.path.split(separator: "/")[2])
            return (200, Self.pageJSON(id, items: [Self.itemJSON("i_\(id)", thread: id, ordinal: 1)]))
        }
        let s = store()
        s.selectedThreadId = "A"
        s.currentPage = Self.page("A", [])
        await s.showChat("B")
        #expect(s.selectedThreadId == "B")
        #expect(s.currentPage?.thread.id == "B")
        #expect(s.currentPage?.items.map(\.id) == ["i_B"])
        #expect(ChatReliabilityStub.sent().contains { $0.path == "/api/projects/p1/files" }, "the files of its project")
    }

    // MARK: D3 + D5 steer

    @Test func aMessageWithAttachmentsToAWorkingThreadIsATurnNotASteer() async {
        ChatReliabilityStub.reset { sent in
            if sent.path == "/api/dispatch" { return (200, Data("{}".utf8)) }
            if sent.path == "/api/threads/W" { return (200, Self.pageJSON("W", run: "running", items: [])) }
            return (404, Data())
        }
        let s = store()
        s.selectedThreadId = "W"
        s.currentPage = Self.page("W", run: "running", [])
        let file = AssetRef(hashBlake3: "h", filename: "a.png", mime: "image/png", sizeBytes: 3)
        await s.sendTurn(text: "look", threadId: "W", attachments: [file])
        await s.sendTurn(text: "steer me", threadId: "W")
        let types = Self.dispatched().map { $0["type"] as? String }
        #expect(types == ["send_turn", "steer_run"])
        #expect((Self.dispatched().first?["attachments"] as? [Any])?.count == 1, "the files go with the turn")
    }

    /// "Make issues" and "Send Message" (Shortcuts) name no permission mode: a Supervised chat stays so.
    @Test func aQueuedMessageWithoutAModeKeepsTheModeOfItsChat() async {
        ChatReliabilityStub.reset { sent in sent.path == "/api/dispatch" ? (200, Data("{}".utf8)) : (404, Data()) }
        let s = store()
        _ = await s.outboxSend(OutboxMessage(threadId: "T", text: "no mode"))
        _ = await s.outboxSend(OutboxMessage(threadId: "T", text: "chosen", runtimeMode: "full_access"))
        let turns = Self.dispatched()
        #expect(turns.map { $0["type"] as? String } == ["send_turn", "send_turn"])
        #expect(turns.map { $0["runtime_mode"] as? String } == [nil, "full_access"])
    }

    /// #11: a daemon from before the follow-up route queues a turn; a steer went into the running task.
    @Test func queueChosenForAMessageIsNotASteerOnAnOldDaemon() async {
        ChatReliabilityStub.reset { sent in
            if sent.path == "/api/dispatch" { return (200, Data("{}".utf8)) }
            return sent.path == "/api/threads/W" ? (200, Self.pageJSON("W", run: "running", items: [])) : (404, Data())
        }
        let s = store()
        s.selectedThreadId = "W"
        s.currentPage = Self.page("W", run: "running", [])
        await s.sendTurn(text: "later", threadId: "W", route: .followUp("queue"))
        await s.sendTurn(text: "now", threadId: "W", route: .followUp("steer"))
        #expect(Self.dispatched().map { $0["type"] as? String } == ["send_turn", "steer_run"])
    }

    /// #11: a message typed during a turn runs with what the composer showed, not with the running turn's mode.
    @Test func aMessageDuringATurnCarriesItsModeAndModel() async {
        ChatReliabilityStub.reset { sent in sent.path.hasSuffix("/followup") ? (409, Data()) : (404, Data()) }
        let s = store()
        var m = OutboxMessage(threadId: "T", text: "next", provider: "claude-default", model: "opus", runtimeMode: "supervised")
        m.interactionMode = "plan"; m.effort = "high"; m.route = .followUp("auto")
        _ = await s.outboxSend(m)
        var plain = OutboxMessage(threadId: "T", text: "no mode")
        plain.route = .followUp("auto")
        _ = await s.outboxSend(plain)
        let bodies = ChatReliabilityStub.sent().filter { $0.path == "/api/threads/T/followup" }
            .compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
        #expect(bodies.count == 2)
        #expect(bodies.first?["runtime_mode"] as? String == "supervised")
        #expect(bodies.first?["interaction_mode"] as? String == "plan")
        #expect(bodies.first?["model_id"] as? String == "opus")
        #expect(bodies.first?["provider_instance_id"] as? String == "claude-default")
        #expect((bodies.first?["model_options"] as? [String: Any])?["reasoning_effort"] as? String == "high")
        #expect(bodies.last.map { Set($0.keys) } == ["client_msg_id", "text", "mode", "attachments"], "the chat keeps its own")
    }

    /// #12: the daemon keeps a chat whose sub-agents work. The app closed it all the same.
    @Test func aRefusedDeleteLeavesTheChatOpen() async {
        ChatReliabilityStub.reset { sent in
            sent.path == "/api/dispatch" ? (400, Data("This chat has sub-agents at work. Stop them first, then try again.".utf8)) : (404, Data())
        }
        let s = store()
        s.selectedThreadId = "W"
        s.currentPage = Self.page("W", [])
        await s.deleteThread("W")
        #expect(s.selectedThreadId == "W" && s.currentPage != nil)
        #expect(s.actionFailure?.message.contains("sub-agents at work") == true)
    }

    @Test func aSteerReportsItsOwnResultNotTheLastTurns() async {
        var refuse = true
        ChatReliabilityStub.reset { sent in
            if sent.path == "/api/dispatch" { return refuse ? (400, Data("{\"error\":\"nope\"}".utf8)) : (200, Data("{}".utf8)) }
            if sent.path == "/api/threads/W" { return (200, Self.pageJSON("W", run: "running", items: [])) }
            return (404, Data())
        }
        let s = store()
        s.selectedThreadId = "W"
        s.currentPage = Self.page("W", [])
        await s.sendTurn(text: "first", threadId: "W")
        #expect(s.lastSendTurnStatus == 400)
        #expect(s.sendTurnFailure == "nope")
        // The thread works now: the next message is a steer, which the daemon takes.
        s.currentPage = Self.page("W", run: "running", [])
        ChatReliabilityStub.lock.withLock { refuse = false }
        await s.sendTurn(text: "second", threadId: "W")
        #expect(Self.dispatched().last?["type"] as? String == "steer_run")
        #expect(s.lastSendTurnStatus == 200)
        #expect(s.sendTurnFailure == nil, "the first refusal must not stick to the steer")
    }

    @Test func aRetriedCreateKeepsItsThreadIdAndKey() async {
        ChatReliabilityStub.reset { sent in
            if sent.path == "/api/dispatch" { return (200, Data("{}".utf8)) }
            return (404, Data())
        }
        let s = store()
        s.selectedThreadId = "open"
        let tid = await s.createThread(projectId: "p1", title: "t", threadId: "thr_kept", idempotencyKey: "k_kept", select: false)
        #expect(tid == "thr_kept")
        #expect(s.selectedThreadId == "open", "a background create does not open the thread")
        #expect(s.lastCreateThreadStatus == 200)
        let env = ChatReliabilityStub.sent().first { $0.path == "/api/dispatch" }.flatMap {
            try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any]
        }
        #expect(env?["idempotency_key"] as? String == "k_kept")
        #expect((env?["command"] as? [String: Any])?["thread_id"] as? String == "thr_kept")
    }

    @Test func theOutboxKeepsAMessageUntilATwoHundred() {
        #expect(OutboxSendOutcome.of(status: 200) == .sent)
        #expect(OutboxSendOutcome.of(status: 204) == .sent)
        for status in [0, 408, 429, 500, 502, 503, 101, 302] { #expect(OutboxSendOutcome.of(status: status) == .retryLater, "\(status)") }
        for status in [400, 401, 403, 404, 409, 422] { #expect(OutboxSendOutcome.of(status: status) == .refused, "\(status)") }
    }

    // MARK: D11 page load error state

    @Test func aPageThatKeepsFailingShowsAnErrorWithRetry() async {
        ChatReliabilityStub.reset { _ in (500, Data("boom".utf8)) }
        let s = store()
        s.selectedThreadId = "F"
        for _ in 0..<FondationStoreViewModel.threadLoadFailuresShown {
            s.threadPageLoadFailed("F", message: "boom")
        }
        #expect(s.threadLoadFailed("F") != nil)
        #expect(s.threadLoadFailed("other") == nil)
        ChatReliabilityStub.reset { sent in
            sent.path == "/api/threads/F" ? (200, Self.pageJSON("F", items: [Self.itemJSON("a", thread: "F", ordinal: 1)])) : (404, Data())
        }
        await s.retryThreadLoad()
        #expect(s.threadLoadFailure == nil)
        #expect(s.currentPage?.thread.id == "F")
        #expect(s.threadLoadFailed("F") == nil)
    }

    @Test func aSecondRequestForTheSameEarlierWindowIsDropped() async {
        ChatReliabilityStub.reset { sent in
            sent.path == "/api/threads/E"
                ? (200, Self.pageJSON("E", items: [Self.itemJSON("a", thread: "E", ordinal: 1)])) : (404, Data())
        }
        let s = store()
        s.selectedThreadId = "E"
        s.currentPage = Self.page("E", [Self.itemJSON("b", thread: "E", ordinal: 2)], hasEarlier: true)
        async let one: () = s.loadThread("E", includeDiff: false, beforeOrdinal: 2)
        async let two: () = s.loadThread("E", includeDiff: false, beforeOrdinal: 2)
        _ = await (one, two)
        #expect(s.currentPage?.items.map(\.id) == ["a", "b"])
        #expect(s.earlierLoads.isEmpty)
    }

    // MARK: D17 large Markdown

    @Test func aHugeMessageShowsAsPlainTextUntilParsedOffTheMainActor() async {
        let line = "Some **bold** text and `code` in a long reply line.\n"
        let huge = String(repeating: line, count: MarkdownLargeText.threshold / line.utf8.count + 50) + UUID().uuidString
        #expect(MarkdownLargeText.isLarge(huge))
        #expect(MarkdownLargeText.showsPlain(huge))
        #expect(!MarkdownLargeText.showsPlain("# small"), "a normal message parses as before")
        let preview = MarkdownLargeText.preview(huge)
        #expect(preview.count <= MarkdownLargeText.previewCharacters && preview.count > MarkdownLargeText.previewCharacters / 2)
        await MarkdownLargeText.parseAndCache(huge)
        #expect(!MarkdownLargeText.showsPlain(huge), "parsed once, it shows formatted")
        #expect(MarkdownView.blocks(for: huge).count > 0)
    }

    // MARK: D16 environment switch

    @Test func switchingEnvironmentDropsTheOldDaemonsSideChatAndStreams() {
        ChatReliabilityStub.reset { _ in (404, Data()) }
        let s = store()
        s.sideChatThreadId = "S"
        s.sideChatPage = Self.page("S", [])
        s.streamVersions["item"] = 3
        s.reconnect(to: URL(string: "http://chat-reliability-other.stub")!)
        s.stopSync()
        #expect(s.sideChatThreadId == nil)
        #expect(s.sideChatPage == nil)
        #expect(s.streamVersions.isEmpty)
    }

    // MARK: The main chat (#28)

    private static func mainChat(on: Bool) -> Data {
        Data(#"{"enabled":\#(on),"name":"Main chat","thread_id":"thr_main_chat"}"#.utf8)
    }

    private func center(_ s: FondationStoreViewModel) throws -> MainChatCenter {
        let c = MainChatCenter(defaults: try #require(UserDefaults(suiteName: "main-chat-\(UUID().uuidString)")))
        c.start(s)
        return c
    }

    private func wait(_ until: () -> Bool) async {
        for _ in 0..<200 where !until() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func aDeviceHearsThatTheMainChatWasTurnedOnOrOffElsewhere() async throws {
        let s = store()
        let c = try center(s)
        let changed = try #require(DecodedWireFrame.decode(Data(#"{"payload":{"frame":"event_delta","event":{"type":"main_chat.changed"}}}"#.utf8)))
        for on in [true, false] {
            ChatReliabilityStub.reset { $0.path == "/api/main-chat" ? (200, Self.mainChat(on: on)) : (404, Data()) }
            c.received(changed, from: s)
            await wait { c.isOn == on && c.status != nil }
            #expect(c.status?.enabled == on)
        }
    }

    @Test func aRequestThatWasNotReadIsAskedAgain() async throws {
        let request: [String: Any] = ["thread_id": "a", "title": "Chat a", "item": [
            "id": "i", "thread_id": "a", "run_id": "r", "ordinal": 1, "created_at_ms": 1, "updated_at_ms": 1,
            "kind": ["type": "approval_request", "request_id": "apr", "title": "Run", "command": "echo one\necho two"]]]
        let list = try JSONSerialization.data(withJSONObject: [request])
        let overview = Data(#"{"at_ms":9,"rev":"a","counts":{},"chats":[{"thread_id":"a","title":"Chat a","project_name":"Api","state":"waiting","since_ms":1,"waits_for":[{"kind":"approval","request_id":"apr","question":"Run","command":"echo one echo two"}]}]}"#.utf8)
        nonisolated(unsafe) var reads = 0
        ChatReliabilityStub.reset { sent in
            switch sent.path {
            case "/api/main-chat": return (200, Self.mainChat(on: true))
            case "/api/main-chat/overview": return (200, overview)
            case "/api/threads/thr_main_chat/child-requests":
                reads += 1
                return reads == 1 ? (500, Data()) : (200, list)
            default: return (404, Data())
            }
        }
        let s = store()
        let c = try center(s)
        let changed = try #require(DecodedWireFrame.decode(Data(#"{"payload":{"frame":"event_delta","event":{"type":"main_chat.changed"}}}"#.utf8)))
        c.received(changed, from: s)
        await wait { c.overview != nil }
        #expect(c.asks.isEmpty, "nothing to approve before the real request is here")
        await wait { !c.asks.isEmpty }
        #expect(c.asks.first?.item.kind.command == "echo one\necho two")
    }

    @Test func anotherMacShowsNothingOfTheMainChatOfTheLastOne() throws {
        ChatReliabilityStub.reset { _ in (404, Data()) }
        let s = store()
        let c = MainChatCenter.shared
        c.start(s)
        c.keep(try JSONDecoder().decode(MainChatStatus.self, from: Self.mainChat(on: true)))
        #expect(c.isOn)
        s.reconnect(to: URL(string: "http://chat-reliability-other.stub")!)
        s.stopSync()
        #expect(c.status == nil)
        #expect(c.entry([]) == .none)
    }
}

/// HTTP stub of this suite (suites run in parallel: each has its own).
final class ChatReliabilityStub: URLProtocol, @unchecked Sendable {
    struct Sent { let method: String; let path: String; let body: Data }
    nonisolated(unsafe) static var handler: (Sent) -> (Int, Data) = { _ in (404, Data()) }
    nonisolated(unsafe) static var requests: [Sent] = []
    static let lock = NSLock()

    static func reset(_ handler: @escaping (Sent) -> (Int, Data)) {
        lock.withLock { self.handler = handler; requests = [] }
    }

    static func sent() -> [Sent] { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sent = Sent(method: request.httpMethod ?? "GET", path: request.url?.path ?? "", body: Self.body(of: request))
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

    static func body(of request: URLRequest) -> Data {
        if let b = request.httpBody { return b }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }
}
