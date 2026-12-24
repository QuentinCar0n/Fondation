import Foundation

/// The engines a dictation can use now, the chosen one first, and what transcribes a segment for each of them. A take
/// that records and a take read again from the journal build the same list (#18): a retry never sends the audio to a
/// Mac or to a provider that the take itself would not have used.
struct DictationEngines: Sendable {
    let order: [DictationEngineKind]
    let transcribers: [DictationEngineKind: any ChunkTranscriber]
    /// Answer of the Mac. Nil: it was not asked, or can't be reached.
    let status: EnvironmentVoiceStatus?

    init(_ settings: DictationSettings, _ backends: DictationBackends, apple: Bool, status: EnvironmentVoiceStatus?, deviceKey: String?) {
        let status = Self.usesTheMac(settings, backends) ? status : nil
        let availability = DictationAvailability(
            apple: apple, network: true,
            mac: settings.macEngine == "apple" ? status?.apple.available == true : status?.localModel == true,
            localModel: status?.localModel == true,
            cloudKey: deviceKey != nil || status?.cloud[settings.cloudProvider.rawValue] == true)
        let order = DictationFallback.order(preferred: settings.engine, availability: availability)
        self.order = backends.isMac ? order.filter { $0 != .mac } : order
        self.status = status
        transcribers = Self.makeTranscribers(settings, environment: backends.environment, deviceKey: deviceKey)
    }

    /// What a take read again from the journal asks, best first.
    var inOrder: [any ChunkTranscriber] { order.compactMap { transcribers[$0] } }

    /// Apple chosen on the iPhone stays on the iPhone: the Mac is not asked, and never gets the audio.
    private static func usesTheMac(_ settings: DictationSettings, _ backends: DictationBackends) -> Bool {
        settings.engine != .apple || backends.isMac
    }

    /// Asks the Mac, and the keychain of this device, only when an engine depends on them.
    static func find(_ settings: DictationSettings, _ backends: DictationBackends, apple: Bool, timeout: TimeInterval) async -> DictationEngines {
        var status: EnvironmentVoiceStatus?
        if usesTheMac(settings, backends), let client = backends.environment {
            status = await client.status(timeout: timeout)
        }
        let deviceKey = settings.engine == .cloud ? CloudSpeechKeychain.key(settings.cloudProvider) : nil
        return DictationEngines(settings, backends, apple: apple, status: status, deviceKey: deviceKey)
    }

    /// Without a key on this device, the cloud goes through the Mac, which holds one or answers that it has none.
    static func makeTranscribers(_ settings: DictationSettings, environment: EnvironmentSpeechClient?,
                                 deviceKey: String?) -> [DictationEngineKind: any ChunkTranscriber] {
        var made: [DictationEngineKind: any ChunkTranscriber] = [.apple: AppleFileTranscriber()]
        if let environment {
            made[.local] = EnvironmentTranscriber(client: environment, kind: .local)
            made[.mac] = EnvironmentTranscriber(client: environment, kind: .mac, macEngine: settings.macEngine)
            made[.cloud] = EnvironmentTranscriber(client: environment, kind: .cloud, provider: settings.cloudProvider, model: settings.cloudModel)
        }
        if let deviceKey {
            made[.cloud] = DirectCloudTranscriber(provider: settings.cloudProvider, model: settings.cloudModel, key: deviceKey)
        }
        return made
    }
}
