import SwiftUI

/// Shared look of the proactive marks (SPEC 13.7, docs/bots/mockups/today-mockup.png): the pink
/// of the pill, the ✦ and the "Needs you" badge, and the tint of each card's icon tile.
public enum BotProactiveStyle {
    /// Fixed pink of the proactive marks, the same in every theme so the mark reads as one thing.
    public static let pink = T3.hex(0xDB2777)
    /// Lighter pink for text on a pink-tinted background in dark mode.
    public static func pinkText(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xF472B6) : T3.hex(0xBE185D) }
    public static let sparkle = "sparkle"

    /// The single "Needs you" amber (FStatus), not a second one.
    public static var amber: Color { FStatus.needsYouColor }
    public static let blue = T3.hex(0x3B82F6)
    public static let green = T3.hex(0x22C55E)
    public static let violet = T3.hex(0xA855F7)

    /// Symbol and tint of a "Needs you" item's icon tile.
    public static func tile(_ item: BotNeedsYouItem) -> (symbol: String, tint: Color) {
        switch item {
        case .approval: ("hand.raised.fill", amber)
        case .memory: (sparkle, pink)
        case .loop: ("arrow.uturn.backward", blue)
        }
    }

    /// Symbol and tint of a "Done today" row.
    public static func tile(_ item: BotDoneItem) -> (symbol: String, tint: Color) {
        switch item.kind {
        case "briefing":
            item.source == "evening" || item.title.lowercased().contains("evening")
                ? ("moon.stars.fill", violet) : ("sun.horizon.fill", green)
        case "proactive": (sparkle, pink)
        default: ("checkmark.bubble.fill", blue)
        }
    }
}
