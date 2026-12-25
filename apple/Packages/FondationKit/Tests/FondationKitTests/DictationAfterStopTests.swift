@testable import FondationKit
@testable import FondationSpeech
import Foundation
import Testing

/// What a chat says of its dictations once they ended (#18): a take that only misses the connection did not fail.
struct DictationAfterStopTests {
    private func take(_ state: DictationRecording.State = .failed, waits: Bool? = nil, error: String? = "transcription-failed", attempts: Int = 1) -> DictationRecording {
        var t = DictationRecording(originKey: "A", originLabel: "Chat A", language: .en)
        t.state = state; t.waits = waits; t.lastError = error; t.attempts = attempts; t.seconds = 12
        return t
    }

    private func says(_ takes: [DictationRecording], transcribing: Set<UUID> = [], connected: Bool = false) -> DictationAfterStop? {
        DictationAfterStop.of(takes, transcribing: transcribing, connected: connected)
    }

    @Test func aTakeThatMissesTheConnectionAsksForNothing() {
        let t = take(waits: true)
        #expect(says([t]) == .waits)
        #expect(says([t], transcribing: [t.id], connected: true) == .waits, "its line stays until the words are here")
        #expect(says([]) == nil)
    }

    @Test func aRefusedTakeAsksForATapWithItsLength() {
        let refused = take(waits: false), old = take()
        #expect(says([refused]) == .failed(refused))
        #expect(says([old]) == .failed(old), "saved by a version that did not know why")
        #expect(refused.savedTitle() == "Dictation 0:12 not transcribed")
        #expect(says([refused], transcribing: [refused.id]) == .transcribing(refused))
        #expect(refused.savedTitle(busy: true) == "Transcribing 0:12")
        #expect(says([refused, take(waits: true)]) == .failed(refused), "the one that needs the person speaks")
    }

    /// Nothing tries it again on its own before the next return or opening: the calm line would stay with no reason.
    @Test func afterTheLastTryTheTakeWaitsForThePerson() {
        let tired = take(waits: true, attempts: DictationRecording.maxAttempts)
        #expect(says([tired]) == .failed(tired))
        #expect((1..<DictationRecording.maxAttempts).map { DictationRecording.patience(after: $0) } == [8, 16, 32, 64, 128])
    }

    /// Too short to be tried again without a tap.
    @Test func aVeryShortTakeDoesNotWait() {
        var short = take(waits: true)
        short.seconds = 0.2
        #expect(says([short]) == .failed(short))
    }

    /// The draft of an earlier run can be gone with its words: the retry is on request then.
    @Test func aPartialTakeWaitsWhileItsFirstWordsAreSafe() {
        var t = take(waits: true, error: "partial")
        t.handedBy = UUID()
        #expect(says([t]) == .failed(t))
        #expect(DictationAfterStop.of([t], held: [t.id], connected: false) == .waits)
        t.handedBy = DictationProcess.id
        #expect(says([t]) == .waits)
    }

    @Test func aTakeCutByAKillWaitsForTheMacToo() {
        let cut = take(.stopped, error: "interrupted")
        #expect(says([cut]) == .waits)
        #expect(says([cut], connected: true) == nil, "it is transcribed in a moment")
        #expect(says([cut], transcribing: [cut.id], connected: true) == .transcribing(cut))
    }

    @Test func aTakeWithNoWordInItSaysNothing() {
        var silent = take()
        silent.silent = true
        #expect(says([silent, take(error: "no-speech"), take(.transcribed, error: nil)]) == nil)
    }
}
