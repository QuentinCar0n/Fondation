@testable import FondationKit
import FondationSpeech
import Foundation
import Testing

/// Which saved dictations the composer offers, and the draft that gets the words a retry finds (#18).
@MainActor
struct DictationSavedTakesTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("saved-takes-\(UUID().uuidString)", isDirectory: true)
    private let takes: DictationDraftTakes
    private let one = DictationPiece(start: 0, end: 0.5, text: "One.", state: .done, handedOver: true)
    private let hole = DictationPiece(start: 0.5, end: 1, state: .missing)

    init() throws {
        takes = DictationDraftTakes(journal: DictationJournal(root: root), defaults: try #require(UserDefaults(suiteName: root.lastPathComponent)))
    }

    /// A take of one second for the chat A, as the app leaves it on the disk.
    private func take(_ state: DictationRecording.State, text: String? = nil, pieces: [DictationPiece]? = nil, minutesAgo: Double = 1) throws -> UUID {
        var r = DictationRecording(createdAt: Date().addingTimeInterval(-minutesAgo * 60), originKey: "A", originLabel: "Chat A", language: .en)
        r.state = state
        r.text = text
        r.pieces = pieces
        if state == .transcribed { r.transcribedAt = r.createdAt } else { r.lastError = pieces == nil ? "transcription-failed" : "partial" }
        let folder = root.appendingPathComponent(r.id.uuidString, isDirectory: true), encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encoder.encode(r).write(to: folder.appendingPathComponent("manifest.json"))
        try Data(count: 32_000).write(to: folder.appendingPathComponent("part-0000.pcm"))
        return r.id
    }

    private func onDisk(_ id: UUID) throws -> DictationRecording { try #require(takes.journal.recording(id)) }

    @Test func aTakeWithNoDraftIsOfferedTheOldestFirst() throws {
        let new = try take(.failed, minutesAgo: 1), old = try take(.transcribed, text: "Hello", minutesAgo: 9)
        #expect(takes.toOffer().map(\.id) == [old, new])
        #expect(takes.toOffer(except: old).map(\.id) == [new], "the take in progress says nothing")
    }

    /// "Retry" after the words arrived put them a second time in the draft.
    @Test func aTakeWhoseWordsAreAllInADraftIsNotAddedAgain() throws {
        let id = try take(.transcribed, text: "Hello")
        #expect(try !takes.holdsAll(of: onDisk(id)))
        takes.hold(id, in: "A")
        #expect(try takes.holdsAll(of: onDisk(id)))
        #expect(takes.toOffer().isEmpty)
        takes.move(from: "A", to: DictationDraftTakes.message("run_1"))
        #expect(try takes.holdsAll(of: onDisk(id)), "a message holds them too")
    }

    @Test func aDraftThatMissesWordsStillOffersItsTake() throws {
        let id = try take(.failed, text: "One.", pieces: [one, hole])
        takes.hold(id, in: "A")
        #expect(try !takes.holdsAll(of: onDisk(id)))
        #expect(takes.toOffer().map(\.id) == [id])
        // Nothing can join a message on its way. Once the host has it, the words still missing are offered again.
        takes.move(from: "A", to: DictationDraftTakes.message("run_1"))
        #expect(takes.toOffer().isEmpty)
        takes.confirm(DictationDraftTakes.message("run_1"))
        #expect(takes.toOffer().map(\.id) == [id])
    }

    /// The app ended between the retry that found the last words and the draft.
    @Test func wordsFoundButNeverGivenAreOffered() throws {
        let id = try take(.failed, text: "One.", pieces: [one, hole])
        takes.hold(id, in: "A")
        let two = DictationPiece(start: 0.5, end: 1, text: "Two.", state: .done)
        takes.journal.update(id) { [one] in
            $0.pieces = [one, two]
            $0.deliveredAt = Date().addingTimeInterval(-60)
        }
        takes.journal.markTranscribed(id, text: "Two.")
        #expect(takes.toOffer().map(\.id) == [id])
        takes.journal.update(id) { $0.deliveredAt = Date().addingTimeInterval(1) } // the draft has them
        #expect(takes.toOffer().isEmpty)
    }

    @Test func theWordsFoundGoToTheDraftThatHoldsTheTake() throws {
        let id = try take(.failed, text: "One.", pieces: [one, hole])
        #expect(try takes.draftKey(of: onDisk(id)) == "A")
        takes.hold(id, in: "queued:run_1") // dictated in a queued message edited in the chat A
        #expect(try takes.draftKey(of: onDisk(id)) == "queued:run_1")
        _ = takes.setAside("queued:run_1") // that message left
        #expect(try takes.draftKey(of: onDisk(id)) == "A")
    }

    /// The field of the Mac empties for many reasons. Only a draft the person clears throws its audio away.
    @Test func onlyADraftClearedByHandLosesItsAudio() throws {
        let drafts = ComposerDraftStore(disk: DeviceStore(folder: root, earlier: nil))
        let hello = try take(.transcribed, text: "Hello"), refused = try take(.transcribed, text: "Refused")
        func field(of key: String, from old: String, to new: String) {
            if drafts.wasCleared(key, from: old, to: new) { takes.confirm(key) }
        }
        drafts.save("A", .init(text: "Hello"))
        takes.hold(hello, in: "A")
        takes.hold(refused, in: "B") // the host gave an answer back, its text waits for the chat B to open
        field(of: "B", from: "Hello", to: "") // the chat B opens, or a queued edit closes in it
        #expect(takes.journal.recording(refused) != nil)
        takes.move(from: "A", to: "stash:1")
        field(of: "A", from: "Hello", to: "") // put aside, with its take
        #expect(takes.journal.recording(hello) != nil)
        takes.move(from: "stash:1", to: "A")
        field(of: "A", from: "Hello", to: "Hell")
        #expect(takes.journal.recording(hello) != nil)
        field(of: "A", from: "Hell", to: "")
        #expect(takes.journal.recording(hello) == nil)
        // The store keeps no draft of blanks: the step to a space is the last one it can tell.
        let padded = try take(.transcribed, text: "Hello")
        drafts.save("C", .init(text: " Hello"))
        takes.hold(padded, in: "C")
        field(of: "C", from: " Hello", to: " ")
        #expect(takes.journal.recording(padded) == nil)
    }

    @Test func onlyTheHostSaysThatAChatIsGone() {
        func gone(known: Bool = false, _ status: Int, _ body: String) -> Bool { DictationDraftTakes.chatIsGone(known: known, status: status, body: body) }
        #expect(gone(404, "thread not found: thr_1"))
        #expect(!gone(known: true, 404, "thread not found: thr_1"), "settled, on screen or being created")
        #expect(!gone(404, "database is locked"))
        #expect(!gone(0, "The network connection was lost."))
        #expect(!gone(200, "{}"))
    }
}
