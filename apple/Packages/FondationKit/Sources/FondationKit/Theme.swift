import SwiftUI

/// Anthropic-inspired neutral palette paired with Fondation Ultra restraint.
public enum FondationPalette {
    public static let terracotta = Color(red: 0.851, green: 0.467, blue: 0.341) // #D97757
    public static let workingBlue = Color(red: 0.369, green: 0.627, blue: 0.969)
    public static let doneGreen = Color(red: 0.271, green: 0.788, blue: 0.514)
    public static let diffRed = Color(red: 0.898, green: 0.353, blue: 0.369)
    public static let amber = Color(red: 0.910, green: 0.678, blue: 0.290)

    public static func contentBg(_ scheme: ColorScheme) -> Color {
        if let c = FStyle.themed(scheme, \.canvas) { return c }
        return scheme == .dark
            ? Color(red: 0.051, green: 0.051, blue: 0.047)   // #0D0D0C
            : Color(red: 0.980, green: 0.976, blue: 0.961)   // #FAF9F5 Warm Paper
    }

    public static func rightPanelBg(_ scheme: ColorScheme) -> Color {
        if let c = FStyle.themed(scheme, \.sidebar) { return c }
        return scheme == .dark
            ? Color(red: 0.039, green: 0.039, blue: 0.035)   // #0A0A09
            : Color(red: 0.965, green: 0.961, blue: 0.941)   // #F6F5F0
    }

    public static func surfaceCard(_ scheme: ColorScheme) -> Color {
        if let c = FStyle.themed(scheme, \.cardBg) { return c }
        return scheme == .dark
            ? Color(red: 0.082, green: 0.082, blue: 0.078)   // #151514
            : Color.white
    }

    public static func userBubble(_ scheme: ColorScheme) -> Color {
        if let c = FStyle.themed(scheme, \.bubble) { return c }
        return scheme == .dark
            ? Color(red: 0.118, green: 0.118, blue: 0.110)   // #1E1E1C
            : Color(red: 0.937, green: 0.925, blue: 0.894)   // #EFECE4
    }

    public static func codeBlock(_ scheme: ColorScheme) -> Color {
        if let c = FStyle.themed(scheme, \.codeBg) { return c }
        return scheme == .dark
            ? Color(red: 0.067, green: 0.067, blue: 0.063)
            : Color(red: 0.950, green: 0.945, blue: 0.928)
    }

    public static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.08)
    }

    public static func strongBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.13)
    }
}
