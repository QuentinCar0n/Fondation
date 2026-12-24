import Foundation

// Live Activity d'une dictée sur l'iPhone : point rouge, durée et niveau pendant l'écoute, pause
// visible, alerte quand le micro ne capte rien, puis « Transcribing… » après l'arrêt. Lancée et mise à
// jour par l'app (MSDictationActivity), sans push. Partagée par l'app et l'extension widget.

/// Textes de la Live Activity, identiques sur l'écran verrouillé et dans la Dynamic Island.
public enum FondationDictationText {
    public static func headline(_ status: String, segments: Int = 0) -> String {
        switch status {
        case "starting": "Starting\u{2026}"
        case "paused": "Paused"
        case "warning": "Mic not picking up"
        case "transcribing": segments > 0 ? "Transcribing\u{2026} \(segments) segment\(segments == 1 ? "" : "s")" : "Transcribing\u{2026}"
        case "done": "Transcribed"
        case "saved": "Saved, transcribes in Fondation"
        case "stopped": "Recording stopped"
        default: "Recording"
        }
    }

    /// The take is open: the activity shows its time and Stop.
    public static func isOpen(_ status: String) -> Bool { ["starting", "recording", "warning", "paused"].contains(status) }

    /// The take is over: no time, no level, no buttons.
    public static func isFinal(_ status: String) -> Bool { ["done", "saved", "stopped"].contains(status) }

    /// Second line of a take cut by a kill: its audio is in the journal.
    public static let onOpen = "Transcribes when you open Fondation"

    /// Status and second line once the content is stale (#19). The app renews it as long as it runs: when it no
    /// longer does, iOS has killed or suspended it, and nothing records any more.
    public static func stale(_ status: String) -> (status: String, message: String?) {
        switch status {
        case "starting": ("stopped", nil)
        case "recording", "warning", "paused": ("stopped", onOpen)
        case "transcribing": ("saved", nil)
        default: (status, nil)
        }
    }

    /// Headline and reason of a take that ended by itself, as one line for the banner of the app.
    public static func ended(_ reason: String) -> String {
        "\(headline("stopped")): \(reason.prefix(1).lowercased())\(reason.dropFirst())"
    }

    /// Recorded time as text, "1:23" or "1:02:03". The clock drawn by iOS is cut in a narrow Dynamic Island.
    public static func clock(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds))
        return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60)
            : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

/// How long the activity can be believed with no news from the app (`ActivityContent.staleDate`, #19).
public enum FondationDictationFreshness {
    /// Seconds between an update and its stale date.
    static let window: TimeInterval = 20
    /// With nothing else to send, the date alone is sent again once it moved by this much. iOS limits the updates
    /// and can draw them some seconds late: few of them, and each one leaves long before the last date is reached.
    static let renewal: TimeInterval = 4

    /// `maxPause`: the longest pause of a take. iOS can suspend the app during a pause, so nobody renews that date:
    /// it is the end of the longest pause, plus some time for the app to end the take itself.
    public static func staleDate(_ status: String, pausedAt: Date?, maxPause: TimeInterval, now: Date) -> Date? {
        if FondationDictationText.isFinal(status) { return nil }
        if status == "paused", let pausedAt { return pausedAt.addingTimeInterval(maxPause + window) }
        return now.addingTimeInterval(window)
    }

    /// `sent`: the stale date of the last update.
    public static func mustRenew(_ date: Date?, sent: Date?) -> Bool {
        guard let date else { return false }
        return sent.map { date.timeIntervalSince($0) >= renewal } ?? true
    }
}

/// Last content of the activity of a take that is over, and how long it stays on the Lock Screen (#19).
public struct FondationDictationEnd: Equatable, Sendable {
    public let status: String
    public let message: String?
    /// Seconds. 0: the activity goes away at once.
    public let stays: TimeInterval

    /// `reason`: why the take ended when nobody stopped it. `empty`: it was cancelled or never started, there is no
    /// audio and no text. `kept`: its audio still waits for a text. `away`: the person is not in the app, whose
    /// banner says the reason too.
    public init(reason: String?, empty: Bool, kept: Bool, away: Bool) {
        if let reason {
            status = "stopped"; message = reason; stays = away ? 10 * 60 : 4
        } else {
            status = kept ? "saved" : "done"; message = nil; stays = empty ? 0 : 4
        }
    }
}

#if os(iOS) && canImport(ActivityKit)
import ActivityKit

public struct FondationDictationAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        /// starting | recording | paused | warning | transcribing | done | saved | stopped
        public var status: String
        public var startedAt: Date
        /// Niveau du micro (0…1), rafraîchi environ une fois par seconde.
        public var level: Double
        /// Segments encore en transcription.
        public var segments: Int
        /// Raison d'une pause, d'une alerte ou d'une fin que personne n'a demandée.
        public var message: String?
        /// Start of the current pause: the clock stops there (`FondationDictationText.clock`). `startedAt`
        /// already skips earlier pauses, so the clock shows recorded time (#19).
        public var pausedAt: Date?
        /// Journal take of the activity (`fondation://dictation?take=`).
        public var takeId: String?

        public init(status: String, startedAt: Date, level: Double = 0, segments: Int = 0, message: String? = nil,
                    pausedAt: Date? = nil, takeId: String? = nil) {
            self.status = status; self.startedAt = startedAt; self.level = level; self.segments = segments; self.message = message
            self.pausedAt = pausedAt; self.takeId = takeId
        }

        /// What the activity shows (`ActivityViewContext.isStale`).
        public func shown(stale: Bool) -> Self {
            guard stale, !FondationDictationText.isFinal(status) else { return self }
            let cut = FondationDictationText.stale(status)
            return Self(status: cut.status, startedAt: startedAt, message: cut.message, takeId: takeId)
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
    /// Resume, once the microphone has answered: false when it stays closed. Nil: no take is recording here.
    public static var resume: (@MainActor () async -> Bool?)?
}
