import FondationKit
import SwiftUI

// [bots] Today segment of a bot's page on iPhone and iPad (docs/bots/SPEC.md 13.7), drawn with the
// Settings pages' vocabulary (MSType, sentence-case section titles, monochrome row symbols, grouped
// cards) so it reads as the same app. Follows the premium rules (onepass-work/premium-rules):
// - one summary line says where things stand ("3 things need you", "All clear");
// - every action has a visible control, the swipe and the long press are shortcuts;
// - Done, Snooze and Dismiss wait 5 seconds behind an Undo bar before they reach the Mac;
// - a button turns into a check when its action lands; one light haptic per gesture;
// - only the first waiting item carries the filled accent button;
// - the unreachable state says what to check and offers Try again.

struct MobileBotTodayTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    let openChat: () -> Void
    let openSettings: () -> Void
    @State private var proactive = BotProactiveStore.shared
    @State private var notices = MobileBotNotices.shared
    @State private var loaded = false
    @State private var retrying = false
    @State private var enabling = false
    /// Items whose button just turned into a check, before the row leaves.
    @State private var landed: Set<String> = []
    /// The action waiting behind the Undo bar, and the actions not sent yet.
    @State private var pending: PendingUndo?
    @State private var actions: [UUID: () async -> String?] = [:]
    @State private var tick = 0
    @State private var success = 0
    @State private var warning = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    struct PendingUndo: Equatable {
        let id = UUID()
        let itemId: String
        let title: String
    }

    private var feed: BotTodayFeed? { proactive.feed(bot.id) }

    var body: some View {
        List {
            if let feed {
                summarySection(feed)
                if !feed.proactive.enabled { offSection }
                needsYouSection
                doneSection(feed)
                comingUpSection(feed)
            } else {
                unavailableSection
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(22)
        .contentMargins(.top, 14, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(T3M.screen)
        .environment(\.defaultMinListRowHeight, 44)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.38, dampingFraction: 0.86), value: proactive.needsYou(bot.id))
        .animation(MobileMotion.snappy, value: pending)
        .haptic(.tap, trigger: tick)
        .haptic(.success, trigger: success)
        .haptic(.warning, trigger: warning)
        .overlay(alignment: .bottom) { undoBar }
        .refreshable { await proactive.refresh(bot.id, store: store) }
        .task(id: bot.id) {
            loaded = false
            while !Task.isCancelled {
                await proactive.refresh(bot.id, store: store)
                loaded = true
                try? await Task.sleep(for: .seconds(20))
            }
        }
        .onChange(of: bot.status) { _, _ in Task { await proactive.refresh(bot.id, store: store) } }
    }

    // MARK: Summary

    /// "3 things need you" or "All clear", and one line of what the bot did quietly.
    private func summarySection(_ feed: BotTodayFeed) -> some View {
        let n = proactive.needsYou(bot.id).count
        return Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(n == 0 ? "All clear" : (n == 1 ? "1 thing needs you" : "\(n) things need you"))
                    .font(.scaled(24, weight: .semibold))
                    .foregroundStyle(T3M.fg)
                    .contentTransition(.numericText())
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    Text(summaryLine(feed, needsYou: n, now: ctx.date))
                        .font(MSType.footnote)
                        .foregroundStyle(T3M.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 4)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
            .listRowBackground(Color.clear)
            .accessibilityElement(children: .combine)
        }
    }

    private func summaryLine(_ feed: BotTodayFeed, needsYou n: Int, now: Date) -> String {
        var parts: [String] = []
        if n == 0 { parts.append("\(bot.name) is keeping watch") }
        if feed.quietChecks.count > 0 {
            let since = feed.quietChecks.since.map { " since \(BotProactiveText.clock($0))" } ?? ""
            parts.append("\(BotProactiveText.quietChecks(feed.quietChecks.count))\(since), nothing to report")
        }
        // The next check is already under the bot's name; repeat it only when nothing else is said.
        if feed.quietChecks.count == 0, feed.proactive.enabled { parts.append(BotProactiveText.nextCheck(feed, now: now)) }
        let line = parts.joined(separator: " · ")
        return line.prefix(1).uppercased() + line.dropFirst()
    }

    // MARK: Unavailable

    /// The Mac did not answer: what to check, and a way to try again (premium rule 7).
    private var unavailableSection: some View {
        Section {
            VStack(spacing: 12) {
                if loaded {
                    Image(systemName: "wifi.slash").font(.scaled(28, weight: .regular)).foregroundStyle(T3M.muted)
                    VStack(spacing: 4) {
                        Text("Today did not load").font(.scaled(17, weight: .semibold)).foregroundStyle(T3M.fg)
                        Text("Check that your Mac is awake and Fondation is open, then try again.")
                            .font(MSType.footnote).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                    }
                    MobileTodayButton(title: retrying ? "Trying…" : "Try again", style: .secondary, busy: retrying) {
                        retrying = true
                        Task {
                            await proactive.refresh(bot.id, store: store)
                            retrying = false
                            if feed == nil { warning += 1 }
                        }
                    }
                } else {
                    ProgressView().tint(T3M.muted)
                    Text("Loading today…").font(MSType.footnote).foregroundStyle(T3M.muted)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .listRowBackground(T3M.groupedCard)
        }
    }

    // MARK: Off

    private var offSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: BotProactiveStyle.sparkle).font(.scaled(17)).foregroundStyle(BotProactiveStyle.pink)
                    Text("Let \(bot.name) speak first").font(.scaled(16, weight: .semibold)).foregroundStyle(T3M.fg)
                }
                Text("It checks in on its own every 30 minutes, outside quiet hours, and only writes when something deserves you.")
                    .font(MSType.footnote).foregroundStyle(T3M.muted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    MobileTodayButton(title: enabling ? "Turning on…" : "Turn on", style: .primary, busy: enabling) { enable() }
                    MobileTodayButton(title: "Settings", style: .plain) { openSettings() }
                }
            }
            .padding(.vertical, 6)
            .listRowBackground(T3M.groupedCard)
        }
    }

    private func enable() {
        enabling = true
        Task {
            defer { enabling = false }
            var s = await store.botProactiveSettings(bot.id) ?? BotProactiveSettings()
            s.enabled = true
            switch await store.saveBotProactiveSettings(bot.id, s) {
            case .success: success += 1
            case .failure(let e): warning += 1; notices.error("Could not turn on proactive", e.message)
            }
            await proactive.refresh(bot.id, store: store)
        }
    }

    // MARK: Needs you

    @ViewBuilder
    private var needsYouSection: some View {
        let items = proactive.needsYou(bot.id)
        if !items.isEmpty {
            Section {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                    needsYouRow(item, lead: i == 0)
                        .listRowBackground(T3M.groupedCard)
                        .listRowSeparatorTint(T3M.fg.opacity(0.08))
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 47.5 }
                }
            } header: {
                MobileTodayHeader(title: "Needs you")
            }
        }
    }

    @ViewBuilder
    private func needsYouRow(_ item: BotNeedsYouItem, lead: Bool) -> some View {
        let style: MobileTodayButton.Style = lead ? .primary : .secondary
        switch item {
        case .approval(let c):
            // [CORE-1] The card's verbs: Allow (once, as on the bot's card), Not
            // now, and the More choices in the context menu.
            MobileTodayRow(symbol: "hand.raised", title: c.title.isEmpty ? "Approve an action" : c.title,
                           detail: c.detail.isEmpty ? "\(bot.name) waits for your OK." : c.detail) {
                MobileTodayButton(title: ApprovalVerb.allow.title(), style: style, landed: landed.contains(item.id)) {
                    answer(item, c, .allow)
                }
                .accessibilityHint(ApprovalVerb.allow.hint(for: .bot))
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(ApprovalVerb.notNow.title(), role: .destructive) { answer(item, c, .notNow) }
            }
            .contextMenu {
                ForEach([ApprovalVerb.allow, .allowOnce, .allowSession], id: \.self) { verb in
                    Button { answer(item, c, verb) } label: { Label(verb.title(), systemImage: verb.systemImage) }
                }
                Button { openChat() } label: { Label("Open in chat", systemImage: "bubble.left") }
                Button(role: .destructive) { answer(item, c, .notNow) } label: {
                    Label(ApprovalVerb.notNow.title(), systemImage: ApprovalVerb.notNow.systemImage)
                }
            }
        case .memory(let s):
            MobileTodayRow(symbol: "bookmark", title: "Remember this?",
                           detail: s.reason.isEmpty ? s.text : "\(s.text) · \(s.reason)") {
                MobileTodayButton(title: "Keep", style: style, landed: landed.contains(item.id)) {
                    land(item) {
                        switch await store.acceptMemorySuggestion(bot.id, suggestionId: s.id) {
                        case .saved: nil
                        case .conflict: "MEMORY.md changed meanwhile. Try again."
                        case .failed(let m): m
                        }
                    }
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button("Dismiss", role: .destructive) {
                    deferred(item, "Suggestion dismissed") { await store.dismissMemorySuggestion(bot.id, suggestionId: s.id) ? nil : "Could not dismiss it." }
                }
            }
            .contextMenu {
                Button(role: .destructive) {
                    deferred(item, "Suggestion dismissed") { await store.dismissMemorySuggestion(bot.id, suggestionId: s.id) ? nil : "Could not dismiss it." }
                } label: { Label("Dismiss", systemImage: "xmark") }
            }
        case .loop(let l):
            MobileTodayLoopRow(title: l.title, detail: BotProactiveText.loopDetail(l), checked: landed.contains(item.id)) {
                markDone(item, l)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button { markDone(item, l) } label: { Label("Done", systemImage: "checkmark") }
                    .tint(BotProactiveStyle.green)
                Button { snooze(item, l, untilMs: nil, label: "Snoozed until tomorrow") } label: { Label("Snooze", systemImage: "moon.zzz") }
                    .tint(T3M.indigo.opacity(0.85))
            }
            .contextMenu {
                Button { markDone(item, l) } label: { Label("Done", systemImage: "checkmark") }
                Button { snooze(item, l, untilMs: Self.ms(Date().addingTimeInterval(3600)), label: "Snoozed for 1 hour") } label: {
                    Label("Snooze 1 hour", systemImage: "clock")
                }
                Button { snooze(item, l, untilMs: nil, label: "Snoozed until tomorrow") } label: {
                    Label("Snooze until tomorrow", systemImage: "moon.zzz")
                }
                Divider()
                Button(role: .destructive) { deferred(item, "Follow-up deleted") { await store.botLoopAction(bot.id, loopId: l.id, .delete) } } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    static func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }

    /// Answers an approval row with one of the card's verbs ([CORE-1]).
    private func answer(_ item: BotNeedsYouItem, _ c: BotPendingCard, _ verb: ApprovalVerb) {
        let mode = verb.scope(for: .bot).mode
        land(item, haptic: !verb.declines) { await store.respondApproval(threadId: c.threadId, requestId: c.requestId, mode: mode); return nil }
    }

    private func markDone(_ item: BotNeedsYouItem, _ l: BotLoop) {
        guard !landed.contains(item.id) else { return }
        tick += 1
        withAnimation(MobileMotion.snappy) { _ = landed.insert(item.id) }
        Task {
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 120 : 380))
            deferred(item, "Marked done", haptic: false) { await store.botLoopAction(bot.id, loopId: l.id, .done) }
        }
    }

    private func snooze(_ item: BotNeedsYouItem, _ l: BotLoop, untilMs: Int64?, label: String) {
        deferred(item, label) { await store.botLoopAction(bot.id, loopId: l.id, .snooze(untilMs: untilMs)) }
    }

    /// Runs an action at once; its button turns into a check, then the row leaves. Approve and Keep.
    private func land(_ item: BotNeedsYouItem, haptic: Bool = true, _ action: @escaping () async -> String?) {
        let id = item.id, botId = bot.id
        Task {
            var error: String?
            let ok = await proactive.act(on: id, botId: botId, store: store) {
                error = await action()
                if error == nil {
                    withAnimation(MobileMotion.snappy) { _ = landed.insert(id) }
                    try? await Task.sleep(for: .milliseconds(450))
                }
                return error == nil
            }
            landed.remove(id)
            if ok { if haptic { success += 1 } else { Haptics.play(.decline) } } else { failed(error) }
        }
    }

    /// Hides the row and shows the Undo bar; the action reaches the Mac only after 5 seconds.
    private func deferred(_ item: BotNeedsYouItem, _ title: String, haptic: Bool = true, _ action: @escaping () async -> String?) {
        if let p = pending { commit(p) } // one bar at a time: the previous action goes through now
        if haptic { tick += 1 }
        let p = PendingUndo(itemId: item.id, title: title)
        proactive.hide(item.id)
        landed.remove(item.id)
        actions[p.id] = action
        pending = p
        Task {
            try? await Task.sleep(for: .seconds(5))
            if pending == p { commit(p) }
        }
    }

    private func commit(_ p: PendingUndo) {
        guard let action = actions.removeValue(forKey: p.id) else { return }
        if pending == p { pending = nil }
        let botId = bot.id
        Task {
            var error: String?
            let ok = await proactive.act(on: p.itemId, botId: botId, store: store) {
                error = await action()
                return error == nil
            }
            if !ok { failed(error) }
        }
    }

    private func undo() {
        guard let p = pending else { return }
        actions[p.id] = nil
        pending = nil
        proactive.unhide(p.itemId)
        tick += 1
    }

    private func failed(_ error: String?) {
        warning += 1
        notices.error("That did not go through", error ?? "The Mac did not answer. Check that it is awake, then try again.")
    }

    @ViewBuilder
    private var undoBar: some View {
        if let p = pending {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(BotProactiveStyle.green)
                Text(p.title).font(.scaled(15, weight: .medium)).foregroundStyle(T3M.fg)
                Spacer(minLength: 8)
                Button("Undo", action: undo)
                    .font(.scaled(15, weight: .semibold))
                    .foregroundStyle(BotProactiveStyle.pink)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .padding(.leading, 18).padding(.trailing, 10)
            .frame(minHeight: 52)
            .mobileGlassCapsule() // a floating control: glass, like the page's other floating buttons
            .shadow(color: .black.opacity(0.3), radius: 16, y: 6)
            .padding(.horizontal, 16).padding(.bottom, 12)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Undo", undo)
        }
    }

    // MARK: Done today

    private func doneSection(_ feed: BotTodayFeed) -> some View {
        Section {
            if feed.done.isEmpty {
                HStack(spacing: 10.5) {
                    Image(systemName: "sun.min").font(.scaled(17)).foregroundStyle(T3M.muted)
                        .frame(width: MSMetrics.rowIcon)
                    Text(feed.proactive.enabled ? "Nothing yet. \(bot.name) writes when something deserves you." : "Nothing yet today.")
                        .font(MSType.footnote).foregroundStyle(T3M.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
                .listRowBackground(T3M.groupedCard)
            }
            ForEach(feed.done) { item in
                Button(action: openChat) { MobileTodayDoneRow(item: item, detail: Self.doneDetail(item)) }
                    .buttonStyle(MobileTodayPressStyle())
                    .listRowBackground(T3M.groupedCard)
                    .listRowSeparatorTint(T3M.fg.opacity(0.08))
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 52 }
                    .accessibilityHint("Opens the conversation")
            }
        } header: {
            MobileTodayHeader(title: "Done today")
        }
    }

    static func doneDetail(_ item: BotDoneItem) -> String {
        switch item.kind {
        case "briefing": return (item.text ?? "").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "✦ ", with: "")
        case "proactive":
            if let via = item.deliveredVia, via != .app { return "On its own · sent on \(via.label)" }
            return "On its own"
        default: return item.source.map { "From \($0.capitalized)" } ?? "Turn"
        }
    }

    // MARK: Coming up

    private func comingUpSection(_ feed: BotTodayFeed) -> some View {
        let u = feed.upcoming
        let briefing: (String, String, String) = {
            if let e = u.eveningBriefingAt, (u.morningBriefingAt ?? .max) > e { return ("moon.stars", "Evening briefing", BotProactiveText.clock(e)) }
            if let m = u.morningBriefingAt { return ("sun.horizon", "Morning briefing", BotProactiveText.clock(m)) }
            return ("sun.horizon", "Briefings", "Off")
        }()
        let rows: [(String, String, String)] = [
            ("clock", "Next check", feed.proactive.enabled ? (u.nextCheckAt.map(BotProactiveText.clock) ?? "Not set") : "Off"),
            briefing,
            ("arrow.uturn.backward", "Follow-ups", BotProactiveText.followUps(u.loops)),
            ("moon", "Quiet hours", u.quietHours.map { $0.enabled ? $0.label : "Off" } ?? "Off"),
        ]
        return Section {
            ForEach(rows, id: \.1) { r in
                Button(action: openSettings) {
                    HStack(spacing: 10.5) {
                        Image(systemName: r.0).font(.scaled(17)).foregroundStyle(T3M.fg)
                            .frame(width: MSMetrics.rowIcon)
                        Text(r.1).font(MSType.body).foregroundStyle(T3M.fg)
                        Spacer(minLength: 8)
                        Text(r.2).font(MSType.body.monospacedDigit()).foregroundStyle(T3M.muted).lineLimit(1)
                        Image(systemName: "chevron.right").font(.scaled(13, weight: .semibold)).foregroundStyle(T3M.chevron)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MobileTodayPressStyle())
                .listRowBackground(T3M.groupedCard)
                .listRowSeparatorTint(T3M.fg.opacity(0.08))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 47.5 }
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)) // 44 pt rows, like Settings
                .accessibilityHint("Opens the proactive settings")
            }
        } header: {
            MobileTodayHeader(title: "Coming up")
        }
    }
}

// MARK: - Pieces

/// Section title like the Settings pages: sentence case, footnote, medium, muted.
struct MobileTodayHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(MSType.footnoteMedium)
            .foregroundStyle(T3M.muted)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Row of "Needs you": a monochrome symbol, title, up to two lines of detail, a trailing control.
struct MobileTodayRow<Trailing: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 10.5) {
            Image(systemName: symbol).font(.scaled(17)).foregroundStyle(T3M.fg)
                .frame(width: MSMetrics.rowIcon).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.scaled(16, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(2)
                if !detail.isEmpty {
                    Text(detail).font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A follow-up, Reminders style: tap the circle to mark it done (swipe for Snooze).
struct MobileTodayLoopRow: View {
    let title: String
    let detail: String
    let checked: Bool
    let done: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 10.5) {
            Button(action: done) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.scaled(21, weight: .light))
                    .foregroundStyle(checked ? BotProactiveStyle.green : T3M.muted)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.bounce, value: reduceMotion ? false : checked)
                    .frame(width: MSMetrics.rowIcon, height: 44)
                    .contentShape(Rectangle().inset(by: -10))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Mark \(title) done")
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.scaled(16, weight: .medium)).foregroundStyle(checked ? T3M.muted : T3M.fg)
                    .strikethrough(checked, color: T3M.muted).lineLimit(2)
                Text(detail).font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// A line of "Done today": the time, then what happened. A message the bot wrote on its own is
/// quoted, with the accent sparkle before its detail.
struct MobileTodayDoneRow: View {
    let item: BotDoneItem
    let detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(BotProactiveText.clock(item.at))
                .font(.scaled(14).monospacedDigit()).foregroundStyle(T3M.tertiary)
                .frame(width: 40, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.kind == "proactive" ? "“\(item.title)”" : item.title)
                    .font(MSType.body).foregroundStyle(T3M.fg).lineLimit(2)
                HStack(spacing: 4) {
                    if item.kind == "proactive" {
                        Image(systemName: BotProactiveStyle.sparkle).font(.scaled(10, weight: .bold))
                            .foregroundStyle(BotProactiveStyle.pink)
                    }
                    Text(detail).font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Capsule button of the Today tab. `.primary` is the filled accent, kept for one action per
/// screen; `.secondary` a quiet fill; `.plain` text only. Turns into a check when its action lands
/// and keeps its size while busy.
struct MobileTodayButton: View {
    enum Style { case primary, secondary, plain }
    let title: String
    var style: Style = .secondary
    var busy = false
    var landed = false
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(landed ? 0 : 1)
                if landed {
                    Image(systemName: "checkmark").font(.scaled(14, weight: .bold))
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
                }
            }
            .font(.scaled(14, weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, style == .plain ? 6 : 14)
            .frame(minHeight: 32)
            .background(Capsule().fill(fill))
            .contentShape(Capsule())
            .animation(MobileMotion.snappy, value: landed)
        }
        .buttonStyle(MobileTodayPressStyle(scale: 0.95))
        .disabled(busy || landed)
        .opacity(busy ? 0.6 : 1)
        .frame(minHeight: 44)
        .accessibilityLabel(landed ? "\(title), done" : title)
    }

    private var foreground: Color {
        switch style {
        case .primary: .white
        case .secondary: T3M.fg
        case .plain: BotProactiveStyle.pink
        }
    }

    private var fill: Color {
        switch style {
        case .primary: landed ? BotProactiveStyle.green : BotProactiveStyle.pink
        case .secondary: landed ? BotProactiveStyle.green.opacity(0.22) : T3M.fg.opacity(0.1)
        case .plain: .clear
        }
    }
}

/// Pressed state of the Today rows and buttons: a slight dim and shrink.
struct MobileTodayPressStyle: ButtonStyle {
    var scale: CGFloat = 1
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(MobileMotion.snappy, value: configuration.isPressed)
    }
}

/// "✦ Proactive · next check in 12 min" under the bot's name; ticks every 30 seconds. The sparkle
/// carries the accent, the words stay quiet.
struct MobileProactiveLine: View {
    let feed: BotTodayFeed

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            HStack(spacing: 5) {
                Image(systemName: BotProactiveStyle.sparkle).font(.scaled(11, weight: .bold))
                    .foregroundStyle(BotProactiveStyle.pink)
                Text(BotProactiveText.pill(feed, now: ctx.date)).font(.scaled(14, weight: .medium))
                    .foregroundStyle(T3M.muted)
                    .contentTransition(.numericText())
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// "✦ Proactive" above a reply the bot wrote on its own, in its home thread.
struct MobileProactiveBadge: View {
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        if sizeClass == .compact {
            // iPhone: a plain gray caption, no pink and no sparkle (bot page redesign).
            Text("On its own")
                .font(.scaled(12, weight: .medium))
                .foregroundStyle(T3M.muted)
                .accessibilityLabel("Written by the bot on its own initiative")
        } else {
            badge
        }
    }

    private var badge: some View {
        HStack(spacing: 4) {
            Image(systemName: BotProactiveStyle.sparkle).font(.scaled(10, weight: .bold))
            Text("Proactive").font(.scaled(12, weight: .semibold))
        }
        .foregroundStyle(T3.hex(0xF472B6))
        .padding(.horizontal, 8).frame(height: 20)
        .background(Capsule().fill(BotProactiveStyle.pink.opacity(0.16)))
        .accessibilityLabel("Written by the bot on its own initiative")
    }
}
