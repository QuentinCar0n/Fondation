import Foundation
import SwiftUI

/// Produit derrière un fournisseur, pour son logo. Les instances ACP ont toutes le driver `acp` :
/// la marque vient du champ `brand` du démon (lu du binaire), sinon de l'id ou du nom de l'instance.
public enum ProviderBrand: String, CaseIterable, Sendable {
    case claude, codex, antigravity, opencode, gemini, kiro, pi, grok, qwen, goose, cursor, kimi, muse

    /// Marques dessinées ici en vecteur, d'après les fichiers officiels (voir `ProviderBrandMark`).
    /// Claude, Codex et Antigravity gardent les icônes T3 des apps.
    public var hasVectorMark: Bool {
        switch self {
        case .opencode, .gemini, .kiro, .pi: true
        default: false
        }
    }

    /// Marque d'un indice (marque du démon, driver, id d'instance, binaire ou nom). Le premier indice
    /// reconnu gagne ; `acp` et les noms inconnus ne donnent rien.
    public static func resolve(_ hints: String?...) -> ProviderBrand? {
        resolve(hints)
    }

    public static func resolve(_ hints: [String?]) -> ProviderBrand? {
        for raw in hints.compactMap({ $0 }) {
            let h = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if h.isEmpty { continue }
            if let b = ProviderBrand(rawValue: h) { return b }
            if let b = known.brand(for: h) { return b }
            if let b = fromText(h) { return b }
        }
        return nil
    }

    private static func fromText(_ h: String) -> ProviderBrand? {
        let pairs: [(String, ProviderBrand)] = [
            ("opencode", .opencode), ("gemini", .gemini), ("kiro", .kiro), ("claude", .claude),
            ("anthropic", .claude), ("codex", .codex), ("openai", .codex), ("antigravity", .antigravity),
            ("grok", .grok), ("qwen", .qwen), ("goose", .goose), ("cursor", .cursor), ("kimi", .kimi),
            ("muse", .muse),
        ]
        if let hit = pairs.first(where: { h.contains($0.0) }) { return hit.1 }
        if h == "agy" || h.hasPrefix("agy ") { return .antigravity }
        // « pi » seulement en mot entier (pas « api », « pipeline »).
        let words = h.split { !($0.isLetter || $0.isNumber) }
        if words.first == "pi" { return .pi }
        return nil
    }

    /// Noms et ids d'instance déjà vus chez le démon : une instance renommée (« Work ») garde le
    /// logo de son binaire dans les vues qui n'ont que son nom (sélecteur de modèle, lignes de fil).
    public static func register(_ providers: [ProviderInstanceStatus]) {
        var map: [String: ProviderBrand] = [:]
        for p in providers {
            guard let b = resolve(p.brand, p.driverKind == "acp" ? nil : p.driverKind, p.instanceId) else { continue }
            map[p.instanceId.lowercased()] = b
            map[p.label.lowercased()] = b
        }
        known.replace(map)
    }

    private static let known = KnownBrands()
}

private final class KnownBrands: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: ProviderBrand] = [:]
    func brand(for key: String) -> ProviderBrand? { lock.lock(); defer { lock.unlock() }; return map[key] }
    func replace(_ m: [String: ProviderBrand]) { lock.lock(); map = m; lock.unlock() }
}

// MARK: - Marques vectorielles officielles

/// Tracé SVG (M L H V C Z, absolus et relatifs) mis à l'échelle de sa viewBox dans le cadre.
struct BrandPath: Shape {
    let path: Path
    let viewBox: CGRect

    init(_ d: String, viewBox: CGRect) {
        self.path = BrandPath.parse(d)
        self.viewBox = viewBox
    }

    func path(in r: CGRect) -> Path {
        let s = min(r.width / viewBox.width, r.height / viewBox.height)
        let dx = r.minX + (r.width - viewBox.width * s) / 2 - viewBox.minX * s
        let dy = r.minY + (r.height - viewBox.height * s) / 2 - viewBox.minY * s
        return path.applying(CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: dx, ty: dy))
    }

    static func parse(_ d: String) -> Path {
        var p = Path()
        let c = Array(d.utf8)
        var i = 0
        var cmd: UInt8 = 0
        var cur = CGPoint.zero, start = CGPoint.zero
        func skip() { while i < c.count, c[i] == 32 || c[i] == 44 || c[i] == 10 || c[i] == 9 { i += 1 } }
        func num() -> CGFloat {
            skip()
            let s = i
            if i < c.count, c[i] == 45 || c[i] == 43 { i += 1 }
            var dot = false
            while i < c.count {
                let ch = c[i]
                if ch >= 48 && ch <= 57 { i += 1 } else if ch == 46 && !dot { dot = true; i += 1 } else { break }
            }
            return CGFloat(Double(String(decoding: c[s..<i], as: UTF8.self)) ?? 0)
        }
        while true {
            skip()
            if i >= c.count { break }
            let ch = c[i]
            if (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) { cmd = ch; i += 1 }
            let rel = cmd >= 97
            let o = rel ? cur : .zero
            switch cmd | 0x20 {
            case 109: cur = CGPoint(x: o.x + num(), y: o.y + num()); start = cur; p.move(to: cur); cmd = rel ? 108 : 76
            case 108: cur = CGPoint(x: o.x + num(), y: o.y + num()); p.addLine(to: cur)
            case 104: cur = CGPoint(x: (rel ? cur.x : 0) + num(), y: cur.y); p.addLine(to: cur)
            case 118: cur = CGPoint(x: cur.x, y: (rel ? cur.y : 0) + num()); p.addLine(to: cur)
            case 99:
                let c1 = CGPoint(x: o.x + num(), y: o.y + num()), c2 = CGPoint(x: o.x + num(), y: o.y + num())
                cur = CGPoint(x: o.x + num(), y: o.y + num()); p.addCurve(to: cur, control1: c1, control2: c2)
            case 122: p.closeSubpath(); cur = start
            default: i += 1
            }
        }
        return p
    }
}

/// Marques des fichiers officiels, tracés recopiés tels quels :
/// - OpenCode : `packages/identity/mark.svg` du dépôt github.com/anomalyco/opencode (ex sst/opencode).
///   Monochrome : le cadre prend la couleur du texte, le bloc intérieur la même à 35 % (fichiers
///   officiels clair et sombre : blanc et #5A5858, #17181C et #E6E5E6).
/// - Gemini : étincelle `gemini_sparkle_v002` de gemini.google.com (gstatic.com/lamda/images),
///   dégradé #9168C0, #5684D1, #1BA1E3.
/// - Kiro : `icon.svg` de kiro.dev (fantôme blanc sur carré #9046FF).
/// - Pi : `apps/p4-mac/App/AppIcon.icon/Assets/pi-logo.svg` du dépôt github.com/earendil-works/pi.
enum BrandPaths {
    static let opencodeBox = CGRect(x: 96, y: 96, width: 320, height: 320)
    static let opencodeFrame = BrandPath("M384 416H128V96H384V416ZM320 160H192V352H320V160Z", viewBox: opencodeBox)
    static let opencodeBlock = BrandPath("M320 224V352H192V224H320Z", viewBox: opencodeBox)

    static let geminiSpark = BrandPath(
        "M14 28C14 26.0633 13.6267 24.2433 12.88 22.54C12.1567 20.8367 11.165 19.355 9.905 18.095C8.645 16.835 7.16333 15.8433 5.46 15.12C3.75667 14.3733 1.93667 14 0 14C1.93667 14 3.75667 13.6383 5.46 12.915C7.16333 12.1683 8.645 11.165 9.905 9.905C11.165 8.645 12.1567 7.16333 12.88 5.46C13.6267 3.75667 14 1.93667 14 0C14 1.93667 14.3617 3.75667 15.085 5.46C15.8317 7.16333 16.835 8.645 18.095 9.905C19.355 11.165 20.8367 12.1683 22.54 12.915C24.2433 13.6383 26.0633 14 28 14C26.0633 14 24.2433 14.3733 22.54 15.12C20.8367 15.8433 19.355 16.835 18.095 18.095C16.835 19.355 15.8317 20.8367 15.085 22.54C14.3617 24.2433 14 26.0633 14 28Z",
        viewBox: CGRect(x: 0, y: 0, width: 28, height: 28))

    static let kiroBox = CGRect(x: 0, y: 0, width: 1200, height: 1200)
    static let kiroGhost = BrandPath(
        "M398.554 818.914C316.315 1001.03 491.477 1046.74 620.672 940.156C658.687 1059.66 801.052 970.473 852.234 877.795C964.787 673.567 919.318 465.357 907.64 422.374C827.637 129.443 427.623 128.946 358.8 423.865C342.651 475.544 342.402 534.18 333.458 595.051C328.986 625.86 325.507 645.488 313.83 677.785C306.873 696.424 297.68 712.819 282.773 740.645C259.915 783.881 269.604 867.113 387.87 823.883L399.051 818.914H398.554Z",
        viewBox: kiroBox)
    static let kiroEyes = BrandPath(
        "M636.123 549.353C603.328 549.353 598.359 510.097 598.359 486.742C598.359 465.623 602.086 448.977 609.293 438.293C615.504 428.852 624.697 424.131 636.123 424.131C647.555 424.131 657.492 428.852 664.447 438.541C672.398 449.474 676.623 466.12 676.623 486.742C676.623 525.998 661.471 549.353 636.375 549.353H636.123Z M771.24 549.353C738.445 549.353 733.477 510.097 733.477 486.742C733.477 465.623 737.203 448.977 744.41 438.293C750.621 428.852 759.814 424.131 771.24 424.131C782.672 424.131 792.609 428.852 799.564 438.541C807.516 449.474 811.74 466.12 811.74 486.742C811.74 525.998 796.588 549.353 771.492 549.353H771.24Z",
        viewBox: kiroBox)

    static let piBox = CGRect(x: 0, y: 0, width: 560, height: 560)
    static let piRight = BrandPath("M560 560H420V280H560V560Z", viewBox: piBox)
    static let piTop = BrandPath("M420 0V280H280V140H0V0H420Z", viewBox: piBox)
    static let piLeft = BrandPath("M140 560H0V140H140V280H280V420H140V560Z", viewBox: piBox)
}

/// Logo vectoriel officiel d'un fournisseur ACP. `tint` remplace la couleur du texte pour les marques
/// monochromes (OpenCode) ; les marques en couleur (Gemini, Kiro, Pi) gardent leurs couleurs.
public struct ProviderBrandMark: View {
    let brand: ProviderBrand
    let size: CGFloat
    let tint: Color?

    public init(brand: ProviderBrand, size: CGFloat, tint: Color? = nil) {
        self.brand = brand
        self.size = size
        self.tint = tint
    }

    public var body: some View {
        Group {
            switch brand {
            case .opencode:
                let fg = tint ?? Color.primary
                ZStack {
                    BrandPaths.opencodeBlock.fill(fg.opacity(0.35))
                    BrandPaths.opencodeFrame.fill(fg, style: FillStyle(eoFill: true))
                }
            case .gemini:
                // Le dégradé radial officiel (centre 2.78, 11.38 ; rotation 18.68° ; rayon 29.8 sur
                // l'axe du dégradé) est quasi linéaire sur l'étincelle : même axe et mêmes arrêts.
                BrandPaths.geminiSpark.fill(LinearGradient(
                    stops: [
                        .init(color: Color(providerHex: "#9168C0")!, location: 0.0671),
                        .init(color: Color(providerHex: "#5684D1")!, location: 0.3426),
                        .init(color: Color(providerHex: "#1BA1E3")!, location: 0.6721),
                    ],
                    startPoint: UnitPoint(x: 2.779 / 28, y: 11.380 / 28),
                    endPoint: UnitPoint(x: 31.010 / 28, y: 20.926 / 28)))
            case .kiro:
                ZStack {
                    RoundedRectangle(cornerRadius: size * 260 / 1200, style: .continuous).fill(Color(providerHex: "#9046FF")!)
                    BrandPaths.kiroGhost.fill(Color.white)
                    BrandPaths.kiroEyes.fill(Color.black)
                }
            case .pi:
                ZStack {
                    BrandPaths.piRight.fill(Color(providerHex: "#f1be58")!)
                    BrandPaths.piTop.fill(Color(providerHex: "#f08f88")!)
                    BrandPaths.piLeft.fill(Color(providerHex: "#4d9abf")!)
                }
                .padding(size * 0.06)
            default:
                ProviderInitialsMark(label: brand.rawValue, size: size)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Repli sans marque connue : initiales sur une pastille discrète (fond et filet à faible opacité de
/// la couleur du texte), lisible en clair et en sombre.
public struct ProviderInitialsMark: View {
    let text: String
    let size: CGFloat

    public init(label: String, size: CGFloat) {
        self.text = ProviderInitialsMark.initials(label)
        self.size = size
    }

    /// Initiales sans la mention entre parenthèses (« Gemini CLI (ACP) » donne « GC »), une seule
    /// lettre sous 14 pt.
    static func initials(_ label: String) -> String {
        var base = label
        if let r = base.range(of: "(") { base = String(base[..<r.lowerBound]) }
        let ini = ProviderAppearance.initials(base.trimmingCharacters(in: .whitespaces).isEmpty ? label : base)
        return ini
    }

    public var body: some View {
        let shown = size < 14 ? String(text.prefix(1)) : text
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(Color.primary.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
            .overlay(
                Text(shown)
                    .font(.system(size: size * (shown.count > 1 ? 0.42 : 0.56), weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.7))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            )
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - Statut de la liste de modèles

public extension ProviderInstanceStatus {
    /// The version as shown next to the name: "v2.1.3" for a number, the raw tag
    /// otherwise ("acp-v1" stays "acp-v1", never "vacp-v1").
    var versionTag: String? {
        guard let first = version?.split(separator: " ").first else { return nil }
        return first.first?.isNumber == true ? "v\(first)" : String(first)
    }

    /// Fin de la ligne d'un fournisseur installé dans les réglages : nombre de modèles listés par le
    /// fournisseur, ou ce qui manque (connexion, réponse de l'agent).
    var modelStatusText: String {
        if authRequired == "credentials" { return "Connect to load models" }
        switch modelSource {
        case "signin": return "Sign in to load models"
        case "unresponsive": return models.count > 1 ? "\(models.count) models · last check failed" : "No reply to the model check"
        case "default": return "Agent default model only"
        default:
            if authRequired == "external" { return "Sign in to load models" }
            return models.count == 1 ? "1 model" : "\(models.count) models"
        }
    }

    /// Aide affichée sous la liste quand le fournisseur ne liste pas ses modèles, sinon nil.
    var modelStatusHelp: String? {
        let bin = brand ?? label
        switch modelSource {
        case "signin":
            return "\(label) asks for a sign-in before it lists its models. Sign in with the \(bin) CLI in a terminal, then refresh models."
        case "unresponsive":
            return "\(label) did not answer the model check within 25 seconds. It may be waiting for a sign-in in the browser: run \(bin) in a terminal once, then refresh models."
        case "default":
            return "\(label) does not publish a model list over ACP. Threads use its default model."
        default:
            return nil
        }
    }

    /// « Listed by OpenCode · 2 min ago » quand la liste vient du fournisseur en direct.
    func modelsListedText(now: Date = Date()) -> String? {
        guard modelSource == "agent" || modelsRefreshedAt != nil else { return nil }
        var s = "Listed live by \(label)"
        if let t = modelsRefreshedAt {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .short
            s += " · " + f.localizedString(for: Date(timeIntervalSince1970: t), relativeTo: now)
        }
        return s
    }
}

public extension ModelDescriptor {
    /// Sous-titre d'un modèle d'agent : fournisseur amont et id complet quand le nom court le cache.
    var routeSubtitle: String? {
        var parts: [String] = []
        if let u = upstream, !u.isEmpty { parts.append(u) }
        if id != label { parts.append(id) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
