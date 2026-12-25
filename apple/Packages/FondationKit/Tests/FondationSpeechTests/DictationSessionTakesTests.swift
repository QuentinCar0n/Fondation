import Foundation
import Testing
@preconcurrency import AVFoundation
@testable import FondationSpeech

/// Source audio de test : rejoue des tampons au rythme du micro (2048 trames, 24 kHz mono) sur un fil à part.
final class ScriptedAudioSource: DictationAudioSource, @unchecked Sendable {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private let samples: [Float]
    /// Seconds between two buffers. 0: all the audio at once.
    private let pace: Double
    private let lock = NSLock()
    private var running = false
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var sentAll = false
    private var sent = 0
    /// Seconds of audio that went out.
    var sentSeconds: Double { lock.withLock { Double(sent) / format.sampleRate } }
    /// Every sample went out: tests wait for this instead of a fixed delay (slow CI machines).
    var finished: Bool { lock.withLock { sentAll } }
    var onInterrupted: (@Sendable (String) -> Void)?
    var onPause: (@Sendable (Bool, String) -> Void)?
    var name: String { "scripted" }
    func pause() { onPause?(true, "Paused") }
    func resume() async -> Bool { onPause?(false, "Resumed"); return true }

    init(samples: [Float], pace: Double = 0.02) { self.samples = samples; self.pace = pace }

    /// Sinus 220 Hz (au-dessus du seuil de parole) pendant `seconds`.
    static func sine(seconds: Double, amp: Float = 0.2) -> ScriptedAudioSource {
        ScriptedAudioSource(samples: (0..<Int(seconds * 24_000)).map { amp * sin(Float($0) * 2 * .pi * 220 / 24_000) })
    }

    func start(buffers: @escaping Buffers, samples cb: @escaping Samples) throws -> AVAudioFormat {
        lock.withLock { running = true; startCount += 1 }
        let down = DictationDownsampler(from: format)
        let all = samples, fmt = format, pace = self.pace
        Thread.detachNewThread { [weak self] in
            var off = 0
            while off < all.count {
                guard let self, self.lock.withLock({ self.running }) else { return }
                let n = min(2048, all.count - off)
                let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
                b.frameLength = AVAudioFrameCount(n)
                all.withUnsafeBufferPointer { p in b.floatChannelData![0].update(from: p.baseAddress! + off, count: n) }
                buffers(b)
                if let (a, l) = down.convert(b) { cb(a, l) }
                off += n
                self.lock.withLock { self.sent = off }
                if pace > 0 { Thread.sleep(forTimeInterval: pace) }
            }
            self?.lock.withLock { self?.sentAll = true }
        }
        return format
    }

    func stop() { lock.withLock { running = false; stopCount += 1 } }
}

@MainActor
private func waitFor(_ what: String, _ cond: () -> Bool) async throws {
    try await patiently(what, cond)
}

@MainActor
struct DictationSessionTakesTests {
    final class Sources: @unchecked Sendable {
        var made: [ScriptedAudioSource] = []
        let make: () -> ScriptedAudioSource
        init(_ make: @escaping () -> ScriptedAudioSource) { self.make = make }
    }

    private func hardware(_ sources: Sources, speech: Bool) -> DictationHardware {
        DictationHardware(makeSource: { let s = sources.make(); sources.made.append(s); return s },
                          microphoneAllowed: { true }, speechAuthorized: { speech })
    }

    /// Une prise complète : démarre, laisse passer l'audio, arrête, attend le texte final.
    private func take(_ session: DictationSession, settings: DictationSettings, seconds: Double) async throws -> (String, DictationError?) {
        var finalText: String?
        session.start(settings: settings, backends: DictationBackends(environment: nil, isMac: true)) { t, final in
            if final { finalText = t }
        }
        try await waitFor("recording") { session.phase == .recording || session.error != nil }
        try await Task.sleep(for: .seconds(seconds))
        session.stop()
        try await waitFor("idle") { session.phase == .idle && finalText != nil || session.error != nil && session.phase == .idle }
        return (finalText ?? "", session.error)
    }

    /// Signal synthétique au-dessus du seuil : `heard` vrai à chaque prise, une source neuve par prise,
    /// démarrée une fois et arrêtée.
    // GitHub's macOS runners have no on-device speech model: the take ends with no-speech there.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil, "needs on-device speech recognition"))
    func sineIsHeardOnThreeConsecutiveTakes() async throws {
        let sources = Sources { .sine(seconds: 1.5) }
        let session = DictationSession(hardware: hardware(sources, speech: true))
        for i in 1...3 {
            _ = try await take(session, settings: DictationSettings(engine: .apple, language: .en), seconds: 1.0)
            let d = session.lastDiagnostics ?? "-"
            #expect(session.phase == .idle, "take \(i)")
            #expect(d.contains("take=\(i) "), "take \(i): \(d)")
            #expect(!d.contains("buffers=0 "), "take \(i): \(d)")
            #expect(d.contains("heard=true"), "take \(i): \(d)")
        }
        #expect(sources.made.count == 3)
        #expect(sources.made.allSatisfy { $0.startCount == 1 && $0.stopCount >= 1 })
    }

    /// Parole réelle (voix de synthèse `say`) par Apple en direct : du texte et aucune erreur à chaque prise.
    @Test(arguments: [DictationLanguage.en, .auto])
    func speechIsTranscribedOnThreeConsecutiveTakes(_ language: DictationLanguage) async throws {
        guard AppleSpeech.modernAvailable else { return }
        let speech = try spokenSamples("Hello, this is a dictation test. The quick brown fox jumps over the lazy dog.")
        let sources = Sources { ScriptedAudioSource(samples: speech) }
        let session = DictationSession(hardware: hardware(sources, speech: true))
        for i in 1...3 {
            let (text, err) = try await take(session, settings: DictationSettings(engine: .apple, language: language),
                                             seconds: Double(speech.count) / 24_000 * 1.6 + 0.5)
            let d = session.lastDiagnostics ?? "-"
            #expect(err == nil, "take \(i): \(d)")
            #expect(text.lowercased().contains("fox"), "take \(i): \(text) | \(d)")
        }
    }
}

/// `say` vers un fichier (aucun son joué), relu en mono 24 kHz.
func spokenSamples(_ text: String) throws -> [Float] {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-\(UUID().uuidString).aiff")
    defer { try? FileManager.default.removeItem(at: url) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-o", url.path, text]
    try p.run(); p.waitUntilExit()
    let file = try AVAudioFile(forReading: url)
    let mic = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: src)
    let conv = AVAudioConverter(from: file.processingFormat, to: mic)!
    let out = AVAudioPCMBuffer(pcmFormat: mic, frameCapacity: AVAudioFrameCount(Double(file.length) * 24_000 / file.processingFormat.sampleRate) + 1024)!
    var fed = false
    conv.convert(to: out, error: nil) { _, st in if fed { st.pointee = .endOfStream; return nil }; fed = true; st.pointee = .haveData; return src }
    return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
}

/// Source qui perd le micro pendant la préparation (changement de configuration non rattrapé).
final class LostDuringPrepareSource: DictationAudioSource, @unchecked Sendable {
    var onInterrupted: (@Sendable (String) -> Void)?
    var onPause: (@Sendable (Bool, String) -> Void)?
    var name: String { "lost" }
    func pause() {}
    func resume() async -> Bool { false }
    func start(buffers: @escaping Buffers, samples: @escaping Samples) throws -> AVAudioFormat {
        onInterrupted?("Microphone stopped sending audio")
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    }
    func stop() {}
}

@MainActor @Suite(.serialized)
struct DictationStateMachineTests {
    private func session(_ make: @escaping @Sendable () -> any DictationAudioSource) -> DictationSession {
        DictationSession(hardware: DictationHardware(makeSource: make, microphoneAllowed: { true }, speechAuthorized: { true }))
    }
    private let settings = DictationSettings(engine: .apple, language: .en)
    private let backends = DictationBackends(environment: nil, isMac: true)

    /// Avant le correctif : l'arrêt du micro pendant `.preparing` était ignoré, la prise restait « à l'écoute »
    /// sans aucun tampon puis finissait en « No speech heard ». Maintenant la prise s'arrête et le dit.
    @Test func interruptionDuringPreparingIsNeverSilent() async throws {
        let s = session { LostDuringPrepareSource() }
        s.start(settings: settings, backends: backends) { _, _ in }
        try await waitFor("idle after interruption") { s.phase == .idle && s.lastDiagnostics != nil }
        #expect(s.notice == "Microphone stopped sending audio")
        #expect(s.lastDiagnostics?.contains("interruptions=Microphone stopped sending audio") == true)
    }

    /// « Record again » : une nouvelle prise efface l'erreur dès son démarrage ; la croix l'efface aussi.
    @Test func errorClearsOnNewTakeAndOnDismiss() async throws {
        let s = session { LostDuringPrepareSource() }   // aucun tampon : « No speech heard » certain
        s.start(settings: settings, backends: backends) { _, _ in }
        try await waitFor("error") { s.phase == .idle && s.error != nil }
        #expect(s.error == .noSpeech)
        s.start(settings: settings, backends: backends) { _, _ in }
        #expect(s.error == nil)
        #expect(s.phase == .preparing)
        // Des zéros peuvent donner un signe de ponctuation chez Apple : erreur ou non, la croix efface tout.
        try await waitFor("idle 2") { s.phase == .idle && s.lastDiagnostics?.contains("take=2 ") == true }
        s.dismissError()
        #expect(s.error == nil && s.notice == nil)
        #expect(s.lastDiagnostics?.contains("take=2 ") == true)
    }

    @Test func pauseAndResumeAreVisible() async throws {
        let s = session { ScriptedAudioSource.sine(seconds: 3) }
        s.start(settings: settings, backends: backends) { _, _ in }
        try await waitFor("recording") { s.phase == .recording }
        s.pause()
        try await waitFor("paused") { s.isPaused }
        s.resume()
        try await waitFor("resumed") { !s.isPaused }
        s.cancel()
    }

    /// Micro ouvert mais silence numérique (zéros) : alerte pendant l'écoute, pas à la fin.
    @Test func digitalSilenceRaisesAnImmediateWarning() async throws {
        let s = session { ScriptedAudioSource.sine(seconds: 10, amp: 0) }
        s.micSilenceAlertSeconds = 1
        s.start(settings: settings, backends: backends) { _, _ in }
        try await waitFor("recording") { s.phase == .recording }
        try await waitFor("warning") { s.micWarning != nil }
        #expect(s.phase == .recording)
        #expect(!s.micConfirmed)
        s.cancel()
    }

    /// Signal réel : micro confirmé, aucune alerte.
    @Test func realSignalConfirmsTheMicrophone() async throws {
        let s = session { ScriptedAudioSource.sine(seconds: 10) }
        s.start(settings: settings, backends: backends) { _, _ in }
        try await waitFor("confirmed") { s.micConfirmed }
        try await Task.sleep(for: .seconds(1))
        #expect(s.micWarning == nil)
        s.cancel()
    }
}

@MainActor @Suite(.serialized)
struct DictationJournalTests {
    private func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dictation-journal-\(UUID().uuidString)", isDirectory: true)
    }

    /// App tuée pendant l'enregistrement : le journal relu au lancement contient tout l'audio écrit.
    @Test func audioSurvivesAKillMidRecording() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root)
        let rec = DictationRecording(originKey: "thread-1", originLabel: "Fix bug", language: .fr)
        var writer: DictationAudioWriter? = try DictationAudioWriter(journal: journal, recording: rec, partSeconds: 10)
        let step: Float = 2 * Float.pi * 440 / 16_000
        let signal: [Float] = (0..<(25 * 16_000)).map { (i: Int) -> Float in 0.3 * sin(Float(i) * step) }
        for i in stride(from: 0, to: signal.count, by: 1600) { writer?.append(Array(signal[i..<min(i + 1600, signal.count)])) }
        writer?.flush()
        writer = nil   // « kill » : aucune fermeture, aucun manifeste final

        let found = DictationJournal(root: root).pending()
        #expect(found.count == 1)
        let r = try #require(found.first)
        #expect(r.state == .recording)
        #expect(r.originKey == "thread-1" && r.originLabel == "Fix bug" && r.language == .fr)
        #expect(abs(r.seconds - 25) < 0.01)
        #expect(journal.partURLs(r.id).count == 3)
        let back = journal.samples(r.id)
        #expect(back.count == signal.count)
        let maxErr = zip(back, signal).map { abs($0 - $1) }.max() ?? 1
        #expect(maxErr < 0.0002)
    }

    /// Aucune perte : tout le PCM de la source arrive dans le journal, y compris pendant la préparation,
    /// et l'audio reste quand aucun texte n'est confirmé.
    @Test func sessionJournalsEverySampleAndKeepsAudioWithoutText() async throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = ScriptedAudioSource.sine(seconds: 2)
        var hardware = DictationHardware(makeSource: { source }, microphoneAllowed: { true }, speechAuthorized: { true })
        // The recognition of this Mac may not be there, and a take nobody listened to ends another way.
        hardware.liveEngine = { ScriptedLive([], stopsAt: .infinity, onUpdate: $0) }
        let s = DictationSession(hardware: hardware)
        s.journal = DictationJournal(root: root)
        s.originKey = "draft:p1"
        s.start(settings: DictationSettings(engine: .apple, language: .en), backends: DictationBackends(environment: nil, isMac: false)) { _, _ in }
        try await waitFor("recording") { s.phase == .recording }
        let id = try #require(s.recordingId)
        try await waitFor("source done") { source.finished }
        try await Task.sleep(for: .milliseconds(300))   // le dernier tampon atteint le journal
        s.stop()
        try await waitFor("idle") { s.phase == .idle }
        #expect(s.error == .noSpeech)               // un sinus n'a pas de mots
        let pending = s.journal!.pending()
        #expect(pending.map(\.id) == [id])
        #expect(pending.first?.state == .failed)
        #expect(pending.first?.originKey == "draft:p1")
        let n = s.journal!.samples(id).count
        #expect(abs(n - 32_000) < 400, "samples=\(n)")   // 2 s à 16 kHz, à la latence du convertisseur près
    }

    /// Annuler jette la dictée ; un texte prêt garde l'audio jusqu'à ce que l'app l'ait mis dans un brouillon.
    @Test func cancelRemovesAudio() async throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let s = DictationSession(hardware: DictationHardware(makeSource: { ScriptedAudioSource.sine(seconds: 1) }, microphoneAllowed: { true }, speechAuthorized: { true }))
        s.journal = DictationJournal(root: root)
        s.start(settings: DictationSettings(engine: .apple, language: .en), backends: DictationBackends(environment: nil, isMac: false)) { _, _ in }
        try await waitFor("recording") { s.phase == .recording }
        #expect(s.journal!.pending().count == 1)
        s.cancel()
        #expect(s.journal!.pending().isEmpty)
    }

    @Test func finalTextKeepsTheAudioUntilTheDraftHasIt() async throws {
        guard AppleSpeech.modernAvailable else { return }
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let speech = try spokenSamples("Please remember to buy milk and eggs tomorrow morning.")
        let s = DictationSession(hardware: DictationHardware(makeSource: { ScriptedAudioSource(samples: speech) }, microphoneAllowed: { true }, speechAuthorized: { true }))
        s.journal = DictationJournal(root: root)
        var final = ""
        s.start(settings: DictationSettings(engine: .apple, language: .en), backends: DictationBackends(environment: nil, isMac: false)) { t, f in if f { final = t } }
        try await waitFor("recording") { s.phase == .recording }
        try await Task.sleep(for: .seconds(Double(speech.count) / 24_000 * 1.6 + 0.5))
        s.stop()
        try await waitFor("idle") { s.phase == .idle }
        #expect(final.lowercased().contains("milk"))
        // Issue #18: the text is only handed over, not yet in a draft. The take stays, with its text,
        // until the app confirms it (MSGlobalVoice removes it once the field's text is sent).
        let kept = try #require(s.journal!.pending().first)
        #expect(kept.state == .transcribed)
        #expect(kept.text == final)
        #expect(s.lastTranscribedId == kept.id)
        s.journal!.remove(kept.id)
        #expect(s.journal!.pending().isEmpty)
    }

    /// Récupération : la dictée restée sur le disque est transcrite plus tard (Apple sur l'appareil ici).
    @Test func recoveryTranscribesAJournaledDictation() async throws {
        guard AppleSpeech.modernAvailable else { return }
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root)
        let speech24 = try spokenSamples("The meeting moves to Thursday at three in the afternoon.")
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(speech24.count))!
        buf.frameLength = AVAudioFrameCount(speech24.count)
        speech24.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: speech24.count) }
        let (speech16, _) = try #require(DictationDownsampler(from: fmt).convert(buf))
        let w = try DictationAudioWriter(journal: journal, recording: DictationRecording(originKey: "t", originLabel: nil, language: .en))
        w.append(speech16 + [Float](repeating: 0, count: 8_000))
        w.close(state: .failed)
        let text = try await DictationRecovery.transcribe(w.id, journal: journal, settings: DictationSettings(engine: .apple, language: .en),
                                                          backends: DictationBackends(environment: nil, isMac: false))
        #expect(text.lowercased().contains("thursday"), "\(text)")
        #expect(journal.pending().count == 1)   // supprimé seulement quand l'app a inséré le texte
    }
}
