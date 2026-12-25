import SwiftUI

/// The height of a thin separator: half a point, and never less than one pixel. On a screen with one
/// pixel per point, half a point falls between two pixels and one line of two is not drawn.
public enum HairlineHeight {
    public static func points(_ wanted: CGFloat = 0.5, scale: CGFloat) -> CGFloat { max(wanted, 1 / max(scale, 1)) }
}

private struct HairlineHeightModifier: ViewModifier {
    let wanted: CGFloat
    @Environment(\.displayScale) private var displayScale
    func body(content: Content) -> some View { content.frame(height: HairlineHeight.points(wanted, scale: displayScale)) }
}

public extension View {
    /// Use it in place of `.frame(height: 0.5)`.
    func hairlineHeight(_ wanted: CGFloat = 0.5) -> some View { modifier(HairlineHeightModifier(wanted: wanted)) }
}
