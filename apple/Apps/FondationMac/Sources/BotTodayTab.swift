import FondationKit
import SwiftUI

/// Today tab of a bot (docs/bots/SPEC.md 13.7), in the data visual language
/// (docs/design/2026-12-19-data-visual-language.md): the day at a glance (ring, needs you, now, next run,
/// spend or queue), highlights and a timeline of what the bot did (it opens the conversation), then
/// what needs the user (cards with their buttons) and what comes next. The feed is `GET /api/bots/{id}/today`,
/// kept in `BotProactiveStore` and refreshed while the tab is open.
struct BotTodayTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    /// Opens the Conversation tab (a done row, an approval's "Open").
    let openConversation: () -> Void
    let openSettings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.botInspectorCompact) private var compact
    @State private var proactive = BotProactiveStore.shared
    @State private var loaded = false
    @State private var enabling = false
    @State private var actionError: String?
    @State private var cost: BotDayCost?

    private var feed: BotTodayFeed? { proactive.feed(bot.id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if let feed {
                    glanceSection(feed)
                    if !feed.proactive.enabled { offCard }
                    needsYouSection(feed)
                    comingUpSection(feed)
                } else if loaded {
                    TodayEmpty(symbol: "wifi.slash", title: "Today is not available",
                               detail: "The daemon did not answer. It is shown again as soon as it does.")
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading today…").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                    }
                    .frame(maxWidth: .infinity).padding(.top, 48)
                }
                if let actionError {
                    Text(actionError).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
                }
            }
            .padding(.horizontal, compact ? 20 : DataMetrics.pageMargin).padding(.top, 24).padding(.bottom, 32)
            .frame(maxWidth: DataMetrics.maxContentWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: proactive.needsYou(bot.id))
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: feed?.done)
        }
        .task(id: bot.id) {
            loaded = false
            actionError = nil
            while !Task.isCancelled {
                await proactive.refresh(bot.id, store: store)
                if bot.engine.isNative { cost = try? await store.botCost(botId: bot.id) }
                loaded = true
                try? await Task.sleep(for: .seconds(20))
            }
        }
        .background(DataSurface.page(scheme))
        // A turn ended: what it did shows at once.
        .onChange(of: bot.status) { _, _ in Task { await proactive.refresh(bot.id, store: store) } }
    }

    // MARK: Glance

    /// "3 things need you" or "All clear", then the day at a glance next to the timeline (stacked in
    /// the narrow inspector), then the highlights.
    private func glanceSection(_ feed: BotTodayFeed) -> some View {
        let items = proactive.needsYou(bot.id)
        return TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let digest = BotDayDigest(feed: feed, needsYou: items, status: bot.status, cost: cost,
                                      waitingElsewhere: MacBotStatus.homeCards(bot, store: store))
            VStack(alignment: .leading, spacing: DataMetrics.gridSpacing) {
                if digest.waitingCount == 0 {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("All clear").font(DataType.sentence).foregroundStyle(DataSurface.primary(scheme))
                        Text(feed.proactive.enabled ? "\(bot.name) is keeping watch, \(BotProactiveText.nextCheck(feed, now: ctx.date))"
                                                    : "\(bot.name) is keeping watch")
                            .font(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    BotNeedsYouBanner(count: digest.waitingCount, sentence: digest.highlightItems(botName: bot.name, now: ctx.date)
                        .first { $0.kind == .waiting }?.sentence)
                }
                let glance = BotGlanceCard(digest: digest, showsSpend: bot.engine.isNative, queued: bot.pending ?? 0,
                                           updatedAt: feed.generatedAt > 0 ? feed.generatedAt : nil)
                let timeline = BotDayTimelineCard(digest: digest, now: ctx.date, action: openConversation)
                if compact {
                    glance
                    timeline
                } else {
                    HStack(alignment: .top, spacing: DataMetrics.gridSpacing) {
                        glance.frame(maxWidth: .infinity)
                        timeline.frame(maxWidth: .infinity)
                    }
                }
                BotHighlights(digest: digest, botName: bot.name, columns: compact ? 1 : 3, now: ctx.date)
            }
        }
    }

    // MARK: Off

    private var offCard: some View {
        HStack(alignment: .top, spacing: 14) {
            TodayTile(symbol: BotProactiveStyle.sparkle, tint: DataHue.accent.mark(scheme), size: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text("Let \(bot.name) speak first").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3.fg(scheme))
                Text("A proactive bot checks in on its own every 30 minutes, outside quiet hours, and only writes when something deserves you. Everything else stays a quiet check.")
                    .font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    TodayButton("Turn on proactive", primary: true, busy: enabling) { enable() }
                    TodayButton("Settings…") { openSettings() }
                }
                .padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .todayCard(scheme)
    }

    private func enable() {
        enabling = true
        Task {
            defer { enabling = false }
            var settings = await store.botProactiveSettings(bot.id) ?? BotProactiveSettings()
            settings.enabled = true
            switch await store.saveBotProactiveSettings(bot.id, settings) {
            case .success: actionError = nil
            case .failure(let e): actionError = e.message
            }
            await proactive.refresh(bot.id, store: store)
        }
    }

    // MARK: Needs you

    @ViewBuilder
    private func needsYouSection(_ feed: BotTodayFeed) -> some View {
        let items = proactive.needsYou(bot.id)
        VStack(alignment: .leading, spacing: 8) {
            let inChat = MacBotStatus.homeCards(bot, store: store) - items.count
            TodayHeader(title: "Needs you", count: max(items.count, items.count + inChat))
            if inChat > 0 {
                // Cards the feed does not list (a provider's own approval requests): answered in the conversation.
                HStack(spacing: 12) {
                    TodayTile(symbol: "hand.raised.fill", tint: BotStyle.amber)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(inChat == 1 ? "An action waits in the conversation" : "\(inChat) actions wait in the conversation")
                            .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(DataSurface.primary(scheme))
                        Text("\(bot.name) waits for your OK.").font(.system(size: 12.5)).foregroundStyle(DataSurface.secondary(scheme))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    TodayButton("Open", primary: items.isEmpty) { openConversation() }
                }
                .padding(14)
                .todayCard(scheme)
            }
            if items.isEmpty && inChat <= 0 {
                TodayEmptyRow(symbol: "checkmark.circle", text: "Nothing waits for you.")
            } else {
                ForEach(items) { item in
                    NeedsYouCard(item: item, bot: bot, store: store, openConversation: openConversation) { error in
                        actionError = error
                    }
                    .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .top)),
                                            removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .top))))
                }
            }
        }
    }

    // MARK: Coming up

    private func comingUpSection(_ feed: BotTodayFeed) -> some View {
        let u = feed.upcoming
        let briefing: (String, String) = {
            let m = u.morningBriefingAt, e = u.eveningBriefingAt
            switch (m, e) {
            case let (m?, e?): return m < e ? ("Morning briefing", BotProactiveText.clock(m)) : ("Evening briefing", BotProactiveText.clock(e))
            case let (m?, nil): return ("Morning briefing", BotProactiveText.clock(m))
            case let (nil, e?): return ("Evening briefing", BotProactiveText.clock(e))
            default: return ("Briefings", "Off")
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            TodayHeader(title: "Coming up", count: nil)
            // Four tiles in a row; 2 x 2 in the page's narrow inspector.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: compact ? 2 : 4), spacing: 8) {
                StatTile(label: "Next check", value: feed.proactive.enabled ? (u.nextCheckAt.map(BotProactiveText.clock) ?? "None") : "Off",
                         symbol: "clock")
                StatTile(label: briefing.0, value: briefing.1, symbol: "sun.horizon")
                StatTile(label: "Follow-ups", value: BotProactiveText.followUps(u.loops), symbol: "arrow.uturn.backward")
                StatTile(label: "Quiet hours", value: u.quietHours.map { $0.enabled ? $0.label : "Off" } ?? "Off",
                         symbol: "moon")
            }
            if !u.schedules.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(u.schedules.enumerated()), id: \.element.id) { i, s in
                        HStack(spacing: 10) {
                            Image(systemName: "calendar.badge.clock").symbolRenderingMode(.hierarchical)
                                .foregroundStyle(T3.textMuted(scheme)).frame(width: 18)
                            Text(s.title).font(.system(size: 12.5)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                            Spacer()
                            if let at = s.nextRunAt {
                                Text(BotProactiveText.clock(at)).font(.system(size: 12).monospacedDigit()).foregroundStyle(T3.textMuted(scheme))
                            }
                        }
                        .padding(.horizontal, 14).frame(height: 36)
                        if i < u.schedules.count - 1 { Rectangle().fill(T3.divider(scheme)).frame(height: 1).padding(.leading, 42) }
                    }
                }
                .todayCard(scheme)
            }
        }
    }
}

// MARK: - Cards

/// One "Needs you" card: icon tile, title, a secondary line and its inline buttons.
private struct NeedsYouCard: View {
    let item: BotNeedsYouItem
    let bot: Bot
    @Bindable var store: FondationStoreViewModel
    let openConversation: () -> Void
    let onError: (String?) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var proactive = BotProactiveStore.shared

    var body: some View {
        let tile = BotProactiveStyle.tile(item)
        HStack(alignment: .center, spacing: 12) {
            TodayTile(symbol: tile.symbol, tint: tile.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(T3.fg(scheme)).lineLimit(2)
                detail.font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            buttons
        }
        .padding(14)
        .todayCard(scheme)
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        switch item {
        case .approval(let c): c.title.isEmpty ? "Approve an action" : c.title
        case .memory: "Remember this?"
        case .loop(let l): l.title
        }
    }

    private var detail: Text {
        switch item {
        case .approval(let c):
            return Text(c.detail.isEmpty ? "\(bot.name) waits for your OK." : c.detail)
        case .memory(let s):
            let reason = s.reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return reason.isEmpty ? Text(s.text) : Text("\(s.text) ") + Text("Reason: \(reason)").italic()
        case .loop(let l):
            return Text(BotProactiveText.loopDetail(l))
        }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack(spacing: 6) {
            switch item {
            case .approval(let c):
                TodayButton("Open") { openConversation() }
                // [CORE-1] The card's verbs: Not now, Allow (once, as on the bot's
                // card) and More. A refused answer keeps the card (UI audit Mac #3): the request still waits.
                ApprovalActions(subject: .bot, disabled: false, size: .compact) { answer in
                    run {
                        await store.respondApproval(threadId: c.threadId, requestId: c.requestId, mode: answer.scope.mode, feedback: answer.feedback)
                            ? nil : (answer.scope.approves ? "Could not allow the request." : "Could not decline the request.")
                    }
                }
            case .memory(let s):
                TodayButton("Dismiss") {
                    run { await store.dismissMemorySuggestion(bot.id, suggestionId: s.id) ? nil : "Could not dismiss the suggestion." }
                }
                TodayButton("Remember", primary: true) {
                    run {
                        switch await store.acceptMemorySuggestion(bot.id, suggestionId: s.id) {
                        case .saved: nil
                        case .conflict: "MEMORY.md changed meanwhile. Try again."
                        case .failed(let m): m
                        }
                    }
                }
            case .loop(let l):
                Menu {
                    Button("In 1 hour") { snooze(l, Date().addingTimeInterval(3600)) }
                    Button("This evening (18:00)") { snooze(l, Self.today(at: 18)) }
                    Button("Tomorrow morning (09:00)") { snooze(l, nil) }
                    Button("Next week") { snooze(l, Date().addingTimeInterval(7 * 86400)) }
                } label: {
                    Text("Snooze").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme))
                } primaryAction: { snooze(l, nil) }
                    .menuStyle(.button).buttonStyle(TodayButtonStyle(primary: false))
                    .menuIndicator(.hidden).fixedSize()
                    .help("Tomorrow at 09:00; hold for more")
                TodayButton("Done", primary: true) {
                    run { await store.botLoopAction(bot.id, loopId: l.id, .done) }
                }
            }
        }
        .fixedSize()
    }

    private func snooze(_ l: BotLoop, _ date: Date?) {
        let until = date.map { Int64($0.timeIntervalSince1970 * 1000) }
        run { await store.botLoopAction(bot.id, loopId: l.id, .snooze(untilMs: until)) }
    }

    static func today(at hour: Int) -> Date {
        let cal = Calendar.current
        let d = cal.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) ?? Date()
        return d > Date() ? d : d.addingTimeInterval(86400)
    }

    /// Runs an action that returns an error message (nil on success): the card collapses at once.
    private func run(_ action: @escaping () async -> String?) {
        // A click the computer-use helper made is not the user's answer (UI audit Mac #4).
        guard !HelperEventGuard.ignoresCurrentEvent() else { return }
        let id = item.id, botId = bot.id
        Task {
            var error: String?
            await proactive.act(on: id, botId: botId, store: store) {
                error = await action()
                return error == nil
            }
            onError(error)
        }
    }
}

// MARK: - Pieces

struct TodayHeader: View {
    let title: String
    let count: Int?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(DataType.section).foregroundStyle(DataSurface.primary(scheme))
            if let count, count > 0 {
                Text("\(count)").font(DataType.smallNumber).foregroundStyle(DataSurface.secondary(scheme))
                    .contentTransition(.numericText())
            }
        }
        .padding(.bottom, 2)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Rounded square with a tinted SF Symbol, the icon of every card and row.
struct TodayTile: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.45, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            // [bots] Design v4: monochrome. The tint is kept by callers but no longer drawn.
            .foregroundStyle(Color.primary.opacity(0.8))
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).fill(Color.primary.opacity(0.08)))
            .accessibilityHidden(true)
    }
}

private struct StatTile: View {
    let label: String
    let value: String
    let symbol: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10.5, weight: .medium)).symbolRenderingMode(.hierarchical)
                Text(label).font(.system(size: 11.5)).lineLimit(1)
            }
            .foregroundStyle(T3.textMuted(scheme))
            Text(value).font(.system(size: 15, weight: .semibold).monospacedDigit()).foregroundStyle(T3.fg(scheme))
                .lineLimit(1).minimumScaleFactor(0.8)
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .todayCard(scheme)
        .accessibilityElement(children: .combine)
    }
}

private struct TodayEmptyRow: View {
    let symbol: String
    let text: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).symbolRenderingMode(.hierarchical).foregroundStyle(T3.textMuted(scheme))
            Text(text).font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
            Spacer()
        }
        .padding(.horizontal, 14).frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(T3.divider(scheme), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }
}

private struct TodayEmpty: View {
    let symbol: String
    let title: String
    let detail: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 28)).symbolRenderingMode(.hierarchical).foregroundStyle(T3.textMuted(scheme))
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(T3.fg(scheme))
            Text(detail).font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme)).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, 56)
    }
}

/// Small button of a card: quiet by default, a label-colored capsule for the main action.
struct TodayButton: View {
    let title: String
    var primary = false
    var busy = false
    let action: () -> Void

    init(_ title: String, primary: Bool = false, busy: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.primary = primary
        self.busy = busy
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if busy { ProgressView().controlSize(.mini).tint(primary ? .white : nil) }
                Text(title)
            }
        }
        .buttonStyle(TodayButtonStyle(primary: primary))
        .disabled(busy)
    }
}

struct TodayButtonStyle: ButtonStyle {
    let primary: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: primary ? .semibold : .medium))
            .foregroundStyle(primary ? (scheme == .dark ? Color.black : Color.white) : DataSurface.primary(scheme))
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(
                Capsule()
                    // The main action carries the user's accent (Indigo by default), the others a quiet fill.
                    .fill(primary ? DataHue.accent.mark(scheme) : DataSurface.primary(scheme).opacity(scheme == .dark ? 0.09 : 0.06))
            )
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.5)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.8), value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

private struct TodayCardModifier: ViewModifier {
    let scheme: ColorScheme
    let tint: Color?

    func body(content: Content) -> some View {
        // Solid data card (DataVisuals): fill, 0.5 pt hairline; a tint adds a faint wash on top.
        content
            .dataCardSurface(scheme)
            .overlay(
                RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous)
                    .fill(tint.map { $0.opacity(scheme == .dark ? 0.08 : 0.05) } ?? .clear)
                    .allowsHitTesting(false)
            )
    }
}

extension View {
    func todayCard(_ scheme: ColorScheme, tint: Color? = nil) -> some View {
        modifier(TodayCardModifier(scheme: scheme, tint: tint))
    }
}

/// "On its own", in gray, above a reply the bot wrote on its own initiative, in its home thread.
struct ProactiveMessageBadge: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text("On its own")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(T3.textMuted(scheme))
            .padding(.bottom, -8)
            .accessibilityLabel("Written by the bot on its own initiative")
            .help("The bot wrote this on its own, during a check")
    }
}
