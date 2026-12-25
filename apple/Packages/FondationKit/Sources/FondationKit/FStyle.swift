import SwiftUI

/// Couleurs mesurées sur une capture réelle (mode sombre, 1871x1113).
public enum FStyle {
    public static func hex(_ v: UInt32, _ a: Double = 1) -> Color {
        Color(
            .sRGB,
            red: Double((v >> 16) & 0xFF) / 255,
            green: Double((v >> 8) & 0xFF) / 255,
            blue: Double(v & 0xFF) / 255,
            opacity: a
        )
    }

    /// Jeton du thème courant, `nil` pour la palette par défaut (valeur historique ci-dessous).
    @inline(__always)
    public static func themed(_ s: ColorScheme, _ kp: KeyPath<ThemePalette, UInt32>) -> Color? {
        FondationThemeStore.shared.palette(s).map { hex($0[keyPath: kp]) }
    }

    /// Dark surfaces of the default theme. The Mac window is layered by lightness (D5): canvas
    /// #141415, raised #1C1C1E, and lines light enough to show on both. The iPhone page is #0A0A0A,
    /// the same as `MStyle.screen`, so the page keeps its color from one screen to the next.
    enum Dark {
        #if os(macOS)
        static let canvas: UInt32 = 0x141415
        static let raised: UInt32 = 0x1C1C1E
        static let sidebar: UInt32 = 0x101011
        static let code: UInt32 = 0x232325
        static let bubble: UInt32 = 0x262628
        static let pill: UInt32 = 0x2C2C2E
        static let line: UInt32 = 0x2A2A2C
        static let border: UInt32 = 0x38383A
        static let controlBorder: UInt32 = 0x3A3A3C
        #else
        static let canvas: UInt32 = 0x0A0A0A
        static let raised: UInt32 = 0x111111
        static let sidebar: UInt32 = 0x0A0A0A
        static let code: UInt32 = 0x191919
        static let bubble: UInt32 = 0x1E1E1E
        static let pill: UInt32 = 0x282828
        static let line: UInt32 = 0x1D1D1D
        static let border: UInt32 = 0x303030
        static let controlBorder: UInt32 = 0x333333
        #endif
    }

    public static func canvas(_ s: ColorScheme) -> Color { themed(s, \.canvas) ?? (s == .dark ? hex(Dark.canvas) : hex(0xFFFFFF)) }
    public static func sidebarOpaque(_ s: ColorScheme) -> Color { themed(s, \.sidebar) ?? (s == .dark ? hex(Dark.sidebar) : hex(0xF7F7F7)) }
    public static func border(_ s: ColorScheme) -> Color { themed(s, \.border) ?? (s == .dark ? hex(Dark.border) : hex(0xE3E3E3)) }
    public static func divider(_ s: ColorScheme) -> Color { themed(s, \.divider) ?? (s == .dark ? hex(Dark.line) : hex(0xEDEDED)) }
    /// Sélection : gris historique légèrement teinté par la palette d'accent.
    public static func selectedRow(_ s: ColorScheme) -> Color {
        themed(s, \.selectedRow) ?? hex(AccentMath.mix(s == .dark ? 0x2E2E30 : 0xEAEAEB, AccentStore.shared.accent(s), s == .dark ? 0.14 : 0.10))
    }
    public static func pill(_ s: ColorScheme) -> Color { themed(s, \.pill) ?? (s == .dark ? hex(Dark.pill) : hex(0xEBEBEB)) }
    public static func composerBg(_ s: ColorScheme) -> Color { themed(s, \.composerBg) ?? (s == .dark ? hex(Dark.raised) : hex(0xFFFFFF)) }
    public static func composerBorder(_ s: ColorScheme) -> Color { themed(s, \.composerBorder) ?? (s == .dark ? hex(Dark.controlBorder) : hex(0xDADADA)) }
    public static func cardBg(_ s: ColorScheme) -> Color { themed(s, \.cardBg) ?? (s == .dark ? hex(Dark.raised) : hex(0xFFFFFF)) }
    public static func cardBorder(_ s: ColorScheme) -> Color { themed(s, \.cardBorder) ?? (s == .dark ? hex(0x3E3E3E) : hex(0xDADADA)) }
    /// Bulle utilisateur : neutre avec une pointe d'accent.
    public static func bubble(_ s: ColorScheme) -> Color {
        themed(s, \.bubble) ?? hex(AccentMath.mix(s == .dark ? Dark.bubble : 0xF0F0F0, AccentStore.shared.accent(s), s == .dark ? 0.06 : 0.05))
    }
    public static func codeBg(_ s: ColorScheme) -> Color { themed(s, \.codeBg) ?? (s == .dark ? hex(Dark.code) : hex(0xF2F2F2)) }
    public static func text(_ s: ColorScheme) -> Color { themed(s, \.text) ?? (s == .dark ? hex(0xE2E2E2) : hex(0x1A1A1A)) }
    public static func textStrong(_ s: ColorScheme) -> Color { themed(s, \.textStrong) ?? (s == .dark ? hex(0xF9F9FB) : hex(0x000000)) }
    public static func textMuted(_ s: ColorScheme) -> Color { themed(s, \.textMuted) ?? (s == .dark ? hex(0x8A8A8B) : hex(0x6E6E6E)) }
    /// The lightest text gray, at least 4.5:1 (WCAG AA) on the canvas and on a raised card.
    public static func textDim(_ s: ColorScheme) -> Color { themed(s, \.textDim) ?? (s == .dark ? hex(0x8A8A8A) : hex(0x6B6B6B)) }
    /// Valeurs CSS exactes (oklab 0.97 = #F5F5F5, oklab 0.708 = #A1A1A1).
    public static func fg(_ s: ColorScheme) -> Color { themed(s, \.fg) ?? (s == .dark ? hex(0xF5F5F5) : hex(0x0A0A0A)) }
    /// Muted text. Light is #636363, not #737373: at least 4.5:1 (WCAG AA) on canvas, sidebar,
    /// pill and selected row (4.82 on #E6E6E7); dark #A1A1A1 already passes (4.53 on #383839).
    public static func fgMuted(_ s: ColorScheme) -> Color { themed(s, \.fgMuted) ?? (s == .dark ? hex(0xA1A1A1) : hex(0x636363)) }
    /// Fond d'un champ de saisie (recherche de la sidebar, dialogues) : surface relevée en sombre,
    /// blanc en clair, fond du composer pour les autres thèmes.
    public static func fieldBg(_ s: ColorScheme) -> Color { themed(s, \.composerBg) ?? (s == .dark ? hex(Dark.raised) : hex(0xFFFFFF)) }
    /// Bord d'un champ de saisie au repos.
    public static func fieldBorder(_ s: ColorScheme) -> Color { border(s) }
    /// Libellé des contrôles du composer (`text-foreground/80`).
    public static func controlFg(_ s: ColorScheme) -> Color {
        if let p = FondationThemeStore.shared.palette(s) { return hex(p.fg, 0.8) }
        return s == .dark ? hex(0xF5F5F5, 0.8) : hex(0x0A0A0A, 0.8)
    }
    /// Bord des panneaux et menus.
    public static func hairline(_ s: ColorScheme) -> Color {
        if let p = FondationThemeStore.shared.palette(s) { return hex(p.hairline, p.hairlineAlpha) }
        return s == .dark ? hex(Dark.border) : hex(0x000000, 0.1)
    }
    public static func newComposerBg(_ s: ColorScheme) -> Color { themed(s, \.composerBg) ?? (s == .dark ? hex(Dark.raised) : hex(0xFFFFFF)) }
    public static func newComposerBorder(_ s: ColorScheme) -> Color { themed(s, \.border) ?? (s == .dark ? hex(Dark.line) : hex(0xE5E5E5)) }
    /// Séparateurs verticaux sidebar / panneau droit.
    public static func panelDivider(_ s: ColorScheme) -> Color { themed(s, \.panelDivider) ?? (s == .dark ? hex(Dark.line) : hex(0xEDEDED)) }
    /// Fond des cartes, menus et popovers en sombre.
    public static let surfaceDark = hex(Dark.raised)
    /// Séparateur interne des cartes en sombre.
    public static let cardDivider = hex(Dark.line)
    public static let claude = hex(0xD97757)
    public static let working = hex(0x7186D0)
    public static let done = hex(0x7DCA96)
    public static let added = hex(0x7DCA96)
    public static let removed = hex(0xE5646B)
    public static let stop = hex(0xD9453F)

    public static let body = TextFont(14)
    public static let bodyMedium = TextFont(14, weight: .medium)
    public static let small = TextFont(12.5)
    public static let mono = TextFont(12.5, design: .monospaced)

    /// Badge projet : deux lettres, teinte stable dérivée du nom.
    public static func badgeTint(for name: String) -> Color {
        let palette: [UInt32] = [0xF0A040, 0xB5E13E, 0x7CB7F9, 0x8AD880, 0xE38BD8, 0xF2C94C, 0x9B8CF7, 0x5FD4C8]
        var h: UInt32 = 5381
        for b in name.utf8 { h = (h &* 33) &+ UInt32(b) }
        return hex(palette[Int(h % UInt32(palette.count))])
    }

    public static func monogram(_ name: String) -> String {
        let parts = name.split(whereSeparator: { $0 == " " || $0 == "_" || $0 == "-" })
        if parts.count >= 2 {
            return (String(parts[0].prefix(1)) + String(parts[1].prefix(1))).uppercased()
        }
        return String(name.prefix(2)).uppercased()
    }

    public static func relative(_ ms: Int64) -> String {
        let secs = max(0, Int(Date().timeIntervalSince1970) - Int(ms / 1000))
        if secs < 60 { return "now" }
        if secs < 3600 { return "\(secs / 60)m" }
        if secs < 86400 { return "\(secs / 3600)h" }
        return "\(secs / 86400)d"
    }

    /// `formatDuration` (orchestrationTimingCopy) : « 640ms », « 4.2s », « 42s », « 3m 5s »,
    /// « 1h 2m 3s », « 1h 3s », « 1h ». L'unité est choisie après l'arrondi (59,5 s ne donne pas « 60s »).
    public static func duration(_ ms: Int64) -> String {
        if ms < 0 { return "0ms" }
        if ms < 1_000 { return "\(max(1, ms))ms" }
        if ms < 10_000 {
            let tenths = (Double(ms) / 100).rounded() / 10
            return tenths == tenths.rounded() ? "\(Int(tenths))s" : "\(tenths)s"
        }
        let total = Int((Double(ms) / 1000).rounded())
        if total < 60 { return "\(total)s" }
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        if hours == 0 { return "\(minutes)m \(seconds)s" }
        if minutes > 0 { return "\(hours)h \(minutes)m \(seconds)s" }
        return seconds > 0 ? "\(hours)h \(seconds)s" : "\(hours)h"
    }
}


/// The bottom edge of a text that goes on below: its last points fade out. The system's own scroll edge
/// effect works under a bar only.
enum FBottomFade { static let height: CGFloat = 14 }

extension View {
    func fBottomFade(_ shown: Bool) -> some View {
        mask {
            VStack(spacing: 0) {
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: shown ? FBottomFade.height : 0)
            }
        }
    }
}
