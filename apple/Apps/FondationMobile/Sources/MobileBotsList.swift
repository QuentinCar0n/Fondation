import FondationKit
import SwiftUI

// [bots] iPhone and iPad (docs/bots/SPEC.md 8.2): the list of bots with "Stop all" always on top
// (or "Resume all" during a global stop), the entry in the Chats list, the iPad sidebar section
// above the projects, and the small parts shared by the bot screens (avatar, status mark, tag,
// labels, notices). Same behavior as the Mac (BotsSidebarSection.swift, BotPage.swift).

/// List of the bots, pushed from the Chats list (`MobileScreensRoute.bots`).
struct MobileBotsList: View {
    @Bindable var store: FondationStoreViewModel
    /// Opens the New bot sheet once the list shows (route `bots-new`).
    var opensNewBot = false
    @State private var showNewBot = false
    @State private var busy = false
    @State private var loaded = false
    @State private var notices = MobileBotNotices.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Nothing to stop without a bot: the control shows once there is one, or during a
                // global stop (so "Resume all" stays reachable).
                if !store.bots.isEmpty || store.botsStopped { globalControl }
                if let holder = store.botScreenHolder {
                    MobileBotHolderLine(store: store, holder: holder, forBotId: nil)
                        .padding(.horizontal, 4)
                }
                if store.bots.isEmpty {
                    emptyState
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(store.bots.enumerated()), id: \.element.id) { i, bot in
                            Button { MobileScreens.push(.bot(id: bot.id)) } label: {
                                MobileBotRow(bot: bot, waiting: MobileBotsData.waiting(bot, store: store))
                            }
                            .buttonStyle(MobileRowPressStyle())
                            .overlay(alignment: .top) {
                                if i > 0 { Rectangle().fill(T3M.borderSubtle).frame(height: 1).padding(.leading, 62) }
                            }
                        }
                    }
                    .background(T3M.groupedCard)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle("Bots")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The empty state has its own button: no second "+" until there is a list.
            if !store.bots.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showNewBot = true } label: { Image(systemName: "plus").foregroundStyle(T3M.fg) }
                        .accessibilityLabel("New bot")
                }
            }
        }
        .task {
            await store.refreshBots()
            loaded = true
            BotProactiveStore.shared.startPolling(store: store)
            if opensNewBot && !showNewBot {
                try? await Task.sleep(for: .milliseconds(400))
                showNewBot = true
            }
        }
        .refreshable { await store.refreshBots() }
        .sheet(isPresented: $showNewBot) {
            MobileNewBotSheet(store: store) { bot in
                showNewBot = false
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    MobileScreens.push(.bot(id: bot.id))
                }
            }
        }
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
    }

    /// "Stop all" is always on top of the list; during a global stop it becomes "Resume all".
    private var globalControl: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.botsStopped {
                HStack(spacing: 10) {
                    Image(systemName: "stop.circle.fill").font(.system(size: 20)).foregroundStyle(FondationPalette.diffRed)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("All bots are stopped").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                        Text("None of them acts until you resume them.").font(.system(size: 13)).foregroundStyle(T3M.muted)
                    }
                    Spacer(minLength: 0)
                }
                MobileBotWideButton(title: "Resume all", icon: "play.fill", tint: T3M.primary, busy: busy) {
                    run {
                        await store.resumeAllBots()
                        if store.botsStopped {
                            notices.error("Could not resume the bots", store.isConnected
                                ? "The Mac did not confirm. Try again."
                                : "Not connected to your Mac.")
                        }
                    }
                }
            } else {
                // The emergency control, compact: one tap, no dialog ("Resume all" undoes it).
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(countLine).font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                        Text("Stop all halts every bot mid-turn.")
                            .font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button { stopAll() } label: {
                        HStack(spacing: 6) {
                            if busy { ProgressView().tint(FondationPalette.diffRed) } else {
                                Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold))
                            }
                            Text("Stop all").font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundStyle(FondationPalette.diffRed)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 36)
                        .background(FondationPalette.diffRed.opacity(0.16), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityLabel("Stop all bots")
                    .accessibilityHint("Stops every bot at once, wherever it is in its turn.")
                }
            }
        }
        .padding(store.botsStopped ? 14 : 16)
        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    /// "2 bots · 1 working" above the stop control.
    private var countLine: String {
        let n = store.bots.count
        let working = store.bots.filter { $0.status == .working || $0.status == .waitingApproval }.count
        let count = n == 1 ? "1 bot" : "\(n) bots"
        return working > 0 ? "\(count) · \(working) working" : count
    }

    private func stopAll() {
        run {
            // The daemon's answer, not `botsStopped`, which may already be true.
            if !(await store.stopAllBots()) {
                notices.error("Could not stop the bots", store.isConnected
                    ? "The Mac did not confirm the stop. Try again."
                    : "Not connected to your Mac.")
            }
        }
    }

    private func run(_ action: @escaping () async -> Void) {
        busy = true
        Task {
            await action()
            busy = false
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !loaded {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 48)
        } else {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 12) {
                    Image(systemName: "person.2.badge.gearshape.fill")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(T3M.primary)
                        .frame(width: 56, height: 56)
                        .background(T3M.primary.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .accessibilityHidden(true)
                    Text("Put a bot to work").font(.system(size: 24, weight: .bold)).foregroundStyle(T3M.fg)
                    Text("A bot runs on your Mac on its own, and you stay in control from here.")
                        .font(.system(size: 15)).foregroundStyle(T3M.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 16) {
                    feature("tray.full", "Works from its inbox", "Tasks from you, a schedule, Telegram or iMessage.")
                    feature("macwindow", "Uses your Mac's apps", "It clicks, types and reads the screen like you would.")
                    feature("hand.raised", "Asks before it acts", "Approve sensitive steps from your iPhone or the Mac.")
                }
                MobileBotWideButton(title: "Create a bot", icon: "plus", tint: T3M.primary) { showNewBot = true }
            }
            .padding(20)
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    private func feature(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg)
                .frame(width: 36, height: 36)
                .background(T3M.fg.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                Text(detail).font(.system(size: 13)).foregroundStyle(T3M.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// One bot in the list: avatar, name, status (with its reason) and mode, cards waiting, chevron.
struct MobileBotRow: View {
    let bot: Bot
    let waiting: Int

    var body: some View {
        HStack(spacing: 14) {
            MobileBotAvatar(avatar: bot.avatar, name: bot.name, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(bot.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg).lineLimit(1)
                    if MobileBotsData.isProactive(bot) { MobileProactiveMark() }
                }
                HStack(spacing: 6) {
                    MobileBotStatusDot(status: bot.status)
                    Text(bot.status.label).font(.system(size: 13, weight: .medium)).foregroundStyle(bot.status.color)
                    if let reason = bot.statusReason, !reason.isEmpty {
                        Text(reason).font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(1)
                    } else {
                        Text("· \(bot.mode.title)").font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if waiting > 0 { MobileBotBadge(count: waiting, proactive: MobileBotsData.isProactive(bot)) }
            Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.chevron)
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(MobileBotsData.accessibility(name: bot.name, status: bot.status, reason: bot.statusReason, waiting: waiting))
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Entry in the Chats list and iPad sidebar section

/// Bots in the Chats list. iPhone: one row that opens the list. iPad sidebar: a "Bots" section above
/// the projects, one row per bot, each page opening in the main column.
struct MobileBotsEntry: View {
    @Bindable var store: FondationStoreViewModel
    let sidebar: Bool
    @State private var selection = MobileBotsSelection.shared

    var body: some View {
        Group {
            if sidebar { sidebarSection } else { phoneRow }
        }
        .listRowInsets(EdgeInsets()).listRowBackground(T3M.screen).listRowSeparator(.hidden)
        // Today feeds of every bot: the ✦ marks and the "Needs you" counts.
        .task { BotProactiveStore.shared.startPolling(store: store) }
    }

    private var phoneRow: some View {
        Button { MobileScreens.push(.bots()) } label: {
            HStack(spacing: 12) {
                avatars.frame(width: 44, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bots").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                    Text(summary).font(.system(size: 13))
                        .foregroundStyle(store.botsStopped ? FondationPalette.diffRed : T3M.muted).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                let waiting = MobileBotsData.totalWaiting(store)
                if waiting > 0 { MobileBotBadge(count: waiting) }
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.chevron)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .padding(.horizontal, 16).padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel({
            let waiting = MobileBotsData.totalWaiting(store)
            return "Bots, \(summary)" + (waiting > 0 ? ", \(waiting) waiting for your OK" : "")
        }())
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private var avatars: some View {
        if store.bots.isEmpty {
            Image(systemName: "person.2.badge.gearshape").font(.system(size: 19)).foregroundStyle(T3M.muted)
                .frame(width: 30, height: 30)
        } else {
            HStack(spacing: -9) {
                ForEach(store.bots.prefix(3)) { bot in
                    MobileBotAvatar(avatar: bot.avatar, name: bot.name, size: 26)
                        .background(Circle().fill(T3M.groupedCard).frame(width: 30, height: 30))
                }
            }
        }
    }

    private var summary: String {
        if store.botsStopped { return "All stopped" }
        let n = store.bots.count
        if n == 0 { return "Create a bot that works on your Mac" }
        let working = store.bots.filter { $0.status == .working || $0.status == .waitingApproval }.count
        let count = n == 1 ? "1 bot" : "\(n) bots"
        return working > 0 ? "\(count) · \(working) working" : count
    }

    private var sidebarSection: some View {
        VStack(spacing: 0) {
            Button { MobileScreens.replaceRoot(.bots()) } label: {
                HStack(spacing: 6) {
                    Text("Bots").font(.system(size: 13, weight: .medium))
                    Spacer()
                    if store.botsStopped {
                        Text("All stopped").font(.system(size: 12, weight: .medium)).foregroundStyle(FondationPalette.diffRed)
                    }
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(T3M.chevron)
                }
                .foregroundStyle(T3M.muted)
                .padding(.horizontal, 20)
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.botsStopped ? "Bots, all stopped" : "Bots")
            .accessibilityHint("Opens the list of bots")
            if store.bots.isEmpty {
                Button { MobileScreens.replaceRoot(.bots(newBot: true)) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "plus").font(.system(size: 14, weight: .medium)).frame(width: 22)
                        Text("New bot").font(.system(size: 15))
                        Spacer()
                    }
                    .foregroundStyle(T3M.muted)
                    .padding(.horizontal, 20).frame(height: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MobileRowPressStyle())
            }
            ForEach(store.bots) { bot in
                let waiting = MobileBotsData.waiting(bot, store: store)
                let active = selection.activeBotId == bot.id
                Button { MobileScreens.replaceRoot(.bot(id: bot.id)) } label: {
                    HStack(spacing: 10) {
                        MobileBotAvatar(avatar: bot.avatar, name: bot.name, size: 22)
                        Text(bot.name).font(.system(size: 15, weight: active ? .semibold : .regular))
                            .foregroundStyle(T3M.fg).lineLimit(1)
                        if MobileBotsData.isProactive(bot) { MobileProactiveMark() }
                        Spacer(minLength: 4)
                        if waiting > 0 { MobileBotBadge(count: waiting, proactive: MobileBotsData.isProactive(bot)) }
                        MobileBotStatusDot(status: bot.status)
                    }
                    .padding(.horizontal, 12).frame(height: 40)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(active ? T3M.fg.opacity(0.08) : .clear))
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MobileRowPressStyle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(MobileBotsData.accessibility(name: bot.name, status: bot.status, reason: nil, waiting: waiting))
                .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(.top, 4).padding(.bottom, 8)
    }
}

/// Bot whose page is shown, for the highlight of the iPad sidebar row.
@MainActor
@Observable
final class MobileBotsSelection {
    static let shared = MobileBotsSelection()
    var activeBotId: String?
}

// MARK: - Data shared by the bot screens

@MainActor
enum MobileBotsData {
    /// Cards waiting in the bot's home thread (`BotSidebarItem.unread`).
    /// For a proactive bot, everything in its "Needs you" (cards, memory suggestions, follow-ups due).
    static func waiting(_ bot: Bot, store: FondationStoreViewModel) -> Int {
        let cards = BotSidebarItem.make(bot: bot, homeThread: store.shell?.activeThreads.first { $0.id == bot.homeThreadId }).unread
        let proactive = BotProactiveStore.shared
        return proactive.isProactive(bot.id) ? max(cards, proactive.needsYouCount(bot.id)) : cards
    }

    static func isProactive(_ bot: Bot) -> Bool { BotProactiveStore.shared.isProactive(bot.id) }

    static func totalWaiting(_ store: FondationStoreViewModel) -> Int {
        store.bots.reduce(0) { $0 + waiting($1, store: store) }
    }

    /// Bots' home threads: never in the normal thread lists, and their actions are reduced.
    static func homeThreadIds(_ store: FondationStoreViewModel) -> Set<String> {
        Set(store.bots.map(\.homeThreadId).filter { !$0.isEmpty })
    }

    /// Threads left out of the normal lists and of the Settled shelf: a bot's home thread, or any
    /// thread of a bot's project (`prj_bot_<id>`).
    static func hidesThread(projectId: String, threadId: String, homeThreadIds: Set<String>) -> Bool {
        isBotProject(projectId) || homeThreadIds.contains(threadId)
    }

    /// The bot whose home thread this is: opening that thread from search, the palette or a link
    /// shows the bot page instead of a plain thread.
    static func botId(forHomeThread threadId: String, store: FondationStoreViewModel) -> String? {
        guard !threadId.isEmpty else { return nil }
        return store.bots.first { $0.homeThreadId == threadId }?.id
    }

    static func accessibility(name: String, status: BotStatus, reason: String?, waiting: Int) -> String {
        var s = "\(name), \(status.label)"
        if let reason, !reason.isEmpty { s += ", \(reason)" }
        if waiting > 0 { s += ", \(waiting) waiting for your OK" }
        return s
    }

    static func sourceLabel(_ source: BotInboxSource) -> String {
        switch source {
        case .app: "From you"
        case .schedule: "Scheduled task"
        case .bot: "From a bot"
        case .imessage: "iMessage"
        case .telegram: "Telegram"
        case .unknown(let raw): raw.isEmpty ? "Unknown" : raw
        }
    }

    static func decisionTint(_ d: BotJournalDecision) -> Color {
        switch d {
        case .auto, .unknown: T3M.muted
        case .approvedOnce, .approvedSession: FondationPalette.doneGreen
        case .denied, .blocked: FondationPalette.diffRed
        case .timeout: FondationPalette.amber
        }
    }

    static func outcomeTint(_ o: BotJournalOutcome) -> Color {
        switch o {
        case .ok: FondationPalette.doneGreen
        case .error, .stopped: FondationPalette.diffRed
        case .screenLocked, .screenBusy: FondationPalette.amber
        case .userTookControl: FondationPalette.terracotta
        case .unknown: T3M.muted
        }
    }

    /// "Fondation Computer Helper needs Accessibility permission on your Mac." for a known missing
    /// permission; nil for any other reason (shown as the helper wrote it).
    static func permissionMessage(forReason reason: String) -> String? {
        let r = reason.lowercased()
        guard r.contains("permission") || r.contains("not allowed") else { return nil }
        let name: String
        if r.contains("screen recording") || r.contains("screen capture") {
            name = "Screen Recording"
        } else if r.contains("input monitoring") {
            name = "Input Monitoring"
        } else if r.contains("accessibility") {
            name = "Accessibility"
        } else {
            return nil
        }
        return "Fondation Computer Helper needs \(name) permission. On your Mac, open System Settings, Privacy & Security, \(name), and turn it on."
    }
}

// MARK: - Small views

/// Who drives the Mac's screen now: one bot at a time (daemon screen lease).
struct MobileBotHolderLine: View {
    @Bindable var store: FondationStoreViewModel
    let holder: String?
    /// The bot whose page shows the line: its own lease reads blue, another bot's amber.
    let forBotId: String?

    var body: some View {
        let name = holder.flatMap { h in store.bots.first { $0.id == h }?.name } ?? (holder == nil ? nil : "Another bot")
        let color: Color = holder == nil ? T3M.muted : (forBotId == nil || holder == forBotId ? FondationPalette.workingBlue : FondationPalette.amber)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Image(systemName: "display").font(.system(size: 13)).foregroundStyle(color)
                Text(name.map { "\($0) is using the screen" } ?? "No bot is using the screen")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(holder == nil ? T3M.muted : T3M.fg)
            }
            if let holder, let forBotId, holder != forBotId {
                Text("This bot waits for the screen before it acts on it.")
                    .font(.system(size: 13)).foregroundStyle(T3M.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Full-width capsule button ("Stop all", "Resume all").
struct MobileBotWideButton: View {
    let title: String
    let icon: String
    let tint: Color
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().tint(.white) } else { Image(systemName: icon).font(.system(size: 14, weight: .bold)) }
                Text(title).font(.system(size: 16, weight: .bold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(tint, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel(title)
    }
}

/// Count of cards waiting for the user's OK.
struct MobileBotBadge: View {
    let count: Int
    /// Pink "Needs you" count of a proactive bot instead of the amber cards count.
    var proactive = false
    var body: some View {
        Text("\(count)")
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(proactive ? Color.white : Color.black.opacity(0.85))
            .padding(.horizontal, 6)
            .frame(minWidth: 20, minHeight: 20)
            .background(Capsule().fill(proactive ? BotProactiveStyle.pink : FondationPalette.amber))
            .contentTransition(.numericText())
            .accessibilityHidden(true)
    }
}

/// The bot's emoji, or its initial on a tinted disc when it has none.
struct MobileBotAvatar: View {
    let avatar: String
    let name: String
    var size: CGFloat = 24

    var body: some View {
        let emoji = avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if !emoji.isEmpty && emoji.count <= 2 {
                Text(emoji).font(.system(size: size * 0.8))
            } else {
                Text(T3.monogram(name))
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Circle().fill(T3.badgeTint(for: name)))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Status mark: a dot while the bot runs or waits, a glyph when it cannot act (paused, blocked,
/// stopped), so those read apart without relying on color.
struct MobileBotStatusDot: View {
    let status: BotStatus
    var size: CGFloat = 8

    var body: some View {
        Group {
            if let glyph = Self.glyph(status) {
                Image(systemName: glyph)
                    .font(.system(size: size + 5, weight: .semibold))
                    .foregroundStyle(status.color)
                    .frame(width: size + 5, height: size + 5)
            } else {
                Circle().fill(status.color).frame(width: size, height: size)
            }
        }
        .accessibilityLabel(status.label)
    }

    static func glyph(_ status: BotStatus) -> String? {
        switch status {
        case .paused: "pause.circle.fill"
        case .blocked: "exclamationmark.circle.fill"
        case .stopped: "stop.circle.fill"
        default: nil
        }
    }
}

/// Small colored label (decision, result, "Webhook").
struct MobileBotTag: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Capsule().fill(color.opacity(0.15)))
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: - Notices

/// Short message at the bottom of a bot screen after a save or a refused action.
@MainActor
@Observable
final class MobileBotNotices {
    static let shared = MobileBotNotices()

    struct Notice: Equatable, Identifiable {
        let id = UUID()
        let success: Bool
        let title: String
        let detail: String?
    }

    var current: Notice?

    func success(_ title: String) { show(Notice(success: true, title: title, detail: nil)) }

    func error(_ title: String, _ detail: String) { show(Notice(success: false, title: title, detail: detail)) }

    private func show(_ notice: Notice) {
        withAnimation(.snappy(duration: 0.25)) { current = notice }
        AccessibilityNotification.Announcement(notice.detail.map { "\(notice.title). \($0)" } ?? notice.title).post()
        let id = notice.id
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(notice.success ? 2.2 : 4.5))
            if current?.id == id { withAnimation(.snappy(duration: 0.25)) { current = nil } }
        }
    }
}

struct MobileBotNoticeView: View {
    let notices: MobileBotNotices

    var body: some View {
        if let n = notices.current {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: n.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(n.success ? FondationPalette.doneGreen : FondationPalette.diffRed)
                VStack(alignment: .leading, spacing: 2) {
                    Text(n.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.fg)
                    if let d = n.detail { Text(d).font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(3) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(T3M.border, lineWidth: 1))
            .padding(.horizontal, 16).padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .onTapGesture { notices.current = nil }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isStaticText)
        }
    }
}

extension MobileScreens {
    /// [bots] iPad sidebar: opens the route as the only screen of the detail column, like a thread
    /// row (`path = [.thread(id)]`), instead of replacing only the top of the stack.
    static func replaceRoot(_ route: MobileScreensRoute) {
        NotificationCenter.default.post(name: .mobileScreensReplace, object: route, userInfo: ["root": true])
    }
}

extension FondationStoreViewModel {
    /// [bots] The user's projects, without the bots' projects (`prj_bot_<id>`): the lists that start a
    /// thread or pick a project never offer a bot's project.
    var userProjects: [Project] { (shell?.projects ?? []).filter { !$0.isBotProject } }
}

/// ✦ after the name of a proactive bot.
struct MobileProactiveMark: View {
    var body: some View {
        Image(systemName: BotProactiveStyle.sparkle)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(BotProactiveStyle.pink)
            .accessibilityLabel("Proactive")
    }
}
