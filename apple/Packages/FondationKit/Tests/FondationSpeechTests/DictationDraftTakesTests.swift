import Foundation
import Testing
@testable import FondationSpeech

/// #18: the audio of a take leaves the journal only when its words are sent, or thrown away on purpose.
@MainActor @Suite struct DictationDraftTakesTests {
    private let journal = DictationJournal(root: FileManager.default.temporaryDirectory
        .appendingPathComponent("takes-\(UUID().uuidString)", isDirectory: true))
    private let suite = "takes-\(UUID().uuidString)"

    private func takes() -> DictationDraftTakes { DictationDraftTakes(journal: journal, defaults: UserDefaults(suiteName: suite)!) }

    private func take(_ text: String?, pieces: [DictationPiece]? = nil) -> UUID {
        var r = DictationRecording(originKey: "t1", originLabel: "Chat", language: .en)
        r.state = pieces == nil ? .transcribed : .failed
        r.lastError = pieces == nil ? nil : "partial"
        r.text = text; r.pieces = pieces; r.handedBy = DictationProcess.id
        journal.write(r)
        return r.id
    }

    @Test func audioStaysUntilTheMessageIsSent() {
        let t = takes(), id = take("Hello")
        t.hold(id, in: "t1")
        t.move(from: "t1", to: DictationDraftTakes.message("run_1"))
        #expect(journal.recording(id) != nil)
        #expect(t.ids == [id])
        t.confirm(DictationDraftTakes.message("run_1"))
        #expect(journal.recording(id) == nil)
        #expect(t.ids.isEmpty)
    }

    @Test func aRefusedMessageGivesItsTakesBackToTheDraft() {
        let t = takes(), a = take("One"), b = take("Two")
        t.hold(a, in: "t1")
        t.move(from: "t1", to: DictationDraftTakes.message("run_1"))
        t.hold(b, in: "t1") // dictated while the first message was on its way
        t.move(from: DictationDraftTakes.message("run_1"), to: "t1")
        #expect(Set(t.held["t1"] ?? []) == [a, b])
        #expect(journal.pending().count == 2)
    }

    /// The version before kept the list in UserDefaults.
    @Test func theListOfTheVersionBeforeIsRead() throws {
        let id = take("Hello"), old = UserDefaults(suiteName: suite)!
        old.set(try JSONEncoder().encode(["t1": [id]]), forKey: "fondation.dictation.takesInDrafts")
        #expect(takes().held == ["t1": [id]])
        takes().confirm("t1")
        #expect(takes().held.isEmpty, "the old list does not come back")
    }

    /// A message on the disk says which takes it holds: they leave the draft it came from, and only that one keeps the others.
    @Test func theTakesOfAMessageBelongToIt() {
        let a = take("One"), b = take("Two"), key = DictationDraftTakes.message("run_1")
        let t = takes()
        t.hold(a, in: "t1"); t.hold(b, in: "t2")
        t.belong([a], to: key)
        #expect(t.held == [key: [a], "t2": [b]])
        #expect(takes().held == t.held)
        t.belong([], to: "t2")
        #expect(t.held["t2"] == [b])
    }

    /// A reply to an approval, a side question: the field empties before the host answers.
    @Test func theAudioOfADirectAnswerWaitsForTheHost() {
        let t = takes(), a = take("Yes"), b = take("No")
        t.hold(a, in: "t1")
        let refused = t.setAside("t1")
        t.confirm("t1") // the field is empty now
        #expect(journal.recording(a) != nil)
        #expect(t.onTheirWay == [a])
        t.settle(refused, delivered: false, backTo: "t1")
        #expect(t.held["t1"] == [a])
        #expect(t.onTheirWay.isEmpty)
        t.hold(b, in: "t2")
        t.settle(t.setAside("t2"), delivered: true, backTo: "t2")
        #expect(journal.recording(b) == nil)
        #expect(journal.recording(a) != nil)
    }

    @Test func theListSurvivesAKillAndAnEmptyDraftGivesItsTakesBack() {
        let kept = take("Kept"), lost = take("Lost")
        let first = takes()
        first.hold(kept, in: "t1"); first.hold(lost, in: "t2")
        let next = takes()
        #expect(next.ids == [kept, lost])
        next.reconcile { $0 == "t1" }
        #expect(next.ids == [kept])
        #expect(journal.recording(lost)?.text == "Lost")
    }

    /// Words missing in the middle: once the rest is sent, the audio stays and only the new words are added.
    @Test func aPartialTakeKeepsItsAudioAfterTheSend() {
        let id = take("One. Three.", pieces: [
            DictationPiece(start: 0, end: 1, text: "One.", state: .done, handedOver: true),
            DictationPiece(start: 1, end: 2, state: .missing),
            DictationPiece(start: 2, end: 3, text: "Three.", state: .done, handedOver: true),
        ])
        let t = takes()
        t.hold(id, in: "t1")
        t.confirm("t1")
        #expect(journal.recording(id)?.sentAt != nil)
    }

    /// A retry ended while the message with the first words was on its way: the words it found are in no draft yet.
    @Test func wordsFoundDuringTheSendStayInTheJournal() {
        let id = take("One.", pieces: [
            DictationPiece(start: 0, end: 1, text: "One.", state: .done, handedOver: true),
            DictationPiece(start: 1, end: 2, state: .missing),
        ])
        let t = takes()
        t.hold(id, in: "t1")
        journal.update(id) { $0.pieces?[1].text = "Two."; $0.pieces?[1].state = .done; $0.deliveredAt = .now - 5 }
        journal.markTranscribed(id, text: "One. Two.")
        t.confirm("t1")
        #expect(journal.recording(id)?.textToAdd == "Two.")
        t.hold(id, in: "t1")
        t.confirm("t1")
        #expect(journal.recording(id) == nil)
    }

    /// A noise in the middle: an engine answered, and there is no word to find in it. Nothing is left to transcribe.
    @Test func aTakeWithOnlyANoiseLeftGoesWithItsMessage() {
        let id = take("One.", pieces: [
            DictationPiece(start: 0, end: 1, text: "One.", state: .done, handedOver: true),
            DictationPiece(start: 1, end: 2, state: .silent),
        ])
        let t = takes()
        t.hold(id, in: "t1")
        t.confirm("t1")
        #expect(journal.recording(id) == nil)
    }

    @Test func theMacJournalHasItsOwnFolder() {
        let path = DictationJournal.appRoot(bundleId: "com.example.app").path
        #if os(macOS)
        #expect(path.hasSuffix("Application Support/com.example.app/Dictations"))
        #endif
        #expect(path.hasSuffix("/Dictations"))
    }
}
