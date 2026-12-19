import Foundation

/// Texts of the on-screen banner (`set_banner`). English, like the apps.
public enum BannerText {
    /// Longest bot name shown; longer names end with an ellipsis.
    public static let maxNameLength = 40

    /// `"<name> is in control"` while running, `"<name> is paused"` while paused, empty when
    /// hidden. Control characters and runs of spaces in the name become one space.
    public static func title(botName: String, state: BannerState.Phase) -> String {
        let name = displayName(botName)
        switch state {
        case .running: return "\(name) is in control"
        case .paused: return "\(name) is paused"
        case .hidden: return ""
        }
    }

    /// `Stop` (global stop) while running, `Resume` while paused, empty when hidden.
    public static func button(_ state: BannerState.Phase) -> String {
        switch state {
        case .running: return "Stop"
        case .paused: return "Resume"
        case .hidden: return ""
        }
    }

    static func displayName(_ raw: String) -> String {
        let words = raw.unicodeScalars
            .map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }
            .joined()
            .split(whereSeparator: \.isWhitespace)
        let name = words.joined(separator: " ")
        if name.isEmpty { return "A bot" }
        if name.count <= maxNameLength { return name }
        return String(name.prefix(maxNameLength)) + "\u{2026}"
    }
}

/// What a banner button asks for.
public enum BannerAction: Sendable, Equatable {
    /// Global stop (`HelperState.requestStop`).
    case stop
    /// Resume the paused bot (`HelperState.requestResume`).
    case resume
}

/// One line of the banner panel: one per bot with a shown banner. `action` nil: no button
/// (a pause the user chose is resumed from Fondation, not from the banner).
public struct BannerRow: Sendable, Equatable {
    public var key: String
    public var title: String
    public var button: String
    public var action: BannerAction?
    public var enabled: Bool

    public init(key: String, title: String, button: String, action: BannerAction?, enabled: Bool) {
        self.key = key
        self.title = title
        self.button = button
        self.action = action
        self.enabled = enabled
    }
}

/// The banner panel's content, from `HelperState`. One panel lists every bot with a running or
/// paused banner, ordered by key (bot id).
public enum BannerModel {
    public static func rows(
        banners: [String: BannerState], stopped: Bool, stopRequested: Bool, resumeRequested: Bool
    ) -> [BannerRow] {
        banners.values
            .filter { $0.phase != .hidden }
            .sorted { $0.key < $1.key }
            .map { banner in
                let title = BannerText.title(botName: banner.botName, state: banner.phase)
                if banner.phase == .running {
                    // A pressed button waits for the daemon's answer.
                    return BannerRow(
                        key: banner.key, title: title, button: BannerText.button(.running),
                        action: .stop, enabled: !(stopped || stopRequested))
                }
                guard banner.resumable else {
                    return BannerRow(key: banner.key, title: title, button: "", action: nil, enabled: false)
                }
                return BannerRow(
                    key: banner.key, title: title, button: BannerText.button(.paused),
                    action: .resume, enabled: !resumeRequested)
            }
    }

    /// Whether a banner button acts on the event that pressed it: never for an event the
    /// helper posted itself (`EventMarker.value` in `eventSourceUserData`), so a bot click
    /// that lands on the banner cannot stop or resume bots.
    public static func shouldHandle(userData: Int64?) -> Bool {
        userData != EventMarker.value
    }

    /// Same keys in the same order, each with or without a button as before: the panel
    /// updates its rows in place (a press the user is holding survives), else it rebuilds.
    public static func sameLayout(_ old: [BannerRow], _ new: [BannerRow]) -> Bool {
        old.map(\.key) == new.map(\.key)
            && old.map { $0.action == nil } == new.map { $0.action == nil }
    }

    /// Rows for the current state, read in one actor hop.
    public static func rows(state: HelperState) async -> [BannerRow] {
        await state.bannerRows()
    }

    /// Runs a button's action on the state; the daemon reads it through `status`.
    public static func perform(_ action: BannerAction, on state: HelperState) async {
        switch action {
        case .stop: await state.requestStop()
        case .resume: await state.requestResume()
        }
    }
}

extension HelperState {
    func bannerRows() -> [BannerRow] {
        BannerModel.rows(
            banners: banners, stopped: stopped, stopRequested: stopRequested,
            resumeRequested: resumeRequested)
    }
}
