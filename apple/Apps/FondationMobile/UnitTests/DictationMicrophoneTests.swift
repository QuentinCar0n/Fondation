import FondationKit
import XCTest
@testable import FondationMobile

/// The microphone of a composer during a take (#10): it says what the take does, and in every chat it can stop it.
@MainActor
final class DictationMicrophoneTests: XCTestCase {
    private let all: [DictationVoiceState] = [.idle, .preparing, .listening, .paused, .transcribing]

    func testAPauseIsNotListening() {
        XCTAssertEqual(DictationVoiceState(.recording, paused: true), .paused)
        XCTAssertEqual(DictationVoiceState(.recording, paused: false), .listening)
        XCTAssertEqual(DictationVoiceState(.idle, paused: false), .idle)
        XCTAssertEqual(DictationVoiceState(.preparing, paused: false), .preparing)
        XCTAssertEqual(DictationVoiceState(.finishing, paused: false), .transcribing)
    }

    /// From the tap on, a pause included: a second tap keeps what was said.
    func testATapEndsTheTakeUntilItBecomesText() {
        XCTAssertEqual(all.filter { $0.stops }, [.preparing, .listening, .paused])
    }

    /// With Raw audio on, the microphone of another chat neither showed nor stopped the take.
    func testRawAudioNeverHidesATake() {
        XCTAssertEqual(all.filter { MobileComposerVoiceControl.showsRawAudio(true, $0) }, [.idle])
        XCTAssertEqual(all.filter { MobileComposerVoiceControl.showsRawAudio(false, $0) }, [])
    }

    func testTheIPadShowsThePauseInTheChatOfTheTake() {
        func shows(_ state: DictationVoiceState = .paused, isPad: Bool = true, in draft: String = "thr_a") -> Bool {
            MobileComposerVoiceControl.showsPause(isPad: isPad, state, draft: draft, owner: "thr_a")
        }
        XCTAssertTrue(shows())
        XCTAssertFalse(shows(in: "thr_b"), "flat bars, a tap stops the take")
        XCTAssertFalse(shows(isPad: false), "the iPhone has its recording row")
        XCTAssertEqual(all.filter { shows($0) }, [.paused])
    }
}
