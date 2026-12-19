import AppIntents
import FondationWidgetCore

// Boutons Stop / Pause / Resume de la Live Activity de dictée. Fichier compilé dans l'app et dans
// l'extension widget : le bouton est dessiné par l'extension, `perform` s'exécute dans l'app
// (LiveActivityIntent), qui a branché FondationDictationBridge au lancement.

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

struct DictationResumeIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Resume dictation"
    init() {}
    func perform() async throws -> some IntentResult {
        await MainActor.run { FondationDictationBridge.handler?(.resume) }
        return .result()
    }
}
