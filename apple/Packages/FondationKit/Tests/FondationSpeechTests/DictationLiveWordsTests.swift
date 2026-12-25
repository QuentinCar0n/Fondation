import Foundation
import Testing
@testable import FondationSpeech

/// #18: the words shown while the person speaks are never taken back with nothing in their place.
@MainActor @Suite(.serialized)
struct DictationLiveWordsTests {
    /// Loud, then too soft to be sent to an engine, then loud again.
    private static let soft = DictationNoLossTests.speech([0.1, 0.005, 0.3])
    /// Three seconds: the engine only gets them at the stop.
    private static let short = Array(DictationNoLossTests.speech([0.1]).prefix(3 * 24_000))

    /// Apple live hears `words`. `engine`: the chosen one, Apple when nil.
    private func staged(_ samples: [Float], live words: [TimedWord], engine: ScriptedEngine?) -> StagedTake {
        StagedTake(samples, apple: true) {
            $0.liveEngine = { ScriptedLive(words, stopsAt: 60, onUpdate: $0) }
            if let engine { $0.segmentEngines = [engine] }
        }
    }

    // MARK: A stretch too soft to be sent

    @Test func softWordsStayDuringTheTakeAndInItsText() async throws {
        let live = [TimedWord(text: "One.", start: 0.2, end: 7), TimedWord(text: "softly", start: 8.2, end: 9)]
        let take = staged(Self.soft, live: live, engine: ScriptedEngine())
        defer { take.clean() }
        take.start(.local)
        try await take.wait("every word while it records") { take.session.phase == .recording && take.session.text == "One. Softly Two." }
        #expect(try await take.stop() == "One. Softly Two.")
        #expect(take.kept?.state == .transcribed && take.kept?.text == "One. Softly Two.")
    }

    /// It is done with its live words: no retry asks for it, and the words found later go after them.
    @Test func aSoftStretchIsDoneWithItsWords() async throws {
        let live = [TimedWord(text: "One.", start: 0.2, end: 7), TimedWord(text: "softly", start: 8.2, end: 9)]
        let engine = ScriptedEngine(online: false)
        let take = staged(Self.soft, live: live, engine: engine)
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        let text = try await take.stop()
        #expect(text == "One. Softly")
        let pieces = try #require(take.kept?.pieces)
        #expect(pieces.prefix(2).map(\.text) == ["One.", "Softly"])
        #expect(pieces.prefix(2).allSatisfy { $0.state == .done && $0.handedOver })
        #expect(take.kept?.missingPieces.count == 1)

        engine.online = true
        #expect(try await take.retry(engine) == "Two.")
        let found = try #require(take.kept)
        #expect(DictationMerge.insert(found, into: text) == "One. Softly Two.")
    }

    @Test func aSoftStretchNeverShowsAWordTwice() {
        let placed = TimedWord(text: "softly", start: 8, end: 8.5)
        let guess = TimedWord(text: "one", start: 9, end: 9) // the older recognizer, before the end of the take
        let across = TimedWord(text: "two", start: 10, end: 10.6)
        let words = [placed, guess, across]
        #expect(TranscriptText.quiet(words, until: 10.3, next: "Two. Three.") == [placed], "the engine wrote it already")
        #expect(TranscriptText.quiet(words, until: 10.3, next: "Three.") == [placed, across])
        #expect(TranscriptText.quiet(words, until: 10.3, next: nil) == [placed, across])
    }

    // MARK: An engine that finds nothing

    @Test func anEmptyAnswerAtTheStopKeepsTheLiveWords() async throws {
        let engine = ScriptedEngine(answer: { _ in "" })
        let take = staged(Self.short, live: [TimedWord(text: "One.", start: 0.2, end: 2.5)], engine: engine)
        defer { take.clean() }
        take.start(.local)
        try await take.wait("live words") { take.session.phase == .recording && take.session.text == "One." }
        #expect(engine.tried == 0)
        let text = try await take.stop()
        #expect(engine.tried == 1)
        #expect(text == "One." && take.session.error == nil)
        #expect(take.kept?.state == .transcribed)
    }

    // MARK: A phrase that Whisper also invents

    /// Apple invents nothing, and with Whisper the live words say the same: someone said it.
    @Test(arguments: [DictationEngineKind.apple, .local])
    func aTakeThatOnlySaysThankYouIsKept(_ kind: DictationEngineKind) async throws {
        let whisper = ScriptedEngine(answer: { _ in "Thank you." })
        let take = staged(Self.short, live: [TimedWord(text: "Thank you.", start: 0.2, end: 2.5)], engine: kind == .local ? whisper : nil)
        defer { take.clean() }
        take.start(kind)
        try await take.wait("live words") { take.session.phase == .recording && take.session.text == "Thank you." }
        let text = try await take.stop()
        #expect(text == "Thank you." && take.session.error == nil)
        #expect(take.kept?.state == .transcribed)
    }
}
