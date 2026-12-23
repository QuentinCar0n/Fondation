import FondationKit
import SwiftUI

// [bots] Design v4 settings sheet of a bot on iPhone, opened from the thread header (gear or face).
// The face and the name (renamed in place), the engine under it, then titled sections with a value
// on every row (MobileBotSettingsSections.swift, design review BOT-2): What it can do, When it speaks
// first, Who it is, Where it lives, then Stop all bots and Delete bot. No "More" drawer. Pause and
// Resume sit in the page header (MobileBotPauseButton). Every setting of the old profile page is here.

/// Pages pushed inside the sheet.
enum MobileBotSheetDest: Hashable {
    case access, proactive, engine, approvals, workspace, channels, limits, team, persona, memory, schedules, screen, journal

    var title: String {
        switch self {
        case .access: "Can use"
        case .proactive: "Checks in"
        case .engine: "Engine"
        case .approvals: "Permissions"
        case .workspace: "Workspace"
        case .channels: "Channels"
        case .limits: "Limits"
        case .team: "Team"
        case .persona: "Persona"
        case .memory: "Memory"
        case .schedules: "Scheduled tasks"
        case .screen: "Screen"
        case .journal: "Journal"
        }
    }

    /// Launch setting for proofs, as on the Mac: `FONDATION_BOT_PAGE=channels|engine|proactive|...`
    /// opens the settings sheet on that page.
    static func launch() -> MobileBotSheetDest? {
        guard let raw = UserDefaults.standard.string(forKey: "FONDATION_BOT_PAGE")
            ?? ProcessInfo.processInfo.environment["FONDATION_BOT_PAGE"] else { return nil }
        let all: [String: MobileBotSheetDest] = [
            "access": .access, "proactive": .proactive, "engine": .engine, "approvals": .approvals,
            "workspace": .workspace, "channels": .channels, "limits": .limits, "team": .team, "persona": .persona,
            "memory": .memory, "schedules": .schedules,
        ]
        return all[raw]
    }
}

struct MobileBotSheet: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    let close: () -> Void
    /// The bot was deleted from its settings: the sheet closes and so does the bot's page.
    var onDeleted: () -> Void = {}
    @State private var path: [MobileBotSheetDest] = []
    @State private var proactive = BotProactiveStore.shared
    @State private var notices = MobileBotNotices.shared
    @State private var name = ""
    @State private var busy = false
    @FocusState private var naming: Bool
    /// The launch page (`FONDATION_BOT_PAGE`) opens once per launch.
    @MainActor static var launchPageApplied = false

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let bot { root(bot) } else {
                    Text("This bot no longer exists").font(.scaled(17, weight: .semibold)).foregroundStyle(MStyle.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .mobileBotSettingsSurface()
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: MobileBotSheetDest.self) { d in destination(d) }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(MobileBotSurface.page)
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
        .task(id: botId) {
            if path.isEmpty, !Self.launchPageApplied, let d = MobileBotSheetDest.launch() {
                Self.launchPageApplied = true
                path = [d]
            }
            name = bot?.name ?? ""
            if store.providers.isEmpty { await store.refreshProviders() }
            await proactive.refresh(botId, store: store)
        }
        .onChange(of: bot?.name) { _, new in if !naming, let new { name = new } }
        .onChange(of: naming) { was, now in if was && !now { saveName() } }
        .onChange(of: bot == nil) { _, gone in if gone { close() } }
    }

    // MARK: Root

    private func root(_ bot: Bot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    BotAvatar(bot: bot, size: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("Name", text: $name)
                            .font(.scaled(19, weight: .bold))
                            .foregroundStyle(MStyle.fg)
                            .focused($naming)
                            .submitLabel(.done)
                            .onSubmit { naming = false }
                            .accessibilityLabel("Name")
                            .accessibilityHint("Edit to rename the bot")
                        Text(engineLabel(bot)).font(.scaled(12.5)).foregroundStyle(MStyle.muted).lineLimit(1)
                    }
                }
                .padding(.horizontal, 4)
                if let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
                    MobileBotIssueCard(issue: issue, busy: busy) {
                        if store.botsStopped { run("Could not resume the bots") { await store.resumeAllBots(); return nil } }
                        else { run("Could not start the bot again") { await store.resumeBot(bot.id) } }
                    }
                }
                MobileBotSettingsSections(store: store, bot: bot, checksIn: checkSummary(bot), open: { path.append($0) },
                                          deleted: { close(); onDeleted() })
            }
            .padding(.horizontal, 16)
            .padding(.top, 22)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    /// "Mail, TextEdit, Notes", "2 folders", "Mail · 1 folder", or "Nothing yet".
    static func appsSummary(_ bot: Bot) -> String {
        let apps = bot.policy.allowedApps.map { BotAppName.displayName($0) }
        let folders = bot.policy.allowedFolders.count
        var parts: [String] = []
        if !apps.isEmpty { parts.append(apps.prefix(3).joined(separator: ", ") + (apps.count > 3 ? " +\(apps.count - 3)" : "")) }
        if folders > 0 { parts.append(folders == 1 ? "1 folder" : "\(folders) folders") }
        return parts.isEmpty ? "Nothing yet" : parts.joined(separator: " · ")
    }

    /// "Every 30 min" or "Off".
    private func checkSummary(_ bot: Bot) -> String {
        guard let p = proactive.feed(bot.id)?.proactive, p.enabled else { return "Off" }
        let s = BotProactiveText.interval(p.heartbeatMinutes)
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    /// "Claude · Opus", "Anthropic · claude-sonnet", "No engine".
    private func engineLabel(_ bot: Bot) -> String {
        Self.engineLabel(bot, store: store)
    }

    static func engineLabel(_ bot: Bot, store: FondationStoreViewModel) -> String {
        let model = bot.engine.model ?? ""
        if bot.engine.isNative {
            let v = bot.engine.vendor ?? "Native"
            let vendor = v.prefix(1).uppercased() + v.dropFirst()
            return model.isEmpty ? vendor : "\(vendor) · \(model)"
        }
        let id = bot.engine.providerInstanceId ?? ""
        let provider = store.providers.first { $0.instanceId == id }
        let label = provider?.label ?? (id.isEmpty ? "No engine" : id.prefix(1).uppercased() + id.dropFirst())
        let modelLabel = provider?.models.first { $0.id == model }?.label ?? model
        return modelLabel.isEmpty ? label : "\(label) · \(modelLabel)"
    }

    private func saveName() {
        guard let bot else { return }
        let v = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { name = bot.name; return }
        guard v != bot.name else { return }
        let id = bot.id
        Task { _ = await MobileBotSettingsWriter.shared(for: id).apply(.name(v), to: id, store: store) }
    }

    private func run(_ failure: String, _ action: @escaping () async -> String?) {
        busy = true
        Task {
            if let msg = await action() { notices.error(failure, msg) }
            busy = false
        }
    }

    // MARK: Pages

    @ViewBuilder
    private func destination(_ d: MobileBotSheetDest) -> some View {
        Group {
            if let bot {
                switch d {
                case .access: MobileBotAccessPage(store: store, bot: bot)
                case .proactive: MobileBotSettingsTab(store: store, bot: bot, parts: [.proactive])
                case .engine: MobileBotSettingsTab(store: store, bot: bot, parts: [.engine])
                case .approvals: MobileBotSettingsTab(store: store, bot: bot, parts: [.mode, .approvals])
                case .workspace: MobileBotSettingsTab(store: store, bot: bot, parts: [.workspace])
                case .channels: MobileBotChannels(store: store, botId: bot.id)
                case .limits: MobileBotSettingsTab(store: store, bot: bot, parts: [.limits])
                case .team: MobileBotTeamPage(store: store, bot: bot)
                case .persona: MobileBotEditPage(store: store, bot: bot)
                case .memory: MobileBotSettingsTab(store: store, bot: bot, parts: [.memory, .userFile])
                case .schedules: MobileBotSettingsTab(store: store, bot: bot, parts: [.schedules])
                case .screen: MobileBotScreenTab(store: store, bot: bot)
                case .journal: MobileBotJournalTab(store: store, bot: bot)
                }
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .mobileBotSettingsSurface()
        .environment(\.mobileBotQuietFooters, true)
        .navigationTitle(d.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
    }
}

/// Team: which bots this one may message, and the team room (kept out of the main screens).
struct MobileBotTeamPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot

    var body: some View {
        MSPage(spacing: 18) {
            MobileBotTeamSection(store: store, bot: bot)
            MSSection("Team room", footer: "Bots post their reports in the team room. It is read-only for you.") {
                MobileBotsRoomCard(store: store)
            }
        }
    }
}

// MARK: - Small parts

/// "[icon] Can use      Mail, TextEdit, Notes ›": an icon in the row's category colour (Wave 2).
struct MobileBotSheetRow: View {
    let label: String
    let value: String?
    var glyph: BotSettingsItem? = nil
    var separated = false
    let action: () -> Void
    @ScaledMetric(relativeTo: .body) private var glyphSide: CGFloat = 29

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let glyph { BotSettingsGlyph(glyph) }
                Text(label).font(.scaled(15)).foregroundStyle(MStyle.fg)
                Spacer(minLength: 8)
                if let value { Text(value).font(.scaled(14)).foregroundStyle(MStyle.muted).lineLimit(1) }
                Image(systemName: "chevron.right").font(.scaled(12, weight: .semibold)).foregroundStyle(MStyle.chevron)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: glyph == nil ? 46 : 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .overlay(alignment: .top) {
            // The hairline starts at the text, after the icon, as in the system's settings.
            if separated {
                Rectangle().fill(MStyle.borderSubtle).frame(height: 0.5)
                    .padding(.leading, glyph == nil ? 14 : 14 + glyphSide + 12)
            }
        }
        .accessibilityLabel([label, value].compactMap { $0 }.joined(separator: ", "))
    }
}
