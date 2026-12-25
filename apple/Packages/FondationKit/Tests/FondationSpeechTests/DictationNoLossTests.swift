import Foundation
import Testing
@testable import FondationSpeech

/// Engine whose answers the test writes. Each segment of the test audio is recognised by its loudness, so
/// the text of a segment is the same live and in a retry ("one", "two", "three").
final class ScriptedEngine: ChunkTranscriber, @unchecked Sendable {
    let kind: DictationEngineKind
    private let lock = NSLock()
    private var _online = true
    private var _hangs = false
    private var _losesConnectionAfter: Int?
    private var _heard: [String] = []
    private var _tried = 0
    private let answer: @Sendable (String) -> String

    init(_ kind: DictationEngineKind = .local, online: Bool = true, answer: @escaping @Sendable (String) -> String = { $0 }) {
        self.kind = kind; self._online = online; self.answer = answer
    }

    var online: Bool { get { lock.withLock { _online } } set { lock.withLock { _online = newValue } } }
    /// The connection is lost without an error: the request never answers.
    var hangs: Bool { get { lock.withLock { _hangs } } set { lock.withLock { _hangs = newValue } } }
    /// The connection is lost right after this many answers, whatever the thread of the test does meanwhile.
    var losesConnectionAfter: Int? {
        get { lock.withLock { _losesConnectionAfter } }
        set { lock.withLock { _losesConnectionAfter = newValue } }
    }
    /// Segments this engine transcribed, in order.
    var heard: [String] { lock.withLock { _heard } }
    var tried: Int { lock.withLock { _tried } }

    static let words: [(amp: Float, word: String)] = [(0.1, "One."), (0.3, "Two."), (0.6, "Three."), (0.9, "Four.")]

    func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
        lock.withLock { _tried += 1 }
        while hangs { try await Task.sleep(for: .milliseconds(20)) }
        guard online else { throw CloudSpeechError.unavailable(0) }
        let peak = WAVCodec.decode(wav)?.samples.map(abs).max() ?? 0
        let word = answer(Self.words.min { abs($0.amp - peak) < abs($1.amp - peak) }!.word)
        lock.withLock {
            _heard.append(word)
            if _heard.count == _losesConnectionAfter { _online = false }
        }
        return ChunkTranscript(text: word, language: .en, engine: "test")
    }
}

/// #18: a voice recording never loses a word, whatever happens to the connection.
@MainActor @Suite(.serialized)
struct DictationNoLossTests {
    private let settings = DictationSettings(engine: .local, language: .en)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-noloss-\(UUID().uuidString)", isDirectory: true)

    /// 7 s of sound then 1 s of silence per word: one segment each, at 24 kHz for the scripted microphone.
    nonisolated static func speech(_ amps: [Float], rate: Int = 24_000) -> [Float] {
        amps.flatMap { amp in
            (0..<(7 * rate)).map { amp * sin(Float($0) * 2 * .pi * 220 / Float(rate)) } + [Float](repeating: 0, count: rate)
        }
    }

    private func session(_ engine: ScriptedEngine, source: ScriptedAudioSource, preparing: (@Sendable () async -> Void)? = nil) -> DictationSession {
        var hw = DictationHardware(makeSource: { source }, microphoneAllowed: { true }, speechAuthorized: { false })
        hw.segmentEngines = [engine]
        hw.deviceTranscriber = ScriptedEngine(.apple, online: false)
        hw.whilePreparing = preparing
        let s = DictationSession(hardware: hw)
        s.journal = DictationJournal(root: root)
        s.originKey = "thread-1"
        return s
    }

    private func wait(_ what: String, _ cond: () -> Bool) async throws {
        try await patiently(what, cond)
    }

    private func retry(_ id: UUID, _ engine: ScriptedEngine, device: ScriptedEngine = ScriptedEngine(.apple, online: false)) async throws -> String {
        try await DictationRecovery.transcribe(id, journal: DictationJournal(root: root), settings: settings, engines: { [engine, device] })
    }

    /// Connection lost after the first segment, back for the third one only, and lost words in the middle.
    private func partialTake(_ engine: ScriptedEngine) async throws -> (UUID, String) {
        let source = ScriptedAudioSource(samples: Self.speech([0.1, 0.3, 0.6]))
        let s = session(engine, source: source)
        var final = ""
        engine.losesConnectionAfter = 1
        s.start(settings: settings, backends: DictationBackends(environment: nil, isMac: true)) { t, f in if f { final = t } }
        try await wait("first segment, then no connection") { !engine.online }
        try await wait("all audio") { source.finished }
        try await Task.sleep(for: .milliseconds(200))
        let id = try #require(s.recordingId)
        s.stop()
        try await wait("idle") { s.phase == .idle }
        return (id, final)
    }

    // MARK: Connection lost in the middle of a take

    @Test func connectionLostMidTakeKeepsWhatIsMissingAndRetriesOnlyThat() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = ScriptedEngine()
        let (id, final) = try await partialTake(engine)
        #expect(final == "One.")
        let journal = DictationJournal(root: root)
        let kept = try #require(journal.recording(id))
        #expect(kept.state == .failed && kept.lastError == "partial")
        #expect(kept.missingPieces.count == 2)
        #expect(journal.recoveryPlan().transcribe == [id], "retried without a tap when the connection is back")

        engine.online = true
        let added = try await retry(id, engine)
        #expect(added == "Two. Three.", "never the words the draft already has")
        #expect(engine.heard == ["One.", "Two.", "Three."], "no segment is transcribed twice")
        let done = try #require(journal.recording(id))
        #expect(done.state == .transcribed && done.fullText == "One. Two. Three.")
        #expect(DictationMerge.insert(done, into: "Note: One. Thanks") == "Note: One. Two. Three. Thanks")
    }

    /// The request never answers (Wi-Fi gone): the stop does not wait for it, and nothing counts as done.
    @Test func aHangingConnectionNeverBlocksTheStop() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = ScriptedEngine()
        defer { engine.hangs = false }
        let source = ScriptedAudioSource(samples: Self.speech([0.1, 0.3]))
        let s = session(engine, source: source)
        s.finishTimeout = 0.5
        var final = ""
        s.start(settings: settings, backends: DictationBackends(environment: nil, isMac: true)) { t, f in if f { final = t } }
        try await wait("first segment") { engine.heard.count == 1 }
        engine.hangs = true
        try await wait("all audio") { source.finished }
        try await Task.sleep(for: .milliseconds(200))
        let id = try #require(s.recordingId)
        s.stop()
        try await wait("idle") { s.phase == .idle }
        #expect(final == "One.")
        #expect(s.journal?.recording(id)?.missingPieces.count == 1)
        #expect(s.journal?.recoveryPlan().transcribe == [id])
    }

    // MARK: Stop right after a reconnect

    @Test func stopRightAfterAReconnectGivesTheWholeText() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = ScriptedEngine()
        let source = ScriptedAudioSource(samples: Self.speech([0.1, 0.3, 0.6]))
        let s = session(engine, source: source)
        var final = ""
        engine.losesConnectionAfter = 1
        s.start(settings: settings, backends: DictationBackends(environment: nil, isMac: true)) { t, f in if f { final = t } }
        try await wait("first segment, then no connection") { !engine.online }
        try await wait("second and third segments failed") { engine.tried >= 3 }
        try await wait("all audio") { source.finished }
        try await Task.sleep(for: .milliseconds(200))
        engine.online = true
        let id = try #require(s.recordingId)
        s.stop()
        try await wait("idle") { s.phase == .idle }
        #expect(final == "One. Two. Three.")
        #expect(s.journal?.recording(id)?.state == .transcribed)
        #expect(s.lastTranscribedId == id)
    }

    // MARK: Stop while the take is still preparing

    @Test func aStopWhilePreparingKeepsTheAudioAlreadyCaptured() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = ScriptedEngine()
        let source = ScriptedAudioSource(samples: Self.speech([0.3]))
        let gate = Gate()
        let s = session(engine, source: source, preparing: { await gate.wait() })
        var final: String?
        s.start(settings: settings, backends: DictationBackends(environment: nil, isMac: true)) { t, f in if f { final = t } }
        try await wait("audio captured") { source.finished }
        try await Task.sleep(for: .milliseconds(100))
        #expect(s.phase == .preparing)
        let id = try #require(s.recordingId)
        s.stop()
        #expect(s.journal?.recording(id) != nil, "the stop deletes nothing")
        #expect(source.stopCount > 0, "the microphone closes at once")
        await gate.open()
        try await wait("final text") { final != nil && s.phase == .idle }
        #expect(final == "Two.")
        #expect(s.journal?.recording(id)?.state == .transcribed)
    }

    /// Same with Apple live, which gets ready after the first words: it hears them all the same.
    @Test func appleLiveHearsTheWordsSaidWhileItGetsReady() async throws {
        guard AppleSpeech.modernAvailable else { return }
        defer { try? FileManager.default.removeItem(at: root) }
        let source = ScriptedAudioSource(samples: try spokenSamples("Please remember to buy milk and eggs tomorrow morning."))
        let gate = Gate()
        var hw = DictationHardware(makeSource: { source }, microphoneAllowed: { true }, speechAuthorized: { true })
        hw.whilePreparing = { await gate.wait() }
        let s = DictationSession(hardware: hw)
        s.journal = DictationJournal(root: root)
        var final: String?
        s.start(settings: DictationSettings(engine: .apple, language: .en), backends: DictationBackends(environment: nil, isMac: false)) { t, f in if f { final = t } }
        try await wait("audio captured") { source.finished }
        s.stop()
        await gate.open()
        try await wait("final text") { final != nil && s.phase == .idle }
        #expect(final?.lowercased().contains("milk") == true, "\(final ?? "-")")
    }

    /// The live engine never gets ready (model download on a bad network): the stop does not hang.
    @Test func aStopWhilePreparingNeverWaitsForever() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = ScriptedAudioSource(samples: Self.speech([0.3]))
        let gate = Gate()
        let s = session(ScriptedEngine(), source: source, preparing: { await gate.wait() })
        s.finishTimeout = 0.5
        var final: String?
        s.start(settings: settings, backends: DictationBackends(environment: nil, isMac: true)) { t, f in if f { final = t } }
        try await wait("audio captured") { source.finished }
        try await Task.sleep(for: .milliseconds(100))
        s.stop()
        try await wait("final text") { final != nil && s.phase == .idle }
        #expect(final == "Two.")
        await gate.open() // ready far too late: the finished take stays finished
        try await Task.sleep(for: .milliseconds(200))
        #expect(s.phase == .idle)
    }

    /// Words said while the engine gets ready count, and the last buffers before the stop too: the
    /// segments cover exactly the audio of the journal.
    @Test func theSegmentsCoverTheWholeJournal() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = ScriptedEngine()
        let source = ScriptedAudioSource(samples: Self.speech([0.1, 0.3]))
        let s = session(engine, source: source, preparing: { try? await Task.sleep(for: .milliseconds(400)) })
        engine.losesConnectionAfter = 1
        s.start(settings: settings, backends: DictationBackends(environment: nil, isMac: true)) { _, _ in }
        try await wait("first segment, then no connection") { !engine.online }
        try await wait("in the second word") { s.phase == .recording && source.sentSeconds > 9 }
        let id = try #require(s.recordingId)
        s.stop() // in the middle of the second word, buffers still on their way
        try await wait("idle") { s.phase == .idle }
        let r = try #require(DictationJournal(root: root).recording(id))
        let pieces = try #require(r.pieces)
        #expect(pieces.first?.start == 0)
        #expect(abs((pieces.last?.end ?? 0) - r.seconds) < 0.001)
        #expect(pieces.last?.state == .missing)
    }

    // MARK: Connection message

    @Test func theConnectionMessageIsCalm() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = ScriptedAudioSource(samples: Self.speech([0.1, 0.3, 0.6, 0.9]))
        let s = session(ScriptedEngine(), source: source)
        s.connectionSteadySeconds = 0.3
        s.start(settings: settings, backends: DictationBackends(environment: nil, isMac: true)) { _, _ in }
        try await wait("recording") { s.phase == .recording }
        #expect(s.connectionMessage == nil)
        s.connectionChanged(false)
        let message = try #require(s.connectionMessage)
        #expect(message.contains("Your audio is saved"))
        for _ in 0..<5 { // comes and goes: the same line stays
            s.connectionChanged(true)
            try await Task.sleep(for: .milliseconds(50))
            #expect(s.connectionMessage == message)
            s.connectionChanged(false)
        }
        s.connectionChanged(true)
        try await wait("message gone") { s.connectionMessage == nil }
        s.connectionChanged(false)
        s.cancel()
        #expect(s.connectionMessage == nil)
    }

    // MARK: Retries

    /// A second failure in the middle of a retry keeps the segments already found.
    @Test func aRetryThatFailsHalfwayKeepsItsProgress() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root)
        let w = try DictationAudioWriter(journal: journal, recording: DictationRecording(originKey: "t", originLabel: nil, language: .en))
        w.append(Self.speech([0.1, 0.3, 0.6], rate: 16_000))
        w.close(state: .stopped)
        let engine = ScriptedEngine()
        let stopsAfterOne = OnceEngine(engine)
        await #expect(throws: DictationRecovery.Failure.allEnginesFailed) {
            _ = try await DictationRecovery.transcribe(w.id, journal: journal, settings: settings, engines: { [stopsAfterOne] })
        }
        #expect(journal.recording(w.id)?.missingPieces.count == 2)
        #expect(journal.recoveryPlan().transcribe == [w.id])
        #expect(try await retry(w.id, engine) == "One. Two. Three.")
        #expect(engine.heard == ["One.", "Two.", "Three."])
    }

    /// The app was killed: the draft that had the first words may be gone, so the retry gives everything,
    /// and only on request. Once the message was sent, only the missing words come.
    @Test func afterAKillTheRetryGivesTheWholeTextUnlessItWasSent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = ScriptedEngine()
        let (id, _) = try await partialTake(engine)
        engine.online = true
        let journal = DictationJournal(root: root)
        journal.update(id) { $0.handedBy = UUID() } // another run of the app
        #expect(journal.recoveryPlan().transcribe.isEmpty)
        #expect(journal.recording(id)?.textToAdd == "One.")
        journal.confirmSent(id)
        #expect(journal.recoveryPlan().transcribe == [id], "audio kept: two segments are missing")
        #expect(try await retry(id, engine) == "Two. Three.")
        journal.confirmSent(id)
        #expect(journal.recording(id) == nil)
    }

    /// The device engine finds nothing while the Mac is away: that is not an answer, the audio waits.
    @Test func anEmptyAnswerFromTheDeviceDoesNotCloseAMissingSegment() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = ScriptedEngine()
        let (id, _) = try await partialTake(engine)
        await #expect(throws: DictationRecovery.Failure.allEnginesFailed) {
            _ = try await retry(id, engine, device: ScriptedEngine(.apple, answer: { _ in "" }))
        }
        let journal = DictationJournal(root: root)
        #expect(journal.recording(id)?.missingPieces.count == 2)
        #expect(journal.recoveryPlan().transcribe == [id])
    }

    // MARK: Old journals

    @Test func anOldPartialTakeLoadsAndItsNewTextReplacesTheOldOne() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = """
        {"id":"\(id.uuidString)","createdAt":"2026-12-22T10:00:00Z","updatedAt":"2026-12-22T10:00:00Z","originKey":"t",
         "language":"en","state":"failed","attempts":1,"lastError":"partial","seconds":16,"text":"One."}
        """
        try Data(old.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        let samples = Self.speech([0.1, 0.3], rate: 16_000).map { Int16($0 * 32767).littleEndian }
        try samples.withUnsafeBytes { Data($0) }.write(to: folder.appendingPathComponent("part-0000.pcm"))
        let journal = DictationJournal(root: root)
        let r = try #require(journal.recording(id))
        #expect(r.pieces == nil && r.text == "One.")
        #expect(journal.recoveryPlan().transcribe.isEmpty, "its missing part is unknown: only on request")
        await #expect(throws: DictationRecovery.Failure.allEnginesFailed) { _ = try await retry(id, ScriptedEngine(online: false)) }
        #expect(journal.recoveryPlan().transcribe.isEmpty, "still on request after a failed try")
        #expect(try await retry(id, ScriptedEngine()) == "One. Two.")
        let done = try #require(journal.recording(id))
        #expect(DictationMerge.insert(done, into: "Hello One. Bye") == "Hello One. Two. Bye")
        #expect(DictationMerge.insert(done, into: "Something else") == "Something else One. Two.")
    }

    @Test func audioIsReadByStretchAcrossParts() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root)
        let w = try DictationAudioWriter(journal: journal, recording: DictationRecording(originKey: nil, originLabel: nil, language: .en), partSeconds: 1)
        w.append((0..<40_000).map { Float($0) / 40_000 })
        w.markPause()
        w.append((0..<8_000).map { _ in Float(-0.5) })
        w.close(state: .stopped)
        let all = journal.samples(w.id)
        #expect(all.count == 48_000)
        #expect(journal.samples(w.id, from: 0.5, to: 2.75) == Array(all[8_000..<44_000]))
        #expect(journal.samples(w.id, from: 2.9, to: 99).count == 1_600)
        #expect(journal.samples(w.id, from: 5, to: 6).isEmpty)
    }

    // MARK: Place of the recovered words

    private func take(_ pieces: [DictationPiece]) -> DictationRecording {
        var r = DictationRecording(originKey: nil, originLabel: nil, language: .en)
        r.pieces = pieces; r.state = .transcribed; r.handedBy = DictationProcess.id
        return r
    }

    @Test func recoveredWordsGoBetweenTheirNeighbours() {
        let r = take([.init(start: 0, end: 1, text: "First part.", state: .done, handedOver: true),
                      .init(start: 1, end: 2, text: "Second part.", state: .done),
                      .init(start: 2, end: 3, text: "Third part.", state: .done, handedOver: true)])
        #expect(r.textToAdd == "Second part.")
        #expect(DictationMerge.insert(r, into: "Hi. First part. Third part. Bye") == "Hi. First part. Second part. Third part. Bye")
        // The words before were rewritten: next to the words after.
        #expect(DictationMerge.insert(r, into: "Rewritten. Third part.") == "Rewritten. Second part. Third part.")
        // Nothing left of the take: at the end. Empty draft: alone.
        #expect(DictationMerge.insert(r, into: "New message") == "New message Second part.")
        #expect(DictationMerge.insert(r, into: "") == "Second part.")
    }

    @Test func recoveredWordsNeverSplitAWord() {
        let r = take([.init(start: 0, end: 1, text: "It", state: .done, handedOver: true),
                      .init(start: 1, end: 2, text: "works", state: .done)])
        #expect(DictationMerge.insert(r, into: "Italy and It") == "Italy and It works")
        #expect(DictationMerge.insert(r, into: "Italy") == "Italy works")
    }
}

/// Lets one segment through, then loses the connection.
final class OnceEngine: ChunkTranscriber, @unchecked Sendable {
    private let engine: ScriptedEngine
    private let lock = NSLock()
    private var used = false
    var kind: DictationEngineKind { engine.kind }
    init(_ engine: ScriptedEngine) { self.engine = engine }
    func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
        if lock.withLock({ let was = used; used = true; return was }) { throw CloudSpeechError.unavailable(0) }
        return try await engine.transcribe(wav: wav, language: language, vocabulary: vocabulary, prompt: prompt)
    }
}

actor Gate {
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func open() { opened = true; waiting.forEach { $0.resume() }; waiting = [] }
    func wait() async { if !opened { await withCheckedContinuation { waiting.append($0) } } }
}
