import FondationKit
import SwiftUI

/// Today tab of a bot (docs/bots/SPEC.md 13.7): what needs the user (cards with their buttons),
/// what the bot did today on its own, and what comes next. The feed is `GET /api/bots/{id}/today`,
/// kept in `BotProactiveStore` and refreshed while the tab is open.
struct BotTodayTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    /// Opens the Conversation tab (a done row, an approval's "Open").
    let openConversation: () -> Void
    let openSettings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var proactive = BotProactiveStore.shared
    @State private var loaded = false
    @State private var enabling = false
    @State private var actionError: String?

    private var feed: BotTodayFeed? { proactive.feed(bot.id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if let feed {
                    if !feed.proactive.enabled { offCard }
                    needsYouSection(feed)
                    doneSection(feed)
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
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 32)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: proactive.needsYou(bot.id))
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: feed?.done)
        }
        .task(id: bot.id) {
            loaded = false
            actionError = nil
            while !Task.isCancelled {
                await proactive.refresh(bot.id, store: store)
                loaded = true
                try? await Task.sleep(for: .seconds(20))
            }
        }
        // A turn ended: what it did shows at once.
        .onChange(of: bot.status) { _, _ in Task { await proactive.refresh(bot.id, store: store) } }
    }

    // MARK: Off

    private var offCard: some View {
        HStack(alignment: .top, spacing: 14) {
            TodayTile(symbol: BotProactiveStyle.sparkle, tint: BotProactiveStyle.pink, size: 36)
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
        .todayCard(scheme, tint: BotProactiveStyle.pink)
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
            TodayHeader(title: "Needs you", count: items.count)
            if items.isEmpty {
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

    // MARK: Done today

    @ViewBuilder
    private func doneSection(_ feed: BotTodayFeed) -> some View {
        let items = feed.done
        VStack(alignment: .leading, spacing: 8) {
            TodayHeader(title: "Done today", count: items.count + (feed.quietChecks.count > 0 ? 1 : 0))
            if items.isEmpty && feed.quietChecks.count == 0 {
                TodayEmptyRow(symbol: "sun.min", text: feed.proactive.enabled
                              ? "Nothing yet. The first check comes \(BotProactiveText.nextCheck(feed).replacingOccurrences(of: "next check ", with: ""))."
                              : "Nothing yet today.")
            }
            ForEach(items) { item in
                Button(action: openConversation) { DoneRow(item: item) }
                    .buttonStyle(TodayPressStyle())
                    .help("Open the conversation")
            }
            if feed.quietChecks.count > 0 { quietRow(feed.quietChecks) }
        }
    }

    private func quietRow(_ q: BotTodayFeed.QuietChecks) -> some View {
        HStack(alignment: .top, spacing: 12) {
            TodayTile(symbol: "checkmark", tint: T3.textMuted(scheme))
            VStack(alignment: .leading, spacing: 3) {
                Text(BotProactiveText.quietChecks(q.count)).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(T3.fg(scheme))
                Text("Nothing worth bothering you").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
            }
            Spacer(minLength: 8)
            if let since = q.since {
                Text("since \(BotProactiveText.clock(since))").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(T3.textDim(scheme))
            }
        }
        .padding(14)
        .todayCard(scheme)
        .opacity(0.62)
        .accessibilityElement(children: .combine)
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
            HStack(spacing: 8) {
                StatTile(label: "Next check", value: feed.proactive.enabled ? (u.nextCheckAt.map(BotProactiveText.clock) ?? "—") : "Off",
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
                TodayButton("Deny") { run { await store.respondApproval(threadId: c.threadId, requestId: c.requestId, mode: "deny"); return nil } }
                TodayButton("Approve", primary: true) {
                    run { await store.respondApproval(threadId: c.threadId, requestId: c.requestId, mode: "once"); return nil }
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

/// One "Done today" row: a briefing, a message the bot sent first, or a finished turn.
private struct DoneRow: View {
    let item: BotDoneItem
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tile = BotProactiveStyle.tile(item)
        HStack(alignment: .top, spacing: 12) {
            TodayTile(symbol: tile.symbol, tint: tile.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.kind == "proactive" ? "“\(item.title)”" : item.title)
                    .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(T3.fg(scheme))
                    .lineLimit(2).multilineTextAlignment(.leading)
                if let sub = subtitle {
                    Text(sub).font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 8)
            Text(BotProactiveText.clock(item.at)).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(T3.textDim(scheme))
        }
        .padding(14)
        .todayCard(scheme)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String? {
        switch item.kind {
        case "briefing":
            return item.text.map(Self.oneLine)
        case "proactive":
            var s = "Proactive"
            if let via = item.deliveredVia, via != .app { s += " · sent on \(via.label)" }
            return s
        default:
            var s = "Turn"
            if let src = item.source, !src.isEmpty { s += " · from \(src.capitalized)" }
            return s
        }
    }

    static func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "✦ ", with: "")
    }
}

// MARK: - Pieces

struct TodayHeader: View {
    let title: String
    let count: Int?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(T3.fg(scheme))
            if let count, count > 0 {
                Text("\(count)").font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(T3.textMuted(scheme))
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
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).fill(tint.opacity(0.14)))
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

/// Small button of a card: quiet by default, filled pink for the main action.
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
            .foregroundStyle(primary ? Color.white : T3.fg(scheme))
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(primary ? BotProactiveStyle.pink : T3.fg(scheme).opacity(scheme == .dark ? 0.09 : 0.06))
            )
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.5)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.8), value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

/// Whole-row press feedback for the tappable "Done today" rows.
private struct TodayPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.99 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

private struct TodayCardModifier: ViewModifier {
    let scheme: ColorScheme
    let tint: Color?

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.map { $0.opacity(scheme == .dark ? 0.08 : 0.05) } ?? T3.fg(scheme).opacity(scheme == .dark ? 0.035 : 0.02))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tint.map { $0.opacity(0.28) } ?? T3.border(scheme).opacity(scheme == .dark ? 0.7 : 0.9), lineWidth: 1)
            )
    }
}

extension View {
    func todayCard(_ scheme: ColorScheme, tint: Color? = nil) -> some View {
        modifier(TodayCardModifier(scheme: scheme, tint: tint))
    }
}

/// "✦ Proactive · next check in 12 min" in the bot's header; ticks every 30 seconds.
struct ProactivePill: View {
    let feed: BotTodayFeed
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            HStack(spacing: 5) {
                Image(systemName: BotProactiveStyle.sparkle).font(.system(size: 10, weight: .bold))
                Text(BotProactiveText.pill(feed, now: context.date)).font(.system(size: 12, weight: .semibold))
                    .contentTransition(.numericText())
            }
            .foregroundStyle(BotProactiveStyle.pinkText(scheme))
            .padding(.horizontal, 10).frame(height: 24)
            .background(Capsule().fill(BotProactiveStyle.pink.opacity(scheme == .dark ? 0.16 : 0.1)))
            .overlay(Capsule().strokeBorder(BotProactiveStyle.pink.opacity(0.4), lineWidth: 1))
        }
        .help(feed.proactive.quietNow ? "Quiet hours: the bot checks again when they end"
              : "The bot checks in every \(feed.proactive.heartbeatMinutes) minutes and only writes when something deserves you")
        .accessibilityElement(children: .combine)
    }
}

/// "✦ Proactive" above a reply the bot wrote on its own initiative, in its home thread.
struct ProactiveMessageBadge: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: BotProactiveStyle.sparkle).font(.system(size: 9, weight: .bold))
            Text("Proactive").font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(BotProactiveStyle.pinkText(scheme))
        .padding(.horizontal, 7).frame(height: 18)
        .background(Capsule().fill(BotProactiveStyle.pink.opacity(scheme == .dark ? 0.14 : 0.09)))
        .padding(.bottom, -10)
        .accessibilityLabel("Written by the bot on its own initiative")
        .help("The bot wrote this on its own, during a check")
    }
}
