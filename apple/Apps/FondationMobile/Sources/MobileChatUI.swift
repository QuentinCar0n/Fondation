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

/// Ce que `bottom` prend au bas du fil.
struct MobileFloatingInset: Equatable, Sendable {
    var height: CGFloat = 0
    /// La bande de pièces jointes est ouverte.
    var files = false

    /// La bande s'ouvre ou se ferme : le fil suit le ressort du composer (#25). Une autre hauteur (ligne tapée,
    /// bannière, première mise en page) se pose d'un coup, celle-ci aussi avec Réduire les animations.
    func motion(after old: Self, reduceMotion: Bool) -> Animation? {
        files != old.files && old.height > 0 && !reduceMotion ? MobileMotion.spring : nil
    }
}

/// Remplace la pile verticale du fil : `main` (le fil) prend toute la hauteur, `bottom` (pilules, bannières,
/// composer) est empilé en bas, par-dessus. Sa hauteur est transmise au fil (`mobileFloatingBottomInset`).
/// `floating: false` garde l'ancienne pile verticale (fil SwiftUI de secours).
struct MobileFloatingComposerStack<Main: View, Bottom: View>: View {
    var floating = true
    var files = false
    @ViewBuilder var main: Main
    @ViewBuilder var bottom: Bottom
    @State private var inset = MobileFloatingInset()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if floating {
            ZStack(alignment: .bottom) {
                main
                    .environment(\.mobileFloatingBottomInset, inset.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 0) { bottom }
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: MobileFloatingInset.self) { [files] in MobileFloatingInset(height: $0.size.height, files: files) } action: { new in
                        guard abs(new.height - inset.height) > 0.5 else { inset.files = new.files; return }
                        withAnimation(new.motion(after: inset, reduceMotion: reduceMotion)) { inset = new }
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

/// Thread header: the app's one fading header (MobileFadingHeader.swift), no band.
struct MobileHeaderScrimBar: ViewModifier {
    func body(content: Content) -> some View { content.mobileFadingHeader() }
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
        case .agents(_, let items), .artifacts(let items): return items.first?.createdAtMs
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
    /// No answer has its bar. Not nil: without an id every row shows one.
    static let none = ""

    /// The only answer with its bar: the last one, also while its turn runs (the bar then keeps its place unseen, for the
    /// live line). `last`: the last row that is drawn, an answer keeps its place over steps that are hidden.
    /// The bar leaves when a row comes under the answer, never later: a row is drawn again only when this id gives it or
    /// takes it away, so a bar that stayed until some other change moved the chat long after the end of a turn (#23).
    static func assistantId(_ page: TimelinePage, last: TurnItem? = nil) -> String {
        let working = page.thread.runState.isWorking ? page.thread.runState.runId : nil
        if let last, working != nil, AgentThinkingIndicator.standsInBar(last: last, page) { return last.id }
        var covered = false
        for item in page.items.reversed() {
            switch item.kind.type {
            case "assistant_message":
                if isQuietCheck(item, in: page.items) { continue }
                return covered ? none : item.id
            case "user_message":
                if !BotProactiveText.isProactivePrompt(item.kind.text ?? "") { return none }
            default:
                // Steps after the answer. At the end of the turn they fold away above it.
                if item.runId == working { covered = true }
            }
        }
        return none
    }

    /// The `NOTHING` of a bot's own check, which the chat does not show (`BotProactiveTimeline.fold`).
    private static func isQuietCheck(_ item: TurnItem, in items: [TurnItem]) -> Bool {
        item.kind.streaming != true && BotProactiveText.isNothing(item.kind.text ?? item.kind.markdown ?? "")
            && items.contains { $0.runId == item.runId && $0.kind.type == "user_message" && BotProactiveText.isProactivePrompt($0.kind.text ?? "") }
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
                .glyphFont(28, weight: .light)
                .foregroundStyle(.tertiary)
                .symbolEffect(.pulse, isActive: working)
            Text(working ? "Starting…" : "No messages yet")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(working ? "The agent is getting ready. Its first reply will appear here."
                         : "Send a message below to start this chat.")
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
