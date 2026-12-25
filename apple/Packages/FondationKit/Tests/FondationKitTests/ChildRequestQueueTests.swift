import Foundation
@testable import FondationKit
import Testing

/// One question of a sub-agent at a time in the parent chat (#12): no answer is lost, and none goes to
/// the wrong sub-agent.
struct ChildRequestQueueTests {
    private func ask(_ child: String, _ request: String) -> ChildRequestEntry {
        let item = FondationTimelineStyleTests.item(["type": "user_input_request", "request_id": request, "prompt": "Which?"], id: request)
        return ChildRequestEntry(threadId: child, title: child, item: item)
    }

    @Test func theNextQuestionComesAfterTheAnswer() {
        let (a, b) = (ask("a", "q1"), ask("b", "q2"))
        var queue = ChildRequestQueue()
        queue.take([a, b])
        #expect(queue.current == a && queue.place == "1 of 2")
        queue[text: a.id] = "QUIC"
        queue.end(a.id)
        #expect(queue.current == b && queue.place == nil)
        #expect(queue[text: b.id] == "", "the words typed for the first sub-agent are not in the field of the second")
        // A list the daemon wrote before it had the answer.
        queue.take([a, b])
        #expect(queue.current == b && queue.place == nil, "an answered question is not asked again")
        queue.end(b.id)
        #expect(queue.current == nil && queue.waiting.isEmpty)
    }

    @Test func aWithdrawnQuestionLeavesItsWordsBehind() {
        let (a, b) = (ask("a", "q1"), ask("b", "q2"))
        var queue = ChildRequestQueue()
        queue.take([a, b])
        queue[text: a.id] = "QUIC"
        queue.take([b])
        #expect(queue.current == b && queue[text: b.id] == "")
        // It comes back: the one on screen stays, and the words are still there.
        queue.take([a, b])
        #expect(queue.current == b && queue.place == "2 of 2")
        queue.end(b.id)
        #expect(queue.current == a && queue[text: a.id] == "QUIC")
    }

    @Test func aThirdQuestionDoesNotTakeThePlaceOfTheOneOnScreen() {
        let (a, b, c) = (ask("a", "q1"), ask("b", "q2"), ask("c", "q0"))
        var queue = ChildRequestQueue()
        queue.take([a, b])
        queue[text: a.id] = "QU"
        queue.take([c, a, b])
        #expect(queue.current == a && queue[text: a.id] == "QU" && queue.place == "2 of 3")
        queue.end(a.id)
        #expect(queue.current == c && queue.place == "1 of 2")
    }

    /// Two sub-agents can use the same id for their request.
    @Test func theSameRequestIdInTwoSubAgentsIsTwoQuestions() {
        let (a, b) = (ask("a", "q"), ask("b", "q"))
        var queue = ChildRequestQueue()
        queue.take([a, b])
        queue[text: a.id] = "QUIC"
        queue.end(a.id)
        #expect(queue.current == b && queue[text: b.id] == "")
    }

    @Test func aChoiceOfAFormStaysWithItsForm() {
        let (a, b) = (ask("a", "q1"), ask("b", "q2"))
        var queue = ChildRequestQueue()
        queue.take([a, b])
        queue[form: a.id] = ["where": PendingUserInputDraft()]
        queue.take([a, b, ask("c", "q3")])
        #expect(queue[form: a.id].keys.contains("where") && queue[form: b.id].isEmpty)
        queue.end(a.id)
        #expect(queue[form: a.id].isEmpty)
    }
}

/// Where the answers of the card go (#12). Nothing leaves this process: the daemon is a stub.
@MainActor
@Suite(.serialized)
struct ChildAnswerTests {
    private func entry(_ child: String, _ more: [String: Any] = [:]) -> ChildRequestEntry {
        let kind = ["type": "user_input_request", "request_id": "q", "prompt": "Which?", "options": ["QUIC", "WebSocket"]].merging(more) { $1 }
        return ChildRequestEntry(threadId: child, title: child, item: FondationTimelineStyleTests.item(kind, id: "q"))
    }

    private func makeStore(_ status: Int?) -> FondationStoreViewModel {
        ChildAnswerStub.reset(status)
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChildAnswerStub.self]
        store.session = URLSession(configuration: configuration)
        return store
    }

    /// The first is answered, and the second is on screen before the answer has left.
    @Test func eachAnswerGoesToTheSubAgentThatAsked() async {
        let store = makeStore(200)
        let (a, b) = (entry("a"), entry("b"))
        var queue = ChildRequestQueue()
        queue.take([a, b])
        queue.take([b])
        #expect(await ChildAnswer.send("QUIC", to: a, question: nil, store) == .sent)
        #expect(await ChildAnswer.send("WebSocket", to: b, question: nil, store) == .sent)
        #expect(ChildAnswerStub.answers() == ["a q QUIC", "b q WebSocket"])
    }

    /// The five ways an answer leaves the card, with the parent chat on screen: none goes there.
    @Test func everyWayToAnswerReachesTheSubAgentThatAsked() async {
        let store = makeStore(200)
        store.selectedThreadId = "parent"
        let one = UserInputQuestionDTO(id: "where", question: "Where?", options: [UserInputOptionDTO(label: "Staging", value: "Staging")])
        let listed: [String: Any] = ["dismissible": true, "questions": [["id": "where", "question": "Where?", "options": [["label": "Staging"]]]]]
        let several = entry("c", ["multi_select": true])
        guard case .form(let questions)? = ChildQuestion.of(several.item), let id = questions.first?.id else { Issue.record("not a form"); return }
        #expect(await ChildAnswer.send("QUIC", to: entry("a"), question: nil, store) == .sent)
        #expect(await ChildAnswer.send("Staging", to: entry("b", listed), question: one, store) == .sent)
        #expect(await ChildAnswer.send([id: .choices(["QUIC", "WebSocket"])], to: several, store) == .sent)
        #expect(await ChildAnswer.send(["where": .text("Staging")], to: entry("d", listed), store) == .sent)
        #expect(await ChildAnswer.dismiss(entry("e", listed), store) == .sent)
        #expect(ChildAnswerStub.answers() == ["a q QUIC", "b q where=Staging", "c q QUIC, WebSocket", "d q where=Staging", "e q dismissed"])
    }

    @Test func anAnswerThatDidNotArriveIsNotCountedAsSent() async {
        for status in [nil, 500] as [Int?] {
            let store = makeStore(status)
            #expect(await ChildAnswer.send("QUIC", to: entry("a"), question: nil, store) == .kept(nil))
            // The form of a plain question with several choices said that it was sent.
            let several = entry("a", ["multi_select": true])
            guard case .form(let questions)? = ChildQuestion.of(several.item), let id = questions.first?.id else { Issue.record("not a form"); return }
            #expect(await ChildAnswer.send([id: .choices(["QUIC"])], to: several, store) != .sent)
            #expect(await ChildAnswer.dismiss(several, store) != .sent)
        }
    }

    @Test func onlyAnOlderDaemonIsAskedForItsApprovalsAlone() {
        #expect(ChildRequestsAPI.asksOlderRoute(404) && ChildRequestsAPI.asksOlderRoute(405))
        #expect(!ChildRequestsAPI.asksOlderRoute(nil) && !ChildRequestsAPI.asksOlderRoute(500) && !ChildRequestsAPI.asksOlderRoute(200))
    }
}

private final class ChildAnswerStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var status: Int?
    nonisolated(unsafe) private static var bodies: [Data] = []

    static func reset(_ status: Int?) { lock.withLock { self.status = status; bodies = [] } }
    /// "thread request answer" of each answer that left, in order.
    static func answers() -> [String] {
        lock.withLock { bodies }.compactMap { body in
            guard let command = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["command"] as? [String: Any],
                  let type = command["type"] as? String, ["respond_user_input", "dismiss_user_input"].contains(type) else { return nil }
            let listed = (command["answers"] as? [String: Any])?.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
            let words = type == "dismiss_user_input" ? "dismissed" : listed ?? command["answer"] as? String ?? "?"
            return ["thread_id", "request_id"].map { command[$0] as? String ?? "?" }.joined(separator: " ") + " " + words
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = ChatReliabilityStub.body(of: request)
        let status = Self.lock.withLock { Self.bodies.append(body); return Self.status }
        guard let status, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
