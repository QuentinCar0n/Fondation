import Foundation
import Testing
@testable import FondationKit

/// A change asked for an artifact (#31) keeps its artifact as a chip wherever its words go back to a field,
/// and never shows the line that the agent reads.
@MainActor
struct ArtifactDraftLinkTests {
    private let line = "[Artifact art_1, version 3, \"Focus this week\"]"
    private var sent: String { "Make the bars weekly.\n\n" + line }
    private let disk = DeviceStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent("links-\(UUID().uuidString)"),
                                   earlier: UserDefaults(suiteName: "links-\(UUID().uuidString)")!)

    private func open() -> (drafts: ComposerDraftStore, outbox: MessageOutbox) {
        let drafts = ComposerDraftStore(disk: disk)
        return (drafts, MessageOutbox(storeKey: "t", disk: disk, links: drafts.artifacts))
    }

    @Test func aMessageBackInAFieldIsItsWordsAndAnArtifact() {
        let links = open().drafts.artifacts
        #expect(links.take(sent, for: "A") == "Make the bars weekly.")
        #expect(links.reference("A") == ArtifactReference(id: "art_1", version: 3, title: "Focus this week"))
        #expect(links.reference("B") == nil)
        #expect(links.message("Make them daily.", for: "A") == "Make them daily.\n\n" + line)
        // After a kill too.
        #expect(open().drafts.artifacts.reference("A")?.id == "art_1")
        // Words without an artifact leave the one of the draft where it is.
        #expect(links.take("and thinner", for: "A") == "and thinner")
        #expect(links.reference("A")?.id == "art_1")
    }

    @Test func messagesJoinedInOneTextLoseEveryLine() {
        let (reference, words) = ArtifactReference.takeOut(sent + "\n\nShorter title.\n\n[Artifact art_2, version 1, \"Sleep\"]\n\nmy draft")
        #expect(words == "Make the bars weekly.\n\nShorter title.\n\nmy draft")
        #expect(reference?.id == "art_2")
        #expect(ArtifactReference.takeOut("[Artifact of the week]\nplain").words == "[Artifact of the week]\nplain")
    }

    @Test func theDraftLeavesWithItsArtifactOnce() {
        let (drafts, outbox) = open()
        _ = drafts.artifacts.take(sent, for: "A")
        outbox.add(OutboxMessage(threadId: "A", text: "Make them daily."), from: "A", connected: false)
        #expect(outbox.messages.map(\.text) == ["Make them daily.\n\n" + line])
        #expect(drafts.artifacts.reference("A") == nil)
        outbox.add(OutboxMessage(threadId: "A", text: "Thanks"), from: "A", connected: false)
        #expect(outbox.messages.last?.text == "Thanks")
    }

    @Test func editOnAnUnsentMessageGivesTheChipBack() {
        let (drafts, outbox) = open()
        let m = OutboxMessage(threadId: "A", text: sent)
        outbox.add(m, connected: false)
        #expect(outbox.take(m.id, into: "A")?.text == "Make the bars weekly.")
        #expect(drafts.artifacts.reference("A")?.version == 3)
    }

    @Test func aRefusedMessageGivesTheChipBack() {
        let (drafts, outbox) = open()
        outbox.reject("A", RejectedMessage(text: sent, reason: "No"))
        #expect(outbox.takeRejected("A", into: "A")?.text == "Make the bars weekly.")
        #expect(drafts.artifacts.reference("A")?.id == "art_1")
    }

    @Test func theEditOfAQueuedMessageHasItsOwnChip() {
        let drafts = open().drafts, key = ComposerDraftStore.editKey("run_1")
        #expect(drafts.editText("run_1", original: sent) == "Make the bars weekly.")
        #expect(drafts.artifacts.reference(key)?.id == "art_1" && drafts.artifacts.reference("A") == nil)
        // The person removed the chip, then came back to the edit: it stays removed.
        drafts.save(key, .init(text: "Make them daily."))
        drafts.artifacts.set(nil, for: key)
        #expect(drafts.editText("run_1", original: sent) == "Make them daily.")
        #expect(drafts.artifacts.reference(key) == nil)
        drafts.dropEdit("run_1")
        #expect(drafts.artifacts.reference(key) == nil)
    }

    @Test func anEditOfAMessageThatStartedGoesToTheDraftWithItsChip() {
        let drafts = open().drafts, key = ComposerDraftStore.editKey("run_1")
        drafts.save(key, .init(text: drafts.editText("run_1", original: sent)))
        #expect(!drafts.giveBackEdit("run_1", original: sent, to: "A")) // nothing was changed
        #expect(drafts.artifacts.reference("A") == nil)
        _ = drafts.editText("run_1", original: sent)
        drafts.save(key, .init(text: "Make them daily."))
        #expect(drafts.giveBackEdit("run_1", original: sent, to: "A"))
        #expect(drafts.draft("A")?.text == "Make them daily.")
        #expect(drafts.artifacts.reference("A")?.id == "art_1" && drafts.artifacts.reference(key) == nil)
    }
}
