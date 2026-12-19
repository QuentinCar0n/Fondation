import SwiftUI

/// Settings > Appearance > Glass opacity (Mac, 40...100 %, default 80). 80 keeps the system glass
/// as it is; lower values use the clearer glass, higher values lay a solid backing of the window
/// color under the glass, up to nearly opaque at 100. iOS has no such key, so it stays at 80.
public enum GlassOpacity {
    public static let key = "pref.appearance.glassOpacity"
    public static let standard = 80.0

    public enum Style: Equatable, Sendable {
        case clear
        case regular
        /// Regular glass over the window color at this opacity (0...0.9).
        case backed(Double)
    }

    public static func style(_ value: Double) -> Style {
        if value < 60 { return .clear }
        if value <= standard { return .regular }
        return .backed(min(0.9, (value - standard) / (100 - standard) * 0.9))
    }
}

struct GlassOpacityBacking<S: Shape>: ViewModifier {
    @AppStorage(GlassOpacity.key) private var value = GlassOpacity.standard
    let shape: S

    private static var window: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }

    func body(content: Content) -> some View {
        if case .backed(let alpha) = GlassOpacity.style(value) {
            content.background(Self.window.opacity(alpha), in: shape)
        } else {
            content
        }
    }
}

struct GlassOpacityGlass<S: InsettableShape>: ViewModifier {
    @AppStorage(GlassOpacity.key) private var value = GlassOpacity.standard
    let shape: S
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        let clear = GlassOpacity.style(value) == .clear
        if #available(macOS 26.0, iOS 26.0, *) {
            content.glassEffect((clear ? Glass.clear : Glass.regular).tint(tint).interactive(interactive), in: shape)
        } else {
            content.background(clear ? .ultraThinMaterial : .regularMaterial, in: shape)
                .overlay {
                    if let tint { shape.fill(tint.opacity(0.12)).allowsHitTesting(false) }
                }
                .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
    }
}

@available(macOS 26.0, iOS 26.0, *)
struct GlassOpacityShapeGlass<S: Shape>: ViewModifier {
    @AppStorage(GlassOpacity.key) private var value = GlassOpacity.standard
    let shape: S

    func body(content: Content) -> some View {
        content.glassEffect(GlassOpacity.style(value) == .clear ? .clear : .regular, in: shape)
    }
}
