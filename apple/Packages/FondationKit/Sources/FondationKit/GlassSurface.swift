import SwiftUI

extension View {
    /// Surface en Liquid Glass (macOS 26 / iOS 26) ; fond plein et bordure avant.
    @ViewBuilder
    public func fondationGlass<S: Shape>(_ shape: S, fallback: Color, border: Color) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(fallback, in: shape).clipShape(shape).overlay(shape.stroke(border, lineWidth: 1))
        }
    }

    /// Liquid Glass surface for bars, banners, capsules and sheets (macOS 26 / iOS 26), optionally
    /// tinted. Before 26: regular material with a hairline border, the closest system look.
    /// `interactive` makes the glass react to touch and pointer (controls only).
    @ViewBuilder
    public func fondationGlass<S: InsettableShape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            self.glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
                .overlay {
                    if let tint { shape.fill(tint.opacity(0.12)).allowsHitTesting(false) }
                }
                .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
    }
}
