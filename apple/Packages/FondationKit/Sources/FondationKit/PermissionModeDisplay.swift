import Foundation

/// How the composer shows a runtime mode (design review THR-3): the shield chip next to the model,
/// on Mac and iOS. Display only: the wire value stays the raw mode (`RuntimeModes.validated`),
/// never escalated (audit SEC3).
public struct PermissionModeDisplay: Equatable, Sendable {
    /// One of `RuntimeModes.all` (an unknown mode reads as `supervised`, like the daemon).
    public let mode: String
    /// Short chip label.
    public let chipTitle: String
    /// Full name, as in the Permissions panel.
    public let title: String
    /// One line on what the agent may do without asking.
    public let detail: String
    /// SF Symbol of the chip.
    public let systemImage: String
    /// Full access shows in the warning tone (system orange); the others stay secondary.
    public let isWarning: Bool

    public init(_ raw: String) {
        mode = RuntimeModes.validated(raw)
        switch mode {
        case RuntimeModes.autoAcceptEdits:
            chipTitle = "Auto edits"
            title = "Auto-accept edits"
            detail = "Auto-approve edits, ask before other actions."
            systemImage = "shield.lefthalf.filled"
            isWarning = false
        case RuntimeModes.auto:
            chipTitle = "Auto"
            title = "Auto"
            detail = "Supported providers approve routine actions; others still ask."
            systemImage = "shield.lefthalf.filled"
            isWarning = false
        case RuntimeModes.fullAccess:
            chipTitle = "Full access"
            title = "Full access"
            detail = "Allow commands and edits without prompts."
            systemImage = "exclamationmark.shield.fill"
            isWarning = true
        default:
            chipTitle = "Ask first"
            title = "Supervised"
            detail = "Ask before commands and file changes."
            systemImage = "checkmark.shield"
            isWarning = false
        }
    }

    /// VoiceOver label of the chip.
    public var accessibilityLabel: String { "Permissions: \(title)" }

    /// Every mode in access order, for pickers.
    public static var all: [PermissionModeDisplay] { RuntimeModes.all.map(PermissionModeDisplay.init) }

    /// Shown when the chip is tapped in Simple mode, where the picker is an advanced control.
    public static let simpleModeNote = "To change it, turn on \"\(UIMode.toggleTitle)\" in Settings > About."
}
