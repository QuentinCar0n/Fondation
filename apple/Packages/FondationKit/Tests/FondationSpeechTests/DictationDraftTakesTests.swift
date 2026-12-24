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

    @Test func theMacJournalHasItsOwnFolder() {
        let path = DictationJournal.appRoot(bundleId: "com.example.app").path
        #if os(macOS)
        #expect(path.hasSuffix("Application Support/com.example.app/Dictations"))
        #endif
        #expect(path.hasSuffix("/Dictations"))
    }
}
