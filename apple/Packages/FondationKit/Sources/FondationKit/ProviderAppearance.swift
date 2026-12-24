import SwiftUI

/// Marque d'un compte fournisseur,
/// plus un libellé de badge et une typographie propres à Fondation.
public struct ProviderAppearance: Sendable, Equatable, Hashable {
    public var accentColor: String?
    public var badgeLabel: String?
    public var fontDesign: String?
    public var fontWeight: String?

    public init(accentColor: String? = nil, badgeLabel: String? = nil, fontDesign: String? = nil, fontWeight: String? = nil) {
        self.accentColor = accentColor
        self.badgeLabel = badgeLabel
        self.fontDesign = fontDesign
        self.fontWeight = fontWeight
    }

    /// N'affiche le badge que si l'instance a une couleur.
    public var showsBadge: Bool { accentColor.flatMap(Color.init(providerHex:)) != nil }

    /// Texte du badge : libellé choisi, sinon initiales du nom.
    public func badgeText(for name: String) -> String {
        let b = (badgeLabel ?? "").trimmingCharacters(in: .whitespaces)
        return b.isEmpty ? Self.initials(name) : String(b.prefix(3))
    }

    /// Couleur par défaut du sélecteur (`#2563eb`) puis une palette courte ; « Custom » ouvre le
    /// sélecteur libre, comme le nuancier HSV.
    public static let presets: [(name: String, hex: String)] = [
        ("Blue", "#2563eb"), ("Green", "#05980c"), ("Teal", "#0d9488"), ("Cyan", "#0891b2"),
        ("Violet", "#7c3aed"), ("Pink", "#db2777"), ("Red", "#dc2626"), ("Orange", "#ea580c"),
        ("Amber", "#d97706"), ("Slate", "#64748b"),
    ]

    public static let fontDesigns: [(id: String, label: String)] = [
        ("default", "Default"), ("rounded", "Rounded"), ("serif", "Serif"), ("monospaced", "Monospaced"),
    ]
    public static let fontWeights: [(id: String, label: String)] = [("regular", "Regular"), ("bold", "Bold")]

    /// Initiales du badge : première lettre du premier et du dernier mot, ou deux premières lettres
    /// d'un mot seul (« Claude Work » donne « CW », « Perso » donne « PE »). Même règle que fondationd.
    public static func initials(_ label: String) -> String {
        let words = label.split { !($0.isLetter || $0.isNumber) }.map(String.init)
        guard let first = words.first else { return "?" }
        if words.count == 1 { return String(first.prefix(2)).uppercased() }
        return (String(first.prefix(1)) + String(words.last!.prefix(1))).uppercased()
    }

    public var swiftUIDesign: Font.Design {
        switch fontDesign {
        case "rounded": return .rounded
        case "serif": return .serif
        case "monospaced": return .monospaced
        default: return .default
        }
    }

    public var isBold: Bool { fontWeight == "bold" }

    /// Police du nom du compte à cette taille (poids `base` sauf si le compte est en gras).
    public func nameFont(size: CGFloat, base: Font.Weight = .regular) -> TextFont {
        .scaled(size, weight: isBold ? .bold : base, design: swiftUIDesign)
    }
}

public extension Color {
    /// `#rgb` ou `#rrggbb`.
    init?(providerHex raw: String) {
        var h = raw.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        self.init(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    /// Texte lisible sur cette couleur.
    static func providerForeground(onHex raw: String) -> Color {
        var h = raw.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return .white }
        func lin(_ c: UInt32) -> Double { let s = Double(c) / 255; return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
        let l = 0.2126 * lin((v >> 16) & 0xFF) + 0.7152 * lin((v >> 8) & 0xFF) + 0.0722 * lin(v & 0xFF)
        return l > 0.4 ? .black : .white
    }
}

/// Pastille arrondie aux initiales du compte, dans sa couleur (badge du sélecteur de modèle).
public struct ProviderAccountBadge: View {
    let text: String
    let appearance: ProviderAppearance
    var size: CGFloat

    public init(name: String, appearance: ProviderAppearance, size: CGFloat = 14) {
        self.text = appearance.badgeText(for: name)
        self.appearance = appearance
        self.size = size
    }

    public var body: some View {
        let hex = appearance.accentColor ?? "#64748b"
        let fill = Color(providerHex: hex) ?? .gray
        Text(text)
            .font(.system(size: size * 0.62, weight: appearance.isBold ? .heavy : .semibold, design: appearance.swiftUIDesign))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .foregroundStyle(Color.providerForeground(onHex: hex))
            .padding(.horizontal, size * 0.22)
            .frame(minWidth: size, minHeight: size, maxHeight: size)
            .background(fill, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// Logo du fournisseur avec le badge du compte en bas à droite.
public struct ProviderAccountMark<Logo: View>: View {
    let name: String
    let appearance: ProviderAppearance
    let badgeSize: CGFloat
    let logo: Logo

    public init(name: String, appearance: ProviderAppearance, badgeSize: CGFloat = 11, @ViewBuilder logo: () -> Logo) {
        self.name = name
        self.appearance = appearance
        self.badgeSize = badgeSize
        self.logo = logo()
    }

    public var body: some View {
        logo.overlay(alignment: .bottomTrailing) {
            if appearance.showsBadge {
                ProviderAccountBadge(name: name, appearance: appearance, size: badgeSize)
                    .fixedSize()
                    .offset(x: badgeSize * 0.3, y: badgeSize * 0.3)
            }
        }
    }
}

/// Hex `#rrggbb` d'une couleur CoreGraphics, ramenée en sRGB.
public func providerHex(_ cg: CGColor) -> String? {
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let c = cg.converted(to: srgb, intent: .defaultIntent, options: nil)?.components, c.count >= 3 else { return nil }
    func b(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
    return String(format: "#%02x%02x%02x", b(c[0]), b(c[1]), b(c[2]))
}

/// Réglages d'apparence d'un compte : aperçu en direct du badge, palette (presets plus couleur libre),
/// libellé du badge et typographie. Partagé par les réglages Mac et iOS.
public struct ProviderAppearanceEditor<Logo: View>: View {
    let name: String
    @Binding var appearance: ProviderAppearance
    let logo: Logo
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(name: String, appearance: Binding<ProviderAppearance>, @ViewBuilder logo: () -> Logo) {
        self.name = name
        self._appearance = appearance
        self.logo = logo()
    }

    private var displayName: String { name.trimmingCharacters(in: .whitespaces).isEmpty ? "Claude" : name }

    private var customColor: Binding<CGColor> {
        Binding(
            get: { (appearance.accentColor.flatMap(Color.init(providerHex:)) ?? Color(providerHex: "#2563eb")!).resolve(in: EnvironmentValues()).cgColor },
            set: { appearance.accentColor = providerHex($0) }
        )
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            preview
            VStack(alignment: .leading, spacing: 8) {
                Text("Accent color").textFont(13, weight: .medium).foregroundStyle(.secondary)
                swatches
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Badge label").textFont(13, weight: .medium).foregroundStyle(.secondary)
                TextField(ProviderAppearance.initials(displayName), text: Binding(
                    get: { appearance.badgeLabel ?? "" },
                    set: { v in
                        let t = String(v.filter { !$0.isWhitespace }.prefix(3))
                        appearance.badgeLabel = t.isEmpty ? nil : t
                    }))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Badge label")
                Text("Up to 3 characters. Empty uses the initials of the name.").textFont(12).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Typography").textFont(13, weight: .medium).foregroundStyle(.secondary)
                FSegmentedPicker("Font", selection: Binding(get: { appearance.fontDesign ?? "default" },
                                                            set: { appearance.fontDesign = $0 == "default" ? nil : $0 }), showsTitle: true) {
                    ForEach(ProviderAppearance.fontDesigns, id: \.id) { d in
                        Text(d.label).textFont(13, design: ProviderAppearance(fontDesign: d.id).swiftUIDesign).tag(d.id)
                    }
                }
                FSegmentedPicker("Weight", selection: Binding(get: { appearance.fontWeight ?? "regular" },
                                                              set: { appearance.fontWeight = $0 == "regular" ? nil : $0 }), showsTitle: true) {
                    ForEach(ProviderAppearance.fontWeights, id: \.id) { w in Text(w.label).tag(w.id) }
                }
            }
        }
    }

    private var preview: some View {
        // Accessibility text sizes: one line has no room for both, the badge goes under the name.
        let large = typeSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 0))
        return HStack(spacing: 10) {
            ProviderAccountMark(name: displayName, appearance: appearance, badgeSize: 12) { logo }
                .frame(width: 26, height: 26)
            layout {
                Text(displayName).textFont(appearance.nameFont(size: 15, base: .medium)).lineLimit(large ? 2 : 1)
                if !large { Spacer(minLength: 28) }
                if appearance.showsBadge {
                    ProviderAccountBadge(name: displayName, appearance: appearance, size: 20)
                } else {
                    Text("No color").textFont(12).foregroundStyle(.secondary)
                }
            }
            if large { Spacer(minLength: 0) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.06)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Preview: \(displayName), badge \(appearance.badgeText(for: displayName))")
    }

    private var swatches: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 30, maximum: 34), spacing: 8)], alignment: .leading, spacing: 8) {
            Button { appearance.accentColor = nil } label: {
                Circle().strokeBorder(Color.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                    .overlay(Image(systemName: "slash.circle").glyphFont(13).foregroundStyle(.secondary))
                    .frame(width: 28, height: 28)
                    .overlay(Circle().strokeBorder(Color.primary, lineWidth: appearance.accentColor == nil ? 2 : 0).padding(-3))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("No color")
            ForEach(ProviderAppearance.presets, id: \.hex) { p in
                Button { appearance.accentColor = p.hex } label: {
                    Circle().fill(Color(providerHex: p.hex) ?? .gray).frame(width: 28, height: 28)
                        .overlay(Circle().strokeBorder(Color.primary, lineWidth: appearance.accentColor?.lowercased() == p.hex ? 2 : 0).padding(-3))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(p.name)
                .accessibilityAddTraits(appearance.accentColor?.lowercased() == p.hex ? .isSelected : [])
            }
            ColorPicker("Custom color", selection: customColor, supportsOpacity: false)
                .labelsHidden()
                .frame(width: 28, height: 28)
                .accessibilityLabel("Custom color")
        }
    }
}

/// Nom et marque de chaque instance du démon, injectés à la racine des apps pour que les lignes de
/// fil (vues `Equatable`, sans store) dessinent le badge du compte.
public struct ProviderMarks: Equatable, Sendable {
    public struct Mark: Equatable, Sendable {
        public let name: String
        public let driverKind: String
        public let appearance: ProviderAppearance
    }
    public var byInstance: [String: Mark] = [:]

    public init() {}

    public init(_ providers: [ProviderInstanceStatus]) {
        for p in providers {
            byInstance[p.instanceId] = Mark(name: p.label, driverKind: p.driverKind, appearance: p.appearance)
        }
    }

    public subscript(_ instanceId: String) -> Mark? { byInstance[instanceId] }
}

public extension EnvironmentValues {
    @Entry var providerMarks = ProviderMarks()
}
