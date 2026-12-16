import FondationKit
import SwiftUI

// [bots] Page of a bot on iPhone and iPad (docs/bots/SPEC.md 8.2), same four tabs as the Mac
// (BotPage.swift): Conversation (the bot's home thread in the usual thread view), Screen, Journal,
// Settings. On iPad it opens in the main column from the sidebar's Bots section.

/// The four tabs of a bot's page.
enum MobileBotTab: String, CaseIterable, Hashable {
    case conversation, screen, journal, settings

    var title: String {
        switch self {
        case .conversation: "Conversation"
        case .screen: "Screen"
        case .journal: "Journal"
        case .settings: "Settings"
        }
    }

    /// Launch setting for proofs: `FONDATION_BOT_TAB=conversation|screen|journal|settings`.
    static func launchOverride() -> MobileBotTab? {
        let raw = UserDefaults.standard.string(forKey: "FONDATION_BOT_TAB") ?? ProcessInfo.processInfo.environment["FONDATION_BOT_TAB"]
        return raw.flatMap(MobileBotTab.init(rawValue:))
    }
}

struct MobileBotPage: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @State private var tab: MobileBotTab
    @State private var listChecked = false
    @State private var busy = false
    @State private var notices = MobileBotNotices.shared
    @State private var selection = MobileBotsSelection.shared
    /// The app's read-aloud controller, for the thread view of the Conversation tab.
    /// Only when the app has no voice controller yet; the app's own one (`VoiceController.active`)
    /// is used otherwise, so opening the page never creates a second one.
    @State private var spareVoice: VoiceController?

    init(store: FondationStoreViewModel, botId: String, initialTab: MobileBotTab = .conversation) {
        self.store = store
        self.botId = botId
        _tab = State(initialValue: MobileBotTab.launchOverride() ?? initialTab)
    }

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        VStack(spacing: 0) {
            if let bot {
                header(bot)
                content(bot)
                    .id(bot.id) // per-bot state (turn filter, drafts) never carries over to another bot
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                missing
            }
        }
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle(tab == .conversation ? "" : (bot?.name ?? "Bot"))
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
        .task(id: botId) {
            listChecked = false
            if bot == nil { await store.refreshBots() }
            listChecked = true
        }
        .onAppear { selection.activeBotId = botId }
        .onDisappear { if selection.activeBotId == botId { selection.activeBotId = nil } }
    }

    // MARK: Header

    private func header(_ bot: Bot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                MobileBotAvatar(avatar: bot.avatar, name: bot.name, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text(bot.name).font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg).lineLimit(1)
                    HStack(spacing: 6) {
                        MobileBotStatusDot(status: bot.status)
                        Text(bot.status.label).font(.system(size: 13, weight: .medium)).foregroundStyle(bot.status.color)
                        if bot.status != .blocked, let reason = bot.statusReason, !reason.isEmpty {
                            Text(reason).font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(1)
                        }
                        Text("·").foregroundStyle(T3M.tertiary)
                        Text(bot.mode.title).font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                }
                Spacer(minLength: 8)
                // The Screen tab has its own "Take control" and "Resume".
                if tab != .screen { pauseButton(bot) }
            }
            if bot.status == .blocked { blockedNotice(bot) }
            if store.botsStopped { stoppedNotice }
            Picker("Bot tabs", selection: $tab) {
                ForEach(MobileBotTab.allCases, id: \.self) { t in Text(t.title).tag(t) }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Bot tabs")
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3M.screen)
        .overlay(alignment: .bottom) { Rectangle().fill(T3M.border).frame(height: 1) }
    }

    @ViewBuilder
    private func pauseButton(_ bot: Bot) -> some View {
        switch bot.status {
        case .paused:
            MobileBotPillButton(title: "Resume", icon: "play.fill", disabled: busy || store.botsStopped) {
                act("Could not resume the bot") { await store.resumeBot(bot.id) }
            }
        case .idle, .working, .waitingApproval:
            MobileBotPillButton(title: "Pause", icon: "pause.fill", disabled: busy) {
                act("Could not pause the bot") { await store.pauseBot(bot.id) }
            }
            .accessibilityHint("Stops the bot after its current action, until you resume it")
        case .blocked:
            MobileBotPillButton(title: "Try again", icon: "arrow.clockwise", disabled: busy || store.botsStopped) {
                act("Could not start the bot again") { await store.resumeBot(bot.id) }
            }
            .accessibilityHint("Once the permission is granted on the Mac, lets the bot work again")
        default:
            EmptyView()
        }
    }

    private func blockedNotice(_ bot: Bot) -> some View {
        let reason = (bot.statusReason ?? "").isEmpty ? "The bot cannot use the Mac right now." : (bot.statusReason ?? "")
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FondationPalette.diffRed)
            Text(MobileBotsData.permissionMessage(forReason: reason) ?? reason)
                .font(.system(size: 13)).foregroundStyle(T3M.fg)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(FondationPalette.diffRed.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FondationPalette.diffRed.opacity(0.3), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private var stoppedNotice: some View {
        HStack(spacing: 10) {
            Image(systemName: "stop.circle.fill").foregroundStyle(FondationPalette.diffRed)
            Text("All bots are stopped.").font(.system(size: 13)).foregroundStyle(T3M.fg)
            Spacer(minLength: 8)
            MobileBotPillButton(title: "Resume all", icon: "play.fill", disabled: busy) {
                busy = true
                Task { await store.resumeAllBots(); busy = false }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(T3M.fg.opacity(0.05)))
    }

    // MARK: Tabs

    @ViewBuilder
    private func content(_ bot: Bot) -> some View {
        switch tab {
        case .conversation:
            if bot.homeThreadId.isEmpty {
                Text("This bot has no conversation yet.").font(.system(size: 14)).foregroundStyle(T3M.muted).padding(24)
            } else {
                // The usual thread view: messages, composer and approval cards (MobileApprovalCard).
                if let voice = VoiceController.active ?? spareVoice {
                    MobileShellView(store: store, voice: voice, embeddedThreadId: bot.homeThreadId, embedded: true)
                        .id(bot.homeThreadId)
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                        .onAppear { spareVoice = VoiceController() }
                }
            }
        case .screen:
            MobileBotScreenTab(store: store, bot: bot)
        case .journal:
            MobileBotJournalTab(store: store, bot: bot)
        case .settings:
            MobileBotSettingsTab(store: store, bot: bot)
        }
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
