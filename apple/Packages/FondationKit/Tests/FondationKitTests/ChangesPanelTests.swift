@testable import FondationKit
import Foundation
import Testing

/// The changes panel beside a new chat says "No changes", not what became of another chat (#26).
@MainActor
struct ChangesPanelTests {
    private let store: FondationStoreViewModel

    init() {
        store = FondationStoreViewModel(baseURL: URL(string: "http://changes-panel.invalid")!)
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [ChangesStub.self]
        store.session = URLSession(configuration: c)
    }

    /// The Mac app starts on the last chat it knew. The host no longer has it, so the app goes to a new chat.
    @Test func aNewChatDoesNotKeepTheFailureOfAChatThatIsGone() async {
        store.selectedThreadId = "status404"
        await store.refreshDiff(threadId: "status404")
        #expect(store.panelDiffFailed)
        await store.loadThread("status404")
        #expect(store.selectedThreadId == nil && store.diffLoadFailed, "the app is on a new chat, the last answer was a failure")
        #expect(!store.panelDiffFailed && !store.panelDiffLoading && store.panelDiffs.isEmpty)
    }

    @Test func aLateAnswerDoesNotReachTheNewChat() async {
        store.selectedThreadId = "status404"
        let read = Task { await store.refreshDiff(threadId: "status404") }
        await Task.yield()
        store.selectedThreadId = nil
        #expect(store.diffLoading && !store.panelDiffLoading)
        await read.value
        #expect(!store.panelDiffFailed)
    }

    @Test func aNewChatDoesNotShowTheChangesOfTheChatBefore() async {
        store.selectedThreadId = "status200"
        await store.refreshDiff(threadId: "status200")
        #expect(store.panelDiffs.map(\.path) == ["a.swift"])
        store.selectedThreadId = nil
        #expect(store.panelDiffs.isEmpty)
        store.selectedThreadId = "status200"
        #expect(store.panelDiffs.map(\.path) == ["a.swift"])
    }

    @Test(arguments: ["status500", "status404", "offline"])
    func aRealFailureKeepsItsErrorAndRetry(chat: String) async {
        store.selectedThreadId = chat
        await store.refreshDiff(threadId: chat)
        #expect(store.panelDiffFailed && !store.panelDiffLoading)
    }
}

/// The host: the id of the chat says how it answers.
private final class ChangesStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url?.path ?? ""
        if path.contains("offline") { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        let status = path.contains("status404") ? 404 : path.contains("status500") ? 500 : 200
        let diff = #"[{"path":"a.swift","status":"modified","added":1,"removed":0,"hunks":[]}]"#
        let body = status != 200 ? "thread not found" : path.hasSuffix("/diff") ? diff : "[]"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
