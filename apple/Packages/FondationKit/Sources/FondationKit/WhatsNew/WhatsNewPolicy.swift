import Foundation

// When the "What's New" sheet shows by itself: once per edition, after an update. A fresh install
// never sees release notes (onboarding introduces the app); the same version again shows nothing.
//
// Flags, for proofs and the E2E bench (argument `-FONDATION_WHATS_NEW <v>` or environment
// `FONDATION_WHATS_NEW=<v>`; the last argument wins, then the environment):
//   1  show at every launch          0  never show by itself
// E2E builds (bundle id ending in `.e2e`) never show it by itself either, so a bench scenario is
// never covered by the sheet unless it asks for it with `1`.

public enum WhatsNewFlag: Equatable, Sendable {
    case auto, always, never

    public static func read(arguments: [String] = ProcessInfo.processInfo.arguments,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> WhatsNewFlag {
        let key = "-FONDATION_WHATS_NEW"
        var raw: String?
        for (i, arg) in arguments.enumerated() where arg == key && i + 1 < arguments.count {
            raw = arguments[i + 1]
        }
        switch raw ?? environment["FONDATION_WHATS_NEW"] {
        case "1", "YES", "true": return .always
        case "0", "NO", "false": return .never
        default: return .auto
        }
    }
}

/// What the app remembers between launches.
public struct WhatsNewState: Equatable, Sendable {
    /// Edition id of the last sheet the user closed (or that a fresh install skipped).
    public var seenEditionId: String?
    /// Marketing version of the last launch. Nil before the first launch with this feature.
    public var lastLaunchedVersion: String?

    public init(seenEditionId: String? = nil, lastLaunchedVersion: String? = nil) {
        self.seenEditionId = seenEditionId
        self.lastLaunchedVersion = lastLaunchedVersion
    }
}

public enum WhatsNewPolicy {
    /// The edition to show at this launch (nil: none) and the state to save right away.
    /// - Parameter hasPriorUsage: the app was used before this feature existed (a saved connection,
    ///   finished onboarding...). It tells an update from a fresh install when nothing is saved yet.
    public static func decide(notes: ReleaseNotes, appVersion: String, state: WhatsNewState,
                              flag: WhatsNewFlag, isBenchBuild: Bool = false,
                              hasPriorUsage: Bool = false) -> (show: ReleaseEdition?, state: WhatsNewState) {
        var next = state
        next.lastLaunchedVersion = appVersion
        guard let edition = notes.edition(for: appVersion) else { return (nil, next) }
        switch flag {
        case .never: return (nil, next)
        case .always: return (edition, next)
        case .auto: break
        }
        if isBenchBuild { return (nil, next) }
        let freshInstall = state.lastLaunchedVersion == nil && state.seenEditionId == nil && !hasPriorUsage
        if freshInstall {
            // The notes of the version a user starts with are not news: mark them seen.
            next.seenEditionId = edition.id
            return (nil, next)
        }
        if state.seenEditionId == edition.id { return (nil, next) }
        return (edition, next)
    }
}

/// The policy applied to UserDefaults, once per launch.
public final class WhatsNewStore: @unchecked Sendable {
    /// Same key as the first iOS sheet, so people who saw it are not shown it again.
    public static let seenKey = "fondation.whatsNew.seen"
    public static let lastVersionKey = "fondation.whatsNew.lastVersion"

    private let defaults: UserDefaults
    public let notes: ReleaseNotes
    public let appVersion: String
    /// Edition to show by itself at this launch, decided when the store is made.
    public let pending: ReleaseEdition?

    public init(defaults: UserDefaults = .standard, notes: ReleaseNotes = .bundled,
                appVersion: String = WhatsNewStore.bundleVersion, flag: WhatsNewFlag = .read(),
                isBenchBuild: Bool = WhatsNewStore.isBenchBundle, hasPriorUsage: Bool) {
        self.defaults = defaults
        self.notes = notes
        self.appVersion = appVersion
        let state = WhatsNewState(seenEditionId: defaults.string(forKey: Self.seenKey),
                                  lastLaunchedVersion: defaults.string(forKey: Self.lastVersionKey))
        let decision = WhatsNewPolicy.decide(notes: notes, appVersion: appVersion, state: state, flag: flag,
                                             isBenchBuild: isBenchBuild, hasPriorUsage: hasPriorUsage)
        pending = decision.show
        // Proof flags leave the saved state alone: a forced sheet must not hide the real one later.
        if flag == .auto { save(decision.state) }
    }

    /// The edition of the running version, for Settings > About and Help > What's New.
    public var current: ReleaseEdition? { notes.edition(for: appVersion) }

    /// The user closed the sheet of this edition (Continue, close button, swipe, Esc).
    public func markSeen(_ edition: ReleaseEdition) {
        defaults.set(edition.id, forKey: Self.seenKey)
    }

    private func save(_ state: WhatsNewState) {
        defaults.set(state.seenEditionId, forKey: Self.seenKey)
        defaults.set(state.lastLaunchedVersion, forKey: Self.lastVersionKey)
    }

    public static var bundleVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    public static var isBenchBundle: Bool { Bundle.main.bundleIdentifier?.hasSuffix(".e2e") ?? false }
}
