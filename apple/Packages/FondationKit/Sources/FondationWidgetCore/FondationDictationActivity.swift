import Foundation

// Live Activity d'une dictée sur l'iPhone : point rouge, durée et niveau pendant l'écoute, pause
// visible, alerte quand le micro ne capte rien, puis « Transcribing… » après l'arrêt. Lancée et mise à
// jour par l'app (MSDictationActivity), sans push. Partagée par l'app et l'extension widget.

/// Textes de la Live Activity, identiques sur l'écran verrouillé et dans la Dynamic Island.
public enum FondationDictationText {
    public static func headline(_ status: String, segments: Int = 0) -> String {
        switch status {
        case "paused": "Paused"
        case "warning": "Mic not picking up"
        case "transcribing": segments > 0 ? "Transcribing\u{2026} \(segments) segment\(segments == 1 ? "" : "s")" : "Transcribing\u{2026}"
        case "done": "Transcribed"
        case "saved": "Saved, transcribes in Fondation"
        default: "Recording"
        }
    }
}

#if os(iOS) && canImport(ActivityKit)
import ActivityKit

public struct FondationDictationAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        /// recording | paused | warning | transcribing | done | saved
        public var status: String
        public var startedAt: Date
        /// Niveau du micro (0…1), rafraîchi environ une fois par seconde.
        public var level: Double
        /// Segments encore en transcription.
        public var segments: Int
        /// Raison d'une pause ou d'une alerte.
        public var message: String?
        /// Start of the current pause: the clock stops there (`Text(timerInterval:pauseTime:)`). `startedAt`
        /// already skips earlier pauses, so the clock shows recorded time (#19).
        public var pausedAt: Date?
        /// Journal take of the activity (`fondation://dictation?take=`).
        public var takeId: String?

        public init(status: String, startedAt: Date, level: Double = 0, segments: Int = 0, message: String? = nil,
                    pausedAt: Date? = nil, takeId: String? = nil) {
            self.status = status; self.startedAt = startedAt; self.level = level; self.segments = segments; self.message = message
            self.pausedAt = pausedAt; self.takeId = takeId
        }
    }

    /// Titre du brouillon qui reçoit le texte.
    public var label: String

    public init(label: String) { self.label = label }
}
#endif

/// Actions des boutons de la Live Activity (App Intents), exécutées dans le processus de l'app.
public enum FondationDictationAction: String, Sendable { case stop, pause, resume }

@MainActor
public enum FondationDictationBridge {
    /// Branché par l'app au lancement ; nil dans l'extension widget. False: there was no take to act on.
    public static var handler: ((FondationDictationAction) -> Bool)?
}
