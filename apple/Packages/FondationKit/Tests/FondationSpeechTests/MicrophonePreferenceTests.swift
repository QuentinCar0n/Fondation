import Foundation
import Testing
@testable import FondationSpeech

@Suite struct MicrophonePreferenceTests {
    private let builtIn = MicrophonePreference.Input(name: "iPhone Microphone", builtIn: true)
    private let airpods = MicrophonePreference.Input(name: "AirPods", builtIn: false)
    private let usb = MicrophonePreference.Input(name: "USB Mic", builtIn: false)

    @Test func noSavedOrderLeavesTheSystemChoice() {
        #expect(MicrophonePreference.pick(available: [builtIn, airpods], order: [], forgotten: []) == nil)
    }

    @Test func firstConnectedMicrophoneOfTheOrderWins() {
        let order = ["iPhone Microphone", "AirPods", "Other"]
        #expect(MicrophonePreference.pick(available: [airpods, builtIn], order: order, forgotten: []) == "iPhone Microphone")
        #expect(MicrophonePreference.pick(available: [airpods], order: order, forgotten: []) == "AirPods")
    }

    @Test func otherStandsForAnyUnrankedExternalMicrophone() {
        let order = ["Other", "iPhone Microphone"]
        #expect(MicrophonePreference.pick(available: [builtIn, usb], order: order, forgotten: []) == "USB Mic")
        #expect(MicrophonePreference.pick(available: [builtIn], order: order, forgotten: []) == "iPhone Microphone")
    }

    @Test func aForgottenMicrophoneLosesItsRankAndCountsAsOther() {
        let order = ["AirPods", "iPhone Microphone", "Other"]
        #expect(MicrophonePreference.pick(available: [builtIn, airpods], order: order, forgotten: ["AirPods"]) == "iPhone Microphone")
        #expect(MicrophonePreference.pick(available: [airpods], order: ["iPhone Microphone", "AirPods"], forgotten: ["AirPods"]) == "AirPods")
    }

    @Test func listRoundTrips() {
        let raw = MicrophonePreference.raw(["A", "B c"])
        #expect(MicrophonePreference.list(raw) == ["A", "B c"])
        #expect(MicrophonePreference.list("").isEmpty)
    }
}
