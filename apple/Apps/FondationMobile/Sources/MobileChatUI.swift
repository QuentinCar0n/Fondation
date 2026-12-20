import FondationKit
import SwiftUI

// [chat-ui] Fil de conversation iPhone : composer flottant (le fil défile dessous), séparateurs de date
// discrets, dernière réponse repérée pour sa barre d'actions, état vide d'un fil sans message.

// MARK: - Composer flottant

private struct MobileFloatingBottomInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }

extension EnvironmentValues {
    /// Hauteur des éléments posés par-dessus le bas du fil (pilules, bannières, composer Liquid Glass).
    /// Le fil l'ajoute à son retrait de contenu bas : la dernière ligne s'arrête au-dessus du composer et le
    /// reste défile dessous.
    var mobileFloatingBottomInset: CGFloat {
        get { self[MobileFloatingBottomInsetKey.self] }
        set { self[MobileFloatingBottomInsetKey.self] = newValue }
    }
}

/// Remplace la pile verticale du fil : `main` (le fil) prend toute la hauteur, `bottom` (pilules, bannières,
/// composer) est empilé en bas, par-dessus. Sa hauteur est transmise au fil (`mobileFloatingBottomInset`).
/// `floating: false` garde l'ancienne pile verticale (fil SwiftUI de secours).
struct MobileFloatingComposerStack<Main: View, Bottom: View>: View {
    var floating = true
    @ViewBuilder var main: Main
    @ViewBuilder var bottom: Bottom
    @State private var inset: CGFloat = 0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if floating {
            ZStack(alignment: .bottom) {
                main
                    .environment(\.mobileFloatingBottomInset, inset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 0) { bottom }
                    .frame(maxWidth: .infinity)
                    .background(alignment: .bottom) { scrollEdge }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                        if abs(h - inset) > 0.5 { inset = h }
                    }
            }
        } else {
            VStack(spacing: 0) {
                main
                bottom
            }
        }
    }
}

extension MobileFloatingComposerStack {
    /// Bord bas du fil : verre dépoli progressif. Le fil passe derrière les pilules et le composer, flouté,
    /// plein en bas (sous l'indicateur d'accueil) et transparent au niveau des pilules : plus de bande pleine
    /// qui coupe le texte au-dessus de la pile.
    fileprivate var scrollEdge: some View {
        MobileEdgeFrost(edge: .bottom)
            .ignoresSafeArea(.container, edges: .bottom)
    }
}

/// Verre dépoli en dégradé (flou + voile couleur fond), opaque côté `edge` et transparent vers le contenu.
/// Sert de fond derrière le composer.
struct MobileEdgeFrost: View {
    let edge: VerticalEdge
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let start: UnitPoint = edge == .top ? .top : .bottom
        let end: UnitPoint = edge == .top ? .bottom : .top
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            FStyle.canvas(scheme).opacity(0.45)
        }
        .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                     .init(color: .black, location: edge == .top ? 0.6 : 0.35),
                                     .init(color: .clear, location: 1)],
                             startPoint: start, endPoint: end))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// En-tête du fil : la barre de navigation n'a pas de bande, mais un voile couleur fond presque opaque
/// en haut de l'écran qui s'efface vers le bas, sous les boutons. Avec l'effet de bord doux d'iOS 26
/// (flou), les messages disparaissent sous le titre au lieu de rester lisibles derrière. Le voile est
/// le fond de la barre, donc toujours sous le titre et les boutons.
struct MobileHeaderScrimBar: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let canvas = FStyle.canvas(scheme)
        let veil = LinearGradient(stops: [.init(color: canvas.opacity(0.94), location: 0),
                                          .init(color: canvas.opacity(0.8), location: 0.55),
                                          .init(color: canvas.opacity(0), location: 1)],
                                  startPoint: .top, endPoint: .bottom)
        if #available(iOS 26.0, *) {
            content
                .toolbarBackground(veil, for: .navigationBar)
                .toolbarBackgroundVisibility(.visible, for: .navigationBar)
                .scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
                .toolbarBackground(veil, for: .navigationBar)
                .toolbarBackgroundVisibility(.visible, for: .navigationBar)
        }
    }
}

/// Pose son contenu au-dessus du composer flottant (bouton "Scroll to end").
struct MobileAboveFloatingComposer<Content: View>: View {
    @Environment(\.mobileFloatingBottomInset) private var inset
    @ViewBuilder var content: Content
    var body: some View { content.padding(.bottom, inset) }
}

// MARK: - Séparateurs de date

enum MobileTimelineDay {
    /// Jour civil d'un horodatage (ms), clé stable "aaaammjj".
    static func key(_ ms: Int64) -> Int {
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return (c.year ?? 0) * 10_000 + (c.month ?? 0) * 100 + (c.day ?? 0)
    }

    static func firstCreatedAtMs(_ block: TimelineBlock) -> Int64? {
        switch block {
        case .item(let i): return i.createdAtMs
        case .work(_, let items, _, _): return items.first?.createdAtMs
        case .agents(_, let items): return items.first?.createdAtMs
        }
    }

    static func label(_ ms: Int64, now: Date = Date()) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "Today" }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        if cal.isDate(d, equalTo: now, toGranularity: .year) {
            return d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
        return d.formatted(.dateTime.month(.abbreviated).day().year())
    }
}

/// Séparateur de jour, centré et discret (comme Messages) : seulement quand le jour change dans le fil.
struct MobileTimelineDayDivider: View {
    let createdAtMs: Int64
    var body: some View {
        Text(MobileTimelineDay.label(createdAtMs))
            .font(.caption.weight(.medium))
            // Muted, not tertiary: tertiary failed the contrast audit on the light background (G2).
            .foregroundStyle(MStyle.muted)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Dernière réponse

enum MobileTimelineLatest {
    /// Dernière réponse assistant terminée du fil (hors tour en cours) : seule elle garde sa barre d'actions.
    static func assistantId(_ page: TimelinePage) -> String? {
        let working = page.thread.runState.isWorking ? page.thread.runState.runId : nil
        guard let last = page.items.last(where: { $0.kind.type == "assistant_message" }) else { return nil }
        if last.kind.streaming == true || (working != nil && last.runId == working) { return nil }
        return last.id
    }
}

// MARK: - Fil vide

/// Fil ouvert qui n'a encore reçu aucun message : un état clair plutôt qu'un écran noir.
struct MobileEmptyThreadState: View {
    let page: TimelinePage
    @Environment(\.colorScheme) private var scheme

    @Environment(\.mobileBotChrome) private var botChrome

    private var working: Bool { page.thread.runState.isWorking }

    var body: some View {
        if let botChrome {
            MobileBotEmptyThread(bot: botChrome, working: working)
        } else {
            genericBody
        }
    }

    private var genericBody: some View {
        VStack(spacing: 10) {
            Image(systemName: working ? "sparkles" : "bubble.left.and.text.bubble.right")
                .font(.scaled(28, weight: .light))
                .foregroundStyle(.tertiary)
                .symbolEffect(.pulse, isActive: working)
            Text(working ? "Starting…" : "No messages yet")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(working ? "The agent is getting ready. Its first reply will appear here."
                         : "Send a message below to start this thread.")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 96)
        .padding(.bottom, 24)
        .accessibilityElement(children: .combine)
    }
}
