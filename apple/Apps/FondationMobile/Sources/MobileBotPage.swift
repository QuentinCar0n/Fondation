import FondationKit
import SwiftUI

// [bots] Page of a bot on iPad (docs/bots/SPEC.md 8.2 and 13.7): a large title with the bot's face
// and its proactive line, then a segmented control Today · Chat · Screen · Journal; Settings opens
// as a sheet from the menu. It opens in the main column from the sidebar's Bots section.
// On iPhone (compact width) the page is the chat itself, Messages style, with the bot's profile
// pushed from its header: MobileBotPhonePage (MobileBotPhone.swift) and MobileBotProfile.

/// The tabs of a bot's page: the first four in the segmented control, Settings in a sheet.
enum MobileBotTab: String, CaseIterable, Hashable, Identifiable {
    case today, conversation, screen, journal, settings

    var id: String { rawValue }
    static let segments: [MobileBotTab] = [.today, .conversation, .screen, .journal]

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
    /// On iPhone: `conversation` is the chat, `settings` the profile, `today`, `screen` and
    /// `journal` the profile with that page pushed.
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

    init(store: FondationStoreViewModel, botId: String, initialTab: MobileBotTab = .today) {
        self.store = store
        self.botId = botId
        self.requestedTab = initialTab
        let tab = MobileBotTab.launchOverride() ?? initialTab
        self.initialTab = tab
        _segment = State(initialValue: tab == .settings ? .today : tab)
    }

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        if sizeClass == .compact {
            MobileBotPhonePage(store: store, botId: botId, start: phoneStart)
        } else {
            regularBody
        }
    }

    /// iPhone: the page pushed over the chat at launch, nil for the chat alone.
    private var phoneStart: MobileBotTab? {
        if let forced = MobileBotTab.launchOverride() { return forced == .conversation ? nil : forced }
        switch requestedTab {
        case .today, .conversation: return nil
        default: return requestedTab
        }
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
        .background(T3M.screen.ignoresSafeArea())
        .toolbar(bot == nil ? .visible : .hidden, for: .navigationBar)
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
        .sensoryFeedback(.selection, trigger: segment)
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
                        Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(T3M.fg).frame(width: 40, height: 40)
                            .modifier(FilesGlassCircle(enabled: true))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                }
                if !large { identity(bot, feed: feed, large: false) }
                Spacer(minLength: 0)
                menu(bot)
            }
            if large { identity(bot, feed: feed, large: true) }
            if let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
                MobileBotIssuePill(issue: issue) { showInfo = true }
            }
            Picker("Section", selection: $segment.animation(.spring(response: 0.32, dampingFraction: 0.86))) {
                ForEach(MobileBotTab.segments) { t in
                    Text(segmentLabel(t, bot: bot)).tag(t)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 10)
        .background(T3M.screen)
    }

    private func segmentLabel(_ t: MobileBotTab, bot: Bot) -> String {
        let n = MobileBotsData.waiting(bot, store: store)
        return t == .today && n > 0 ? "Today · \(n)" : t.segmentTitle
    }

    /// Avatar, name and the proactive line (or the status) under it; tap for the bot's controls.
    private func identity(_ bot: Bot, feed: BotTodayFeed?, large: Bool) -> some View {
        Button { showInfo = true } label: {
            HStack(spacing: large ? 14 : 10) {
                MobileBotAvatar(avatar: bot.avatar, name: bot.name, size: large ? 52 : 30)
                    .overlay(alignment: .bottomTrailing) {
                        Circle().fill(bot.status.color).frame(width: large ? 13 : 9, height: large ? 13 : 9)
                            .overlay(Circle().stroke(T3M.screen, lineWidth: 2))
                            .offset(x: 2, y: 2)
                    }
                VStack(alignment: .leading, spacing: large ? 3 : 1) {
                    Text(bot.name).font(.system(size: large ? 30 : 17, weight: .bold)).foregroundStyle(T3M.fg).lineLimit(1)
                    if let feed, feed.proactive.enabled {
                        MobileProactiveLine(feed: feed).scaleEffect(large ? 1 : 0.9, anchor: .leading)
                    } else {
                        HStack(spacing: 5) {
                            Text(bot.status.label).foregroundStyle(bot.status.color)
                            Text("· \(bot.mode.title)").foregroundStyle(T3M.muted)
                        }
                        .font(.system(size: large ? 14 : 12.5, weight: .medium))
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(bot.name), \(bot.status.label)")
        .accessibilityHint("Shows the bot's status and controls")
    }

    private func menu(_ bot: Bot) -> some View {
        Menu {
            controlButton(bot)
            Divider()
            Button { sheet = .settings } label: { Label("Settings", systemImage: "gearshape") }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold))
                .foregroundStyle(T3M.fg).frame(width: 40, height: 40)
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
                MobileBotAvatar(avatar: bot.avatar, name: bot.name, size: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text(bot.name).font(.system(size: 22, weight: .bold)).foregroundStyle(T3M.fg).lineLimit(1)
                    HStack(spacing: 6) {
                        MobileBotStatusDot(status: bot.status)
                        Text(bot.status.label).font(.system(size: 14, weight: .medium)).foregroundStyle(bot.status.color)
                        Text("· \(bot.mode.title)").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    }
                    .accessibilityElement(children: .combine)
                }
                Spacer(minLength: 0)
            }
            if bot.status == .blocked { blockedNotice(bot) }
            else if let reason = bot.statusReason, !reason.isEmpty {
                Text(reason).font(.system(size: 14)).foregroundStyle(T3M.muted)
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
                            Image(systemName: t.icon).font(.system(size: 15, weight: .medium)).frame(width: 24)
                            Text(t.title).font(.system(size: 16))
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.chevron)
                        }
                        .foregroundStyle(T3M.fg)
                        .padding(.horizontal, 16).frame(height: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(MobileRowPressStyle())
                    .overlay(alignment: .top) {
                        if i > 0 { Rectangle().fill(T3M.borderSubtle).frame(height: 1).padding(.leading, 52) }
                    }
                }
            }
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            if let action = infoAction(bot) {
                MobileBotWideButton(title: action.title, icon: action.icon, tint: action.tint, busy: busy) { action.run() }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20).padding(.top, 28)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .presentationBackground(T3M.screen)
    }

    private func infoAction(_ bot: Bot) -> (title: String, icon: String, tint: Color, run: () -> Void)? {
        switch bot.status {
        case .paused where !store.botsStopped:
            return ("Resume", "play.fill", T3M.primary, { act("Could not resume the bot") { await store.resumeBot(bot.id) } })
        case .idle, .working, .waitingApproval:
            return ("Pause", "pause.fill", T3M.fg.opacity(0.16), { act("Could not pause the bot") { await store.pauseBot(bot.id) } })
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
            Text("This bot has no conversation yet.").font(.system(size: 14)).foregroundStyle(T3M.muted)
                .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let voice = VoiceController.active ?? spareVoice {
            // The usual thread view: messages, composer and approval cards (MobileApprovalCard).
            MobileShellView(store: store, voice: voice, embeddedThreadId: bot.homeThreadId, embedded: true)
                .environment(\.mobileBotChrome, MobileBotChrome(name: bot.name, avatar: bot.avatar))
                .id(bot.homeThreadId)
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
            .background(T3M.screen.ignoresSafeArea())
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
                Text("This bot no longer exists").font(.system(size: 18, weight: .bold)).foregroundStyle(T3M.fg)
                Text("It was deleted, or this device is connected to another environment.")
                    .font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
            } else {
                ProgressView()
                Text("Loading bot…").font(.system(size: 14)).foregroundStyle(T3M.muted)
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
                if let icon { Image(systemName: icon).font(.system(size: 11, weight: .bold)) }
                Text(title).font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(prominent ? T3M.onPrimary : T3M.fg)
            .padding(.horizontal, 13)
            .frame(minHeight: 34)
            .background(Capsule().fill(prominent ? T3M.primary : T3M.fg.opacity(0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityLabel(title)
    }
}
