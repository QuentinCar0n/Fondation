import AppKit
import Charts
import FondationKit
import SwiftUI

// Pages plein écran de T3 : /pull-requests, /issues, /usage.
// Données agrégées par fondationd (gh pour PR/issues, base locale + journaux d'agents pour l'usage).
// Rendu calqué sur le DOM de T3 (tailles mesurées à 1871x1113) : barre de recherche + boutons
// Sort / Filters / Views centrés dans une colonne de 1104 pt, menus déroulants maison.

// ── Palette T3 (valeurs calculées depuis les oklab du thème sombre) ──

enum AU {
    /// oklab(0.97 0 0) : texte principal.
    static func fg(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xF5F5F5) : T3.hex(0x0A0A0A) }
    /// oklab(0.708 0 0) : texte et icônes atténués.
    static func muted(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xA1A1A1) : T3.hex(0x737373) }
    /// Fond des boutons et champs : blanc 3,5 %.
    static func controlBg(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.0352) : Color.black.opacity(0.02) }
    /// Bordure des boutons : blanc 11 %.
    static func controlBorder(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.12) }
    /// Bordures fines (cartes, séparateurs de menu) : blanc 8 %.
    static func hairline(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08) }
    /// bg-card.
    static func card(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0x111111) : T3.hex(0xFFFFFF) }
    /// oklch(0.571 0.21 264) : bleu primaire / anneau de focus.
    static let blue = T3.hex(0x2D61E8)
    static let maxColumn: CGFloat = 1104
}

// ── Icônes lucide (tracés SVG d'origine, rendus au trait) ──

struct AUGlyph {
    let elements: [String]
    var viewBox = CGSize(width: 24, height: 24)

    static let search = AUGlyph(elements: ["m21 21-4.34-4.34", "circle 11 11 8"])
    static let sort = AUGlyph(elements: ["m3 16 4 4 4-4", "M7 20V4", "m21 8-4-4-4 4", "M17 4v16"])
    static let filter = AUGlyph(elements: ["M2 5h20", "M6 12h12", "M9 19h6"])
    static let bookmark = AUGlyph(elements: ["M17 3a2 2 0 0 1 2 2v15a1 1 0 0 1-1.496.868l-4.512-2.578a2 2 0 0 0-1.984 0l-4.512 2.578A1 1 0 0 1 5 20V5a2 2 0 0 1 2-2z"])
    static let chevronDown = AUGlyph(elements: ["m6 9 6 6 6-6"])
    static let chevronRight = AUGlyph(elements: ["m9 18 6-6-6-6"])
    static let plug = AUGlyph(elements: ["M9 2v6", "M15 2v6", "M12 17v5", "M5 8h14", "M6 11V8h12v3a6 6 0 1 1-12 0Z"])
    static let refresh = AUGlyph(elements: ["M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8", "M21 3v5h-5", "M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16", "M8 16H3v5"])
    static let x = AUGlyph(elements: ["M18 6 6 18", "m6 6 12 12"])
    static let check = AUGlyph(elements: ["M20 6 9 17l-5-5"])
    static let plus = AUGlyph(elements: ["M5 12h14", "M12 5v14"])
    static let circleDot = AUGlyph(elements: ["circle 12 12 10", "circle 12 12 1"])
    static let circleCheck = AUGlyph(elements: ["circle 12 12 10", "m9 12 2 2 4-4"])
    static let listChecks = AUGlyph(elements: ["M13 5h8", "M13 12h8", "M13 19h8", "m3 17 2 2 4-4", "m3 7 2 2 4-4"])
    static let userLock = AUGlyph(elements: ["M19 16v-2a2 2 0 0 0-4 0v2", "M9.5 15H7a4 4 0 0 0-4 4v2", "circle 10 7 4", "rect 13 16 8 5 .899"])
    static let clock = AUGlyph(elements: ["M12 6v6l4 2", "circle 12 12 10"])
    static let calendarDown = AUGlyph(elements: ["m14 18 4 4 4-4", "M16 2v4", "M18 14v8", "M21 11.354V6a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h7.343", "M3 10h18", "M8 2v4"])
    static let calendarUp = AUGlyph(elements: ["m14 18 4-4 4 4", "M16 2v4", "M18 22v-8", "M21 11.343V6a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h9", "M3 10h18", "M8 2v4"])
    static let maximize = AUGlyph(elements: ["M15 3h6v6", "m21 3-7 7", "m3 21 7-7", "M9 21H3v-6"])
    static let minimize = AUGlyph(elements: ["m14 10 7-7", "M20 10h-6V4", "m3 21 7-7", "M4 14h6v6"])
    static let prOpen = AUGlyph(elements: ["circle 5 6 3", "M5 9v12", "circle 19 18 3", "m15 9-3-3 3-3", "M12 6h5a2 2 0 0 1 2 2v7"])
    static let prClosed = AUGlyph(elements: ["circle 6 6 3", "M6 9v12", "m21 3-6 6", "m21 9-6-6", "M18 11.5V15", "circle 18 18 3"])
    static let merge = AUGlyph(elements: ["circle 18 18 3", "circle 6 6 3", "M6 21V9a9 9 0 0 0 9 9"])
    static let layers = AUGlyph(elements: [
        "M12.83 2.18a2 2 0 0 0-1.66 0L2.6 6.08a1 1 0 0 0 0 1.83l8.58 3.91a2 2 0 0 0 1.66 0l8.58-3.9a1 1 0 0 0 0-1.83z",
        "M2 12a1 1 0 0 0 .58.91l8.6 3.91a2 2 0 0 0 1.65 0l8.58-3.9A1 1 0 0 0 22 12",
        "M2 17a1 1 0 0 0 .58.91l8.6 3.91a2 2 0 0 0 1.65 0l8.58-3.9A1 1 0 0 0 22 17",
    ])
    static let user = AUGlyph(elements: ["circle 12 8 5", "M20 21a8 8 0 0 0-16 0"])
    static let userRound = AUGlyph(elements: ["M19 21v-2a4 4 0 0 0-4-4H9a4 4 0 0 0-4 4v2", "circle 12 7 4"])
    static let users = AUGlyph(elements: ["M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2", "M16 3.128a4 4 0 0 1 0 7.744", "M22 21v-2a4 4 0 0 0-3-3.87", "circle 9 7 4"])
    static let tag = AUGlyph(elements: ["M12.586 2.586A2 2 0 0 0 11.172 2H4a2 2 0 0 0-2 2v7.172a2 2 0 0 0 .586 1.414l8.704 8.704a2.426 2.426 0 0 0 3.42 0l6.58-6.58a2.426 2.426 0 0 0 0-3.42z", "circle 7.5 7.5 .5"])
    static let folderGit = AUGlyph(elements: ["M18 19a5 5 0 0 1-5-5v8", "M9 20H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69.9l.81 1.2a2 2 0 0 0 1.67.9H20a2 2 0 0 1 2 2v5", "circle 13 12 2", "circle 20 19 2"])
    static let trash = AUGlyph(elements: ["M10 11v6", "M14 11v6", "M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6", "M3 6h18", "M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"])
}

/// Mini-interpréteur de tracés SVG (M L H V C S Q T A Z, absolus et relatifs) + cercle / rectangle.
enum AUSVG {
    static func path(_ elements: [String]) -> Path {
        var p = Path()
        for e in elements {
            if e.hasPrefix("circle ") {
                let n = numbers(e.dropFirst(7))
                guard n.count >= 3 else { continue }
                p.addEllipse(in: CGRect(x: n[0] - n[2], y: n[1] - n[2], width: 2 * n[2], height: 2 * n[2]))
            } else if e.hasPrefix("rect ") {
                let n = numbers(e.dropFirst(5))
                guard n.count >= 4 else { continue }
                let r = n.count > 4 ? n[4] : 0
                p.addRoundedRect(in: CGRect(x: n[0], y: n[1], width: n[2], height: n[3]), cornerSize: CGSize(width: r, height: r))
            } else {
                appendPathData(e, to: &p)
            }
        }
        return p
    }

    private static func numbers(_ s: Substring) -> [CGFloat] {
        var sc = Scanner(Array(s.utf8))
        var out: [CGFloat] = []
        while let v = sc.number() { out.append(v) }
        return out
    }

    private struct Scanner {
        let b: [UInt8]
        var i = 0
        init(_ b: [UInt8]) { self.b = b }
        var atEnd: Bool { i >= b.count }
        mutating func skipSep() {
            while i < b.count, b[i] == 32 || b[i] == 44 || b[i] == 10 || b[i] == 9 || b[i] == 13 { i += 1 }
        }
        mutating func peekLetter() -> UInt8? {
            skipSep()
            guard i < b.count else { return nil }
            let c = b[i]
            return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) ? (c == 101 || c == 69 ? nil : c) : nil
        }
        mutating func number() -> CGFloat? {
            skipSep()
            guard i < b.count else { return nil }
            let start = i
            if b[i] == 43 || b[i] == 45 { i += 1 }
            var digits = false, dot = false
            while i < b.count {
                let c = b[i]
                if c >= 48 && c <= 57 { digits = true; i += 1 } else if c == 46 && !dot { dot = true; i += 1 } else { break }
            }
            if digits, i < b.count, b[i] == 101 || b[i] == 69 {
                var j = i + 1
                if j < b.count, b[j] == 43 || b[j] == 45 { j += 1 }
                if j < b.count, b[j] >= 48 && b[j] <= 57 {
                    i = j
                    while i < b.count, b[i] >= 48 && b[i] <= 57 { i += 1 }
                }
            }
            guard digits else { i = start; return nil }
            return CGFloat(Double(String(decoding: b[start..<i], as: UTF8.self)) ?? 0)
        }
        mutating func flag() -> Bool? {
            skipSep()
            guard i < b.count, b[i] == 48 || b[i] == 49 else { return nil }
            defer { i += 1 }
            return b[i] == 49
        }
    }

    private static func appendPathData(_ d: String, to p: inout Path) {
        var sc = Scanner(Array(d.utf8))
        var cmd: UInt8 = 0
        var cur = CGPoint.zero, start = CGPoint.zero
        var lastCubic: CGPoint?, lastQuad: CGPoint?
        while true {
            if let l = sc.peekLetter() { cmd = l; sc.i += 1 } else if sc.atEnd || cmd == 0 { break }
            let rel = cmd >= 97
            let base = rel ? cur : .zero
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: base.x + x, y: base.y + y) }
            switch cmd | 0x20 {
            case 109: // m
                guard let x = sc.number(), let y = sc.number() else { return }
                cur = pt(x, y); start = cur; p.move(to: cur)
                cmd = rel ? 108 : 76
                lastCubic = nil; lastQuad = nil
            case 108: // l
                guard let x = sc.number(), let y = sc.number() else { return }
                cur = pt(x, y); p.addLine(to: cur); lastCubic = nil; lastQuad = nil
            case 104: // h
                guard let x = sc.number() else { return }
                cur = CGPoint(x: (rel ? cur.x : 0) + x, y: cur.y); p.addLine(to: cur); lastCubic = nil; lastQuad = nil
            case 118: // v
                guard let y = sc.number() else { return }
                cur = CGPoint(x: cur.x, y: (rel ? cur.y : 0) + y); p.addLine(to: cur); lastCubic = nil; lastQuad = nil
            case 99: // c
                guard let a = sc.number(), let b = sc.number(), let c = sc.number(), let d = sc.number(),
                      let e = sc.number(), let f = sc.number() else { return }
                let c1 = pt(a, b), c2 = pt(c, d), end = pt(e, f)
                p.addCurve(to: end, control1: c1, control2: c2); cur = end; lastCubic = c2; lastQuad = nil
            case 115: // s
                guard let c = sc.number(), let d = sc.number(), let e = sc.number(), let f = sc.number() else { return }
                let c1 = lastCubic.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let c2 = pt(c, d), end = pt(e, f)
                p.addCurve(to: end, control1: c1, control2: c2); cur = end; lastCubic = c2; lastQuad = nil
            case 113: // q
                guard let a = sc.number(), let b = sc.number(), let e = sc.number(), let f = sc.number() else { return }
                let c = pt(a, b), end = pt(e, f)
                p.addQuadCurve(to: end, control: c); cur = end; lastQuad = c; lastCubic = nil
            case 116: // t
                guard let e = sc.number(), let f = sc.number() else { return }
                let c = lastQuad.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let end = pt(e, f)
                p.addQuadCurve(to: end, control: c); cur = end; lastQuad = c; lastCubic = nil
            case 97: // a
                guard let rx = sc.number(), let ry = sc.number(), let rot = sc.number(),
                      let large = sc.flag(), let sweep = sc.flag(),
                      let x = sc.number(), let y = sc.number() else { return }
                let end = pt(x, y)
                arc(&p, from: cur, to: end, rx: rx, ry: ry, rotation: rot, large: large, sweep: sweep)
                cur = end; lastCubic = nil; lastQuad = nil
            case 122: // z
                p.closeSubpath(); cur = start; lastCubic = nil; lastQuad = nil
                cmd = 0
                if sc.peekLetter() == nil { return }
            default:
                return
            }
        }
    }

    private static func arc(_ p: inout Path, from p0: CGPoint, to p1: CGPoint, rx rx0: CGFloat, ry ry0: CGFloat,
                            rotation: CGFloat, large: Bool, sweep: Bool) {
        if p0 == p1 { return }
        var rx = abs(rx0), ry = abs(ry0)
        if rx == 0 || ry == 0 { p.addLine(to: p1); return }
        let phi = rotation * .pi / 180
        let cp = cos(phi), sp = sin(phi)
        let dx2 = (p0.x - p1.x) / 2, dy2 = (p0.y - p1.y) / 2
        let x1 = cp * dx2 + sp * dy2, y1 = -sp * dx2 + cp * dy2
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 { rx *= sqrt(lambda); ry *= sqrt(lambda) }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
        let coef = (large != sweep ? 1 : -1) * sqrt(max(0, num / den))
        let cxp = coef * rx * y1 / ry, cyp = -coef * ry * x1 / rx
        let cx = cp * cxp - sp * cyp + (p0.x + p1.x) / 2
        let cy = sp * cxp + cp * cyp + (p0.y + p1.y) / 2
        func ang(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat { atan2(ux * vy - uy * vx, ux * vx + uy * vy) }
        let t1 = ang(1, 0, (x1 - cxp) / rx, (y1 - cyp) / ry)
        var dt = ang((x1 - cxp) / rx, (y1 - cyp) / ry, (-x1 - cxp) / rx, (-y1 - cyp) / ry)
        if !sweep && dt > 0 { dt -= 2 * .pi } else if sweep && dt < 0 { dt += 2 * .pi }
        let segs = max(1, Int(ceil(abs(dt) / (.pi / 2))))
        let delta = dt / CGFloat(segs)
        let k = 4 / 3 * tan(delta / 4)
        func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: cx + rx * x * cp - ry * y * sp, y: cy + rx * x * sp + ry * y * cp)
        }
        for i in 0..<segs {
            let a1 = t1 + CGFloat(i) * delta, a2 = a1 + delta
            let (c1x, s1) = (cos(a1), sin(a1)), (c2x, s2) = (cos(a2), sin(a2))
            p.addCurve(to: map(c2x, s2), control1: map(c1x - k * s1, s1 + k * c1x), control2: map(c2x + k * s2, s2 - k * c2x))
        }
    }
}

struct AUGlyphShape: Shape {
    let glyph: AUGlyph
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / glyph.viewBox.width, sy = rect.height / glyph.viewBox.height
        return AUSVG.path(glyph.elements).applying(CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: rect.minX, ty: rect.minY))
    }
}

struct AUIcon: View {
    let glyph: AUGlyph
    var size: CGFloat = 16
    var color: Color
    var body: some View {
        AUGlyphShape(glyph: glyph)
            .stroke(color, style: StrokeStyle(lineWidth: 2 * size / 24, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
    }
}

// ── Contrôles ──

/// Bouton secondaire T3 (bordure blanc 11 %, fond blanc 3,5 %, liseré clair en haut).
struct AUControlChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var radius: CGFloat = 8
    var hover = false
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(hover ? T3.fg(scheme).opacity(0.07) : AU.controlBg(scheme)))
            .overlay(shape.strokeBorder(AU.controlBorder(scheme), lineWidth: 1))
            .overlay(
                shape.strokeBorder(Color.white.opacity(scheme == .dark ? 0.06 : 0), lineWidth: 1)
                    .mask(VStack(spacing: 0) { Rectangle().frame(height: 1); Spacer(minLength: 0) })
            )
            .contentShape(shape)
    }
}

/// Bouton de la barre d'outils : icône 16 + libellé 14 medium (+ chevron 12), hauteur 32.
struct AUToolbarButton: View {
    @Environment(\.colorScheme) private var scheme
    var glyph: AUGlyph?
    var title: String?
    var chevron = false
    var height: CGFloat = 32
    /// Libellé accessible T3 (aria-label), sinon le titre.
    var axLabel: String? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                if let glyph { AUIcon(glyph: glyph, size: 16, color: AU.muted(scheme)) }
                if let title {
                    Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                        .fixedSize()
                        .padding(.trailing, auWidthCorrection(title, size: 14, weight: .medium))
                        .offset(y: -1)
                        .padding(.leading, glyph == nil ? 0 : 6)
                }
                if chevron {
                    AUIcon(glyph: .chevronDown, size: 12, color: AU.muted(scheme).opacity(0.7)).padding(.leading, 6)
                }
            }
            .padding(.leading, title == nil ? 0 : 10)
            .padding(.trailing, title == nil ? 0 : (chevron ? 10 : 12))
            .frame(width: title == nil ? height : nil, height: height)
            .modifier(AUControlChrome(hover: hover))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(axLabel ?? title ?? "")
    }
}

/// Champ de recherche T3 : 34 pt, icône loupe, anneau bleu au focus.
struct AUSearchField: View {
    @Environment(\.colorScheme) private var scheme
    let placeholder: String
    @Binding var text: String
    var autofocus = true
    /// 34 pt (T3) ; 28 pt dans la barre unique des pages Issues / Pull requests.
    var height: CGFloat = 34
    var fontSize: CGFloat = 14
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: height < 32 ? 7 : 8, style: .continuous)
        HStack(spacing: 0) {
            AUIcon(glyph: .search, size: height < 32 ? 14 : 16, color: AU.fg(scheme).opacity(0.85))
                .padding(.leading, height < 32 ? 8 : 10)
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text(placeholder).font(.system(size: fontSize)).foregroundStyle(AU.muted(scheme)).allowsHitTesting(false)
                        .lineLimit(1)
                }
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: fontSize))
                    .foregroundStyle(AU.fg(scheme))
                    .focused($focused)
                    .onExitCommand { text = ""; focused = false }
            }
            .padding(.leading, 5.5)
            .padding(.trailing, 8)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .background(shape.fill(AU.controlBg(scheme)))
        .overlay {
            if focused {
                shape.inset(by: 1).strokeBorder(AU.blue.opacity(0.24), lineWidth: 3)
                    .blur(radius: 0.4)
                shape.strokeBorder(AU.blue, lineWidth: 1)
            } else {
                shape.strokeBorder(AU.controlBorder(scheme), lineWidth: 1)
                shape.strokeBorder(Color.white.opacity(scheme == .dark ? 0.06 : 0), lineWidth: 1)
                    .mask(VStack(spacing: 0) { Rectangle().frame(height: 1); Spacer(minLength: 0) })
            }
        }
        .contentShape(shape)
        .onTapGesture { focused = true }
        .onAppear { if autofocus { DispatchQueue.main.async { focused = true } } }
    }
}

/// Écart (négatif ou positif) pour arrondir la largeur d'un texte au point entier le plus proche,
/// comme le fait la mise en page du navigateur de T3 (SwiftUI arrondit toujours vers le haut).
func auWidthCorrection(_ s: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
    let w = (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width
    let scale = NSScreen.main?.backingScaleFactor ?? 2
    return w.rounded() - ceil(w * scale) / scale
}

extension Text {
    /// Libellé d'une ligne, largeur arrondie comme dans le navigateur.
    func auLabel(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular) -> some View {
        fixedSize().padding(.trailing, auWidthCorrection(s, size: size, weight: weight))
    }
}

extension View {
    /// Hauteur de ligne CSS (line-height) : interligne + demi-interlignage au-dessus et au-dessous.
    func auLineHeight(_ lh: CGFloat, fontSize: CGFloat) -> some View {
        let f = NSFont.systemFont(ofSize: fontSize)
        let natural = ceil(f.ascender - f.descender + f.leading)
        let extra = max(0, lh - natural)
        // Le navigateur place le texte ~1 pt plus haut que SwiftUI dans la même boîte.
        return lineSpacing(extra).padding(.top, extra / 2 - 0.5).padding(.bottom, extra / 2 + 0.5)
    }
}

// ── Menus déroulants (DropdownMenu de T3 : fond #111 84 %, bordure 10 %, lignes de 28 pt) ──

struct AUMenuItem: Identifiable {
    var id: String
    var glyph: AUGlyph?
    var glyphSize: CGFloat = 14
    var glyphMuted = true
    var title: String
    var value: String?
    var checked = false
    var selected = false
    var separatorBefore = false
    var submenu: AUSubmenu?
    var action: (() -> Void)?
}

struct AUSubmenu {
    var title: String
    var items: [AUMenuItem]
}

struct AUMenuSpec: Identifiable {
    let id: String
    var alignTrailing = false
    var items: [AUMenuItem]
}

struct AUAnchorKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

extension View {
    /// Enregistre le cadre du bouton qui ouvre le menu `id` (espace "au.page").
    func auMenuAnchor(_ id: String) -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: AUAnchorKey.self, value: [id: g.frame(in: .named("au.page"))])
        })
    }

    /// Hôte des menus : à poser sur la racine de la page.
    func auMenuHost(open: Binding<String?>, menus: [AUMenuSpec]) -> some View {
        modifier(AUMenuHost(open: open, menus: menus))
    }
}

struct AUMenuHost: ViewModifier {
    @Binding var open: String?
    let menus: [AUMenuSpec]
    @State private var anchors: [String: CGRect] = [:]

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: "au.page")
            .onPreferenceChange(AUAnchorKey.self) { anchors = $0 }
            .overlay(alignment: .topLeading) {
                if let id = open, let spec = menus.first(where: { $0.id == id }), let a = anchors[id] {
                    ZStack(alignment: .topLeading) {
                        Color.black.opacity(0.001)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .onTapGesture { open = nil }
                        AUMenuPanel(items: spec.items, close: { open = nil })
                            .alignmentGuide(.leading) { d in spec.alignTrailing ? -(a.maxX - d.width) : -a.minX }
                            .alignmentGuide(.top) { _ in -(a.maxY + 4) }
                        Button("") { open = nil }.keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0)
                    }
                }
            }
    }
}

struct AUMenuPanelChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .padding(5)
            .background(shape.fill(scheme == .dark ? T3.hex(0x111111, 0.836) : Color.white.opacity(0.95)))
            .overlay(shape.strokeBorder(scheme == .dark ? T3.hex(0xF5F5F5, 0.1) : Color.black.opacity(0.1), lineWidth: 1))
            .clipShape(shape)
            .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
    }
}

struct AUMenuPanel: View {
    @Environment(\.colorScheme) private var scheme
    let items: [AUMenuItem]
    var header: String?
    let close: () -> Void
    @State private var hovered: String?
    @State private var openSub: String? = ProcessInfo.processInfo.environment["FONDATION_ACTIVITY_SUBMENU"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let header {
                Text(header).font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme))
                    .padding(.horizontal, 8).frame(height: 28)
            }
            ForEach(items) { item in
                if item.separatorBefore {
                    Rectangle().fill(AU.hairline(scheme)).frame(height: 1).padding(.horizontal, 8).padding(.vertical, 4)
                }
                row(item)
            }
        }
        .frame(minWidth: 150, alignment: .leading)
        .fixedSize()
        .modifier(AUMenuPanelChrome())
        .overlay(alignment: .topLeading) {
            if let sid = openSub, let item = items.first(where: { $0.id == sid }), let sub = item.submenu {
                GeometryReader { g in
                    AUMenuPanel(items: sub.items, header: sub.title, close: close)
                        .offset(x: g.size.width - 5, y: offsetBefore(sid))
                }
            }
        }
    }

    /// Décalage vertical du haut de la ligne `id` moins le rembourrage (le sous-menu s'aligne dessus).
    private func offsetBefore(_ id: String) -> CGFloat {
        var y: CGFloat = header == nil ? 0 : 28
        for it in items {
            if it.separatorBefore { y += 9 }
            if it.id == id { return y }
            y += 28
        }
        return y
    }

    private func row(_ item: AUMenuItem) -> some View {
        let highlighted = hovered == item.id || (hovered == nil && (item.selected || openSub == item.id))
        return HStack(spacing: 0) {
            if let g = item.glyph {
                AUIcon(glyph: g, size: item.glyphSize, color: item.glyphMuted ? AU.muted(scheme) : AU.fg(scheme))
                    .padding(.leading, item.glyphSize > 14 ? 6 : 6)
                    .padding(.trailing, item.glyphSize > 14 ? 6 : 6)
            } else {
                Spacer().frame(width: 8)
            }
            Text(item.title).font(.system(size: 14)).foregroundStyle(AU.fg(scheme))
                .auLabel(item.title, size: 14)
            Spacer(minLength: item.value != nil || item.submenu != nil || item.checked ? 8 : 0)
            if let v = item.value {
                Text(v).font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                    .auLabel(v, size: 12)
                    .padding(.trailing, item.submenu == nil ? 8 : 8)
            }
            if item.submenu != nil {
                AUIcon(glyph: .chevronRight, size: 16, color: AU.muted(scheme)).padding(.trailing, 6)
            } else if item.checked {
                AUIcon(glyph: .check, size: 14, color: AU.fg(scheme)).padding(.trailing, 6)
            } else if item.value == nil {
                Spacer().frame(width: 8)
            }
        }
        .frame(height: 28)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(highlighted ? AU.fg(scheme).opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                hovered = item.id
                openSub = item.submenu == nil ? nil : item.id
            } else if hovered == item.id {
                hovered = nil
            }
        }
        .onTapGesture {
            if item.submenu != nil {
                openSub = item.id
            } else {
                item.action?()
                close()
            }
        }
    }
}

/// Menu ouvert au lancement (captures de parité : FONDATION_ACTIVITY_MENU=sort|filters|views|provider).
func auDebugMenu() -> String? { ProcessInfo.processInfo.environment["FONDATION_ACTIVITY_MENU"] }

/// Construit un sous-menu à choix exclusif (coche sur la valeur courante).
func auChoice(_ title: String, options: [(String, String)], glyphs: [String: AUGlyph] = [:], defaultGlyph: AUGlyph? = nil,
              value: Binding<String>) -> AUSubmenu {
    AUSubmenu(title: title, items: options.map { opt in
        AUMenuItem(id: "\(title).\(opt.0)", glyph: glyphs[opt.0] ?? defaultGlyph, glyphMuted: false, title: opt.1,
                   checked: opt.0 == value.wrappedValue, selected: opt.0 == value.wrappedValue,
                   action: { value.wrappedValue = opt.0 })
    })
}

// ── Mise en page commune des pages liste ──

/// Colonne centrée de T3 (max-w-6xl, px-6, pt-6) : barre d'outils de 34 pt puis contenu.
struct AUListScaffold<Toolbar: View, Content: View>: View {
    var gapBelowToolbar: CGFloat = 17
    @ViewBuilder var toolbar: () -> Toolbar
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) { toolbar() }
                .frame(height: 34)
                .padding(.top, 24)
            content()
                .padding(.top, gapBelowToolbar)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: AU.maxColumn)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// État vide de T3 : visuel, titre 20 semibold, texte 14 atténué (384 pt max), action optionnelle.
struct AUEmptyState<Visual: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let message: String
    var visualGap: CGFloat = 24
    var actionTitle: String?
    var action: (() -> Void)?
    /// Bouton secondaire à gauche (T3 : "Clear search" avant "Check again").
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil
    @ViewBuilder var visual: () -> Visual

    var body: some View {
        VStack(spacing: 0) {
            visual()
            VStack(spacing: 4) {
                Text(title).font(.system(size: 20, weight: .semibold)).foregroundStyle(AU.fg(scheme))
                    .frame(height: 28)
                Text(message).font(.system(size: 14)).foregroundStyle(AU.muted(scheme))
                    .multilineTextAlignment(.center)
                    .auLineHeight(20, fontSize: 14)
                    .frame(maxWidth: 384)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, visualGap)
            HStack(spacing: 8) {
                if let secondaryTitle, let secondaryAction { emptyButton(secondaryTitle, glyph: .x, secondaryAction) }
                if let actionTitle, let action { emptyButton(actionTitle, glyph: .refresh, action) }
            }
            .padding(.top, 24)
        }
        .padding(.bottom, 48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyButton(_ title: String, glyph: AUGlyph, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                AUIcon(glyph: glyph, size: 14, color: AU.muted(scheme))
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                    .auLabel(title, size: 14, weight: .medium)
                    .offset(y: -1)
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(height: 28)
            .modifier(AUControlChrome())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

/// Illustration "aucune PR" de T3 (viewBox 120x72 rendue en 128x80).
struct AUPullRequestIllustration: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let c = AU.muted(scheme)
        let s = StrokeStyle(lineWidth: 2 * 128 / 120, lineCap: .round, lineJoin: .round)
        ZStack {
            AUGlyphShape(glyph: AUGlyph(elements: ["M10 58h100"], viewBox: CGSize(width: 120, height: 72)))
                .stroke(c.opacity(0.3), style: s)
            AUGlyphShape(glyph: AUGlyph(elements: ["circle 10 58 5", "circle 110 58 5"], viewBox: CGSize(width: 120, height: 72)))
                .fill(c.opacity(0.6 * 0.25))
            AUGlyphShape(glyph: AUGlyph(elements: ["circle 10 58 5", "circle 110 58 5", "M30 58c0-18 8-26 24-26h4"], viewBox: CGSize(width: 120, height: 72)))
                .stroke(c.opacity(0.6), style: s)
            AUGlyphShape(glyph: AUGlyph(elements: ["M90 58c0-18-8-26-24-26h-4"], viewBox: CGSize(width: 120, height: 72)))
                .stroke(c.opacity(0.5), style: StrokeStyle(lineWidth: s.lineWidth, lineCap: .round, lineJoin: .round, dash: [2 * 128 / 120, 7 * 128 / 120]))
            AUGlyphShape(glyph: AUGlyph(elements: ["circle 60 32 4"], viewBox: CGSize(width: 120, height: 72)))
                .stroke(c.opacity(0.45), style: s)
        }
        .frame(width: 128, height: 80)
    }
}

/// Pile de trois cartes (EmptyMedia variant="icon" de T3) avec une icône lucide au centre.
struct AUStackedIcon: View {
    @Environment(\.colorScheme) private var scheme
    let glyph: AUGlyph

    private func card(front: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return shape.fill(AU.card(scheme))
            .overlay(shape.strokeBorder(AU.hairline(scheme), lineWidth: 1))
            .overlay(
                shape.strokeBorder(Color.white.opacity(scheme == .dark ? 0.06 : 0), lineWidth: 1)
                    .mask(VStack(spacing: 0) { Rectangle().frame(height: 1); Spacer(minLength: 0) })
            )
            .frame(width: 36, height: 36)
            .shadow(color: .black.opacity(front ? 0.05 : 0), radius: 1, y: 1)
    }

    var body: some View {
        ZStack {
            card(front: false)
                .scaleEffect(0.84, anchor: .bottomLeading)
                .rotationEffect(.degrees(-10), anchor: .bottomLeading)
                .offset(x: -2, y: -1)
            card(front: false)
                .scaleEffect(0.84, anchor: .bottomTrailing)
                .rotationEffect(.degrees(10), anchor: .bottomTrailing)
                .offset(x: 2, y: -1)
            card(front: true)
                .overlay(AUIcon(glyph: glyph, size: 18, color: AU.fg(scheme)))
        }
        .frame(width: 36, height: 36)
        .padding(.bottom, 24)
    }
}

// ── Briques conservées (utilisées aussi par les pages détail et Welcome) ──

struct ActivityPill<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var active = false
    @ViewBuilder var content: () -> Content
    var body: some View {
        HStack(spacing: 5) { content() }
            .font(.system(size: 12.5))
            .foregroundStyle(active ? T3.textStrong(scheme) : T3.text(scheme))
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(active ? T3.pill(scheme) : Color.clear)
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(T3.border(scheme), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// Menu natif au style T3 (icône + libellé + chevron), pour les pages détail.
struct ActivityMenu<Items: View>: View {
    let icon: String
    let title: String
    var active = false
    @ViewBuilder var items: () -> Items
    var body: some View {
        Menu {
            items()
        } label: {
            ActivityMenuLabel(icon: icon, title: title, active: active)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

struct ActivityMenuLabel: View {
    @Environment(\.colorScheme) private var scheme
    let icon: String
    let title: String
    var active: Bool
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 12)).foregroundStyle(active ? Color.white : AU.muted(scheme))
            Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(active ? Color.white : AU.fg(scheme))
                .auLabel(title, size: 14, weight: .medium).offset(y: -1)
            AUIcon(glyph: .chevronDown, size: 12, color: active ? Color.white.opacity(0.8) : AU.muted(scheme).opacity(0.7))
        }
        .padding(.leading, 10).padding(.trailing, 10)
        .frame(height: 32)
        .modifier(AUHeaderChrome(primary: active))
    }
}

struct ActivityEmptyState: View {
    @Environment(\.colorScheme) private var scheme
    let icon: String
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?
    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: icon).font(.system(size: 16)).foregroundStyle(AU.fg(scheme))
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(AU.card(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(AU.hairline(scheme), lineWidth: 1))
                .padding(.bottom, 24)
            Text(title).font(.system(size: 20, weight: .semibold)).foregroundStyle(AU.fg(scheme))
                .padding(.top, 24)
            Text(message).font(.system(size: 14)).foregroundStyle(AU.muted(scheme))
                .multilineTextAlignment(.center).auLineHeight(20, fontSize: 14).frame(maxWidth: 384)
                .padding(.top, 4)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle).font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                        .padding(.horizontal, 10).frame(height: 28)
                        .modifier(AUControlChrome())
                }
                .buttonStyle(.plain)
                .padding(.top, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

func activityRelative(_ iso: String) -> String {
    let f = ISO8601DateFormatter()
    guard let d = f.date(from: iso) else { return "" }
    return T3.relative(Int64(d.timeIntervalSince1970 * 1000))
}

func activityDate(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso) ?? .distantPast }

/// Vues sauvegardées (tri + filtres) d'une page, en JSON dans UserDefaults.
struct SavedActivityView: Codable, Identifiable, Equatable {
    var id: String { name }
    var name: String
    var values: [String: String]
}

private func loadViews(_ raw: String) -> [SavedActivityView] {
    (try? JSONDecoder().decode([SavedActivityView].self, from: Data(raw.utf8))) ?? []
}

private func encodeViews(_ v: [SavedActivityView]) -> String {
    (try? String(data: JSONEncoder().encode(v), encoding: .utf8) ?? "[]") ?? "[]"
}

/// Entrées du menu Views : "Save current view…", vues enregistrées, suppression.
func auViewsItems(raw: Binding<String>, askName: @escaping () -> Void, apply: @escaping ([String: String]) -> Void) -> [AUMenuItem] {
    let views = loadViews(raw.wrappedValue)
    var items = [AUMenuItem(id: "views.save", glyph: .plus, glyphSize: 16, title: "Save current view…", action: askName)]
    for (i, v) in views.enumerated() {
        items.append(AUMenuItem(id: "views.v.\(v.name)", glyph: .bookmark, title: v.name, separatorBefore: i == 0, action: { apply(v.values) }))
    }
    if !views.isEmpty {
        items.append(AUMenuItem(id: "views.delete", glyph: .trash, title: "Delete view", separatorBefore: true,
                                submenu: AUSubmenu(title: "Delete view", items: views.map { v in
                                    AUMenuItem(id: "views.del.\(v.name)", glyph: .bookmark, title: v.name, action: {
                                        raw.wrappedValue = encodeViews(views.filter { $0.name != v.name })
                                    })
                                })))
    }
    return items
}

/// Alerte "Save current view" partagée par les pages.
struct AUSaveViewAlert: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var raw: String
    let current: () -> [String: String]
    @State private var name = ""
    func body(content: Content) -> some View {
        content.alert("Save current view", isPresented: $isPresented) {
            TextField("Name", text: $name)
            Button("Save") {
                let n = name.trimmingCharacters(in: .whitespaces)
                name = ""
                guard !n.isEmpty else { return }
                var all = loadViews(raw).filter { $0.name != n }
                all.append(SavedActivityView(name: n, values: current()))
                raw = encodeViews(all)
            }
            Button("Cancel", role: .cancel) { name = "" }
        }
    }
}

/// Recherche texte de T3 : mots libres + jeton `label:xxx`.
struct AUQuery {
    var words: [String] = []
    var labels: [String] = []
    init(_ raw: String) {
        for t in raw.split(separator: " ").map(String.init) {
            if t.lowercased().hasPrefix("label:") { labels.append(String(t.dropFirst(6)).lowercased()) } else if !t.isEmpty { words.append(t.lowercased()) }
        }
    }
    func matches(_ fields: [String], labels itemLabels: [String] = []) -> Bool {
        let hay = fields.joined(separator: " ").lowercased()
        let ls = itemLabels.map { $0.lowercased() }
        return words.allSatisfy { hay.contains($0) } && labels.allSatisfy { l in ls.contains { $0.contains(l) } }
    }
}

// ── /pull-requests ──

/// Clé de chargement d'une liste : un changement (état, limite, rafraîchissement) annule la
/// requête en cours (`.task(id:)`) et en lance une nouvelle.
struct ActivityLoadKey: Hashable {
    var state: String
    var limit: Int
    var nonce: Int
}

struct PullRequestsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @Bindable var store: FondationStoreViewModel
    /// Action "Add project" de l'état vide.
    var onAddProject: () -> Void = {}
    /// Ouverture d'une PR ; par défaut, détail dans la page (Back to pull requests).
    var onOpen: ((AggregatedPullRequest) -> Void)?
    /// Boutons du shell posés dans la barre unique (barre latérale, panneau droit).
    var headerSlots = ActivityHeaderSlots()

    @State private var selected: AggregatedPullRequest?
    @State private var pending: ForgeConfirmation?
    @State private var busyRow: String?
    @State private var banner: (String, Bool)?
    /// Balayage "drag across rows to close several" (T3 closeSweep) : ligne d'origine, lignes balayées, cadres.
    @State private var sweepOrigin: String?
    @State private var sweepKeys: [String] = []
    @State private var rowFrames: [String: CGRect] = [:]
    @AppStorage("activity.pr.mergeMethod") private var mergeMethod = "squash"

    @State private var result: AggregatedList<AggregatedPullRequest>?
    /// État et limite de la liste affichée ("open|30").
    @State private var shownKey: String?
    @State private var limit = activityFirstPage
    @State private var loading = false
    /// Échec de la page suivante : la liste reste, le pied propose « Retry ».
    @State private var loadMoreError: String?
    @State private var error: String?
    /// Échec d'une revalidation alors qu'une liste (cache ou précédente) est affichée.
    @State private var refreshError: String?
    @State private var savedAt: Date?
    @State private var nonce = 0
    /// Ligne sélectionnée (flèches, dernière ligne ouverte).
    @State private var selectedRow: String?
    @State private var hoverPrefetch: Task<Void, Never>?
    @FocusState private var listFocused: Bool
    // FONDATION_ACTIVITY_QUERY : recherche initiale (tests de parité, la saisie AX n'atteint pas le champ).
    @State private var query = ProcessInfo.processInfo.environment["FONDATION_ACTIVITY_QUERY"] ?? ""
    @State private var openMenu: String?
    @State private var askViewName = false
    @AppStorage("activity.pr.sort") private var sort = "readiness"
    @AppStorage("activity.pr.state") private var state = "open"
    @AppStorage("activity.pr.author") private var author = "anyone"
    @AppStorage("activity.pr.draft") private var draft = "all"
    @AppStorage("activity.pr.review") private var review = "all"
    @AppStorage("activity.pr.involvement") private var involvement = "all"
    @AppStorage("activity.pr.checks") private var checks = "all"
    @AppStorage("activity.pr.label") private var label = "any"
    @AppStorage("activity.pr.project") private var project = "all"
    @AppStorage("activity.pr.provider") private var provider = "all"
    @AppStorage("activity.pr.views") private var viewsRaw = "[]"

    static let sorts: [(String, String)] = [
        ("readiness", "Merge readiness"), ("blocked", "Blocked on me"), ("updated", "Recently updated"),
        ("newest", "Newest shown"), ("oldest", "Oldest shown"), ("largest", "Largest shown"), ("smallest", "Smallest shown"),
    ]
    static let sortGlyphs: [String: AUGlyph] = [
        "readiness": .listChecks, "blocked": .userLock, "updated": .clock, "newest": .calendarDown,
        "oldest": .calendarUp, "largest": .maximize, "smallest": .minimize,
    ]

    private var filtersActive: Bool {
        state != "open" || author != "anyone" || draft != "all" || review != "all" || project != "all"
            || involvement != "all" || checks != "all" || label != "any"
    }

    private var items: [AggregatedPullRequest] {
        guard provider == "all" || provider == "github" else { return [] }
        let q = AUQuery(query)
        var seen = Set<String>()
        var list = (result?.items ?? []).filter { p in
            seen.insert(p.id).inserted
                && (author == "anyone" || p.pr.author == author)
                && (draft == "all" || (draft == "draft") == p.pr.isDraft)
                && (review == "all" || (p.pr.reviewDecision ?? "NONE") == review)
                && Self.involvementMatches(involvement, p, viewer: result?.viewer)
                && (checks == "all" || p.checks == checks)
                && (label == "any" || p.labels.contains(label))
                && (project == "all" || p.projectId == project)
                && q.matches([p.pr.title, "#\(p.pr.number)", p.pr.author, p.projectName, p.pr.headRef])
        }
        func readiness(_ p: AggregatedPullRequest) -> Int {
            if p.pr.isDraft { return 3 }
            switch p.pr.reviewDecision {
            case "APPROVED": return 0
            case "REVIEW_REQUIRED", nil, "": return 1
            default: return 2
            }
        }
        switch sort {
        case "readiness": list.sort { (readiness($0), activityDate($1.pr.updatedAt)) < (readiness($1), activityDate($0.pr.updatedAt)) }
        case "blocked": list.sort { ($0.pr.reviewDecision == "REVIEW_REQUIRED" ? 0 : 1, activityDate($1.pr.updatedAt)) < ($1.pr.reviewDecision == "REVIEW_REQUIRED" ? 0 : 1, activityDate($0.pr.updatedAt)) }
        case "newest": list.sort { $0.pr.number > $1.pr.number }
        case "oldest": list.sort { $0.pr.number < $1.pr.number }
        case "largest": list.sort { $0.pr.additions + $0.pr.deletions > $1.pr.additions + $1.pr.deletions }
        case "smallest": list.sort { $0.pr.additions + $0.pr.deletions < $1.pr.additions + $1.pr.deletions }
        default: list.sort { activityDate($0.pr.updatedAt) > activityDate($1.pr.updatedAt) }
        }
        return list
    }

    private var hasProjects: Bool { !(store.shell?.projects.isEmpty ?? true) }

    var body: some View {
        Group {
            if let sel = selected {
                VStack(spacing: 0) {
                    ActivityDetailHeader(slots: headerSlots, title: "Pull requests")
                    PullRequestDetailPage(store: store, item: sel, onBack: { selected = nil }, onChanged: { reload() })
                }
            } else {
                VStack(spacing: 0) {
                    headerBar
                    VStack(spacing: 0) {
                        if let b = banner { ForgeBanner(message: b.0, isError: b.1) { banner = nil } }
                        content
                    }
                    .padding(.top, 8)
                    .frame(maxWidth: AU.maxColumn)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(T3.canvas(scheme))
                .auMenuHost(open: $openMenu, menus: menus)
                .modifier(AUSaveViewAlert(isPresented: $askViewName, raw: $viewsRaw, current: currentView))
                .onAppear { openMenu = auDebugMenu() }
            }
        }
        .task(id: ActivityLoadKey(state: state, limit: limit, nonce: nonce)) { await load() }
        .onChange(of: state) { limit = activityFirstPage; loadMoreError = nil }
        .forgeConfirm($pending)
    }

    /// Relit la liste (annule la lecture en cours).
    private func reload() { nonce += 1 }

    /// Limite de la liste affichée ("open|60" : 60), 0 avant la première liste.
    private var shownLimit: Int { shownKey.flatMap { $0.split(separator: "|").last.flatMap { Int($0) } } ?? 0 }
    /// L'hôte a rendu une page pleine : il en reste sans doute une autre.
    private var hasMore: Bool { shownLimit > 0 && (result?.items.count ?? 0) >= shownLimit }
    /// Lecture de la page suivante en cours (une seule à la fois).
    private var pagingMore: Bool { loading && shownLimit > 0 && limit > shownLimit }

    /// Défilement infini : demande la page suivante (lignes proches de la fin, pied visible, flèche bas).
    private func loadMore() {
        guard result != nil, hasMore, !pagingMore, loadMoreError == nil else { return }
        limit = shownLimit + activityPageStep
    }

    private var footerPhase: AUListFooter.Phase? {
        if loadMoreError != nil { return .failed }
        if hasMore || pagingMore { return .loading }
        return items.isEmpty ? nil : .end
    }

    // ── Row speed actions (PullRequestSpeedActions.tsx) ──

    private func speedAction(_ p: AggregatedPullRequest, _ kind: PullRequestSpeedAction) {
        let n = p.pr.number
        let (title, message, label, destructive, action, done): (String, String, String, Bool, ForgeAction, String) = switch kind {
        case .merge: ("Merge #\(n)?", "\(prMergeMethodLabel(mergeMethod)) into \(p.pr.baseRef) (\(p.projectName)). This cannot be undone.",
                      "Merge #\(n)", false, .prMerge(method: mergeMethod, expectedHeadSha: nil), "Merged #\(n)")
        case .close: ("Close #\(n)?", "\(p.pr.title) is closed without merging.", "Close #\(n)", true, .prClose(), "Closed #\(n)")
        case .ready: ("Mark #\(n) ready for review?", "Reviewers will be notified.", "Ready for review", false, .prReady, "#\(n) is ready for review")
        case .reopen: ("Reopen #\(n)?", "The pull request is reopened on GitHub.", "Reopen", false, .prReopen, "Reopened #\(n)")
        }
        // Garde de fusion (T3) : la tête est lue à l'ouverture de l'alerte et la fusion la porte.
        let method = mergeMethod
        Task {
            var head: String?
            if kind == .merge {
                let d: PullRequestFullDetail? = try? await store.fetchPullRequestDetail(projectId: p.projectId, number: n)
                head = d?.headOid
            }
            let finalAction: ForgeAction = kind == .merge ? .prMerge(method: method, expectedHeadSha: head) : action
            pending = ForgeConfirmation(title: title, message: message, confirmLabel: label, destructive: destructive) { _ in
                Task {
                    busyRow = p.id
                    defer { busyRow = nil }
                    do {
                        try await store.performForgeAction(projectId: p.projectId, number: n, finalAction, confirmed: true)
                        banner = (done, false)
                        reload()
                    } catch {
                        banner = (error.localizedDescription, true)
                    }
                }
            }
        }
    }

    private func currentView() -> [String: String] {
        ["sort": sort, "state": state, "author": author, "draft": draft, "review": review, "project": project]
    }

    private func toggle(_ id: String) { openMenu = openMenu == id ? nil : id }

    /// Titre, recherche et contrôles sur une seule barre de 52 pt ; fenêtre étroite : menu "…".
    private var headerBar: some View {
        ActivityHeaderBar(slots: headerSlots) {
            MainPageTitle(title: "Pull requests", isPullRequests: true)
        } search: {
            AUSearchField(placeholder: "Search pull requests, or label:bug", text: $query, height: ALC.control, fontSize: 13)
        } controls: {
            ActivityControlGroup {
                ActivityGroupButton(glyph: .sort, title: "Sort", axLabel: "Sort pull requests: \(Self.sorts.first { $0.0 == sort }?.1 ?? "")") { toggle("sort") }
                    .auMenuAnchor("sort")
                ActivityGroupButton(glyph: .filter, title: "Filters", badge: filtersActive) { toggle("filters") }
                    .auMenuAnchor("filters")
                ActivityGroupButton(glyph: .bookmark, title: "Views", chevron: true, axLabel: "Saved pull request views") { toggle("views") }
                    .auMenuAnchor("views")
                ActivityGroupButton(glyph: .plug, title: providerTitle, chevron: true, axLabel: "Filter by provider: \(providerTitle)") { toggle("provider") }
                    .auMenuAnchor("provider")
                    .help("Filter by provider: \(providerTitle)")
            }
            refreshButton
        } compactControls: {
            ActivityIconButton(glyph: .moreHorizontal, axLabel: "More list controls") { toggle("more") }
                .auMenuAnchor("more").auMenuAnchor("sort").auMenuAnchor("filters").auMenuAnchor("views").auMenuAnchor("provider")
                .overlay(alignment: .topTrailing) {
                    if filtersActive { Circle().fill(AU.blue).frame(width: 6, height: 6).offset(x: 1, y: -1) }
                }
            refreshButton
        }
    }

    private var providerTitle: String { provider == "all" ? "All" : "GitHub" }

    private var refreshButton: some View {
        ActivityIconButton(glyph: .refresh, spinning: loading, axLabel: "Refresh pull requests") { reload() }
            .keyboardShortcut("r", modifiers: .command)
            .help(refreshHelp)
    }

    private var refreshHelp: String {
        var lines = ["Refresh pull requests"]
        if let savedAt { lines.append("Updated \(savedAt.formatted(.relative(presentation: .named)))") }
        lines += (result?.errors ?? []).map { "\($0.projectName): \($0.message)" }
        return lines.joined(separator: "\n")
    }

    /// Entrées du menu "…" (fenêtre étroite) : chaque entrée rouvre le menu correspondant.
    private func later(_ id: String) -> () -> Void { { DispatchQueue.main.async { openMenu = id } } }

    private var menus: [AUMenuSpec] {
        let projects = store.shell?.projects ?? []
        let projectName = project == "all" ? "All projects" : (projects.first { $0.id == project }?.name ?? project)
        let stateLabels = ["open": "Open", "closed": "Closed", "merged": "Merged", "all": "All"]
        let draftLabels = ["all": "All", "draft": "Drafts only", "ready": "Hide drafts"]
        let involvementLabels = ["all": "All", "reviewing": "Reviewing", "authored": "Authored"]
        let checksLabels = ["all": "All", "passing": "Passing", "failing": "Failing"]
        let reviewLabels = ["all": "All", "APPROVED": "Approved", "CHANGES_REQUESTED": "Changes requested", "REVIEW_REQUIRED": "Review required", "NONE": "No review"]
        return [
            AUMenuSpec(id: "more", alignTrailing: true, items: [
                AUMenuItem(id: "m.sort", glyph: .sort, title: "Sort", value: Self.sorts.first { $0.0 == sort }?.1, action: later("sort")),
                AUMenuItem(id: "m.filters", glyph: .filter, title: "Filters", value: filtersActive ? "On" : nil, action: later("filters")),
                AUMenuItem(id: "m.views", glyph: .bookmark, title: "Views", action: later("views")),
                AUMenuItem(id: "m.provider", glyph: .plug, title: "Provider", value: providerTitle, action: later("provider")),
            ]),
            AUMenuSpec(id: "sort", alignTrailing: true, items: Self.sorts.map { s in
                AUMenuItem(id: "sort.\(s.0)", glyph: Self.sortGlyphs[s.0], glyphMuted: false, title: s.1,
                           selected: s.0 == sort, action: { sort = s.0 })
            }),
            AUMenuSpec(id: "filters", alignTrailing: true, items: [
                AUMenuItem(id: "f.state", glyph: .prOpen, title: "State", value: stateLabels[state] ?? state,
                           submenu: auChoice("State", options: [("all", "All"), ("open", "Open"), ("closed", "Closed"), ("merged", "Merged")],
                                             glyphs: ["all": .layers, "open": .prOpen, "closed": .prClosed, "merged": .merge], value: $state)),
                AUMenuItem(id: "f.involvement", glyph: .users, title: "Involvement", value: involvementLabels[involvement] ?? involvement,
                           submenu: auChoice("Involvement", options: [("all", "All"), ("reviewing", "Reviewing"), ("authored", "Authored")],
                                             glyphs: ["all": .layers, "reviewing": .userLock, "authored": .user], value: $involvement)),
                AUMenuItem(id: "f.draft", glyph: .layers, title: "Draft", value: draftLabels[draft] ?? draft, separatorBefore: true,
                           submenu: auChoice("Draft", options: [("all", "All"), ("draft", "Drafts only"), ("ready", "Hide drafts")], defaultGlyph: .layers, value: $draft)),
                AUMenuItem(id: "f.review", glyph: .layers, title: "Review", value: reviewLabels[review] ?? review,
                           submenu: auChoice("Review", options: [("all", "All"), ("CHANGES_REQUESTED", "Changes requested"), ("REVIEW_REQUIRED", "Review required"), ("NONE", "No reviews"), ("APPROVED", "Approved")], defaultGlyph: .layers, value: $review)),
                AUMenuItem(id: "f.checks", glyph: .listChecks, title: "Checks", value: checksLabels[checks] ?? checks,
                           submenu: auChoice("Checks", options: [("all", "All"), ("passing", "Passing"), ("failing", "Failing")],
                                             glyphs: ["all": .layers, "passing": .circleCheck, "failing": .x], value: $checks)),
                AUMenuItem(id: "f.author", glyph: .user, title: "Author", value: author == "anyone" ? "Anyone" : author, separatorBefore: true,
                           submenu: auChoice("Author", options: [("anyone", "Anyone")] + authors.map { ($0, $0) }, defaultGlyph: .user, value: $author)),
                AUMenuItem(id: "f.labels", glyph: .tag, title: "Labels", value: label == "any" ? "Any" : label,
                           submenu: auChoice("Labels", options: [("any", "Any")] + prLabels.map { ($0, $0) }, defaultGlyph: .tag, value: $label)),
                AUMenuItem(id: "f.project", glyph: .layers, title: "Project", value: projectName, separatorBefore: true,
                           submenu: auChoice("Project", options: [("all", "All projects")] + projects.map { ($0.id, $0.name) }, defaultGlyph: .layers, value: $project)),
            ] + (filtersActive ? [AUMenuItem(id: "f.clear", glyph: .x, title: "Clear filters", separatorBefore: true, action: clearFilters)] : [])),
            AUMenuSpec(id: "views", alignTrailing: true, items: auViewsItems(raw: $viewsRaw, askName: { askViewName = true }, apply: { v in
                sort = v["sort"] ?? sort; state = v["state"] ?? state; author = v["author"] ?? author
                draft = v["draft"] ?? draft; review = v["review"] ?? review; project = v["project"] ?? project
            })),
            AUMenuSpec(id: "provider", alignTrailing: true, items: [
                AUMenuItem(id: "p.all", glyph: .plug, glyphMuted: false, title: "All", selected: provider == "all", action: { provider = "all" }),
                AUMenuItem(id: "p.github", glyph: .prOpen, glyphMuted: false, title: "GitHub", selected: provider == "github", action: { provider = "github" }),
            ]),
        ]
    }

    private func clearFilters() {
        state = "open"; author = "anyone"; draft = "all"; review = "all"; project = "all"
        involvement = "all"; checks = "all"; label = "any"
    }

    private var authors: [String] { Array(Set((result?.items ?? []).map(\.pr.author))).sorted() }
    private var prLabels: [String] { Array(Set((result?.items ?? []).flatMap(\.labels))).sorted() }

    /// Involvement T3 : "reviewing" = revue demandée au login gh, "authored" = PR ouverte par lui.
    static func involvementMatches(_ v: String, _ p: AggregatedPullRequest, viewer: String?) -> Bool {
        switch v {
        case "reviewing": return viewer.map { p.reviewRequests.contains($0) } ?? false
        case "authored": return viewer.map { p.pr.author == $0 } ?? false
        default: return true
        }
    }

    @ViewBuilder private var content: some View {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !hasProjects {
            AUEmptyState(title: "No pull requests", message: "Pull requests from every project\nin this workspace appear here.",
                         actionTitle: "Add project", action: onAddProject) { AUPullRequestIllustration() }
        } else if let r = result, !r.ghAvailable {
            AUEmptyState(title: "GitHub CLI not found", message: "Install gh and run `gh auth login`,\nthen check again.",
                         actionTitle: "Check again", action: { reload() }) { AUPullRequestIllustration() }
        } else if result == nil, let error {
            AUEmptyState(title: "Could not load pull requests", message: error,
                         actionTitle: "Retry", action: { reload() }) { AUPullRequestIllustration() }
        } else if result == nil {
            // Vrai premier chargement (rien en cache pour cette liste) : squelette.
            ActivitySkeletonList()
        } else if items.isEmpty && !trimmed.isEmpty {
            // T3 : "Nothing matches “q”" + Clear search / Check again.
            AUEmptyState(title: "Nothing matches “\(trimmed)”",
                         message: "The hosts were searched for it. Try fewer words, or search by number, author or branch.",
                         actionTitle: "Check again", action: { reload() },
                         secondaryTitle: "Clear search", secondaryAction: { query = "" }) { AUPullRequestIllustration() }
        } else if items.isEmpty && filtersActive {
            AUEmptyState(title: "No pull requests match", message: "Nothing matches these filters.",
                         actionTitle: "Check again", action: { reload() },
                         secondaryTitle: "Clear filters", secondaryAction: clearFilters) { AUPullRequestIllustration() }
        } else if items.isEmpty {
            AUEmptyState(title: "No pull requests", message: "Pull requests from every project\nin this workspace appear here.",
                         actionTitle: "Check again", action: { reload() }) { AUPullRequestIllustration() }
        } else {
            list
        }
    }

    private func open(_ p: AggregatedPullRequest) {
        selectedRow = p.id
        if let onOpen { onOpen(p) } else { selected = p }
    }

    /// Survol : le détail est lu en fond après 180 ms (l'ouverture qui suit est immédiate).
    private func hovering(_ p: AggregatedPullRequest, _ inside: Bool) {
        hoverPrefetch?.cancel()
        guard inside else { return }
        hoverPrefetch = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            store.prefetchPullRequestDetail(projectId: p.projectId, number: p.pr.number)
        }
    }

    private var list: some View {
        let rows = items
        // Les 8 dernières lignes demandent la page suivante dès qu'elles apparaissent.
        let prefetchIds = Set(rows.suffix(activityPrefetchRows).map(\.id))
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if let refreshError {
                        ActivityStaleBanner(message: "Showing the last list. Refresh failed: \(refreshError)") { reload() }
                    }
                    ForEach(rows) { p in
                        PullRequestActivityRow(item: p, busy: busyRow == p.id, selected: selectedRow == p.id,
                                               onSpeedAction: { speedAction(p, $0) },
                                               sweeping: sweepKeys.contains(p.id), sweepOrigin: sweepOrigin == p.id,
                                               onCloseDrag: { closeSweep(from: p, at: $0) },
                                               onHover: { hovering(p, $0) })
                            .id(p.id)
                            .background(GeometryReader { g in
                                Color.clear.preference(key: PRRowFramesKey.self, value: [p.id: g.frame(in: .named("prList"))])
                            })
                            .onTapGesture { open(p) }
                            .onAppear { if prefetchIds.contains(p.id) { loadMore() } }
                            .accessibilityElement(children: .contain)
                            .accessibilityAddTraits(selectedRow == p.id ? [.isButton, .isSelected] : .isButton)
                            .accessibilityLabel("\(p.pr.title), #\(p.pr.number), \(p.projectName)")
                            .accessibilityAction { open(p) }
                            .contextMenu {
                                Button("Open on GitHub") { if let u = URL(string: p.pr.url) { openURL(u) } }
                                Button("Copy link") { forgeCopy(p.pr.url) }
                                Button("Copy checkout command") { forgeCopy("gh pr checkout \(p.pr.number)") }
                            }
                    }
                    if let phase = footerPhase {
                        AUListFooter(phase: phase, noun: "pull requests", token: shownLimit, onVisible: loadMore,
                                     onRetry: { loadMoreError = nil; reload() })
                    }
                }
                .padding(.bottom, 48)
            }
            .coordinateSpace(name: "prList")
            .onPreferenceChange(PRRowFramesKey.self) { rowFrames = $0 }
            .scrollIndicators(.never)
            .focusable()
            .focusEffectDisabled()
            .focused($listFocused)
            .onKeyPress(.downArrow) { moveSelection(1, rows, proxy) }
            .onKeyPress(.upArrow) { moveSelection(-1, rows, proxy) }
            .onKeyPress(.return) {
                guard let id = selectedRow, let p = rows.first(where: { $0.id == id }) else { return .ignored }
                open(p)
                return .handled
            }
            // T3 "Pull request scope" : portée compacte dans le titre une fois la liste défilée.
            .onScrollGeometryChange(for: Bool.self) { g in g.contentOffset.y > 24 } action: { _, v in
                PullRequestScopeState.shared.compact = v
            }
            .onDisappear { PullRequestScopeState.shared.compact = false }
        }
    }

    private func moveSelection(_ step: Int, _ rows: [AggregatedPullRequest], _ proxy: ScrollViewProxy) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        let i = rows.firstIndex { $0.id == selectedRow }.map { max(0, min(rows.count - 1, $0 + step)) } ?? 0
        selectedRow = rows[i].id
        proxy.scrollTo(rows[i].id)
        if i >= rows.count - activityPrefetchRows { loadMore() }
        store.prefetchPullRequestDetail(projectId: rows[i].projectId, number: rows[i].pr.number)
        return .handled
    }

    /// T3 : appui sur Close puis glisser sur les lignes voisines ; au relâché, toutes les lignes balayées sont fermées.
    private func closeSweep(from origin: AggregatedPullRequest, at location: CGPoint?) {
        guard let location else {
            let batch = items.filter { sweepKeys.contains($0.id) }
            sweepOrigin = nil
            sweepKeys = []
            if batch.count > 1 { closeBatch(batch) }
            return
        }
        if sweepOrigin == nil { sweepOrigin = origin.id; sweepKeys = [origin.id] }
        guard let hit = rowFrames.first(where: { $0.value.minY <= location.y && location.y < $0.value.maxY })?.key,
              let a = items.firstIndex(where: { $0.id == origin.id }), let b = items.firstIndex(where: { $0.id == hit }) else { return }
        sweepKeys = items[min(a, b)...max(a, b)].filter { $0.pr.state.uppercased() == "OPEN" }.map(\.id)
    }

    private func closeBatch(_ batch: [AggregatedPullRequest]) {
        Task {
            var closed: [String] = []
            var failure: String?
            for p in batch {
                busyRow = p.id
                do {
                    _ = try await store.performForgeAction(projectId: p.projectId, number: p.pr.number, .prClose(), confirmed: true)
                    closed.append("#\(p.pr.number)")
                } catch {
                    failure = "Could not close #\(p.pr.number): \(error.localizedDescription)"
                }
            }
            busyRow = nil
            banner = failure.map { ($0, true) } ?? ("Closed " + closed.joined(separator: ", "), false)
            reload()
        }
    }

    /// Cache disque d'abord (premier rendu sans réseau), puis lecture du démon ; la liste est
    /// remplacée ligne à ligne (identifiants stables), sans repasser par un état vide.
    private func load() async {
        let st = state, lim = limit, key = "\(state)|\(limit)"
        ActivityTiming.start("pull-requests")
        let sessionKey = store.activitySessionKey("pull-requests", state: st)
        // Pages déjà déroulées pendant la session : même nombre de lignes, revalidé à cette limite.
        if shownKey?.hasPrefix("\(st)|") != true,
           let s = ActivityListSession.recall(AggregatedList<AggregatedPullRequest>.self, key: sessionKey, beyond: lim) {
            result = s.value
            shownKey = "\(st)|\(s.limit)"
            error = nil
            loadMoreError = nil
            limit = s.limit
            return
        }
        let paging = shownKey?.hasPrefix("\(st)|") == true && lim > shownLimit
        if shownKey != key, !paging, let c = store.cachedAllPullRequests(state: st, limit: lim) {
            result = c.list
            shownKey = key
            savedAt = c.savedAt
            error = nil
            ActivityTiming.mark("pull-requests", "first_row", source: "cache", rows: c.list.items.count)
        } else if shownKey?.hasPrefix("\(st)|") != true {
            // Autre état sans cache : l'ancienne liste ne correspond plus, squelette.
            result = nil
            shownKey = nil
        }
        loading = true
        do {
            let r = try await store.fetchAllPullRequests(state: st, limit: lim)
            guard !Task.isCancelled else { return }
            ActivityListSession.remember(r, key: sessionKey, limit: lim)
            loadMoreError = nil
            if result?.items == r.items { result = r } else { withAnimation(.easeOut(duration: 0.18)) { result = r } }
            shownKey = key
            savedAt = Date()
            error = nil
            refreshError = nil
            loading = false
            ActivityTiming.mark("pull-requests", "first_row", source: "network", rows: r.items.count)
            ActivityTiming.mark("pull-requests", "full_list", source: "network", rows: r.items.count)
            if selected == nil, let n = ActivityRoute.take(.pullRequest) ?? ProcessInfo.processInfo.environment["FONDATION_ACTIVITY_OPEN"].flatMap(UInt64.init) {
                selected = result?.items.first { $0.pr.number == n }
            }
        } catch {
            // Requête annulée par un changement de filtre : la suivante prend le relais.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            loading = false
            if paging { loadMoreError = error.localizedDescription }
            else if result != nil { refreshError = error.localizedDescription } else { self.error = error.localizedDescription }
        }
    }
}

/// Barre de 44 pt du détail (le shell ne dessine plus d'en-tête sur ces pages).
struct ActivityDetailHeader: View {
    @Environment(\.colorScheme) private var scheme
    var slots: ActivityHeaderSlots
    let title: String
    var body: some View {
        HStack(spacing: 10) {
            slots.leading
            Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
            Spacer(minLength: 0)
            slots.trailing
        }
        .padding(.leading, 20).padding(.trailing, 12)
        .frame(height: ALC.bar)
    }
}

enum PullRequestSpeedAction { case merge, close, ready, reopen }

struct PullRequestActivityRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: AggregatedPullRequest
    var busy = false
    var selected = false
    var onSpeedAction: ((PullRequestSpeedAction) -> Void)?
    var sweeping = false
    var sweepOrigin = false
    /// Position du glisser depuis Close (espace "prList"), `nil` au relâché.
    var onCloseDrag: ((CGPoint?) -> Void)?
    var onHover: ((Bool) -> Void)?
    @State private var hover = false
    /// Largeur de la ligne : les puces checks / revue partent sous 640 puis 500 pt.
    @State private var width: CGFloat = 900

    var body: some View {
        let pr = item.pr
        let actions = !busy && (hover || sweepOrigin) && onSpeedAction != nil
        HStack(alignment: .top, spacing: 12) {
            ActivityStatusIcon(status: .pullRequest(pr)).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                ActivityRowTitle(title: pr.title)
                ActivityMetaLine(projectName: item.projectName, number: pr.number, author: pr.author,
                                 updatedAt: pr.updatedAt, labels: item.labels)
                    .help("\(pr.headRef) → \(pr.baseRef)")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ZStack(alignment: .trailing) {
                stateCluster.opacity(actions || busy ? 0 : 1)
                if busy {
                    ProgressView().controlSize(.small)
                } else if actions, let onSpeedAction {
                    speedButtons(onSpeedAction)
                }
            }
            .frame(height: 40)
            .fixedSize(horizontal: true, vertical: false)
        }
        .modifier(ActivityRowChrome(hover: hover, selected: selected, danger: sweeping))
        .onHover { hover = $0; onHover?($0) }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// Checks, revue et taille du diff ; les puces partent d'abord si la place manque.
    @ViewBuilder private var stateCluster: some View {
        HStack(spacing: 6) {
            if width >= 500 { checksChip }
            if width >= 640 { reviewChip }
            diffStat
        }
    }

    @ViewBuilder private var checksChip: some View {
        switch item.checks {
        case "passing": ActivityStateChip(glyph: .check, title: "Checks", tint: T3.done).help("Checks passing")
        case "failing": ActivityStateChip(glyph: .x, title: "Failing", tint: T3.removed).help("Checks failing")
        case "pending": ActivityStateChip(glyph: .clock, title: "Pending", tint: T3.hex(0xE3B341)).help("Checks running")
        default: EmptyView()
        }
    }

    @ViewBuilder private var reviewChip: some View {
        if !item.pr.isDraft {
            switch item.pr.reviewDecision ?? "" {
            case "APPROVED": ActivityStateChip(glyph: .circleCheck, title: "Approved", tint: T3.done)
            case "CHANGES_REQUESTED": ActivityStateChip(glyph: .circleX, title: "Changes", tint: T3.removed).help("Changes requested")
            case "REVIEW_REQUIRED": ActivityStateChip(glyph: .user, title: "Review", tint: T3.hex(0xE3B341)).help("Review required")
            default: EmptyView()
            }
        }
    }

    private var diffStat: some View {
        HStack(spacing: 4) {
            Text("+\(item.pr.additions)").foregroundStyle(T3.added.opacity(0.85))
            Text("−\(item.pr.deletions)").foregroundStyle(T3.removed.opacity(0.85))
        }
        .font(.system(size: 11, design: .monospaced))
        .fixedSize()
        .help("\(item.pr.additions) additions, \(item.pr.deletions) deletions")
    }

    @ViewBuilder
    private func speedButtons(_ act: @escaping (PullRequestSpeedAction) -> Void) -> some View {
        let n = item.pr.number
        HStack(spacing: 4) {
            switch item.pr.state.uppercased() {
            case "OPEN":
                if item.pr.isDraft {
                    speed("Ready for review", glyph: .check) { act(.ready) }
                } else {
                    speed("Merge #\(n)", glyph: .merge) { act(.merge) }
                }
                speed("Close #\(n)", glyph: .x, help: onCloseDrag == nil ? nil : "Close immediately, or drag across rows to close several") {
                    if !sweepOrigin { act(.close) }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("prList"))
                    .onChanged { onCloseDrag?($0.location) }
                    .onEnded { _ in onCloseDrag?(nil) })
            case "CLOSED":
                speed("Reopen", glyph: .refresh) { act(.reopen) }
            default:
                EmptyView()
            }
        }
    }

    private func speed(_ title: String, glyph: AUGlyph, help: String? = nil, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                AUIcon(glyph: glyph, size: 12, color: AU.muted(scheme))
                Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(AU.fg(scheme))
            }
            .padding(.horizontal, 8).frame(height: 24)
            .modifier(AUControlChrome(radius: 6))
        }
        .buttonStyle(.plain)
        .help(help ?? title)
        .accessibilityLabel(title)
    }
}

// ── /issues ──

struct IssuesPage: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @Bindable var store: FondationStoreViewModel
    var onAddProject: () -> Void = {}
    var onOpen: ((AggregatedIssue) -> Void)?
    /// Boutons du shell posés dans la barre unique (barre latérale, panneau droit).
    var headerSlots = ActivityHeaderSlots()
    /// "Start thread from issue" depuis le détail (nil : bouton masqué).
    var onStartThread: ((AggregatedIssue) -> Void)?

    @State private var selected: AggregatedIssue?
    @State private var result: AggregatedList<AggregatedIssue>?
    /// État et limite de la liste affichée ("open|30").
    @State private var shownKey: String?
    @State private var limit = activityFirstPage
    @State private var loading = false
    /// Échec de la page suivante : la liste reste, le pied propose « Retry ».
    @State private var loadMoreError: String?
    @State private var error: String?
    @State private var refreshError: String?
    @State private var savedAt: Date?
    @State private var nonce = 0
    @State private var selectedRow: String?
    @State private var hoverPrefetch: Task<Void, Never>?
    @FocusState private var listFocused: Bool
    @State private var query = ProcessInfo.processInfo.environment["FONDATION_ACTIVITY_QUERY"] ?? ""
    @State private var openMenu: String?
    @State private var askViewName = false
    /// Projets masqués (T3 hideProjects), séparés par des virgules.
    @AppStorage("activity.issues.hidden") private var hiddenRaw = ""
    @AppStorage("activity.issues.sort") private var sort = "updated"
    @AppStorage("activity.issues.state") private var state = "open"
    @AppStorage("activity.issues.project") private var project = "all"
    @AppStorage("activity.issues.label") private var label = "any"
    @AppStorage("activity.issues.involvement") private var involvement = "all"
    @AppStorage("activity.issues.author") private var author = "anyone"
    @AppStorage("activity.issues.views") private var viewsRaw = "[]"

    private var filtersActive: Bool { state != "open" || project != "all" || label != "any" || author != "anyone" || involvement != "all" }

    private var items: [AggregatedIssue] {
        let q = AUQuery(query)
        var seen = Set<String>()
        var list = (result?.items ?? []).filter { i in
            seen.insert(i.id).inserted
                && !hiddenProjects.contains(i.projectId)
                && (project == "all" || i.projectId == project)
                && (label == "any" || i.issue.labels.contains(label))
                && Self.involvementMatches(involvement, i, viewer: result?.viewer)
                && (author == "anyone" || i.issue.author == author)
                && q.matches([i.issue.title, "#\(i.issue.number)", i.issue.author, i.projectName], labels: i.issue.labels)
        }
        if sort == "newest" {
            list.sort { $0.issue.number > $1.issue.number }
        } else {
            list.sort { activityDate($0.issue.updatedAt) > activityDate($1.issue.updatedAt) }
        }
        return list
    }

    private var hiddenProjects: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }
    /// T3 "Every project is hidden" : tous les projets du workspace sont masqués.
    private var everyProjectHidden: Bool {
        let ids = (store.shell?.projects ?? []).map(\.id)
        return !ids.isEmpty && ids.allSatisfy { hiddenProjects.contains($0) }
    }
    private func hide(_ projectId: String) {
        hiddenRaw = (hiddenProjects.union([projectId])).sorted().joined(separator: ",")
    }

    private var labels: [String] { Array(Set((result?.items ?? []).flatMap(\.issue.labels))).sorted() }
    private var authors: [String] { Array(Set((result?.items ?? []).map(\.issue.author))).sorted() }
    static let involvementLabels = ["all": "All", "assigned": "Assigned to me", "authored": "Opened by me", "mentioned": "Mentioning me"]

    /// Involvement T3 des issues : assignée au login gh, ouverte par lui, ou le mentionne.
    static func involvementMatches(_ v: String, _ i: AggregatedIssue, viewer: String?) -> Bool {
        switch v {
        case "assigned": return viewer.map { i.assignees.contains($0) } ?? false
        case "authored": return viewer.map { i.issue.author == $0 } ?? false
        case "mentioned": return i.mentionsViewer
        default: return true
        }
    }

    /// Aucun projet lisible sur un tracker (pas de projet, gh absent, ou tous en erreur).
    private var noTrackers: Bool {
        if store.shell?.projects.isEmpty ?? true { return true }
        guard let r = result else { return false }
        if !r.ghAvailable { return true }
        return r.items.isEmpty && r.errors.count >= r.projectsScanned
    }

    var body: some View {
        Group {
            if let sel = selected {
                VStack(spacing: 0) {
                    ActivityDetailHeader(slots: headerSlots, title: "Issues")
                    IssueDetailPage(store: store, item: sel, onBack: { selected = nil },
                                    onStartThread: onStartThread, onChanged: { reload() })
                }
            } else {
                listBody
            }
        }
        .task(id: ActivityLoadKey(state: state, limit: limit, nonce: nonce)) { await load() }
        .onChange(of: state) { limit = activityFirstPage; loadMoreError = nil }
    }

    private func reload() { nonce += 1 }

    /// Limite de la liste affichée ("open|60" : 60), 0 avant la première liste.
    private var shownLimit: Int { shownKey.flatMap { $0.split(separator: "|").last.flatMap { Int($0) } } ?? 0 }
    /// L'hôte a rendu une page pleine : il en reste sans doute une autre.
    private var hasMore: Bool { shownLimit > 0 && (result?.items.count ?? 0) >= shownLimit }
    /// Lecture de la page suivante en cours (une seule à la fois).
    private var pagingMore: Bool { loading && shownLimit > 0 && limit > shownLimit }

    /// Défilement infini : demande la page suivante (lignes proches de la fin, pied visible, flèche bas).
    private func loadMore() {
        guard result != nil, hasMore, !pagingMore, loadMoreError == nil else { return }
        limit = shownLimit + activityPageStep
    }

    private var footerPhase: AUListFooter.Phase? {
        if loadMoreError != nil { return .failed }
        if hasMore || pagingMore { return .loading }
        return items.isEmpty ? nil : .end
    }

    private func toggle(_ id: String) { openMenu = openMenu == id ? nil : id }

    private var listBody: some View {
        VStack(spacing: 0) {
            headerBar
            content
                .padding(.top, 8)
                .frame(maxWidth: AU.maxColumn)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(T3.canvas(scheme))
        .auMenuHost(open: $openMenu, menus: menus)
        .onAppear { openMenu = auDebugMenu() }
        .modifier(AUSaveViewAlert(isPresented: $askViewName, raw: $viewsRaw, current: {
            ["sort": sort, "state": state, "project": project, "label": label, "author": author]
        }))
    }

    private var sortTitle: String { sort == "newest" ? "Newest" : "Recently updated" }

    /// Titre, recherche et contrôles sur une seule barre de 52 pt ; fenêtre étroite : menu "…".
    private var headerBar: some View {
        ActivityHeaderBar(slots: headerSlots) {
            MainPageTitle(title: "Issues", isPullRequests: false)
        } search: {
            AUSearchField(placeholder: "Search issues, or label:bug", text: $query, autofocus: false, height: ALC.control, fontSize: 13)
        } controls: {
            ActivityControlGroup {
                ActivityGroupButton(glyph: .sort, title: "Sort", axLabel: "Sort issues: \(sortTitle)") { toggle("sort") }
                    .auMenuAnchor("sort")
                ActivityGroupButton(glyph: .filter, title: "Filters", badge: filtersActive) { toggle("filters") }
                    .auMenuAnchor("filters")
                ActivityGroupButton(glyph: .bookmark, title: "Views", chevron: true, axLabel: "Saved issue views") { toggle("views") }
                    .auMenuAnchor("views")
                ActivityGroupButton(glyph: .plug, title: "All", chevron: true, axLabel: "Filter by tracker: All") { toggle("tracker") }
                    .auMenuAnchor("tracker")
                    .help("Filter by tracker: All")
            }
            refreshButton
        } compactControls: {
            ActivityIconButton(glyph: .moreHorizontal, axLabel: "More list controls") { toggle("more") }
                .auMenuAnchor("more").auMenuAnchor("sort").auMenuAnchor("filters").auMenuAnchor("views").auMenuAnchor("tracker")
                .overlay(alignment: .topTrailing) {
                    if filtersActive { Circle().fill(AU.blue).frame(width: 6, height: 6).offset(x: 1, y: -1) }
                }
            refreshButton
        }
    }

    private var refreshButton: some View {
        ActivityIconButton(glyph: .refresh, spinning: loading, axLabel: "Refresh issues") { reload() }
            .keyboardShortcut("r", modifiers: .command)
            .help(refreshHelp)
    }

    private var refreshHelp: String {
        var lines = ["Refresh issues"]
        if let savedAt { lines.append("Updated \(savedAt.formatted(.relative(presentation: .named)))") }
        lines += (result?.errors ?? []).map { "\($0.projectName): \($0.message)" }
        return lines.joined(separator: "\n")
    }

    private func later(_ id: String) -> () -> Void { { DispatchQueue.main.async { openMenu = id } } }

    private func clearFilters() { state = "open"; project = "all"; label = "any"; author = "anyone"; involvement = "all" }

    private var menus: [AUMenuSpec] {
        let projects = store.shell?.projects ?? []
        let projectName = project == "all" ? "All projects" : (projects.first { $0.id == project }?.name ?? project)
        let stateLabels = ["open": "Open", "closed": "Closed", "all": "All"]
        return [
            AUMenuSpec(id: "more", alignTrailing: true, items: [
                AUMenuItem(id: "m.sort", glyph: .sort, title: "Sort", value: sortTitle, action: later("sort")),
                AUMenuItem(id: "m.filters", glyph: .filter, title: "Filters", value: filtersActive ? "On" : nil, action: later("filters")),
                AUMenuItem(id: "m.views", glyph: .bookmark, title: "Views", action: later("views")),
                AUMenuItem(id: "m.tracker", glyph: .plug, title: "Tracker", value: "All", action: later("tracker")),
            ]),
            AUMenuSpec(id: "tracker", alignTrailing: true, items: [
                AUMenuItem(id: "t.all", glyph: .plug, glyphMuted: false, title: "All", selected: true, action: {}),
                AUMenuItem(id: "t.github", glyph: .circleDot, glyphMuted: false, title: "GitHub", selected: false, action: {}),
            ]),
            AUMenuSpec(id: "sort", alignTrailing: true, items: [
                AUMenuItem(id: "s.updated", glyph: .clock, glyphMuted: false, title: "Recently updated", selected: sort != "newest", action: { sort = "updated" }),
                AUMenuItem(id: "s.newest", glyph: .calendarDown, glyphMuted: false, title: "Newest", selected: sort == "newest", action: { sort = "newest" }),
            ]),
            AUMenuSpec(id: "filters", alignTrailing: true, items: [
                AUMenuItem(id: "f.state", glyph: .circleDot, title: "State", value: stateLabels[state] ?? state,
                           submenu: auChoice("State", options: [("open", "Open"), ("closed", "Closed"), ("all", "All")],
                                             glyphs: ["open": .circleDot, "closed": .circleCheck, "all": .layers], value: $state)),
                AUMenuItem(id: "f.involvement", glyph: .users, title: "Involvement", value: Self.involvementLabels[involvement] ?? "All",
                           submenu: auChoice("Involvement", options: [("all", "All"), ("assigned", "Assigned to me"), ("authored", "Opened by me"), ("mentioned", "Mentioning me")],
                                             glyphs: ["all": .layers, "assigned": .userRound, "authored": .user, "mentioned": .users], value: $involvement)),
                AUMenuItem(id: "f.projects", glyph: .folderGit, title: "Projects", value: projectName,
                           submenu: auChoice("Projects", options: [("all", "All projects")] + projects.map { ($0.id, $0.name) }, defaultGlyph: .folderGit, value: $project)),
                AUMenuItem(id: "f.labels", glyph: .tag, title: "Labels", value: label == "any" ? "Any" : label, separatorBefore: true,
                           submenu: auChoice("Labels", options: [("any", "Any")] + labels.map { ($0, $0) }, defaultGlyph: .tag, value: $label)),
                AUMenuItem(id: "f.author", glyph: .userRound, title: "Author", value: author == "anyone" ? "Anyone" : author,
                           submenu: auChoice("Author", options: [("anyone", "Anyone")] + authors.map { ($0, $0) }, defaultGlyph: .userRound, value: $author)),
            ] + (filtersActive ? [AUMenuItem(id: "f.clear", glyph: .x, title: "Clear filters", separatorBefore: true, action: clearFilters)] : [])),
            AUMenuSpec(id: "views", alignTrailing: true, items: auViewsItems(raw: $viewsRaw, askName: { askViewName = true }, apply: { v in
                sort = v["sort"] ?? sort; state = v["state"] ?? state; project = v["project"] ?? project
                label = v["label"] ?? label; author = v["author"] ?? author
            })),
        ]
    }

    @ViewBuilder private var content: some View {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if everyProjectHidden {
            AUEmptyState(title: "Every project is hidden", message: "",
                         actionTitle: "Show all projects", action: { hiddenRaw = "" }) { AUStackedIcon(glyph: .circleDot) }
        } else if noTrackers {
            AUEmptyState(title: "No trackers to read", message: "Add a project whose remote is on a supported tracker.") {
                AUStackedIcon(glyph: .circleDot)
            }
        } else if result == nil, let error {
            AUEmptyState(title: "Could not load issues", message: error, actionTitle: "Retry", action: { reload() }) { AUStackedIcon(glyph: .circleDot) }
        } else if result == nil {
            // Vrai premier chargement (rien en cache pour cette liste) : squelette.
            ActivitySkeletonList()
        } else if items.isEmpty && !trimmed.isEmpty {
            AUEmptyState(title: "Nothing matches “\(trimmed)”", message: "Try fewer words, or search by number, author or label:name.",
                         actionTitle: "Check again", action: { reload() },
                         secondaryTitle: "Clear search", secondaryAction: { query = "" }) { AUStackedIcon(glyph: .circleDot) }
        } else if items.isEmpty && filtersActive {
            AUEmptyState(title: "No issues match", message: "Nothing matches these filters.",
                         actionTitle: "Check again", action: { reload() },
                         secondaryTitle: "Clear filters", secondaryAction: clearFilters) { AUStackedIcon(glyph: .circleDot) }
        } else if items.isEmpty {
            AUEmptyState(title: "No open issues", message: "Issues from every project in this workspace appear here.",
                         actionTitle: "Check again", action: { reload() }) { AUStackedIcon(glyph: .circleDot) }
        } else {
            list
        }
    }

    private func open(_ i: AggregatedIssue) {
        selectedRow = i.id
        if let onOpen { onOpen(i) } else { selected = i }
    }

    /// Survol : le détail est lu en fond après 180 ms (l'ouverture qui suit est immédiate).
    private func hovering(_ i: AggregatedIssue, _ inside: Bool) {
        hoverPrefetch?.cancel()
        guard inside else { return }
        hoverPrefetch = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            store.prefetchIssueDetail(projectId: i.projectId, number: i.issue.number)
        }
    }

    private var list: some View {
        let rows = items
        // Les 8 dernières lignes demandent la page suivante dès qu'elles apparaissent.
        let prefetchIds = Set(rows.suffix(activityPrefetchRows).map(\.id))
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if let refreshError {
                        ActivityStaleBanner(message: "Showing the last list. Refresh failed: \(refreshError)") { reload() }
                    }
                    ForEach(rows) { i in
                        IssueActivityRow(item: i, selected: selectedRow == i.id, onHover: { hovering(i, $0) })
                            .id(i.id)
                            .onTapGesture { open(i) }
                            .onAppear { if prefetchIds.contains(i.id) { loadMore() } }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(selectedRow == i.id ? [.isButton, .isSelected] : .isButton)
                            .accessibilityLabel("\(i.issue.title), #\(i.issue.number), \(i.projectName)")
                            .accessibilityAction { open(i) }
                            .contextMenu {
                                Button("Open on GitHub") { if let u = URL(string: i.issue.url) { openURL(u) } }
                                Button("Copy link") { forgeCopy(i.issue.url) }
                                if let onStartThread { Button("Start thread from issue") { onStartThread(i) } }
                                Divider()
                                Button("Hide \(i.projectName)") { hide(i.projectId) }
                            }
                    }
                    if let phase = footerPhase {
                        AUListFooter(phase: phase, noun: "issues", token: shownLimit, onVisible: loadMore,
                                     onRetry: { loadMoreError = nil; reload() })
                    }
                }
                .padding(.bottom, 48)
            }
            .scrollIndicators(.never)
            .focusable()
            .focusEffectDisabled()
            .focused($listFocused)
            .onKeyPress(.downArrow) { moveSelection(1, rows, proxy) }
            .onKeyPress(.upArrow) { moveSelection(-1, rows, proxy) }
            .onKeyPress(.return) {
                guard let id = selectedRow, let i = rows.first(where: { $0.id == id }) else { return .ignored }
                open(i)
                return .handled
            }
        }
    }

    private func moveSelection(_ step: Int, _ rows: [AggregatedIssue], _ proxy: ScrollViewProxy) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        let n = rows.firstIndex { $0.id == selectedRow }.map { max(0, min(rows.count - 1, $0 + step)) } ?? 0
        selectedRow = rows[n].id
        proxy.scrollTo(rows[n].id)
        if n >= rows.count - activityPrefetchRows { loadMore() }
        store.prefetchIssueDetail(projectId: rows[n].projectId, number: rows[n].issue.number)
        return .handled
    }

    /// Cache disque d'abord (premier rendu sans réseau), puis lecture du démon ; la liste est
    /// remplacée ligne à ligne (identifiants stables), sans repasser par un état vide.
    private func load() async {
        let st = state, lim = limit, key = "\(state)|\(limit)"
        ActivityTiming.start("issues")
        let sessionKey = store.activitySessionKey("issues", state: st)
        // Pages déjà déroulées pendant la session : même nombre de lignes, revalidé à cette limite.
        if shownKey?.hasPrefix("\(st)|") != true,
           let s = ActivityListSession.recall(AggregatedList<AggregatedIssue>.self, key: sessionKey, beyond: lim) {
            result = s.value
            shownKey = "\(st)|\(s.limit)"
            error = nil
            loadMoreError = nil
            limit = s.limit
            return
        }
        let paging = shownKey?.hasPrefix("\(st)|") == true && lim > shownLimit
        if shownKey != key, !paging, let c = store.cachedAllIssues(state: st, limit: lim) {
            result = c.list
            shownKey = key
            savedAt = c.savedAt
            error = nil
            ActivityTiming.mark("issues", "first_row", source: "cache", rows: c.list.items.count)
        } else if shownKey?.hasPrefix("\(st)|") != true {
            result = nil
            shownKey = nil
        }
        loading = true
        do {
            let r = try await store.fetchAllIssues(state: st, limit: lim)
            guard !Task.isCancelled else { return }
            ActivityListSession.remember(r, key: sessionKey, limit: lim)
            loadMoreError = nil
            if result?.items == r.items { result = r } else { withAnimation(.easeOut(duration: 0.18)) { result = r } }
            shownKey = key
            savedAt = Date()
            error = nil
            refreshError = nil
            loading = false
            ActivityTiming.mark("issues", "first_row", source: "network", rows: r.items.count)
            ActivityTiming.mark("issues", "full_list", source: "network", rows: r.items.count)
            if selected == nil, let n = ActivityRoute.take(.issue) ?? ProcessInfo.processInfo.environment["FONDATION_ACTIVITY_OPEN"].flatMap(UInt64.init) {
                selected = result?.items.first { $0.issue.number == n }
            }
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            loading = false
            if paging { loadMoreError = error.localizedDescription }
            else if result != nil { refreshError = error.localizedDescription } else { self.error = error.localizedDescription }
        }
    }
}

struct IssueActivityRow: View {
    let item: AggregatedIssue
    var selected = false
    var onHover: ((Bool) -> Void)?
    @State private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ActivityStatusIcon(status: .issue(item.issue.state)).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                ActivityRowTitle(title: item.issue.title)
                ActivityMetaLine(projectName: item.projectName, number: item.issue.number, author: item.issue.author,
                                 updatedAt: item.issue.updatedAt, labels: item.issue.labels)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(ActivityRowChrome(hover: hover, selected: selected))
        .onHover { hover = $0; onHover?($0) }
    }
}

// ── /usage ──

/// Onglets segmentés de l'en-tête Usage (fond blanc 4,4 %, onglet actif blanc 7,9 %).
struct AUSegmented: View {
    @Environment(\.colorScheme) private var scheme
    let options: [(String, String)]
    @Binding var value: String
    /// Interrupteur Cost / Tokens / Limits : capsule Liquid Glass sur macOS 26 (comme l'iPhone).
    var glass = false
    @Namespace private var ns

    var body: some View {
        if glass, #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 0) { glassRow }
        } else {
            plainRow
        }
    }

    private var plainRow: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { opt in
                let on = opt.0 == value
                Button {
                    withAnimation(.spring(duration: 0.25, bounce: 0.15)) { value = opt.0 }
                } label: {
                    Text(opt.1).font(.system(size: 14, weight: .medium))
                        .foregroundStyle(on ? AU.fg(scheme) : AU.muted(scheme))
                        .auLabel(opt.1, size: 14, weight: .medium)
                        .offset(y: -1)
                        .padding(.horizontal, 11)
                        .frame(height: 24)
                        .background {
                            // La sélection glisse d'une option à l'autre.
                            if on {
                                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(scheme == .dark ? Color.white.opacity(0.0792) : AU.card(scheme))
                                    .matchedGeometryEffect(id: "selection", in: ns)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(scheme == .dark ? Color.white.opacity(0.044) : Color.black.opacity(0.05)))
    }

    @available(macOS 26.0, *)
    private var glassRow: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.0) { opt in
                let on = opt.0 == value
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { value = opt.0 }
                } label: {
                    Text(opt.1).font(.system(size: 13, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? AU.fg(scheme) : AU.muted(scheme))
                        .padding(.horizontal, 14)
                        .frame(height: 26)
                        .contentShape(Capsule())
                        .background {
                            if on {
                                Capsule().fill(Color.primary.opacity(0.06))
                                    .glassEffect(.regular.interactive(), in: Capsule())
                                    .matchedGeometryEffect(id: "seg", in: ns)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(opt.1)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(3)
        .glassEffect(.regular, in: Capsule())
    }
}

/// Bouton fantôme 28x28 (refresh / fermer de l'en-tête Usage).
struct AUGhostIconButton: View {
    @Environment(\.colorScheme) private var scheme
    let glyph: AUGlyph
    var size: CGFloat = 14
    var axLabel: String = ""
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            AUIcon(glyph: glyph, size: size, color: AU.muted(scheme))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? T3.fg(scheme).opacity(0.06) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(axLabel)
    }
}

struct UsagePage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel

    @State private var report: UsageReport?
    @State private var loading = false
    @State private var error: String?
    /// Premier balayage des journaux d'agents (rapport `pending`) : fichiers et octets lus.
    @State private var scan: UsageScanProgress?
    @State private var openMenu: String?
    @State private var allowClaude = true
    @State private var allowCodex = true
    /// Agents dont la page montre les journaux ("claude,codex"), choisis dans "Show agent usage?".
    @AppStorage("activity.usage.agentSources") private var agentSourcesRaw = "claude,codex"
    /// Fenêtre d'un modèle (clic sur une ligne de "Breakdown") et "Custom model prices".
    @State private var modelDialog: ModelUsage?
    @State private var pricesOpen = ProcessInfo.processInfo.environment["FONDATION_USAGE_PRICES"] == "1"
    @State private var pricesPrefill: String?
    @AppStorage("activity.usage.days") private var days = 30
    /// Même clé que la case de l'onboarding "Also show my usage stats from these agents".
    @AppStorage("onboarding.usageStatsFromAgents") private var includeAgents = true
    /// Réponse à "Show agent usage?" : "" (pas encore demandé), "allowed", "denied".
    @AppStorage("activity.usage.agentConsent") private var consent = ""
    /// "cost", "tokens" ou "limits" (raccourcis c / t / l).
    @AppStorage("activity.usage.tab") private var tab = "limits"
    /// Incrémenté par "Refresh limits" : l'onglet Limits relit sans cache.
    @State private var limitsRevision = 0
    @AppStorage("activity.usage.provider") private var provider = "all"
    /// "model" ou "day".
    @AppStorage("activity.usage.breakdown") private var breakdown = "model"
    /// Simple interface: limits only (gauge, reset, plan). Cost and token charts, periods, the
    /// environment and provider menus are advanced (docs/ui-simplification/PLAN.md 2.5).
    /// The stored tab is kept, so advanced mode reopens where it was.
    @UIModeSetting private var uiMode
    private var advancedUI: Bool { uiMode == .advanced }

    static let periods: [(Int, String)] = [(1, "Past 24h"), (7, "7 days"), (30, "30 days"), (90, "90 days")]

    /// Starts from the last report of the saved period and agent choice, so a reopened sheet
    /// shows it on the first frame (same keys as the @AppStorage properties above).
    init(store: FondationStoreViewModel) {
        _store = Bindable(store)
        let d = UserDefaults.standard
        Self.enableAgentUsageOnce(d)
        let days = d.object(forKey: "activity.usage.days") as? Int ?? 30
        let agents = (d.object(forKey: "onboarding.usageStatsFromAgents") as? Bool ?? true)
            && d.string(forKey: "activity.usage.agentConsent") != "denied"
        _report = State(initialValue: Self.memory["\(store.baseURL.absoluteString)#\(days)#\(agents)"])
    }

    private var metric: String { tab == "tokens" ? "tokens" : "cost" }

    /// Clé posée une fois l'usage des agents activé par défaut.
    static let agentDefaultKey = "activity.usage.agentDefaultOn.v1"

    /// Sur le Mac, les journaux lus sont ceux de cet utilisateur, sur sa machine : l'usage Claude Code
    /// et Codex est inclus par défaut. Fait une seule fois (un ancien "Don't allow" ou une case
    /// d'onboarding décochée laissait la page à $0) ; un choix fait ensuite dans la page est gardé.
    static func enableAgentUsageOnce(_ d: UserDefaults) {
        guard !d.bool(forKey: agentDefaultKey) else { return }
        d.set(true, forKey: agentDefaultKey)
        d.set("allowed", forKey: "activity.usage.agentConsent")
        d.set(true, forKey: "onboarding.usageStatsFromAgents")
        let sources = (d.string(forKey: "activity.usage.agentSources") ?? "")
            .split(separator: ",").map(String.init).filter { agentLogSources.contains($0) }
        if sources.isEmpty { d.set("claude,codex", forKey: "activity.usage.agentSources") }
    }

    var body: some View {
        GeometryReader { g in
            let f = g.frame(in: .global)
            // Modale de T3 : 1280 x 960 max, centrée sur la fenêtre (pas sur la zone de contenu).
            let winW = f.maxX, winH = f.maxY
            let w = max(320, min(1280, winW - 80))
            let h = max(240, min(960, winH - 80))
            let x = max(8 - f.minX, (winW - w) / 2 - f.minX)
            let y = max(8, (winH - h) / 2 - f.minY)
            modal
                .frame(width: w, height: h)
                .position(x: x + w / 2, y: y + h / 2)
        }
        .background { shortcuts }
        .auMenuHost(open: $openMenu, menus: menus)
        .overlay { usageDialogs }
        .task {
            // Tests : FONDATION_USAGE_CONSENT=allowed|denied fixe la réponse à "Show agent usage?".
            if let c = ProcessInfo.processInfo.environment["FONDATION_USAGE_CONSENT"] {
                consent = c; includeAgents = c == "allowed"
            }
            // Simple mode shows limits only: the cost report (agent log scan) loads in advanced mode.
            if advancedUI { await load() }
        }
        .onChange(of: advancedUI) { _, on in if on && report == nil { Task { await load() } } }
        .onChange(of: days) { _, _ in Task { await load() } }
        .onChange(of: includeAgents) { _, _ in Task { await load() } }
    }

    private var modal: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(spacing: 0) {
            header
            Rectangle().fill(AU.hairline(scheme)).frame(height: 1)
            bodyContent.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(1)
        .background(shape.fill(T3.canvas(scheme)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(AU.hairline(scheme), lineWidth: 1))
    }

    // MARK: En-tête (fil d'Ariane + onglets)

    private var header: some View {
        HStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Usage").font(.system(size: 14, weight: .medium)).foregroundStyle(advancedUI ? AU.muted(scheme) : AU.fg(scheme))
                    .auLabel("Usage", size: 14, weight: .medium)
                if advancedUI {
                    slash
                    crumb("All environments", id: "env")
                    slash
                    crumb(provider == "all" ? "All providers" : providerLabel(provider), id: "provider")
                }
            }
            .offset(y: -1)
            Spacer(minLength: 12)
            if advancedUI {
            if tab != "limits" {
                AUSegmented(options: Self.periods.map { ("\($0.0)", $0.1) },
                            value: Binding(get: { "\(days)" }, set: { days = Int($0) ?? 30 }))
                    .padding(.trailing, 7.5)
            }
            AUSegmented(options: [("cost", "Cost"), ("tokens", "Tokens"), ("limits", "Limits")], value: $tab, glass: true)
                .help("Cost (c) · Tokens (t) · Limits (l)")
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Usage metric")
            }
            AUGhostIconButton(glyph: .refresh, size: 14, axLabel: shownTab == "limits" ? "Refresh limits" : "Refresh usage") {
                if shownTab == "limits" { limitsRevision += 1 } else { Task { await load() } }
            }
                .help(shownTab == "limits" ? "Refresh limits" : "Refresh usage")
                .opacity(loading ? 0.6 : 1)
                .padding(.leading, 8)
            AUGhostIconButton(glyph: .x, size: 16) {
                NotificationCenter.default.post(name: .fondationCommand, object: "back")
            }
            .padding(.leading, 4)
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .frame(height: 47)
    }

    private var slash: some View {
        Text("/").font(.system(size: 14)).foregroundStyle(AU.muted(scheme)).auLabel("/", size: 14)
    }

    private func crumb(_ title: String, id: String) -> some View {
        Button { openMenu = openMenu == id ? nil : id } label: {
            HStack(spacing: 2) {
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                    .auLabel(title, size: 14, weight: .medium)
                AUIcon(glyph: .chevronDown, size: 14, color: AU.muted(scheme).opacity(0.7))
            }
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .auMenuAnchor(id)
    }

    private var menus: [AUMenuSpec] {
        [
            AUMenuSpec(id: "env", items: [
                AUMenuItem(id: "env.all", glyph: .layers, glyphMuted: false, title: "All environments", checked: true, selected: true, action: {}),
                AUMenuItem(id: "env.local", glyph: .plug, glyphMuted: false, title: "This machine", value: report == nil ? "Scanning…" : "Ready",
                           checked: true, action: {}),
                AUMenuItem(id: "env.prices", glyph: .usagePrice, title: "Model prices", separatorBefore: true,
                           action: { pricesPrefill = nil; pricesOpen = true }),
            ]),
            AUMenuSpec(id: "provider", items: [
                AUMenuItem(id: "prov.all", glyph: .layers, glyphMuted: false, title: "All providers", checked: provider == "all",
                           selected: provider == "all", action: { provider = "all" }),
            ] + providers.enumerated().map { i, p in
                AUMenuItem(id: "prov.\(p)", glyph: .plug, glyphMuted: false, title: providerLabel(p), checked: provider == p,
                           selected: provider == p, separatorBefore: i == 0, action: { provider = p })
            }),
        ]
    }

    /// Tab on screen: the stored one in advanced mode, Limits in simple mode.
    private var shownTab: String { advancedUI ? tab : "limits" }

    /// Raccourcis T3 : c / t / l (onglet), ⌘⇧1..4 (période).
    @ViewBuilder private var shortcuts: some View {
        if advancedUI { shortcutKeys }
    }

    private var shortcutKeys: some View {
        ZStack {
            Button("") { tab = "cost" }.keyboardShortcut("c", modifiers: [])
            Button("") { tab = "tokens" }.keyboardShortcut("t", modifiers: [])
            Button("") { tab = "limits" }.keyboardShortcut("l", modifiers: [])
            ForEach(Array(Self.periods.enumerated()), id: \.offset) { i, p in
                Button("") { days = p.0 }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [.command, .shift])
            }
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }

    // MARK: Filtre provider

    private var providers: [String] { Array(Set((report?.byModel ?? []).map(\.provider))).sorted() }

    private func providerLabel(_ p: String) -> String {
        let fromLogs = (report?.byModel ?? []).contains { $0.provider == p && Self.agentLogSources.contains($0.source) }
        return fromLogs ? UsageProviders.label(p) : p
    }

    /// Sources lues dans les journaux d'agents par le daemon.
    static let agentLogSources: Set<String> = ["claude", "codex"]

    private var allowedSources: Set<String> {
        Set(agentSourcesRaw.split(separator: ",").map(String.init)).intersection(Self.agentLogSources)
    }

    /// Modèle venu d'un journal d'agent autorisé (pas d'un fil Fondation).
    private func isAgentLog(_ m: ModelUsage) -> Bool { allowedSources.contains(m.source) }

    private func models(_ r: UsageReport) -> [ModelUsage] {
        let list = r.byModel.filter { (provider == "all" || $0.provider == provider) && ($0.source == "fondation" || isAgentLog($0)) }
        return list.sorted { metric == "cost" ? $0.costUsd > $1.costUsd : $0.totalTokens > $1.totalTokens }
    }

    /// Agents présents dans le rapport (ordre fixe : Claude Code puis Codex).
    private func chartSources(_ r: UsageReport) -> [String] {
        let present = Set(r.byModel.filter(isAgentLog).map(\.source))
        let wanted = provider == "all" ? present : present.intersection([provider])
        return ["claude", "codex"].filter { wanted.contains($0) }
    }

    /// Les tokens par jour viennent des journaux d'agents (providers "claude" et "codex").
    private var dayTokensApply: Bool { provider == "all" || Self.agentLogSources.contains(provider) }

    /// Montant d'une période pour les agents autorisés (filtre provider compris).
    private func periodAmount(_ sources: [String: SourceAmount]?, fallbackCost: Double, fallbackTokens: UInt64) -> (Double, UInt64) {
        guard let sources else {
            // Ancien daemon : pas de ventilation, tout vient de Claude Code.
            let ok = allowedSources.contains("claude") && (provider == "all" || provider == "claude")
            return ok ? (fallbackCost, fallbackTokens) : (0, 0)
        }
        let keys = sources.keys.filter { allowedSources.contains($0) && (provider == "all" || provider == $0) }
        return keys.reduce((0.0, UInt64(0))) { acc, k in (acc.0 + sources[k]!.costUsd, acc.1 + sources[k]!.totalTokens) }
    }

    private func sourceValue(_ sources: [String: SourceAmount]?, _ src: String, cost: Double, tokens: UInt64) -> Double {
        let a: (Double, UInt64)
        if let s = sources { a = s[src].map { ($0.costUsd, $0.totalTokens) } ?? (0, 0) } else { a = src == "claude" ? (cost, tokens) : (0, 0) }
        return metric == "cost" ? a.0 : Double(a.1)
    }

    // MARK: Contenu

    /// Colonne de contenu de la modale (max-w-5xl, px-6, pt-6, pb-12).
    private func column<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        c()
            .frame(maxWidth: 1024 - 48, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 48)
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var bodyContent: some View {
        if !advancedUI {
            // Simple: each account's limits, read live by the daemon. No consent needed (no logs read).
            ScrollView {
                column { UsageLimitsList(store: store, revision: limitsRevision) }
            }
            .scrollIndicators(.never)
        } else if consent.isEmpty {
            VStack(spacing: 0) {
                column { consentCard.frame(maxWidth: .infinity).frame(height: 544) }
                Spacer(minLength: 0)
            }
        } else if tab == "limits" {
            // Chaque compte Claude, Codex et Antigravity, lu en direct par le daemon (GET /api/usage/limits).
            ScrollView {
                column { UsageLimitsList(store: store, revision: limitsRevision) }
            }
            .scrollIndicators(.never)
        } else if let error {
            ActivityEmptyState(icon: "exclamationmark.triangle", title: "Could not load usage", message: error)
        } else if let r = report {
            ScrollView {
                column {
                    VStack(alignment: .leading, spacing: 32) {
                        hero(r)
                        totalsSection(r)
                        typeBars(r)
                        breakdownTable(r)
                        if !r.byProject.isEmpty && provider == "all" { projectsTable(r) }
                        if let threads = r.byThread, !threads.isEmpty, provider == "all" { threadsTable(threads) }
                        if let s = r.agentScan {
                            Text("Scanned \(s.filesScanned) log files (\(ByteCountFormatter.string(fromByteCount: Int64(s.bytesScanned), countStyle: .file))), \(s.filesCached) from cache. Costs are estimates from public list prices.")
                                .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                        }
                        if days == 1 {
                            Text("Past 24h covers the current UTC day.").font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                        }
                    }
                }
            }
            .scrollIndicators(.never)
        } else {
            VStack(spacing: 8) {
                if let p = scan, p.filesTotal > 0 {
                    ProgressView(value: p.fraction).frame(width: 240)
                    Text("Reading agent logs… \(p.filesDone.formatted()) of \(p.filesTotal.formatted()) files")
                        .font(.system(size: 12)).foregroundStyle(AU.muted(scheme)).monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                    if includeAgents { Text("Reading agent logs…").font(.system(size: 12)).foregroundStyle(AU.muted(scheme)) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// "Show agent usage?" (UsageAgentConsent de T3).
    private var consentCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Show agent usage?").font(.system(size: 20, weight: .semibold)).foregroundStyle(AU.fg(scheme))
                .frame(height: 28)
            Text("Fondation reads these from each agent, system-wide. Pick which agents to allow.")
                .font(.system(size: 14)).foregroundStyle(AU.muted(scheme))
                .auLineHeight(20, fontSize: 14)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 3)
            HStack(spacing: 12) {
                Image(systemName: "asterisk").font(.system(size: 15, weight: .bold)).foregroundStyle(T3.hex(0xD97757))
                    .frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Claude Code").font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                        .offset(y: -1).frame(height: 20)
                    Text("Session logs and token counts").font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                        .offset(y: -0.5).frame(height: 16)
                }
                Spacer(minLength: 8)
                AUSwitch(isOn: $allowClaude)
            }
            .padding(.horizontal, 15)
            .frame(height: 64)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(scheme == .dark ? T3.hex(0x070707) : AU.card(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(scheme == .dark ? Color.white.opacity(0.048) : AU.hairline(scheme), lineWidth: 1))
            .padding(.top, 20)
            HStack(spacing: 12) {
                AgentLogo(id: "codex", label: "Codex", size: 16).frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Codex").font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                        .offset(y: -1).frame(height: 20)
                    Text("Reads its session history.").font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                        .offset(y: -0.5).frame(height: 16)
                }
                Spacer(minLength: 8)
                AUSwitch(isOn: $allowCodex)
            }
            .padding(.horizontal, 15)
            .frame(height: 64)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(scheme == .dark ? T3.hex(0x070707) : AU.card(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(scheme == .dark ? Color.white.opacity(0.048) : AU.hairline(scheme), lineWidth: 1))
            .padding(.top, 8)
            HStack(spacing: 8) {
                Spacer()
                Button {
                    consent = "denied"; includeAgents = false
                } label: {
                    Text("Don't allow").font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                        .auLabel("Don't allow", size: 14, weight: .medium).offset(y: -1)
                        .padding(.horizontal, 12).frame(height: 32)
                        .modifier(AUControlChrome())
                }
                .buttonStyle(.plain)
                Button {
                    consent = "allowed"
                    agentSourcesRaw = [allowClaude ? "claude" : nil, allowCodex ? "codex" : nil].compactMap { $0 }.joined(separator: ",")
                    includeAgents = allowClaude || allowCodex
                    if tab == "limits" { tab = "cost" }
                } label: {
                    Text("Allow").font(.system(size: 14, weight: .medium)).foregroundStyle(.white)
                        .auLabel("Allow", size: 14, weight: .medium).offset(y: -1)
                        .padding(.horizontal, 12).frame(height: 32)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AU.blue))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                                .mask(VStack(spacing: 0) { Rectangle().frame(height: 1); Spacer(minLength: 0) })
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 20)
        }
        .frame(width: 384)
    }

    private var hourly: Bool { days == 1 }

    /// Points du graphique par provider : journaux d'agents (Claude Code, Codex).
    private func chartPoints(_ r: UsageReport) -> [UsagePoint] {
        guard dayTokensApply, includeAgents else { return [] }
        let srcs = chartSources(r).isEmpty ? ["claude"] : chartSources(r)
        if hourly {
            // 24 heures pleines, heures sans activité à zéro.
            let byHour = Dictionary((r.byHour ?? []).map { ($0.hour, $0) }, uniquingKeysWith: { a, _ in a })
            return (0..<24).flatMap { i -> [UsagePoint] in
                let key = Self.hourKey(Int64(r.sinceMs) + Int64(i) * 3_600_000)
                let h = byHour[key]
                return srcs.map { src in
                    UsagePoint(period: key, provider: src,
                               value: sourceValue(h?.sources, src, cost: h?.costUsd ?? 0, tokens: h?.totalTokens ?? 0))
                }
            }
        }
        return r.byDay.flatMap { d in
            srcs.map { UsagePoint(period: d.day, provider: $0, value: sourceValue(d.sources, $0, cost: d.costUsd, tokens: d.totalTokens)) }
        }
    }

    static func hourKey(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }

    /// En-tête de T3 : total à gauche (montant, sessions, part par provider), graphique à droite.
    private func hero(_ r: UsageReport) -> some View {
        let ms = models(r).filter(isAgentLog)
        let cost = ms.reduce(0) { $0 + $1.costUsd }
        let tokens = ms.reduce(UInt64(0)) { $0 + $1.totalTokens }
        let sessions = r.agentScan.map { $0.filesScanned + $0.filesCached } ?? 0
        let sessionText = "\(sessions.formatted()) session\(sessions == 1 ? "" : "s")"
        return HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(metric == "cost" ? Self.usd(cost) : Self.compact(tokens))
                        .font(.system(size: 36, weight: .semibold).monospacedDigit()).foregroundStyle(AU.fg(scheme))
                        .contentTransition(.numericText(value: metric == "cost" ? cost : Double(tokens)))
                        .animation(.spring(duration: 0.25), value: metric == "cost" ? cost : Double(tokens))
                        .frame(height: 40)
                    Text(metric == "cost" ? "\(sessionText) · API estimate" : sessionText)
                        .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Total")
                ForEach(chartSources(r), id: \.self) { src in
                    let sm = ms.filter { $0.source == src }
                    let sc = sm.reduce(0) { $0 + $1.costUsd }
                    let st = sm.reduce(UInt64(0)) { $0 + $1.totalTokens }
                    let share = metric == "cost" ? (cost > 0 ? sc / cost : 0) : (tokens > 0 ? Double(st) / Double(tokens) : 0)
                    if st > 0 {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle().fill(UsageProviders.color(src, scheme)).frame(width: 8, height: 8)
                                if src == "claude" {
                                    Image(systemName: "asterisk").font(.system(size: 11, weight: .bold)).foregroundStyle(T3.hex(0xD97757))
                                }
                                Text(UsageProviders.label(src)).font(.system(size: 14)).foregroundStyle(AU.fg(scheme)).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(metric == "cost" ? Self.usd(sc) : Self.compact(st))
                                    .font(.system(size: 14).monospacedDigit()).foregroundStyle(AU.fg(scheme))
                                    .contentTransition(.numericText())
                                    .animation(.spring(duration: 0.25), value: metric == "cost" ? sc : Double(st))
                            }
                            Text(metric == "cost" ? "\(String(format: "%.1f", share * 100))% of cost · \(Self.compact(st)) tokens"
                                                  : "\(String(format: "%.1f", share * 100))% of tokens · \(Self.usd(sc))")
                                .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(width: 288, alignment: .leading)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(hourly ? (metric == "tokens" ? "Hourly processed tokens" : "Hourly cost")
                                : (metric == "tokens" ? "Daily processed tokens" : "Daily cost"))
                        .font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                    Spacer()
                    if !includeAgents || consent == "denied" || allowedSources.isEmpty {
                        // Réglage hors de la page : la ligne le rallume directement.
                        HStack(spacing: 6) {
                            Text("Agent usage is off. Claude Code and Codex tokens are not included.")
                                .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                            Button {
                                consent = "allowed"
                                if allowedSources.isEmpty { agentSourcesRaw = "claude,codex" }
                                if includeAgents { Task { await load() } } else { includeAgents = true }
                            } label: {
                                Text("Turn on").font(.system(size: 12, weight: .medium)).foregroundStyle(AU.blue)
                            }
                            .buttonStyle(.plain)
                            .help("Read Claude Code and Codex session logs on this Mac")
                            .accessibilityLabel("Turn on agent usage")
                        }
                    } else if !dayTokensApply {
                        Text("No token data for this provider.").font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                    }
                }
                UsageProviderChart(points: chartPoints(r), providers: chartSources(r).isEmpty ? ["claude"] : chartSources(r), metric: metric, hourly: hourly)
            }
        }
    }

    /// "Totals" de T3.
    private func totalsSection(_ r: UsageReport) -> some View {
        let ms = models(r).filter(isAgentLog)
        let cacheRead = ms.reduce(UInt64(0)) { $0 + $1.cacheReadTokens }
        let uncached = ms.reduce(UInt64(0)) { $0 + $1.inputTokens }
        let output = ms.reduce(UInt64(0)) { $0 + $1.outputTokens }
        let total = ms.reduce(UInt64(0)) { $0 + $1.totalTokens }
        // Économie du cache : lectures payées au tarif cache plutôt qu'au tarif d'entrée.
        let savings = ms.reduce(0.0) { acc, m in
            guard let rt = m.rates, rt.count == 4 else { return acc }
            return acc + Double(m.cacheReadTokens) * (rt[0] - rt[2]) / 1e6
        }
        return VStack(alignment: .leading, spacing: 16) {
            Text("Totals").font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
            HStack(alignment: .top, spacing: 0) {
                UsageStat(label: "Processed tokens", value: Self.compact(total)).frame(maxWidth: .infinity, alignment: .leading)
                UsageStat(label: "Cached input", value: Self.compact(cacheRead)).frame(maxWidth: .infinity, alignment: .leading)
                UsageStat(label: "Uncached input", value: Self.compact(uncached)).frame(maxWidth: .infinity, alignment: .leading)
                UsageStat(label: "Output", value: Self.compact(output)).frame(maxWidth: .infinity, alignment: .leading)
                UsageStat(label: "Cache savings", value: Self.usd(savings)).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// "Cost by type" (coût) ou "Tokens by type" (tokens), comme T3.
    @ViewBuilder private func typeBars(_ r: UsageReport) -> some View {
        let ms = models(r).filter(isAgentLog)
        if ms.contains(where: { $0.totalTokens > 0 }) {
            if metric == "tokens" {
                UsageTypeBar(label: "Tokens by type", segments: UsageTypeBar.tokenSegments(
                    input: Double(ms.reduce(UInt64(0)) { $0 + $1.inputTokens }),
                    cacheRead: Double(ms.reduce(UInt64(0)) { $0 + $1.cacheReadTokens }),
                    cacheWrite: Double(ms.reduce(UInt64(0)) { $0 + $1.cacheWriteTokens }),
                    output: Double(ms.reduce(UInt64(0)) { $0 + $1.outputTokens })), format: { Self.compact(UInt64($0)) })
                .frame(maxWidth: 318, alignment: .leading)
            } else {
                let part: (ModelUsage, Int, UInt64) -> Double = { m, i, n in Double(n) * (m.rates?[i] ?? 0) / 1e6 }
                UsageTypeBar(label: "Cost by type", segments: UsageTypeBar.tokenSegments(
                    input: ms.reduce(0) { $0 + part($1, 0, $1.inputTokens) },
                    cacheRead: ms.reduce(0) { $0 + part($1, 2, $1.cacheReadTokens) },
                    cacheWrite: ms.reduce(0) { $0 + part($1, 3, $1.cacheWriteTokens) },
                    output: ms.reduce(0) { $0 + part($1, 1, $1.outputTokens) }), format: Self.usd)
                .frame(maxWidth: 318, alignment: .leading)
            }
        }
    }

    /// Fenêtres de la page : modèle (UsageModelDialog) et "Custom model prices".
    @ViewBuilder private var usageDialogs: some View {
        if let m = modelDialog {
            ZStack {
                Color.black.opacity(0.45).ignoresSafeArea().onTapGesture { modelDialog = nil }
                UsageModelDialog(model: m, totalCost: report.map { models($0).reduce(0) { $0 + $1.costUsd } } ?? 0, metric: metric,
                                 onSetPrice: { pricesPrefill = m.model; modelDialog = nil; pricesOpen = true },
                                 onClose: { modelDialog = nil })
            }
            .onExitCommand { modelDialog = nil }
        } else if pricesOpen {
            ZStack {
                Color.black.opacity(0.45).ignoresSafeArea()
                UsagePricesDialog(store: store, knownModels: report?.byModel ?? [], prefillModel: pricesPrefill,
                                  onClose: { pricesOpen = false; Task { await load() } })
            }
            .onExitCommand { pricesOpen = false; Task { await load() } }
        }
    }

    private func dayValue(_ d: DayUsage) -> Double {
        guard dayTokensApply else { return 0 }
        let a = periodAmount(d.sources, fallbackCost: d.costUsd, fallbackTokens: d.totalTokens)
        return metric == "cost" ? a.0 : Double(a.1)
    }

    private func breakdownTable(_ r: UsageReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Breakdown").font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                Spacer()
                AUSegmented(options: [("model", "Model"), ("time", hourly ? "Hour" : "Day")],
                            value: Binding(get: { breakdown == "model" ? "model" : "time" }, set: { breakdown = $0 }))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Usage breakdown")
            }
            VStack(spacing: 0) {
                if breakdown != "model" {
                    let unit = hourly ? "Hour" : "Day"
                    let srcs = chartSources(r).isEmpty ? ["claude"] : chartSources(r)
                    tableRow([unit] + srcs.map(UsageProviders.label) + ["Total", "Tokens"], header: true, numericFrom: 1)
                    let periods: [(String, [String: SourceAmount]?, Double, UInt64)] = hourly
                        ? Array(Set(chartPoints(r).map(\.period))).sorted().reversed().compactMap { key in
                            r.byHour?.first { $0.hour == key }.map { ($0.hour, $0.sources, $0.costUsd, $0.totalTokens) }
                        }
                        : r.byDay.reversed().filter { dayValue($0) > 0 || provider == "all" }.map { ($0.day, $0.sources, $0.costUsd, $0.totalTokens) }
                    let rows: [[String]] = periods.map { p in
                        let total = periodAmount(p.1, fallbackCost: p.2, fallbackTokens: p.3)
                        let perSource = srcs.map { src -> String in
                            let a = p.1.map { $0[src].map { ($0.costUsd, $0.totalTokens) } ?? (0, 0) } ?? (src == "claude" ? (p.2, p.3) : (0, 0))
                            return Self.usd(a.0)
                        }
                        return [UsageFormat.period(p.0, hourly: hourly)] + perSource + [Self.usd(total.0), Self.compact(total.1)]
                    }
                    ForEach(Array(rows.enumerated()), id: \.element.first) { _, row in
                        VStack(spacing: 0) {
                            Rectangle().fill(AU.hairline(scheme)).frame(height: 1)
                            tableRow(row, numericFrom: 1)
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    if rows.isEmpty { emptyRow }
                } else {
                    UsageModelHeader()
                    let ms = models(r)
                    let total = ms.reduce(0.0) { $0 + (metric == "tokens" ? Double($1.totalTokens) : $1.costUsd) }
                    let top = ms.map { metric == "tokens" ? Double($0.totalTokens) : $0.costUsd }.max() ?? 0
                    ForEach(Array(ms.enumerated()), id: \.element.id) { i, m in
                        let logs = isAgentLog(m)
                        let v = metric == "tokens" ? Double(m.totalTokens) : m.costUsd
                        VStack(spacing: 0) {
                        Rectangle().fill(AU.hairline(scheme)).frame(height: 1)
                        UsageModelRow(index: i + 1, model: m,
                                      title: logs ? m.model : "\(m.model) (Fondation, \(m.provider))",
                                      cost: !logs ? "–" : (m.priceSource == "unpriced" ? "Unpriced" : Self.usd(m.costUsd)),
                                      share: total > 0 && v > 0 ? UsageFormat.percent(v / total) : "",
                                      tokens: logs ? Self.compact(m.totalTokens) : "–",
                                      bar: top > 0 && v > 0 ? v / top : nil) { modelDialog = m }
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    if ms.isEmpty { emptyRow }
                }
            }
            // Lignes qui apparaissent, disparaissent ou changent d'ordre (période, mesure, filtre).
            .animation(.spring(duration: 0.25), value: "\(breakdown)|\(metric)|\(days)|\(provider)|\(models(r).map(\.id).joined())")
        }
    }

    private var emptyRow: some View {
        Text("No activity in this window.").font(.system(size: 12)).foregroundStyle(AU.muted(scheme)).padding(12)
    }

    private func projectsTable(_ r: UsageReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("By project").font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
            VStack(spacing: 0) {
                tableRow(["Project", "Threads", "Messages"], header: true, numericFrom: 1)
                ForEach(r.byProject) { p in
                    Rectangle().fill(AU.hairline(scheme)).frame(height: 1)
                    tableRow([p.name, "\(p.threads)", "\(p.messages)"], numericFrom: 1)
                }
            }
            .modifier(AUCardChrome())
        }
    }

    /// Conversations de la période (registre d'usage du daemon) : un fil supprimé garde ses
    /// chiffres et s'affiche "Deleted conversation".
    private func threadsTable(_ threads: [ThreadUsage]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("By conversation").font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
            VStack(spacing: 0) {
                tableRow(["Conversation", "Turns", "Tokens", "Cost"], header: true, numericFrom: 1)
                ForEach(threads.prefix(20)) { t in
                    Rectangle().fill(AU.hairline(scheme)).frame(height: 1)
                    tableRow([t.title, "\(t.runs)", Self.compact(t.totalTokens), Self.usd(t.costUsd)], numericFrom: 1)
                        .opacity(t.isDeleted ? 0.7 : 1)
                }
            }
            .modifier(AUCardChrome())
        }
    }

    private func tableRow(_ cols: [String], header: Bool = false, numericFrom: Int = 2) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(cols.enumerated()), id: \.offset) { i, c in
                Text(c)
                    .font(header ? .system(size: 12, weight: .medium) : (i >= numericFrom ? .system(size: 13).monospacedDigit() : .system(size: 13)))
                    .foregroundStyle(header ? AU.muted(scheme) : AU.fg(scheme))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: i >= numericFrom ? .trailing : .leading)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    /// Notation compacte de T3 (3 chiffres significatifs) : 522K, 2.01B, 40.4B.
    static func compact(_ n: UInt64) -> String {
        let d = Double(n)
        func sig(_ v: Double, _ unit: String) -> String {
            let s = v >= 100 ? String(format: "%.0f", v) : v >= 10 ? String(format: "%.1f", v) : String(format: "%.2f", v)
            let trimmed = s.contains(".") ? s.replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression) : s
            return trimmed + unit
        }
        if d >= 1e9 { return sig(d / 1e9, "B") }
        if d >= 1e6 { return sig(d / 1e6, "M") }
        if d >= 1e3 { return sig(d / 1e3, "K") }
        return "\(n)"
    }

    /// Montant de T3 : "$15,668.94".
    static func usd(_ v: Double) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = "USD"
        f.locale = Locale(identifier: "en_US")
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return f.string(from: NSNumber(value: v)) ?? String(format: "$%.2f", v)
    }

    /// Last report per daemon, period and agent choice, kept for the life of the app: a reopened
    /// sheet shows it at once and refreshes it silently.
    @MainActor static var memory: [String: UsageReport] = [:]

    private var memoryKey: String {
        "\(store.baseURL.absoluteString)#\(days)#\(includeAgents && consent != "denied")"
    }

    private func load() async {
        let key = memoryKey
        // Another period or agent choice: its own last report (or the spinner when there is none).
        if let last = Self.memory[key] { report = last; error = nil } else { report = nil }
        loading = true
        defer { loading = false }
        let agents = includeAgents && consent != "denied"
        var tries = 0
        scan = nil
        while !Task.isCancelled {
            do {
                // `progress` : au premier balayage, le daemon répond tout de suite `pending` avec
                // l'avancement (le balayage continue en arrière-plan) au lieu de bloquer la requête.
                let r = try await store.fetchUsage(days: days, includeAgents: agents, progress: agents)
                guard key == memoryKey else { return }
                if r.pending == true {
                    scan = r.progress
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                scan = nil
                report = r
                Self.memory[key] = r
                error = nil
                // The daemon served its cache and recomputes in the background: ask again shortly.
                guard r.refreshing == true, tries < 15 else { return }
                tries += 1
                try? await Task.sleep(for: .seconds(2))
            } catch {
                if report == nil { self.error = error.localizedDescription }
                return
            }
        }
    }
}

/// Carte T3 (bg-card #070707 à 40 %, bordure blanc 4,8 %, rayon 12).
struct AUCardChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .background(shape.fill(scheme == .dark ? T3.hex(0x070707) : Color.white))
            .overlay(shape.strokeBorder(scheme == .dark ? Color.white.opacity(0.048) : Color.black.opacity(0.08), lineWidth: 1))
            .clipShape(shape)
    }
}

/// Interrupteur T3 (30x18, piste bleue, pastille noire de 14).
struct AUSwitch: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var isOn: Bool
    var body: some View {
        Button { isOn.toggle() } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                // Light mode: a grey track and a white knob (a white 16 % track and a black knob vanished).
                Capsule().fill(isOn ? AU.blue : (scheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.14)))
                Circle().fill(scheme == .dark ? Color.black : Color.white).frame(width: 14, height: 14).padding(2)
                    .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.18), radius: 1, y: 0.5)
            }
            .frame(width: 30, height: 18)
            .animation(.easeOut(duration: 0.12), value: isOn)
        }
        .buttonStyle(.plain)
    }
}

/// Taille de la première page (disque, premier rendu) et pas du défilement infini.
let activityFirstPage = Int(ProcessInfo.processInfo.environment["FONDATION_ACTIVITY_LIMIT"] ?? "") ?? 30
let activityPageStep = 30
/// Lignes avant la fin qui déclenchent la lecture de la page suivante.
let activityPrefetchRows = 8

/// Pied des listes Issues / Pull requests à défilement infini : petit indicateur pendant la
/// lecture de la page suivante, « End of list » à la fin, « Couldn't load more. Retry » après
/// un échec. Visible, il demande la page suivante (liste courte, filtre qui masque des lignes) ;
/// `token` change à chaque page reçue, ce qui relance la demande tant que le pied reste visible.
struct AUListFooter: View {
    enum Phase: Equatable { case loading, end, failed }
    @Environment(\.colorScheme) private var scheme
    let phase: Phase
    let noun: String
    var token = 0
    var onVisible: () -> Void = {}
    let onRetry: () -> Void

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Loading more \(noun)")
            case .end:
                Text("End of list").font(.system(size: 12)).foregroundStyle(AU.muted(scheme).opacity(0.8))
            case .failed:
                Button(action: onRetry) {
                    HStack(spacing: 4) {
                        Text("Couldn't load more.").foregroundStyle(AU.muted(scheme))
                        Text("Retry").foregroundStyle(AU.fg(scheme)).underline()
                    }
                    .font(.system(size: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Couldn't load more \(noun). Retry")
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 36)
        .padding(.top, 4)
        .task(id: "\(phase)|\(token)") { if phase == .loading { onVisible() } }
    }
}


/// Ouverture directe d'un détail PR / issue depuis la carte ou le panneau Linked items (T3 : lien vers /pull-requests/<n>).
@MainActor
enum ActivityRoute {
    enum Kind { case pullRequest, issue }
    private static var pending: (Kind, UInt64)?
    static func open(_ kind: Kind, _ number: UInt64) { pending = (kind, number) }
    private static var installed = false
    /// Écoute les demandes d'ouverture venues du panneau Linked items / Pull request (FondationKit).
    static func install() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(forName: PullRequestsSurfaceView.openActivityNotification, object: nil, queue: .main) { n in
            guard let kind = n.userInfo?["kind"] as? String, let num = n.userInfo?["number"] as? UInt64 else { return }
            MainActor.assumeIsolated {
                ActivityRoute.open(kind == "pr" ? .pullRequest : .issue, num)
                NotificationCenter.default.post(name: .fondationCommand, object: kind == "pr" ? "pullRequests" : "issues")
            }
        }
    }
    static func take(_ kind: Kind) -> UInt64? {
        guard let p = pending, p.0 == kind else { return nil }
        pending = nil
        return p.1
    }
}

// MARK: - Workflows (Labs)
// Page /workflows de T3 (_chat.workflows) : sélecteur Environment, vues Runs / Questions / Definitions,
// fil des runs (Cancel run, Stop, Resume, Open run, transcript "What the run did"), boîte des questions
// (Filter questions, Workflow, Kind of question, Order, Hide skipped, Reason), éditeur de définitions
// (New file, File name, Save, Delete, Load the file and drop my changes, Copy path).
// Moteur : crates/fondation-remote/src/workflows_labs.rs, routes /api/labs/workflows/*.

struct WfStepDTO: Codable, Hashable { var kind: String; var text: String?; var title: String? }
struct WfFileDTO: Codable, Hashable, Identifiable {
    var id: String { file }
    let file: String; let path: String; let content: String; let modified_ms: Int64
    let error: String?; let workflows: [String]
}
struct WfEventDTO: Codable, Hashable { let at_ms: Int64; let text: String }
struct WfQuestionDTO: Codable, Hashable {
    let step: Int; let title: String; let kind: String; let choices: [String]
    let answer: String?; let reason: String?; let skipped: Bool
    /// Retirée par un autre client ou par le moteur (T3 "Closed elsewhere").
    var withdrawn_by: String? = nil
    /// Fil de l'agent qui pose la question (élément lié, touche L).
    var thread_id: String? = nil
}
struct WfBeatDTO: Codable, Hashable { let name: String; let status: String; let step: Int; let attempts: Int?; var thread_id: String? = nil }
struct WfRunDTO: Codable, Hashable, Identifiable {
    let id: String; let workflow: String; let file: String; let status: String; let step: Int
    let started_ms: Int64; let updated_ms: Int64; let transcript: [WfEventDTO]; let questions: [WfQuestionDTO]
    /// Pause (T3 `paused`) : raison, version retirée, pauses d'affilée, reprise automatique (`resumesAt`).
    var detail: String? = nil; var unregistered: Bool? = nil; var pauses: Int? = nil; var resumes_at_ms: Int64? = nil
    var beats: [WfBeatDTO]? = nil
    /// Issue ou pull request dont parle le run.
    var subject: WfSubjectDTO? = nil
    var openQuestion: WfQuestionDTO? { status == "waiting" ? questions.first { $0.step == step && $0.answer == nil && !$0.skipped && $0.withdrawn_by == nil } : nil }
}
struct WfListDTO: Codable { let dir: String; let files: [WfFileDTO] }

@MainActor
struct WorkflowsClient {
    let base: URL
    private func req(_ path: String, _ method: String = "GET", _ body: [String: Any]? = nil) async -> (Data, Int)? {
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = method
        if let body { r.httpBody = try? JSONSerialization.data(withJSONObject: body); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        guard let (d, resp) = try? await URLSession.shared.data(for: r) else { return nil }
        return (d, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }
    func definitions() async -> WfListDTO? {
        guard let (d, c) = await req("api/labs/workflows/definitions"), c == 200 else { return nil }
        return try? JSONDecoder().decode(WfListDTO.self, from: d)
    }
    func runs() async -> [WfRunDTO]? {
        guard let (d, c) = await req("api/labs/workflows/runs"), c == 200 else { return nil }
        return try? JSONDecoder().decode([WfRunDTO].self, from: d)
    }
    func save(_ file: String, _ content: String) async -> String {
        guard let (d, c) = await req("api/labs/workflows/definitions/\(file)", "PUT", ["content": content]) else { return "Could not save" }
        // T3 : un refus du serveur ne change rien (« Not saved. Nothing changed on the server. »).
        if c != 200 { return "Not saved. Nothing changed on the server. " + (String(data: d, encoding: .utf8) ?? "") }
        let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        return (o?["status"] as? String) ?? "Saved"
    }
    @discardableResult
    func delete(_ file: String) async -> Bool {
        guard let (_, c) = await req("api/labs/workflows/definitions/\(file)", "DELETE") else { return false }
        return (200..<300).contains(c)
    }
    func start(_ file: String) async -> String? {
        guard let (d, c) = await req("api/labs/workflows/runs", "POST", ["file": file]) else { return "Could not start" }
        return c == 200 ? nil : String(data: d, encoding: .utf8)
    }
    func act(_ id: String, _ action: String, choice: String? = nil, reason: String? = nil) async -> String? {
        var b: [String: Any] = [:]
        if let choice { b["choice"] = choice }
        if let reason { b["reason"] = reason }
        guard let (d, c) = await req("api/labs/workflows/runs/\(id)/\(action)", "POST", b) else { return "Could not reach the server" }
        return c == 200 ? nil : String(data: d, encoding: .utf8)
    }
}

struct WorkflowsPage: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    @AppStorage("pref.labs.workflows") private var enabled = false
    @AppStorage("activity.workflows.view") private var view = "runs"
    @AppStorage("activity.workflows.order") private var order = "newest"
    @AppStorage("activity.workflows.hideSkipped") private var hideSkipped = false
    @State private var environment = "local"
    @State private var list: WfListDTO?
    @State private var runs: [WfRunDTO] = []
    @State private var loadError = false
    @State private var runFilter = ""
    @State private var questionFilter = ""
    @State private var workflowFilter = ""
    @State private var kindFilter = ""
    @State private var openRun: String?
    @State private var pickedFile: String?
    @State private var fileName = ""
    @State private var draft = ""
    @State private var editorStatus = ""
    @State private var reasons: [String: String] = [:]
    @State private var keyMonitor: Any?
    @FocusState private var reasonFocus: String?
    @State private var confirmDelete = false
    @State private var copied = false
    /// Première lecture des runs pas encore revenue (T3 "Loading workflow runs").
    @State private var runsLoaded = false
    @State private var showKeys = false
    /// T3 : "Needs you" (runs qui attendent) ou "All runs".
    @AppStorage("activity.workflows.scope") private var runScope = "all"
    /// Run ouvert sur sa propre page (T3 "Open on its own page" / "Back to the list").
    @State private var focusedRun: String?
    /// Run lu depuis une question (touche o) : "Back to question" y ramène.
    @State private var returnToQuestion = false
    /// Élément lié d'une question ouvert (touche L) : clé "<run>#<step>".
    @State private var linkedItem: String?
    /// Lien d'un fil d'agent qui ne mène à aucun run listé.
    @State private var linkProblem: String?

    /// Nom du fichier à supprimer, pour la confirmation T3.
    private var pickedName: String { pickedFile ?? "" }
    /// Environnement lié choisi mais injoignable.
    private var peerOffline: Bool { environment != "local" && loadError }

    private var client: WorkflowsClient {
        if environment != "local", let p = store.peers.first(where: { $0.environmentId == environment }), let u = URL(string: p.endpoint) {
            return WorkflowsClient(base: u)
        }
        return WorkflowsClient(base: store.baseURL)
    }
    private var isOn: Bool { enabled || ProcessInfo.processInfo.environment["FONDATION_WORKFLOWS"] == "1" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(AU.hairline(scheme))
            if !isOn {
                ActivityEmptyState(icon: "flowchart", title: "Workflows are off",
                                   message: "Turn them on for this server in Settings → Labs.")
            } else {
                switch view {
                case "questions": questionsView
                case "definitions": definitionsView
                default: runsView
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: environment) { await reload() }
        .task(id: environment) {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if isOn, let r = await client.runs() { runs = r; resolveLink() }
            }
        }
        .confirmationDialog("Delete \(pickedName)? The workflows it defines can no longer be started.", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                if let f = pickedFile {
                    Task {
                        if await client.delete(f) {
                            pickedFile = nil; draft = ""; fileName = ""
                            await reload()
                            // Le moteur relit le dossier en différé : le fichier peut encore être listé.
                            editorStatus = list?.files.contains { $0.file == f } == true ? "Deleted, but what runs has not caught up yet." : "Deleted"
                        } else {
                            editorStatus = "Not deleted. Nothing changed on the server."
                            await reload()
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The file leaves the workflows folder. Runs already started keep their history.") }
    }

    private func reload() async {
        list = await client.definitions()
        loadError = list == nil
        runs = await client.runs() ?? []
        runsLoaded = true
        resolveLink()
    }

    /// Lien venu d'un fil lancé par un workflow : ouvre son run sur sa propre page.
    private func resolveLink() {
        guard let tid = WorkflowLink.take() else { return }
        view = "runs"
        if let r = WorkflowLink.run(for: tid, in: runs) {
            focusedRun = r.id; openRun = r.id; linkProblem = nil
        } else {
            focusedRun = nil
            linkProblem = "This link does not say which run this is from."
        }
    }

    // En-tête : fil d'Ariane "Workflows", Environment, vue Runs / Questions / Definitions.
    private var header: some View {
        HStack(spacing: 8) {
            Text("Workflows").font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                .accessibilityLabel("Workflows breadcrumb")
            Spacer()
            // T3 (_chat.workflows) : le sélecteur "Environment" n'apparaît qu'avec plus d'un serveur.
            if !store.peers.isEmpty || ProcessInfo.processInfo.environment["FONDATION_WF_ENV_SELECT"] == "1" {
                ActivityMenu(icon: "desktopcomputer", title: environmentLabel) {
                    Section("Environment") {
                        Button { environment = "local" } label: { Label("This machine", systemImage: environment == "local" ? "checkmark" : "") }
                        ForEach(store.peers) { p in
                            Button { environment = p.environmentId } label: { Label(p.name, systemImage: environment == p.environmentId ? "checkmark" : "") }
                        }
                    }
                }
                .accessibilityLabel("Environment")
            }
            Picker("How to show workflows", selection: $view) {
                Text("Runs").tag("runs")
                Text("Questions").tag("questions")
                Text("Definitions").tag("definitions")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityLabel("How to show workflows")
        }
        .padding(.horizontal, 20).frame(height: 52)
    }
    private var environmentLabel: String {
        environment == "local" ? "This machine" : (store.peers.first { $0.environmentId == environment }?.name ?? "Environment")
    }

    private var workflowNames: [String] { Array(Set(runs.map(\.workflow))).sorted() }

    private func ordered(_ r: [WfRunDTO]) -> [WfRunDTO] {
        order == "oldest" ? r.sorted { $0.started_ms < $1.started_ms } : r.sorted { $0.started_ms > $1.started_ms }
    }

    private func filterBar(_ placeholder: String, _ text: Binding<String>, kinds: Bool) -> some View {
        HStack(spacing: 8) {
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder).frame(maxWidth: 280)
                .accessibilityLabel(placeholder)
            Menu(workflowFilter.isEmpty ? "All workflows" : workflowFilter) {
                Button("All workflows") { workflowFilter = "" }
                ForEach(workflowNames, id: \.self) { n in Button(n) { workflowFilter = n } }
            }
            .fixedSize().accessibilityLabel("Workflow")
            if kinds {
                Menu(kindFilter.isEmpty ? "All kinds" : kindFilter) {
                    Button("All kinds") { kindFilter = "" }
                    ForEach(Array(Set(runs.flatMap { $0.questions.map(\.kind) })).sorted(), id: \.self) { k in Button(k) { kindFilter = k } }
                }
                .fixedSize().accessibilityLabel("Kind of question")
                Toggle("Hide skipped", isOn: $hideSkipped).toggleStyle(.checkbox)
            }
            Menu(order == "oldest" ? "Oldest first" : "Newest first") {
                Button("Newest first") { order = "newest" }
                Button("Oldest first") { order = "oldest" }
            }
            .fixedSize().accessibilityLabel("Order")
            Spacer()
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
    }

    // MARK: Runs
    private var runsView: some View {
        let shown = ordered(runs.filter { r in
            (workflowFilter.isEmpty || r.workflow == workflowFilter)
                && (runScope == "all" || r.status == "waiting")
                && (runFilter.isEmpty || r.workflow.localizedCaseInsensitiveContains(runFilter) || r.status.localizedCaseInsensitiveContains(runFilter))
        })
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if returnToQuestion {
                    Button { returnToQuestion = false; view = "questions" } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                            Text("Back to question")
                            Text("Esc").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(AU.muted(scheme))
                        }
                        .font(.system(size: 12.5))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                }
                Spacer()
                Picker("Runs to show", selection: $runScope) {
                    Text("Needs you").tag("queue")
                    Text("All runs").tag("all")
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityLabel("Runs to show")
            }
            .padding(.horizontal, 20).padding(.top, 10)
            if let linkProblem {
                Text(linkProblem).font(.system(size: 12.5)).foregroundStyle(.orange)
                    .padding(.horizontal, 20).padding(.top, 8)
            }
            filterBar("Filter runs", $runFilter, kinds: false)
            if list?.files.contains(where: { $0.error != nil }) == true {
                // T3 : un fichier invalide n'arrête pas les runs de sa dernière version valide.
                (Text("A workflow file has a problem.").fontWeight(.medium) + Text(" The last version that did keeps running."))
                    .font(.system(size: 12.5)).foregroundStyle(.orange)
                    .padding(.horizontal, 20).padding(.bottom, 8)
            }
            if !runsLoaded {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading workflow runs") }
                    .font(.system(size: 13)).foregroundStyle(AU.muted(scheme)).padding(20)
            } else if peerOffline {
                ActivityEmptyState(icon: "bolt.horizontal", title: "\(environmentLabel) is not connected",
                                   message: "Its workflows show again when it reconnects. Pick another environment to see its runs.")
            } else if loadError {
                ActivityEmptyState(icon: "exclamationmark.triangle", title: "Could not load workflow runs", message: "The server did not answer.", actionTitle: "Retry") { Task { await reload() } }
            } else if runs.isEmpty {
                ActivityEmptyState(icon: "flowchart", title: "No workflow runs yet", message: "Start one from Definitions.")
            } else if let fid = focusedRun, let r = runs.first(where: { $0.id == fid }) {
                // T3 : un run sur sa propre page, "Back to the list" revient à la liste.
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Button { focusedRun = nil } label: { Image(systemName: "arrow.left") }
                            .buttonStyle(.plain).foregroundStyle(AU.muted(scheme))
                            .help("Back to the list").accessibilityLabel("Back to the list")
                        runCard(r, standalone: true)
                    }
                    .padding(.horizontal, 20).padding(.bottom, 20)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("The picked run")
                }
            } else if shown.isEmpty {
                Text(runScope == "queue" && runFilter.isEmpty ? "Nothing waits on you." : "No run matches the filter.").foregroundStyle(AU.muted(scheme)).padding(20)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(shown) { r in runCard(r) }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 20)
                }
            }
        }
    }

    private func statusLabel(_ s: String) -> String {
        switch s {
        case "waiting": "Needs you"
        case "running": "Running"
        case "stopped": "Stopped"
        case "cancelled": "Cancelled"
        case "completed": "Completed"
        case "failed": "Paused"
        default: "Failure"
        }
    }

    private func runCard(_ r: WfRunDTO, standalone: Bool = false) -> some View {
        let open = openRun == r.id || standalone
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: r.status == "waiting" ? "questionmark.circle" : r.status == "completed" ? "checkmark.circle" : "circle.dotted")
                    .foregroundStyle(r.status == "waiting" ? Color.orange : AU.muted(scheme))
                Text(r.workflow).font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                Text(statusLabel(r.status)).font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                    .accessibilityLabel("Status \(statusLabel(r.status))")
                Spacer()
                Text(T3.relative(r.started_ms)).font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                if r.status == "running" || r.status == "waiting" {
                    Button("Stop") { act(r, "stop") }
                }
                if r.status == "stopped" { Button("Resume") { act(r, "resume") } }
                // T3 : un run en pause n'est pas fini, on peut encore l'annuler (ce qui coupe la reprise).
                if !["cancelled", "completed"].contains(r.status) { Button("Cancel run") { act(r, "cancel") } }
                if !standalone {
                    Button(open ? "Back to the runs" : "Open run") { openRun = open ? nil : r.id }
                    Button { focusedRun = r.id; openRun = r.id } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        .help("Open on its own page").accessibilityLabel("Open on its own page")
                }
                Button("Open the file") {
                    guard let f = list?.files.first(where: { $0.file == r.file }) else { return }
                    view = "definitions"; pickedFile = f.file; fileName = f.file; draft = f.content; editorStatus = ""
                }
                .disabled(list?.files.contains { $0.file == r.file } != true)
            }
            if r.status == "failed" {
                WorkflowPauseCard(run: r, scheme: scheme) { act(r, "resume") }
            }
            if open {
                VStack(alignment: .leading, spacing: 8) {
                    Text("What the run did").font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme))
                    ForEach(Array(r.transcript.enumerated()), id: \.offset) { _, e in
                        HStack(alignment: .top, spacing: 8) {
                            Text(T3.relative(e.at_ms)).font(.system(size: 11)).foregroundStyle(AU.muted(scheme)).frame(width: 44, alignment: .leading)
                            Text(e.text).font(.system(size: 13)).foregroundStyle(AU.fg(scheme))
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("The run")
                if let q = r.openQuestion { questionCard(r, q) }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(AU.card(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AU.hairline(scheme)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Run \(r.workflow)")
    }

    private func act(_ r: WfRunDTO, _ action: String, choice: String? = nil, reason: String? = nil) {
        Task {
            if let err = await client.act(r.id, action, choice: choice, reason: reason) { editorStatus = err }
            runs = await client.runs() ?? runs
        }
    }

    // MARK: Questions
    private var questionsView: some View {
        let pairs: [(WfRunDTO, WfQuestionDTO)] = ordered(runs).flatMap { r in r.questions.map { (r, $0) } }.filter { r, q in
            (workflowFilter.isEmpty || r.workflow == workflowFilter)
                && (kindFilter.isEmpty || q.kind == kindFilter)
                && !(hideSkipped && q.skipped)
                && (questionFilter.isEmpty || q.title.localizedCaseInsensitiveContains(questionFilter))
        }
        let waiting = pairs.filter { $0.0.openQuestion == $0.1 }
        let done = pairs.filter { $0.0.openQuestion != $0.1 }
        return VStack(alignment: .leading, spacing: 0) {
            filterBar("Filter questions", $questionFilter, kinds: true)
                .overlay(alignment: .trailing) {
                    Button { showKeys.toggle() } label: { Image(systemName: "keyboard") }
                        .buttonStyle(.plain).foregroundStyle(AU.muted(scheme)).padding(.trailing, 20)
                        .help("Keyboard shortcuts").accessibilityLabel("Keyboard shortcuts")
                        .popover(isPresented: $showKeys) { inboxKeysLegend }
                }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Questions waiting on you").font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme))
                    if waiting.isEmpty {
                        Text(pairs.isEmpty && !questionFilter.isEmpty ? "No question matches the filter." : "Nothing waits on you.")
                            .foregroundStyle(AU.muted(scheme))
                    }
                    // T3 : la question ouverte a été répondue ou retirée ailleurs pendant la lecture de son élément lié.
                    if let li = linkedItem, !waiting.contains(where: { "\($0.0.id)#\($0.1.step)" == li }) {
                        HStack(spacing: 8) {
                            Text("This run no longer lists it.").font(.system(size: 12.5)).foregroundStyle(.orange)
                            Button("Dismiss") { linkedItem = nil }.controlSize(.small)
                        }
                    }
                    ForEach(waiting, id: \.0.id) { r, q in
                        if linkedItem == "\(r.id)#\(q.step)" {
                            WorkflowLinkedItemPane(run: r, question: q, scheme: scheme, store: store) { linkedItem = nil }
                        } else {
                            questionCard(r, q)
                        }
                    }
                    if !done.isEmpty {
                        Text("Answered").font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme)).padding(.top, 8)
                        ForEach(Array(done.enumerated()), id: \.offset) { _, p in
                            HStack {
                                Text(p.1.title).foregroundStyle(AU.fg(scheme))
                                Spacer()
                                Text(p.1.skipped ? "Skipped" : p.1.answer.map { "Answered \($0)" } ?? (p.1.withdrawn_by != nil ? "Closed elsewhere" : "Not answered: \(statusLabel(p.0.status))"))
                                    .foregroundStyle(AU.muted(scheme))
                            }
                            .font(.system(size: 13))
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
            }
        }
        .onAppear { installInboxKeys() }
        .onDisappear { if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil } }
    }

    /// Légende des touches de l'inbox (T3 "Keyboard shortcuts").
    private var inboxKeysLegend: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Keyboard shortcuts").font(.system(size: 13, weight: .semibold)).foregroundStyle(AU.fg(scheme))
            ForEach([("1–9", "answer"), ("r", "reason"), ("o", "read the run"), ("l", "open linked item"), ("esc", "back to the decision"), ("tab", "move between controls")], id: \.0) { k, what in
                HStack(spacing: 8) {
                    Text(k).font(.system(size: 11.5, design: .monospaced)).frame(minWidth: 34)
                        .padding(.vertical, 1).background(RoundedRectangle(cornerRadius: 4).fill(AU.controlBg(scheme)))
                    Text(what).font(.system(size: 12.5)).foregroundStyle(AU.muted(scheme))
                }
            }
        }
        .padding(14)
    }

    /// T3 : dans l'inbox, 1-9 répond à la première question en attente, r place le curseur dans sa raison.
    /// Ignoré avec un modificateur, ou quand un champ texte a le focus.
    private func installInboxKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard view == "questions", e.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  !(NSApp.keyWindow?.firstResponder is NSText),
                  let ch = e.charactersIgnoringModifiers, ch.count == 1,
                  let (r, q) = ordered(runs).lazy.compactMap({ r in r.openQuestion.map { (r, $0) } }).first(where: { r, q in
                      (workflowFilter.isEmpty || r.workflow == workflowFilter) && (kindFilter.isEmpty || q.kind == kindFilter)
                          && (questionFilter.isEmpty || q.title.localizedCaseInsensitiveContains(questionFilter)) })
            else { return e }
            if ch == "r" { reasonFocus = r.id; return nil }
            // "o" : lire le run de la question (vue Runs, run ouvert).
            if ch == "o" { openRun = r.id; focusedRun = nil; returnToQuestion = true; view = "runs"; return nil }
            // "l" : élément lié de la question (fil de l'agent, issue ou pull request du run).
            if ch == "l", WorkflowLinkedItemPane.hasLinkedItem(r, q) { linkedItem = "\(r.id)#\(q.step)"; return nil }
            guard let n = Int(ch), (1...9).contains(n), n <= q.choices.count else { return e }
            if !e.isARepeat { act(r, "answer", choice: q.choices[n - 1], reason: reasons[r.id]) }
            return nil
        }
    }

    private func questionCard(_ r: WfRunDTO, _ q: WfQuestionDTO) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(q.title).font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                Spacer()
                Text("\(r.workflow) · \(q.kind)").font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
            }
            HStack(spacing: 6) {
                ForEach(Array(q.choices.enumerated()), id: \.offset) { i, c in
                    Button("\(i + 1). \(c)") { act(r, "answer", choice: c, reason: reasons[r.id]) }
                        .accessibilityLabel("Answer \(c)")
                }
                Button("Skip") { act(r, "skip") }
                if WorkflowLinkedItemPane.hasLinkedItem(r, q) {
                    Button("Open linked item") { linkedItem = "\(r.id)#\(q.step)" }
                }
            }
            TextField("Reason (r). Goes with whichever answer you pick.", text: Binding(get: { reasons[r.id] ?? "" }, set: { reasons[r.id] = $0 }))
                .textFieldStyle(.roundedBorder)
                .focused($reasonFocus, equals: r.id)
                .onExitCommand { reasonFocus = nil }
                .accessibilityLabel("Reason")
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.3)))
    }

    // MARK: Definitions
    private var definitionsView: some View {
        let files = list?.files ?? []
        let current = files.first { $0.file == pickedFile }
        return HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Button { guard leaveDraftIfConfirmed(files) else { return }; pickedFile = nil; fileName = ""; draft = "{\n  \"name\": \"New workflow\",\n  \"steps\": [\n    { \"kind\": \"note\", \"text\": \"Hello\" }\n  ]\n}\n"; editorStatus = "" } label: {
                    Label("New file", systemImage: "plus")
                }
                .accessibilityLabel("New file")
                if loadError {
                    // T3 WorkflowsEmpty : « Could not read the workflow files ».
                    Text("Could not read the workflow files").font(.system(size: 12, weight: .medium)).foregroundStyle(.orange)
                } else if files.isEmpty { Text("Loading the workflow files…").font(.system(size: 12)).foregroundStyle(AU.muted(scheme)).opacity(list == nil ? 1 : 0) }
                ForEach(files) { f in
                    Button {
                        guard pickedFile == f.file || leaveDraftIfConfirmed(files) else { return }
                        pickedFile = f.file; fileName = f.file; draft = f.content; editorStatus = ""
                    } label: {
                        HStack {
                            Image(systemName: f.error == nil ? "doc.text" : "exclamationmark.triangle").foregroundStyle(f.error == nil ? AU.muted(scheme) : .orange)
                            Text(f.file).foregroundStyle(AU.fg(scheme))
                            Spacer()
                        }
                        .padding(.vertical, 4).padding(.horizontal, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pickedFile == f.file ? AU.controlBg(scheme) : .clear))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(f.file)
                }
                Spacer()
            }
            .frame(width: 240).padding(16)
            Divider().overlay(AU.hairline(scheme))
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("File name", text: $fileName).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                        .accessibilityLabel("File name")
                    Button("Save") { save() }.keyboardShortcut("s", modifiers: .command)
                        .disabled(fileName.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let current {
                        Button("Run now") { Task { editorStatus = await client.start(current.file) ?? "Started"; runs = await client.runs() ?? runs } }
                            .disabled(current.error != nil)
                        Button("Load the file and drop my changes") { draft = current.content; editorStatus = "" }
                            .disabled(draft == current.content)
                        Button("Copy path") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(current.path, forType: .string)
                            copied = true
                        }
                        Button("Delete", role: .destructive) { confirmDelete = true }
                            .accessibilityLabel("Delete file")
                    }
                    Spacer()
                }
                if let current {
                    let n = runs.filter { $0.file == current.file }.count
                    Text(current.error == nil ? (n == 0 ? "Has not run yet." : "\(n) run\(n == 1 ? "" : "s")")
                         : "The file on disk does not load. The last version that did keeps running.")
                        .font(.system(size: 12)).foregroundStyle(current.error == nil ? AU.muted(scheme) : .orange)
                    if let err = current.error { Text(err).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.orange).textSelection(.enabled) }
                }
                if peerOffline {
                    // Le brouillon reste dans l'éditeur ; Save réessaie quand l'environnement revient.
                    Text("\(environmentLabel) is not connected. What you write here stays, and saves once it is back.")
                        .font(.system(size: 12)).foregroundStyle(.orange)
                }
                // T3 : statut de l'éditeur (« Unsaved changes » tant que le brouillon diffère du fichier).
                if draftIsDirty(current) {
                    Text("Unsaved changes").font(.system(size: 12)).foregroundStyle(AU.muted(scheme)).accessibilityAddTraits(.updatesFrequently)
                }
                if !editorStatus.isEmpty {
                    Text(editorStatus).font(.system(size: 12)).foregroundStyle(AU.muted(scheme)).accessibilityLabel(editorStatus)
                }
                if copied { Text("Copied").font(.system(size: 12)).foregroundStyle(AU.muted(scheme)) }
                if list == nil && !loadError {
                    // T3 : éditeur pas encore prêt tant que les fichiers ne sont pas lus.
                    Text("Loading the editor…").font(.system(size: 13)).foregroundStyle(AU.muted(scheme))
                        .padding(.vertical, 6).accessibilityAddTraits(.updatesFrequently)
                }
                TextEditor(text: $draft).font(.system(size: 12.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(AU.card(scheme)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AU.hairline(scheme)))
                    .accessibilityLabel("Workflow definition")
                if let dir = list?.dir {
                    Text("Every file in \(dir) defines workflows. A change to one is picked up without a restart.")
                        .font(.system(size: 11)).foregroundStyle(AU.muted(scheme)).textSelection(.enabled)
                }
            }
            .padding(16)
        }
    }

    private func draftIsDirty(_ current: WfFileDTO?) -> Bool {
        if let current { return draft != current.content }
        return !fileName.trimmingCharacters(in: .whitespaces).isEmpty && !draft.isEmpty
    }

    /// T3 WorkflowDefinitionEditor (useBlocker) : quitter un brouillon modifié demande d'abord.
    private func leaveDraftIfConfirmed(_ files: [WfFileDTO]) -> Bool {
        guard draftIsDirty(files.first { $0.file == pickedFile }) else { return true }
        let alert = NSAlert()
        alert.messageText = "Leave without saving? Your changes to this file are lost."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Leave")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func save() {
        let name = fileName.trimmingCharacters(in: .whitespaces)
        Task {
            editorStatus = await client.save(name, draft)
            await reload()
            let saved = name.hasSuffix(".json") ? name : name + ".json"
            pickedFile = saved; fileName = saved
        }
    }
}

/// Cadres des lignes de la liste des pull requests (balayage de fermeture).
struct PRRowFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue()) { $1 } }
}

// MARK: - Carte de pause d'un run (T3 desktop : "Why it paused", "Paused at <step>")
// Sous-titre T3 : "<n>th try · <il y a> · tries again by itself in <durée>" ; sinon
// "about to try again by itself", "waits for you to resume it", ou
// "cannot go on until its workflow version is registered again".

enum WorkflowPauseText {
    /// T3 `jf` : "1st try", "2nd try", "3rd try", "4th try", "11th try", "21st try".
    static func ordinalTry(_ n: Int) -> String {
        let tens = n % 100, ones = n % 10
        let suffix = (11...13).contains(tens) ? "th" : ones == 1 ? "st" : ones == 2 ? "nd" : ones == 3 ? "rd" : "th"
        return "\(n)\(suffix) try"
    }
    /// Compte à rebours T3 : "4m", "1h 20m", "2d 3h" ; moins d'une minute compte pour une.
    static func countdown(_ ms: Int64) -> String {
        let r = max(0, ms)
        let days = r / 86_400_000, hours = (r % 86_400_000) / 3_600_000, minutes = (r % 3_600_000) / 60_000
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(r > 0 ? max(1, minutes) : 0)m"
    }
    static func when(retired: Bool, resumesAt: Int64?, now: Int64) -> String {
        if retired { return "cannot go on until its workflow version is registered again" }
        guard let at = resumesAt else { return "waits for you to resume it" }
        return at > now ? "tries again by itself in \(countdown(at - now))" : "about to try again by itself"
    }
}

struct WorkflowPauseCard: View {
    let run: WfRunDTO
    let scheme: ColorScheme
    let onResume: () -> Void

    private var failed: WfBeatDTO? { run.beats?.last { $0.step == run.step && $0.status == "failed" } }
    private var kept: Bool { run.beats?.contains { $0.status == "done" } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Why it paused").font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme))
                .padding(.bottom, 6)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle").font(.system(size: 13)).foregroundStyle(Color.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(failed.map { "Paused at \($0.name)" } ?? "Paused")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(AU.fg(scheme))
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(sub(now: Int64(ctx.date.timeIntervalSince1970 * 1000)))
                            .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                    }
                }
                Spacer()
                Button("Resume", action: onResume).controlSize(.small)
                    .disabled(run.unregistered == true)
            }
            if let d = run.detail, !d.isEmpty {
                Text(d).font(.system(size: 13)).foregroundStyle(AU.fg(scheme)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 12)
            }
            if kept {
                Text("Only the failed step runs again; what finished before it is kept.")
                    .font(.system(size: 12)).foregroundStyle(AU.muted(scheme)).padding(.top, 8)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red.opacity(0.25)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Why it paused")
    }

    private func sub(now: Int64) -> String {
        let attempts = failed?.attempts ?? 0
        let lead = attempts > 0 ? "\(WorkflowPauseText.ordinalTry(attempts)) · " : ""
        return lead + T3.relative(run.updated_ms) + " · "
            + WorkflowPauseText.when(retired: run.unregistered == true, resumesAt: run.resumes_at_ms, now: now)
    }
}

// ── Mesures des listes (FONDATION_ACTIVITY_TIMING_FILE) ──


/// Mesures des pages Issues / Pull requests : temps jusqu'à la première ligne et jusqu'à la liste
/// complète. Actif seulement avec `FONDATION_ACTIVITY_TIMING_FILE` (une ligne JSON par mesure).
@MainActor enum ActivityTiming {
    nonisolated private static let path = ProcessInfo.processInfo.environment["FONDATION_ACTIVITY_TIMING_FILE"]
    private static var starts: [String: Date] = [:]
    private static var firstDone: Set<String> = []

    nonisolated static var enabled: Bool { path != nil }

    /// Début de chargement de la page (montage ou changement de filtre).
    static func start(_ page: String) {
        guard enabled else { return }
        starts[page] = Date()
        firstDone.remove(page)
    }

    /// `first_row` (une fois par démarrage) puis `full_list`. `source` : cache ou network.
    static func mark(_ page: String, _ event: String, source: String, rows: Int) {
        guard let path, let t0 = starts[page] else { return }
        if event == "first_row" {
            guard !firstDone.contains(page) else { return }
            firstDone.insert(page)
        }
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let line = "{\"page\":\"\(page)\",\"event\":\"\(event)\",\"source\":\"\(source)\",\"ms\":\(ms),\"rows\":\(rows),\"at\":\"\(ISO8601DateFormatter().string(from: Date()))\"}\n"
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? line.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
