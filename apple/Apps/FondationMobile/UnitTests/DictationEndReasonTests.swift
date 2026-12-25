import ActivityKit
import AVFoundation
import FondationKit
import XCTest
@testable import FondationMobile
@testable import FondationSpeech

/// A take that ends by itself says why, a take the person stops does not (#19). The microphone and the engine are
/// stand-ins: no permission, no sound.
@MainActor
final class DictationEndReasonTests: XCTestCase {
    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: MSDictationLive.endReasonKey)
        await Task.detached {
            for a in Activity<FondationDictationAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
        }.value
    }

    /// A take in progress, followed the way the app follows its own.
    private func take() async throws -> (live: MSDictationLive, session: DictationSession, microphone: StillMicrophone) {
        let microphone = StillMicrophone()
        let session = DictationSession(hardware: DictationHardware(makeSource: { microphone }, microphoneAllowed: { true },
                                                                   speechAuthorized: { false }, segmentEngines: [SilentEngine()]))
        let live = MSDictationLive(session: session)
        live.willStart()
        session.start(settings: DictationSettings(engine: .local, language: .en), backends: DictationBackends(environment: nil, isMac: false)) { _, _ in }
        // From the tap on, the person who leaves has the Live Activity: no wait for the first sound.
        XCTAssertEqual(session.phase, .preparing)
        XCTAssertEqual(live.status(session), "starting")
        try await until("recording") { session.phase == .recording }
        // Still no sound: the activity is there, and does not say Recording ("warning" after 1.5 s of silence).
        XCTAssertTrue(["starting", "warning"].contains(live.status(session) ?? "none"))
        return (live, session, microphone)
    }

    private func until(_ what: String, _ ready: () -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while !ready() {
            guard Date() < end else { return XCTFail("timeout: \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testALostMicrophoneSaysWhy() async throws {
        let (live, session, microphone) = try await take()
        microphone.onInterrupted?("Microphone unavailable")
        try await until("the end of the take") { session.phase == .idle }
        XCTAssertEqual(live.endReason, "Microphone unavailable")
        XCTAssertEqual(UserDefaults.standard.string(forKey: MSDictationLive.endReasonKey), "Microphone unavailable")
        live.dismissEnd()
        XCTAssertNil(live.endReason)
    }

    func testAPauseThatLastsTooLongSaysWhy() async throws {
        let (live, session, microphone) = try await take()
        session.maxPauseSeconds = 0.1
        microphone.onPause?(true, "Paused by a call or another app")
        try await until("the end of the take") { session.phase == .idle }
        XCTAssertEqual(live.endReason, "Paused for 0 minutes, dictation saved")
    }

    /// The session has a note at that time, which is not the reason of the end.
    func testAStopOfThePersonHasNoReason() async throws {
        let (live, session, microphone) = try await take()
        microphone.onPause?(false, "Resumed")
        try await until("the note") { session.notice == "Resumed" }
        live.holdWhileFinishing()
        session.stop()
        try await until("the end of the take") { session.phase == .idle }
        XCTAssertNil(live.endReason)
    }

    func testACancelledTakeHasNoReason() async throws {
        let (live, session, microphone) = try await take()
        microphone.onPause?(false, "Resumed")
        try await until("the note") { session.notice == "Resumed" }
        session.cancel()
        try await Task.sleep(for: .milliseconds(100)) // the turn that would say it
        XCTAssertNil(live.endReason)
    }
}

/// Opens and gives no audio. Its callbacks play what iOS does to a take.
private final class StillMicrophone: DictationAudioSource, @unchecked Sendable {
    var onInterrupted: (@Sendable (String) -> Void)?
    var onPause: (@Sendable (Bool, String) -> Void)?
    var name: String { "still" }
    func pause() {}
    func resume() {}
    func resume() async -> Bool { true } // the form of the recorder that waits for the microphone
    func start(buffers: @escaping Buffers, samples: @escaping Samples) throws -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    }
    func stop() {}
}

private struct SilentEngine: ChunkTranscriber {
    let kind = DictationEngineKind.local
    func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
        ChunkTranscript(text: "", language: nil, engine: "still")
    }
}
