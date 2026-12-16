import AppKit
import FondationKit
import SwiftUI

/// The tabs of a bot's page (docs/bots/SPEC.md 8.1 and 13.7): Today and Conversation in the bar,
/// Screen, Journal and Settings in its overflow menu.
enum BotTab: String, CaseIterable {
    case today, conversation, screen, journal, settings

    /// Shown in the bar; the others go in the overflow menu.
    static let primary: [BotTab] = [.today, .conversation]
    static let overflow: [BotTab] = [.screen, .journal, .settings]

    var title: String {
        switch self {
        case .today: "Today"
        case .conversation: "Conversation"
        case .screen: "Screen"
        case .journal: "Journal"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .today: "sun.max"
        case .conversation: "bubble.left.and.bubble.right"
        case .screen: "display"
        case .journal: "list.bullet.rectangle"
        case .settings: "gearshape"
        }
    }
}

/// Page of a bot in the main column. The Conversation tab is the bot's home thread in the usual
/// thread view (the root view shows `BotPageHeader` above it); this view draws the other tabs.
struct BotPage: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @Binding var tab: BotTab
    /// The bot was deleted from its Settings tab, or no longer exists: leave the page.
    var onClose: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            BotPageHeader(store: store, botId: botId, tab: $tab)
            if let bot = store.bots.first(where: { $0.id == botId }) {
                Group {
                    switch tab {
                    case .today: BotTodayTab(store: store, bot: bot, openConversation: { tab = .conversation },
                                             openSettings: { tab = .settings })
                    case .conversation: Color.clear
                    case .screen: BotScreenTab(store: store, bot: bot)
                    case .journal: BotJournalTab(store: store, bot: bot)
                    case .settings: BotSettingsTab(store: store, bot: bot, onDeleted: onClose)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                Spacer()
            }
        }
    }
}

/// Top of a bot's page: avatar, name, status (with the reason of a block and "Open Settings" for
/// a missing permission), the "✦ Proactive" pill of a proactive bot, Pause or Resume, then the
/// tab bar.
struct BotPageHeader: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @Binding var tab: BotTab
    @Environment(\.colorScheme) private var scheme
    @State private var busy = false
    @State private var actionError: String?
    /// The list was fetched once since the page opened: a missing bot is gone, not loading.
    @State private var listChecked = false
    @State private var proactive = BotProactiveStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let bot = store.bots.first(where: { $0.id == botId }) {
                identity(bot)
                if bot.status == .blocked { blockedNotice(bot) }
                if store.botsStopped { stoppedNotice }
                if let actionError {
                    Text(actionError).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
                }
                BotTabBar(tab: $tab, needsYou: proactive.needsYouCount(bot.id))
            } else if listChecked {
                VStack(alignment: .leading, spacing: 4) {
                    Text("This bot no longer exists").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.fg(scheme))
                    Text("It was deleted, or this Mac is connected to another environment.")
                        .font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                }
                .padding(.vertical, 12)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading bot…").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                }
                .padding(.vertical, 12)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(T3.divider(scheme)).frame(height: 1) }
        .task(id: botId) {
            listChecked = false
            if !store.bots.contains(where: { $0.id == botId }) { await store.loadBots() }
            listChecked = true
            await proactive.refresh(botId, store: store)
        }
    }

    private func identity(_ bot: Bot) -> some View {
        HStack(spacing: 12) {
            BotAvatar(avatar: bot.avatar, name: bot.name, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(bot.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                HStack(spacing: 6) {
                    BotStatusDot(status: bot.status)
                    Text(bot.status.label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(bot.status.color)
                    if bot.status != .blocked, let reason = bot.statusReason, !reason.isEmpty {
                        Text(reason).font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                    }
                    Text("·").foregroundStyle(T3.textDim(scheme))
                    Text(bot.mode.title).font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 12)
            if let feed = proactive.feed(bot.id), feed.proactive.enabled {
                ProactivePill(feed: feed)
                    .onTapGesture { tab = .settings }
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
            // The Screen tab has its own "Take control" and "Resume".
            if tab != .screen { pauseButton(bot) }
        }
        .padding(.top, 6)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: proactive.isProactive(bot.id))
    }

    @ViewBuilder
    private func pauseButton(_ bot: Bot) -> some View {
        switch bot.status {
        case .paused:
            SSmallButton("Resume", icon: "play.fill") { run { await store.resumeBot(bot.id) } }
                .disabled(busy || store.botsStopped)
                .help(store.botsStopped ? "All bots are stopped: resume them first" : "Let the bot work again")
        case .idle, .working, .waitingApproval:
            SSmallButton("Pause", icon: "pause") { run { await store.pauseBot(bot.id) } }
                .disabled(busy)
                .help("Stop the bot after its current action, until you resume it")
        case .blocked:
            // Once the permission is granted, the bot works again ("Open Settings" is in the notice).
            SSmallButton("Try again", icon: "arrow.clockwise") { run { await store.resumeBot(bot.id) } }
                .disabled(busy || store.botsStopped)
                .help(store.botsStopped ? "All bots are stopped: resume them first" : "Check again and let the bot work")
        default:
            EmptyView()
        }
    }

    private func blockedNotice(_ bot: Bot) -> some View {
        let reason = (bot.statusReason ?? "").isEmpty ? "The bot cannot use this Mac right now." : (bot.statusReason ?? "")
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FondationPalette.diffRed)
            Text(BotPermissionLink.message(forReason: reason) ?? reason).font(.system(size: 12.5)).foregroundStyle(T3.fg(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .help(reason)
            Spacer(minLength: 8)
            if let url = BotPermissionLink.settingsURL(forReason: reason) {
                SSmallButton("Open Settings", icon: "gearshape") { NSWorkspace.shared.open(url) }
                    .help("Open Privacy & Security in System Settings")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FondationPalette.diffRed.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(FondationPalette.diffRed.opacity(0.3), lineWidth: 1))
    }

    private var stoppedNotice: some View {
        HStack(spacing: 10) {
            Image(systemName: "stop.circle.fill").foregroundStyle(FondationPalette.diffRed)
            Text("All bots are stopped. None of them acts until you resume them.")
                .font(.system(size: 12.5)).foregroundStyle(T3.fg(scheme))
            Spacer(minLength: 8)
            SSmallButton("Resume all", icon: "play.fill") { Task { busy = true; await store.resumeAllBots(); busy = false } }
                .disabled(busy)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(T3.fg(scheme).opacity(0.05)))
    }

    private func run(_ action: @escaping () async -> String?) {
        busy = true
        Task {
            actionError = await action()
            busy = false
        }
    }
}

/// Tab bar of the bot page: Today and Conversation with an underline on the open one, then
/// "Screen · Journal · Settings" in an overflow menu on the right (the open one is named there).
struct BotTabBar: View {
    @Binding var tab: BotTab
    var needsYou = 0
    @Environment(\.colorScheme) private var scheme
    @Namespace private var underline

    var body: some View {
        HStack(spacing: 20) {
            ForEach(BotTab.primary, id: \.self) { t in
                Button { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { tab = t } } label: {
                    HStack(spacing: 6) {
                        Text(t.title)
                        if t == .today, needsYou > 0 {
                            Text("\(needsYou)")
                                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5).frame(minWidth: 16, minHeight: 16)
                                .background(Capsule().fill(BotProactiveStyle.pink))
                                .contentTransition(.numericText())
                        }
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(t == tab ? T3.fg(scheme) : T3.fgMuted(scheme))
                    .padding(.vertical, 9)
                    .overlay(alignment: .bottom) {
                        if t == tab {
                            Rectangle().fill(BotProactiveStyle.pink).frame(height: 2)
                                .matchedGeometryEffect(id: "underline", in: underline)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(t == tab ? .isSelected : [])
                .accessibilityLabel(t == .today && needsYou > 0 ? "Today, \(needsYou) need you" : t.title)
            }
            Spacer()
            overflowMenu
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Bot tabs")
    }

    private var overflowMenu: some View {
        let open = BotTab.overflow.contains(tab)
        return Menu {
            ForEach(BotTab.overflow, id: \.self) { t in
                Button { tab = t } label: { Label(t.title, systemImage: t == tab ? "checkmark" : t.symbol) }
            }
        } label: {
            HStack(spacing: 4) {
                if open {
                    Text(tab.title).foregroundStyle(T3.fg(scheme))
                } else {
                    Text(BotTab.overflow.map(\.title).joined(separator: " · "))
                }
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(T3.fgMuted(scheme))
            .padding(.vertical, 9)
            .overlay(alignment: .bottom) {
                if open {
                    Rectangle().fill(BotProactiveStyle.pink).frame(height: 2)
                        .matchedGeometryEffect(id: "underline", in: underline)
                }
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More tabs")
    }
}

/// System Settings pane for a missing permission, from the block reason the helper wrote
/// ("Accessibility permission is missing", "Screen Recording permission is missing"...).
enum BotPermissionLink {
    /// "Fondation Computer Helper needs Accessibility permission." for a known missing
    /// permission; nil for any other reason (shown as the helper wrote it).
    static func message(forReason reason: String) -> String? {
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
        return "Fondation Computer Helper needs \(name) permission."
    }

    static func settingsURL(forReason reason: String) -> URL? {
        let r = reason.lowercased()
        guard r.contains("permission") || r.contains("not allowed") else { return nil }
        let pane: String
        if r.contains("screen recording") || r.contains("screen capture") {
            pane = "Privacy_ScreenCapture"
        } else if r.contains("input monitoring") {
            pane = "Privacy_ListenEvent"
        } else {
            pane = "Privacy_Accessibility"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }
}

/// Small colored label (decision, result, "Webhook").
struct BotTag: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(Capsule().fill(color.opacity(0.14)))
            .lineLimit(1)
            .fixedSize()
    }
}
