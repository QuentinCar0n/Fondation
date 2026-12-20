import SwiftUI

// Colours of the data visuals (Health, Bots): one hue per category, solid surfaces, text roles.
// Contract: docs/design/2026-12-19-data-visual-language.md. Every value here is checked by
// DataPaletteTests (WCAG 2.x): `ink` reaches 4.5:1 on the card, `mark` reaches 3:1 (graphics).

/// A category hue. Each hue has four steps, picked separately for light and dark (never flipped):
/// - `mark`: chart bars, lines, ring strokes (3:1 against the card, WCAG 1.4.11).
/// - `ink`: text and icons in the hue (4.5:1 against the card, WCAG 1.4.3).
/// - `wash`: the soft fill behind an icon or a highlighted row.
/// - `track`: the empty part of a ring or a progress bar.
///
/// Amber is not a hue: it is reserved for "Needs you" (`FStatus`). The accent hue follows the
/// user's accent choice.
public enum DataHue: String, CaseIterable, Sendable, Identifiable {
    case orange, red, teal, purple, mint, green, blue, indigo, graphite, accent

    public var id: String { rawValue }

    /// markLight, markDark, inkLight, inkDark.
    var steps: (UInt32, UInt32, UInt32, UInt32) {
        switch self {
        case .orange: (0xF26B1D, 0xFF8A3D, 0xB34700, 0xFF9F5C)
        case .red: (0xE5304F, 0xFF4F6E, 0xC21E3F, 0xFF7A90)
        case .teal: (0x1597B8, 0x3CC4DE, 0x0A6F8A, 0x5CD0E6)
        case .purple: (0x9450DB, 0xB283F2, 0x7A3BC0, 0xC4A1F7)
        case .mint: (0x0FA585, 0x34D4AE, 0x00785F, 0x4FE0BD)
        case .green: (0x34A02A, 0x5FD350, 0x23771B, 0x74DB66)
        case .blue: (0x2F7BEA, 0x5AA0FF, 0x1D5FC2, 0x7DB4FF)
        case .indigo: (0x4353D6, 0x8EA5FD, 0x4353D6, 0x8EA5FD)
        case .graphite: (0x8A8A90, 0x8E8E94, 0x5E5E64, 0xA8A8AE)
        case .accent:
            (AccentStore.shared.accent(.light), AccentStore.shared.accent(.dark),
             AccentStore.shared.accent(.light), AccentStore.shared.accent(.dark))
        }
    }

    public func markHex(_ s: ColorScheme) -> UInt32 { s == .dark ? steps.1 : steps.0 }
    public func inkHex(_ s: ColorScheme) -> UInt32 { s == .dark ? steps.3 : steps.2 }

    public func mark(_ s: ColorScheme) -> Color { FStyle.hex(markHex(s)) }
    public func ink(_ s: ColorScheme) -> Color { FStyle.hex(inkHex(s)) }
    public func wash(_ s: ColorScheme) -> Color { FStyle.hex(markHex(s), s == .dark ? 0.2 : 0.12) }
    public func track(_ s: ColorScheme) -> Color { FStyle.hex(markHex(s), s == .dark ? 0.24 : 0.16) }

    /// Ring and arc strokes: a slightly deeper start into the mark, so a full ring reads as one
    /// sweep. Bars and lines use the flat mark.
    public func sweep(_ s: ColorScheme) -> [Color] {
        let m = markHex(s)
        return [FStyle.hex(AccentMath.mix(m, 0x000000, s == .dark ? 0.18 : 0.12)), FStyle.hex(m)]
    }
}

/// The surfaces and text roles of data screens. Depth comes from the background layer and a
/// hairline border, never from blur or glass.
public enum DataSurface {
    /// The page under the cards (grouped background).
    public static func page(_ s: ColorScheme) -> Color { FStyle.hex(pageHex(s)) }
    /// A card.
    public static func card(_ s: ColorScheme) -> Color { FStyle.hex(cardHex(s)) }
    /// A well inside a card (stat cells, a picker track, a nested list).
    public static func inset(_ s: ColorScheme) -> Color { FStyle.hex(insetHex(s)) }
    /// The card's border: 0.5 pt (1 px on Retina).
    public static func hairline(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xFFFFFF, 0.08) : FStyle.hex(0x000000, 0.07) }
    /// Chart grid lines.
    public static func grid(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xFFFFFF, 0.1) : FStyle.hex(0x000000, 0.08) }
    /// Separator between rows of a card.
    public static func separator(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xFFFFFF, 0.09) : FStyle.hex(0x000000, 0.08) }

    /// Big numbers and titles.
    public static func primary(_ s: ColorScheme) -> Color { FStyle.hex(primaryHex(s)) }
    /// Labels, units, captions, axis labels (4.5:1 on the card and the page).
    public static func secondary(_ s: ColorScheme) -> Color { FStyle.hex(secondaryHex(s)) }
    /// Chevrons and decoration only, never text that must be read (3:1).
    public static func tertiary(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x6E6E73) : FStyle.hex(0xA1A1A6) }

    // Hex values, also read by the contrast tests.

    public static func pageHex(_ s: ColorScheme) -> UInt32 {
        guard let p = FondationThemeStore.shared.palette(s) else {
            #if os(macOS)
            return s == .dark ? 0x141415 : 0xF5F5F7
            #else
            return s == .dark ? 0x000000 : 0xF2F2F7
            #endif
        }
        // Other themes: the darker of their canvas and grouped card in light (cards sit lighter),
        // the canvas in dark.
        guard s == .light else { return p.canvas }
        return [p.canvas, p.groupedCard, p.sidebar].min { DataContrast.luminance($0) < DataContrast.luminance($1) } ?? p.canvas
    }

    public static func cardHex(_ s: ColorScheme) -> UInt32 {
        guard let p = FondationThemeStore.shared.palette(s) else { return s == .dark ? 0x1C1C1E : 0xFFFFFF }
        return s == .dark ? p.groupedCard : UInt32(0xFFFFFF).clampedLighter(than: p.cardBg)
    }

    public static func insetHex(_ s: ColorScheme) -> UInt32 {
        guard FondationThemeStore.shared.palette(s) != nil else { return s == .dark ? 0x2C2C2E : 0xF2F2F7 }
        return s == .dark ? AccentMath.mix(cardHex(s), 0xFFFFFF, 0.06) : pageHex(s)
    }

    public static func primaryHex(_ s: ColorScheme) -> UInt32 {
        FondationThemeStore.shared.palette(s)?.textStrong ?? (s == .dark ? 0xF5F5F7 : 0x1C1C1E)
    }

    public static func secondaryHex(_ s: ColorScheme) -> UInt32 {
        FondationThemeStore.shared.palette(s)?.fgMuted ?? (s == .dark ? 0x98989F : 0x6C6C70)
    }
}

private extension UInt32 {
    /// White, unless the theme's card is already white or near it (then the theme's own card).
    func clampedLighter(than other: UInt32) -> UInt32 {
        DataContrast.luminance(other) > 0.9 ? other : self
    }
}

/// WCAG 2.x contrast, for the tests and for picking text on a coloured fill.
public enum DataContrast {
    public static func luminance(_ hex: UInt32) -> Double {
        func channel(_ v: UInt32) -> Double {
            let c = Double(v & 0xFF) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(hex >> 16) + 0.7152 * channel(hex >> 8) + 0.0722 * channel(hex)
    }

    public static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}
