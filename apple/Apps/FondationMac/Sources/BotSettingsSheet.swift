import AppKit
import FondationKit
import SwiftUI

// [bots] Design v4 settings of a bot on the Mac: a sheet over its thread, opened from the header's
// gear or the bot's face. The first page holds the face and the name (renamed in place), the engine
// under it, "Can use" (allowed apps and folders), "Checks in" (proactive) and "More". More holds
// everything else: Pause or Resume, Engine, Approvals, Workspace, Channels, Limits, Team (and the
// team room), Persona, Memory, Scheduled tasks, Today, Screen, Journal, Stop all bots and Delete
// bot. Every setting of the former profile page is here. Monochrome: no colored icons.

/// Pages pushed inside the sheet.
enum BotSheetDest: Hashable {
    case access, proactive, more, engine, approvals, workspace, channels, limits, team, persona, memory, schedules
    case today, screen, journal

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
        case .today: "Today"
        case .screen: "Screen"
        case .journal: "Journal"
        }
    }

    /// The page a launch tab opens on (`FONDATION_BOT_TAB`); nil for the first page.
    init?(tab: BotTab) {
        switch tab {
        case .today: self = .today
        case .screen: self = .screen
        case .journal: self = .journal
        case .conversation, .settings: return nil
        }
    }

    /// Launch setting for proofs: `FONDATION_BOT_PAGE=more|access|approvals|...`.
    static func launch(_ raw: String) -> [BotSheetDest]? {
        let all: [String: BotSheetDest] = [
            "access": .access, "proactive": .proactive, "more": .more, "engine": .engine, "approvals": .approvals,
            "workspace": .workspace, "channels": .channels, "limits": .limits, "team": .team, "persona": .persona,
            "memory": .memory, "schedules": .schedules, "today": .today, "screen": .screen, "journal": .journal,
        ]
        guard let d = all[raw] else { return nil }
        return d == .more || d == .access || d == .proactive ? [d] : [.more, d]
    }
}

struct BotSettingsSheet: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    /// Page to open on (a launch tab), else the first page.
    let start: BotSheetDest?
    let close: () -> Void
    /// The bot was deleted from More: the sheet closes and so does the bot's page.
    var onDeleted: () -> Void = {}
    @State private var path: [BotSheetDest] = []
    @State private var proactive = BotProactiveStore.shared
    @State private var name = ""
    @State private var busy = false
    @FocusState private var naming: Bool
    @Environment(\.colorScheme) private var scheme

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(T3.fg(scheme).opacity(0.08)).frame(height: 0.5)
            Group {
                if let bot {
                    if let top = path.last {
                        page(top, bot: bot).id(top).transition(.opacity)
                    } else {
                        root(bot).transition(.opacity)
                    }
                } else {
                    Text("This bot no longer exists").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3.textMuted(scheme))
                        .frame(maxWidth: .infinity, minHeight: 160)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: path.isEmpty ? nil : .infinity, alignment: .top)
        }
        .frame(width: 560, height: path.isEmpty ? nil : 640)
        .fixedSize(horizontal: false, vertical: path.isEmpty)
        .background(T3.canvas(scheme))
        .environment(\.botQuietFooters, true)
        .background {
            // Escape goes one page back, then closes.
            Button("") { back() }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
        }
        .onAppear {
            if let start { path = start == .today || start == .screen || start == .journal ? [.more, start] : [start] }
            if let raw = ProcessInfo.processInfo.environment["FONDATION_BOT_PAGE"], !Self.launchPageApplied,
               let p = BotSheetDest.launch(raw) {
                Self.launchPageApplied = true
                path = p
            }
        }
        .task(id: botId) {
            name = bot?.name ?? ""
            if store.providers.isEmpty { await store.refreshProviders() }
            await proactive.refresh(botId, store: store)
        }
        .onChange(of: bot?.name) { _, new in if !naming, let new { name = new } }
        .onChange(of: naming) { was, now in if was && !now { saveName() } }
        .onChange(of: bot == nil) { _, gone in if gone { close() } }
    }

    @MainActor private static var launchPageApplied = false

    private func back() {
        if path.isEmpty { close() } else { withAnimation(.snappy(duration: 0.2)) { _ = path.removeLast() } }
    }

    private func push(_ d: BotSheetDest) {
        withAnimation(.snappy(duration: 0.2)) { path.append(d) }
    }

    // MARK: Header

    private var header: some View {
        ZStack {
            Text(path.last?.title ?? "Settings")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(T3.fg(scheme))
                .accessibilityAddTraits(.isHeader)
            HStack {
                if !path.isEmpty {
                    Button { back() } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                            Text(path.count >= 2 ? path[path.count - 2].title : "Settings").font(.system(size: 13))
                        }
                        .foregroundStyle(T3.fg(scheme))
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Back (Esc)")
                    .accessibilityLabel("Back")
                }
                Spacer()
                Button("Done") { close() }
                    .buttonStyle(BotCapsuleButtonStyle(prominent: true))
                    .accessibilityIdentifier("fd.bot.settings.done")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    // MARK: First page

    private func root(_ bot: Bot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                BotAvatar(bot: bot, size: 52)
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Name", text: $name)
                        .textFieldStyle(.plain)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(T3.fg(scheme))
                        .focused($naming)
                        .onSubmit { naming = false }
                        .accessibilityLabel("Name")
                        .help("Click to rename")
                    Text(Self.engineLabel(bot, store: store)).font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                }
            }
            .padding(.horizontal, 2)
            if let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
                BotIssueCard(issue: issue, busy: busy, primary: store.botsStopped ? {
                    Task { busy = true; await store.resumeAllBots(); busy = false }
                } : nil)
            }
            BotRowGroup {
                BotSheetRow(title: "Can use", value: Self.appsSummary(bot)) { push(.access) }
                BotSheetRow(title: "Checks in", value: checkSummary(bot)) { push(.proactive) }
            }
            BotRowGroup {
                BotSheetRow(title: "More", value: "Pause, engine, approvals") { push(.more) }
                    .accessibilityIdentifier("fd.bot.settings.more")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 22)
    }

    /// "Mail, TextEdit, Notes", "2 folders", "Mail · 1 folder", or "Nothing yet".
    static func appsSummary(_ bot: Bot) -> String {
        let apps = bot.policy.allowedApps.map { MacBotApps.name($0) }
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
        Task { _ = await BotSettingsWriter.shared(for: id).apply(.name(v), to: id, store: store) }
    }

    // MARK: Pages

    @ViewBuilder
    private func page(_ d: BotSheetDest, bot: Bot) -> some View {
        switch d {
        case .access: BotAccessPage(store: store, bot: bot)
        case .proactive: BotFormPage { BotProactiveSettingsSection(store: store, bot: bot) }
        case .more: BotMorePage(store: store, bot: bot, open: push, deleted: { close(); onDeleted() })
        case .engine: BotSettingsTab(store: store, bot: bot, onDeleted: {}, parts: [.engine])
        case .approvals: BotSettingsTab(store: store, bot: bot, onDeleted: {}, parts: [.modeChoices, .approvals])
        case .workspace: BotSettingsTab(store: store, bot: bot, onDeleted: {}, parts: [.workspace])
        case .channels: BotFormPage { BotChannelsSettings(store: store, botId: bot.id) }
        case .limits: BotSettingsTab(store: store, bot: bot, onDeleted: {}, parts: [.limits])
        case .team: BotTeamPage(store: store, bot: bot, closeSettings: close)
        case .persona: BotEditPage(store: store, bot: bot)
        case .memory: BotSettingsTab(store: store, bot: bot, onDeleted: {}, parts: [.memory])
        case .schedules: BotSettingsTab(store: store, bot: bot, onDeleted: {}, parts: [.schedules])
        case .today: BotTodayTab(store: store, bot: bot, openConversation: close, openSettings: { path = [.proactive] })
        case .screen: BotScreenTab(store: store, bot: bot)
        case .journal: BotJournalTab(store: store, bot: bot)
        }
    }
}

// MARK: - More

/// Everything that is not on the sheet's first page, in plain rows. No colored icons.
struct BotMorePage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    let open: (BotSheetDest) -> Void
    let deleted: () -> Void
    @State private var busy = false
    @State private var confirmDelete = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                BotRowGroup { control }
                BotRowGroup {
                    BotSheetRow(title: "Engine", value: BotSettingsSheet.engineLabel(bot, store: store)) { open(.engine) }
                    BotSheetRow(title: "Approvals", subtitle: BotMode.sentence(bot.mode), value: nil) { open(.approvals) }
                    BotSheetRow(title: "Workspace", value: bot.workspace.kind == "vm" ? "Virtual Mac" : "This Mac") { open(.workspace) }
                    BotSheetRow(title: "Channels", value: nil) { open(.channels) }
                    BotSheetRow(title: "Limits", value: nil) { open(.limits) }
                    BotSheetRow(title: "Team", value: nil) { open(.team) }
                }
                BotRowGroup {
                    BotSheetRow(title: "Persona", value: nil) { open(.persona) }
                    BotSheetRow(title: "Memory", value: nil) { open(.memory) }
                    BotSheetRow(title: "Scheduled tasks", value: nil) { open(.schedules) }
                }
                BotRowGroup {
                    BotSheetRow(title: "Today", value: nil) { open(.today) }
                    BotSheetRow(title: "Screen", value: nil) { open(.screen) }
                    BotSheetRow(title: "Journal", value: nil) { open(.journal) }
                }
                VStack(alignment: .leading, spacing: 6) {
                    BotRowGroup {
                        if store.botsStopped {
                            BotSheetAction(title: "Resume all bots", busy: busy) {
                                run("Could not resume the bots") { await store.resumeAllBots(); return nil }
                            }
                        } else {
                            BotSheetAction(title: "Stop all bots", busy: busy) {
                                run("Could not stop the bots") { await store.stopAllBots() ? nil : "The Mac did not confirm. Try again." }
                            }
                        }
                    }
                    footer(store.botsStopped ? "None of your bots acts until you resume them." : "Stops every bot at once, mid-turn.")
                }
                VStack(alignment: .leading, spacing: 6) {
                    BotRowGroup {
                        BotSheetAction(title: "Delete bot", destructive: true) { confirmDelete = true }
                    }
                    footer("Its queue is dropped and its conversation is archived, not deleted.")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
        }
        .confirmationDialog("Delete \(bot.name)?", isPresented: $confirmDelete) {
            Button("Delete bot", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The bot stops at once. Its queue is dropped and its conversation is archived.")
        }
    }

    private func footer(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme)).padding(.horizontal, 12)
    }

    /// Pause, Resume or Try again.
    @ViewBuilder
    private var control: some View {
        switch bot.status {
        case .paused, .stopped:
            BotSheetAction(title: "Resume", busy: busy, disabled: store.botsStopped) {
                run("Could not resume the bot") { await store.resumeBot(bot.id) }
            }
            .help(store.botsStopped ? "All bots are stopped: resume them first" : "Let the bot work again")
        case .blocked:
            BotSheetAction(title: "Try again", busy: busy, disabled: store.botsStopped) {
                run("Could not start the bot again") { await store.resumeBot(bot.id) }
            }
        default:
            BotSheetAction(title: "Pause", busy: busy) {
                run("Could not pause the bot") { await store.pauseBot(bot.id) }
            }
            .help("Stop the bot after its current action, until you resume it")
        }
    }

    private func run(_ failure: String, _ action: @escaping () async -> String?) {
        busy = true
        Task {
            if let msg = await action() { BotSettingsTab.toastError(failure, msg) }
            busy = false
        }
    }

    private func delete() {
        Task {
            if let msg = await store.deleteBot(bot.id) {
                BotSettingsTab.toastError("Could not delete the bot", msg)
            } else {
                BotSettingsWriter.forget(bot.id)
                deleted()
            }
        }
    }
}

/// Team: which bots this one may message, and the team room (kept out of the sidebar).
struct BotTeamPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    let closeSettings: () -> Void
    @State private var roomState = BotRoomState.shared
    @State private var showRoom = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        BotFormPage {
            BotTeamSettingsSection(store: store, bot: bot)
            VStack(alignment: .leading, spacing: 6) {
                Text("Team room").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .accessibilityAddTraits(.isHeader)
                BotRowGroup {
                    BotSheetRow(title: "Team room settings", value: roomState.room?.enabled == true ? "On" : "Off") { showRoom = true }
                    if let room = roomState.room, room.enabled, let tid = room.threadId {
                        BotSheetRow(title: "Open team room", value: nil) {
                            closeSettings()
                            Task { await store.loadThread(tid) }
                        }
                    }
                }
                Text("Bots post their reports in the team room. It is read-only for you.")
                    .font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme)).padding(.horizontal, 12)
            }
            .padding(.top, 18)
        }
        .task(id: store.baseURL) { await BotRoomState.shared.refresh(store) }
        .sheet(isPresented: $showRoom) {
            BotsRoomSheet(store: store) { showRoom = false }
        }
    }
}

// MARK: - Small parts

/// A row of the sheet: title (and a gray line under it), a gray value and a chevron.
struct BotSheetRow: View {
    let title: String
    var subtitle: String? = nil
    let value: String?
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13.5)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                    if let subtitle {
                        Text(subtitle).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme)).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if let value {
                    Text(value).font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                }
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, subtitle == nil ? 0 : 7)
            .frame(minHeight: 40)
            .background(T3.fg(scheme).opacity(hover ? 0.045 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel([title, subtitle, value].compactMap { $0 }.joined(separator: ", "))
    }
}

/// A plain action row of the sheet ("Pause", "Stop all bots", "Delete bot").
struct BotSheetAction: View {
    let title: String
    var destructive = false
    var busy = false
    var disabled = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 13.5)).foregroundStyle(destructive ? Color.red : T3.fg(scheme))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .background(T3.fg(scheme).opacity(hover && !disabled ? 0.045 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy || disabled)
        .opacity(disabled ? 0.45 : 1)
        .onHover { hover = $0 }
        .accessibilityLabel(title)
    }
}

/// Capsule buttons of the bot screens: the primary one is a label-colored capsule, the other a
/// quiet gray one. Monochrome.
struct BotCapsuleButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        Capsule_(configuration: configuration, prominent: prominent)
    }

    private struct Capsule_: View {
        let configuration: Configuration
        let prominent: Bool
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            let dark = scheme == .dark
            configuration.label
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(prominent ? (dark ? Color.black : Color.white) : T3.fg(scheme))
                .padding(.horizontal, 14)
                .frame(minHeight: 26)
                .background(Capsule().fill(prominent ? (dark ? Color.white : Color.black) : T3.fg(scheme).opacity(dark ? 0.1 : 0.07)))
                .overlay(Capsule().fill(Color.gray.opacity(hover ? 0.12 : 0)))
                .opacity(configuration.isPressed ? 0.7 : enabled ? 1 : 0.5)
                .contentShape(Capsule())
                .onHover { hover = $0 }
        }
    }
}

extension BotMode {
    /// Design v4: each mode as what the bot does.
    static func sentence(_ mode: BotMode) -> String {
        switch mode {
        case .supervised: "Ask me before every action"
        case .auto: "Act inside allowed apps, ask for the rest"
        case .fullAccess: "Act on its own"
        case .unknown: mode.title
        }
    }
}
