import Foundation

// One status vocabulary for threads, bots, Live Activities, widgets and notifications, on the Mac
// and on iOS (design review 2026-12-18, CORE-2 and BOT-3). The word, the symbol and the tone of a
// status come from here and nowhere else. Lives in FondationWidgetCore so the widget extension reads
// it too; FondationKit re-exports it.

/// A status the user sees. Amber is for `.needsYou` only.
public enum FStatus: String, CaseIterable, Codable, Sendable {
    /// Waits on the user: an approval, a question, a bot that cannot go on without them.
    case needsYou
    case working
    /// Resting. Bots say "Sleeping"; a resting thread shows no status at all.
    case idle
    case paused
    case failed
    case done
    case stopped

    /// The one word, in sentence case.
    public var label: String {
        switch self {
        case .needsYou: "Needs you"
        case .working: "Working"
        case .idle: "Sleeping"
        case .paused: "Paused"
        case .failed: "Failed"
        case .done: "Done"
        case .stopped: "Stopped"
        }
    }

    /// SF Symbol, so a status reads by shape too, not only by color.
    public var symbol: String {
        switch self {
        case .needsYou: "hand.raised.fill"
        case .working: "circle.dotted"
        case .idle: "moon.zzz"
        case .paused: "pause.circle"
        case .failed: "exclamationmark.triangle.fill"
        case .done: "checkmark.circle"
        case .stopped: "stop.circle"
        }
    }

    /// Meaning of the status color.
    public enum Tone: String, Sendable {
        /// The single amber, for "Needs you" only.
        case needsYou
        case primary
        case secondary
        /// System red.
        case danger
        /// System green, discreet.
        case success
    }

    public var tone: Tone {
        switch self {
        case .needsYou: .needsYou
        case .working: .primary
        case .idle, .paused: .secondary
        case .failed, .stopped: .danger
        case .done: .success
        }
    }

    public var isNeedsYou: Bool { self == .needsYou }

    /// The single "Needs you" amber, sRGB hex: darker in light mode so it reads on white. Light is at
    /// least 4.5:1 (WCAG AA) on white, cards, grouped cards and glass (5.37 on white, 4.80 on #F2F2F3).
    public static let needsYouHexLight: UInt32 = 0x9C5B00
    public static let needsYouHexDark: UInt32 = 0xE0A030
    /// Label on a "Needs you" amber fill: white on the deep light amber (5.4:1), ink on the bright
    /// dark amber (white there is only 2.2:1).
    public static let onNeedsYouHexLight: UInt32 = 0xFFFFFF
    public static let onNeedsYouHexDark: UInt32 = 0x1F1400

    // MARK: Wire values

    /// Daemon bot status (`crates/fondation-bots/src/model.rs`). Nil when unknown.
    public init?(botStatus: String) {
        switch botStatus {
        case "idle": self = .idle
        case "working": self = .working
        case "waiting_approval", "blocked": self = .needsYou
        case "paused": self = .paused
        case "stopped": self = .stopped
        default: return nil
        }
    }

    /// Run state of a turn (RunStateDTO.kind). Unknown kinds are still under way.
    public init(turnPhase: String) {
        switch turnPhase {
        case "awaiting_input", "awaiting_approval", "waiting_for_approval", "waiting_for_input": self = .needsYou
        case "completed", "idle", "settled": self = .done
        case "failed", "error", "errored": self = .failed
        case "cancelled", "stopped": self = .stopped
        case "paused_usage_limit": self = .paused
        default: self = .working
        }
    }
}

#if canImport(SwiftUI)
import SwiftUI

public extension FStatus {
    /// The single "Needs you" amber, adapting to light and dark.
    static var needsYouColor: Color { adaptive(light: needsYouHexLight, dark: needsYouHexDark) }

    /// Label colour on a `needsYouColor` fill (white light, ink dark).
    static var onNeedsYouColor: Color { adaptive(light: onNeedsYouHexLight, dark: onNeedsYouHexDark) }

    /// Color of the status word and mark.
    var color: Color {
        switch tone {
        case .needsYou: Self.needsYouColor
        case .primary: .primary
        case .secondary: .secondary
        case .danger: .red
        case .success: .green
        }
    }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        #if canImport(UIKit)
        Color(UIColor { $0.userInterfaceStyle == .dark ? rgb(dark) : rgb(light) })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light)
        })
        #else
        Color(red: Double((dark >> 16) & 0xFF) / 255, green: Double((dark >> 8) & 0xFF) / 255, blue: Double(dark & 0xFF) / 255)
        #endif
    }

    #if canImport(UIKit)
    private static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    #elseif canImport(AppKit)
    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    #endif
}
#endif
