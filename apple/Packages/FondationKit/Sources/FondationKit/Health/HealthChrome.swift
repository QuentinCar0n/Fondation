import SwiftUI

// Shared chrome of the Health page: one surface for every card, the system Liquid Glass button
// styles, and the iPhone navigation bar (large title, glass toolbar items, system back button).

extension View {
    /// The one card surface of the Health page: a quiet fill, no border, no gradient.
    func healthSurface(_ scheme: ColorScheme, radius: CGFloat = 12) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(T3.pill(scheme).opacity(0.55)))
    }

    /// System Liquid Glass button (`.glass`, or `.glassProminent` for the one primary action),
    /// bordered styles before macOS 26 / iOS 26.
    /// The prominent one takes the theme accent (coral in Claude, the Codex accent otherwise),
    /// never the system blue.
    func healthGlassButton(prominent: Bool = false) -> some View {
        modifier(HealthGlassButtonStyle(prominent: prominent))
    }
}

private struct HealthGlassButtonStyle: ViewModifier {
    let prominent: Bool
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            if prominent { content.buttonStyle(.glassProminent).tint(T3.accent(scheme)) } else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent).tint(T3.accent(scheme)) } else { content.buttonStyle(.bordered) }
        }
    }
}

/// iPhone and iPad: the page sits in the app's NavigationStack, so the title, the back button and
/// the toolbar items are the system ones (Liquid Glass on iOS 26, interactive swipe back).
/// The Mac keeps its own header (`HealthPage.header`).
struct HealthNavChrome<Menu: View>: ViewModifier {
    let active: Bool
    let title: String
    let showsMenu: Bool
    @ViewBuilder let menu: () -> Menu
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        #if os(iOS)
        if active {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    if showsMenu {
                        ToolbarItem(placement: .topBarTrailing) {
                            SwiftUI.Menu { menu() } label: { Label("More", systemImage: "ellipsis") }
                                .tint(T3.textStrong(scheme))
                        }
                    }
                }
        } else {
            content
        }
        #else
        content
        #endif
    }
}
