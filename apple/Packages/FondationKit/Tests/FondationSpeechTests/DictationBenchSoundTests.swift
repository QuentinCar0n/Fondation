#if DEBUG
import Foundation
import Testing
@testable import FondationSpeech

/// The made sound of the test bench goes through a take like the microphone's.
@MainActor
struct DictationBenchSoundTests {
    /// Keeps the audio it was asked to read.
    private final class Ear: ChunkTranscriber, @unchecked Sendable {
        let kind = DictationEngineKind.local
        private let lock = NSLock()
        private var _heard: [Float] = []
        var heard: [Float] { lock.withLock { _heard } }
        private var _holds = false
        /// No answer until this is false again.
        var holds: Bool { get { lock.withLock { _holds } } set { lock.withLock { _holds = newValue } } }
        func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
            while holds { try await Task.sleep(for: .milliseconds(10)) }
            let sound = WAVCodec.decode(wav)?.samples ?? []
            lock.withLock { _heard += sound }
            return ChunkTranscript(text: "word", language: .en, engine: "bench")
        }
    }

    private func waitFor(_ what: String, _ done: () -> Bool) async {
        try? await patiently(what, done)
    }

    @Test func theRoomIsQuietAndAVoiceIsHeard() {
        let sound = DictationBenchSound("1 0.3 1")
        let all = (0..<3 * dictationSampleRate).map(sound.sample)
        func level(_ from: Double, _ to: Double) -> Float { AudioChunker.rms(all[Int(from * 16_000)..<Int(to * 16_000)]) }
        let silence = AudioChunker().silenceRMS
        #expect(level(0, 1) > 0 && level(0, 1) < silence)
        #expect(level(1.05, 1.25) > 10 * silence)
        #expect(level(1.35, 3) < silence, "the room again, also after the last number")
        var chunker = AudioChunker()
        _ = chunker.append(all)
        #expect(chunker.flush()?.hasSpeech == true, "one syllable is enough to ask the engine")
    }

    /// A call pauses the take, and what comes after Resume follows what came before.
    @Test func aCallPausesTheTakeUntilResume() async {
        let ear = Ear()
        var hardware = DictationBenchSound.hardware("0.2 0.4 call 0.2 0.4")
        hardware.segmentEngines = [ear]
        let session = DictationSession(hardware: hardware)
        session.start(settings: DictationSettings(engine: .local, language: .en), backends: DictationBackends(environment: nil, isMac: true)) { _, _ in }
        await waitFor("paused by the call") { session.isPaused }
        #expect(session.phase == .recording)
        session.resume()
        await waitFor("listening again") { !session.isPaused }
        try? await Task.sleep(for: .milliseconds(900))
        session.stop()
        await waitFor("over") { session.phase == .idle }
        #expect(session.text.lowercased().contains("word"))
        let loud = stride(from: 0, to: ear.heard.count - 160, by: 160).filter { AudioChunker.rms(ear.heard[$0..<$0 + 160]) > 0.1 }.count
        #expect((70...90).contains(loud), "both voices of 0.4 s, once each: \(loud) of 80 pieces of 10 ms")
    }

    /// The live words show while the voice speaks, before any engine heard it; the text of the engine takes their place.
    @Test func liveWordsShowBeforeTheTextOfTheEngine() async {
        let ear = Ear()
        ear.holds = true
        var hardware = DictationBenchSound.hardware("live 0.1 0.2 0.1 0.2")
        hardware.segmentEngines = [ear]
        let session = DictationSession(hardware: hardware)
        session.start(settings: DictationSettings(engine: .local, language: .en), backends: DictationBackends(environment: nil, isMac: true)) { _, _ in }
        await waitFor("a live word") { !session.text.isEmpty }
        #expect(!session.text.lowercased().contains("word"))
        ear.holds = false
        try? await Task.sleep(for: .milliseconds(600))
        session.stop()
        await waitFor("over") { session.phase == .idle }
        #expect(session.text == "Word")
    }
}
#endif
