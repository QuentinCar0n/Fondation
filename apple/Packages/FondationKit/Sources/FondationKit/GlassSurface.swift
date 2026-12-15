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
}
