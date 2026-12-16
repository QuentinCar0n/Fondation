import FondationKit
import SwiftUI

// [bots] Page of a bot on iPhone and iPad (docs/bots/SPEC.md 8.2): the bot's home thread fills the
// page under a floating bar; Screen, Journal and Settings (the Mac's other tabs, BotPage.swift) open
// as sheets. On iPad it opens in the main column from the sidebar's Bots section.

/// The four tabs of a bot's page.
enum MobileBotTab: String, CaseIterable, Hashable, Identifiable {
    case conversation, screen, journal, settings

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .conversation: "bubble.left"
        case .screen: "display"
        case .journal: "list.bullet.rectangle"
        case .settings: "gearshape"
        }
    }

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
    /// Screen, Journal or Settings, open as a sheet over the conversation.
    @State private var sheet: MobileBotTab?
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

    init(store: FondationStoreViewModel, botId: String, initialTab: MobileBotTab = .conversation) {
        self.store = store
        self.botId = botId
        self.initialTab = MobileBotTab.launchOverride() ?? initialTab
    }

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    // Minimal page: the conversation fills the screen under a floating glass bar (back, the bot's
    // avatar, a menu). Screen, Journal and Settings open as sheets from the menu or the avatar.
    var body: some View {
        Group {
            if let bot {
                conversation(bot)
                    .id(bot.id) // per-bot state (turn filter, drafts) never carries over to another bot
                    .safeAreaInset(edge: .top, spacing: 0) { topBar(bot) }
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
            if initialTab != .conversation && sheet == nil { sheet = initialTab }
        }
        .onAppear { selection.activeBotId = botId }
        .onDisappear { if selection.activeBotId == botId { selection.activeBotId = nil } }
    }

    // MARK: Floating bar

    private func topBar(_ bot: Bot) -> some View {
        VStack(spacing: 8) {
            ZStack {
                HStack {
                    // iPad shows the page from the sidebar: nothing to go back to.
                    if sizeClass == .compact {
                        Button { dismiss() } label: {
                            Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(T3M.fg).frame(width: 46, height: 46)
                                .modifier(FilesGlassCircle(enabled: true))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Back")
                    }
                    Spacer()
                    menu(bot)
                }
                Button { showInfo = true } label: {
                    MobileBotAvatar(avatar: bot.avatar, name: bot.name, size: 34)
                        .frame(width: 58, height: 58)
                        .modifier(FilesGlassCircle(enabled: true))
                        .overlay(alignment: .bottomTrailing) {
                            Circle().fill(bot.status.color).frame(width: 12, height: 12)
                                .overlay(Circle().stroke(T3M.screen, lineWidth: 2))
                                .offset(x: -3, y: -3)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(bot.name), \(bot.status.label)")
                .accessibilityHint("Shows the bot's status and controls")
            }
            if bot.status == .blocked || store.botsStopped {
                Button { showInfo = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: bot.status == .blocked ? "exclamationmark.triangle.fill" : "stop.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(store.botsStopped ? "All bots are stopped" : "Blocked: needs a permission on the Mac")
                            .font(.system(size: 13, weight: .medium)).lineLimit(1)
                    }
                    .foregroundStyle(FondationPalette.diffRed)
                    .padding(.horizontal, 12).frame(height: 30)
                    .mobileGlassCapsule()
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 6)
    }

    private func menu(_ bot: Bot) -> some View {
        Menu {
            controlButton(bot)
            Divider()
            ForEach([MobileBotTab.screen, .journal, .settings], id: \.self) { t in
                Button { sheet = t } label: { Label(t.title, systemImage: t.icon) }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold))
                .foregroundStyle(T3M.fg).frame(width: 46, height: 46)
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
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            sheet = t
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
        case .blocked where !store.botsStopped:
            return ("Try again", "arrow.clockwise", T3M.primary, { act("Could not start the bot again") { await store.resumeBot(bot.id) } })
        default:
            return nil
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
    private func tabSheet(_ tab: MobileBotTab) -> some View {
        NavigationStack {
            Group {
                if let bot {
                    switch tab {
                    case .screen: MobileBotScreenTab(store: store, bot: bot)
                    case .journal: MobileBotJournalTab(store: store, bot: bot)
                    case .settings, .conversation: MobileBotSettingsTab(store: store, bot: bot)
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
