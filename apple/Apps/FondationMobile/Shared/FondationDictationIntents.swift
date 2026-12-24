import AppIntents
import FondationWidgetCore

// Boutons Stop / Pause / Resume de la Live Activity de dictée. Fichier compilé dans l'app et dans
// l'extension widget : le bouton est dessiné par l'extension, `perform` s'exécute dans l'app
// (LiveActivityIntent), qui a branché FondationDictationBridge au lancement : dans
// `application(_:didFinishLaunchingWithOptions:)`, car iOS lance l'app sans scène pour une action (#19).
// The same intents are the dictation actions of Shortcuts and Siri (#3): with no take running they say so.

struct DictationStopIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Dictation"
    static let description = IntentDescription("Stops the dictation and keeps its text.", categoryName: "Dictation", searchKeywords: ["voice", "microphone"])
    init() {}
    func perform() async throws -> some IntentResult {
        try await DictationIntentError.run(.stop)
        return .result()
    }
}

struct DictationPauseIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause Dictation"
    static let description = IntentDescription("Pauses the dictation.", categoryName: "Dictation", searchKeywords: ["voice", "microphone"])
    init() {}
    func perform() async throws -> some IntentResult {
        try await DictationIntentError.run(.pause)
        return .result()
    }
}

/// Resume from the Live Activity while another app is in front: iOS only lets a background app open the
/// microphone through an `AudioRecordingIntent`, with the Live Activity up for the whole take (#19).
struct DictationResumeIntent: LiveActivityIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Resume Dictation"
    static let description = IntentDescription("Resumes a paused dictation.", categoryName: "Dictation", searchKeywords: ["voice", "microphone"])
    init() {}
    func perform() async throws -> some IntentResult {
        try await DictationIntentError.resume()
        return .result()
    }
}

enum DictationIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notDictating, microphoneRefused

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notDictating: "No dictation is running."
        case .microphoneRefused: "Microphone unavailable. The dictation is still paused."
        }
    }

    @MainActor static func run(_ action: FondationDictationAction) throws {
        guard FondationDictationBridge.handler?(action) == true else { throw notDictating }
    }

    /// Waits for the microphone: a background app opens it under the action, which must not end first (#19).
    @MainActor static func resume() async throws {
        guard let open = await FondationDictationBridge.resume?() else { return try run(.resume) }
        guard open else { throw microphoneRefused }
    }
}
