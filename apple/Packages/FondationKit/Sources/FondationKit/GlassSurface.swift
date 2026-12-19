import SwiftUI

extension View {
    /// Surface en Liquid Glass (macOS 26 / iOS 26) ; fond plein et bordure avant.
    @ViewBuilder
    public func fondationGlass<S: Shape>(_ shape: S, fallback: Color, border: Color) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            self.modifier(GlassOpacityShapeGlass(shape: shape)).modifier(GlassOpacityBacking(shape: shape))
        } else {
            self.background(fallback, in: shape).clipShape(shape).overlay(shape.stroke(border, lineWidth: 1))
        }
    }

    /// Liquid Glass surface for bars, banners, capsules and sheets (macOS 26 / iOS 26), optionally
    /// tinted. Before 26: regular material with a hairline border, the closest system look.
    /// `interactive` makes the glass react to touch and pointer (controls only).
    public func fondationGlass<S: InsettableShape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        self.modifier(GlassOpacityGlass(shape: shape, tint: tint, interactive: interactive))
            .modifier(GlassOpacityBacking(shape: shape))
    }
}
