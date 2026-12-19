import Foundation
import Testing
@testable import FondationSpeech

@Suite struct MacMicrophoneOrderTests {
    @Test func firstConnectedEntryWins() {
        #expect(MacMicrophoneOrder.pick(order: ["usb", "airpods"], connected: ["airpods", "usb"]) == "usb")
        #expect(MacMicrophoneOrder.pick(order: ["gone", "airpods"], connected: ["airpods"]) == "airpods")
    }

    @Test func systemOrNothingConnectedKeepsTheSystemInput() {
        #expect(MacMicrophoneOrder.pick(order: ["system", "usb"], connected: ["usb"]) == nil)
        #expect(MacMicrophoneOrder.pick(order: ["gone"], connected: ["usb"]) == nil)
        #expect(MacMicrophoneOrder.pick(order: [], connected: ["usb"]) == nil)
    }

    @Test func readsTheSavedJSONList() throws {
        let d = try #require(UserDefaults(suiteName: "MacMicrophoneOrderTests"))
        defer { d.removePersistentDomain(forName: "MacMicrophoneOrderTests") }
        #expect(MacMicrophoneOrder.savedOrder(d) == [])
        d.set(#"["usb","system"]"#, forKey: MacMicrophoneOrder.key)
        #expect(MacMicrophoneOrder.savedOrder(d) == ["usb", "system"])
    }
}

@Suite struct SilenceFilteringTests {
    static let quiet = AudioChunk(index: 0, start: 0, end: 1, samples: [], hasSpeech: false)
    static let speech = AudioChunk(index: 1, start: 1, end: 2, samples: [], hasSpeech: true)

    @Test func onByDefaultSkipsSilentSegments() throws {
        let d = try #require(UserDefaults(suiteName: "SilenceFilteringTests"))
        defer { d.removePersistentDomain(forName: "SilenceFilteringTests") }
        let s = DictationSettings.load(d)
        #expect(s.skipSilence)
        #expect(!s.sends(Self.quiet))
        #expect(s.sends(Self.speech))
    }

    @Test func offSendsEverySegment() throws {
        let d = try #require(UserDefaults(suiteName: "SilenceFilteringTests.off"))
        defer { d.removePersistentDomain(forName: "SilenceFilteringTests.off") }
        d.set(false, forKey: DictationPrefs.silenceFiltering)
        let s = DictationSettings.load(d)
        #expect(s.sends(Self.quiet))
        #expect(s.sends(Self.speech))
    }
}
