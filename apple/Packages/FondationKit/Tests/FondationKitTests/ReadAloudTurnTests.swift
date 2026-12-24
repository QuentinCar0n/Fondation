import Foundation
import Testing
@testable import FondationKit
@testable import FondationSpeech

/// The text read aloud beside the sounds and the videos (#29). Nothing is spoken here.
@MainActor @Suite(.serialized)
struct ReadAloudTurnTests {
    /// Not the one of the app: other tests dictate at the same time.
    private let arbiter = AudioSessionArbiter()

    @Test func aPausedReadingWaitsForTheEndOfADictation() {
        let voice = VoiceController(arbiter: arbiter)
        voice.isPaused = true
        var said: String?
        VoiceController.onError = { said = $0 }
        defer { VoiceController.onError = nil }
        let lease = arbiter.acquireDictation()
        voice.resume()
        #expect(voice.isPaused && said == "Read aloud waits until the dictation ends.")
        arbiter.release(lease)
        voice.resume()
        #expect(!voice.isPaused)
    }

    /// Else the button of the headphones would start an old sound over the voice.
    @Test func theReadingIsHeardUntilItIsPaused() {
        let voice = VoiceController(arbiter: arbiter)
        #expect(!MediaPlayback.reading)
        voice.isSpeaking = true
        #expect(MediaPlayback.reading)
        voice.isPaused = true
        #expect(!MediaPlayback.reading)
        voice.stop()
    }
}
