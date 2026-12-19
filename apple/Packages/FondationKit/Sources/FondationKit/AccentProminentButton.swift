import SwiftUI

// The one accent-filled button look, shared so every primary action reads the same and stays
// readable: Liquid Glass prominent on macOS 26 and iOS 26, bordered prominent before, tinted with
// the theme accent, the label on T3.onAccent (at least 4.5:1 on the accent, light and dark).
// Without the explicit label colour the system drew white on the light dark-mode accents
// (indigo #8EA5FD: 2.3:1).

public extension View {
    /// Primary action in the theme accent. `glass: false` keeps the bordered style everywhere
    /// (static renders, surfaces that must stay opaque).
    func fAccentProminentButton(glass: Bool = true) -> some View {
        modifier(AccentProminentButton(glass: glass))
    }
}

private struct AccentProminentButton: ViewModifier {
    let glass: Bool
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if glass, #available(macOS 26.0, iOS 26.0, *) {
            content.buttonStyle(.glassProminent).tint(T3.accent(scheme)).foregroundStyle(T3.onAccent(scheme))
        } else {
            content.buttonStyle(.borderedProminent).tint(T3.accent(scheme)).foregroundStyle(T3.onAccent(scheme))
        }
    }
}
