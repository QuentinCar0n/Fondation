import ActivityKit
import AVFoundation
import FondationKit
import XCTest
@testable import FondationMobile
@testable import FondationSpeech

/// Words found after the end of a take (#18): they join the draft that misses them, once, in the order they were said, and
/// an engine that keeps failing is not asked in a loop. The journal is on the disk, as in the app. The microphone, the
/// engine, the network and the clipboard are stand-ins, and a test moves the clock instead of waiting.
@MainActor
final class DictationRetryTests: XCTestCase {
    private static let settings = DictationSettings(engine: .cloud, language: .en)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-retry-\(UUID().uuidString)", isDirectory: true)
    private let suite = "dictation-retry-\(UUID().uuidString)"
    private let voice = MSGlobalVoice()
    private let engine = FakeEngine()
    private lazy var journal = DictationJournal(root: root.appendingPathComponent("journal", isDirectory: true))
    private lazy var takes = DictationDraftTakes(journal: journal, defaults: UserDefaults(suiteName: suite)!)
    private lazy var disk = DeviceStore(folder: root.appendingPathComponent("unsent", isDirectory: true), earlier: nil)
    private lazy var outbox = MessageOutbox(storeKey: "outbox", disk: disk, takes: takes)
    private var returns = 0
    private var tries: [UUID] = []
    private var atWork = 0
    private var clipboard: [String] = []

    /// "One." and "Three." are in a draft, no engine answered for what is between them.
    private let cut = [DictationPiece(start: 0, end: 1, text: "One.", state: .done, handedOver: true),
                       DictationPiece(start: 1, end: 2, state: .missing),
                       DictationPiece(start: 2, end: 3, text: "Three.", state: .done, handedOver: true)]
    private let unheard = [DictationPiece(start: 0, end: 3, state: .missing)]

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        UserDefaults.standard.removeObject(forKey: MSDictationLive.endReasonKey)
        try? FileManager.default.removeItem(at: root)
        await Task.detached {
            for a in Activity<FondationDictationAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
        }.value
    }

    // MARK: Stage

    /// Follows the takes of this test the way the app follows its own. A retry reads and writes the journal for real.
    private func follow(_ session: DictationSession = DictationSession()) -> MSDictationLive {
        let live = MSDictationLive(session: session, takes: takes, voice: voice, outbox: outbox, networkReturns: { [self] in returns })
        live.engines = { [self] id in
            tries.append(id)
            return try await recovered(id)
        }
        live.copy = { [self] in clipboard.append($0) }
        return live
    }

    private func recovered(_ id: UUID) async throws -> String {
        let engine = engine
        return try await DictationRecovery.transcribe(id, journal: journal, settings: Self.settings, engines: { [engine] })
    }

    /// A take in the journal, 3 s long. `run`: the run of the app that gave its first words to a draft, an earlier one here.
    private func save(_ state: DictationRecording.State, _ pieces: [DictationPiece]? = nil, text: String? = nil, for key: String = "thr_a",
                      secondsAgo: Double = 0, by run: UUID = UUID()) throws -> UUID {
        var t = DictationRecording(createdAt: Date().addingTimeInterval(-secondsAgo), originKey: key, originLabel: "Chat A", language: .en)
        t.state = state; t.pieces = pieces; t.text = text; t.attempts = 1
        t.lastError = state == .failed ? "partial" : nil
        t.handedBy = run
        journal.write(t)
        try Data(count: 3 * 2 * dictationSampleRate).write(to: journal.folder(t.id).appendingPathComponent("part-0000.pcm"))
        return t.id
    }

    /// A take made now for the chat "thr_a", from its start to its end.
    private func dictate(_ sound: [Float], engine other: FakeEngine? = nil) async throws -> (session: DictationSession, live: MSDictationLive) {
        let session = DictationSession(hardware: DictationHardware(makeSource: { FakeMicrophone(sound) }, microphoneAllowed: { true },
                                                                   speechAuthorized: { false }, segmentEngines: [other ?? engine]))
        session.arbiter = AudioSessionArbiter() // not the one of the app that hosts the tests
        session.journal = journal
        session.originKey = "thr_a"
        session.originLabel = "Chat A"
        let live = follow(session)
        session.start(settings: Self.settings, backends: DictationBackends(environment: nil, isMac: false)) { _, _ in }
        try await until("recording") { session.phase == .recording }
        live.holdWhileFinishing()
        session.stop()
        try await until("the saved take") { !live.saved.isEmpty }
        return (session, live)
    }

    private static let sound: [Float] = (0..<2 * dictationSampleRate).map { 0.2 * sin(Float($0) * 0.1) }

    /// The composer of `key` shows `draft` and takes the words that wait for it (MSGlobalVoice.take).
    private func compose(_ key: String, _ draft: String = "") -> String {
        let words = voice.pending.removeValue(forKey: key) ?? []
        for id in words.compactMap(\.take) { takes.hold(id, in: key) }
        return words.reduce(draft) { $1.added(to: $0) }
    }

    private func until(_ what: String, _ ready: () -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while !ready() {
            guard Date() < end else { return XCTFail("timeout: \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: The draft that misses words

    /// The draft of an earlier run moved to another project since. The word that the person changed is not added again.
    func testTheMissingWordsJoinTheDraftThatHoldsTheTake() async throws {
        let id = try save(.failed, cut), live = follow()
        takes.hold(id, in: "thr_a")
        takes.move(from: "thr_a", to: "draft:p")
        live.refreshSaved()
        XCTAssertEqual(live.saved.map(\.id), [id], "its draft misses words")
        engine.words = "Two."
        live.recoverAll()
        try await until("the words") { voice.pending["draft:p"] != nil }
        XCTAssertNil(voice.pending["thr_a"])
        XCTAssertEqual(compose("draft:p", "Uno. Three."), "Uno. Two. Three.")
        try await until("the draft has them") { journal.recording(id)?.hasNewWords == false }
        live.refreshSaved()
        XCTAssertEqual(live.saved, [])
        XCTAssertEqual(tries, [id])
    }

    func testWordsThatADraftHoldsAreNotGivenASecondTime() async throws {
        let id = try save(.transcribed, text: "One."), live = follow()
        takes.hold(id, in: "thr_a")
        live.transcribe(id)
        try await until("the end") { live.transcribing.isEmpty }
        XCTAssertTrue(voice.pending.isEmpty)
        XCTAssertEqual(tries, [])
    }

    /// The app was killed after the words were found and before the draft had them: they are offered, without the others.
    func testWordsFoundBeforeAKillAreOfferedUntilTheDraftHasThem() async throws {
        var pieces = cut
        pieces[1].text = "Two."; pieces[1].state = .done
        let id = try save(.transcribed, pieces), live = follow()
        takes.hold(id, in: "thr_a")
        journal.update(id) { $0.deliveredAt = Date().addingTimeInterval(-60); $0.transcribedAt = Date().addingTimeInterval(-30) }
        live.refreshSaved()
        XCTAssertEqual(live.saved.map(\.id), [id])
        live.transcribe(id)
        try await until("the words") { voice.pending["thr_a"] != nil }
        XCTAssertEqual(compose("thr_a", "Uno. Three."), "Uno. Two. Three.")
        try await until("the draft has them") { journal.recording(id)?.hasNewWords == false }
        live.transcribe(id)
        try await until("the end") { live.transcribing.isEmpty }
        XCTAssertTrue(voice.pending.isEmpty)
        XCTAssertEqual(live.saved, [])
        XCTAssertEqual(tries, [], "the text was ready")
    }

    // MARK: Several takes

    func testSeveralTakesComeOneByOneInTheOrderTheyWereSaid() async throws {
        let a = try save(.stopped, secondsAgo: 30), b = try save(.stopped, secondsAgo: 20), c = try save(.stopped, secondsAgo: 10)
        let live = follow()
        live.engines = { [self] id in
            tries.append(id)
            atWork += 1
            defer { atWork -= 1 }
            XCTAssertEqual(atWork, 1, "one at a time")
            try await Task.sleep(for: .milliseconds(id == a ? 60 : 5)) // the first one is the longest
            if id == b { throw DictationRecovery.Failure.allEnginesFailed }
            journal.markTranscribed(id, text: id == a ? "One." : "Three.")
            return id == a ? "One." : "Three."
        }
        live.recoverAll()
        XCTAssertEqual(live.transcribing, [a, b, c])
        try await until("the three takes") { live.transcribing.isEmpty }
        XCTAssertEqual(tries, [a, b, c], "one that fails does not stop the next one")
        XCTAssertEqual(compose("thr_a"), "One. Three.")
        XCTAssertEqual(live.saved.map(\.id), [b], "its audio is kept")
    }

    // MARK: The take that has just failed

    /// The microphone says "Transcription failed", and the retry that nobody asked for finds the words: the error goes, and
    /// a tap on Retry at that moment adds nothing.
    func testAFoundTakeClearsTheErrorOfTheMicrophone() async throws {
        let (session, live) = try await dictate(Self.sound)
        let id = try XCTUnwrap(live.saved.first?.id)
        XCTAssertEqual(session.error, .transcriptionFailed)
        engine.words = "One."
        live.tick(now: Date().addingTimeInterval(5))
        try await until("the words") { voice.pending["thr_a"] != nil }
        XCTAssertNil(session.error)
        live.transcribe(id)
        try await until("the end") { live.transcribing.isEmpty }
        XCTAssertEqual(compose("thr_a"), "One.")
        live.transcribe(id)
        try await until("the end") { live.transcribing.isEmpty }
        XCTAssertTrue(voice.pending.isEmpty)
        XCTAssertEqual(tries, [id])
    }

    func testAnEngineThatKeepsFailingIsAskedOnceForEachReason() async throws {
        engine.code = 500 // it answers, with an error
        let (session, live) = try await dictate(Self.sound)
        let id = try XCTUnwrap(live.saved.first?.id), end = Date()
        func after(_ seconds: Double) async throws -> Int {
            live.tick(now: end.addingTimeInterval(seconds))
            try await until("the try") { live.transcribing.isEmpty }
            return tries.count
        }
        var count = try await after(0)
        XCTAssertEqual(count, 0, "the engine gets a moment")
        count = try await after(5)
        XCTAssertEqual(count, 1)
        count = try await after(600)
        XCTAssertEqual(count, 1, "no loop")
        returns += 1 // the network of the device is back
        _ = try await after(601)
        count = try await after(610)
        XCTAssertEqual(count, 2)
        count = try await after(1200)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(journal.recording(id)?.attempts, 3, "the journal counts the take and its two retries")
        XCTAssertEqual(session.error, .transcriptionFailed)
        live.delete(id)
        XCTAssertNil(session.error, "nothing is left to retry")
    }

    /// The link of the device holds and the engine can't be reached: no return will tell. It is asked again, later each time,
    /// and the line of the composer stays calm until the last try. Then the take asks for the person.
    func testAnEngineOutOfReachIsAskedAgainAFewTimes() async throws {
        let (_, live) = try await dictate(Self.sound)
        let id = try XCTUnwrap(live.saved.first?.id), end = Date()
        for n in 1...5 {
            XCTAssertEqual(live.after("thr_a", connected: true), .waits, "try \(n)")
            XCTAssertNil(live.lastMessage, "nothing failed, nothing to say over the app")
            live.tick(now: end.addingTimeInterval(Double(n) * 1000))
            try await until("the try") { live.transcribing.isEmpty }
            XCTAssertEqual(tries.count, n)
        }
        XCTAssertNotNil(live.lastMessage, "from now on it needs the person, who is in another chat")
        let take = try XCTUnwrap(journal.recording(id))
        XCTAssertEqual(live.after("thr_a", connected: true), .failed(take))
        live.tick(now: end.addingTimeInterval(9000))
        XCTAssertEqual(live.transcribing, [], "no loop")
        live.hide(id)
        XCTAssertNil(live.after("thr_a", connected: true), "its line is closed, the banner still offers it")
        XCTAssertEqual(live.said { _ in true }, [])
    }

    /// After the last try nothing moves by itself. A link that is back, the app or the chat that opens: each one gives all
    /// the tries again, and the calm line with them.
    func testAReturnTheAppOrItsChatStartsTheTriesAgain() async throws {
        let (_, live) = try await dictate(Self.sound)
        let id = try XCTUnwrap(live.saved.first?.id)
        var now = Date().addingTimeInterval(60)
        live.tick(now: now) // the try that follows each take
        try await until("the first try") { live.transcribing.isEmpty }
        let reasons: [(String, () -> Void)] = [
            ("a link is back", { [self] in returns += 1 }),
            ("the app opens", { live.appOpened(now: now) }),
            ("its chat opens", { [self] in _ = voice.show("thr_a", in: UUID(), "") {} }),
        ]
        for (name, happens) in reasons {
            journal.update(id) { $0.attempts = DictationRecording.maxAttempts }
            live.refreshSaved()
            live.hide(id)
            now += 1000
            live.tick(now: now)
            try await until("the try planned before") { live.transcribing.isEmpty }
            let before = tries.count
            now += 1000
            live.tick(now: now)
            XCTAssertEqual(live.transcribing, [], "\(name): nothing moves before")
            happens()
            live.tick(now: now)
            live.tick(now: now + 9) // the Mac got its time to come back
            try await until("the try") { live.transcribing.isEmpty }
            XCTAssertEqual(tries.count, before + 1, name)
            XCTAssertEqual(journal.recording(id)?.attempts, 1, "\(name): from zero")
            XCTAssertEqual(live.after("thr_a", connected: true), .waits, name)
        }
    }

    /// The chat of the take speaks of it, no other one. On screen, it speaks for the banner too.
    func testOnlyTheChatOfTheTakeSpeaksOfIt() async throws {
        let (session, live) = try await dictate(Self.sound)
        let id = try XCTUnwrap(live.saved.first?.id), composer = UUID()
        XCTAssertEqual(live.after("thr_a", connected: false), .waits)
        XCTAssertNil(live.after("thr_b", connected: false))
        XCTAssertEqual(live.readTake, id)
        XCTAssertFalse(session.endedWaiting, "the list has taken over")
        XCTAssertEqual(live.said { _ in true }, [], "its chat is not on screen")
        _ = voice.show("thr_a", in: composer, "") {}
        XCTAssertEqual(voice.onScreen, ["thr_a"])
        XCTAssertEqual(live.said { _ in true }, [id])
        XCTAssertEqual(live.said { _ in false }, [], "it says nothing now")
        _ = voice.leave("thr_a", "", by: composer, covered: true)
        XCTAssertEqual(live.said { _ in true }, [], "a sheet or another chat covers it")
    }

    /// The Mac is away: its engine is asked when it is back, not a few seconds after the take.
    func testAnEngineOutOfReachIsNotAskedAfterTheTake() async throws {
        let (_, live) = try await dictate(Self.sound, engine: FakeEngine(.local))
        live.tick(now: Date().addingTimeInterval(5))
        XCTAssertEqual(live.transcribing, [])
        XCTAssertEqual(live.saved.count, 1)
    }

    /// A tap by mistake: the take is in the list, without a banner and without a retry.
    func testATakeWhereNothingWasHeardIsNotOffered() async throws {
        let (_, live) = try await dictate([Float](repeating: 0, count: dictationSampleRate))
        XCTAssertEqual(live.saved.count, 1)
        XCTAssertEqual(MSSavedTakes.offered(live.saved, transcribing: []), [])
        live.tick(now: Date().addingTimeInterval(5))
        XCTAssertEqual(live.transcribing, [])
    }

    // MARK: A message on its way

    func testATakeOnItsWayIsTriedOnceTheHostHasItsMessage() async throws {
        let id = try save(.failed, cut), live = follow()
        let message = OutboxMessage(threadId: "thr_a", text: "One. Three.")
        engine.words = "Two."
        takes.hold(id, in: "thr_a")
        outbox.add(message, from: "thr_a", connected: false)
        live.recoverAll()
        live.tick()
        XCTAssertEqual(live.transcribing, [], "nothing can join the message")
        live.refreshSaved()
        XCTAssertEqual(live.saved, [])
        outbox.take(message.id)
        live.tick()
        try await until("the words") { voice.pending["thr_a"] != nil }
        XCTAssertEqual(compose("thr_a"), "Two.", "the others are in the message")
        XCTAssertEqual(tries, [id])
    }

    /// From the draft to the host. A delivery leaves the outbox the same way: the takes of the message are confirmed.
    private func deliver(_ message: OutboxMessage) {
        outbox.add(message, from: message.threadId, connected: false)
        outbox.take(message.id)
    }

    /// The person sends the draft during the retry, and the host has it before the words are found, or just after.
    func testAMessageSentDuringTheRetryTakesNothingAway() async throws {
        for sentFirst in [true, false] {
            let id = try save(.failed, cut, by: DictationProcess.id), live = follow()
            let message = OutboxMessage(threadId: "thr_a", text: "One. Three.")
            engine.words = "Two."
            takes.hold(id, in: "thr_a")
            live.engines = { [self] id in
                if sentFirst { deliver(message) }
                let text = try await recovered(id)
                if !sentFirst { deliver(message) }
                return text
            }
            live.recoverAll()
            try await until("the words") { voice.pending["thr_a"] != nil }
            XCTAssertEqual(compose("thr_a"), "Two.", "the others are in the message")
            journal.remove(id)
        }
    }

    /// The first message of a new chat takes the take along: the next words are for that chat, not for the next new chat.
    func testTheTakeOfANewChatFollowsItsFirstMessage() async throws {
        let id = try save(.failed, cut, for: "draft:p"), live = follow()
        var message = OutboxMessage(threadId: "thr_new", text: "One. Three.")
        message.create = .init(projectId: "p", title: "Trip", provider: "claude-default")
        engine.words = "Two."
        takes.hold(id, in: "draft:p")
        outbox.add(message, from: "draft:p", connected: false)
        try await until("the chat of the take") { journal.recording(id)?.originKey == "thr_new" }
        live.recoverAll()
        outbox.take(message.id)
        live.tick()
        try await until("the words") { voice.pending["thr_new"] != nil }
        XCTAssertNil(voice.pending["draft:p"])
        XCTAssertEqual(live.lastMessage, "Added to Trip")
    }

    // MARK: Nowhere to go

    /// The person who asks gets the words on the clipboard. Without a tap they wait in the list, and nothing is copied.
    func testTheWordsOfADeletedChatGoToTheClipboard() async throws {
        let id = try save(.stopped, unheard), live = follow()
        live.askIfGone = { _ in true }
        engine.words = "One."
        live.recoverAll()
        try await until("the words") { live.saved.first?.state == .transcribed }
        XCTAssertEqual(clipboard, [])
        live.transcribe(id)
        try await until("the end") { live.transcribing.isEmpty }
        XCTAssertEqual(clipboard, ["One."])
        XCTAssertEqual(live.lastMessage, "Chat deleted, copied to the clipboard")
        XCTAssertTrue(voice.pending.isEmpty)
        XCTAssertEqual(live.saved.map(\.id), [id], "until the person deletes it")
        XCTAssertEqual(tries, [id], "transcribed once")
    }

    func testATakeDeletedDuringItsRetryGivesNothing() async throws {
        let id = try save(.stopped, unheard), live = follow()
        engine.words = "One."
        live.engines = { [self, weak live] id in
            let text = try await recovered(id)
            live?.delete(id)
            return text
        }
        live.transcribe(id)
        try await until("the end") { live.transcribing.isEmpty }
        try await Task.sleep(for: .milliseconds(50)) // the turn that would give them
        XCTAssertTrue(voice.pending.isEmpty)
        XCTAssertNil(journal.recording(id))
    }
}

/// Opens, and gives the sound it was made with at once.
private final class FakeMicrophone: DictationAudioSource, @unchecked Sendable {
    var onInterrupted: (@Sendable (String) -> Void)?
    var onPause: (@Sendable (Bool, String) -> Void)?
    var name: String { "fake" }
    private let sound: [Float]
    init(_ sound: [Float]) { self.sound = sound }
    func pause() {}
    func resume() async -> Bool { true }
    func start(buffers: @escaping Buffers, samples: @escaping Samples) throws -> AVAudioFormat {
        samples(sound, AudioChunker.rms(sound[...]))
        return AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    }
    func stop() {}
}

/// Hears `words` in every segment. Without words: it can't be reached, or it answers with the error `code`.
private final class FakeEngine: ChunkTranscriber, @unchecked Sendable {
    let kind: DictationEngineKind
    private let lock = NSLock()
    private var heard: String?
    var words: String? { get { lock.withLock { heard } } set { lock.withLock { heard = newValue } } }
    private var error = 0
    var code: Int { get { lock.withLock { error } } set { lock.withLock { error = newValue } } }
    init(_ kind: DictationEngineKind = .cloud) { self.kind = kind }

    func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
        guard let words else { throw CloudSpeechError.unavailable(code) }
        return ChunkTranscript(text: words, language: .en, engine: "fake")
    }
}
