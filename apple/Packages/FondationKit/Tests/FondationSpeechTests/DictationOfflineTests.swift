import Foundation
import Testing
@testable import FondationSpeech

/// One take with stand-ins for all it needs: microphone, permissions, engines, disk. Its journal is its own.
@MainActor
final class StagedTake {
    let session: DictationSession
    let source: ScriptedAudioSource
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-staged-\(UUID().uuidString)", isDirectory: true)
    private var settings = DictationSettings()
    /// The final text. Nil until the end.
    private(set) var text: String?

    /// `samples`: 24 kHz, sent at once. `apple`: the person allowed speech recognition. No engine can be reached unless
    /// `configure` gives one.
    init(_ samples: [Float], apple: Bool = false, configure: (inout DictationHardware) -> Void = { _ in }) {
        let source = ScriptedAudioSource(samples: samples, pace: 0)
        var hardware = DictationHardware(makeSource: { source }, microphoneAllowed: { true }, speechAuthorized: { apple })
        hardware.deviceTranscriber = ScriptedEngine(.apple, online: false)
        configure(&hardware)
        self.source = source
        session = DictationSession(hardware: hardware)
        session.arbiter = AudioSessionArbiter()
        session.journal = journal
        session.originKey = "thread-1"
    }

    var journal: DictationJournal { DictationJournal(root: root) }
    /// What the journal says of this take.
    var kept: DictationRecording? { session.recordingId.flatMap { journal.recording($0) } }

    func start(_ engine: DictationEngineKind) {
        settings = DictationSettings(engine: engine, language: .en)
        session.start(settings: settings, backends: DictationBackends(environment: nil, isMac: false)) { [weak self] text, final in
            if final { self?.text = text }
        }
    }

    /// Until every sample is in, the take still open.
    func record() async throws { try await wait("all audio") { source.finished && session.phase == .recording } }

    /// The final text.
    @discardableResult
    func stop() async throws -> String {
        session.stop()
        try await wait("idle") { session.phase == .idle }
        return text ?? ""
    }

    /// The retry of the apps, with these engines.
    func retry(_ engines: any ChunkTranscriber...) async throws -> String {
        let id = try #require(session.recordingId)
        return try await DictationRecovery.transcribe(id, journal: journal, settings: settings, engines: { engines })
    }

    func wait(_ what: String, timeout: Double = 10, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { Issue.record("timeout: \(what)"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

/// Answers every segment with the same error, the first one with `after` when it is given.
private final class RefusingEngine: ChunkTranscriber, @unchecked Sendable {
    let kind = DictationEngineKind.local
    private let error: CloudSpeechError
    private let first: String?
    private let lock = NSLock()
    private var _tried = 0
    var tried: Int { lock.withLock { _tried } }
    init(_ error: CloudSpeechError, after first: String? = nil) { self.error = error; self.first = first }

    func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
        let n = lock.withLock { _tried += 1; return _tried }
        if n == 1, let first { return ChunkTranscript(text: first, language: .en, engine: "test") }
        throw error
    }
}

/// #18: a take that no engine can transcribe for now still records. Its audio waits in the journal, and the line above the
/// field says so.
@MainActor @Suite(.serialized)
struct DictationOfflineTests {
    // MARK: No engine from the start

    /// The Mac is away, and the person refused Apple speech.
    @Test func withNoEngineTheWholeTakeWaitsForTheRetry() async throws {
        let device = ScriptedEngine(.apple) // it would answer
        let take = StagedTake(DictationNoLossTests.speech([0.1, 0.3])) { $0.deviceTranscriber = device }
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        #expect(take.session.engine == .local && take.session.error == nil)
        #expect(take.session.trouble == .connection(saved: true), "said from the start")

        try await take.stop()
        #expect(take.text == "" && take.session.error == .transcriptionFailed, "the app hears of the end")
        #expect(take.session.notice == "The audio is not transcribed yet, it is saved")
        #expect(take.session.trouble == nil)
        #expect(device.tried == 0, "the person refused it")
        let kept = try #require(take.kept)
        #expect(kept.state == .failed && kept.lastError == "transcription-failed" && !kept.heardNothing)
        #expect(kept.missingPieces.count == 2)
        #expect(take.journal.recoveryPlan().transcribe == [kept.id], "tried again without a tap")

        #expect(try await take.retry(ScriptedEngine()) == "One. Two.")
        #expect(take.kept?.state == .transcribed)
    }

    /// Only the permission helps then, and this error has the button that opens Settings.
    @Test func appleRefusedEndsTheTakeAtOnce() async throws {
        let take = StagedTake(DictationNoLossTests.speech([0.1]))
        defer { take.clean() }
        take.start(.apple)
        try await take.wait("error") { take.session.error != nil }
        #expect(take.session.error == .unavailable && take.session.phase == .idle)
        #expect(take.session.trouble == nil && take.source.startCount == 0)
        #expect(take.journal.pending().isEmpty)
    }

    /// The test field of the settings: nothing keeps the audio, so nothing could come of it.
    @Test func withNoJournalNoEngineIsStillAnError() async throws {
        let take = StagedTake(DictationNoLossTests.speech([0.1]))
        take.session.journal = nil
        take.start(.local)
        try await take.wait("error") { take.session.error != nil }
        #expect(take.session.error == .unavailable && take.source.startCount == 0)
    }

    /// The last word on such a take is what became of its audio, unless the take ended by itself: then it is the reason.
    @Test(arguments: [false, true])
    func theNoticeOfTheEndIsNotAnOldOne(byItself: Bool) async throws {
        let take = StagedTake(DictationNoLossTests.speech([0.1]))
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        take.session.pause()
        try await take.wait("paused") { take.session.isPaused }
        take.session.resume()
        try await take.wait("resumed") { take.session.notice == "Resumed" }
        if byItself { take.source.onInterrupted?("Microphone unavailable") } else { take.session.stop() }
        try await take.wait("idle") { take.session.phase == .idle }
        #expect(take.session.notice == (byItself ? "Microphone unavailable" : "The audio is not transcribed yet, it is saved"))
        #expect(take.kept?.missingPieces.count == 1)
    }

    // MARK: Apple, allowed and not ready

    /// No language model, and no Internet to get it.
    @Test func appleWithNoModelRecordsForTheRetry() async throws {
        let device = ScriptedEngine(.apple, online: false)
        let take = StagedTake(DictationNoLossTests.speech([0.1, 0.3]), apple: true) {
            $0.deviceTranscriber = device
            $0.liveEngine = { _ in throw CloudSpeechError.unavailable(0) }
        }
        defer { take.clean() }
        take.start(.apple)
        try await take.record()
        #expect(take.session.trouble == .engine)

        let text = try await take.stop()
        #expect(text.isEmpty && take.session.error == .transcriptionFailed)
        #expect(take.kept?.missingPieces.count == 2)
        device.online = true
        #expect(try await take.retry(device) == "One. Two.")
    }

    /// The live recognition does not start, and the same model reads a file: the text comes at the stop.
    @Test func appleWithNoLiveWordsGivesItsTextAtTheStop() async throws {
        let take = StagedTake(DictationNoLossTests.speech([0.1, 0.3]), apple: true) {
            $0.deviceTranscriber = ScriptedEngine(.apple)
            $0.liveEngine = { _ in throw CloudSpeechError.unavailable(0) }
        }
        defer { take.clean() }
        take.start(.apple)
        try await take.record()
        #expect(try await take.stop() == "One. Two.")
        #expect(take.session.error == nil && take.kept?.state == .transcribed)
    }

    /// Its model is still on its way long after the stop: the audio it never heard waits too.
    @Test func aStopBeforeAppleIsReadyKeepsTheAudio() async throws {
        let device = ScriptedEngine(.apple), gate = Gate()
        let take = StagedTake(DictationNoLossTests.speech([0.1]), apple: true) {
            $0.deviceTranscriber = device
            $0.liveEngine = { ScriptedLive([], stopsAt: 60, onUpdate: $0) }
            $0.whilePreparing = { await gate.wait() }
        }
        defer { take.clean() }
        take.session.finishTimeout = 0.3
        take.start(.apple)
        try await take.wait("audio captured") { take.source.finished }
        #expect(take.session.phase == .preparing)

        let text = try await take.stop()
        #expect(text.isEmpty && take.session.error == .transcriptionFailed)
        #expect(device.tried == 0, "it would wait for the same model")
        #expect(take.kept?.missingPieces.count == 1)
        await gate.open() // ready far too late: the finished take stays finished
        try await Task.sleep(for: .milliseconds(200))
        #expect(take.session.phase == .idle && take.kept?.missingPieces.count == 1)
    }

    // MARK: The engine comes back

    /// Away from the first to the last word.
    @Test func anEngineAwayForTheWholeTakeGivesItAllLater() async throws {
        let engine = ScriptedEngine(online: false)
        let take = StagedTake(DictationNoLossTests.speech([0.1, 0.3, 0.6])) { $0.segmentEngines = [engine] }
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        try await take.wait("line") { take.session.trouble == .connection(saved: true) }
        let text = try await take.stop()
        #expect(text.isEmpty && take.session.error == .transcriptionFailed)
        #expect(take.kept?.missingPieces.count == 3)

        engine.online = true
        #expect(try await take.retry(engine) == "One. Two. Three.")
        #expect(engine.heard == ["One.", "Two.", "Three."], "in order, each of them once")
        let found = try #require(take.kept)
        #expect(DictationMerge.insert(found, into: "Hello") == "Hello One. Two. Three.")
    }

    /// Nobody to ask: not a try, or the take would wait for a tap after six of them.
    @Test func aRetryWithNobodyToAskIsNotCounted() async throws {
        let take = StagedTake(DictationNoLossTests.speech([0.1]))
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        try await take.stop()
        for _ in 0..<7 {
            await #expect(throws: DictationRecovery.Failure.allEnginesFailed) { _ = try await take.retry() }
        }
        #expect(take.kept?.attempts == 1, "the take itself")
        #expect(take.journal.recoveryPlan().transcribe.count == 1)
    }

    /// On the iPhone a take can begin with no Mac at all: the line goes once there is one to send the audio to.
    @Test func theLineStaysUntilThereIsAMacToAsk() async throws {
        let take = StagedTake([]) // no sound: no request
        defer { take.clean() }
        take.session.connectionSteadySeconds = 0.1
        take.start(.local)
        try await take.wait("recording") { take.session.phase == .recording }
        take.session.connectionChanged(true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(take.session.trouble == .connection(saved: true))
        take.session.connectionChanged(true, environment: EnvironmentSpeechClient(baseURL: URL(string: "http://127.0.0.1:9")!))
        try await take.wait("line gone") { take.session.trouble == nil }
        take.session.cancel()
    }

    // MARK: Waits, or failed

    /// Only the connection was missing: the take waits, from the end on, and still after a retry with nobody to ask.
    @Test func aTakeWithNoConnectionDoesNotFail() async throws {
        let take = StagedTake(DictationNoLossTests.speech([0.1])) // no Mac at all
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        try await take.stop()
        #expect(take.session.endedWaiting, "before the app reads the journal")
        #expect(take.kept?.waitsForConnection() == true)
        take.session.endIsRead()
        #expect(!take.session.endedWaiting)
        _ = try? await take.retry()
        #expect(take.kept?.waitsForConnection() == true)
    }

    /// An error of the server is an answer. A Mac that can't reach its provider is not.
    @Test(arguments: [503, 500])
    func anEngineThatRefusesTheAudioFailed(_ code: Int) async throws {
        let engine = RefusingEngine(.unavailable(code))
        let take = StagedTake(DictationNoLossTests.speech([0.1, 0.3])) { $0.segmentEngines = [engine] }
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        try await take.stop()
        #expect(take.session.error == .transcriptionFailed && take.kept?.missingPieces.count == 2)
        #expect(take.kept?.waitsForConnection() == (code == 503))
        #expect(take.session.endedWaiting == (code == 503))
    }

    /// The reason of the last try counts.
    @Test func aRetrySaysAgainWhyItFailed() async throws {
        let take = StagedTake(DictationNoLossTests.speech([0.1]))
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        try await take.stop()
        _ = try? await take.retry(RefusingEngine(.unavailable(500)))
        #expect(take.kept?.waitsForConnection() == false)
        _ = try? await take.retry(ScriptedEngine(online: false))
        #expect(take.kept?.waitsForConnection() == true)
        // The Mac answers that it has no engine.
        let id = try #require(take.session.recordingId)
        _ = try? await DictationRecovery.transcribe(id, journal: take.journal, settings: DictationSettings(engine: .local), away: false, engines: { [] })
        #expect(take.kept?.waitsForConnection() == false)
        #expect(try await take.retry(ScriptedEngine()) == "One.")
        #expect(take.kept?.waitsForConnection() == false && take.kept?.state == .transcribed)
    }

    /// The first words are in the draft, and what comes after the cut waits.
    @Test func aCutInTheMiddleWaitsToo() async throws {
        let engine = RefusingEngine(.unavailable(0), after: "One.")
        let take = StagedTake(DictationNoLossTests.speech([0.1, 0.3])) { $0.segmentEngines = [engine] }
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        #expect(try await take.stop() == "One.")
        #expect(take.session.error == nil && take.session.endedWaiting)
        #expect(take.kept?.lastError == "partial" && take.kept?.waitsForConnection() == true)
    }

    /// The Mac is there and gives no engine: no return of the link will tell, so the try counts and the next one is planned.
    /// Without the Mac, its return tells. After the last try, a reason to start again gives them all back.
    @Test func aTakeNeverWaitsForNothing() async throws {
        let take = StagedTake(DictationNoLossTests.speech([0.1]))
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        try await take.stop()
        let id = try #require(take.session.recordingId), journal = take.journal
        func tries() -> Int { journal.recording(id)?.attempts ?? -1 }
        #expect(tries() == 1)
        #expect(journal.nextTry(id, after: 1, linked: false) == nil && tries() == 1)
        #expect((1...5).map { _ in journal.nextTry(id, after: tries(), linked: true) } == [16, 32, 64, 128, nil])
        #expect(tries() == DictationRecording.maxAttempts && take.kept?.waitsForConnection() == false)
        #expect(journal.recoveryPlan().transcribe.isEmpty)
        #expect(journal.startAgain { $0.originKey == "another" } == [] && tries() == DictationRecording.maxAttempts)
        #expect(journal.startAgain() == [id] && tries() == 0)
        #expect(take.kept?.waitsForConnection() == true && journal.recoveryPlan().transcribe == [id])
        #expect(journal.nextTry(id, after: 5, linked: true) == 4, "started again during a try")
        // An engine that refused it is not asked again and again.
        journal.update(id) { $0.waits = false; $0.attempts = 6 }
        #expect(journal.startAgain() == [] && tries() == 6)
    }

    // MARK: Answers of the Mac

    /// The Mac holds the key of the cloud and can't reach it (502, 503, 504). A server error is not a lost connection.
    @Test(arguments: [502, 503, 504, 500])
    func theLineFollowsTheAnswerOfTheMac(_ code: Int) async throws {
        let engine = RefusingEngine(.unavailable(code))
        let take = StagedTake(DictationNoLossTests.speech([0.1])) { $0.segmentEngines = [engine] }
        defer { take.clean() }
        take.start(.local)
        try await take.wait("answer") { engine.tried > 0 }
        if code == 500 {
            try await Task.sleep(for: .milliseconds(200))
            #expect(take.session.trouble == nil)
        } else {
            try await take.wait("line") { take.session.trouble == .connection(saved: true) }
        }
        take.session.cancel()
    }
}
