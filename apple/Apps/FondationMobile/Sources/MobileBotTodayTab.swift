import FondationKit
import SwiftUI

// [bots] Today segment of a bot's page on iPhone and iPad (docs/bots/SPEC.md 13.7): the same
// three sections as the Mac's Today tab (BotTodayTab.swift) as a native inset-grouped list. A
// follow-up swipes left for Snooze or Done; each action plays a haptic.

struct MobileBotTodayTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    let openChat: () -> Void
    let openSettings: () -> Void
    @State private var proactive = BotProactiveStore.shared
    @State private var notices = MobileBotNotices.shared
    @State private var loaded = false
    @State private var enabling = false
    @State private var haptic = 0
    @State private var hapticWarning = 0

    private var feed: BotTodayFeed? { proactive.feed(bot.id) }

    var body: some View {
        List {
            if let feed {
                if !feed.proactive.enabled { offSection }
                needsYouSection
                doneSection(feed)
                comingUpSection(feed)
            } else {
                Section {
                    HStack(spacing: 10) {
                        if loaded {
                            Image(systemName: "wifi.slash").foregroundStyle(T3M.muted)
                            Text("Today is not available. The Mac did not answer.").font(.system(size: 15)).foregroundStyle(T3M.muted)
                        } else {
                            ProgressView()
                            Text("Loading today…").font(.system(size: 15)).foregroundStyle(T3M.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .listRowBackground(T3M.groupedCard)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(T3M.screen)
        .environment(\.defaultMinListRowHeight, 52)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: proactive.needsYou(bot.id))
        .sensoryFeedback(.success, trigger: haptic)
        .sensoryFeedback(.warning, trigger: hapticWarning)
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

    // MARK: Off

    private var offSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    MobileTodayTile(symbol: BotProactiveStyle.sparkle, tint: BotProactiveStyle.pink, size: 36)
                    Text("Let \(bot.name) speak first").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                }
                Text("It checks in on its own every 30 minutes, outside quiet hours, and only writes when something deserves you.")
                    .font(.system(size: 14)).foregroundStyle(T3M.muted)
                HStack(spacing: 8) {
                    MobileBotPillButton(title: enabling ? "Turning on…" : "Turn on", icon: "sparkle", prominent: true, disabled: enabling) { enable() }
                    MobileBotPillButton(title: "Settings", icon: "gearshape") { openSettings() }
                }
                .padding(.top, 2)
            }
            .padding(.vertical, 8)
            .listRowBackground(BotProactiveStyle.pink.opacity(0.1))
        }
    }

    private func enable() {
        enabling = true
        Task {
            defer { enabling = false }
            var s = await store.botProactiveSettings(bot.id) ?? BotProactiveSettings()
            s.enabled = true
            switch await store.saveBotProactiveSettings(bot.id, s) {
            case .success: haptic += 1
            case .failure(let e): notices.error("Could not turn on proactive", e.message)
            }
            await proactive.refresh(bot.id, store: store)
        }
    }

    // MARK: Needs you

    private var needsYouSection: some View {
        let items = proactive.needsYou(bot.id)
        return Section {
            if items.isEmpty {
                Label("Nothing waits for you", systemImage: "checkmark.circle")
                    .font(.system(size: 15)).foregroundStyle(T3M.muted)
                    .listRowBackground(T3M.groupedCard)
            }
            ForEach(items) { item in
                needsYouRow(item)
                    .listRowBackground(T3M.groupedCard)
                    .listRowSeparatorTint(T3M.borderSubtle)
            }
        } header: {
            MobileTodayHeader(title: "Needs you", count: items.count)
        }
    }

    @ViewBuilder
    private func needsYouRow(_ item: BotNeedsYouItem) -> some View {
        let tile = BotProactiveStyle.tile(item)
        switch item {
        case .approval(let c):
            MobileTodayRow(symbol: tile.symbol, tint: tile.tint, title: c.title.isEmpty ? "Approve an action" : c.title,
                           detail: c.detail.isEmpty ? "\(bot.name) waits for your OK." : c.detail) {
                MobileTodayButton(title: "Approve", primary: true) {
                    run(item) { await store.respondApproval(threadId: c.threadId, requestId: c.requestId, mode: "once"); return nil }
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Deny", role: .destructive) {
                    run(item) { await store.respondApproval(threadId: c.threadId, requestId: c.requestId, mode: "deny"); return nil }
                }
            }
            .contextMenu {
                Button { openChat() } label: { Label("Open in chat", systemImage: "bubble.left") }
            }
        case .memory(let s):
            MobileTodayRow(symbol: tile.symbol, tint: tile.tint, title: "Remember this?",
                           detail: s.reason.isEmpty ? s.text : "\(s.text) · \(s.reason)") {
                MobileTodayButton(title: "Keep", primary: true) {
                    run(item) {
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
                    run(item) { await store.dismissMemorySuggestion(bot.id, suggestionId: s.id) ? nil : "Could not dismiss it." }
                }
            }
        case .loop(let l):
            MobileTodayRow(symbol: tile.symbol, tint: tile.tint, title: l.title, detail: BotProactiveText.loopDetail(l)) {
                EmptyView()
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button { run(item) { await store.botLoopAction(bot.id, loopId: l.id, .done) } } label: {
                    Label("Done", systemImage: "checkmark")
                }
                .tint(BotProactiveStyle.green)
                Button { run(item) { await store.botLoopAction(bot.id, loopId: l.id, .snooze(untilMs: nil)) } } label: {
                    Label("Snooze", systemImage: "moon.zzz")
                }
                .tint(BotProactiveStyle.amber)
            }
            .contextMenu {
                Button { run(item) { await store.botLoopAction(bot.id, loopId: l.id, .done) } } label: { Label("Done", systemImage: "checkmark") }
                Button { run(item) { await store.botLoopAction(bot.id, loopId: l.id, .snooze(untilMs: Self.ms(Date().addingTimeInterval(3600)))) } } label: {
                    Label("Snooze 1 hour", systemImage: "clock")
                }
                Button { run(item) { await store.botLoopAction(bot.id, loopId: l.id, .snooze(untilMs: nil)) } } label: {
                    Label("Snooze until tomorrow", systemImage: "moon.zzz")
                }
                Button(role: .destructive) { run(item) { await store.botLoopAction(bot.id, loopId: l.id, .delete) } } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    static func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }

    private func run(_ item: BotNeedsYouItem, _ action: @escaping () async -> String?) {
        let id = item.id, botId = bot.id
        Task {
            var error: String?
            await proactive.act(on: id, botId: botId, store: store) {
                error = await action()
                return error == nil
            }
            if let error {
                hapticWarning += 1
                notices.error("Could not do it", error)
            } else {
                haptic += 1
            }
        }
    }

    // MARK: Done today

    private func doneSection(_ feed: BotTodayFeed) -> some View {
        Section {
            if feed.done.isEmpty && feed.quietChecks.count == 0 {
                Label(feed.proactive.enabled ? "Nothing yet. \(BotProactiveText.nextCheck(feed).capitalizedFirst)." : "Nothing yet today.",
                      systemImage: "sun.min")
                    .font(.system(size: 15)).foregroundStyle(T3M.muted)
                    .listRowBackground(T3M.groupedCard)
            }
            ForEach(feed.done) { item in
                let tile = BotProactiveStyle.tile(item)
                Button(action: openChat) {
                    MobileTodayRow(symbol: tile.symbol, tint: tile.tint,
                                   title: item.kind == "proactive" ? "“\(item.title)”" : item.title,
                                   detail: Self.doneDetail(item)) {
                        Text(BotProactiveText.clock(item.at)).font(.system(size: 13).monospacedDigit()).foregroundStyle(T3M.tertiary)
                    }
                }
                .buttonStyle(.plain)
                .listRowBackground(T3M.groupedCard)
                .listRowSeparatorTint(T3M.borderSubtle)
            }
            if feed.quietChecks.count > 0 {
                MobileTodayRow(symbol: "checkmark", tint: T3M.muted, title: BotProactiveText.quietChecks(feed.quietChecks.count),
                               detail: "Nothing to report") {
                    if let since = feed.quietChecks.since {
                        Text("since \(BotProactiveText.clock(since))").font(.system(size: 13).monospacedDigit()).foregroundStyle(T3M.tertiary)
                    }
                }
                .opacity(0.6)
                .listRowBackground(T3M.groupedCard)
            }
        } header: {
            MobileTodayHeader(title: "Done today", count: feed.done.count + (feed.quietChecks.count > 0 ? 1 : 0))
        }
    }

    static func doneDetail(_ item: BotDoneItem) -> String {
        switch item.kind {
        case "briefing": return (item.text ?? "").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "✦ ", with: "")
        case "proactive":
            if let via = item.deliveredVia, via != .app { return "Proactive · sent on \(via.label)" }
            return "Proactive"
        default: return item.source.map { "Turn · from \($0.capitalized)" } ?? "Turn"
        }
    }

    // MARK: Coming up

    private func comingUpSection(_ feed: BotTodayFeed) -> some View {
        let u = feed.upcoming
        return Section {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                MobileStatTile(label: "Next check", value: feed.proactive.enabled ? (u.nextCheckAt.map(BotProactiveText.clock) ?? "—") : "Off", symbol: "clock")
                if let e = u.eveningBriefingAt, (u.morningBriefingAt ?? .max) > e {
                    MobileStatTile(label: "Evening briefing", value: BotProactiveText.clock(e), symbol: "moon.stars")
                } else if let m = u.morningBriefingAt {
                    MobileStatTile(label: "Morning briefing", value: BotProactiveText.clock(m), symbol: "sun.horizon")
                } else {
                    MobileStatTile(label: "Briefings", value: "Off", symbol: "sun.horizon")
                }
                MobileStatTile(label: "Follow-ups", value: BotProactiveText.followUps(u.loops), symbol: "arrow.uturn.backward")
                MobileStatTile(label: "Quiet hours", value: u.quietHours.map { $0.enabled ? $0.label : "Off" } ?? "Off", symbol: "moon")
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } header: {
            MobileTodayHeader(title: "Coming up", count: nil)
        }
    }
}

// MARK: - Pieces

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

struct MobileTodayHeader: View {
    let title: String
    let count: Int?

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            if let count, count > 0 { Text("\(count)").foregroundStyle(T3M.tertiary).contentTransition(.numericText()) }
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(T3M.muted)
        .textCase(.uppercase)
    }
}

struct MobileTodayTile: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 32

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.45, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).fill(tint.opacity(0.16)))
            .accessibilityHidden(true)
    }
}

/// Row of the Today list: tile, title, one or two lines of detail, a trailing accessory.
struct MobileTodayRow<Trailing: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            MobileTodayTile(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg).lineLimit(2)
                if !detail.isEmpty {
                    Text(detail).font(.system(size: 14)).foregroundStyle(T3M.muted).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct MobileTodayButton: View {
    let title: String
    var primary = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(primary ? Color.white : T3M.fg)
                .padding(.horizontal, 14).frame(minHeight: 32)
                .background(Capsule().fill(primary ? BotProactiveStyle.pink : T3M.fg.opacity(0.1)))
        }
        .buttonStyle(.borderless)
    }
}

private struct MobileStatTile: View {
    let label: String
    let value: String
    let symbol: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(label, systemImage: symbol).font(.system(size: 12.5)).foregroundStyle(T3M.muted)
                .labelStyle(.titleAndIcon).lineLimit(1)
            Text(value).font(.system(size: 18, weight: .semibold).monospacedDigit()).foregroundStyle(T3M.fg)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// "✦ Proactive · next check in 12 min" under the bot's name; ticks every 30 seconds.
struct MobileProactiveLine: View {
    let feed: BotTodayFeed

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            HStack(spacing: 4) {
                Image(systemName: BotProactiveStyle.sparkle).font(.system(size: 11, weight: .bold))
                Text(BotProactiveText.pill(feed, now: ctx.date)).font(.system(size: 14, weight: .medium))
                    .contentTransition(.numericText())
            }
            .foregroundStyle(T3.hex(0xF472B6))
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
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(T3M.muted)
                .accessibilityLabel("Written by the bot on its own initiative")
        } else {
            badge
        }
    }

    private var badge: some View {
        HStack(spacing: 4) {
            Image(systemName: BotProactiveStyle.sparkle).font(.system(size: 10, weight: .bold))
            Text("Proactive").font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(T3.hex(0xF472B6))
        .padding(.horizontal, 8).frame(height: 20)
        .background(Capsule().fill(BotProactiveStyle.pink.opacity(0.16)))
        .accessibilityLabel("Written by the bot on its own initiative")
    }
}
