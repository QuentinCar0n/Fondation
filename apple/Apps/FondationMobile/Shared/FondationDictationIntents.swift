import AppIntents
import FondationWidgetCore

// Boutons Stop / Pause / Resume de la Live Activity de dictée. Fichier compilé dans l'app et dans
// l'extension widget : le bouton est dessiné par l'extension, `perform` s'exécute dans l'app
// (LiveActivityIntent), qui a branché FondationDictationBridge au lancement : dans
// `application(_:didFinishLaunchingWithOptions:)`, car iOS lance l'app sans scène pour une action (#19).

struct DictationStopIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop dictation"
    init() {}
    func perform() async throws -> some IntentResult {
        await MainActor.run { FondationDictationBridge.handler?(.stop) }
        return .result()
    }
}

struct DictationPauseIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause dictation"
    init() {}
    func perform() async throws -> some IntentResult {
        await MainActor.run { FondationDictationBridge.handler?(.pause) }
        return .result()
    }
}

/// Resume from the Live Activity while another app is in front: iOS only lets a background app open the
/// microphone through an `AudioRecordingIntent`, with the Live Activity up for the whole take (#19).
struct DictationResumeIntent: LiveActivityIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Resume dictation"
    init() {}
    func perform() async throws -> some IntentResult {
        await MainActor.run { FondationDictationBridge.handler?(.resume) }
        return .result()
    }
}
