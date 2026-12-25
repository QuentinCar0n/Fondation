@testable import FondationKit
import Foundation
import Testing

/// Text written outside the composer is kept until the host has it (#16).
extension ChatReliabilityClientTests {
    private func outbox() -> MessageOutbox {
        let id = UUID().uuidString
        return MessageOutbox(storeKey: "w", disk: DeviceStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent("writers-\(id)"),
                                                              earlier: UserDefaults(suiteName: "writers-\(id)")!))
    }

    @Test func aCommentWrittenOfflineWaitsThenLeavesOnce() async {
        let s = store(), box = outbox()
        s.selectedThreadId = "t1"
        s.isConnected = false
        ChatReliabilityStub.reset { r in r.path == "/api/dispatch" ? (200, Data("{}".utf8)) : (404, Data()) }
        #expect(s.sendThroughOutbox("  \n", outbox: box) == nil)
        await s.sendThroughOutbox("rename this", outbox: box)?.value
        #expect(box.messages(for: "t1").map(\.text) == ["rename this"] && box.holdsUnsent("t1"))
        #expect(Self.dispatched().isEmpty)
        s.isConnected = true
        await box.flush(host: s)
        #expect(!box.has("t1") && !box.holdsUnsent("t1"))
        let sent = Self.dispatched()
        #expect(sent.count == 1 && sent[0]["text"] as? String == "rename this")
        #expect(!(sent[0]["provider_instance_id"] is String), "the chat keeps its provider")
        #expect(!(sent[0]["runtime_mode"] is String), "and its permission mode")
    }

    private func question(_ more: [String: Any] = [:]) -> TimelinePage {
        var item = Self.itemJSON("q", ordinal: 1)
        item["kind"] = (["type": "user_input_request", "request_id": "q1"] as [String: Any]).merging(more) { $1 }
        return Self.page("t1", [item])
    }

    @Test func aReplyFromANotificationIsAMessageOrTheAnswerToTheOpenQuestion() {
        let choice: [String: Any] = ["id": "i", "question": "Which one?", "options": [], "allow_custom_answer": false]
        let free: [String: Any] = ["id": "i", "question": "Which one?", "options": []]
        #expect(NotificationReply.of(page: Self.page("t1", []), awaitsInput: true) == .message)
        #expect(NotificationReply.of(page: question(), awaitsInput: true) == .answer(requestId: "q1"))
        #expect(NotificationReply.of(page: question(["questions": [free]]), awaitsInput: true) == .answer(requestId: "q1"))
        #expect(NotificationReply.of(page: question(["answer": "blue"]), awaitsInput: false) == .message)
        #expect(NotificationReply.of(page: question(["questions": [free, free]]), awaitsInput: true) == .message)
        #expect(NotificationReply.of(page: question(["questions": [choice]]), awaitsInput: true) == .refused)
        #expect(NotificationReply.of(page: nil, awaitsInput: true) == .draft)
        #expect(NotificationReply.of(page: nil, awaitsInput: false) == .message)
    }

    @Test func aWaitingMessageNamesItsFiles() {
        func line(_ names: [String]) -> String? {
            OutboxMessage(threadId: "t", text: "", attachments: names.map { AssetRef(hashBlake3: $0, filename: $0, mime: "image/png", sizeBytes: 1) }).filesLine
        }
        #expect(line([]) == nil && line(["a.png"]) == "a.png" && line(["a.png", "b.png"]) == "2 files")
    }
}
