import AppKit
import FondationKit
import SwiftUI

// Briques visuelles T3 partagées par toutes les pages Settings.

enum SettingsColors {
    // Fenêtre Réglages : fond neutre unique, filets fins, contrôles remplis (pas de cadre).
    // Les remplissages sont des voiles du texte principal : ils restent justes sur un thème (Claude, Codex).
    static func strong(_ s: ColorScheme) -> Color { T3.themed(s, \.fg) ?? (s == .dark ? T3.hex(0xECECEC) : T3.hex(0x1A1A1A)) }
    static func muted(_ s: ColorScheme) -> Color { T3.themed(s, \.fgMuted) ?? (s == .dark ? T3.hex(0x9E9E9E) : T3.hex(0x6B6B6B)) }
    static func navMuted(_ s: ColorScheme) -> Color { muted(s).opacity(0.85) }
    static func navIcon(_ s: ColorScheme) -> Color { strong(s).opacity(0.85) }
    /// Fond du contenu et de la barre de titre.
    static func window(_ s: ColorScheme) -> Color { T3.themed(s, \.canvas) ?? (s == .dark ? T3.hex(0x1D1D1D) : T3.hex(0xFFFFFF)) }
    /// Fond de la barre latérale (un cran sous le contenu).
    static func sidebar(_ s: ColorScheme) -> Color { T3.themed(s, \.sidebar) ?? (s == .dark ? T3.hex(0x181818) : T3.hex(0xF7F7F7)) }
    /// Filet sous la barre de titre et entre barre latérale et contenu.
    static func hairline(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.1 : 0.09) }
    /// Filet entre deux lignes d'une section.
    static func rowDivider(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.055 : 0.07) }
    /// Remplissage des champs, menus, segments et badges.
    static func fill(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.055 : 0.05) }
    static func fillHover(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.085 : 0.075) }
    /// Remplissage des boutons (Edit, Open...).
    static func fillStrong(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.14 : 0.075) }
    static func fillStrongHover(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.19 : 0.11) }
    /// Segment choisi : plus clair que la piste en sombre, blanc en clair.
    static func segmentSelected(_ s: ColorScheme) -> Color { s == .dark ? strong(s).opacity(0.22) : T3.hex(0xFFFFFF) }
    /// Pilule de la page choisie dans la barre latérale.
    static func navPill(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.12 : 0.075) }
    static func navHover(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.05 : 0.04) }
    /// Surlignage d'une correspondance de recherche.
    static func highlight(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xC9A227, 0.42) : T3.hex(0xFFD84D, 0.55) }
    static func card(_ s: ColorScheme) -> Color { T3.themed(s, \.cardBg) ?? (s == .dark ? T3.hex(0x232323) : T3.hex(0xFAFAFA)) }
    static func cardBorder(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.08 : 0.1) }
    static func divider(_ s: ColorScheme) -> Color { rowDivider(s) }
    static func headerDivider(_ s: ColorScheme) -> Color { hairline(s) }
    static func navBorder(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.075 : 0.08) }
    static func panelBorder(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.1 : 0.12) }
    static func navBg(_ s: ColorScheme) -> Color { sidebar(s) }
    static func field(_ s: ColorScheme) -> Color { T3.themed(s, \.composerBg) ?? (s == .dark ? T3.hex(0x262626) : T3.hex(0xF2F2F2)) }
    static func fieldBorder(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.1 : 0.12) }
    static func fieldBorderTop(_ s: ColorScheme) -> Color { fieldBorder(s) }
    static func navSelected(_ s: ColorScheme) -> Color { navPill(s) }
    /// Cartes de thème et de mode.
    static func themeCard(_ s: ColorScheme) -> Color { T3.themed(s, \.cardBg) ?? (s == .dark ? T3.hex(0x242424) : T3.hex(0xF7F7F7)) }
    static func themeCardBorder(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.09 : 0.1) }
    static func kbd(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.08 : 0.06) }
    /// Interrupteurs, curseurs et boutons principaux : bleu des réglages, ou accent du thème
    /// Claude / Codex quand l'un d'eux est actif. Couleur dynamique AppKit (apparence dessinée).
    static var switchOn: Color {
        _ = T3.theme
        return Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let v = FondationThemeStore.shared.palette(dark ? .dark : .light)?.accent ?? (dark ? 0x2B71D6 : 0x2A6FDB)
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    static func switchOff(_ s: ColorScheme) -> Color { strong(s).opacity(s == .dark ? 0.2 : 0.14) }
    static func switchThumbOff(_ s: ColorScheme) -> Color { T3.hex(0xFFFFFF) }
    /// Pastille d'un interrupteur activé : couleur « sur accent » du thème, pour rester visible
    /// quand l'accent est clair (Codex sombre : accent blanc, pastille quasi noire).
    static var switchThumbOn: Color {
        _ = T3.theme
        return Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let v = FondationThemeStore.shared.palette(dark ? .dark : .light)?.onAccent ?? 0xFFFFFF
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
}

/// Bordure intérieure 1 px (comme `border` CSS) : évite le trait à cheval sur deux pixels.
extension View {
    func sBorder(_ color: Color, radius: CGFloat, width: CGFloat = 1) -> some View {
        overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(color, lineWidth: width))
    }
}

// ── Icônes Lucide (tracés 24×24 copiés de T3, trait 2, extrémités rondes) ──

enum Lucide {
    static let svg: [String: String] = [
        // LUCIDE-BEGIN (généré depuis lucide-react 0.561 : scratchpad/lucide-regen.py)
        "snap-shot": #"<path d="M8 3H6a3 3 0 0 0-3 3v2M16 3h2a3 3 0 0 1 3 3v2M21 16v2a3 3 0 0 1-3 3h-2M8 21H6a3 3 0 0 1-3-3v-2"/><rect width="10" height="8" x="7" y="8" rx="2"/><circle cx="12" cy="12" r="1.5"/>"#,
        "settings-2": #"<path d="M14 17H5"/><path d="M19 7h-9"/><circle cx="17" cy="17" r="3"/><circle cx="7" cy="7" r="3"/>"#,
        "palette": #"<path d="M12 22a1 1 0 0 1 0-20 10 9 0 0 1 10 9 5 5 0 0 1-5 5h-2.25a1.75 1.75 0 0 0-1.4 2.8l.3.4a1.75 1.75 0 0 1-1.4 2.8z"/><circle cx="13.5" cy="6.5" r=".5" fill="currentColor"/><circle cx="17.5" cy="10.5" r=".5" fill="currentColor"/><circle cx="6.5" cy="12.5" r=".5" fill="currentColor"/><circle cx="8.5" cy="7.5" r=".5" fill="currentColor"/>"#,
        "message-square-text": #"<path d="M22 17a2 2 0 0 1-2 2H6.828a2 2 0 0 0-1.414.586l-2.202 2.202A.71.71 0 0 1 2 21.286V5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2z"/><path d="M7 11h10"/><path d="M7 15h6"/><path d="M7 7h8"/>"#,
        "file-diff": #"<path d="M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z"/><path d="M9 10h6"/><path d="M12 13V7"/><path d="M9 17h6"/>"#,
        "keyboard": #"<path d="M10 8h.01"/><path d="M12 12h.01"/><path d="M14 8h.01"/><path d="M16 12h.01"/><path d="M18 8h.01"/><path d="M6 8h.01"/><path d="M7 16h10"/><path d="M8 12h.01"/><rect width="20" height="16" x="2" y="4" rx="2"/>"#,
        "mic": #"<path d="M12 19v3"/><path d="M19 10v2a7 7 0 0 1-14 0v-2"/><rect x="9" y="2" width="6" height="13" rx="3"/>"#,
        "bot": #"<path d="M12 8V4H8"/><rect width="16" height="12" x="4" y="8" rx="2"/><path d="M2 14h2"/><path d="M20 14h2"/><path d="M15 13v2"/><path d="M9 13v2"/>"#,
        "messages-square": #"<path d="M16 10a2 2 0 0 1-2 2H6.828a2 2 0 0 0-1.414.586l-2.202 2.202A.71.71 0 0 1 2 14.286V4a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2z"/><path d="M20 9a2 2 0 0 1 2 2v10.286a.71.71 0 0 1-1.212.502l-2.202-2.202A2 2 0 0 0 17.172 19H10a2 2 0 0 1-2-2v-1"/>"#,
        "globe": #"<circle cx="12" cy="12" r="10"/><path d="M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20"/><path d="M2 12h20"/>"#,
        "smartphone": #"<rect width="14" height="20" x="5" y="2" rx="2" ry="2"/><path d="M12 18h.01"/>"#,
        "calendar-clock": #"<path d="M16 14v2.2l1.6 1"/><path d="M16 2v4"/><path d="M21 7.5V6a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h3.5"/><path d="M3 10h5"/><path d="M8 2v4"/><circle cx="16" cy="16" r="6"/>"#,
        "panels-top-left": #"<rect width="18" height="18" x="3" y="3" rx="2"/><path d="M3 9h18"/><path d="M9 21V9"/>"#,
        "git-branch": #"<line x1="6" x2="6" y1="3" y2="15"/><circle cx="18" cy="6" r="3"/><circle cx="6" cy="18" r="3"/><path d="M18 9a9 9 0 0 1-9 9"/>"#,
        "folder-tree": #"<path d="M20 10a1 1 0 0 0 1-1V6a1 1 0 0 0-1-1h-2.5a1 1 0 0 1-.8-.4l-.9-1.2A1 1 0 0 0 15 3h-2a1 1 0 0 0-1 1v5a1 1 0 0 0 1 1Z"/><path d="M20 21a1 1 0 0 0 1-1v-3a1 1 0 0 0-1-1h-2.9a1 1 0 0 1-.88-.55l-.42-.85a1 1 0 0 0-.92-.6H13a1 1 0 0 0-1 1v5a1 1 0 0 0 1 1Z"/><path d="M3 5a2 2 0 0 0 2 2h3"/><path d="M3 3v13a2 2 0 0 0 2 2h3"/>"#,
        "server": #"<rect width="20" height="8" x="2" y="2" rx="2" ry="2"/><rect width="20" height="8" x="2" y="14" rx="2" ry="2"/><line x1="6" x2="6.01" y1="6" y2="6"/><line x1="6" x2="6.01" y1="18" y2="18"/>"#,
        "shield-check": #"<path d="M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z"/><path d="m9 12 2 2 4-4"/>"#,
        "wrench": #"<path d="M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.106-3.105c.32-.322.863-.22.983.218a6 6 0 0 1-8.259 7.057l-7.91 7.91a1 1 0 0 1-2.999-3l7.91-7.91a6 6 0 0 1 7.057-8.259c.438.12.54.662.219.984z"/>"#,
        "flask-conical": #"<path d="M14 2v6a2 2 0 0 0 .245.96l5.51 10.08A2 2 0 0 1 18 22H6a2 2 0 0 1-1.755-2.96l5.51-10.08A2 2 0 0 0 10 8V2"/><path d="M6.453 15h11.094"/><path d="M8.5 2h7"/>"#,
        "info": #"<circle cx="12" cy="12" r="10"/><path d="M12 16v-4"/><path d="M12 8h.01"/>"#,
        "archive": #"<rect width="20" height="5" x="2" y="3" rx="1"/><path d="M4 8v11a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8"/><path d="M10 12h4"/>"#,
        "rotate-ccw": #"<path d="M3 12a9 9 0 1 0 9-9 9.75 9.75 0 0 0-6.74 2.74L3 8"/><path d="M3 3v5h5"/>"#,
        "x": #"<path d="M18 6 6 18"/><path d="m6 6 12 12"/>"#,
        "chevron-down": #"<path d="m6 9 6 6 6-6"/>"#,
        "chevron-right": #"<path d="m9 18 6-6-6-6"/>"#,
        "chevron-up": #"<path d="m18 15-6-6-6 6"/>"#,
        "chevrons-up-down": #"<path d="m7 15 5 5 5-5"/><path d="m7 9 5-5 5 5"/>"#,
        "search": #"<path d="m21 21-4.34-4.34"/><circle cx="11" cy="11" r="8"/>"#,
        "plus": #"<path d="M5 12h14"/><path d="M12 5v14"/>"#,
        "minus": #"<path d="M5 12h14"/>"#,
        "check": #"<path d="M20 6 9 17l-5-5"/>"#,
        "external-link": #"<path d="M15 3h6v6"/><path d="M10 14 21 3"/><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/>"#,
        "refresh-cw": #"<path d="M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8"/><path d="M21 3v5h-5"/><path d="M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16"/><path d="M8 16H3v5"/>"#,
        "trash-2": #"<path d="M10 11v6"/><path d="M14 11v6"/><path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6"/><path d="M3 6h18"/><path d="M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"/>"#,
        "pencil": #"<path d="M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-.5.83l-1.321 4.352a.5.5 0 0 0 .623.622l4.353-1.32a2 2 0 0 0 .83-.497z"/><path d="m15 5 4 4"/>"#,
        "folder-open": #"<path d="m6 14 1.5-2.9A2 2 0 0 1 9.24 10H20a2 2 0 0 1 1.94 2.5l-1.54 6a2 2 0 0 1-1.95 1.5H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69.9l.81 1.2a2 2 0 0 0 1.67.9H18a2 2 0 0 1 2 2v2"/>"#,
        "paintbrush": #"<path d="m14.622 17.897-10.68-2.913"/><path d="M18.376 2.622a1 1 0 1 1 3.002 3.002L17.36 9.643a.5.5 0 0 0 0 .707l.944.944a2.41 2.41 0 0 1 0 3.408l-.944.944a.5.5 0 0 1-.707 0L8.354 7.348a.5.5 0 0 1 0-.707l.944-.944a2.41 2.41 0 0 1 3.408 0l.944.944a.5.5 0 0 0 .707 0z"/><path d="M9 8c-1.804 2.71-3.97 3.46-6.583 3.948a.507.507 0 0 0-.302.819l7.32 8.883a1 1 0 0 0 1.185.204C12.735 20.405 16 16.792 16 15"/>"#,
        "copy": #"<rect width="14" height="14" x="8" y="8" rx="2" ry="2"/><path d="M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2"/>"#,
        "file-braces": #"<path d="M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z"/><path d="M14 2v5a1 1 0 0 0 1 1h5"/><path d="M10 12a1 1 0 0 0-1 1v1a1 1 0 0 1-1 1 1 1 0 0 1 1 1v1a1 1 0 0 0 1 1"/><path d="M14 18a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1 1 1 0 0 1-1-1v-1a1 1 0 0 0-1-1"/>"#,
        "play": #"<path d="M5 5a2 2 0 0 1 3.008-1.728l11.997 6.998a2 2 0 0 1 .003 3.458l-12 7A2 2 0 0 1 5 19z"/>"#,
        "triangle-alert": #"<path d="m21.73 18-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3"/><path d="M12 9v4"/><path d="M12 17h.01"/>"#,
        "ellipsis": #"<circle cx="12" cy="12" r="1"/><circle cx="19" cy="12" r="1"/><circle cx="5" cy="12" r="1"/>"#,
        "laptop": #"<path d="M18 5a2 2 0 0 1 2 2v8.526a2 2 0 0 0 .212.897l1.068 2.127a1 1 0 0 1-.9 1.45H3.62a1 1 0 0 1-.9-1.45l1.068-2.127A2 2 0 0 0 4 15.526V7a2 2 0 0 1 2-2z"/><path d="M20.054 15.987H3.946"/>"#,
        "folder": #"<path d="M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z"/>"#,
        "qr-code": #"<rect width="5" height="5" x="3" y="3" rx="1"/><rect width="5" height="5" x="16" y="3" rx="1"/><rect width="5" height="5" x="3" y="16" rx="1"/><path d="M21 16h-3a2 2 0 0 0-2 2v3"/><path d="M21 21v.01"/><path d="M12 7v3a2 2 0 0 1-2 2H7"/><path d="M3 12h.01"/><path d="M12 3h.01"/><path d="M12 16v.01"/><path d="M16 12h1"/><path d="M21 12v.01"/><path d="M12 21v-1"/>"#,
        "map": #"<path d="M14.106 5.553a2 2 0 0 0 1.788 0l3.659-1.83A1 1 0 0 1 21 4.619v12.764a1 1 0 0 1-.553.894l-4.553 2.277a2 2 0 0 1-1.788 0l-4.212-2.106a2 2 0 0 0-1.788 0l-3.659 1.83A1 1 0 0 1 3 19.381V6.618a1 1 0 0 1 .553-.894l4.553-2.277a2 2 0 0 1 1.788 0z"/><path d="M15 5.764v15"/><path d="M9 3.236v15"/>"#,
        "list": #"<path d="M3 5h.01"/><path d="M3 12h.01"/><path d="M3 19h.01"/><path d="M8 5h13"/><path d="M8 12h13"/><path d="M8 19h13"/>"#,
        "rotate-cw": #"<path d="M21 12a9 9 0 1 1-9-9c2.52 0 4.93 1 6.74 2.74L21 8"/><path d="M21 3v5h-5"/>"#,
        "apple": #"<path d="M12 6.528V3a1 1 0 0 1 1-1h0"/><path d="M18.237 21A15 15 0 0 0 22 11a6 6 0 0 0-10-4.472A6 6 0 0 0 2 11a15.1 15.1 0 0 0 3.763 10 3 3 0 0 0 3.648.648 5.5 5.5 0 0 1 5.178 0A3 3 0 0 0 18.237 21"/>"#,
        "circle-alert": #"<circle cx="12" cy="12" r="10"/><line x1="12" x2="12" y1="8" y2="12"/><line x1="12" x2="12.01" y1="16" y2="16"/>"#,
        "loader-circle": #"<path d="M21 12a9 9 0 1 1-6.219-8.56"/>"#,
        "sun": #"<circle cx="12" cy="12" r="4"/><path d="M12 2v2"/><path d="M12 20v2"/><path d="m4.93 4.93 1.41 1.41"/><path d="m17.66 17.66 1.41 1.41"/><path d="M2 12h2"/><path d="M20 12h2"/><path d="m6.34 17.66-1.41 1.41"/><path d="m19.07 4.93-1.41 1.41"/>"#,
        "moon": #"<path d="M20.985 12.486a9 9 0 1 1-9.473-9.472c.405-.022.617.46.402.803a6 6 0 0 0 8.268 8.268c.344-.215.825-.004.803.401"/>"#,
        "monitor": #"<rect width="20" height="14" x="2" y="3" rx="2"/><line x1="8" x2="16" y1="21" y2="21"/><line x1="12" x2="12" y1="17" y2="21"/>"#,
        "link": #"<path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71"/><path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"/>"#,
        "unlink": #"<path d="m18.84 12.25 1.72-1.71h-.02a5.004 5.004 0 0 0-.12-7.07 5.006 5.006 0 0 0-6.95 0l-1.72 1.71"/><path d="m5.17 11.75-1.71 1.71a5.004 5.004 0 0 0 .12 7.07 5.006 5.006 0 0 0 6.95 0l1.71-1.71"/><line x1="8" x2="8" y1="2" y2="5"/><line x1="2" x2="5" y1="8" y2="8"/><line x1="16" x2="16" y1="19" y2="22"/><line x1="19" x2="22" y1="16" y2="16"/>"#,
        "key-round": #"<path d="M2.586 17.414A2 2 0 0 0 2 18.828V21a1 1 0 0 0 1 1h3a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h1a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h.172a2 2 0 0 0 1.414-.586l.814-.814a6.5 6.5 0 1 0-4-4z"/><circle cx="16.5" cy="7.5" r=".5" fill="currentColor"/>"#,
        "eye": #"<path d="M2.062 12.348a1 1 0 0 1 0-.696 10.75 10.75 0 0 1 19.876 0 1 1 0 0 1 0 .696 10.75 10.75 0 0 1-19.876 0"/><circle cx="12" cy="12" r="3"/>"#,
        "eye-off": #"<path d="M10.733 5.076a10.744 10.744 0 0 1 11.205 6.575 1 1 0 0 1 0 .696 10.747 10.747 0 0 1-1.444 2.49"/><path d="M14.084 14.158a3 3 0 0 1-4.242-4.242"/><path d="M17.479 17.499a10.75 10.75 0 0 1-15.417-5.151 1 1 0 0 1 0-.696 10.75 10.75 0 0 1 4.446-5.143"/><path d="m2 2 20 20"/>"#,
        "arrow-up-right": #"<path d="M7 7h10v10"/><path d="M7 17 17 7"/>"#,
        "square-arrow-out-up-right": #"<path d="M21 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h6"/><path d="m21 3-9 9"/><path d="M15 3h6v6"/>"#,
        "download": #"<path d="M12 15V3"/><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><path d="m7 10 5 5 5-5"/>"#,
        "upload": #"<path d="M12 3v12"/><path d="m17 8-5-5-5 5"/><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/>"#,
        "cloud": #"<path d="M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9Z"/>"#,
        "terminal": #"<path d="M12 19h8"/><path d="m4 17 6-6-6-6"/>"#,
        "git-merge": #"<circle cx="18" cy="18" r="3"/><circle cx="6" cy="6" r="3"/><path d="M6 21V9a9 9 0 0 0 9 9"/>"#,
        "github": #"<path d="M15 22v-4a4.8 4.8 0 0 0-1-3.5c3 0 6-2 6-5.5.08-1.25-.27-2.48-1-3.5.28-1.15.28-2.35 0-3.5 0 0-1 0-3 1.5-2.64-.5-5.36-.5-8 0C6 2 5 2 5 2c-.3 1.15-.3 2.35 0 3.5A5.403 5.403 0 0 0 4 9c0 3.5 3 5.5 6 5.5-.39.49-.68 1.05-.85 1.65-.17.6-.22 1.23-.15 1.85v4"/><path d="M9 18c-4.51 2-5-2-7-2"/>"#,
        "cpu": #"<path d="M12 20v2"/><path d="M12 2v2"/><path d="M17 20v2"/><path d="M17 2v2"/><path d="M2 12h2"/><path d="M2 17h2"/><path d="M2 7h2"/><path d="M20 12h2"/><path d="M20 17h2"/><path d="M20 7h2"/><path d="M7 20v2"/><path d="M7 2v2"/><rect x="4" y="4" width="16" height="16" rx="2"/><rect x="8" y="8" width="8" height="8" rx="1"/>"#,
        "sparkles": #"<path d="M11.017 2.814a1 1 0 0 1 1.966 0l1.051 5.558a2 2 0 0 0 1.594 1.594l5.558 1.051a1 1 0 0 1 0 1.966l-5.558 1.051a2 2 0 0 0-1.594 1.594l-1.051 5.558a1 1 0 0 1-1.966 0l-1.051-5.558a2 2 0 0 0-1.594-1.594l-5.558-1.051a1 1 0 0 1 0-1.966l5.558-1.051a2 2 0 0 0 1.594-1.594z"/><path d="M20 2v4"/><path d="M22 4h-4"/><circle cx="4" cy="20" r="2"/>"#,
        "zap": #"<path d="M4 14a1 1 0 0 1-.78-1.63l9.9-10.2a.5.5 0 0 1 .86.46l-1.92 6.02A1 1 0 0 0 13 10h7a1 1 0 0 1 .78 1.63l-9.9 10.2a.5.5 0 0 1-.86-.46l1.92-6.02A1 1 0 0 0 11 14z"/>"#,
        "shield": #"<path d="M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z"/>"#,
        "lock": #"<rect width="18" height="11" x="3" y="11" rx="2" ry="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/>"#,
        "users": #"<path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><path d="M16 3.128a4 4 0 0 1 0 7.744"/><path d="M22 21v-2a4 4 0 0 0-3-3.87"/><circle cx="9" cy="7" r="4"/>"#,
        "user-plus": #"<path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><line x1="19" x2="19" y1="8" y2="14"/><line x1="22" x2="16" y1="11" y2="11"/>"#,
        "globe-lock": #"<path d="M15.686 15A14.5 14.5 0 0 1 12 22a14.5 14.5 0 0 1 0-20 10 10 0 1 0 9.542 13"/><path d="M2 12h8.5"/><path d="M20 6V4a2 2 0 1 0-4 0v2"/><rect width="8" height="5" x="14" y="6" rx="1"/>"#,
        "wifi": #"<path d="M12 20h.01"/><path d="M2 8.82a15 15 0 0 1 20 0"/><path d="M5 12.859a10 10 0 0 1 14 0"/><path d="M8.5 16.429a5 5 0 0 1 7 0"/>"#,
        "tablet": #"<rect width="16" height="20" x="4" y="2" rx="2" ry="2"/><line x1="12" x2="12.01" y1="18" y2="18"/>"#,
        "camera": #"<path d="M13.997 4a2 2 0 0 1 1.76 1.05l.486.9A2 2 0 0 0 18.003 7H20a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V9a2 2 0 0 1 2-2h1.997a2 2 0 0 0 1.759-1.048l.489-.904A2 2 0 0 1 10.004 4z"/><circle cx="12" cy="13" r="3"/>"#,
        "video": #"<path d="m16 13 5.223 3.482a.5.5 0 0 0 .777-.416V7.87a.5.5 0 0 0-.752-.432L16 10.5"/><rect x="2" y="6" width="14" height="12" rx="2"/>"#,
        "mouse-pointer-click": #"<path d="M14 4.1 12 6"/><path d="m5.1 8-2.9-.8"/><path d="m6 12-1.9 2"/><path d="M7.2 2.2 8 5.1"/><path d="M9.037 9.69a.498.498 0 0 1 .653-.653l11 4.5a.5.5 0 0 1-.074.949l-4.349 1.041a1 1 0 0 0-.74.739l-1.04 4.35a.5.5 0 0 1-.95.074z"/>"#,
        "radio": #"<path d="M16.247 7.761a6 6 0 0 1 0 8.478"/><path d="M19.075 4.933a10 10 0 0 1 0 14.134"/><path d="M4.925 19.067a10 10 0 0 1 0-14.134"/><path d="M7.753 16.239a6 6 0 0 1 0-8.478"/><circle cx="12" cy="12" r="2"/>"#,
        "clock": #"<path d="M12 6v6l4 2"/><circle cx="12" cy="12" r="10"/>"#,
        "timer": #"<line x1="10" x2="14" y1="2" y2="2"/><line x1="12" x2="15" y1="14" y2="11"/><circle cx="12" cy="14" r="8"/>"#,
        "bell": #"<path d="M10.268 21a2 2 0 0 0 3.464 0"/><path d="M3.262 15.326A1 1 0 0 0 4 17h16a1 1 0 0 0 .74-1.673C19.41 13.956 18 12.499 18 8A6 6 0 0 0 6 8c0 4.499-1.411 5.956-2.738 7.326"/>"#,
        "bell-off": #"<path d="M10.268 21a2 2 0 0 0 3.464 0"/><path d="M17 17H4a1 1 0 0 1-.74-1.673C4.59 13.956 6 12.499 6 8a6 6 0 0 1 .258-1.742"/><path d="m2 2 20 20"/><path d="M8.668 3.01A6 6 0 0 1 18 8c0 2.687.77 4.653 1.707 6.05"/>"#,
        "arrow-left": #"<path d="m12 19-7-7 7-7"/><path d="M19 12H5"/>"#,
        "arrow-right": #"<path d="M5 12h14"/><path d="m12 5 7 7-7 7"/>"#,
        "grip-vertical": #"<circle cx="9" cy="12" r="1"/><circle cx="9" cy="5" r="1"/><circle cx="9" cy="19" r="1"/><circle cx="15" cy="12" r="1"/><circle cx="15" cy="5" r="1"/><circle cx="15" cy="19" r="1"/>"#,
        "history": #"<path d="M3 12a9 9 0 1 0 9-9 9.75 9.75 0 0 0-6.74 2.74L3 8"/><path d="M3 3v5h5"/><path d="M12 7v5l4 2"/>"#,
        "archive-restore": #"<rect width="20" height="5" x="2" y="3" rx="1"/><path d="M4 8v11a2 2 0 0 0 2 2h2"/><path d="M20 8v11a2 2 0 0 1-2 2h-2"/><path d="m9 15 3-3 3 3"/><path d="M12 12v9"/>"#,
        "trash": #"<path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6"/><path d="M3 6h18"/><path d="M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"/>"#,
        "circle-check": #"<circle cx="12" cy="12" r="10"/><path d="m9 12 2 2 4-4"/>"#,
        "circle-x": #"<circle cx="12" cy="12" r="10"/><path d="m15 9-6 6"/><path d="m9 9 6 6"/>"#,
        "circle": #"<circle cx="12" cy="12" r="10"/>"#,
        "server-cog": #"<path d="m10.852 14.772-.383.923"/><path d="M13.148 14.772a3 3 0 1 0-2.296-5.544l-.383-.923"/><path d="m13.148 9.228.383-.923"/><path d="m13.53 15.696-.382-.924a3 3 0 1 1-2.296-5.544"/><path d="m14.772 10.852.923-.383"/><path d="m14.772 13.148.923.383"/><path d="M4.5 10H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2v4a2 2 0 0 1-2 2h-.5"/><path d="M4.5 14H4a2 2 0 0 0-2 2v4a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-4a2 2 0 0 0-2-2h-.5"/><path d="M6 18h.01"/><path d="M6 6h.01"/><path d="m9.228 10.852-.923-.383"/><path d="m9.228 13.148-.923.383"/>"#,
        "network": #"<rect x="16" y="16" width="6" height="6" rx="1"/><rect x="2" y="16" width="6" height="6" rx="1"/><rect x="9" y="2" width="6" height="6" rx="1"/><path d="M5 16v-3a1 1 0 0 1 1-1h12a1 1 0 0 1 1 1v3"/><path d="M12 12V8"/>"#,
        "plug": #"<path d="M12 22v-5"/><path d="M15 8V2"/><path d="M17 8a1 1 0 0 1 1 1v4a4 4 0 0 1-4 4h-4a4 4 0 0 1-4-4V9a1 1 0 0 1 1-1z"/><path d="M9 8V2"/>"#,
        "unplug": #"<path d="m19 5 3-3"/><path d="m2 22 3-3"/><path d="M6.3 20.3a2.4 2.4 0 0 0 3.4 0L12 18l-6-6-2.3 2.3a2.4 2.4 0 0 0 0 3.4Z"/><path d="M7.5 13.5 10 11"/><path d="M10.5 16.5 13 14"/><path d="m12 6 6 6 2.3-2.3a2.4 2.4 0 0 0 0-3.4l-2.6-2.6a2.4 2.4 0 0 0-3.4 0Z"/>"#,
        "badge-check": #"<path d="M3.85 8.62a4 4 0 0 1 4.78-4.77 4 4 0 0 1 6.74 0 4 4 0 0 1 4.78 4.78 4 4 0 0 1 0 6.74 4 4 0 0 1-4.77 4.78 4 4 0 0 1-6.75 0 4 4 0 0 1-4.78-4.77 4 4 0 0 1 0-6.76Z"/><path d="m9 12 2 2 4-4"/>"#,
        "git-pull-request": #"<circle cx="18" cy="18" r="3"/><circle cx="6" cy="6" r="3"/><path d="M13 6h3a2 2 0 0 1 2 2v7"/><line x1="6" x2="6" y1="9" y2="21"/>"#,
        "circle-dot": #"<circle cx="12" cy="12" r="10"/><circle cx="12" cy="12" r="1"/>"#,
        "hard-drive": #"<line x1="22" x2="2" y1="12" y2="12"/><path d="M5.45 5.11 2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z"/><line x1="6" x2="6.01" y1="16" y2="16"/><line x1="10" x2="10.01" y1="16" y2="16"/>"#,
        "save": #"<path d="M15.2 3a2 2 0 0 1 1.4.6l3.8 3.8a2 2 0 0 1 .6 1.4V19a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2z"/><path d="M17 21v-7a1 1 0 0 0-1-1H8a1 1 0 0 0-1 1v7"/><path d="M7 3v4a1 1 0 0 0 1 1h7"/>"#,
        "square-terminal": #"<path d="m7 11 2-2-2-2"/><path d="M11 13h4"/><rect width="18" height="18" x="3" y="3" rx="2" ry="2"/>"#,
        "smartphone-charging": #"<rect width="14" height="20" x="5" y="2" rx="2" ry="2"/><path d="M12.667 8 10 12h4l-2.667 4"/>"#,
        "tablet-smartphone": #"<rect width="10" height="14" x="3" y="8" rx="2"/><path d="M5 4a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2h-2.4"/><path d="M8 18h.01"/>"#,
        "scan-line": #"<path d="M3 7V5a2 2 0 0 1 2-2h2"/><path d="M17 3h2a2 2 0 0 1 2 2v2"/><path d="M21 17v2a2 2 0 0 1-2 2h-2"/><path d="M7 21H5a2 2 0 0 1-2-2v-2"/><path d="M7 12h10"/>"#,
        "refresh-ccw": #"<path d="M21 12a9 9 0 0 0-9-9 9.75 9.75 0 0 0-6.74 2.74L3 8"/><path d="M3 3v5h5"/><path d="M3 12a9 9 0 0 0 9 9 9.75 9.75 0 0 0 6.74-2.74L21 16"/><path d="M16 16h5v5"/>"#,
        "arrow-down-to-line": #"<path d="M12 17V3"/><path d="m6 11 6 6 6-6"/><path d="M19 21H5"/>"#,
        "folder-git-2": #"<path d="M18 19a5 5 0 0 1-5-5v8"/><path d="M9 20H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69.9l.81 1.2a2 2 0 0 0 1.67.9H20a2 2 0 0 1 2 2v5"/><circle cx="13" cy="12" r="2"/><circle cx="20" cy="19" r="2"/>"#,
        "workflow": #"<rect width="8" height="8" x="3" y="3" rx="2"/><path d="M7 11v4a2 2 0 0 0 2 2h4"/><rect width="8" height="8" x="13" y="13" rx="2"/>"#,
        "book-open": #"<path d="M12 7v14"/><path d="M3 18a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h5a4 4 0 0 1 4 4 4 4 0 0 1 4-4h5a1 1 0 0 1 1 1v13a1 1 0 0 1-1 1h-6a3 3 0 0 0-3 3 3 3 0 0 0-3-3z"/>"#,
        "file-text": #"<path d="M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z"/><path d="M14 2v5a1 1 0 0 0 1 1h5"/><path d="M10 9H8"/><path d="M16 13H8"/><path d="M16 17H8"/>"#,
        "cog": #"<path d="M11 10.27 7 3.34"/><path d="m11 13.73-4 6.93"/><path d="M12 22v-2"/><path d="M12 2v2"/><path d="M14 12h8"/><path d="m17 20.66-1-1.73"/><path d="m17 3.34-1 1.73"/><path d="M2 12h2"/><path d="m20.66 17-1.73-1"/><path d="m20.66 7-1.73 1"/><path d="m3.34 17 1.73-1"/><path d="m3.34 7 1.73 1"/><circle cx="12" cy="12" r="2"/><circle cx="12" cy="12" r="8"/>"#,
        "activity": #"<path d="M22 12h-2.48a2 2 0 0 0-1.93 1.46l-2.35 8.36a.25.25 0 0 1-.48 0L9.24 2.18a.25.25 0 0 0-.48 0l-2.35 8.36A2 2 0 0 1 4.49 12H2"/>"#,
        "mail": #"<path d="m22 7-8.991 5.727a2 2 0 0 1-2.009 0L2 7"/><rect x="2" y="4" width="20" height="16" rx="2"/>"#,
        "volume-2": #"<path d="M11 4.702a.705.705 0 0 0-1.203-.498L6.413 7.587A1.4 1.4 0 0 1 5.416 8H3a1 1 0 0 0-1 1v6a1 1 0 0 0 1 1h2.416a1.4 1.4 0 0 1 .997.413l3.383 3.384A.705.705 0 0 0 11 19.298z"/><path d="M16 9a5 5 0 0 1 0 6"/><path d="M19.364 18.364a9 9 0 0 0 0-12.728"/>"#,
        "audio-lines": #"<path d="M2 10v3"/><path d="M6 6v11"/><path d="M10 3v18"/><path d="M14 8v7"/><path d="M18 5v13"/><path d="M22 10v3"/>"#,
        "languages": #"<path d="m5 8 6 6"/><path d="m4 14 6-6 2-3"/><path d="M2 5h12"/><path d="M7 2h1"/><path d="m22 22-5-10-5 10"/><path d="M14 18h6"/>"#,
        "type": #"<path d="M12 4v16"/><path d="M4 7V5a1 1 0 0 1 1-1h14a1 1 0 0 1 1 1v2"/><path d="M9 20h6"/>"#,
        "gauge": #"<path d="m12 14 4-4"/><path d="M3.34 19a10 10 0 1 1 17.32 0"/>"#,
        "shield-off": #"<path d="m2 2 20 20"/><path d="M5 5a1 1 0 0 0-1 1v7c0 5 3.5 7.5 7.67 8.94a1 1 0 0 0 .67.01c2.35-.82 4.48-1.97 5.9-3.71"/><path d="M9.309 3.652A12.252 12.252 0 0 0 11.24 2.28a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1v7a9.784 9.784 0 0 1-.08 1.264"/>"#,
        "file-pen": #"<path d="M12.659 22H18a2 2 0 0 0 2-2V8a2.4 2.4 0 0 0-.706-1.706l-3.588-3.588A2.4 2.4 0 0 0 14 2H6a2 2 0 0 0-2 2v9.34"/><path d="M14 2v5a1 1 0 0 0 1 1h5"/><path d="M10.378 12.622a1 1 0 0 1 3 3.003L8.36 20.637a2 2 0 0 1-.854.506l-2.867.837a.5.5 0 0 1-.62-.62l.836-2.869a2 2 0 0 1 .506-.853z"/>"#,
        "layers": #"<path d="M12.83 2.18a2 2 0 0 0-1.66 0L2.6 6.08a1 1 0 0 0 0 1.83l8.58 3.91a2 2 0 0 0 1.66 0l8.58-3.9a1 1 0 0 0 0-1.83z"/><path d="M2 12a1 1 0 0 0 .58.91l8.6 3.91a2 2 0 0 0 1.65 0l8.58-3.9A1 1 0 0 0 22 12"/><path d="M2 17a1 1 0 0 0 .58.91l8.6 3.91a2 2 0 0 0 1.65 0l8.58-3.9A1 1 0 0 0 22 17"/>"#,
        "message-square-dashed": #"<path d="M12 19h.01"/><path d="M12 3h.01"/><path d="M16 19h.01"/><path d="M16 3h.01"/><path d="M2 13h.01"/><path d="M2 17v4.286a.71.71 0 0 0 1.212.502l2.202-2.202A2 2 0 0 1 6.828 19H8"/><path d="M2 5a2 2 0 0 1 2-2"/><path d="M2 9h.01"/><path d="M20 3a2 2 0 0 1 2 2"/><path d="M22 13h.01"/><path d="M22 17a2 2 0 0 1-2 2"/><path d="M22 9h.01"/><path d="M8 3h.01"/>"#,
        "undo": #"<path d="M3 7v6h6"/><path d="M21 17a9 9 0 0 0-9-9 9 9 0 0 0-6 2.3L3 13"/>"#,
        "brush": #"<path d="m11 10 3 3"/><path d="M6.5 21A3.5 3.5 0 1 0 3 17.5a2.62 2.62 0 0 1-.708 1.792A1 1 0 0 0 3 21z"/><path d="M9.969 17.031 21.378 5.624a1 1 0 0 0-3.002-3.002L6.967 14.031"/>"#,
        "mic-off": #"<path d="M12 19v3"/><path d="M15 9.34V5a3 3 0 0 0-5.68-1.33"/><path d="M16.95 16.95A7 7 0 0 1 5 12v-2"/><path d="M18.89 13.23A7 7 0 0 0 19 12v-2"/><path d="m2 2 20 20"/><path d="M9 9v3a3 3 0 0 0 5.12 2.12"/>"#,
        "arrow-up": #"<path d="m5 12 7-7 7 7"/><path d="M12 19V5"/>"#,
        "arrow-down": #"<path d="M12 5v14"/><path d="m19 12-7 7-7-7"/>"#,
        "circle-question-mark": #"<circle cx="12" cy="12" r="10"/><path d="M9.09 9a3 3 0 0 1 5.83 1c0 2-3 3-3 3"/><path d="M12 17h.01"/>"#,
        "maximize": #"<path d="M8 3H5a2 2 0 0 0-2 2v3"/><path d="M21 8V5a2 2 0 0 0-2-2h-3"/><path d="M3 16v3a2 2 0 0 0 2 2h3"/><path d="M16 21h3a2 2 0 0 0 2-2v-3"/>"#,
        "ellipsis-vertical": #"<circle cx="12" cy="12" r="1"/><circle cx="12" cy="5" r="1"/><circle cx="12" cy="19" r="1"/>"#,
        "archive-x": #"<rect width="20" height="5" x="2" y="3" rx="1"/><path d="M4 8v11a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8"/><path d="m9.5 17 5-5"/><path d="m9.5 12 5 5"/>"#,
        // LUCIDE-END
    ]

    @MainActor private static var cache: [String: Path] = [:]

    /// Tracé dans l'espace 24×24.
    @MainActor static func path(_ name: String) -> Path {
        if let p = cache[name] { return p }
        var p = Path()
        let src = svg[name] ?? ""
        let elRe = try! NSRegularExpression(pattern: #"<(path|rect|circle|line)\s([^>]*?)/?>"#)
        let atRe = try! NSRegularExpression(pattern: #"([a-z-]+)="([^"]*)""#)
        let ns = src as NSString
        for m in elRe.matches(in: src, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: m.range(at: 1))
            let attrsStr = ns.substring(with: m.range(at: 2)) as NSString
            var a: [String: String] = [:]
            for am in atRe.matches(in: attrsStr as String, range: NSRange(location: 0, length: attrsStr.length)) {
                a[attrsStr.substring(with: am.range(at: 1))] = attrsStr.substring(with: am.range(at: 2))
            }
            func n(_ k: String) -> CGFloat { CGFloat(Double(a[k] ?? "0") ?? 0) }
            switch tag {
            case "path": p.addPath(SVGPath.parse(a["d"] ?? ""))
            case "rect":
                let r = CGRect(x: n("x"), y: n("y"), width: n("width"), height: n("height"))
                let rx = max(n("rx"), n("ry"))
                if rx > 0 { p.addRoundedRect(in: r, cornerSize: CGSize(width: rx, height: rx)) } else { p.addRect(r) }
            case "circle":
                let r = n("r")
                p.addEllipse(in: CGRect(x: n("cx") - r, y: n("cy") - r, width: 2 * r, height: 2 * r))
            case "line":
                p.move(to: CGPoint(x: n("x1"), y: n("y1"))); p.addLine(to: CGPoint(x: n("x2"), y: n("y2")))
            default: break
            }
        }
        cache[name] = p
        return p
    }
}

/// Mini-analyseur de l'attribut SVG `d` (M L H V C S Q T A Z, absolus et relatifs).
enum SVGPath {
    static func parse(_ d: String) -> Path {
        var p = Path()
        let chars = Array(d.utf8)
        var i = 0
        var cmd: UInt8 = 0
        var cur = CGPoint.zero, start = CGPoint.zero, lastCtrl: CGPoint? = nil

        func skipSep() { while i < chars.count, chars[i] == 32 || chars[i] == 44 || chars[i] == 10 || chars[i] == 9 { i += 1 } }
        func isCmd(_ c: UInt8) -> Bool { (c >= 65 && c <= 90 || c >= 97 && c <= 122) && c != 101 && c != 69 }
        func num() -> CGFloat {
            skipSep()
            let s = i
            if i < chars.count, chars[i] == 45 || chars[i] == 43 { i += 1 }
            var dot = false
            while i < chars.count {
                let c = chars[i]
                if c >= 48 && c <= 57 { i += 1 } else if c == 46 && !dot { dot = true; i += 1 } else if (c == 101 || c == 69) { i += 1; if i < chars.count, chars[i] == 45 || chars[i] == 43 { i += 1 } } else { break }
            }
            return CGFloat(Double(String(decoding: chars[s..<i], as: UTF8.self)) ?? 0)
        }
        func flag() -> Bool { skipSep(); let c = chars[i]; i += 1; return c == 49 }
        func hasNum() -> Bool { skipSep(); return i < chars.count && !isCmd(chars[i]) }

        while i < chars.count {
            skipSep()
            guard i < chars.count else { break }
            if isCmd(chars[i]) { cmd = chars[i]; i += 1 }
            let rel = cmd >= 97
            let c = rel ? cmd - 32 : cmd
            let o = rel ? cur : .zero
            switch c {
            case 77: // M
                let pt = CGPoint(x: o.x + num(), y: o.y + num())
                p.move(to: pt); cur = pt; start = pt; lastCtrl = nil
                cmd = rel ? 108 : 76
            case 76:
                let pt = CGPoint(x: o.x + num(), y: o.y + num()); p.addLine(to: pt); cur = pt; lastCtrl = nil
            case 72:
                let x = (rel ? cur.x : 0) + num(); cur = CGPoint(x: x, y: cur.y); p.addLine(to: cur); lastCtrl = nil
            case 86:
                let y = (rel ? cur.y : 0) + num(); cur = CGPoint(x: cur.x, y: y); p.addLine(to: cur); lastCtrl = nil
            case 67:
                let c1 = CGPoint(x: o.x + num(), y: o.y + num()), c2 = CGPoint(x: o.x + num(), y: o.y + num())
                let pt = CGPoint(x: o.x + num(), y: o.y + num())
                p.addCurve(to: pt, control1: c1, control2: c2); cur = pt; lastCtrl = c2
            case 83:
                let c1 = lastCtrl.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let c2 = CGPoint(x: o.x + num(), y: o.y + num()), pt = CGPoint(x: o.x + num(), y: o.y + num())
                p.addCurve(to: pt, control1: c1, control2: c2); cur = pt; lastCtrl = c2
            case 81:
                let c1 = CGPoint(x: o.x + num(), y: o.y + num()), pt = CGPoint(x: o.x + num(), y: o.y + num())
                p.addQuadCurve(to: pt, control: c1); cur = pt; lastCtrl = c1
            case 84:
                let c1 = lastCtrl.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let pt = CGPoint(x: o.x + num(), y: o.y + num())
                p.addQuadCurve(to: pt, control: c1); cur = pt; lastCtrl = c1
            case 65:
                let rx = num(), ry = num(), rot = num(), large = flag(), sweep = flag()
                let pt = CGPoint(x: o.x + num(), y: o.y + num())
                arc(&p, from: cur, to: pt, rx: rx, ry: ry, phiDeg: rot, large: large, sweep: sweep)
                cur = pt; lastCtrl = nil
            case 90:
                p.closeSubpath(); cur = start; lastCtrl = nil
            default:
                i += 1
            }
            if c != 90 && c != 77, !hasNum() { continue }
        }
        return p
    }

    /// Arc elliptique SVG converti en courbes de Bézier cubiques.
    static func arc(_ p: inout Path, from p0: CGPoint, to p1: CGPoint, rx rxIn: CGFloat, ry ryIn: CGFloat, phiDeg: CGFloat, large: Bool, sweep: Bool) {
        var rx = abs(rxIn), ry = abs(ryIn)
        if rx == 0 || ry == 0 || p0 == p1 { p.addLine(to: p1); return }
        let phi = phiDeg * .pi / 180, cphi = cos(phi), sphi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cphi * dx + sphi * dy, y1 = -sphi * dx + cphi * dy
        let lam = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lam > 1 { rx *= sqrt(lam); ry *= sqrt(lam) }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var co = sqrt(max(0, num / den))
        if large == sweep { co = -co }
        let cxp = co * rx * y1 / ry, cyp = -co * ry * x1 / rx
        let cx = cphi * cxp - sphi * cyp + (p0.x + p1.x) / 2
        let cy = sphi * cxp + cphi * cyp + (p0.y + p1.y) / 2
        func ang(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let a = atan2(ux * vy - uy * vx, ux * vx + uy * vy)
            return a
        }
        let t1 = ang(1, 0, (x1 - cxp) / rx, (y1 - cyp) / ry)
        var dt = ang((x1 - cxp) / rx, (y1 - cyp) / ry, (-x1 - cxp) / rx, (-y1 - cyp) / ry)
        if !sweep && dt > 0 { dt -= 2 * .pi } else if sweep && dt < 0 { dt += 2 * .pi }
        let segs = Int(ceil(abs(dt) / (.pi / 2)))
        let delta = dt / CGFloat(segs)
        let k = 4.0 / 3.0 * tan(delta / 4)
        var t = t1
        func pt(_ a: CGFloat) -> CGPoint {
            CGPoint(x: cx + rx * cos(a) * cphi - ry * sin(a) * sphi, y: cy + rx * cos(a) * sphi + ry * sin(a) * cphi)
        }
        func dpt(_ a: CGFloat) -> CGPoint {
            CGPoint(x: -rx * sin(a) * cphi - ry * cos(a) * sphi, y: -rx * sin(a) * sphi + ry * cos(a) * cphi)
        }
        for _ in 0..<segs {
            let a0 = t, a1 = t + delta
            let s = pt(a0), e = pt(a1), d0 = dpt(a0), d1 = dpt(a1)
            p.addCurve(to: e, control1: CGPoint(x: s.x + k * d0.x, y: s.y + k * d0.y), control2: CGPoint(x: e.x - k * d1.x, y: e.y - k * d1.y))
            t = a1
        }
    }
}

struct LucideShape: Shape {
    let name: String
    nonisolated func path(in rect: CGRect) -> Path {
        let base = MainActor.assumeIsolated { Lucide.path(name) }
        let s = min(rect.width, rect.height) / 24
        return base.applying(CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: rect.minX, ty: rect.minY))
    }
}

/// Icône Lucide au trait (couleur = `foregroundStyle`).
struct LucideIcon: View {
    let name: String
    var size: CGFloat = 16
    var body: some View {
        LucideShape(name: name)
            .stroke(style: StrokeStyle(lineWidth: 2 * size / 24, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
    }
}

/// Section de réglages : titre semi-gras, puis lignes séparées par des filets fins, sans carte.
extension EnvironmentValues {
    /// Sections à plat pleine largeur (filets bord à bord) : volet de détail des fournisseurs.
    @Entry var sSectionFlush: Bool = false
    /// Texte cherché dans la barre latérale : les titres de ligne qui le contiennent sont surlignés.
    @Entry var sSearchQuery: String = ""
    /// Vrai dans le contrôle de droite d'une ligne : un choix court (2 à 4 options) y devient segmenté.
    @Entry var sInRow: Bool = false
    /// Page regroupée sous une autre qui montre déjà la barre « Applying settings for » : pas de doublon.
    @Entry var sScopeBarHidden: Bool = false
}

/// Noms des composants de la fenêtre Réglages (voir `SSection`, `SRow`, `SSegmented`, `SBadge`).
typealias SettingsSection = SSection
typealias SettingsRow = SRow

/// Ancre de défilement d'une ligne (recherche : clic sur un réglage trouvé).
enum SettingsAnchor {
    static func id(_ title: String) -> String { "srow:" + title.lowercased() }
}

/// Texte dont les occurrences de `query` sont surlignées.
struct SHighlightedText: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    let query: String
    var body: some View {
        Text(attributed)
    }
    private var attributed: AttributedString {
        var a = AttributedString(text)
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return a }
        var from = text.startIndex
        while let r = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
            if let lo = AttributedString.Index(r.lowerBound, within: a), let hi = AttributedString.Index(r.upperBound, within: a) {
                a[lo..<hi].backgroundColor = SettingsColors.highlight(scheme)
            }
            from = r.upperBound
        }
        return a
    }
}

/// Petit badge après un titre de ligne (« On this Mac », « Beta »...) : `FPill` neutre.
struct SBadge: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { FPill(text) }
}

/// Contrôle segmenté natif (2 ou 3 options courtes).
struct SSegmented: View {
    @Binding var value: String
    let options: [(String, String)]
    var label: String = ""
    var body: some View {
        Picker(label, selection: $value) {
            ForEach(options, id: \.0) { o in Text(o.1).tag(o.0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(label)
    }
}

/// Groupe de réglages façon Réglages système : titre de groupe (`FSectionHeader`, casse normale,
/// secondaire), puis lignes dans un groupe arrondi (`FMetrics.cornerRadius`), séparées par des filets
/// alignés sur le texte. À plat (`sSectionFlush`) : sans groupe, filets bord à bord.
struct SSection<Content: View, Accessory: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sSectionFlush) private var flush
    let title: String
    var subtitle: String = ""
    var gap: CGFloat = FMetrics.gap
    var icon: AnyView? = nil
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    init(_ title: String, subtitle: String = "", gap: CGFloat = FMetrics.gap, icon: AnyView? = nil, @ViewBuilder accessory: @escaping () -> Accessory, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.gap = gap
        self.icon = icon
        self.accessory = accessory
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Title row, then the subtitle on its own full-width row: a wrapped subtitle inside the
            // title HStack (next to a Spacer) was measured one line short and slid under the rows.
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 6) {
                    if let icon { icon.frame(width: 14, height: 14).foregroundStyle(.secondary) }
                    Text(title).font(FSectionHeader.titleFont).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    accessory()
                }
                .frame(minHeight: 22)
                if !subtitle.isEmpty {
                    Text(subtitle).font(FSectionHeader.footerFont).foregroundStyle(.tertiary)
                        .lineLimit(nil)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, FMetrics.hPadding)
            .padding(.bottom, FMetrics.headerSpacing)
            VStack(spacing: 0) {
                Group(subviews: content()) { subs in
                    ForEach(Array(subs.enumerated()), id: \.offset) { i, sub in
                        sub
                        if i < subs.count - 1 {
                            // Filet fin entre deux lignes, aligné sur la colonne de texte ; bord à bord à plat.
                            Rectangle().fill(SettingsColors.rowDivider(scheme)).frame(height: flush ? 1 : 0.5)
                                .padding(.horizontal, flush ? 0 : FMetrics.hPadding)
                        }
                    }
                }
            }
            .modifier(SCardChrome(flush: flush))
        }
        .padding(.bottom, gap)
    }
}

/// Groupe arrondi des lignes d'une section (`fGroupBackground`), absent à plat.
struct SCardChrome: ViewModifier {
    let flush: Bool
    func body(content: Content) -> some View {
        if flush { content } else { content.fGroupBackground() }
    }
}

extension SSection where Accessory == EmptyView {
    init(_ title: String, subtitle: String = "", gap: CGFloat = FMetrics.gap, @ViewBuilder content: @escaping () -> Content) {
        self.init(title, subtitle: subtitle, gap: gap, accessory: { EmptyView() }, content: content)
    }
}

/// Bouton icône T3 (`variant=ghost`, carré, bordure transparente).
struct SIconButton: View {
    @Environment(\.colorScheme) private var scheme
    let icon: String
    var size: CGFloat = 24
    var iconSize: CGFloat = 14
    var label: String = ""
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            SIcon.view(icon, size: iconSize).foregroundStyle(SettingsColors.muted(scheme))
                .frame(width: size, height: size).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Polices SF à graisse continue : le rendu Chrome de T3 (antialiased, sans épaississement)
/// paraît plus léger que AppKit à graisse égale ; on compense d'un cran fractionnaire.
enum SFont {
    static let lighten: CGFloat = 0.1
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let w: CGFloat
        switch weight {
        case .medium: w = 0.23
        case .semibold: w = 0.4
        case .bold: w = 0.4
        case .light: w = -0.4
        default: w = 0
        }
        let target = w == 0 ? 0 : w - lighten
        let d = NSFont.systemFont(ofSize: size).fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: target]])
        return Font(NSFont(descriptor: d, size: size) ?? NSFont.systemFont(ofSize: size))
    }
}

/// Texte T3 avec interligne CSS exact (`line-height` en points).
struct SText: View {
    let text: String
    var size: CGFloat
    var weight: Font.Weight = .regular
    var lineHeight: CGFloat
    var body: some View {
        let natural = NSLayoutManager().defaultLineHeight(for: NSFont.systemFont(ofSize: size))
        let extra = max(0, lineHeight - natural)
        Text(text).font(SFont.ui(size, weight))
            .lineSpacing(extra)
            .padding(.top, floor(extra / 2))
            .padding(.bottom, extra - floor(extra / 2))
    }
}

/// Ligne : titre (badge optionnel) + description à gauche, contrôle aligné à droite.
struct SRow<Trailing: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sSearchQuery) private var query
    let title: String
    var detail: String = ""
    var titleExtra: AnyView? = nil
    var titleIconName: String? = nil
    var badgeText: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    init(_ title: String, _ detail: String = "", @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.detail = detail
        self.trailing = trailing
    }

    /// Élément placé juste après le titre (version, bouton info...), comme `gap-1.5` dans T3.
    func titleExtra<V: View>(@ViewBuilder _ v: () -> V) -> SRow {
        var c = self
        c.titleExtra = AnyView(v())
        return c
    }

    /// Icône avant le titre (état vide d'Archive, etc.).
    func titleIcon(_ name: String) -> SRow {
        var c = self
        c.titleIconName = name
        return c
    }

    /// Petit badge gris après le titre (« On this Mac »...).
    func badge(_ text: String?) -> SRow {
        var c = self
        c.badgeText = text
        return c
    }

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    if let titleIconName { LucideIcon(name: titleIconName, size: 14).foregroundStyle(SettingsColors.muted(scheme)) }
                    SRowTitle(text: title, query: query)
                    if let badgeText { SBadge(badgeText) }
                    if let titleExtra { titleExtra }
                }
                .frame(minHeight: 20)
                if !detail.isEmpty {
                    SText(text: detail, size: 13.5, lineHeight: 19).foregroundStyle(SettingsColors.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 640, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing().environment(\.sInRow, true)
        }
        .padding(.horizontal, FMetrics.hPadding)
        .padding(.vertical, FMetrics.rowVPadding)
        .frame(minHeight: FMetrics.rowMinHeight)
        .background(alignment: .top) { Color.clear.frame(height: 1).id(SettingsAnchor.id(title)) }
    }
}

/// Titre de ligne (14 pt, normal), surligné quand il contient la recherche.
struct SRowTitle: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var query: String = ""
    var body: some View {
        Group {
            if query.isEmpty || text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) == nil {
                SText(text: text, size: 14, weight: .regular, lineHeight: 20)
            } else {
                SHighlightedText(text: text, query: query).font(SFont.ui(14)).frame(minHeight: 20)
            }
        }
        .foregroundStyle(SettingsColors.strong(scheme))
    }
}

extension SRow where Trailing == EmptyView {
    init(_ title: String, _ detail: String = "") {
        self.init(title, detail, trailing: { EmptyView() })
    }
}

/// Ligne dont le contenu passe sous le texte (liste, champ pleine largeur). `collapsible` : le titre
/// devient un bouton qui déplie le contenu (remplace `SDetailsRow` et `SDisclosureRow`).
/// `insetContent` : marges de ligne autour du contenu (faux quand il est fait de lignes complètes).
struct SStackRow<Accessory: View, Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sSearchQuery) private var query
    let title: String
    var detail: String = ""
    var collapsible = false
    var insetContent = true
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content
    var body: some View {
        if collapsible {
            SCollapsibleRow(title: title, detail: detail, query: query, insetContent: insetContent, accessory: accessory, content: content)
        } else {
            stacked
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 24) {
                VStack(alignment: .leading, spacing: 2) {
                    SRowTitle(text: title, query: query)
                    if !detail.isEmpty {
                        SText(text: detail, size: 13.5, lineHeight: 19).foregroundStyle(SettingsColors.muted(scheme)).frame(maxWidth: 640, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                accessory().environment(\.sInRow, true)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, FMetrics.hPadding)
        .padding(.vertical, FMetrics.rowVPadding + 2)
        .frame(minHeight: FMetrics.rowMinHeight)
        .background(alignment: .top) { Color.clear.frame(height: 1).id(SettingsAnchor.id(title)) }
    }
}

extension SStackRow where Accessory == EmptyView {
    init(_ title: String, _ detail: String = "", @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, detail: detail, accessory: { EmptyView() }, content: content)
    }
}

/// Corps d'une `SStackRow` repliable : titre, valeur atténuée, accessoire, chevron natif à droite.
private struct SCollapsibleRow<Accessory: View, Content: View>: View {
    let title: String
    let detail: String
    let query: String
    let insetContent: Bool
    let accessory: () -> Accessory
    let content: () -> Content
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    SRowTitle(text: title, query: query)
                    if !detail.isEmpty {
                        Text(detail).font(SFont.ui(13)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.horizontal, FMetrics.hPadding)
                .frame(minHeight: FMetrics.rowMinHeight + 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(detail.isEmpty ? title : "\(title), \(detail)")
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .overlay(alignment: .trailing) {
                accessory().environment(\.sInRow, true).padding(.trailing, FMetrics.hPadding + 20)
            }
            if open {
                VStack(alignment: .leading, spacing: insetContent ? 8 : 0) { content() }
                    .padding(.horizontal, insetContent ? FMetrics.hPadding : 0)
                    .padding(.bottom, insetContent ? 12 : 4)
                    .transition(.opacity)
            }
        }
        .background(alignment: .top) { Color.clear.frame(height: 1).id(SettingsAnchor.id(title)) }
    }
}

struct SBlock<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
    }
}

/// Interrupteur natif (`Toggle` `.switch`, petite taille des Réglages système), teinte = accent du thème.
struct SSwitch: View {
    @Binding var isOn: Bool
    var label: String = ""
    var body: some View {
        Toggle(label, isOn: $isOn)
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .tint(SettingsColors.switchOn)
            .accessibilityLabel(label)
    }
}

struct SDropdownLabel: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var width: CGFloat = 200
    var icon: String? = nil
    var dots: [Color] = []
    var body: some View {
        HStack(spacing: 0) {
            if let icon { SIcon.view(icon, size: 16).foregroundStyle(SettingsColors.strong(scheme).opacity(0.8)).padding(.trailing, 6) }
            if !dots.isEmpty {
                HStack(spacing: 2) { ForEach(Array(dots.enumerated()), id: \.offset) { _, c in Circle().fill(c).frame(width: 6, height: 6) } }
                    .padding(.trailing, 6)
            }
            Text(text).font(SFont.ui(14)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
            Spacer(minLength: 4)
            LucideIcon(name: "chevron-down", size: 14).foregroundStyle(SettingsColors.strong(scheme).opacity(0.6))
        }
        .padding(.horizontal, 12)
        .frame(width: width, height: 28)
        .sField()
        .contentShape(Rectangle())
    }
}

/// Bouton de sélection compact T3 (icône + valeur, sans chevron, largeur au contenu).
struct SCompactLabel<Icon: View>: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    @ViewBuilder var icon: () -> Icon
    var body: some View {
        HStack(spacing: 6) {
            icon()
            Text(text).font(SFont.ui(14)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .sField()
        .contentShape(Rectangle())
    }
}

/// Champ d'heure T3 (`input type=time`, 126 px) : "06:00 PM" + icône horloge.
struct STimeField: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var minutes: Int
    @State private var open = false
    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 0) {
                Text(String(format: "%02d:%02d %@", (minutes / 60 + 11) % 12 + 1, minutes % 60, minutes >= 720 ? "PM" : "AM"))
                    .font(SFont.ui(14)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer(minLength: 4)
                LucideIcon(name: "clock", size: 14).foregroundStyle(SettingsColors.strong(scheme))
            }
            .padding(.horizontal, 11)
            .frame(width: 126, height: 28)
            .sField()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open) {
            DatePicker("", selection: Binding(
                get: { Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date() },
                set: { d in let c = Calendar.current.dateComponents([.hour, .minute], from: d); minutes = (c.hour ?? 9) * 60 + (c.minute ?? 0) }
            ), displayedComponents: .hourAndMinute)
            .labelsHidden().datePickerStyle(.field).padding(10)
        }
        .accessibilityLabel("Time")
    }
}

/// Sélecteur natif (`Picker` menu) sur une liste (valeur, libellé). Choix court dans une ligne
/// (2 ou 3 libellés brefs) : segmenté natif. Options à deux lignes, icône ou pastilles de couleur :
/// menu natif dont les entrées gardent leur sous-titre.
struct SPicker: View {
    @Binding var value: String
    let options: [(String, String)]
    /// Gardé pour les appels existants : le menu natif prend la largeur de son contenu.
    var width: CGFloat = 200
    var label: String = ""
    var icon: String? = nil
    var dots: [Color] = []
    /// Ligne d'aide sous le libellé d'un choix (menus T3 à deux lignes : « Supervised / Ask before… »).
    var details: [String: String] = [:]
    /// nil : segmenté automatiquement dans une ligne quand le choix est court ; false : toujours un menu.
    var segmented: Bool? = nil
    @Environment(\.sInRow) private var inRow

    /// Choix court (2 ou 3 libellés brefs, valeur connue) : contrôle segmenté, comme les Réglages système.
    private var useSegments: Bool {
        if let segmented { return segmented }
        guard inRow, details.isEmpty, icon == nil, dots.isEmpty, (2...3).contains(options.count),
              options.contains(where: { $0.0 == value }) else { return false }
        let lengths = options.map(\.1.count)
        return lengths.allSatisfy { $0 <= 12 } && lengths.reduce(0, +) <= 28
    }

    /// Une valeur hors liste (ancienne préférence) reste affichée telle quelle au lieu d'un menu vide.
    private var shownOptions: [(String, String)] {
        options.contains(where: { $0.0 == value }) ? options : [(value, value)] + options
    }

    var body: some View {
        if useSegments {
            SSegmented(value: $value, options: options, label: label)
        } else if details.isEmpty, icon == nil, dots.isEmpty {
            Picker(label, selection: $value) {
                ForEach(shownOptions, id: \.0) { o in Text(o.1).tag(o.0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel(label)
        } else {
            richMenu
        }
    }

    /// Menu natif pour les choix décrits (sous-titre par entrée) ou marqués d'une icône.
    private var richMenu: some View {
        Menu {
            ForEach(options, id: \.0) { o in
                Button {
                    value = o.0
                } label: {
                    if let d = details[o.0] {
                        if o.0 == value { Label { Text(o.1); Text(d) } icon: { Image(systemName: "checkmark") } } else { Text(o.1); Text(d) }
                    } else if o.0 == value { Label(o.1, systemImage: "checkmark") } else { Text(o.1) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let icon { SIcon.view(icon, size: 14) }
                if !dots.isEmpty {
                    HStack(spacing: 2) { ForEach(Array(dots.enumerated()), id: \.offset) { _, c in Circle().fill(c).frame(width: 6, height: 6) } }
                }
                Text(options.first(where: { $0.0 == value })?.1 ?? value).lineLimit(1)
            }
        }
        .menuStyle(.button)
        .fixedSize()
        .accessibilityLabel(label)
    }
}

/// Variante entière (taille de police, jours...).
struct SIntPicker: View {
    @Binding var value: Int
    let options: [(Int, String)]
    var width: CGFloat = 120
    var label: String = ""
    var body: some View {
        SPicker(
            value: Binding(get: { String(value) }, set: { value = Int($0) ?? value }),
            options: options.map { (String($0.0), $0.1) },
            width: width,
            label: label
        )
    }
}

/// Correspondance SF Symbols -> Lucide pour les boutons hérités.
enum SIcon {
    static let map: [String: String] = [
        "plus": "plus", "arrow.clockwise": "refresh-cw", "folder": "folder-open", "doc.text": "file-braces",
        "paintbrush": "paintbrush", "doc.on.doc": "copy", "arrow.uturn.backward": "rotate-ccw", "play.fill": "play",
        "qrcode": "qr-code", "iphone": "apple", "candybarphone": "smartphone", "map": "map", "list.bullet": "list",
        "record.circle": "circle-dot", "puzzlepiece.extension": "plug", "trash": "trash-2", "pencil": "pencil",
        "square.and.arrow.up": "upload", "link": "link", "checkmark": "check", "xmark": "x",
    ]
    @ViewBuilder static func view(_ name: String, size: CGFloat) -> some View {
        // "asset:<Nom>" : glyphe vectoriel monochrome du catalogue (rendu template, couleur du texte).
        if name.hasPrefix("asset:") {
            Image(String(name.dropFirst(6))).renderingMode(.template).resizable().scaledToFit()
                .frame(width: size * 0.9, height: size * 0.9).frame(width: size, height: size)
        } else if Lucide.svg[name] != nil { LucideIcon(name: name, size: size) }
        else if let l = map[name] { LucideIcon(name: l, size: size) }
        else { Image(systemName: name).font(.system(size: size * 0.8)).frame(width: size, height: size) }
    }
}

/// Fond des champs, menus et pastilles : remplissage gris arrondi, sans cadre ; plus marqué au survol.
struct SFieldChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var radius: CGFloat = 8
    var strong = false
    @State private var hover = false
    func body(content: Content) -> some View {
        let fill = strong ? (hover ? SettingsColors.fillStrongHover(scheme) : SettingsColors.fillStrong(scheme))
            : (hover ? SettingsColors.fillHover(scheme) : SettingsColors.fill(scheme))
        content
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.1), value: hover)
    }
}

extension View {
    func sField(radius: CGFloat = 8) -> some View { modifier(SFieldChrome(radius: radius)) }
    /// Fond des boutons (Edit, Open...) : gris plus soutenu que les champs.
    func sButtonFill(radius: CGFloat = 7) -> some View { modifier(SFieldChrome(radius: radius, strong: true)) }
}

/// Bouton natif : `.bordered`, ou `.borderedProminent` teinté de l'accent du thème. `height` choisit la
/// taille de contrôle (24 et moins : petite, 32 et plus : grande). `destructive` : rôle et texte rouges.
struct SButton: View {
    let title: String
    var systemImage: String? = nil
    var prominent = false
    var destructive = false
    var height: CGFloat = 28
    var trailingIcon: String? = nil
    let action: () -> Void

    init(_ title: String, systemImage: String? = nil, prominent: Bool = false, destructive: Bool = false, height: CGFloat = 28, trailingIcon: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.prominent = prominent
        self.destructive = destructive
        self.height = height
        self.trailingIcon = trailingIcon
        self.action = action
    }

    private var size: ControlSize { height <= 24 ? .small : height >= 32 ? .large : .regular }
    private var iconSize: CGFloat { height <= 24 ? 12 : 14 }

    var body: some View {
        Button(role: destructive ? .destructive : nil, action: action) {
            if destructive && !prominent { label.foregroundStyle(.red) } else { label }
        }
        .modifier(SNativeButtonStyle(prominent: prominent))
        .controlSize(size)
        .tint(prominent ? (destructive ? Color.red : SettingsColors.switchOn) : nil)
        .fixedSize()
    }

    private var label: some View {
        HStack(spacing: 5) {
            if let systemImage { SIcon.view(systemImage, size: iconSize) }
            if !title.isEmpty { Text(title) }
            if let trailingIcon { SIcon.view(trailingIcon, size: iconSize - 2).opacity(0.7) }
        }
    }
}

/// `.borderedProminent` ou `.bordered`.
struct SNativeButtonStyle: ViewModifier {
    let prominent: Bool
    func body(content: Content) -> some View {
        if prominent { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
    }
}

/// Ancien habillage des boutons T3 ; gardé pour les appels hors de ce fichier (style natif désormais).
struct SButtonChrome: ViewModifier {
    var prominent: Bool
    func body(content: Content) -> some View {
        content.modifier(SNativeButtonStyle(prominent: prominent))
    }
}

/// Bouton discret natif (`.borderless`, petit, texte secondaire).
struct SGhostButton: View {
    let title: String
    var icon: String? = nil
    let action: () -> Void
    init(_ title: String, icon: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { SIcon.view(icon, size: 12) }
                Text(title)
            }
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .fixedSize()
    }
}

/// Petit bouton des en-têtes de section : `SButton` en petite taille (même habillage natif).
struct SSmallButton: View {
    let title: String
    var icon: String? = nil
    var prominent = false
    var destructive = false
    var trailingIcon: String? = nil
    let action: () -> Void
    init(_ title: String, icon: String? = nil, prominent: Bool = false, destructive: Bool = false, trailingIcon: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.prominent = prominent
        self.destructive = destructive
        self.trailingIcon = trailingIcon
        self.action = action
    }
    var body: some View {
        SButton(title, systemImage: icon, prominent: prominent, destructive: destructive, height: 24, trailingIcon: trailingIcon, action: action)
    }
}

/// Ancien habillage des petits boutons ; gardé pour les appels hors de ce fichier.
struct SSmallChrome: ViewModifier {
    let prominent: Bool
    func body(content: Content) -> some View {
        content.modifier(SNativeButtonStyle(prominent: prominent)).controlSize(.small)
    }
}

struct STextField: View {
    @Environment(\.colorScheme) private var scheme
    let placeholder: String
    @Binding var text: String
    var width: CGFloat? = 260
    var mono = false
    var height: CGFloat = 28
    var onCommit: () -> Void = {}

    var body: some View {
        TextField("", text: $text, prompt: Text(placeholder).foregroundColor(SettingsColors.muted(scheme).opacity(0.72)))
            .textFieldStyle(.plain)
            .font(mono ? .system(size: 13, design: .monospaced) : SFont.ui(14))
            .foregroundStyle(SettingsColors.strong(scheme))
            .padding(.horizontal, 11)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .sField()
            .onSubmit(onCommit)
    }
}

/// Champ texte qui ne persiste qu'à la validation (Entrée ou perte de focus).
struct SCommitField: View {
    let placeholder: String
    let value: String
    var width: CGFloat? = 260
    var mono = false
    /// Élément édité (ex. id du fournisseur). Quand il change, la saisie en cours est
    /// enregistrée sur l'ancien élément et le champ reprend la valeur du nouveau.
    var identity: String = ""
    /// Saves on its own a moment after the last keystroke (names, labels), not only on Return or blur.
    var autosave = false
    let commit: (String) -> Void
    @State private var draft = ""
    @State private var pendingSave: Task<Void, Never>?
    @State private var baseline = ""
    /// Fermeture capturée au début de l'édition : la saisie va à l'élément édité,
    /// même si la sélection a changé avant la perte du focus.
    @State private var committer: ((String) -> Void)?
    @FocusState private var focused: Bool

    var body: some View {
        STextField(placeholder: placeholder, text: $draft, width: width, mono: mono) { flush() }
            .accessibilityLabel(placeholder)
            .focused($focused)
            .onAppear { draft = value; baseline = value }
            .onChange(of: value) { _, v in if !focused { draft = v; baseline = v } }
            .onChange(of: focused) { _, f in
                if f { committer = commit; baseline = value } else { flush() }
            }
            .onChange(of: draft) { _, _ in
                guard autosave, focused else { return }
                pendingSave?.cancel()
                pendingSave = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    flush()
                }
            }
            .onChange(of: identity) { _, _ in
                flush()
                draft = value
                baseline = value
                committer = focused ? commit : nil
            }
    }

    private func flush() {
        pendingSave?.cancel()
        guard draft != baseline else { return }
        (committer ?? commit)(draft)
        baseline = draft
    }
}

struct SStepper: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var value: Int
    var range: ClosedRange<Int>
    var step = 1
    var label = ""
    /// Unité affichée après le champ (T3 : "seconds") ; nomme aussi le champ "<label> in <unit>".
    var unit = ""
    /// Boutons nommés « Decrease » / « Increase » seuls (T3 NumberField des options de snooze).
    var bareButtonLabels = false

    var body: some View {
        HStack(spacing: 8) {
        HStack(spacing: 0) {
            Button { value = max(range.lowerBound, value - step) } label: {
                LucideIcon(name: "minus", size: 16).frame(width: 34, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(bareButtonLabels ? "Decrease" : "Decrease \(label)")
            TextField("", value: $value, format: .number)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.center)
                .font(SFont.ui(14))
                .frame(width: 56)
                .onChange(of: value) { _, v in value = min(range.upperBound, max(range.lowerBound, v)) }
                .accessibilityLabel(unit.isEmpty ? label : "\(label.prefix(1).uppercased())\(label.dropFirst()) in \(unit)")
            Button { value = min(range.upperBound, value + step) } label: {
                LucideIcon(name: "plus", size: 16).frame(width: 34, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(bareButtonLabels ? "Increase" : "Increase \(label)")
        }
        .foregroundStyle(SettingsColors.strong(scheme))
        .frame(height: 28)
        .sField()
            if !unit.isEmpty { Text(unit).font(SFont.ui(14)).foregroundStyle(SettingsColors.muted(scheme)) }
        }
    }
}

/// Bouton discret qui demande confirmation (Update all, Reset...) : `SConfirmButton` style `.ghost`.
struct SConfirmGhost: View {
    var title: String
    var icon: String? = nil
    let confirmTitle: String
    let message: String
    var confirmLabel = "Continue"
    /// Libellé AX du bouton icône (par défaut le titre de la confirmation).
    var axLabel: String? = nil
    let action: () -> Void
    var body: some View {
        SConfirmButton(title: title, systemImage: icon, confirmTitle: confirmTitle, message: message,
                       confirmLabel: confirmLabel, style: .ghost, axLabel: axLabel, action: action)
    }
}

/// Petit bouton rouge avec confirmation : `SConfirmButton` style `.small`, destructif.
struct SConfirmSmall: View {
    let title: String
    let confirmTitle: String
    let message: String
    var confirmLabel = "Continue"
    let action: () -> Void
    var body: some View {
        SConfirmButton(title: title, destructive: true, confirmTitle: confirmTitle, message: message,
                       confirmLabel: confirmLabel, style: .small, action: action)
    }
}

/// Volet défilant interne (détail d'un fournisseur) avec pouce arrondi blanc 36 %, comme T3.
struct SPaneScroll<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder var content: () -> Content
    /// Read only by `SPaneScrollThumb`, so scrolling redraws the thumb and not the pane's rows.
    @State private var metrics = SettingsScrollMetrics()
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) { content() }
                .environment(\.sSectionFlush, true)
                .padding(.top, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .onScrollGeometryChange(for: [CGFloat].self) { g in [g.contentOffset.y, g.contentSize.height, g.containerSize.height] } action: { _, v in metrics.values = v }
        .overlay(alignment: .topTrailing) { SPaneScrollThumb(metrics: metrics, scheme: scheme) }
    }
}

private struct SPaneScrollThumb: View {
    let metrics: SettingsScrollMetrics
    let scheme: ColorScheme
    var body: some View {
        let m = metrics.values
        if m[1] > m[2] + 1, m[2] > 0 {
            let track = m[2] - 8
            let len = max(24, (track * m[2] / m[1]).rounded())
            let y = 4 + ((track - len) * min(1, max(0, m[0] / (m[1] - m[2])))).rounded()
            Capsule().fill(scheme == .dark ? Color.white.opacity(0.36) : Color.black.opacity(0.3))
                .frame(width: 6, height: len).padding(.top, y).padding(.trailing, 0)
                .allowsHitTesting(false)
        }
    }
}

/// Curseur T3 : piste 6 px (blanc 12 %), remplissage bleu, pouce 16 px anneau bleu 2 px et centre noir.
struct SSlider: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var label: String = ""
    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let travel = w - 16
            let f = CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
            let x = 8 + travel * min(1, max(0, f))
            ZStack(alignment: .leading) {
                Capsule().fill(scheme == .dark ? T3.hex(0x272727) : T3.hex(0xE4E4E7)).frame(height: 6)
                Capsule().fill(SettingsColors.switchOn).frame(width: x, height: 6)
                Circle().fill(scheme == .dark ? Color.black : Color.white)
                    .overlay(Circle().strokeBorder(SettingsColors.switchOn, lineWidth: 2))
                    .frame(width: 16, height: 16)
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 1)
                    .offset(x: x - 8)
            }
            .frame(height: 24)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                let t = Double(min(1, max(0, (d.location.x - 8) / travel)))
                let raw = range.lowerBound + t * (range.upperBound - range.lowerBound)
                value = min(range.upperBound, max(range.lowerBound, (raw / step).rounded() * step))
            })
        }
        .frame(height: 24)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(value))")
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: value = min(range.upperBound, value + step)
            case .decrement: value = max(range.lowerBound, value - step)
            @unknown default: break
            }
        }
    }
}

/// Expose l'état de survol (actions révélées au survol, comme `group-hover` dans T3).
struct SHover<Content: View>: View {
    @State private var hovering = false
    @ViewBuilder var content: (Bool) -> Content
    var body: some View {
        content(hovering).contentShape(Rectangle()).onHover { hovering = $0 }
    }
}

/// Ligne repliable dont le contenu est fait de lignes complètes : `SStackRow` repliable, sans marge.
struct SDetailsRow<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content
    var body: some View {
        SStackRow(title: title, collapsible: true, insetContent: false, accessory: { EmptyView() }, content: content)
    }
}

/// Ligne repliable avec une valeur atténuée (ex. « Last run 0 removed, 0 kept ») : `SStackRow` repliable.
struct SDisclosureRow<Content: View>: View {
    let title: String
    var value: String = ""
    @ViewBuilder var content: () -> Content
    var body: some View {
        SStackRow(title: title, detail: value, collapsible: true, accessory: { EmptyView() }, content: content)
    }
}

/// Bouton "Advanced" qui déplie des lignes supplémentaires.
struct SAdvanced<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    /// `FONDATION_SETTINGS_ADVANCED=1` ouvre toutes les sections Advanced (captures de preuve).
    @State private var open = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_ADVANCED"] == "1"
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 10))
                    Text("Advanced").font(.system(size: 13, weight: .medium))
                    Spacer()
                }
                .foregroundStyle(T3.textMuted(scheme))
                .padding(.horizontal, 16)
                .frame(height: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(spacing: 0) {
                    Group(subviews: content()) { subs in
                        ForEach(Array(subs.enumerated()), id: \.offset) { _, sub in
                            Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1)
                            sub
                        }
                    }
                }
            }
        }
    }
}

/// Barre de portée T3 : "Applying settings for [projet ▾] across [environnement ▾]".
struct SScopeBar: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sScopeBarHidden) private var hidden
    @Binding var projectId: String
    let projects: [Project]
    var environmentName: String
    var on = false

    private var scopeName: String {
        projectId == "none" ? "No project" : projects.first(where: { $0.id == projectId })?.name ?? "All projects"
    }

    var body: some View {
        if !hidden { bar }
    }

    private var bar: some View {
        HStack(spacing: 6) {
            Text("Applying settings for").foregroundStyle(SettingsColors.muted(scheme))
            Menu {
                Button("All projects") { projectId = "" }
                Button("No project") { projectId = "none" }
                Divider()
                ForEach(projects) { p in Button(p.name) { projectId = p.id } }
            } label: {
                SScopeChip(text: scopeName)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Project scope: \(scopeName)")
            if let project = projects.first(where: { $0.id == projectId }) {
                SCheckoutScopeChip(project: project)
            }
            Text(on ? "on" : "across").foregroundStyle(SettingsColors.muted(scheme))
            Menu {
                Button { } label: { Label(environmentName, systemImage: "checkmark") }
            } label: {
                SScopeChip(text: environmentName, icon: on ? "laptop" : nil)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Environment scope: \(environmentName)")
            Spacer()
        }
        .font(SFont.ui(14))
        .frame(height: 28)
        .padding(.horizontal, 16)
        .padding(.bottom, 32)
    }
}

/// Puce de sélection T3 (bouton cadré 28 px + chevron).
struct SScopeChip: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var icon: String? = nil
    var body: some View {
        HStack(spacing: 6) {
            if let icon { LucideIcon(name: icon, size: 16).foregroundStyle(SettingsColors.strong(scheme).opacity(0.8)) }
            Text(text).font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
            LucideIcon(name: "chevron-down", size: 14).foregroundStyle(SettingsColors.strong(scheme).opacity(0.55))
                .padding(.trailing, -2)
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .sField()
        .contentShape(Rectangle())
    }
}

/// Chip pour les listes de valeurs (dictionnaire, profils, sources).
struct SChip: View {
    let text: String
    let onRemove: () -> Void
    var body: some View {
        HStack(spacing: 5) {
            Text(text).font(.system(size: 12)).foregroundStyle(.primary).lineLimit(1)
            Button(action: onRemove) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Remove \(text)")
        }
        .frame(minHeight: 22)
        .fPillChrome(tone: .neutral)
        .fixedSize()
    }
}

/// Liste de chaînes éditable (ajout + chips) stockée en JSON.
struct SStringList: View {
    @Binding var json: String
    var placeholder: String
    var addLabel = "Add"
    /// Libellé AX du champ (T3 : « Add a word or phrase to the <label> »).
    var fieldLabel = ""

    @State private var draft = ""

    private var items: [String] { PrefJSON.decode(json, as: [String].self) ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                STextField(placeholder: placeholder, text: $draft, width: nil, height: 32) { add() }
                    .accessibilityLabel(fieldLabel.isEmpty ? placeholder : fieldLabel)
                SButton(addLabel, systemImage: "plus", height: 32) { add() }.disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if !items.isEmpty {
                FlowChips(items: items) { item in
                    json = PrefJSON.encode(items.filter { $0 != item })
                }
            }
        }
    }

    private func add() {
        let parts = draft.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var list = items
        for v in parts where !list.contains(v) { list.append(v) }
        guard list != items else { draft = ""; return }
        json = PrefJSON.encode(list)
        draft = ""
    }
}

struct FlowChips: View {
    let items: [String]
    let onRemove: (String) -> Void
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.self) { i in SChip(text: i) { onRemove(i) } }
        }
    }
}

/// Bouton qui exige une confirmation explicite avant une action sur la machine. Un seul composant pour
/// les trois habillages : `.standard` (SButton), `.small` (SButton petit), `.ghost` (SGhostButton, ou
/// bouton icône quand le titre est vide).
struct SConfirmButton: View {
    enum Style { case standard, small, ghost }

    let title: String
    var systemImage: String? = nil
    var prominent = false
    var destructive = false
    let confirmTitle: String
    let message: String
    var confirmLabel: String = "Continue"
    var style: Style = .standard
    /// Libellé AX du bouton icône seul (par défaut le titre de la confirmation).
    var axLabel: String? = nil
    let action: () -> Void
    @State private var asking = false

    @ViewBuilder private var trigger: some View {
        switch style {
        case .standard:
            SButton(title, systemImage: systemImage, prominent: prominent, destructive: destructive) { asking = true }
        case .small:
            SButton(title, systemImage: systemImage, prominent: prominent, destructive: destructive, height: 24) { asking = true }
        case .ghost:
            if title.isEmpty, let systemImage {
                SIconButton(icon: systemImage, size: 20, iconSize: 12, label: axLabel ?? confirmTitle) { asking = true }
            } else {
                SGhostButton(title, icon: systemImage) { asking = true }
            }
        }
    }

    var body: some View {
        trigger
            .confirmationDialog(confirmTitle, isPresented: $asking, titleVisibility: .visible) {
                Button(confirmLabel, role: destructive ? .destructive : nil, action: action)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(message)
            }
    }
}

struct SStatusDot: View {
    let ok: Bool
    var body: some View { Circle().fill(ok ? T3.added : T3.removed).frame(width: 7, height: 7) }
}

struct SMuted: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var mono = false
    init(_ text: String, mono: Bool = false) {
        self.text = text
        self.mono = mono
    }
    var body: some View {
        Text(text).font(mono ? .system(size: 12, design: .monospaced) : .system(size: 12.5))
            .foregroundStyle(T3.textMuted(scheme))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

/// Liste de bascules affichée dans un popover ("10 of 14 on").
struct SToggleListButton: View {
    let summaryWidth: CGFloat
    let items: [(String, String)]
    @Binding var csv: String
    var title: String = ""
    @State private var open = false

    private var enabled: Set<String> { Set(csv.split(separator: ",").map(String.init)) }

    var body: some View {
        Button { open.toggle() } label: {
            SDropdownLabel(text: "\(items.filter { enabled.contains($0.0) }.count) of \(items.count) on", width: summaryWidth)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title): \(items.filter { enabled.contains($0.0) }.count) of \(items.count) on")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items, id: \.0) { item in
                    Toggle(item.1, isOn: Binding(
                        get: { enabled.contains(item.0) },
                        set: { on in
                            var s = enabled
                            if on { s.insert(item.0) } else { s.remove(item.0) }
                            csv = items.map(\.0).filter { s.contains($0) }.joined(separator: ",")
                        }
                    ))
                    .toggleStyle(.checkbox)
                }
            }
            .padding(14)
            .frame(minWidth: 220, alignment: .leading)
        }
    }
}

/// Zone de texte multiligne T3 (textarea, bordure de champ).
struct STextArea: View {
    @Environment(\.colorScheme) private var scheme
    let placeholder: String
    @Binding var text: String
    var height: CGFloat = 96
    var label: String = ""
    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder).font(SFont.ui(14)).foregroundStyle(SettingsColors.muted(scheme).opacity(0.72))
                    .padding(.horizontal, 11).padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
            TextEditor(text: $text)
                .font(SFont.ui(14))
                .foregroundStyle(SettingsColors.strong(scheme))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6).padding(.vertical, 6)
                .accessibilityLabel(label.isEmpty ? placeholder : label)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .sField()
    }
}

/// Sélecteur de modèle "instance/model" alimenté par les providers connus.
struct SModelPicker: View {
    @Bindable var store: FondationStoreViewModel
    @Binding var value: String
    var width: CGFloat = 220
    var label: String = ""
    var body: some View {
        let options = store.providers.flatMap { p in p.models.map { ("\(p.instanceId)/\($0.id)", "\(p.label) · \($0.label)") } }
        SPicker(value: $value, options: options.isEmpty ? [("", "No models available")] : options, width: width, label: label)
    }
}

/// Champ numérique T3 (`NumberField size=sm w-20`) : borné 240...3840, validé à Entrée ou perte de focus.
struct SStepperField: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var value: Int
    var range: ClosedRange<Int> = 240...3840
    var label: String = ""
    @State private var draft = ""
    @FocusState private var focused: Bool
    var body: some View {
        TextField("", text: $draft)
            .textFieldStyle(.plain)
            .font(SFont.ui(13))
            .foregroundStyle(SettingsColors.strong(scheme))
            .multilineTextAlignment(.center)
            .frame(width: 80, height: 28)
            .sField()
            .focused($focused)
            .onAppear { draft = String(value) }
            .onChange(of: value) { _, v in if !focused { draft = String(v) } }
            .onChange(of: focused) { _, f in if !f { commit() } }
            .onSubmit(commit)
            .accessibilityLabel(label)
    }
    private func commit() {
        if let v = Int(draft.trimmingCharacters(in: .whitespaces)) { value = min(max(v, range.lowerBound), range.upperBound) }
        draft = String(value)
    }
}

/// Icône ↺ de T3 (`SettingResetButton`) à côté d'un titre de ligne, visible seulement quand la valeur
/// diffère du défaut ; un clic remet le défaut.
struct SResetIcon: View {
    @Environment(\.colorScheme) private var scheme
    let changed: Bool
    let label: String
    let action: () -> Void
    init(_ changed: Bool, label: String, action: @escaping () -> Void) {
        self.changed = changed
        self.label = label
        self.action = action
    }
    var body: some View {
        if changed {
            Button(action: action) {
                LucideIcon(name: "rotate-ccw", size: 12).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(label)
            .accessibilityLabel(label)
        }
    }
}
