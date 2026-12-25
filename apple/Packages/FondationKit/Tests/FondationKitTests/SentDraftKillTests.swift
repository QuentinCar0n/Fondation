@testable import FondationKit
import Foundation
import Testing

/// An app killed at any moment of a send (#16): the words are in the draft or in the outbox, never in both and never
/// nowhere. A draft that stayed beside its message was one tap away from a second send.
@MainActor
struct SentDraftKillTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sent-\(UUID().uuidString)")
    private var disk: DeviceStore { DeviceStore(folder: folder, earlier: nil) }
    private let host = MessageOutboxTests.Host()
    private let file = AssetRef(hashBlake3: "h", filename: "f", mime: "m", sizeBytes: 1)

    /// A launch of the app, on what the last one left on the disk. The delayed write of a draft never comes by itself.
    private func launch() -> (drafts: ComposerDraftStore, outbox: MessageOutbox) {
        let drafts = ComposerDraftStore(disk: disk, writeDelay: .seconds(600), outboxKey: "t")
        return (drafts, MessageOutbox(storeKey: "t", disk: disk, drafts: drafts))
    }

    private var draftFile: URL { folder.appendingPathComponent("fondation.threadDrafts.v1.json") }

    @Test func killedBeforeTheOutboxTheWordsAreInTheDraft() {
        let app = launch()
        app.drafts.save("A", .init(text: "words", attachments: [file]))
        app.drafts.flush()
        let next = launch()
        #expect(next.drafts.draft("A")?.text == "words" && next.drafts.draft("A")?.attachments == [file])
        #expect(next.outbox.messages.isEmpty)
    }

    /// The state between the two writes: the message is on the disk, and the draft file is still the one before.
    @Test func killedBetweenTheOutboxAndTheDraftOnlyTheMessageIsLeft() async throws {
        let app = launch()
        app.drafts.save("A", .init(text: "wor"))
        app.drafts.save("B", .init(text: "another chat"))
        app.drafts.artifacts.set(ArtifactReference(id: "art_1", version: 1, title: "T"), for: "A")
        app.drafts.flush()
        let before = try Data(contentsOf: draftFile)
        app.drafts.save("A", .init(text: "words", attachments: [file])) // the last letters are not on the disk yet
        app.outbox.add(OutboxMessage(threadId: "A", text: "words", attachments: [file]), from: "A")
        try before.write(to: draftFile)

        let next = launch()
        #expect(next.drafts.draft("A") == nil && !next.drafts.hasDraft("A") && next.drafts.artifacts.reference("A") == nil)
        #expect(next.drafts.draft("B")?.text == "another chat")
        #expect(next.outbox.messages.map(\.threadId) == ["A"] && next.outbox.messages[0].text.hasPrefix("words"))
        await next.outbox.flush(host: host)
        #expect(host.ran.count == 1)
        let last = launch() // the message is gone: its draft must not be back
        #expect(last.drafts.draft("A") == nil && last.outbox.messages.isEmpty)
    }

    @Test func killedOnceTheHostHasItNothingIsLeft() async {
        let app = launch()
        app.drafts.save("A", .init(text: "words"))
        app.drafts.flush()
        app.outbox.add(OutboxMessage(threadId: "A", text: "words"), from: "A")
        // The disk as it is, without the repair of a launch: the draft is over before anything goes to the host.
        #expect(ComposerDraftStore(disk: disk).draft("A") == nil)
        await app.outbox.run("A", host: host)
        let next = launch()
        #expect(next.drafts.draft("A") == nil && next.outbox.messages.isEmpty && host.ran.map(\.text) == ["words"])
    }

    /// The host has it, its answer did not come back, and the app is killed: the message is sent again with the same ids.
    @Test func killedWhileTheAnswerIsOnItsWayItRunsOnce() async {
        let app = launch()
        app.drafts.save("A", .init(text: "words"))
        app.outbox.add(OutboxMessage(threadId: "A", text: "words"), from: "A")
        host.answers = [0]; host.lost = true
        await app.outbox.run("A", host: host)
        let next = launch()
        #expect(next.drafts.draft("A") == nil && next.outbox.messages.count == 1)
        await next.outbox.flush(host: host)
        #expect(host.ran.count == 1 && next.outbox.messages.isEmpty)
    }

    /// The same words typed again while the first message waits are a new draft.
    @Test func wordsTypedAfterTheSendStay() {
        let app = launch()
        app.drafts.save("A", .init(text: "ok"))
        app.outbox.add(OutboxMessage(threadId: "A", text: "ok"), from: "A", connected: false)
        app.drafts.save("A", .init(text: "ok"))
        app.drafts.flush()
        let next = launch()
        #expect(next.drafts.draft("A")?.text == "ok" && next.outbox.messages.count == 1)
    }

    /// A refused message is with the composer before it leaves the outbox, and a message taken back is on the disk as soon
    /// as the composer shows it.
    @Test func wordsThatComeBackAreNeverNowhere() async {
        final class Seen: @unchecked Sendable { var kept: String? }
        let app = launch(), seen = Seen(), disk = disk
        app.outbox.add(OutboxMessage(threadId: "A", text: "refused"), from: "A")
        host.answers = [400]
        host.onAnswer = { // the next change of the list is the message that leaves it
            withObservationTracking { _ = app.outbox.messages } onChange: {
                seen.kept = disk.read("t.rejected", as: [String: RejectedMessage].self)?["A"]?.text
            }
        }
        await app.outbox.run("A", host: host)
        #expect(seen.kept == "refused" && app.outbox.messages.isEmpty)
        let back = app.outbox.takeRejected("A", into: "A")
        app.drafts.save("A", .init(text: back?.text ?? ""))
        #expect(launch().drafts.draft("A")?.text == "refused")
    }

    /// Drafts of the version before have no id: they get one, so their send is safe too.
    @Test func aDraftOfTheVersionBeforeIsCoveredToo() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"A":{"text":"old words","attachments":[]}}"#.utf8).write(to: draftFile)
        let app = launch()
        let before = try Data(contentsOf: draftFile)
        app.outbox.add(OutboxMessage(threadId: "A", text: "old words"), from: "A")
        try before.write(to: draftFile)
        #expect(launch().drafts.draft("A") == nil)
    }
}
