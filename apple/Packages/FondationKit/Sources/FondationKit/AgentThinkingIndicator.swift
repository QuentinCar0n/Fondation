import SwiftUI

// Ligne vivante de fin de fil pendant un tour, partagée par le Mac et l'iPhone.
// Le style vient du réglage « Working indicator » (Appearance) : Auto, Claude, Codex, Conductor, Minimal.
// Claude : étincelle orange ·✢✳✶✻✽, verbe fantaisiste qui change, reflet, « (12s · ↑ 1.2k tokens · esc to interrupt) ».
// Codex : puce qui respire, « Working » monospaced avec reflet, « (12s • esc to interrupt) ».
// Conductor : pilule douce, points en orbite, dégradé qui glisse (dessin original, pas d'élément copié).
// Minimal : petit arc qui tourne, « Working », chrono.
// Fondation : les deux lames du logo pivotent sur leur arête centrale, l'une après l'autre, « Working » avec reflet, chrono.

/// Style de la ligne vivante de fin de fil.
public enum WorkingIndicatorStyle: String, CaseIterable, Sendable, Identifiable, Codable {
    case auto, fondation, claude, codex, conductor, minimal
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .auto: "Auto"
        case .fondation: "Fondation"
        case .claude: "Claude"
        case .codex: "Codex"
        case .conductor: "Conductor"
        case .minimal: "Minimal"
        }
    }

    public var subtitle: String {
        switch self {
        case .auto: "Follows the theme and the provider."
        case .fondation: "The Fondation mark turning on its spine."
        case .claude: "Orange spark, whimsical verbs."
        case .codex: "Monospaced bullet and timer."
        case .conductor: "Soft pill with orbiting dots."
        case .minimal: "Small spinner and Working."
        }
    }

    /// Styles concrets (sans Auto), pour les aperçus.
    public static let concrete: [WorkingIndicatorStyle] = [.fondation, .claude, .codex, .conductor, .minimal]

    /// Style effectif. Auto : thème Claude ou Codex d'abord, puis fournisseur du fil, sinon Fondation.
    public func resolved(theme: FondationThemeID, providerInstanceId: String) -> WorkingIndicatorStyle {
        guard self == .auto else { return self }
        switch theme {
        case .claude: return .claude
        case .codex: return .codex
        case .fondation:
            let id = providerInstanceId.lowercased()
            if id.contains("codex") || id.contains("openai") { return .codex }
            if id.contains("claude") || id.contains("anthropic") { return .claude }
            return .fondation
        }
    }
}

public struct AgentThinkingIndicator: View {
    public struct Palette: Sendable {
        public var fg: Color
        public var muted: Color
        public var tertiary: Color
        public init(fg: Color, muted: Color, tertiary: Color) {
            self.fg = fg; self.muted = muted; self.tertiary = tertiary
        }
    }

    let explicitStyle: WorkingIndicatorStyle?
    let providerInstanceId: String
    let startedAt: Date?
    let tokens: Int?
    let seed: Int
    let palette: Palette
    @TextSize private var fontSize: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    /// Style choisi dans Appearance (lu à chaque rendu, donc suivi en direct), fournisseur pour Auto.
    public init(providerInstanceId: String, startedAtMs: Int64?, tokens: Int? = nil, seed: String, palette: Palette, fontSize: CGFloat = 14) {
        self.explicitStyle = nil
        self.providerInstanceId = providerInstanceId
        self.startedAt = startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        self.tokens = tokens
        self.seed = Self.hash(seed)
        self.palette = palette
        _fontSize = TextSize(wrappedValue: fontSize)
    }

    /// Style imposé (aperçus).
    public init(style: WorkingIndicatorStyle, startedAt: Date?, tokens: Int? = nil, seed: String, palette: Palette, fontSize: CGFloat = 14) {
        self.explicitStyle = style
        self.providerInstanceId = ""
        self.startedAt = startedAt
        self.tokens = tokens
        self.seed = Self.hash(seed)
        self.palette = palette
        _fontSize = TextSize(wrappedValue: fontSize)
    }

    static func hash(_ s: String) -> Int { s.unicodeScalars.reduce(0) { $0 &+ Int($1.value) } }

    /// threadFeed.ts : isWorking, pas de compactage en cours, dernière ligne pas une réponse en cours d'écriture.
    public static func shows(_ page: TimelinePage) -> Bool {
        let rs = page.thread.runState
        guard rs.isWorking, rs.kind != "compacting" else { return false }
        if let last = page.items.last, last.kind.type == "assistant_message", last.kind.streaming == true {
            // The answer says the turn is live. With the steps open, the row stays: it closes them.
            return TimelineRunningWork.current(runId: rs.runId) == .steps
        }
        return true
    }

    /// Style effectif pour un fil (réglage courant, Auto résolu par le thème puis le fournisseur).
    public static func style(providerInstanceId: String) -> WorkingIndicatorStyle {
        let st = FondationThemeStore.shared
        return st.workingIndicator.resolved(theme: st.theme, providerInstanceId: providerInstanceId)
    }

    public var body: some View {
        let style = explicitStyle.map { $0.resolved(theme: FStyle.theme, providerInstanceId: providerInstanceId) }
            ?? Self.style(providerInstanceId: providerInstanceId)
        Group {
            if reduceMotion {
                // Mouvement réduit : rien ne bouge, seul le chrono avance (1 Hz).
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    AgentWorkingRow(style: style, t: 0, elapsed: elapsed(at: ctx.date), tokens: tokens, seed: seed,
                                    palette: palette, fontSize: fontSize, animated: false)
                }
            } else {
                // 30 i/s au plus, en pause hors écran.
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !visible)) { ctx in
                    AgentWorkingRow(style: style, t: ctx.date.timeIntervalSinceReferenceDate, elapsed: elapsed(at: ctx.date),
                                    tokens: tokens, seed: seed, palette: palette, fontSize: fontSize, animated: true)
                }
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Working")
        .accessibilityValue(startedAt.map { "\(AgentWorkingRow.format(max(0, Int(Date().timeIntervalSince($0)))))" } ?? "")
    }

    private func elapsed(at d: Date) -> Int? { startedAt.map { max(0, Int(d.timeIntervalSince($0))) } }
}

/// Une image de la ligne vivante, à l'instant `t` (secondes). Pure : sert au rendu animé et aux bandes d'images.
public struct AgentWorkingRow: View {
    let style: WorkingIndicatorStyle
    let t: Double
    let elapsed: Int?
    let tokens: Int?
    let seed: Int
    let palette: AgentThinkingIndicator.Palette
    let fontSize: CGFloat
    let animated: Bool

    public init(style: WorkingIndicatorStyle, t: Double, elapsed: Int?, tokens: Int? = nil, seed: Int = 0,
                palette: AgentThinkingIndicator.Palette, fontSize: CGFloat = 14, animated: Bool = true) {
        self.style = style; self.t = t; self.elapsed = elapsed; self.tokens = tokens; self.seed = seed
        self.palette = palette; self.fontSize = fontSize; self.animated = animated
    }

    public var body: some View {
        switch style {
        case .claude, .auto: claudeRow
        case .codex: codexRow
        case .conductor: conductorRow
        case .minimal: minimalRow
        case .fondation: fondationRow
        }
    }

    // MARK: Claude

    /// Cycle de l'étincelle, aller puis retour.
    static let sparkFrames = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]
    static let verbs = ["Thinking", "Pondering", "Musing", "Cogitating", "Percolating", "Brewing", "Mulling", "Noodling",
                        "Simmering", "Synthesizing", "Ruminating", "Marinating", "Conjuring", "Tinkering", "Moseying",
                        "Puttering", "Wrangling", "Crafting", "Spelunking", "Finagling", "Hatching", "Ideating"]
    public static let claudeOrange = Color(red: 0.85, green: 0.47, blue: 0.34)
    static let claudeGlow = Color(red: 1, green: 0.8, blue: 0.68)

    private var claudeRow: some View {
        let frame = animated ? Self.sparkFrames[Int(t * 8) % Self.sparkFrames.count] : "✻"
        let verb = Self.verbs[(Int(animated ? t / 3.2 : 0) + seed) % Self.verbs.count]
        var parts: [String] = []
        if let e = elapsed { parts.append(Self.format(e)) }
        if let k = tokens { parts.append("↑ \(Self.tokens(k)) tokens") }
        return HStack(spacing: 8) {
            Text(frame)
                .font(.system(size: fontSize + 2, weight: .semibold, design: .monospaced))
                .foregroundStyle(Self.claudeOrange)
                .frame(width: 16)
            shimmer(Text("\(verb)…"), base: Self.claudeOrange.opacity(0.78), highlight: Self.claudeGlow,
                    font: .system(size: fontSize, weight: .medium), period: 2.0)
            interruptHint(parts)
                .font(.system(size: fontSize - 1))
                .foregroundStyle(palette.tertiary)
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    /// "(12s · esc to interrupt)" on the Mac. iOS has no esc key: Stop stays in the composer, the
    /// row keeps only the timer and the tokens ("(12s)"), and nothing when there is neither (issue #5).
    private func interruptHint(_ parts: [String]) -> Text {
        #if os(macOS)
        Text("(" + (parts.isEmpty ? "" : parts.joined(separator: " · ") + " · "))
            + Text("esc").fontWeight(.semibold) + Text(" to interrupt)")
        #else
        Text(parts.isEmpty ? "" : "(" + parts.joined(separator: " · ") + ")")
        #endif
    }

    /// Codex hint: "(12s • esc to interrupt)" on the Mac, "(12s)" on iOS (no esc key there).
    nonisolated static func codexHint(_ elapsed: Int?) -> String {
        #if os(macOS)
        elapsed.map { "(\(ElapsedFormat.timer($0)) • esc to interrupt)" } ?? "(esc to interrupt)"
        #else
        elapsed.map { "(\(ElapsedFormat.timer($0)))" } ?? ""
        #endif
    }

    // MARK: Codex

    private var codexRow: some View {
        let mono = Font.system(size: fontSize, weight: .semibold, design: .monospaced)
        // Puce qui pulse doucement (≈ 1,6 s), comme le statut de la CLI.
        let breathe = animated ? 0.35 + 0.65 * (0.5 + 0.5 * cos(t * .pi * 2 / 1.6)) : 1
        return HStack(spacing: 7) {
            Text("•").font(mono).foregroundStyle(palette.fg).opacity(breathe)
                .frame(width: 16)
            shimmer(Text("Working"), base: palette.muted, highlight: palette.fg, font: mono, period: 2.2, width: 0.18)
            Text(Self.codexHint(elapsed))
                .font(.system(size: fontSize - 1, design: .monospaced))
                .foregroundStyle(palette.tertiary)
                .lineLimit(1)
        }
    }

    // MARK: Conductor (original)

    static let conductorA = Color(red: 0.49, green: 0.45, blue: 0.98)   // indigo doux
    static let conductorB = Color(red: 0.27, green: 0.78, blue: 0.86)   // cyan doux

    private var conductorRow: some View {
        let phase = animated ? t.truncatingRemainder(dividingBy: 3.0) / 3.0 : 0.25
        let glow = animated ? 0.5 + 0.5 * sin(t * 2.1) : 0.6
        return HStack(spacing: 7) {
            orbit(size: fontSize + 3)
            Text("Working")
                .font(.system(size: fontSize - 0.5, weight: .medium, design: .rounded))
                .foregroundStyle(palette.fg)
            if let e = elapsed {
                Text(Self.format(e))
                    .font(.system(size: fontSize - 1.5, weight: .medium, design: .rounded))
                    .foregroundStyle(palette.muted)
                    .monospacedDigit()
            }
        }
        .padding(.leading, 6).padding(.trailing, 11).padding(.vertical, 4)
        .background {
            Capsule().fill(LinearGradient(colors: [Self.conductorA.opacity(0.16), Self.conductorB.opacity(0.10), Self.conductorA.opacity(0.16)],
                                          startPoint: UnitPoint(x: -1 + phase * 2, y: 0.5), endPoint: UnitPoint(x: phase * 2, y: 0.5)))
        }
        .overlay {
            Capsule().strokeBorder(AngularGradient(colors: [Self.conductorA.opacity(0.15 + 0.35 * glow), Self.conductorB.opacity(0.55),
                                                            Self.conductorA.opacity(0.15), Self.conductorA.opacity(0.15 + 0.35 * glow)],
                                                   center: .center, angle: .degrees(phase * 360)), lineWidth: 1)
        }
    }

    /// Trois points en orbite autour d'un noyau, chacun avec sa traîne.
    private func orbit(size: CGFloat) -> some View {
        let r = size * 0.34
        let base = animated ? t * 2.6 : 0.6
        return ZStack {
            Circle().fill(LinearGradient(colors: [Self.conductorA, Self.conductorB], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: size * 0.26, height: size * 0.26)
            ForEach(0..<3, id: \.self) { i in
                let a = base + Double(i) * 2 * .pi / 3
                Circle()
                    .fill(i == 0 ? Self.conductorB : Self.conductorA)
                    .frame(width: size * 0.2, height: size * 0.2)
                    .opacity(0.55 + 0.45 * Double(3 - i) / 3)
                    .offset(x: r * cos(a), y: r * sin(a) * 0.9)
            }
        }
        .frame(width: size, height: size)
    }

    // MARK: Minimal

    private var minimalRow: some View {
        let angle = animated ? (t * 400).truncatingRemainder(dividingBy: 360) : 0
        return HStack(spacing: 7) {
            ZStack {
                Circle().stroke(palette.tertiary.opacity(0.35), lineWidth: 1.6)
                Circle().trim(from: 0, to: animated ? 0.28 : 1)
                    .stroke(palette.muted, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .rotationEffect(.degrees(angle))
            }
            .frame(width: fontSize - 2, height: fontSize - 2)
            .frame(width: 16)
            Text("Working").font(.system(size: fontSize - 0.5)).foregroundStyle(palette.muted)
            if let e = elapsed {
                Text(Self.format(e)).font(.system(size: fontSize - 1.5)).foregroundStyle(palette.tertiary).monospacedDigit()
            }
        }
    }

    // MARK: Fondation

    private var fondationRow: some View {
        HStack(spacing: 7) {
            FondationWorkingMark(t: t, size: fontSize + 4, color: palette.fg, animated: animated)
                .frame(width: 16)
            shimmer(Text("Working"), base: palette.muted, highlight: palette.fg,
                    font: .system(size: fontSize - 0.5, weight: .medium), period: 2.4, width: 0.2)
            if let e = elapsed {
                Text(Self.format(e)).font(.system(size: fontSize - 1.5)).foregroundStyle(palette.tertiary).monospacedDigit()
            }
        }
    }

    // MARK: Outils

    /// Reflet qui traverse le texte de gauche à droite toutes les `period` secondes.
    private func shimmer(_ text: Text, base: Color, highlight: Color, font: Font, period: Double, width: Double = 0.25) -> some View {
        let phase = t.truncatingRemainder(dividingBy: period) / period
        let x = -0.4 + phase * 1.8
        return text
            .font(font)
            .foregroundStyle(animated ? base : highlight.opacity(0.9))
            .overlay {
                if animated {
                    LinearGradient(stops: [.init(color: .clear, location: 0),
                                           .init(color: highlight, location: 0.5),
                                           .init(color: .clear, location: 1)],
                                   startPoint: UnitPoint(x: x - width, y: 0.5), endPoint: UnitPoint(x: x + width, y: 0.5))
                        .mask(text.font(font))
                }
            }
    }

    public static func format(_ s: Int) -> String { ElapsedFormat.timer(s) }

    static func tokens(_ n: Int) -> String {
        n < 1000 ? "\(n)" : String(format: "%.1fk", Double(n) / 1000)
    }
}

/// Aperçu vivant d'un style pour le réglage Appearance : chrono qui boucle de 0 à 59 s, jetons qui montent.
public struct WorkingIndicatorPreview: View {
    let style: WorkingIndicatorStyle
    let palette: AgentThinkingIndicator.Palette
    let fontSize: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    public init(style: WorkingIndicatorStyle, palette: AgentThinkingIndicator.Palette, fontSize: CGFloat = 12.5) {
        self.style = style; self.palette = palette; self.fontSize = fontSize
    }

    public var body: some View {
        TimelineView(reduceMotion ? .animation(minimumInterval: 1, paused: !visible)
                                  : .animation(minimumInterval: 1.0 / 30, paused: !visible)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let e = 12 + Int(t) % 48
            AgentWorkingRow(style: style, t: t, elapsed: e, tokens: style == .claude ? 380 + e * 41 : nil, seed: 3,
                            palette: palette, fontSize: fontSize, animated: !reduceMotion)
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .accessibilityHidden(true)
    }
}
