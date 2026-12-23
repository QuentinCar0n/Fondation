import Foundation
import Observation
import SwiftUI

// Palettes d'accent (Mac et iOS) : une seule source de vérité pour la couleur d'accent.
// Chaque palette a une teinte réglée à part pour le clair et pour le sombre (OKLCH, même teinte,
// luminosité et chroma ajustées) :
// - clair : L ≈ 0.50 à 0.53, contraste ≥ 5:1 sur blanc et sur la sidebar #F7F7F7, texte blanc dessus ;
// - sombre : L ≈ 0.74 à 0.90, contraste ≥ 8:1 sur #0A0A0A, texte quasi noir dessus.
// Les jetons `FStyle.accent`, `FStyle.onAccent`, `FStyle.accentSoft`, `FStyle.focusRing`, `MStyle.primary` et
// `SettingsColors.switchOn` lisent tous `AccentStore.shared` (thème). Claude et Codex gardent
// leur accent signature.

public struct AccentPalette: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    /// Accent du mode clair (boutons, liens, sélection).
    public let light: UInt32
    /// Accent du mode sombre.
    public let dark: UInt32

    public init(id: String, name: String, light: UInt32, dark: UInt32) {
        self.id = id; self.name = name; self.light = light; self.dark = dark
    }

    public func accent(dark isDark: Bool) -> UInt32 { isDark ? dark : light }
    /// Texte ou glyphe posé sur l'accent : blanc ou quasi noir, le plus contrasté.
    public func onAccent(dark isDark: Bool) -> UInt32 { AccentMath.bestOn(accent(dark: isDark)) }

    public static let indigo = AccentPalette(id: "indigo", name: "Indigo", light: 0x4353D6, dark: 0x8EA5FD)
    public static let rose = AccentPalette(id: "rose", name: "Rose", light: 0xBE2357, dark: 0xF290A2)
    public static let sage = AccentPalette(id: "sage", name: "Sage", light: 0x267543, dark: 0x7CD194)
    public static let tide = AccentPalette(id: "tide", name: "Tide", light: 0x006D9B, dark: 0x67C4F2)
    public static let clay = AccentPalette(id: "clay", name: "Clay", light: 0xB04613, dark: 0xF59A76)
    public static let amethyst = AccentPalette(id: "amethyst", name: "Amethyst", light: 0x7D40C8, dark: 0xBE9DF7)
    public static let saffron = AccentPalette(id: "saffron", name: "Saffron", light: 0x905D00, dark: 0xFCBE62)
    public static let graphite = AccentPalette(id: "graphite", name: "Graphite", light: 0x393D45, dark: 0xDADEE5)

    /// Ordre d'affichage : froid vers chaud, puis neutre.
    public static let all: [AccentPalette] = [indigo, tide, sage, saffron, clay, rose, amethyst, graphite]
    public static let `default` = indigo

    /// Anciens identifiants (Mac `pref.appearance.theme`, iOS `fondation.mobile.theme`) vers la
    /// palette la plus proche. Les valeurs déjà enregistrées restent valides sans migration.
    public static let aliases: [String: String] = [
        "fondation": "indigo", "chat": "rose",
        "grove": "sage", "ocean": "tide", "ember": "clay", "iris": "amethyst",
    ].merging(legacyThemeAliases) { current, _ in current }

    /// Identifiants enregistrés par les toutes premières versions, lus comme leur palette actuelle.
    public static let legacyThemeAliases: [String: String] = [
        "t3code": "indigo", "t3chat": "rose",
    ]

    /// Palette d'un identifiant (nouveau ou ancien), `nil` pour un thème personnalisé ou inconnu.
    public static func resolve(_ id: String) -> AccentPalette? {
        let key = aliases[id] ?? id
        return all.first { $0.id == key }
    }

    /// Identifiant canonique (alias résolu), pour comparer une sélection enregistrée à une carte.
    public static func canonicalID(_ id: String) -> String { aliases[id] ?? id }
}

/// Calculs de couleur en sRGB 8 bits (contraste WCAG, mélange).
public enum AccentMath {
    public static let ink: UInt32 = 0x0E0E10

    static func channels(_ c: UInt32) -> (Double, Double, Double) {
        (Double((c >> 16) & 0xFF), Double((c >> 8) & 0xFF), Double(c & 0xFF))
    }

    /// Luminance relative WCAG 2.x.
    public static func luminance(_ c: UInt32) -> Double {
        func f(_ v: Double) -> Double { let s = v / 255; return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
        let (r, g, b) = channels(c)
        return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b)
    }

    /// Rapport de contraste WCAG entre deux couleurs (1 à 21).
    public static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Blanc ou encre quasi noire, le plus lisible sur `bg`.
    public static func bestOn(_ bg: UInt32) -> UInt32 {
        contrast(bg, 0xFFFFFF) >= contrast(bg, ink) ? 0xFFFFFF : ink
    }

    /// Text colour on `bg`: `preferred` when it reaches WCAG AA (4.5:1), else white or ink,
    /// whichever reads best. A theme's own label colour wins only while it stays readable.
    public static func readableOn(_ bg: UInt32, preferred: UInt32) -> UInt32 {
        contrast(bg, preferred) >= 4.5 ? preferred : bestOn(bg)
    }

    /// Fill of a button that must stand out from the page `bg`: the accent when it reaches 3:1
    /// against it (WCAG non-text contrast), else white on a dark page and ink on a light one.
    /// A dark accent on a dark page made the failure row's Retry almost invisible (issue #6).
    public static func controlFill(_ accent: UInt32, on bg: UInt32) -> UInt32 {
        contrast(accent, bg) >= 3 ? accent : bestOn(bg)
    }

    /// Page background `controlFill` measures against: the darkest and lightest surfaces the
    /// feed sits on.
    public static func pageBackground(dark: Bool) -> UInt32 { dark ? 0x1C1C1E : 0xFFFFFF }

    /// Mélange linéaire `a` vers `b` (t = 0 donne `a`).
    public static func mix(_ a: UInt32, _ b: UInt32, _ t: Double) -> UInt32 {
        let (ar, ag, ab) = channels(a), (br, bg, bb) = channels(b)
        func m(_ x: Double, _ y: Double) -> UInt32 { UInt32((x + (y - x) * t).rounded()) }
        return (m(ar, br) << 16) | (m(ag, bg) << 8) | m(ab, bb)
    }
}

/// Palette d'accent courante (clair et sombre), lue dans UserDefaults et observable.
/// Mac : `pref.appearance.theme` (+ moitiés `themeLight` / `themeDark`, thèmes personnalisés).
/// iOS : `fondation.mobile.theme` (+ `themeLight` / `themeDark`).
@Observable
public final class AccentStore: @unchecked Sendable {
    public static let shared = AccentStore()

    #if os(macOS)
    public static let baseKey = "pref.appearance.theme"
    public static let lightKey = "pref.appearance.themeLight"
    public static let darkKey = "pref.appearance.themeDark"
    public static let customKey: String? = "pref.appearance.customThemes"
    public static let fallbackID = "fondation"
    #else
    public static let baseKey = "fondation.mobile.theme"
    public static let lightKey = "fondation.mobile.themeLight"
    public static let darkKey = "fondation.mobile.themeDark"
    public static let customKey: String? = nil
    public static let fallbackID = "fondation"
    #endif

    /// Accents résolus (clair, sombre). Ne changent que si la sélection change vraiment.
    public private(set) var lightAccent: UInt32 = AccentPalette.default.light
    public private(set) var darkAccent: UInt32 = AccentPalette.default.dark

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var observer: NSObjectProtocol?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        reload()
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: .main) { [weak self] _ in
            self?.reload()
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// Identifiant choisi pour une apparence (moitié dédiée, sinon thème de base).
    public func selectedID(dark: Bool) -> String {
        let half = defaults.string(forKey: dark ? Self.darkKey : Self.lightKey) ?? ""
        if !half.isEmpty { return half }
        return defaults.string(forKey: Self.baseKey) ?? Self.fallbackID
    }

    /// Relit la sélection. Appelée sur `UserDefaults.didChangeNotification`.
    public func reload() {
        let l = resolve(selectedID(dark: false), dark: false)
        let d = resolve(selectedID(dark: true), dark: true)
        if l != lightAccent { lightAccent = l }
        if d != darkAccent { darkAccent = d }
    }

    public func accent(_ s: ColorScheme) -> UInt32 { s == .dark ? darkAccent : lightAccent }

    private func resolve(_ id: String, dark: Bool) -> UInt32 {
        if let p = AccentPalette.resolve(id) { return p.accent(dark: dark) }
        if id.hasPrefix("custom:"), let key = Self.customKey, let raw = defaults.string(forKey: key),
           let data = raw.data(using: .utf8),
           let list = try? JSONDecoder().decode([CustomAccent].self, from: data),
           let t = list.first(where: { "custom:\($0.name)" == id }) {
            return t.accent
        }
        return AccentPalette.default.accent(dark: dark)
    }

    private struct CustomAccent: Decodable { let name: String; let accent: UInt32 }
}

public extension FStyle {
    /// Fond léger teinté d'accent : sélection, badges, puces actives.
    static func accentSoft(_ s: ColorScheme) -> Color {
        let a = accentHex(s)
        return hex(AccentMath.mix(s == .dark ? 0x161618 : 0xFFFFFF, a, s == .dark ? 0.22 : 0.12))
    }

    /// Anneau de focus clavier (accent à 55 %).
    static func focusRing(_ s: ColorScheme) -> Color { hex(accentHex(s), 0.55) }

    /// The theme accent as one colour that follows light and dark by itself, for a place without a
    /// `colorScheme`. Replaces `Color.accentColor`, which is the system's blue, not the accent chosen
    /// in Fondation.
    static var accentAuto: Color { auto(light: accentHex(.light), dark: accentHex(.dark)) }

    /// Text or glyph on `accentAuto`.
    static var onAccentAuto: Color { auto(light: onAccentHex(.light), dark: onAccentHex(.dark)) }

    private static func onAccentHex(_ s: ColorScheme) -> UInt32 {
        if let p = FondationThemeStore.shared.palette(s) { return AccentMath.readableOn(p.accent, preferred: p.onAccent) }
        return AccentMath.bestOn(AccentStore.shared.accent(s))
    }

    private static func auto(light: UInt32, dark: UInt32) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { NSColor(hex($0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light)) })
        #elseif os(watchOS)
        hex(dark)
        #else
        Color(uiColor: UIColor { UIColor(hex($0.userInterfaceStyle == .dark ? dark : light)) })
        #endif
    }

    /// Accent courant en hexadécimal (thème + palette).
    static func accentHex(_ s: ColorScheme) -> UInt32 {
        if let p = FondationThemeStore.shared.palette(s) { return p.accent }
        return AccentStore.shared.accent(s)
    }
}
