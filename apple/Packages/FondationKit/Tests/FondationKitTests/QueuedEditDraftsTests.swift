@testable import FondationKit
import Foundation
import Testing

/// A queued message being edited and the draft of its chat never write over each other (#16).
@MainActor
struct QueuedEditDraftsTests {
    private let store = ComposerDraftStore(disk: DeviceStore(folder: FileManager.default.temporaryDirectory
        .appendingPathComponent("edits-\(UUID().uuidString)"), earlier: UserDefaults(suiteName: "edits-\(UUID().uuidString)")!))

    /// Edit in chat A, then chat B opens: its field is the draft of B, never the message of A.
    @Test func anEditBelongsToItsChatOnly() {
        let edit = (threadId: "A", runId: "run_1")
        #expect(ComposerDraftStore.composerKey(chat: "A", editing: edit) == "queued:run_1")
        #expect(ComposerDraftStore.composerKey(chat: "B", editing: edit) == "B")
        #expect(ComposerDraftStore.composerKey(chat: ComposerDraftStore.newThreadKey, editing: edit) == ComposerDraftStore.newThreadKey)
        #expect(ComposerDraftStore.composerKey(chat: "A", editing: nil) == "A")
    }

    @Test func aSavedOrCancelledEditLeavesTheDraftOfTheChat() {
        store.save("A", .init(text: "my draft"))
        store.save(ComposerDraftStore.editKey("run_1"), .init(text: "edited"))
        store.dropEdit("run_1")
        #expect(store.draft("A")?.text == "my draft")
        #expect(store.draft(ComposerDraftStore.editKey("run_1")) == nil)
    }

    @Test func anEditOfAMessageThatStartedGoesToTheDraft() {
        store.save("A", .init(text: "my draft"))
        store.save(ComposerDraftStore.editKey("run_1"), .init(text: "edited"))
        #expect(store.giveBackEdit("run_1", original: "first text", to: "A"))
        #expect(store.draft("A")?.text == "edited\n\nmy draft")
        #expect(store.draft(ComposerDraftStore.editKey("run_1")) == nil)
        // Nothing was changed: nothing to give back.
        store.save(ComposerDraftStore.editKey("run_2"), .init(text: "same "))
        #expect(!store.giveBackEdit("run_2", original: "same", to: "B"))
        #expect(store.draft("B") == nil)
    }
}
