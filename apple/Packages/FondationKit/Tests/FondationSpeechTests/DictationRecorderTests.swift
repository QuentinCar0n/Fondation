import Foundation
import Testing
@preconcurrency import AVFoundation
@testable import FondationSpeech

/// Microphone whose refusals the test writes. Open, it sends a quiet buffer every 10 ms, and the words of `say`.
final class FakeMicrophone: DictationMicrophone, @unchecked Sendable {
    /// Where the system says no: before the input is there (`setActive`), or when the engine starts.
    enum Refusal: CaseIterable, Sendable { case activation, start }
    private struct Refused: Error {}

    let engineObject: AnyObject = NSObject()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private let lock = NSLock()
    /// One buffer at a time, like the audio thread.
    private let audio = DispatchQueue(label: "fondation.tests.microphone", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var receive: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var sent = 0
    private var refusal: Refusal?
    private var refusalsLeft = 0
    private var muted = false
    private var _openings: [DictationActivation] = []

    /// Every opening asked so far, refused or not.
    var openings: [DictationActivation] { lock.withLock { _openings } }
    /// Open, and the recorder got audio since.
    var isSending: Bool { lock.withLock { receive != nil && sent > 0 } }
    /// The next openings are refused. Nil: accepted again.
    func refuse(_ refusal: Refusal?, times: Int = .max) { lock.withLock { self.refusal = refusal; refusalsLeft = times } }
    /// It opens, and no audio ever comes.
    func mute() { lock.withLock { muted = true } }
    /// Another input or another format: the recorder opens it again.
    func inputChanged() { NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engineObject) }
    /// One word of `ScriptedEngine`, all its audio at once.
    func say(_ amp: Float) {
        let word = DictationNoLossTests.speech([amp])
        audio.async { self.send(word) }
    }

    func open(_ activation: DictationActivation,
              tap: (AVAudioFormat) -> (@Sendable (AVAudioPCMBuffer) -> Void)) throws -> AVAudioFormat {
        close()
        let refused = lock.withLock { () -> Refusal? in
            _openings.append(activation)
            guard refusalsLeft > 0, let refusal else { return nil }
            refusalsLeft -= 1
            return refusal
        }
        if refused == .activation { throw Refused() }
        let receiver = tap(format)
        if refused == .start { throw Refused() }
        let t = DispatchSource.makeTimerSource(queue: audio)
        t.schedule(deadline: .now(), repeating: 0.01)
        t.setEventHandler { [weak self] in self?.send([Float](repeating: 0.001, count: 240)) }
        lock.withLock { receive = receiver; sent = 0; timer = t }
        t.resume()
        return format
    }

    func pause() { close() }

    func close() {
        let t = lock.withLock { () -> DispatchSourceTimer? in
            defer { timer = nil }
            receive = nil
            return timer
        }
        t?.cancel()
        audio.sync {} // no late buffer: the count of the tries stays exact
    }

    /// On the audio queue.
    private func send(_ samples: [Float]) {
        var off = 0
        while off < samples.count {
            guard let receiver = lock.withLock({ muted ? nil : receive }) else { return }
            let n = min(2048, samples.count - off)
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            b.frameLength = AVAudioFrameCount(n)
            samples.withUnsafeBufferPointer { p in b.floatChannelData![0].update(from: p.baseAddress! + off, count: n) }
            receiver(b)
            lock.withLock { sent += 1 }
            off += n
        }
    }
}

/// Real time, moved forward by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var shift = 0.0
    var now: Date { Date().addingTimeInterval(lock.withLock { shift }) }
    func advance(_ seconds: Double) { lock.withLock { shift += seconds } }
}

/// #19: the system refuses the microphone (call, Siri, app in the background, input gone). The take stays open,
/// paused, with Resume: only the person ends it.
@MainActor @Suite(.serialized)
struct DictationRecorderTests {
    /// What the recorder told the session, in order.
    final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var _pauses: [(paused: Bool, reason: String)] = []
        private var _ends: [String] = []
        var isPaused: Bool { lock.withLock { _pauses.last?.paused ?? false } }
        var reasons: [String] { lock.withLock { _pauses.map { $0.reason } } }
        /// Reasons that end the take.
        var ends: [String] { lock.withLock { _ends } }
        func pause(_ paused: Bool, _ reason: String) { lock.withLock { _pauses.append((paused, reason)) } }
        func end(_ reason: String) { lock.withLock { _ends.append(reason) } }
    }

    private let mic = FakeMicrophone()
    private let told = Told()
    private let clock = TestClock()
    private static let stall = 0.15

    private func recorder(canPause: Bool = true) throws -> DictationRecorder {
        let r = DictationRecorder(stallSeconds: Self.stall, microphone: mic, canPause: canPause)
        let told = self.told, clock = self.clock
        r.now = { clock.now }
        r.onPause = { told.pause($0, $1) }
        r.onInterrupted = { told.end($0) }
        _ = try r.start(buffers: { _ in }, samples: { _, _ in })
        return r
    }

    private func wait(_ what: String, timeout: Double = 10, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { Issue.record("timeout: \(what)"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Time for the watchdog to try again or to end the take, when it still can.
    private func letTheWatchdogRun() async throws { try await Task.sleep(for: .seconds(Self.stall * 3)) }

    /// The call is over, iOS recommends to resume and refuses the microphone.
    @Test(arguments: FakeMicrophone.Refusal.allCases)
    func aRefusedResumeAfterACallLeavesTheTakePaused(_ refusal: FakeMicrophone.Refusal) async throws {
        let r = try recorder()
        defer { r.stop() }
        r.interruptionBegan()
        try await wait("paused") { told.isPaused }
        mic.close() // the call has the microphone
        mic.refuse(refusal)
        let before = mic.openings.count
        r.interruptionEnded(shouldResume: true)
        try await wait("every try") { mic.openings.count >= before + 3 }
        try await letTheWatchdogRun()
        #expect(mic.openings.count == before + 3, "the refused resume is one of the three tries")
        #expect(told.isPaused)
        #expect(told.reasons.last == "Paused. Tap Resume")
        #expect(told.ends.isEmpty)

        mic.refuse(nil)
        #expect(await r.resume())
        #expect(!told.isPaused)
        try await wait("audio again") { mic.isSending }
    }

    /// A refused tap says so, to its caller and on screen. Nothing opens the microphone behind the person's back.
    @Test func aRefusedTapOnResumeSaysSoAndLeavesTheTakePaused() async throws {
        let r = try recorder()
        defer { r.stop() }
        r.pause()
        try await wait("paused") { told.isPaused }
        mic.refuse(.activation)
        let before = mic.openings.count
        #expect(await r.resume() == false)
        #expect(told.reasons == ["Paused", "Microphone unavailable. Tap Resume"])
        try await letTheWatchdogRun()
        #expect(mic.openings.count == before + 1)
        #expect(told.isPaused && told.ends.isEmpty)

        mic.refuse(nil)
        #expect(await r.resume())
        #expect(!told.isPaused)
    }

    /// The headset leaves and the new input does not open.
    @Test func anInputThatDoesNotOpenPausesTheTake() async throws {
        let r = try recorder()
        defer { r.stop() }
        mic.refuse(.start)
        let before = mic.openings.count
        mic.inputChanged()
        try await wait("every try") { mic.openings.count >= before + 3 }
        try await letTheWatchdogRun()
        #expect(mic.openings.count == before + 3)
        #expect(told.reasons == ["Microphone unavailable. Tap Resume"], "said once, at the first refusal")
        #expect(told.isPaused && told.ends.isEmpty)
    }

    @Test func aRefusalThatPassesResumesOnItsOwn() async throws {
        let r = try recorder()
        defer { r.stop() }
        let before = mic.openings.count
        mic.refuse(.start, times: 1)
        mic.inputChanged()
        try await wait("resumed") { told.reasons.contains("Resumed") }
        #expect(told.reasons.first == "Microphone unavailable. Tap Resume")
        #expect(mic.openings.dropFirst(before).contains(.full), "a new try activates the session again")
        try await wait("audio again") { mic.isSending }
        #expect(!told.isPaused && told.ends.isEmpty)
    }

    /// It opens, and no audio comes: the same end as a refusal.
    @Test func aMicrophoneThatStaysSilentIsPaused() async throws {
        mic.mute()
        let r = try recorder()
        defer { r.stop() }
        try await wait("paused") { told.isPaused }
        #expect(told.reasons == ["Microphone stopped. Tap Resume"])
        #expect(mic.openings.count == 4, "the start, then three tries")
        #expect(told.ends.isEmpty)
    }

    /// The Mac composer has no Resume: a take ends there, saved, but not before every try was refused.
    @Test func withNoResumeOnScreenTheTakeEndsAfterTheLastTry() async throws {
        let r = try recorder(canPause: false)
        defer { r.stop() }
        var before = mic.openings.count
        mic.refuse(.start, times: 1)
        mic.inputChanged()
        try await wait("second try") { mic.openings.count >= before + 2 && mic.isSending }
        #expect(told.ends.isEmpty)

        before = mic.openings.count
        mic.refuse(.activation)
        mic.inputChanged()
        try await wait("end") { !told.ends.isEmpty }
        #expect(told.ends == ["Microphone unavailable"])
        #expect(mic.openings.count == before + 3)
        #expect(told.reasons.isEmpty)
    }

    /// The Pause button wins over the end of a call, a new input and the watchdog.
    @Test func aPauseOfThePersonLastsUntilTheirTap() async throws {
        let r = try recorder()
        defer { r.stop() }
        r.pause()
        try await wait("paused") { told.isPaused }
        let before = mic.openings.count
        r.interruptionBegan()
        r.interruptionEnded(shouldResume: true)
        mic.inputChanged()
        try await letTheWatchdogRun()
        #expect(mic.openings.count == before)
        #expect(told.reasons == ["Paused"])
        #expect(told.ends.isEmpty)
    }

    /// iOS says it long after the call, when the app wakes up: nobody expects the microphone to open any more.
    @Test func theMicrophoneNeverOpensByItselfAfterALongPause() async throws {
        let r = try recorder()
        defer { r.stop() }
        r.interruptionBegan()
        try await wait("paused") { told.isPaused }
        clock.advance(DictationPauseLimit.seconds + 60)
        let before = mic.openings.count
        r.interruptionEnded(shouldResume: true)
        try await wait("said") { told.reasons.last == "Paused. Tap Resume" }
        #expect(mic.openings.count == before)
        #expect(await r.resume(), "a tap still opens it")
        #expect(mic.openings.count == before + 1)
    }

    /// Same when iOS suspends the app between two tries.
    @Test func theTriesStopWhenTheAppSlept() async throws {
        let r = try recorder()
        defer { r.stop() }
        let told = self.told, clock = self.clock
        // The app sleeps right at the first refusal, before the watchdog has its turn.
        r.onPause = { told.pause($0, $1); clock.advance(60) }
        mic.refuse(.start)
        let before = mic.openings.count
        mic.inputChanged()
        try await wait("first refusal") { told.isPaused }
        try await letTheWatchdogRun()
        #expect(mic.openings.count == before + 1)
        #expect(told.isPaused && told.ends.isEmpty)
    }
}
