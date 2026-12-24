import Foundation
import Testing
@preconcurrency import AVFoundation
@testable import FondationSpeech

/// Microphone that answers a tap on Resume when the test says so.
private final class LateSource: DictationAudioSource, @unchecked Sendable {
    let answer = Gate()
    private let lock = NSLock()
    private var receive: Samples?
    var onInterrupted: (@Sendable (String) -> Void)?
    var onPause: (@Sendable (Bool, String) -> Void)?
    var name: String { "late" }
    func pause() { onPause?(true, "Paused") }
    func resume() async -> Bool { await answer.wait(); onPause?(false, "Resumed"); return true }
    func start(buffers: @escaping Buffers, samples: @escaping Samples) throws -> AVAudioFormat {
        lock.withLock { receive = samples }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    }
    func stop() {}
    /// One buffer of sound.
    func say(_ level: Float) {
        let receive = lock.withLock { self.receive }
        receive?([Float](repeating: level, count: 320), level)
    }
}

/// #19: a paused take loses nothing and waits for the person, with the whole session.
@MainActor @Suite(.serialized)
struct DictationPauseTests {
    private let settings = DictationSettings(engine: .local, language: .en)
    private let backends = DictationBackends(environment: nil, isMac: false)
    private let clock = TestClock()
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-pause-\(UUID().uuidString)", isDirectory: true)

    private func session(_ source: any DictationAudioSource) -> DictationSession {
        var hw = DictationHardware(makeSource: { source }, microphoneAllowed: { true }, speechAuthorized: { false })
        hw.segmentEngines = [ScriptedEngine()]
        hw.deviceTranscriber = ScriptedEngine(.apple, online: false)
        let s = DictationSession(hardware: hw)
        s.journal = DictationJournal(root: root)
        let clock = self.clock
        s.now = { clock.now }
        return s
    }

    /// A take paused with the Pause button.
    private func pausedTake(_ source: LateSource) async throws -> DictationSession {
        let s = session(source)
        s.start(settings: settings, backends: backends) { _, _ in }
        try await wait("recording") { s.phase == .recording }
        s.pause()
        try await wait("paused") { s.isPaused }
        return s
    }

    private func wait(_ what: String, timeout: Double = 10, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { Issue.record("timeout: \(what)"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Two turns of the monitor that ends a take paused for too long.
    private func letTheMonitorRun() async throws { try await Task.sleep(for: .milliseconds(600)) }

    // MARK: Refused microphone

    /// A call, then iOS refuses the microphone, and refuses the first tap too: the words before and after are in
    /// the same take.
    @Test func aRefusedMicrophoneLosesNoWord() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let mic = FakeMicrophone()
        let recorder = DictationRecorder(stallSeconds: 0.2, microphone: mic, canPause: true)
        let s = session(recorder)
        var final = ""
        s.start(settings: settings, backends: backends) { t, f in if f { final = t } }
        try await wait("recording") { s.phase == .recording }
        #expect(await s.resumeAndWait(), "nothing is paused")
        mic.say(0.1)
        try await wait("first word") { s.text == "One." }
        recorder.interruptionBegan()
        try await wait("paused") { s.isPaused }
        mic.close() // the call has the microphone
        mic.refuse(.start)
        let before = mic.openings.count
        recorder.interruptionEnded(shouldResume: true)
        try await wait("every try") { mic.openings.count >= before + 3 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(s.phase == .recording && s.isPaused)

        #expect(await s.resumeAndWait() == false, "the refusal reaches the caller")
        try await wait("refusal on screen") { s.notice == "Microphone unavailable. Tap Resume" }
        #expect(s.phase == .recording && s.isPaused)

        mic.refuse(nil)
        #expect(await s.resumeAndWait())
        try await wait("recording again") { !s.isPaused }
        mic.say(0.3)
        try await wait("second word") { s.text == "One. Two." }
        let id = try #require(s.recordingId)
        s.stop()
        try await wait("idle") { s.phase == .idle }
        #expect(final == "One. Two.")
        #expect(s.journal?.recording(id)?.state == .transcribed)
        #expect(await s.resumeAndWait() == false, "no take is recording")
    }

    // MARK: Meter

    /// #10: the last sounds do not stay on the meter, and a buffer already on its way does not move it.
    @Test func theMeterIsFlatDuringAPause() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = LateSource()
        let s = session(source)
        s.start(settings: settings, backends: backends) { _, _ in }
        try await wait("recording") { s.phase == .recording }
        for _ in 0..<3 { source.say(0.1) }
        try await wait("three sounds") { s.levels.filter { $0 > 0 }.count == 3 }
        s.pause()
        try await wait("paused") { s.isPaused }
        #expect(s.levels.allSatisfy { $0 == 0 })
        source.say(0.1)
        try await Task.sleep(for: .milliseconds(100))
        #expect(s.levels.allSatisfy { $0 == 0 })

        await source.answer.open()
        #expect(await s.resumeAndWait())
        try await wait("resumed") { !s.isPaused }
        source.say(0.1)
        try await wait("the meter moves again") { s.levels.contains { $0 > 0 } }
        s.cancel()
    }

    // MARK: Limit of a pause

    /// The microphone takes its time to open: the limit runs out in between, and the take goes on.
    @Test func aTapOnResumeStartsTheLimitAgain() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = LateSource()
        let s = try await pausedTake(source)
        s.maxPauseSeconds = 8
        clock.advance(4.5) // less than `suspendedSeconds`: the app is awake
        try await Task.sleep(for: .milliseconds(300))
        s.resume()
        clock.advance(4.5)
        try await letTheMonitorRun()
        #expect(s.phase == .recording && s.isPaused)
        await source.answer.open()
        try await wait("resumed") { !s.isPaused }
        #expect(s.phase == .recording)
        #expect(s.pausedTotal >= 9, "the clock on screen skips the whole pause")
        s.cancel()
    }

    /// iOS suspended the app for the whole pause. The tap in the Live Activity wakes it up, and the monitor of the
    /// pause runs first.
    @Test func theTapThatWakesTheAppIsNotTooLate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = LateSource()
        let s = try await pausedTake(source)
        await source.answer.open()
        // The clock stands still from here: a slow machine never uses up the time left to the tap.
        let wake = clock.now.addingTimeInterval(DictationPauseLimit.seconds + 120)
        s.now = { wake }
        try await letTheMonitorRun()
        #expect(s.phase == .recording && s.isPaused)
        #expect(await s.resumeAndWait())
        try await wait("resumed") { !s.isPaused }
        #expect(s.phase == .recording)
        s.cancel()
    }

    /// The app woke up for something else: the forgotten take still ends, saved.
    @Test func aLongPauseWithNoTapEndsTheTake() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let s = try await pausedTake(LateSource())
        clock.advance(DictationPauseLimit.seconds + 120)
        try await Task.sleep(for: .milliseconds(400))
        clock.advance(DictationPauseLimit.tapSeconds + 1)
        try await wait("end") { s.phase == .idle }
        #expect(s.notice == "Paused for 10 minutes, dictation saved")
    }

    @Test func theLimitWaitsForTheTapAfterASuspension() {
        let start = Date()
        var limit = DictationPauseLimit()
        func over(_ seconds: Double) -> Bool { limit.isOver(since: start, limit: 600, now: start.addingTimeInterval(seconds)) }
        for turn in stride(from: 0.25, to: 600, by: 0.25) where over(turn) { Issue.record("over after \(turn) s") }
        #expect(over(600.25), "awake all along: on time")

        limit = DictationPauseLimit()
        #expect(!over(1))
        #expect(!over(720), "back from a suspension")
        #expect(!over(722.9))
        #expect(over(723.1))

        limit = DictationPauseLimit()
        #expect(!over(720), "suspended before the first turn")
    }
}
