import FondationKit
import SwiftUI

// [bots] Design v4 settings sheet of a bot on iPhone, opened from the thread header (gear or face).
// Two lines and a More: the face and the name (renamed in place), the engine under it, "Can use"
// (allowed apps and folders), "Checks in" (proactive), then "More" with everything else: Pause or
// Resume, Engine, Approvals, Workspace, Channels, Limits, Team (and the team room), Persona, Memory,
// Scheduled tasks, Screen, Journal, Stop all, Delete. Every setting of the old profile page is here.

/// Pages pushed inside the sheet.
enum MobileBotSheetDest: Hashable {
    case access, proactive, more, engine, approvals, workspace, channels, limits, team, persona, memory, schedules, screen, journal

    var title: String {
        switch self {
        case .access: "Can use"
        case .proactive: "Checks in"
        case .more: "More"
        case .engine: "Engine"
        case .approvals: "Approvals"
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
}

struct MobileBotSheet: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    let close: () -> Void
    /// The bot was deleted from More: the sheet closes and so does the bot's page.
    var onDeleted: () -> Void = {}
    @State private var path: [MobileBotSheetDest] = []
    @State private var proactive = BotProactiveStore.shared
    @State private var notices = MobileBotNotices.shared
    @State private var name = ""
    @State private var busy = false
    @FocusState private var naming: Bool

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let bot { root(bot) } else {
                    Text("This bot no longer exists").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(T3M.screen.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: MobileBotSheetDest.self) { d in destination(d) }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(T3M.screen)
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
        .task(id: botId) {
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
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(T3M.fg)
                            .focused($naming)
                            .submitLabel(.done)
                            .onSubmit { naming = false }
                            .accessibilityLabel("Name")
                            .accessibilityHint("Edit to rename the bot")
                        Text(engineLabel(bot)).font(.system(size: 12.5)).foregroundStyle(T3M.muted).lineLimit(1)
                    }
                }
                .padding(.horizontal, 4)
                if let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
                    MobileBotIssueCard(issue: issue, busy: busy) {
                        if store.botsStopped { run("Could not resume the bots") { await store.resumeAllBots(); return nil } }
                        else { run("Could not start the bot again") { await store.resumeBot(bot.id) } }
                    }
                }
                MobileBotSheetGroup {
                    MobileBotSheetRow(label: "Can use", value: Self.appsSummary(bot)) { path.append(.access) }
                    MobileBotSheetRow(label: "Checks in", value: checkSummary(bot), separated: true) { path.append(.proactive) }
                }
                MobileBotSheetGroup {
                    MobileBotSheetRow(label: "More", value: "Pause, engine, approvals") { path.append(.more) }
                }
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
                case .more: MobileBotMorePage(store: store, bot: bot, open: { path.append($0) }, deleted: { close(); onDeleted() })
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
        .background(T3M.screen.ignoresSafeArea())
        .environment(\.mobileBotQuietFooters, true)
        .navigationTitle(d.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
    }
}

// MARK: - More

/// Everything that is not on the sheet's first page, in plain rows. No colored icons.
struct MobileBotMorePage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    let open: (MobileBotSheetDest) -> Void
    let deleted: () -> Void
    @State private var notices = MobileBotNotices.shared
    @State private var busy = false
    @State private var confirmDelete = false

    var body: some View {
        List {
            Section {
                control
            }
            Section {
                row(.engine, value: MobileBotSheet.engineLabel(bot, store: store))
                row(.approvals, value: nil, subtitle: MobileBotSettingsTab.modeSentence(bot.mode))
                row(.workspace, value: bot.workspace.kind == "vm" ? "Virtual Mac" : "This Mac")
                row(.channels, value: nil)
                row(.limits, value: nil)
                row(.team, value: nil)
            }
            Section {
                row(.persona, value: nil)
                row(.memory, value: nil)
                row(.schedules, value: nil)
            }
            Section {
                row(.screen, value: nil)
                row(.journal, value: nil)
            }
            Section {
                if store.botsStopped {
                    plainButton("Resume all bots") { run("Could not resume the bots") { await store.resumeAllBots(); return nil } }
                } else {
                    plainButton("Stop all bots") { run("Could not stop the bots") { await store.stopAllBots() ? nil : "The Mac did not confirm. Try again." } }
                }
            } footer: {
                Text(store.botsStopped ? "None of your bots acts until you resume them." : "Stops every bot at once, mid-turn.")
            }
            Section {
                Button(role: .destructive) { confirmDelete = true } label: {
                    Text("Delete bot").font(.system(size: 17)).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .listRowBackground(T3M.groupedCard)
            } footer: {
                Text("Its queue is dropped and its conversation is archived, not deleted.")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 44)
        .confirmationDialog("Delete \(bot.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete bot", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The bot stops at once. Its queue is dropped and its conversation is archived.")
        }
    }

    /// Pause, Resume or Try again.
    @ViewBuilder
    private var control: some View {
        switch bot.status {
        case .paused, .stopped:
            plainButton("Resume", disabled: store.botsStopped) { run("Could not resume the bot") { await store.resumeBot(bot.id) } }
        case .blocked:
            plainButton("Try again", disabled: store.botsStopped) { run("Could not start the bot again") { await store.resumeBot(bot.id) } }
        default:
            plainButton("Pause") { run("Could not pause the bot") { await store.pauseBot(bot.id) } }
        }
    }

    private func row(_ d: MobileBotSheetDest, value: String?, subtitle: String? = nil) -> some View {
        Button { open(d) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(d.title).font(.system(size: 17)).foregroundStyle(T3M.fg).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(2) }
                }
                Spacer(minLength: 8)
                if let value { Text(value).font(.system(size: 15)).foregroundStyle(T3M.muted).lineLimit(1) }
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.chevron)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(T3M.groupedCard)
        .accessibilityLabel([d.title, subtitle, value].compactMap { $0 }.joined(separator: ", "))
    }

    private func plainButton(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 17)).foregroundStyle(T3M.fg)
                Spacer()
                if busy { ProgressView() }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy || disabled)
        .opacity(disabled ? 0.45 : 1)
        .listRowBackground(T3M.groupedCard)
    }

    private func run(_ failure: String, _ action: @escaping () async -> String?) {
        busy = true
        Task {
            if let msg = await action() { notices.error(failure, msg) }
            busy = false
        }
    }

    private func delete() {
        Task {
            if let msg = await store.deleteBot(bot.id) {
                notices.error("Could not delete the bot", msg)
            } else {
                MobileBotSettingsWriter.forget(bot.id)
                notices.success("Bot deleted")
                deleted()
            }
        }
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

/// Rounded group of the sheet's first page.
struct MobileBotSheetGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// "Can use      Mail, TextEdit, Notes ›".
struct MobileBotSheetRow: View {
    let label: String
    let value: String
    var separated = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(label).font(.system(size: 15)).foregroundStyle(T3M.fg)
                Spacer(minLength: 8)
                Text(value).font(.system(size: 14)).foregroundStyle(T3M.muted).lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.chevron)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .overlay(alignment: .top) {
            if separated { Rectangle().fill(T3M.borderSubtle).frame(height: 0.5).padding(.leading, 14) }
        }
        .accessibilityLabel("\(label), \(value)")
    }
}
