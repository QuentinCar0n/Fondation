import SwiftUI

// The look of artifact pages (#32), made from the app's own tokens (FStyle, DataPalette).
// The daemon puts a copy of these values in every page (`artifacts/web/tokens.css` of
// fondation-remote, checked by ArtifactTokensTests); an open page receives the current ones
// through `ArtifactTokens.setThemeScript`, so a theme, accent or text size change shows at once.
// Contract: docs/specs/2026-12-23-artifacts-and-media.md.

public enum ArtifactTokens {
    /// The hues a page can use: `--fd-<name>` for marks, `--fd-<name>-ink` for text.
    static let hues: [DataHue] = [.blue, .orange, .purple, .mint, .green, .red, .teal, .graphite]

    /// Name (without `--fd-`) and CSS value of every token that follows the theme, in the order of
    /// the sheet. Colors carry both appearances (`light-dark`), so one push covers both.
    static func values() -> [(name: String, css: String)] {
        let serif = FondationThemeStore.shared.theme == .claude && FondationThemeStore.shared.claudeSerif
        var out: [(String, String)] = [
            ("page", both(DataSurface.page)),
            ("card", both(DataSurface.card)),
            ("inset", both(DataSurface.inset)),
            ("ink", both(DataSurface.primary)),
            ("ink-2", both { FStyle.hex(secondaryHex($0)) }),
            ("line", both(DataSurface.hairline)),
            ("grid", both(DataSurface.grid)),
            ("accent", both { FStyle.hex(FStyle.accentHex($0)) }),
            ("on-accent", both(FStyle.onAccent)),
            ("link", both { FStyle.hex(linkHex($0)) }),
            ("code", both(FStyle.codeBg)),
        ]
        for hue in hues {
            out.append((hue.rawValue, both(hue.mark)))
            out.append(("\(hue.rawValue)-ink", both(hue.ink)))
        }
        out += [
            ("radius", "\(Int(DataMetrics.cardRadius))px"),
            ("radius-in", "\(Int(DataMetrics.insetRadius))px"),
            ("pad", "\(Int(DataMetrics.cardPadding))px"),
            ("gap", "\(Int(DataMetrics.gridSpacing))px"),
            ("base", "\(baseTextSize)px"),
            ("title", serif ? "ui-serif,\"New York\",Georgia,serif" : "var(--fd-font)"),
        ]
        return out.map { (name: $0.0, css: $0.1) }
    }

    /// Size of body text at the standard text size.
    #if os(macOS)
    static let baseTextSize = 14
    #else
    static let baseTextSize = 17
    #endif

    /// The accent as text (the accent of the warm theme is too light for small text).
    static func linkHex(_ s: ColorScheme) -> UInt32 { readable(FStyle.accentHex(s), s) }

    /// Labels and captions.
    static func secondaryHex(_ s: ColorScheme) -> UInt32 { readable(DataSurface.secondaryHex(s), s) }

    /// `color` moved toward the strong text color until it reads at 4.5:1 on every surface of a page.
    private static func readable(_ color: UInt32, _ s: ColorScheme) -> UInt32 {
        let strong = DataSurface.primaryHex(s)
        let grounds = [DataSurface.pageHex(s), DataSurface.cardHex(s), DataSurface.insetHex(s)]
        for step in 0...20 {
            let c = AccentMath.mix(color, strong, Double(step) / 20)
            if grounds.allSatisfy({ AccentMath.contrast(c, $0) >= 4.5 }) { return c }
        }
        return strong
    }

    /// Script for an open page: the current appearance, theme, text size and tokens.
    /// `textScale` is 1 at the standard text size.
    public static func setThemeScript(_ scheme: ColorScheme, textScale: Double) -> String {
        let theme = FondationThemeStore.shared.theme
        let body: [String: Any] = [
            "mode": scheme == .dark ? "dark" : "light",
            "theme": theme == .fondation ? "" : theme.rawValue,
            "textScale": (textScale * 1000).rounded() / 1000,
            "tokens": Dictionary(uniqueKeysWithValues: values().map { ("--fd-\($0.name)", $0.css) }),
        ]
        let json = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "window.fondation&&window.fondation.setTheme(\(json))"
    }

    // MARK: CSS values

    private static func both(_ color: (ColorScheme) -> Color) -> String {
        let l = css(color(.light)), d = css(color(.dark))
        return l == d ? l : "light-dark(\(l),\(d))"
    }

    static func css(_ color: Color) -> String {
        let c = color.resolve(in: EnvironmentValues())
        let rgb = [c.red, c.green, c.blue].map { Int((min(max($0, 0), 1) * 255).rounded()) }
        guard c.opacity < 0.999 else { return String(format: "#%02X%02X%02X", rgb[0], rgb[1], rgb[2]) }
        return "rgb(\(rgb[0]) \(rgb[1]) \(rgb[2])/\(Int((c.opacity * 100).rounded()))%)"
    }
}
