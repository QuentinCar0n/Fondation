import SwiftUI

// The one accent-filled button look, shared so every primary action reads the same and stays
// readable: Liquid Glass prominent on macOS 26 and iOS 26, bordered prominent before, tinted with
// the theme accent, the label on.onAccent (at least 4.5:1 on the accent, light and dark).
// Without the explicit label colour the system drew white on the light dark-mode accents
// (indigo #8EA5FD: 2.3:1).

public extension View {
    /// Primary action in the theme accent. `glass: false` keeps the bordered style everywhere
    /// (static renders, surfaces that must stay opaque).
    func fAccentProminentButton(glass: Bool = true) -> some View {
        modifier(AccentProminentButton(glass: glass, fill: nil))
    }

    /// Primary action on a fixed colour that is not the accent (a brand or warning fill), the label
    /// picked by contrast (white or ink, whichever reads best on `fill`).
    func fProminentButton(fill: UInt32, glass: Bool = true) -> some View {
        modifier(AccentProminentButton(glass: glass, fill: fill))
    }
}

private struct AccentProminentButton: ViewModifier {
    let glass: Bool
    let fill: UInt32?
    @Environment(\.colorScheme) private var scheme
    #if os(macOS)
    /// An inactive window greys the button: a label coloured for the accent disappears on that grey.
    @Environment(\.controlActiveState) private var activeState
    private var greyed: Bool { activeState == .inactive }
    #else
    private var greyed: Bool { false }
    #endif

    private var tint: Color { fill.map { FStyle.hex($0) } ?? FStyle.accent(scheme) }
    private var label: AnyShapeStyle {
        if greyed { return AnyShapeStyle(.primary) }
        return AnyShapeStyle(fill.map { FStyle.hex(AccentMath.bestOn($0)) } ?? FStyle.onAccent(scheme))
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if glass, #available(macOS 26.0, iOS 26.0, *) {
            content.buttonStyle(.glassProminent).tint(tint).foregroundStyle(label)
        } else {
            content.buttonStyle(.borderedProminent).tint(tint).foregroundStyle(label)
        }
    }
}
