import Foundation
import Testing
@testable import FondationSpeech

/// #18: the engines of a take. The retry of a saved take asks the same ones, so its audio goes nowhere else.
struct DictationEnginesTests {
    private let mac = EnvironmentSpeechClient(baseURL: URL(string: "http://127.0.0.1:9")!) // never asked here
    /// The Mac has all of it: Whisper, Apple, and the key of the provider.
    private let everything = EnvironmentVoiceStatus(helper: true, apple: .init(available: true), whisper: .init(model: "large-v3-turbo"),
                                                    cloud: ["openai": true])

    /// The engines a retry asks, in order. `key`: the key of the provider on this device.
    private func asked(_ engine: DictationEngineKind, isMac: Bool = false, apple: Bool = true, status: EnvironmentVoiceStatus?,
                       key: String? = "key") -> [DictationEngineKind] {
        DictationEngines(DictationSettings(engine: engine), DictationBackends(environment: mac, isMac: isMac), apple: apple, status: status,
                         deviceKey: key).inOrder.map(\.kind)
    }

    /// The Mac answers and the device has a key: the person chose Apple all the same.
    @Test func withAppleChosenTheAudioStaysOnTheDevice() {
        #expect(asked(.apple, status: everything) == [.apple])
        #expect(asked(.apple, isMac: true, status: everything) == [.apple, .local], "the model of this Mac")
        #expect(asked(.apple, apple: false, status: everything).isEmpty)
    }

    @Test func theOtherEnginesKeepTheirFallbacks() {
        #expect(asked(.local, status: everything) == [.local, .mac, .apple])
        #expect(asked(.local, isMac: true, status: everything) == [.local, .apple])
        #expect(asked(.mac, status: everything) == [.mac, .apple])
        #expect(asked(.cloud, status: everything) == [.cloud, .local, .mac, .apple])
        #expect(asked(.cloud, status: everything, key: nil) == [.cloud, .local, .mac, .apple], "with the key of the Mac")
    }

    @Test func nobodyIsLeftWhenTheMacIsAwayAndAppleRefused() {
        #expect(asked(.local, apple: false, status: nil).isEmpty)
        #expect(asked(.cloud, apple: false, status: nil, key: nil).isEmpty)
        #expect(asked(.cloud, apple: false, status: nil) == [.cloud], "straight from this device")
        let empty = EnvironmentVoiceStatus(helper: true, apple: .init(available: false), whisper: .init(model: nil), cloud: [:])
        #expect(asked(.local, apple: false, status: empty).isEmpty, "the Mac answers, and has no model")
    }

    @Test func theCloudGoesThroughTheMacWithoutAKeyOnThisDevice() {
        func cloud(_ environment: EnvironmentSpeechClient?, key: String?) -> String? {
            let made = DictationEngines.makeTranscribers(DictationSettings(engine: .cloud), environment: environment, deviceKey: key)
            return made[.cloud].map { String(describing: type(of: $0)) }
        }
        #expect(cloud(mac, key: "key") == "DirectCloudTranscriber")
        #expect(cloud(mac, key: nil) == "EnvironmentTranscriber")
        #expect(cloud(nil, key: nil) == nil)
    }
}
