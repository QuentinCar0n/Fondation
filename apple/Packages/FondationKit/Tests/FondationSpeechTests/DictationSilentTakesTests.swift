import Foundation
import Testing
@testable import FondationSpeech

/// #18: a take started by mistake, where nothing was heard, is told apart from one whose words are still to find.
@MainActor @Suite(.serialized)
struct DictationSilentTakesTests {
    private static let silence = [Float](repeating: 0, count: 3 * 24_000)
    private static let sound = Array(DictationNoLossTests.speech([0.1]).prefix(3 * 24_000))

    /// The whole take of `samples`. `engine`: the chosen one, Apple when nil.
    private func staged(_ samples: [Float], engine: ScriptedEngine?, live words: [TimedWord] = []) async throws -> StagedTake {
        let take = StagedTake(samples, apple: true) {
            $0.liveEngine = { ScriptedLive(words, stopsAt: 60, onUpdate: $0) }
            if let engine { $0.segmentEngines = [engine] }
        }
        take.start(engine?.kind ?? .apple)
        try await take.record()
        try await take.stop()
        return take
    }

    @Test(arguments: [DictationEngineKind.apple, .local])
    func aTakeWithNoSoundHeardNothing(_ kind: DictationEngineKind) async throws {
        let take = try await staged(Self.silence, engine: kind == .local ? ScriptedEngine() : nil)
        defer { take.clean() }
        #expect(take.session.error == .noSpeech)
        #expect(take.kept?.heardNothing == true)
    }

    /// No engine answered, or the one that did found no word: there was a sound, and only the person can tell.
    @Test(arguments: [false, true])
    func aSoundIsNeverNothing(online: Bool) async throws {
        let take = try await staged(Self.sound, engine: ScriptedEngine(online: online, answer: { _ in "" }))
        defer { take.clean() }
        #expect(take.session.error == .transcriptionFailed)
        #expect(take.kept?.state == .failed)
        #expect(take.kept?.heardNothing == false)
    }

    /// Too soft for the engine, heard by Apple live: a take with words.
    @Test func aWordInALowVoiceIsNotNothing() async throws {
        let take = try await staged(Self.silence, engine: ScriptedEngine(), live: [TimedWord(text: "softly", start: 0.5, end: 1)])
        defer { take.clean() }
        #expect(take.text == "Softly")
        #expect(take.kept?.state == .transcribed)
        #expect(take.kept?.heardNothing == false)
    }

    @Test func anOldManifestIsNotSilent() throws {
        let old = """
        {"id":"\(UUID().uuidString)","createdAt":"2026-12-22T10:00:00Z","updatedAt":"2026-12-22T10:00:00Z",
         "language":"en","state":"failed","attempts":1,"lastError":"no-speech","seconds":3}
        """
        let r = try DictationJournal.decoder.decode(DictationRecording.self, from: Data(old.utf8))
        #expect(r.silent == nil && !r.heardNothing)
    }

    @Test func onlyTheOldSilentTakesGo() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-silent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root), day = 86_400.0
        func take(days: Double, silent: Bool?) -> UUID {
            var r = DictationRecording(createdAt: Date().addingTimeInterval(-days * day), originKey: "t", originLabel: nil, language: .en)
            r.state = .failed; r.lastError = "no-speech"; r.silent = silent
            journal.write(r)
            return r.id
        }
        let old = take(days: 4, silent: true), recent = take(days: 2, silent: true), noise = take(days: 4, silent: nil)
        journal.removeSilent(olderThan: 3 * day)
        #expect(Set(journal.pending().map(\.id)) == [recent, noise])
        #expect(journal.recording(old) == nil)
        // An engine found words in it after all.
        journal.markTranscribed(recent, text: "Hello")
        #expect(journal.recording(recent)?.heardNothing == false)
    }
}
