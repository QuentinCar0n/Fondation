import XCTest
import FondationKit
@testable import FondationMobile

/// Issue #16: what the iPhone composer sends is on the device first, and its words always have a way back.
@MainActor
final class MobileMessageSendTests: XCTestCase {
    /// No engine answers there: every test is offline.
    private let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
    private let project = "prj_test_send"
    private var draft: String { MobileVoiceKey.draft(project) }

    override func setUp() async throws { clean() }
    override func tearDown() async throws { clean() }

    private func clean() {
        for m in MessageOutbox.shared.messages where m.create?.projectId == project { MessageOutbox.shared.take(m.id) }
        ComposerDraftStore.shared.save(draft, .init(text: ""))
        MobilePendingTasks.shared.saveDraft(projectId: project, text: "")
    }

    private func firstMessage(_ text: String) -> OutboxMessage {
        var m = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: text)
        m.create = .init(projectId: project, title: text, provider: "claude-default")
        return m
    }

    func testAFirstMessageSentOfflineIsKeptAndItsChatOpens() {
        let m = firstMessage("Offline words")
        MobileMessageSend.send(m, store: store, from: draft, inPlace: true)
        let kept = MessageOutbox.shared.messages(for: m.threadId)
        XCTAssertEqual(kept.map(\.text), ["Offline words"])
        XCTAssertEqual(kept.first?.sendState, .queued)
        XCTAssertEqual(kept.first?.runId, m.runId)
        XCTAssertEqual(store.selectedThreadId, m.threadId)
        XCTAssertTrue(store.isCreating(m.threadId))
    }

    /// The chat opens inside the send. The draft it came from must be gone by then, words and files: they
    /// came back in the composer of the new chat, one tap away from a second send.
    func testTheDraftOfASentFirstMessageDoesNotComeBack() throws {
        let file = try JSONDecoder().decode(AssetRef.self, from: Data(#"{"hash_blake3":"h","filename":"a.txt","mime":"text/plain","size_bytes":1}"#.utf8))
        MobilePendingTasks.shared.saveDraft(projectId: project, text: "Sent words")
        ComposerDraftStore.shared.save(draft, .init(text: "", attachments: [file]))
        MobileMessageSend.send(firstMessage("Sent words"), store: store, from: draft, inPlace: true)
        XCTAssertNil(MobilePendingTasks.shared.draftText(projectId: project))
        XCTAssertEqual(ComposerDraftStore.shared.draft(draft)?.attachments ?? [], [])
    }

    /// An app killed between the message and the end of its draft (#16): the message names the drafts it took, words and
    /// files, and the next launch drops them. A draft without a message stays.
    func testADraftWhoseMessageIsInTheOutboxIsDroppedAtTheNextLaunch() throws {
        let file = try JSONDecoder().decode(AssetRef.self, from: Data(#"{"hash_blake3":"h","filename":"a.txt","mime":"text/plain","size_bytes":1}"#.utf8))
        MobilePendingTasks.shared.saveDraft(projectId: project, text: "Sent words")
        ComposerDraftStore.shared.save(draft, .init(text: "", attachments: [file]))
        let words = try XCTUnwrap(MobilePendingTasks.shared.draftId(projectId: project))
        let m = firstMessage("Sent words")
        MobileMessageSend.send(m, store: store, from: draft, inPlace: true)
        let ids = MessageOutbox.shared.messages(for: m.threadId).first?.draftIds ?? []
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(ids.contains(words))

        let disk = DeviceStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent("pending-\(UUID().uuidString)"), earlier: nil)
        let killed = MobilePendingTasks(disk: disk, sent: [])
        killed.saveDraft(projectId: "sent", text: "Sent words")
        killed.saveDraft(projectId: "kept", text: "Kept words")
        let next = MobilePendingTasks(disk: disk, sent: [try XCTUnwrap(killed.draftId(projectId: "sent"))])
        XCTAssertNil(next.draftText(projectId: "sent"))
        XCTAssertEqual(next.draftText(projectId: "kept"), "Kept words")
        XCTAssertNil(MobilePendingTasks(disk: disk, sent: []).draftText(projectId: "sent"))
    }

    func testEditingItGivesItsWordsBackToTheNewChat() throws {
        let m = firstMessage("Words to keep")
        MobileMessageSend.send(m, store: store, from: draft, inPlace: true)
        MobilePendingTasks.shared.saveDraft(projectId: project, text: "typed since")
        XCTAssertTrue(MobileMessageSend.closeUncreated(m, store: store, edit: true))
        XCTAssertEqual(MobilePendingTasks.shared.draftText(projectId: project), "Words to keep\n\ntyped since")
        XCTAssertFalse(MessageOutbox.shared.has(m.threadId))
        XCTAssertFalse(store.isCreating(m.threadId))
    }

    func testDeletingItKeepsTheWordsTypedAfterIt() {
        let m = firstMessage("first")
        MobileMessageSend.send(m, store: store, from: draft, inPlace: true)
        MobileMessageSend.send(OutboxMessage(threadId: m.threadId, text: "second"), store: store, from: m.threadId, inPlace: true)
        XCTAssertTrue(MobileMessageSend.closeUncreated(m, store: store, edit: false))
        XCTAssertEqual(MobilePendingTasks.shared.draftText(projectId: project), "second")
        XCTAssertFalse(MessageOutbox.shared.has(m.threadId))
    }
}
