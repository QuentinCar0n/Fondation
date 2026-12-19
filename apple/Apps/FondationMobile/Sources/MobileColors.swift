import FondationKit
import os
import SwiftUI
import UIKit

/// Colours of the iOS app (T3 mobile, generated-uniwind-themes.css), light and dark.
/// Each token is a dynamic colour: it resolves against the trait collection of the view that draws it,
/// so the Color scheme setting (System, Light, Dark; `MobilePref.colorScheme`) applies everywhere a
/// token is used. Themes (FondationThemeStore: Claude, Codex) replace the surfaces, the text and the
/// accent in each scheme; every read subscribes the view to the theme (Observation).
enum T3M {
    private static func pal(_ s: ColorScheme) -> ThemePalette? { FondationThemeStore.shared.palette(s) }

    /// A theme token, or the T3 value of each scheme when the theme is T3.
    private static func tok(_ kp: KeyPath<ThemePalette, UInt32>, _ a: Double = 1, light: UInt32, dark: UInt32) -> Color {
        MobileDynamicColor.color(light: pal(.light).map { $0[keyPath: kp] } ?? light,
                                 dark: pal(.dark).map { $0[keyPath: kp] } ?? dark, alpha: a)
    }

    static var screen: Color { tok(\.canvas, light: 0xFFFFFF, dark: 0x0A0A0A) }
    static var card: Color { tok(\.cardBg, light: 0xFAFAFA, dark: 0x111111) }
    static var groupedCard: Color { tok(\.groupedCard, light: 0xF2F2F3, dark: 0x1A1B1B) }
    static var fg: Color { tok(\.fg, light: 0x0A0A0A, dark: 0xF5F5F5) }
    /// Secondary text. At least 4.5:1 (WCAG AA) on screen, card, grouped card, chip, chip strong and
    /// glass in both schemes (light 5.11 on #E4E4E6, dark 5.36 on #2A2A2A).
    static var muted: Color { tok(\.fgMuted, light: 0x5E5E5E, dark: 0x9E9E9E) }
    /// Faint strokes and fills drawn from the muted grey (hairlines, dashed outlines, soft capsules).
    /// Not for text: it keeps the earlier, quieter grey so outlines do not get heavier.
    static var mutedDecor: Color { tok(\.fgMuted, light: 0x6E6E6E, dark: 0x838383) }
    /// Tertiary text (counts, times). At least 4.5:1 on screen, card and grouped card in both schemes,
    /// one step lighter than `muted`.
    static var tertiary: Color { tok(\.textDim, light: 0x6B6B6B, dark: 0x8A8A8A) }
    static var border: Color { tok(\.divider, light: 0xE5E5E5, dark: 0x191919) }
    static var borderSubtle: Color { tok(\.divider, 0.7, light: 0xE5E5E5, dark: 0x191919) }
    static var chevron: Color { tok(\.fgMuted, 0.42, light: 0x6E6E6E, dark: 0x818181) }
    /// Accent (FondationKit accent palette, or the Claude / Codex accent): buttons, switches, links,
    /// selection, badges.
    static var primary: Color { MobileDynamicColor.color(light: T3.accentHex(.light), dark: T3.accentHex(.dark)) }
    /// Glyph or text on `primary` (send arrow), white or ink depending on contrast.
    static var onPrimary: Color {
        let l = pal(.light)?.onAccent ?? AccentMath.bestOn(T3.accentHex(.light))
        let d = pal(.dark)?.onAccent ?? AccentMath.bestOn(T3.accentHex(.dark))
        return MobileDynamicColor.color(light: l, dark: d)
    }
    /// Light accent-tinted fill (selection, active chips).
    static var primarySoft: Color {
        MobileDynamicColor.color(light: AccentMath.mix(0xFFFFFF, T3.accentHex(.light), 0.12),
                                 dark: AccentMath.mix(0x161618, T3.accentHex(.dark), 0.22))
    }
    /// Faint fill or stroke drawn over a surface (chips, pressed rows, hairlines): white on dark,
    /// black on light. Use `overlay.opacity(x)` where the dark-only code had `Color.white.opacity(x)`.
    static var overlay: Color { MobileDynamicColor.color(light: 0x000000, dark: 0xFFFFFF) }
    /// Ink of the opposite scheme: text on a `fg` fill (inverted pills).
    static var inverseFg: Color { MobileDynamicColor.color(light: 0xFFFFFF, dark: 0x0A0A0A) }
    /// Raised chip or small card on the screen (T3 dark #1F1F1F).
    static var chip: Color { MobileDynamicColor.color(light: 0xEEEEEF, dark: 0x1F1F1F) }
    /// Stronger chip, secondary button fill (T3 dark #2A2A2A).
    static var chipStrong: Color { MobileDynamicColor.color(light: 0xE4E4E6, dark: 0x2A2A2A) }
    /// Stroke of a control, disabled send button (T3 dark #3A3A3A).
    static var control: Color { MobileDynamicColor.color(light: 0xD4D4D8, dark: 0x3A3A3A) }
    /// Floating panel (command palette, popovers; T3 dark #161616).
    static var popover: Color { MobileDynamicColor.color(light: 0xFFFFFF, dark: 0x161616) }
    /// Fill of the Stop button behind its red glyph.
    static var dangerSoft: Color { MobileDynamicColor.color(light: 0xFDE8E8, dark: 0x301214) }
    // Light #006DAE (was sky-600 #0084D1, 4.0:1 on white): "Working" text reaches 4.5:1 on screen,
    // cards, grouped cards and chips.
    static var sky: Color { MobileDynamicColor.color(light: 0x006DAE, dark: 0x00BCFF) }      // adaptive-sky-700-400
    static var emerald: Color { MobileDynamicColor.color(light: 0x007A55, dark: 0x5EE9B5) }  // adaptive-emerald-700-300
    static var indigo: Color { MobileDynamicColor.color(light: 0x4F39F6, dark: 0xA3B3FF) }   // adaptive-indigo-600-300
    /// Warning text and marks. Light #9C5B00 (was #C26A00, 3.9:1 on white): 4.5:1 or more on screen,
    /// cards, grouped cards and glass.
    static var warning: Color { MobileDynamicColor.color(light: 0x9C5B00, dark: 0xFFB900) }
    static var danger: Color { MobileDynamicColor.color(light: 0xE7000B, dark: 0xFF6467) }

    /// A light and a dark value as one colour that follows the scheme.
    static func adaptive(light: UInt32, dark: UInt32, alpha: Double = 1) -> Color {
        MobileDynamicColor.color(light: light, dark: dark, alpha: alpha)
    }
}

/// Dynamic colours, made once per value pair: the same pair is the same `Color`, so SwiftUI sees no
/// change between two renders and a row redraws only when its theme really changed.
enum MobileDynamicColor {
    private struct Key: Hashable {
        let light: UInt32
        let dark: UInt32
        let alpha: Double
    }

    private static let cache = OSAllocatedUnfairLock<[Key: Color]>(initialState: [:])

    static func color(light: UInt32, dark: UInt32, alpha: Double = 1) -> Color {
        let key = Key(light: light, dark: dark, alpha: alpha)
        return cache.withLock { c in
            if let hit = c[key] { return hit }
            let l = uiColor(light, alpha), d = uiColor(dark, alpha)
            let made = Color(uiColor: UIColor { $0.userInterfaceStyle == .light ? l : d })
            if c.count > 512 { c.removeAll(keepingCapacity: true) }
            c[key] = made
            return made
        }
    }

    private static func uiColor(_ v: UInt32, _ a: Double) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: a)
    }
}

/// The scheme chosen in Settings > Appearance > Color scheme (`MobilePref.colorScheme`): System follows
/// the device, Light and Dark force one. Dark by default.
enum MobileColorScheme {
    static func resolve(_ raw: String) -> ColorScheme? { MobilePref.colorScheme(raw) }

    static var uiStyle: UIUserInterfaceStyle {
        switch resolve(UserDefaults.standard.string(forKey: MobilePref.colorScheme.key) ?? MobilePref.defaultColorScheme) {
        case .light?: .light
        case nil: .unspecified
        default: .dark
        }
    }
}

private struct MobileColorSchemeModifier: ViewModifier {
    @AppStorage(MobilePref.colorScheme.key) private var raw = MobilePref.defaultColorScheme

    func body(content: Content) -> some View {
        content.preferredColorScheme(MobileColorScheme.resolve(raw))
    }
}

extension View {
    /// Applies the Color scheme setting to this screen and the window or sheet that shows it.
    func mobileColorScheme() -> some View { modifier(MobileColorSchemeModifier()) }
}
