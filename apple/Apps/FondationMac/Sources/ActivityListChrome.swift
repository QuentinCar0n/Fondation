import SwiftUI
import FondationKit

// Listes Issues / Pull requests : barre unique de 44 pt (titre, recherche, contrôles groupés),
// lignes calmes (titre léger, ligne méta discrète, étiquettes atténuées), squelette et états.

// ── Icônes d'état ──

extension AUGlyph {
    /// lucide git-pull-request-draft.
    static let prDraft = AUGlyph(elements: ["circle 18 18 3", "circle 6 6 3", "M18 6V5", "M18 11v-1", "M6 9v12"])
    /// lucide more-horizontal.
    static let moreHorizontal = AUGlyph(elements: ["circle 12 12 1", "circle 19 12 1", "circle 5 12 1"])
    /// lucide circle-x.
    static let circleX = AUGlyph(elements: ["circle 12 12 10", "m15 9-6 6", "m9 9 6 6"])
}

enum ActivityStatus {
    case issueOpen, issueClosed, prOpen, prDraft, prMerged, prClosed

    static func issue(_ state: String) -> ActivityStatus { state.uppercased() == "OPEN" ? .issueOpen : .issueClosed }

    static func pullRequest(_ pr: PullRequestSummary) -> ActivityStatus {
        switch pr.state.uppercased() {
        case "MERGED": .prMerged
        case "CLOSED": .prClosed
        default: pr.isDraft ? .prDraft : .prOpen
        }
    }

    var glyph: AUGlyph {
        switch self {
        case .issueOpen: .circleDot
        case .issueClosed: .circleCheck
        case .prOpen: .prOpen
        case .prDraft: .prDraft
        case .prMerged: .merge
        case .prClosed: .prClosed
        }
    }

    var label: String {
        switch self {
        case .issueOpen, .prOpen: "Open"
        case .issueClosed: "Closed"
        case .prDraft: "Draft"
        case .prMerged: "Merged"
        case .prClosed: "Closed"
        }
    }

    func color(_ s: ColorScheme) -> Color {
        switch self {
        case .issueOpen, .prOpen: FStyle.done
        case .issueClosed, .prMerged: FStyle.hex(0xA371F7)
        case .prClosed: FStyle.removed
        case .prDraft: AU.muted(s)
        }
    }
}

struct ActivityStatusIcon: View {
    @Environment(\.colorScheme) private var scheme
    let status: ActivityStatus
    var body: some View {
        AUIcon(glyph: status.glyph, size: 15, color: status.color(scheme))
            .frame(width: 16, height: 16)
            .help(status.label)
            .accessibilityLabel(status.label)
    }
}

// ── Puces ──

/// Étiquette atténuée : pastille de couleur peu saturée + texte gris, 18 pt.
struct ActivityLabelChip: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(FStyle.badgeTint(for: name).opacity(scheme == .dark ? 0.75 : 0.9)).frame(width: 6, height: 6)
            Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(AU.muted(scheme)).lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(height: 18)
        .background(Capsule().fill(AU.fg(scheme).opacity(0.04)))
        .overlay(Capsule().strokeBorder(AU.fg(scheme).opacity(0.07), lineWidth: 1))
        .fixedSize()
    }
}

/// Au plus `maxShown` étiquettes (2 par défaut), puis "+N" ; la liste complète en info-bulle.
struct ActivityLabelStrip: View {
    @Environment(\.colorScheme) private var scheme
    let labels: [String]
    var maxShown = 2
    var body: some View {
        let shown = min(maxShown, labels.count)
        HStack(spacing: 4) {
            ForEach(labels.prefix(shown), id: \.self) { ActivityLabelChip(name: $0) }
            if labels.count > shown {
                Text("+\(labels.count - shown)").font(.system(size: 11, weight: .medium)).foregroundStyle(AU.muted(scheme))
                    .padding(.horizontal, 5).frame(height: 18)
                    .background(Capsule().fill(AU.fg(scheme).opacity(0.04)))
                    .fixedSize()
            }
        }
        .help(labels.joined(separator: ", "))
    }
}

/// Puce d'état (checks, revue) : icône 10 + libellé 11, teinte discrète.
struct ActivityStateChip: View {
    @Environment(\.colorScheme) private var scheme
    let glyph: AUGlyph
    let title: String
    let tint: Color
    var body: some View {
        HStack(spacing: 4) {
            AUIcon(glyph: glyph, size: 11, color: tint)
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(AU.fg(scheme).opacity(0.78)).lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(height: 20)
        .background(Capsule().fill(tint.opacity(0.10)))
        .fixedSize()
    }
}

// ── Lignes ──

/// Fond d'une ligne : survol discret, sélection bleue (clavier ou dernière ligne ouverte).
struct ActivityRowChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var hover: Bool
    var selected: Bool
    var danger = false
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(shape.fill(danger ? FStyle.removed.opacity(0.12)
                : selected ? AU.accent.opacity(scheme == .dark ? 0.16 : 0.10)
                : hover ? AU.fg(scheme).opacity(0.045) : .clear))
            .overlay(shape.strokeBorder(selected ? AU.accent.opacity(0.35) : .clear, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

/// Ligne méta : avatar du dépôt, nom, #n, auteur, âge, puis étiquettes. Quand la place manque,
/// les étiquettes partent d'abord, puis le nom du dépôt (l'avatar reste), puis l'auteur.
struct ActivityMetaLine: View {
    @Environment(\.colorScheme) private var scheme
    let projectName: String
    let number: UInt64
    let author: String
    let updatedAt: String
    var labels: [String] = []

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(repo: true, author: true, labels: 2)
            line(repo: true, author: true, labels: 0)
            line(repo: true, author: true, labels: -1)
            line(repo: false, author: true, labels: -1)
            line(repo: false, author: false, labels: -1)
        }
        .font(.system(size: 12))
        .foregroundStyle(AU.muted(scheme))
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 18)
        .clipped()
    }

    /// `labels` : étiquettes montrées (2 ou 0 = seulement "+N"), -1 = aucune.
    private func line(repo: Bool, author showAuthor: Bool, labels shown: Int) -> some View {
        HStack(spacing: 5) {
            ProjectBadge(name: projectName).scaleEffect(0.78).frame(width: 14, height: 14)
                .help(projectName)
            if repo { Text(projectName) }
            Text("#\(number)").monospacedDigit()
            if showAuthor { dot; Text(author) }
            dot
            Text(activityRelative(updatedAt))
                .help(TimestampFormat.current.dayTime(activityDate(updatedAt)))
            if shown >= 0, !labels.isEmpty {
                ActivityLabelStrip(labels: labels, maxShown: shown).padding(.leading, 4)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }

    private var dot: some View { Text("·").foregroundStyle(AU.muted(scheme).opacity(0.7)) }
}

struct ActivityRowTitle: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var body: some View {
        Text(title)
            .font(.system(size: 14, weight: .regular))
            .foregroundStyle(AU.fg(scheme).opacity(0.94))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(height: 20)
            .help(title)
    }
}

// ── Squelette (vrai premier chargement uniquement) ──

struct ActivitySkeletonList: View {
    @Environment(\.colorScheme) private var scheme
    var rows = 9
    @State private var pulse = false
    private static let widths: [CGFloat] = [0.62, 0.48, 0.71, 0.55, 0.4, 0.66, 0.52, 0.58, 0.45, 0.69]

    var body: some View {
        GeometryReader { g in
            VStack(spacing: 2) {
                ForEach(0..<rows, id: \.self) { i in
                    HStack(alignment: .top, spacing: 12) {
                        Circle().fill(bar).frame(width: 15, height: 15).padding(.top, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            Capsule().fill(bar).frame(width: max(120, (g.size.width - 60) * Self.widths[i % Self.widths.count]), height: 10)
                            Capsule().fill(bar.opacity(0.7)).frame(width: 180, height: 8)
                        }
                        .padding(.top, 4)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .frame(height: 56, alignment: .top)
                }
            }
        }
        .opacity(pulse ? 0.55 : 1)
        .animation(FMotion.looping(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)), value: pulse)
        .onAppear { pulse = true }
        .accessibilityLabel("Loading")
    }

    private var bar: Color { AU.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.07) }
}

// ── Bandeau "liste en cache, rafraîchissement impossible" ──

struct ActivityStaleBanner: View {
    @Environment(\.colorScheme) private var scheme
    let message: String
    let retry: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            AUIcon(glyph: .circleX, size: 14, color: FStyle.removed.opacity(0.85))
            Text(message).font(.system(size: 12)).foregroundStyle(AU.muted(scheme)).lineLimit(1).truncationMode(.tail)
                .help(message)
            Spacer(minLength: 8)
            Button(action: retry) {
                Text("Retry").font(.system(size: 12, weight: .medium)).foregroundStyle(AU.fg(scheme))
                    .padding(.horizontal, 10).frame(height: 24)
                    .modifier(AUControlChrome(radius: 6))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FStyle.removed.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(FStyle.removed.opacity(0.18), lineWidth: 1))
        .padding(.bottom, 8)
    }
}

// ── Barre de 44 pt ──

/// Bouton d'un groupe de contrôles : icône 14 + libellé 13 medium, 28 pt.
struct ActivityGroupButton: View {
    @Environment(\.colorScheme) private var scheme
    let glyph: AUGlyph
    let title: String
    var chevron = false
    var badge = false
    var axLabel: String? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                AUIcon(glyph: glyph, size: 14, color: AU.muted(scheme))
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(AU.fg(scheme)).fixedSize()
                if chevron { AUIcon(glyph: .chevronDown, size: 11, color: AU.muted(scheme).opacity(0.7)) }
            }
            .overlay(alignment: .topTrailing) {
                if badge { Circle().fill(AU.accent).frame(width: 6, height: 6).offset(x: 4, y: -2) }
            }
            .padding(.horizontal, 9)
            .frame(height: ALC.control)
            .background(hover ? AU.fg(scheme).opacity(0.06) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(axLabel ?? title)
    }
}

/// Contrôles groupés dans un seul cadre, séparés par des filets.
struct ActivityControlGroup<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder var content: () -> Content
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 0) {
            Group(subviews: content()) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.offset) { i, v in
                    if i > 0 { Rectangle().fill(AU.controlBorder(scheme)).frame(width: 1, height: 16) }
                    v
                }
            }
        }
        .frame(height: ALC.control)
        .background(shape.fill(AU.controlBg(scheme)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(AU.controlBorder(scheme), lineWidth: 1))
    }
}

/// Bouton icône 28 pt (rafraîchir, "…") ; l'icône tourne pendant un chargement.
struct ActivityIconButton: View {
    @Environment(\.colorScheme) private var scheme
    let glyph: AUGlyph
    var spinning = false
    var axLabel: String
    let action: () -> Void
    @State private var hover = false
    @State private var angle: Double = 0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: action) {
            AUIcon(glyph: glyph, size: 14, color: AU.muted(scheme))
                .rotationEffect(.degrees(angle))
                .frame(width: ALC.control, height: ALC.control)
                .background(shape.fill(hover ? AU.fg(scheme).opacity(0.07) : AU.controlBg(scheme)))
                .overlay(shape.strokeBorder(AU.controlBorder(scheme), lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(axLabel)
        .onChange(of: spinning, initial: true) { _, on in
            if on {
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { angle = 360 }
            } else {
                withAnimation(.easeOut(duration: 0.2)) { angle = 0 }
            }
        }
    }
}

enum ALC {
    /// Même hauteur que l'en-tête d'un fil et la rangée du wordmark (52 pt) : le titre de la page
    /// reste sur la ligne des boutons de fenêtre au lieu de flotter 4 pt plus haut.
    static let bar: CGFloat = 52
    static let control: CGFloat = 28
    /// Sous cette largeur, les contrôles groupés passent dans le menu "…".
    static let compactBelow: CGFloat = 720
}

/// Contenu de la barre fourni par le shell : bouton de la barre latérale (fenêtre sans barre
/// latérale) et bouton du panneau droit. Les pages Issues / PR dessinent l'en-tête elles-mêmes.
struct ActivityHeaderSlots {
    var leading: AnyView = AnyView(EmptyView())
    var trailing: AnyView = AnyView(EmptyView())
}

/// Barre unique : [slots] titre · recherche (souple) · contrôles groupés · rafraîchir [slots].
struct ActivityHeaderBar<Title: View, Search: View, Controls: View, Compact: View>: View {
    @Environment(\.colorScheme) private var scheme
    var slots: ActivityHeaderSlots
    @ViewBuilder var title: () -> Title
    @ViewBuilder var search: () -> Search
    @ViewBuilder var controls: () -> Controls
    @ViewBuilder var compactControls: () -> Compact
    @State private var width: CGFloat = 1000

    var body: some View {
        HStack(spacing: 10) {
            slots.leading
            title().fixedSize()
                .padding(.trailing, 6)
            search().frame(minWidth: 140, maxWidth: .infinity)
            if width < ALC.compactBelow { compactControls() } else { controls() }
            slots.trailing
        }
        .padding(.leading, 20)
        .padding(.trailing, 12)
        .frame(height: ALC.bar)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .overlay(alignment: .bottom) { Rectangle().fill(AU.hairline(scheme)).frame(height: 1) }
    }
}

// ── Pull requests | Issues ──

/// One sidebar entry for both lists: the page's title is this toggle. The last chosen list is
/// remembered (`activity.kind`), so the sidebar button reopens it. A list turned off in
/// Settings > General > Navigation drops out of the toggle; alone, it shows as a plain title.
enum ActivityKind: String, CaseIterable {
    case pullRequests, issues

    static let lastKey = "activity.kind"

    var title: String { self == .pullRequests ? "Pull requests" : "Issues" }
    var command: String { rawValue }

    /// The list the sidebar button opens: the last one chosen, unless it is turned off.
    static func navTarget(last: String, prs: Bool, issues: Bool) -> ActivityKind {
        let k = ActivityKind(rawValue: last) ?? .pullRequests
        if k == .issues && !issues { return .pullRequests }
        if k == .pullRequests && !prs { return .issues }
        return k
    }

    static func navHelp(prs: Bool, issues: Bool) -> String {
        prs && issues ? "Pull requests and issues" : prs ? "Pull requests" : "Issues"
    }
}

struct ActivityKindToggle: View {
    let current: ActivityKind
    @AppStorage(ActivityKind.lastKey) private var last = ActivityKind.pullRequests.rawValue
    @AppStorage(Pref.navPRs) private var navPRs = true
    @AppStorage(Pref.navIssues) private var navIssues = true

    private var kinds: [ActivityKind] {
        let on = ActivityKind.allCases.filter { $0 == .pullRequests ? navPRs : navIssues }
        return on.contains(current) ? on : [current]
    }

    var body: some View {
        Group {
            // Scrolled pull request list: the compact scope (title and filters) takes the toggle's place.
            if kinds.count > 1 && !(current == .pullRequests && PullRequestScopeState.shared.compact) {
                BotSegmentedTabs(kinds.map { BotSegment(id: $0, title: $0.title, identifier: "fd.activity.kind.\($0.rawValue)") }, selection: current) { k in
                    guard k != current else { return }
                    last = k.rawValue
                    // Same path as the menu and the palette: the app swaps the page.
                    NotificationCenter.default.post(name: .fondationCommand, object: k.command)
                }
                .frame(width: 210)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Pull requests or issues")
                .accessibilityIdentifier("fd.activity.kind")
            } else {
                MainPageTitle(title: current.title, isPullRequests: current == .pullRequests)
            }
        }
        .onAppear { last = current.rawValue }
    }
}
