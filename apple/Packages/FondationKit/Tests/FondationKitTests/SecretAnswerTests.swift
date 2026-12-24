import Foundation
import Testing
@testable import FondationKit

/// #2: what a person types on a secret card stays there until the daemon has taken it. Test values only.
@MainActor
@Suite(.serialized)
struct SecretAnswerTests {
    private func store(_ handler: @escaping (SecretAnswerStub.Sent) -> (Int, Data)?) -> FondationStoreViewModel {
        SecretAnswerStub.reset(handler)
        let s = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SecretAnswerStub.self]
        s.session = URLSession(configuration: cfg)
        return s
    }

    private func callbacks(_ s: FondationStoreViewModel) -> TurnItemCallbacks { MainChatRequestCard.callbacks(s, threadId: "t1") }

    @Test func aValueStaysOnTheCardWhenTheMacDoesNotAnswer() async {
        var up = false
        let s = store { _ in up ? (200, Data(#"{"ok":true}"#.utf8)) : nil }
        let draft = SecretAnswerDraft()
        draft.values[""] = "fake-token"
        await draft.save("sec_1", with: callbacks(s))
        #expect(draft.values == ["": "fake-token"])
        #expect(!draft.sending)
        #expect(draft.failure == "Couldn't save. Try again.")
        #expect(draft.outcome == nil)

        up = true
        await draft.save("sec_1", with: callbacks(s))
        #expect(draft.values.isEmpty && draft.failure == nil && draft.outcome == "saved")
        let last = SecretAnswerStub.sent().last { $0.path.hasSuffix("/secret") }
        let body = String(decoding: last?.body ?? Data(), as: UTF8.self)
        #expect(last?.path == "/api/threads/t1/requests/sec_1/secret" && body.contains(#""secret":"fake-token""#))
    }

    @Test func severalValuesStayWhenTheDaemonRefusesThem() async throws {
        let s = store { sent in sent.path.hasSuffix("/secret") ? (409, Data(#"{"reason":"fields_mismatch"}"#.utf8)) : (404, Data()) }
        let draft = SecretAnswerDraft()
        draft.values = ["username": "quill", "password": "fake-pass"]
        await draft.save("sec_2", with: callbacks(s))
        #expect(draft.values == ["username": "quill", "password": "fake-pass"])
        #expect(draft.failure != nil && !draft.sending)
        let body = try #require(SecretAnswerStub.sent().first { $0.path.hasSuffix("/secret") }?.body)
        let answer = try #require((JSONSerialization.jsonObject(with: body) as? [String: Any])?["answer"] as? [String: Any])
        #expect(answer["values"] as? [String: String] == ["username": "quill", "password": "fake-pass"])
        // The request is over: nothing typed stays.
        draft.clear()
        #expect(draft.values.isEmpty && draft.failure == nil)
    }

    @Test func aRefusalThatDidNotArriveCanBeGivenAgain() async {
        var up = false
        let s = store { _ in up ? (200, Data("{}".utf8)) : nil }
        let draft = SecretAnswerDraft()
        await draft.decline("sec_3", with: callbacks(s))
        #expect(draft.failure == "Couldn't decline. Try again." && draft.outcome == nil && !draft.sending)
        up = true
        await draft.decline("sec_3", with: callbacks(s))
        #expect(draft.failure == nil && draft.outcome == "declined")
    }
}

/// Answers from `handler`; nil is a machine that does not answer.
private final class SecretAnswerStub: URLProtocol, @unchecked Sendable {
    typealias Sent = ChatReliabilityStub.Sent
    nonisolated(unsafe) static var handler: (Sent) -> (Int, Data)? = { _ in nil }
    nonisolated(unsafe) static var requests: [Sent] = []
    static let lock = NSLock()

    static func reset(_ handler: @escaping (Sent) -> (Int, Data)?) {
        lock.withLock { self.handler = handler; requests = [] }
    }

    static func sent() -> [Sent] { lock.withLock { requests } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let sent = Sent(method: request.httpMethod ?? "GET", path: request.url?.path ?? "", body: ChatReliabilityStub.body(of: request))
        let answer = Self.lock.withLock {
            Self.requests.append(sent)
            return Self.handler(sent)
        }
        guard let (code, data) = answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
