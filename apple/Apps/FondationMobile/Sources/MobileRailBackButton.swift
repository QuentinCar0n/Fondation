import SwiftUI
import UIKit

// iPhone Duo (iOS 27) lays its tab and status bars in a side rail, and there the system draws no Back
// button on a chat pushed from the new chat: only the edge swipe went back (button pass of
// 2026-12-21). A normal iPhone keeps the system's own Back, so this button shows only with a rail.

enum MobileSideRail {
    /// The window keeps a strip on one side only (the rail): its left and right safe areas differ.
    /// A phone in landscape has the same inset on both sides, so it never counts.
    @MainActor static var active: Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
        guard let insets = windows.first?.safeAreaInsets else { return false }
        return abs(insets.right - insets.left) > 20
    }
}

/// The standard round Back button: the same 44 pt glass circle as the header's other buttons.
struct MobileRailBackButton: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button { dismiss() } label: { MobileRoundGlyph(symbol: "chevron.backward") }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            .accessibilityIdentifier("BackButton") // the system button's identifier, E2E taps "#BackButton"
    }
}
