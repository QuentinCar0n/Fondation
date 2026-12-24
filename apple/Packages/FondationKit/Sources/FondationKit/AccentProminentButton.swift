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
    @Environment(\.isEnabled) private var isEnabled

    private var tint: Color { fill.map { FStyle.hex($0) } ?? FStyle.accent(scheme) }
    private var label: Color { fill.map { FStyle.hex(AccentMath.bestOn($0)) } ?? FStyle.onAccent(scheme) }

    func body(content: Content) -> some View {
        #if os(macOS)
        content.buttonStyle(MacProminentStyle(glass: glass, tint: tint, label: label))
        #else
        // Disabled, the system drops the accent for a grey: the label picked for the accent (ink on a
        // light accent) was unreadable on it.
        content.prominent(glass: glass).tint(tint).foregroundStyle(isEnabled ? label : Color.primary.opacity(0.45))
        #endif
    }
}

private extension View {
    /// Liquid Glass on 26 and later, bordered before or when `glass` is off.
    @ViewBuilder
    func prominent(glass: Bool) -> some View {
        if glass, #available(macOS 26.0, iOS 26.0, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
    }
}

#if os(macOS)
/// The Mac ignores a label colour set around a prominent button (white on the light dark-mode
/// accents: 2.3:1), so it goes on the label itself. When the window is not in front the system
/// greys the button: the label then takes the system colour, or it disappears on that grey.
private struct MacProminentStyle: PrimitiveButtonStyle {
    let glass: Bool
    let tint: Color
    let label: Color
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role, action: configuration.trigger) {
            configuration.label
                .controlText()
                .foregroundStyle(activeState == .inactive ? AnyShapeStyle(.primary) : AnyShapeStyle(label))
                .opacity(isEnabled ? 1 : 0.5)
        }
        .prominent(glass: glass)
        .tint(tint)
    }
}
#endif
