import FondationKit
import SwiftUI

// [bots] Page of a bot on iPad (docs/bots/SPEC.md 8.2 and 13.7): a large title with the bot's face
// and its status word, then a segmented control Chat · Today · Screen · Journal (design review
// BOT-1: the same surfaces and order on Mac, iPhone and iPad; the page opens on the chat); Settings
// opens as a sheet from the menu. It opens in the main column from the sidebar's Bots section.
// On iPhone (compact width): MobileBotPhonePage (MobileBotPhone.swift), the chat under a slim
// header with the same segments, and the settings sheet MobileBotSheet.

/// The tabs of a bot's page: the first four in the segmented control (Chat first), Settings in a sheet.
enum MobileBotTab: String, CaseIterable, Hashable, Identifiable {
    case today, conversation, screen, journal, settings

    var id: String { rawValue }
    static let segments: [MobileBotTab] = [.conversation, .today, .screen, .journal]

    var segmentTitle: String { self == .conversation ? "Chat" : title }

    var icon: String {
        switch self {
        case .today: "sun.max"
        case .conversation: "bubble.left"
        case .screen: "display"
        case .journal: "list.bullet.rectangle"
        case .settings: "gearshape"
        }
    }

    var title: String {
        switch self {
        case .today: "Today"
        case .conversation: "Conversation"
        case .screen: "Screen"
        case .journal: "Journal"
        case .settings: "Settings"
        }
    }

    /// Launch setting for proofs: `FONDATION_BOT_TAB=today|conversation|screen|journal|settings`.
    /// On iPhone: `conversation` is the chat, `settings` the settings sheet, `today`, `screen` and
    /// `journal` that segment.
    static func launchOverride() -> MobileBotTab? {
        let raw = UserDefaults.standard.string(forKey: "FONDATION_BOT_TAB") ?? ProcessInfo.processInfo.environment["FONDATION_BOT_TAB"]
        return raw.flatMap(MobileBotTab.init(rawValue:))
    }
}

struct MobileBotPage: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    /// Segment shown: Today, Chat, Screen or Journal.
    @State private var segment: MobileBotTab
    /// Settings, open as a sheet over the page.
    @State private var sheet: MobileBotTab?
    @State private var proactive = BotProactiveStore.shared
    @State private var showInfo = false
    @State private var listChecked = false
    @State private var busy = false
    @State private var notices = MobileBotNotices.shared
    @State private var selection = MobileBotsSelection.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The app's read-aloud controller, for the thread view of the conversation.
    /// Only when the app has no voice controller yet; the app's own one (`VoiceController.active`)
    /// is used otherwise, so opening the page never creates a second one.
    @State private var spareVoice: VoiceController?
    private let initialTab: MobileBotTab
    /// The page asked for, before the launch override (iPhone: `.today` from a list is the chat).
    private let requestedTab: MobileBotTab

    init(store: FondationStoreViewModel, botId: String, initialTab: MobileBotTab = .conversation) {
        self.store = store
        self.botId = botId
        self.requestedTab = initialTab
        let tab = MobileBotTab.launchOverride() ?? initialTab
        self.initialTab = tab
        _segment = State(initialValue: tab == .settings ? .conversation : tab)
    }

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        if sizeClass == .compact {
            MobileBotPhonePage(store: store, botId: botId, start: phoneStart)
        } else {
            regularBody
        }
    }

    /// iPhone: the segment (or the settings sheet) opened first, nil for the chat.
    private var phoneStart: MobileBotTab? {
        let tab = MobileBotTab.launchOverride() ?? requestedTab
        return tab == .conversation ? nil : tab
    }

    // Large title, segmented control, then the segment. The chat keeps its composer at the bottom.
    private var regularBody: some View {
        Group {
            if let bot {
                VStack(spacing: 0) {
                    topBar(bot)
                    segmentContent(bot)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .id(bot.id) // per-bot state (turn filter, drafts) never carries over to another bot
            } else {
                missing
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(MStyle.screen.ignoresSafeArea())
        .toolbar(bot == nil ? .visible : .hidden, for: .navigationBar)
        .mobileKeepsSwipeBack() // the bar is hidden: keep the edge swipe back to the list
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
        .sheet(item: $sheet) { tab in tabSheet(tab) }
        .sheet(isPresented: $showInfo) {
            if let bot { infoSheet(bot) }
        }
        .task(id: botId) {
            listChecked = false
            if bot == nil { await store.refreshBots() }
            listChecked = true
            if initialTab == .settings && sheet == nil { sheet = .settings }
            await proactive.refresh(botId, store: store)
            proactive.startPolling(store: store)
        }
        .haptic(.select, trigger: segment)
        .onAppear { selection.activeBotId = botId }
        .onDisappear { if selection.activeBotId == botId { selection.activeBotId = nil } }
    }

    // MARK: Floating bar

    private func topBar(_ bot: Bot) -> some View {
        let large = segment != .conversation
        let feed = proactive.feed(bot.id)
        return VStack(alignment: .leading, spacing: large ? 12 : 8) {
            HStack(spacing: 10) {
                // iPad shows the page from the sidebar: nothing to go back to.
                if sizeClass == .compact {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left").glyphFont(16, weight: .semibold)
                            .foregroundStyle(MStyle.fg).frame(width: 40, height: 40)
                            .modifier(FilesGlassCircle(enabled: true))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                }
                if !large { identity(bot, feed: feed, large: false) }
                Spacer(minLength: 0)
                MobileBotPauseButton(store: store, botId: bot.id) // BOT-2: Pause and Resume in the header
                menu(bot)
            }
            if large { identity(bot, feed: feed, large: true) }
            if let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
                MobileBotIssuePill(issue: issue) { showInfo = true }
            }
            // Solid tabs, the same control as the Mac header (Wave 2): not the glassy system chips.
            BotSegmentedTabs(MobileBotTab.segments.map { t in
                BotSegment(id: t, title: t.segmentTitle, badge: t == .today ? MobileBotsData.waiting(bot, store: store) : 0)
            }, selection: segment) { t in
                withAnimation(MobileMotion.spring) { segment = t }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Section")
            .accessibilityIdentifier("fd.bots.tabs")
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 10)
        .background(MStyle.screen)
    }

    /// Avatar, name and the status word under it; tap for the bot's controls.
    private func identity(_ bot: Bot, feed: BotTodayFeed?, large: Bool) -> some View {
        let word = BotStatusWord.of(bot, waiting: MobileBotsData.waiting(bot, store: store) > 0, allStopped: store.botsStopped)
        return Button { showInfo = true } label: {
            HStack(spacing: large ? 14 : 10) {
                BotAvatar(bot: bot, size: large ? 52 : 30)
                VStack(alignment: .leading, spacing: large ? 3 : 1) {
                    Text(bot.name).textFont(large ? 30 : 17, weight: .bold).foregroundStyle(MStyle.fg).lineLimit(1)
                    MobileBotStatusText(word: word, action: BotCurrentAction.text(page: store.currentPage, bot: bot),
                                        size: large ? 14 : 12.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(bot.name), \(word.label)")
        .accessibilityHint("Shows the bot's status and controls")
    }

    private func menu(_ bot: Bot) -> some View {
        Menu {
            controlButton(bot)
            Divider()
            Button { sheet = .settings } label: { Label("Settings", systemImage: "gearshape") }
        } label: {
            Image(systemName: "ellipsis").glyphFont(16, weight: .semibold)
                .foregroundStyle(MStyle.fg).frame(width: 40, height: 40)
                .modifier(FilesGlassCircle(enabled: true))
        }
        .accessibilityLabel("Bot menu")
    }

    /// Pause, Resume or Try again, for the menu.
    @ViewBuilder
    private func controlButton(_ bot: Bot) -> some View {
        switch bot.status {
        case .paused:
            Button { act("Could not resume the bot") { await store.resumeBot(bot.id) } } label: {
                Label("Resume", systemImage: "play.fill")
            }
            .disabled(busy || store.botsStopped)
        case .idle, .working, .waitingApproval:
            Button { act("Could not pause the bot") { await store.pauseBot(bot.id) } } label: {
                Label("Pause", systemImage: "pause.fill")
            }
            .disabled(busy)
        case .blocked:
            Button { act("Could not start the bot again") { await store.resumeBot(bot.id) } } label: {
                Label("Try again", systemImage: "arrow.clockwise")
            }
            .disabled(busy || store.botsStopped)
        default:
            EmptyView()
        }
    }

    // MARK: Info sheet (tap on the avatar)

    private func infoSheet(_ bot: Bot) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                BotAvatar(bot: bot, size: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text(bot.name).textFont(22, weight: .bold).foregroundStyle(MStyle.fg).lineLimit(1)
                    MobileBotStatusText(word: BotStatusWord.of(bot, waiting: MobileBotsData.waiting(bot, store: store) > 0,
                                                               allStopped: store.botsStopped), size: 14)
                }
                Spacer(minLength: 0)
            }
            if bot.status == .blocked { blockedNotice(bot) }
            else if let reason = bot.statusReason, !reason.isEmpty {
                Text(reason).textFont(14).foregroundStyle(MStyle.muted)
            }
            if store.botsStopped { stoppedNotice }
            VStack(spacing: 0) {
                ForEach(Array([MobileBotTab.screen, .journal, .settings].enumerated()), id: \.element) { i, t in
                    Button {
                        showInfo = false
                        if t == .settings {
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(350))
                                sheet = t
                            }
                        } else {
                            segment = t
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: t.icon).glyphFont(15, weight: .medium).frame(width: 24)
                            Text(t.title).textFont(16)
                            Spacer()
                            Image(systemName: "chevron.right").glyphFont(13, weight: .semibold).foregroundStyle(MStyle.chevron)
                        }
                        .foregroundStyle(MStyle.fg)
                        .padding(.horizontal, 16).frame(minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(MobileRowPressStyle())
                    .overlay(alignment: .top) {
                        if i > 0 { Rectangle().fill(MStyle.borderSubtle).frame(height: 1).padding(.leading, 52) }
                    }
                }
            }
            .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
            if let action = infoAction(bot) {
                MobileBotWideButton(title: action.title, icon: action.icon, tint: action.tint, busy: busy) { action.run() }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20).padding(.top, 28)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .presentationBackground(MStyle.screen)
    }

    private func infoAction(_ bot: Bot) -> (title: String, icon: String, tint: Color, run: () -> Void)? {
        switch bot.status {
        case .paused where !store.botsStopped:
            return ("Resume", "play.fill", MStyle.primary, { act("Could not resume the bot") { await store.resumeBot(bot.id) } })
        case .idle, .working, .waitingApproval:
            return ("Pause", "pause.fill", MStyle.fg.opacity(0.16), { act("Could not pause the bot") { await store.pauseBot(bot.id) } })
        // A blocked bot's "Try again" is in its issue card, just above.
        default:
            return nil
        }
    }

    private func blockedNotice(_ bot: Bot) -> some View {
        MobileBotIssueCard(
            issue: BotIssue.of(status: .blocked, reason: bot.statusReason, allStopped: false)!,
            busy: busy
        ) { act("Could not start the bot again") { await store.resumeBot(bot.id) } }
    }

    @ViewBuilder private var stoppedNotice: some View {
        if let issue = BotIssue.of(status: .idle, reason: nil, allStopped: true) {
            MobileBotIssueCard(issue: issue, busy: busy) {
                busy = true
                Task { await store.resumeAllBots(); busy = false }
            }
        }
    }

    // MARK: Content

    @ViewBuilder
    private func conversation(_ bot: Bot) -> some View {
        if bot.homeThreadId.isEmpty {
            Text("This bot has no conversation yet.").textFont(14).foregroundStyle(MStyle.muted)
                .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let voice = VoiceController.active ?? spareVoice {
            // The usual thread view: messages, composer and approval cards (MobileApprovalCard).
            MobileShellView(store: store, voice: voice, embeddedThreadId: bot.homeThreadId, embedded: true)
                .environment(\.mobileBotChrome, MobileBotChrome(name: bot.name, avatar: bot.avatar, id: bot.id))
                .id(bot.homeThreadId)
                .mobileConnectionStatus(store, threadId: bot.homeThreadId)
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                .onAppear { spareVoice = VoiceController() }
        }
    }

    @ViewBuilder
    private func segmentContent(_ bot: Bot) -> some View {
        switch segment {
        case .today, .settings:
            MobileBotTodayTab(store: store, bot: bot, openChat: { segment = .conversation }, openSettings: { sheet = .settings })
                .transition(.opacity)
        case .conversation:
            conversation(bot)
        case .screen:
            MobileBotScreenTab(store: store, bot: bot).transition(.opacity)
        case .journal:
            MobileBotJournalTab(store: store, bot: bot).transition(.opacity)
        }
    }

    @ViewBuilder
    private func tabSheet(_ tab: MobileBotTab) -> some View {
        NavigationStack {
            Group {
                if let bot {
                    switch tab {
                    case .screen: MobileBotScreenTab(store: store, bot: bot)
                    case .journal: MobileBotJournalTab(store: store, bot: bot)
                    case .settings, .conversation, .today: MobileBotSettingsTab(store: store, bot: bot)
                    }
                } else {
                    missing
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(MStyle.screen.ignoresSafeArea())
            .navigationTitle(tab.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { sheet = nil }.fontWeight(.semibold)
                }
            }
        }
        .presentationDragIndicator(.visible)
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
    }

    @ViewBuilder
    private var missing: some View {
        VStack(spacing: 8) {
            if listChecked {
                Text("This bot no longer exists").textFont(18, weight: .bold).foregroundStyle(MStyle.fg)
                Text("It was deleted, or this device is connected to another environment.")
                    .textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
            } else {
                ProgressView()
                Text("Loading bot…").textFont(14).foregroundStyle(MStyle.muted)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func act(_ failure: String, _ action: @escaping () async -> String?) {
        busy = true
        Task {
            if let msg = await action() { notices.error(failure, msg) }
            busy = false
        }
    }
}

/// Small capsule button of the bot screens (Pause, Resume, Take control, Reload…).
struct MobileBotPillButton: View {
    let title: String
    var icon: String? = nil
    var prominent = false
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).glyphFont(11, weight: .bold) }
                Text(title).textFont(14, weight: .semibold)
            }
            .foregroundStyle(prominent ? MStyle.onPrimary : MStyle.fg)
            .padding(.horizontal, 13)
            .frame(minHeight: 34)
            .background(Capsule().fill(prominent ? MStyle.primary : MStyle.fg.opacity(0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityLabel(title)
    }
}
