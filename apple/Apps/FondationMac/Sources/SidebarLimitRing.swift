import FondationKit
import SwiftUI

// Jauge des limites d'usage au bout de la barre de compte : un anneau de 15 pt dont l'arc suit la
// limite la plus entamée (Session ou Weekly du fournisseur Claude par défaut). Survol : petite bulle
// avec ce qui reste et l'heure de remise à zéro ; clic : page Usage, onglet Limits.
//
// Les chiffres viennent du rapport GET /api/usage/limits déjà gardé par MacLimitsLoader (mémoire puis
// disque) : l'anneau s'affiche plein dès le premier rendu, sans indicateur de chargement.

/// Ce que l'anneau et sa bulle montrent : le compte retenu et ses fenêtres Session et Weekly.
struct SidebarLimitGauge: Equatable {
    /// Nom du fournisseur ("Claude") et offre du compte ("Max"), pour l'en-tête de la bulle.
    var provider: String
    var plan: String?
    var windows: [MacLimitWindow]

    /// Pourcentage utilisé de la fenêtre la plus entamée, 0 à 100.
    var usedPercent: Int {
        let used = windows.map(\.usedPercent).max() ?? 0
        return max(0, min(100, Int(used.rounded())))
    }

    /// Rapport en cache pour ce serveur, sans réseau.
    @MainActor static func cached(base: URL?) -> SidebarLimitGauge? {
        guard let base else { return nil }
        return from(MacLimitsLoader.cached(base: base))
    }

    /// Fournisseur Claude par défaut d'abord, puis le premier compte lisible d'un autre fournisseur.
    static func from(_ report: MacLimitsLoader.Report?) -> SidebarLimitGauge? {
        guard let pools = report?.pools.filter({ $0.sameAccountAs == nil }), !pools.isEmpty else { return nil }
        var ordered = pools
        if let claude = MacLimitsLoader.pool(for: "claude-default", in: pools) {
            ordered.removeAll { $0.id == claude.id }
            ordered.insert(claude, at: 0)
        }
        for pool in ordered {
            guard let acct = pool.accounts.first(where: { $0.error == nil && !$0.windows.isEmpty }) else { continue }
            let main = acct.windows.filter { ["session", "weekly"].contains($0.label.lowercased()) }
            let plan = acct.plan?.trimmingCharacters(in: .whitespaces)
            return SidebarLimitGauge(provider: pool.label, plan: plan?.isEmpty == false ? plan : nil,
                                     windows: main.isEmpty ? acct.windows : main)
        }
        return nil
    }

    /// Vert sous 50 % utilisés, orange jusqu'à 80 %, rouge au-delà.
    static func tint(_ used: Int) -> Color {
        if used >= 80 { return FStyle.removed }
        if used >= 50 { return FStyle.hex(0xF5A524) }
        return FStyle.done
    }

    var accessibilityLabel: String { "Usage limit \(usedPercent) percent used" }
}

/// L'anneau seul : piste discrète, arc teinté selon l'usage. Sans données, la piste seule.
struct SidebarLimitRing: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let gauge: SidebarLimitGauge?
    var size: CGFloat = 15
    var lineWidth: CGFloat = 2.25

    var body: some View {
        let used = gauge?.usedPercent ?? 0
        ZStack {
            Circle()
                .stroke(FStyle.fg(scheme).opacity(gauge == nil ? (scheme == .dark ? 0.10 : 0.08) : (scheme == .dark ? 0.16 : 0.12)),
                        lineWidth: lineWidth)
            if gauge != nil, used > 0 {
                Circle()
                    .trim(from: 0, to: max(0.04, CGFloat(used) / 100))
                    .stroke(SidebarLimitGauge.tint(used), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .padding(lineWidth / 2)
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.45), value: used)
        .accessibilityHidden(true)
    }
}

/// Zone cliquable posée sur l'anneau de la barre : survol (bulle après un court délai), clic vers
/// la page Usage. L'anneau lui-même est dessiné par la barre, pour que les captures le montrent.
struct SidebarLimitRingButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let gauge: SidebarLimitGauge?
    let action: () -> Void
    /// Bulle visible (réglable pour les captures).
    @State var tooltip = false
    @State private var hover = false
    @State private var pendingShow: Task<Void, Never>?

    init(gauge: SidebarLimitGauge?, tooltip: Bool = false, action: @escaping () -> Void) {
        self.gauge = gauge
        self.action = action
        _tooltip = State(initialValue: tooltip)
    }

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(FStyle.fg(scheme).opacity(hover ? (scheme == .dark ? 0.10 : 0.08) : 0))
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hover = h }
            pendingShow?.cancel()
            if h {
                pendingShow = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { tooltip = true }
                }
            } else {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.1)) { tooltip = false }
            }
        }
        // Bulle au-dessus de l'anneau, bord droit aligné sur la barre (24 pt d'anneau + 8 pt d'écart).
        .overlay(alignment: .bottomTrailing) {
            if tooltip {
                SidebarLimitTooltip(gauge: gauge)
                    .fixedSize()
                    .offset(x: 4, y: -32)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 3)))
                    .zIndex(1)
            }
        }
        .accessibilityLabel(gauge?.accessibilityLabel ?? "Usage limits unavailable")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Opens Usage Limits")
    }

    private var accessibilityValue: String {
        guard let g = gauge else { return "" }
        return g.windows.map { "\($0.label) \($0.remaining) percent left" }.joined(separator: ", ")
    }
}

/// Bulle de survol : fournisseur et offre, puis une ligne par fenêtre ("46% left", "↻ 2h 10m").
struct SidebarLimitTooltip: View {
    @Environment(\.colorScheme) private var scheme
    let gauge: SidebarLimitGauge?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let g = gauge {
                Text(g.plan.map { "\(g.provider) · \($0)" } ?? g.provider)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(FStyle.fg(scheme).opacity(0.55))
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                        ForEach(g.windows) { w in
                            GridRow {
                                HStack(spacing: 6) {
                                    Circle().fill(SidebarLimitGauge.tint(100 - w.remaining)).frame(width: 6, height: 6)
                                    Text(w.label).foregroundStyle(FStyle.textStrong(scheme))
                                }
                                .fixedSize()
                                Text("\(w.remaining)% left")
                                    .monospacedDigit()
                                    .foregroundStyle(FStyle.textStrong(scheme))
                                    .fixedSize()
                                    .gridColumnAlignment(.trailing)
                                Text(MacLimitRefill.label(w, now: ctx.date) ?? "")
                                    .monospacedDigit()
                                    .fixedSize()
                                    .foregroundStyle(FStyle.fg(scheme).opacity(0.55))
                            }
                            .font(.system(size: 12))
                        }
                    }
                    .fixedSize()
                }
            } else {
                Text("Usage limits unavailable")
                    .font(.system(size: 12))
                    .foregroundStyle(FStyle.textStrong(scheme))
            }
            Text("Click for Usage Limits")
                .font(.system(size: 11))
                .fixedSize()
                .foregroundStyle(FStyle.fg(scheme).opacity(0.4))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(scheme == .dark ? FStyle.hex(0x1C1C1C) : .white))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.09), lineWidth: 0.5))
        .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.12), radius: 12, y: 6)
    }
}

// MARK: - Captures (Debug)

#if DEBUG
/// FONDATION_RENDER_ACCOUNT_RING=<dossier> : rend la barre de compte avec l'anneau (bas, moyen, haut,
/// sans données, bulle ouverte), clair et sombre, puis quitte. Compte et chiffres fictifs.
enum SidebarLimitRingSnapshots {
    @MainActor static func runIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_ACCOUNT_RING"] else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var me = SidebarAccountSummary(state: .signedIn, name: "Alex", detail: "a•••@example.com", email: "a•••@example.com",
                                       initials: "AM", seed: "acct-alex", presence: .online)
        me.plan = "Ultra"
        var noPlan = me
        noPlan.plan = ""
        var pending = me
        pending.state = .pending
        let now = Date().timeIntervalSince1970 * 1000
        func gauge(_ session: Double, _ weekly: Double) -> SidebarLimitGauge {
            SidebarLimitGauge(provider: "Claude", plan: "Max", windows: [
                MacLimitWindow(id: "s", label: "Session", usedPercent: session, windowMinutes: 300, resetsAtMs: Int64(now + 2.2 * 3_600_000)),
                MacLimitWindow(id: "w", label: "Weekly", usedPercent: weekly, windowMinutes: 10_080, resetsAtMs: Int64(now + 3.3 * 86_400_000)),
            ])
        }
        let shots: [(String, SidebarAccountSummary, SidebarLimitGauge?, Bool, Bool)] = [
            ("low", me, gauge(18, 31), false, false),
            ("mid", me, gauge(54, 40), false, false),
            ("high", me, gauge(62, 91), false, false),
            ("none", me, nil, false, false),
            ("no-plan", noPlan, gauge(54, 40), false, false),
            ("pending", pending, gauge(18, 31), false, false),
            ("hover", me, gauge(54, 40), true, false),
            ("tooltip", me, gauge(54, 40), false, true),
        ]
        for scheme in [ColorScheme.dark, .light] {
            let tag = scheme == .dark ? "dark" : "light"
            for (name, s, g, hover, tip) in shots {
                write(Shot(summary: s, gauge: g, hover: hover, tooltip: tip), scheme, out.appendingPathComponent("bar-\(name)-\(tag).png"))
            }
        }
        print("account ring snapshots written to \(out.path)")
        exit(0)
    }

    @MainActor private static func write<V: View>(_ view: V, _ scheme: ColorScheme, _ url: URL) {
        let r = ImageRenderer(content: view.environment(\.colorScheme, scheme))
        r.scale = 2
        guard let img = r.cgImage, let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }

    /// Bas de sidebar (256 pt) : une ligne de liste au-dessus, puis la barre et sa bulle éventuelle.
    private struct Shot: View {
        @Environment(\.colorScheme) private var scheme
        let summary: SidebarAccountSummary
        let gauge: SidebarLimitGauge?
        let hover: Bool
        let tooltip: Bool
        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Text("Cleon Business: branches").font(FStyle.small).lineLimit(1)
                    Spacer()
                    Text("20").font(FStyle.small).monospacedDigit()
                }
                .foregroundStyle(FStyle.fg(scheme).opacity(0.45))
                .padding(.horizontal, 18).frame(height: 30)
                SidebarAccountBarLabel(summary: summary, hover: hover, gauge: gauge)
                    .overlay(alignment: .trailing) {
                        SidebarLimitRingButton(gauge: gauge, tooltip: tooltip) {}
                            .padding(.trailing, SidebarAccountBarLabel.ringInset)
                    }
                    .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 8)
            }
            .padding(.top, tooltip ? 84 : 6)
            .frame(width: 256)
            .background(FStyle.sidebarOpaque(scheme))
        }
    }
}
#endif
