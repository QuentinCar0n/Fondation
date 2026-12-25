import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Mac Settings > Appearance > Text and Typography, read once at the window root and handed down as
/// one environment value (`\.appFonts`). A size the user never set keeps the view's own default, so a
/// fresh install looks as before.
public struct AppFonts: Hashable, Sendable {
    /// "Text size" px (12...20, default 16): reply and message text scale by `size / 16`.
    public var textSize: CGFloat = 16
    /// "Monospace font" (or "Code font" with separate fonts): family name, empty for SF Mono.
    public var monoFamily = ""
    /// Code size in px (default 13); views scale their own code size by `codeSize / 13`.
    public var codeSize: CGFloat?
    /// "Separate fonts": the composer and the terminal take their own fonts.
    public var separate = false
    public var promptFamily = ""
    public var promptSize: CGFloat?
    public var terminalFamily = ""
    public var terminalSize: CGFloat?
    /// "Render math" (Mac default on): TeX in replies drawn as Unicode math.
    public var renderMath = true

    public init() {}

    public static let textSizeKey = "pref.appearance.uiFontSize"
    public static let monoFamilyKey = "pref.appearance.monoFontFamily"
    public static let codeSizeKey = "pref.appearance.codeFontSize"
    public static let separateKey = "pref.appearance.separateFonts"
    public static let promptFamilyKey = "pref.appearance.promptFontFamily"
    public static let promptSizeKey = "pref.appearance.promptFontSize"
    public static let terminalFamilyKey = "pref.appearance.terminalFontFamily"
    public static let terminalSizeKey = "pref.appearance.terminalFontSize"
    public static let renderMathKey = "pref.appearance.renderMath"

    /// The settings saved on this device.
    public static func load(_ d: UserDefaults = .standard) -> AppFonts {
        func size(_ k: String) -> CGFloat? { (d.object(forKey: k) as? NSNumber).map { CGFloat($0.doubleValue) } }
        var f = AppFonts()
        f.textSize = size(textSizeKey) ?? 16
        f.monoFamily = d.string(forKey: monoFamilyKey) ?? ""
        f.codeSize = size(codeSizeKey)
        f.separate = d.bool(forKey: separateKey)
        f.promptFamily = d.string(forKey: promptFamilyKey) ?? ""
        f.promptSize = size(promptSizeKey)
        f.terminalFamily = d.string(forKey: terminalFamilyKey) ?? ""
        f.terminalSize = size(terminalSizeKey)
        f.renderMath = d.object(forKey: renderMathKey) as? Bool ?? true
        return f
    }

    /// Style of Markdown replies: the monospace family and code size for code, and math.
    public var markdownStyle: MarkdownTextStyle {
        MarkdownTextStyle(monoName: monoFamily.isEmpty ? nil : monoFamily, codeSize: codeSize, renderMath: renderMath)
    }

    /// Chat titles of the sidebar take two lines: at a large Text size one line holds two words.
    public var wrapsListTitles: Bool { textSize >= 18 }

    /// Factor of message and reply text.
    public var textScale: CGFloat { min(max(textSize, 10), 24) / 16 }

    /// Message text of `size` points at the default text size.
    public func text(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: (size * textScale).rounded(), weight: weight)
    }

    /// Code of `size` points at the default code size (13 px).
    public func codeSize(_ size: CGFloat) -> CGFloat { codeSize.map { (size * $0 / 13 * 2).rounded() / 2 } ?? size }

    /// Monospace font for code, diffs and file previews.
    public func code(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Self.mono(monoFamily, codeSize(size), weight: weight)
    }

    /// The composer: its own font with separate fonts, otherwise the message text.
    public func prompt(_ size: CGFloat) -> Font {
        guard separate else { return text(size) }
        let family = promptFamily.isEmpty ? monoFamily : promptFamily
        let s = promptSize ?? size
        return family.isEmpty ? .system(size: s) : .custom(family, fixedSize: s)
    }

    /// Terminal family and size (default 12 pt SF Mono).
    public var terminal: (family: String, size: CGFloat) {
        if separate { return (terminalFamily.isEmpty ? monoFamily : terminalFamily, terminalSize ?? 12) }
        return (monoFamily, codeSize.map { $0 - 1 } ?? 12)
    }

    public var terminalFont: Font { Self.mono(terminal.family, terminal.size) }

    #if os(macOS)
    public var terminalNSFont: NSFont {
        let t = terminal
        return (t.family.isEmpty ? nil : NSFont(name: t.family, size: t.size)) ?? NSFont.monospacedSystemFont(ofSize: t.size, weight: .regular)
    }
    #endif

    static func mono(_ family: String, _ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        family.isEmpty ? .system(size: size, weight: weight, design: .monospaced) : .custom(family, fixedSize: size).weight(weight)
    }
}

private struct AppFontsKey: EnvironmentKey {
    static let defaultValue = AppFonts()
}

extension EnvironmentValues {
    /// Fonts of Mac Settings > Appearance (`AppFonts`); defaults elsewhere.
    public var appFonts: AppFonts {
        get { self[AppFontsKey.self] }
        set { self[AppFontsKey.self] = newValue }
    }
}
