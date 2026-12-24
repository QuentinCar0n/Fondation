import Foundation
import Testing
@preconcurrency import AVFoundation
@testable import FondationSpeech

/// Apple live with the words of the test. After `stopsAt` seconds of audio it says nothing more, like an analysis
/// the system ends.
final class ScriptedLive: LiveImpl, @unchecked Sendable {
    private let lock = NSLock()
    private let words: [TimedWord]
    private let stopsAt: Double
    private let onUpdate: AppleLiveTranscriber.Update
    private var seconds = 0.0
    private var said = 0

    init(_ words: [TimedWord], stopsAt: Double, onUpdate: @escaping AppleLiveTranscriber.Update) {
        self.words = words; self.stopsAt = stopsAt; self.onUpdate = onUpdate
    }

    /// Under the lock.
    private func heard() -> [TimedWord] { words.filter { $0.end <= min(seconds, stopsAt) } }

    func append(_ buffer: AVAudioPCMBuffer) {
        let new = lock.withLock { () -> [TimedWord]? in
            seconds += Double(buffer.frameLength) / buffer.format.sampleRate
            let now = heard()
            guard now.count > said else { return nil }
            said = now.count
            return now
        }
        if let new { onUpdate(new, .en) }
    }

    func finish() async -> (words: [TimedWord], language: DictationLanguage) { (lock.withLock { heard() }, .en) }

    var stoppedAt: Double? { lock.withLock { () -> Double? in seconds > stopsAt ? heard().last?.end ?? 0 : nil } }

    func cancel() {}
}

/// #18, #19: the live recognition of Apple stops before the audio does (app in the background, call, error). Its
/// words are not the whole text: the rest comes from the saved audio, or waits there.
@MainActor @Suite(.serialized)
struct DictationEarlyStopTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-early-\(UUID().uuidString)", isDirectory: true)
    private var journal: DictationJournal { DictationJournal(root: root) }
    /// The words of `DictationNoLossTests.speech`, where they are in the audio.
    private static let one = TimedWord(text: "One.", start: 0.2, end: 7), two = TimedWord(text: "Two.", start: 8.2, end: 15)

    private struct Take { let session: DictationSession, text: String, id: UUID }

    /// A whole take: one word of `ScriptedEngine` per loudness in `amps`, 8 s each. `engine`: the chosen one, Apple when nil.
    private func take(_ amps: [Float], live words: [TimedWord], stopsAt: Double, device: ScriptedEngine,
                      engine: ScriptedEngine? = nil, journaled: Bool = true) async throws -> Take {
        let source = ScriptedAudioSource(samples: DictationNoLossTests.speech(amps), pace: 0)
        var hw = DictationHardware(makeSource: { source }, microphoneAllowed: { true }, speechAuthorized: { true })
        hw.liveEngine = { ScriptedLive(words, stopsAt: stopsAt, onUpdate: $0) }
        hw.deviceTranscriber = device
        if let engine { hw.segmentEngines = [engine] }
        let s = DictationSession(hardware: hw)
        if journaled { s.journal = journal }
        var final = ""
        s.start(settings: DictationSettings(engine: engine?.kind ?? .apple, language: .en),
                backends: DictationBackends(environment: nil, isMac: false)) { t, f in if f { final = t } }
        try await wait("all audio") { source.finished && s.phase == .recording }
        s.stop()
        try await wait("idle") { s.phase == .idle }
        return Take(session: s, text: final, id: s.recordingId ?? UUID())
    }

    private func wait(_ what: String, timeout: Double = 10, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { Issue.record("timeout: \(what)"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Apple, the chosen engine

    @Test func theRestIsTranscribedFromTheSavedAudio() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let device = ScriptedEngine(.apple)
        let t = try await take([0.1, 0.3, 0.6], live: [Self.one], stopsAt: 7.5, device: device)
        #expect(t.text == "One. Two. Three.")
        #expect(device.heard == ["Two.", "Three."], "only what the live recognition did not hear")
        #expect(journal.recording(t.id)?.state == .transcribed)
        #expect(t.session.lastMarkedText == "[00:00] One. Two. Three.")
    }

    /// This device cannot read the audio either for now: nothing counts as done, and the retry finds the rest.
    @Test func theRestIsMissingUntilARetryFindsIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let device = ScriptedEngine(.apple, online: false)
        let t = try await take([0.1, 0.3, 0.6], live: [Self.one], stopsAt: 7.5, device: device)
        #expect(t.text == "One.")
        #expect(t.session.notice == "Part of the audio is not transcribed yet, it is saved")
        #expect(t.session.lastTranscribedId == nil)
        let kept = try #require(journal.recording(t.id))
        #expect(kept.state == .failed && kept.lastError == "partial")
        #expect(kept.missingPieces.count == 2)
        #expect(kept.missingPieces.first?.start == 7, "from the end of the last word")
        journal.confirmSent(t.id)
        #expect(!journal.samples(t.id).isEmpty, "the message is sent, the audio stays")
        #expect(journal.recoveryPlan().transcribe == [t.id])

        device.online = true
        let added = try await DictationRecovery.transcribe(t.id, journal: journal, settings: DictationSettings(engine: .apple, language: .en),
                                                           engines: { [device] })
        #expect(added == "Two. Three.")
        #expect(journal.recording(t.id)?.fullText == "One. Two. Three.")
    }

    /// It stopped at once: a take with a voice is not "No speech heard", and it is tried again without a tap.
    @Test func noWordAtAllIsAFailureNotASilence() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let t = try await take([0.1], live: [], stopsAt: 0, device: ScriptedEngine(.apple, online: false))
        #expect(t.text.isEmpty)
        #expect(t.session.error == .transcriptionFailed)
        #expect(journal.recoveryPlan().transcribe == [t.id])
    }

    /// Nothing was said after the stop, or the recognizer went past the end of the audio: the take is complete, as before.
    @Test(arguments: [7.5, 60])
    func aRecognitionThatHeardEverythingIsComplete(stopsAt: Double) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let device = ScriptedEngine(.apple)
        let whole = stopsAt > 16 // two words of 8 s
        let t = try await take(whole ? [0.1, 0.3] : [0.1], live: [Self.one, Self.two], stopsAt: stopsAt, device: device)
        #expect(t.text == (whole ? "One. Two." : "One."))
        #expect(journal.recording(t.id)?.state == .transcribed)
        #expect(t.session.lastTranscribedId == t.id)
        #expect(device.tried == 0)
    }

    /// No journal (the test field of the settings): the audio is gone, and the take says it.
    @Test func withoutAJournalTheLossIsSaid() async throws {
        let t = try await take([0.1, 0.3], live: [Self.one], stopsAt: 7.5, device: ScriptedEngine(.apple), journaled: false)
        #expect(t.text == "One.")
        #expect(t.session.notice == "Some words could not be transcribed")
    }

    // MARK: Apple, the stand-in of another engine

    /// The chosen engine is away and Apple live stopped inside the segment: its words are only the beginning.
    @Test func aSegmentHalfHeardIsNotDone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let start = TimedWord(text: "On", start: 0.2, end: 2)
        let t = try await take([0.1], live: [start], stopsAt: 2.5, device: ScriptedEngine(.apple, online: false),
                               engine: ScriptedEngine(.local, online: false))
        #expect(t.text == "On")
        let kept = try #require(journal.recording(t.id))
        #expect(kept.state == .failed && kept.lastError == "partial")
        #expect(kept.pieces?.first == DictationPiece(start: 0, end: 2, text: "On", state: .done, handedOver: true))
        #expect(kept.missingPieces.map(\.start) == [2])
    }

    // MARK: Where the recognizers of the system stopped

    @Test func theAnalyzerSaysWhereItStopped() async {
        guard #available(macOS 26, iOS 26, *) else { return }
        let cut = AnalyzerLive(languages: [.en], vocabulary: []) { _, _ in }
        cut.receive(.en, words: ([Self.one], [1]), final: true, start: 0.2)
        #expect(cut.stoppedAt == nil, "it still runs")
        cut.ended(.en, failed: false)
        #expect(cut.stoppedAt == 7, "nobody asked for the end")

        let whole = AnalyzerLive(languages: [.en], vocabulary: []) { _, _ in }
        whole.receive(.en, words: ([Self.one], [1]), final: true, start: 0.2)
        _ = await whole.finish()
        whole.ended(.en, failed: false)
        #expect(whole.stoppedAt == nil, "the normal end")
        whole.ended(.en, failed: true)
        #expect(whole.stoppedAt == 7)
    }

    /// Before iOS and macOS 26.
    @Test func theOlderRecognizerSaysWhereItStopped() {
        func error(_ code: Int) -> NSError { NSError(domain: "kAFAssistantErrorDomain", code: code) }
        let live = LegacyLive(language: .en, vocabulary: []) { _, _ in }
        live.handle(nil, error(1110), base: 0)
        #expect(live.stoppedAt == nil, "it heard the audio, and no speech in it")
        live.handle(nil, error(1101), base: 0)
        #expect(live.stoppedAt == 0)
    }
}
