import Foundation
import Observation
import SwiftUI

// Thèmes de l'app (Mac et iOS) : Fondation (défaut, inchangé), Claude, Codex.
// Les jetons `FStyle.*` (Mac) et `MStyle.*` (iOS) lisent `FondationThemeStore.shared` : chaque vue qui
// lit une couleur s'abonne au thème par Observation et se redessine seule au changement.
// Le thème garde un chemin rapide qui renvoie les valeurs historiques au pixel près.

public enum FondationThemeID: String, CaseIterable, Sendable, Identifiable, Codable {
    case fondation, claude, codex
    public var id: String { rawValue }

    /// Identifiant enregistré par les anciennes versions pour le thème par défaut.
    static let legacyDefaultRawValue = "t3"

    /// Lit aussi l'ancien identifiant du thème par défaut, pour garder le thème choisi.
    public init?(rawValue: String) {
        switch rawValue {
        case "fondation", Self.legacyDefaultRawValue: self = .fondation
        case "claude": self = .claude
        case "codex": self = .codex
        default: return nil
        }
    }

    public var title: String {
        switch self {
        case .fondation: "Fondation"
        case .claude: "Claude"
        case .codex: "Codex"
        }
    }

    public var subtitle: String {
        switch self {
        case .fondation: "Default. Neutral black, blue accent."
        case .claude: "Warm charcoal and ivory, coral accent."
        case .codex: "Near black, monochrome, monospaced status."
        }
    }
}

/// Jetons complets d'une variante (clair ou sombre) d'un thème.
public struct ThemePalette: Sendable, Equatable {
    public var canvas: UInt32
    public var sidebar: UInt32
    public var border: UInt32
    public var divider: UInt32
    public var selectedRow: UInt32
    public var pill: UInt32
    public var composerBg: UInt32
    public var composerBorder: UInt32
    public var cardBg: UInt32
    public var cardBorder: UInt32
    public var groupedCard: UInt32
    public var bubble: UInt32
    public var codeBg: UInt32
    public var text: UInt32
    public var textStrong: UInt32
    public var textMuted: UInt32
    public var textDim: UInt32
    public var fg: UInt32
    public var fgMuted: UInt32
    public var hairline: UInt32
    public var hairlineAlpha: Double
    public var panelDivider: UInt32
    public var accent: UInt32
    public var onAccent: UInt32
}

public extension ThemePalette {
    // ── Claude : charbon chaud, ivoire, corail ──
    static let claudeDark = ThemePalette(
        canvas: 0x262624, sidebar: 0x1F1E1D, border: 0x3A3936, divider: 0x302F2C,
        selectedRow: 0x3A3935, pill: 0x34332F, composerBg: 0x30302E, composerBorder: 0x45443F,
        cardBg: 0x2B2A27, cardBorder: 0x403F3B, groupedCard: 0x30302E, bubble: 0x1F1E1D,
        codeBg: 0x1F1E1D, text: 0xE8E6DC, textStrong: 0xFAF9F5, textMuted: 0xA6A39A,
        textDim: 0x7A776F, fg: 0xF0EEE6, fgMuted: 0xA6A39A, hairline: 0x3A3936, hairlineAlpha: 1,
        panelDivider: 0x302F2C, accent: 0xD97757, onAccent: 0xFFFFFF)

    // fgMuted #625F57 (Claude's #6F6C64 darkened): muted text reaches 4.5:1 on the sidebar, pills and
    // the selected row (WCAG AA).
    static let claudeLight = ThemePalette(
        canvas: 0xFAF9F5, sidebar: 0xF0EEE6, border: 0xE0DDD2, divider: 0xEAE7DD,
        selectedRow: 0xE8E5DA, pill: 0xEDEAE0, composerBg: 0xFFFFFF, composerBorder: 0xDDD9CC,
        cardBg: 0xFFFFFF, cardBorder: 0xE0DDD2, groupedCard: 0xFFFFFF, bubble: 0xF0EEE6,
        codeBg: 0xF0EEE6, text: 0x3D3D3A, textStrong: 0x141413, textMuted: 0x6F6C64,
        textDim: 0x9C9890, fg: 0x141413, fgMuted: 0x625F57, hairline: 0x141413, hairlineAlpha: 0.1,
        panelDivider: 0xEAE7DD, accent: 0xC6613F, onAccent: 0xFFFFFF)

    // ── Codex : quasi noir neutre, blanc net, accent monochrome ──
    static let codexDark = ThemePalette(
        canvas: 0x0D0D0D, sidebar: 0x111111, border: 0x2B2B2B, divider: 0x1F1F1F,
        selectedRow: 0x262626, pill: 0x222222, composerBg: 0x171717, composerBorder: 0x2E2E2E,
        cardBg: 0x141414, cardBorder: 0x2E2E2E, groupedCard: 0x1A1A1A, bubble: 0x1F1F1F,
        codeBg: 0x171717, text: 0xECECEC, textStrong: 0xFFFFFF, textMuted: 0x9B9B9B,
        textDim: 0x6B6B6B, fg: 0xFFFFFF, fgMuted: 0x9B9B9B, hairline: 0x2B2B2B, hairlineAlpha: 1,
        panelDivider: 0x1A1A1A, accent: 0xFFFFFF, onAccent: 0x0D0D0D)

    static let codexLight = ThemePalette(
        canvas: 0xFFFFFF, sidebar: 0xF9F9F9, border: 0xE5E5E5, divider: 0xEFEFEF,
        selectedRow: 0xECECEC, pill: 0xF0F0F0, composerBg: 0xFFFFFF, composerBorder: 0xE0E0E0,
        cardBg: 0xFFFFFF, cardBorder: 0xE5E5E5, groupedCard: 0xF4F4F4, bubble: 0xF3F3F3,
        codeBg: 0xF7F7F7, text: 0x1A1A1A, textStrong: 0x000000, textMuted: 0x6B6B6B,
        textDim: 0x9B9B9B, fg: 0x0D0D0D, fgMuted: 0x6B6B6B, hairline: 0x000000, hairlineAlpha: 0.1,
        panelDivider: 0xEEEEEE, accent: 0x0D0D0D, onAccent: 0xFFFFFF)

    // ── Fondation : valeurs historiques, pour les aperçus seulement (les jetons gardent leur chemin rapide) ──
    static let fondationDark = ThemePalette(
        canvas: FStyle.Dark.canvas, sidebar: FStyle.Dark.sidebar, border: FStyle.Dark.border, divider: FStyle.Dark.line,
        selectedRow: 0x383839, pill: FStyle.Dark.pill, composerBg: FStyle.Dark.raised, composerBorder: FStyle.Dark.controlBorder,
        cardBg: FStyle.Dark.raised, cardBorder: 0x3E3E3E, groupedCard: 0x1A1B1B, bubble: FStyle.Dark.bubble,
        codeBg: FStyle.Dark.code, text: 0xE2E2E2, textStrong: 0xF9F9FB, textMuted: 0x8A8A8B,
        textDim: 0x8A8A8A, fg: 0xF5F5F5, fgMuted: 0xA1A1A1, hairline: FStyle.Dark.border, hairlineAlpha: 1,
        panelDivider: FStyle.Dark.line, accent: 0x8EA5FD, onAccent: 0x0A0A0A)

    static let fondationLight = ThemePalette(
        canvas: 0xFFFFFF, sidebar: 0xF7F7F7, border: 0xE3E3E3, divider: 0xEDEDED,
        selectedRow: 0xE6E6E7, pill: 0xEBEBEB, composerBg: 0xFFFFFF, composerBorder: 0xDADADA,
        cardBg: 0xFFFFFF, cardBorder: 0xDADADA, groupedCard: 0xF4F4F4, bubble: 0xF0F0F0,
        codeBg: 0xF2F2F2, text: 0x1A1A1A, textStrong: 0x000000, textMuted: 0x6E6E6E,
        textDim: 0x6B6B6B, fg: 0x0A0A0A, fgMuted: 0x636363, hairline: 0x000000, hairlineAlpha: 0.1,
        panelDivider: 0xEDEDED, accent: 0x4353D6, onAccent: 0xFFFFFF)

    /// Mobile (MStyle) : écran #0A0A0A, cartes #1A1B1B.
    static let fondationMobile: ThemePalette = {
        var p = fondationDark
        p.canvas = 0x0A0A0A; p.cardBg = 0x111111; p.composerBg = 0x1A1B1B; p.fgMuted = 0x9E9E9E
        return p
    }()

    /// Palette d'aperçu d'un thème (variante demandée), sans toucher au thème courant.
    static func preview(_ t: FondationThemeID, dark: Bool, mobile: Bool = false, codexGreen: Bool = false) -> ThemePalette {
        switch t {
        case .fondation: return dark ? (mobile ? fondationMobile : fondationDark) : fondationLight
        case .claude: return dark ? claudeDark : claudeLight
        case .codex:
            var p = dark ? codexDark : codexLight
            if codexGreen { p.accent = codexGreen_; p.onAccent = 0xFFFFFF }
            return p
        }
    }
    private static let codexGreen_: UInt32 = 0x10A37F

    /// Accent vert discret de Codex (option).
    static let codexGreen: UInt32 = 0x10A37F
}

/// Thème courant, persistant (UserDefaults) et observable.
@Observable
public final class FondationThemeStore: @unchecked Sendable {
    public static let shared = FondationThemeStore()

    public static let key = "fondation.theme"
    public static let serifKey = "fondation.theme.claudeSerif"
    public static let codexAccentKey = "fondation.theme.codexAccent"
    public static let workingIndicatorKey = "fondation.theme.workingIndicator"
    /// Clé du KV de fondationd : le même thème sur le Mac et l'iPhone reliés au même démon.
    public static let serverKey = "settings.appTheme"

    public var theme: FondationThemeID {
        didSet { if theme != oldValue { defaults.set(theme.rawValue, forKey: Self.key) } }
    }
    /// Claude : titres en serif.
    public var claudeSerif: Bool {
        didSet { defaults.set(claudeSerif, forKey: Self.serifKey) }
    }
    /// Codex : accent vert discret au lieu du monochrome.
    public var codexGreen: Bool {
        didSet { defaults.set(codexGreen, forKey: Self.codexAccentKey) }
    }

    /// Style de la ligne vivante de fin de fil (Auto suit le thème).
    public var workingIndicator: WorkingIndicatorStyle {
        didSet { if workingIndicator != oldValue { defaults.set(workingIndicator.rawValue, forKey: Self.workingIndicatorKey) } }
    }

    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let env = ProcessInfo.processInfo.environment["FONDATION_THEME"].flatMap(FondationThemeID.init(rawValue:))
        theme = env ?? defaults.string(forKey: Self.key).flatMap(FondationThemeID.init(rawValue:)) ?? .fondation
        claudeSerif = defaults.object(forKey: Self.serifKey) as? Bool ?? true
        codexGreen = defaults.bool(forKey: Self.codexAccentKey)
        workingIndicator = defaults.string(forKey: Self.workingIndicatorKey).flatMap(WorkingIndicatorStyle.init(rawValue:)) ?? .auto
    }

    /// Palette de la variante demandée, `nil` pour la palette par défaut (valeurs historiques).
    public func palette(_ scheme: ColorScheme) -> ThemePalette? {
        switch theme {
        case .fondation: return nil
        case .claude: return scheme == .dark ? .claudeDark : .claudeLight
        case .codex:
            var p = scheme == .dark ? ThemePalette.codexDark : .codexLight
            if codexGreen { p.accent = ThemePalette.codexGreen; p.onAccent = 0xFFFFFF }
            return p
        }
    }

    /// Payload synchronisé : `{"theme": "...", "claudeSerif": true, "codexGreen": false, "workingIndicator": "auto"}`.
    struct Synced: Codable { var theme: String; var claudeSerif: Bool?; var codexGreen: Bool?; var workingIndicator: String? }

    public func encoded() -> Data {
        (try? JSONEncoder().encode(Synced(theme: theme.rawValue, claudeSerif: claudeSerif, codexGreen: codexGreen,
                                                      workingIndicator: workingIndicator.rawValue))) ?? Data()
    }

    public func apply(_ data: Data) {
        guard let s = try? JSONDecoder().decode(Synced.self, from: data), let t = FondationThemeID(rawValue: s.theme) else { return }
        if t != theme { theme = t }
        if let v = s.claudeSerif, v != claudeSerif { claudeSerif = v }
        if let v = s.codexGreen, v != codexGreen { codexGreen = v }
        if let v = s.workingIndicator.flatMap(WorkingIndicatorStyle.init(rawValue:)), v != workingIndicator { workingIndicator = v }
    }
}

public extension FondationStoreViewModel {
    /// Lit le thème partagé du démon (s'il existe) et l'applique.
    func pullTheme() async {
        guard ProcessInfo.processInfo.environment["FONDATION_THEME"] == nil else { return }
        if let d = await fetchKV(FondationThemeStore.serverKey) { FondationThemeStore.shared.apply(d) }
    }

    /// Enregistre le thème courant dans le KV du démon pour les autres appareils.
    func pushTheme() async {
        _ = await putKV(FondationThemeStore.serverKey, json: FondationThemeStore.shared.encoded())
    }
}

public extension FStyle {
    static var theme: FondationThemeID { FondationThemeStore.shared.theme }

    /// Accent du thème (boutons, liens, surlignages). Fondation : bleu indigo historique.
    static func accent(_ s: ColorScheme) -> Color {
        hex(accentHex(s))
    }

    /// Text on the accent, always at least 4.5:1 (WCAG AA): the theme's label colour when it
    /// reads, else white or ink (Claude coral in dark took white at 3.1:1).
    static func onAccent(_ s: ColorScheme) -> Color {
        if let p = FondationThemeStore.shared.palette(s) { return hex(AccentMath.readableOn(p.accent, preferred: p.onAccent)) }
        return hex(AccentMath.bestOn(AccentStore.shared.accent(s)))
    }

    /// Fond du bouton d'envoi : accent de la palette, corail (Claude), monochrome (Codex).
    static func sendFill(_ s: ColorScheme) -> Color {
        switch theme {
        case .claude, .fondation: accent(s)
        case .codex: FondationThemeStore.shared.codexGreen ? accent(s) : fg(s)
        }
    }

    /// Glyphe du bouton d'envoi.
    static func sendGlyph(_ s: ColorScheme) -> Color {
        switch theme {
        case .claude, .fondation: onAccent(s)
        case .codex: FondationThemeStore.shared.codexGreen ? onAccent(s) : canvas(s)
        }
    }

    /// Titres : serif pour Claude (option), système sinon.
    static func heading(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        let st = FondationThemeStore.shared
        if st.theme == .claude && st.claudeSerif { return .system(size: size, weight: weight == .bold ? .semibold : weight, design: .serif) }
        return .system(size: size, weight: weight)
    }

    /// Statuts et valeurs courtes : monospaced pour Codex.
    static func status(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: theme == .codex ? .monospaced : .default)
    }
}
