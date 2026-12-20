import FondationKit
import SwiftUI

// Round header buttons on iPhone (thread, landing, full list, Settings): one shared look, a true
// 44 pt circle of Liquid Glass drawn by the label itself. The system glass of a toolbar item
// follows the width of its content, so a wide glyph (the ellipsis) and a tall one (the compose
// pencil) got shapes that were not the same circle. Each item that shows one of these labels
// hides the system glass (`.withoutGlass()`), so only this circle draws.

/// Label of a round header button: the symbol at one optical size in a fixed 44 pt circle.
struct MobileRoundGlyph: View {
    let symbol: String
    var size: CGFloat = 17
    var weight: Font.Weight = .medium
    /// Optical nudge for symbols whose mass sits off their frame's center (the compose pencil).
    var nudge: CGSize = .zero

    static let diameter: CGFloat = 44

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(MStyle.fg)
            .offset(nudge)
            .frame(width: Self.diameter, height: Self.diameter)
            .modifier(MobileRoundGlass())
            .contentShape(Circle())
            .accessibilityShowsLargeContentViewer()
    }

    /// The compose symbol: a little smaller than the ellipsis, moved up and right so the square,
    /// not the pencil tip, sits on the circle's center.
    static func compose() -> MobileRoundGlyph {
        MobileRoundGlyph(symbol: "square.and.pencil", size: 16, weight: .medium, nudge: CGSize(width: 1, height: -1))
    }
}

/// The circle behind a round header button: interactive Liquid Glass on iOS 26, a material before.
struct MobileRoundGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.regularMaterial, in: Circle())
        }
    }
}

/// The Notifications bell as a round header button, with the same red count badge as
/// `NoticeInboxButton` (white on #B00010 reads at 7.4:1).
struct MobileRoundBell: View {
    var center = NoticeCenter.shared

    var body: some View {
        let count = center.needsYouCount
        Button { center.toggleInbox() } label: {
            MobileRoundGlyph(symbol: "bell", weight: .regular)
                .symbolEffect(.bounce, value: count)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Notifications")
        .accessibilityValue(count > 0 ? "\(count) waiting" : "")
        .overlay(alignment: .topTrailing) {
            if count > 0 {
                Text("\(min(count, 99))")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
                    .background(FStyle.hex(0xB00010), in: Capsule())
                    .offset(x: 2, y: -2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
