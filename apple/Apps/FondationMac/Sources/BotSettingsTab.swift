import AppKit
import FondationKit
import SwiftUI

/// Settings tab of a bot: identity and persona, engine and model, mode, allowed apps and
/// folders, workspace (session or VM), limits, approvals, channels (Telegram, iMessage), team, `MEMORY.md`, the scheduled tasks aimed at it, and Delete.
/// Each change goes to `PATCH /api/bots/{id}` at once, one at a time (`BotSettingsWriter`);
/// memory goes to `PUT .../memory` on Save, guarded by the version it was read at.
///
/// The bot's profile (BotProfile.swift) shows a few parts per page (`parts`), without the
/// explanatory section footers (`botQuietFooters`).
struct BotSettingsTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    let onDeleted: () -> Void
    /// The parts shown, in their fixed order.
    var parts: Set<BotSettingsPart> = Set(BotSettingsPart.allCases)
    @Environment(\.colorScheme) private var scheme
    @Environment(\.botQuietFooters) private var quiet
    @State private var persona = ""
    @State private var memory = ""
    @State private var memorySaved: String?
    @State private var memoryEtag: String?
    @State private var memoryFailed = false
    @State private var memoryConflict = false
    @State private var schedules: [ScheduledTask]?
    @State private var newApp = ""
    @State private var newFolder = ""
    @State private var openApps: [(id: String, name: String)] = []
    @State private var confirmFullAccess = false
    @State private var engineRefusal: BotsAPIError?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if parts.contains(.identity) { identitySection }
                if parts.contains(.engine) || parts.contains(.mode) { engineSection }
                if parts.contains(.modeChoices) { modeChoicesSection }
                if parts.contains(.access) { accessSection }
                if parts.contains(.approvals) && !quiet { approvalsSection }
                if parts.contains(.workspace) { BotWorkspaceSection(store: store, bot: bot) }
                if parts.contains(.limits) { limitsSection }
                // Profile, Advanced page: Workspace, Limits, then Approvals.
                if parts.contains(.approvals) && quiet { approvalsSection }
                if parts.contains(.channels) { BotChannelsSettings(store: store, botId: bot.id) }
                if parts.contains(.team) { BotTeamSettingsSection(store: store, bot: bot) }
                if parts.contains(.proactive) { BotProactiveSettingsSection(store: store, bot: bot) }
                if parts.contains(.memory) { memorySection }
                if parts.contains(.schedules) { schedulesSection }
                if parts.contains(.delete) { deleteSection }
            }
            .padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: quiet ? 680 : 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: quiet ? .center : .leading)
        }
        .task(id: bot.id) {
            persona = bot.persona
            openApps = Self.runningApps()
            if parts.contains(.memory) { await loadMemory() }
            if parts.contains(.schedules) { schedules = await store.botSchedules(bot.id) }
        }
        .onChange(of: bot.persona) { old, new in if persona == old { persona = new } }
        // The bot writes MEMORY.md during its turns: shown again when a turn ends (idle, paused,
        // blocked or stopped), unless the user is editing it.
        .onChange(of: bot.status) { old, new in
            if old == .working, new != .working, memorySaved != nil, memory == memorySaved, !memoryConflict {
                Task { await loadMemory() }
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            openApps = Self.runningApps()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            openApps = Self.runningApps()
        }
        .alert(BotMode.fullAccessTitle(bot.name), isPresented: $confirmFullAccess) {
            Button("Cancel", role: .cancel) {}
            Button(BotMode.fullAccessButton, role: .destructive) { apply(.mode(.fullAccess)) }
        } message: {
            Text(BotMode.fullAccessMessage)
        }
    }

    // MARK: Identity

    private var identitySection: some View {
        SSection("Bot") {
            SRow("Name") {
                SCommitField(placeholder: "Name", value: bot.name, width: 260) { v in
                    let name = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty, name != bot.name { apply(.name(name)) }
                }
            }
            SRow("Avatar", "An emoji shown in the sidebar.") {
                SCommitField(placeholder: "Emoji", value: bot.avatar, width: 80) { v in
                    let avatar = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if avatar != bot.avatar { apply(.avatar(avatar)) }
                }
            }
            SStackRow("Persona", "Who the bot is and how it works. Sent at the start of every turn.") {
                STextArea(placeholder: "You are a careful assistant who…", text: $persona, height: 120, label: "Persona")
                HStack(spacing: 8) {
                    Spacer()
                    if persona != bot.persona {
                        SSmallButton("Revert") { persona = bot.persona }
                    }
                    SSmallButton("Save persona", prominent: persona != bot.persona) { apply(.persona(persona)) }
                        .disabled(persona == bot.persona)
                }
            }
        }
    }

    // MARK: Engine and mode

    private var engineSection: some View {
        SSection("Engine") {
            BotEngineSection(store: store, engine: Binding(get: { bot.engine }, set: { setEngine($0) }), botId: bot.id,
                             style: .settings, refusal: engineRefusal, costLimitUsd: bot.limits.maxCostUsdPerDay,
                             saveCostLimit: { d in await applyNow(.maxCostUsdPerDay(Double(d))) })
            if parts.contains(.mode) {
            SRow("Mode", bot.mode.settingsDetail) {
                SPicker(value: Binding(get: { bot.mode.wire }, set: { setMode($0) }), options: BotMode.allCases.map { ($0.wire, $0.title) }, width: 160, label: "Mode", details: BotMode.pickerDetails)
            }
            }
        }
    }

    /// Full access asks first: the bot then acts outside its lists without asking.
    private func setMode(_ wire: String) {
        let mode = BotMode(wire: wire)
        guard mode != bot.mode else { return }
        if mode == .fullAccess { confirmFullAccess = true } else { apply(.mode(mode)) }
    }

    /// Each engine pick is saved at once. A native refusal (wrong model, unpriced model, key
    /// name) is shown under its field instead of a toast.
    private func setEngine(_ engine: BotEngineDTO) {
        let change: BotSettingsChange
        if engine.isNative {
            guard let vendor = engine.vendor, let model = engine.model, let secretId = engine.secretId,
                  !vendor.isEmpty, !model.isEmpty, !secretId.isEmpty else { return }
            change = .nativeEngine(vendor: vendor, model: model, secretId: secretId)
        } else {
            guard let provider = engine.providerInstanceId, let model = engine.model, !provider.isEmpty, !model.isEmpty else { return }
            change = .engine(providerInstanceId: provider, model: model)
        }
        engineRefusal = nil
        Task {
            engineRefusal = await BotSettingsWriter.shared(for: bot.id).applyReporting(change, to: bot.id, store: store)
        }
    }

    // MARK: Apps, folders, approvals

    private var accessSection: some View {
        SSection("Access") {
            SStackRow("Allowed apps", "Apps the bot may act in. In Auto mode it acts there without asking.") {
                chips(bot.policy.allowedApps, display: Self.appName) { id in apply(.removeApp(id)) }
                HStack(spacing: 7) {
                    STextField(placeholder: "Bundle ID, like com.apple.Notes", text: $newApp, width: nil, height: 28) { addApp(newApp) }
                        .accessibilityLabel("Bundle ID to allow")
                    SSmallButton("Add", icon: "plus") { addApp(newApp) }
                        .disabled(newApp.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityLabel("Add app")
                    Menu {
                        let open = openApps.filter { !bot.policy.allowedApps.contains($0.id) }
                        if open.isEmpty { Text("No other app is open") }
                        ForEach(open, id: \.id) { app in
                            Button(app.name) { addApp(app.id) }
                        }
                    } label: {
                        SDropdownLabel(text: "Add an open app", width: 150)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Add an open app")
                }
            }
            SStackRow("Allowed folders", "Folders the bot may open files in. Paths starting with ~ are kept under your home folder.") {
                chips(bot.policy.allowedFolders, display: { $0 }) { path in apply(.removeFolder(path)) }
                HStack(spacing: 7) {
                    STextField(placeholder: "~/Documents/Invoices", text: $newFolder, width: nil, height: 28) { addFolder(newFolder) }
                        .accessibilityLabel("Folder to allow")
                    SSmallButton("Add", icon: "plus") { addFolder(newFolder) }
                        .disabled(newFolder.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityLabel("Add folder")
                    SSmallButton("Choose…", icon: "folder") { chooseFolder() }
                }
            }
        }
    }

    /// "Ask me before every action", "Act inside allowed apps, ask for the rest", "Act on its own".
    /// Full access asks first.
    private var modeChoicesSection: some View {
        SSection("Before acting") {
            ForEach(BotMode.allCases, id: \.wire) { mode in
                let selected = bot.mode == mode
                Button { setMode(mode.wire) } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(BotMode.sentence(mode)).font(.system(size: 13.5, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
                            Text(mode.settingsDetail).font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(FStyle.fg(scheme)).opacity(selected ? 1 : 0)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private var approvalsSection: some View {
        SSection("Approvals") {
            SRow("Approval timeout", "A card left unanswered this long counts as denied.") {
                HStack(spacing: 6) {
                    BotNumberField(shown: BotSettingsPatch.minutesText(bot.policy.approvalTimeoutSecs), range: 1...1440,
                                   label: "Approval timeout in minutes") { m in await applyNow(.approvalTimeoutSecs(m * 60)) }
                    Text("min").font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                }
            }
            SRow("Resume on its own", "After you take the mouse or keyboard, the bot goes on once you leave them alone for 2 minutes.") {
                SSwitch(isOn: Binding(get: { bot.policy.autoResume }, set: { on in apply(.autoResume(on)) }), label: "Resume on its own")
            }
        }
    }

    @ViewBuilder
    private func chips(_ items: [String], display: @escaping (String) -> String, remove: @escaping (String) -> Void) -> some View {
        if items.isEmpty {
            Text("None yet").font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
        } else {
            ForgeFlowLayout(spacing: 6) {
                ForEach(items, id: \.self) { item in
                    SChip(text: display(item)) { remove(item) }.help(item)
                }
            }
        }
    }

    private func addApp(_ raw: String) {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        newApp = ""
        guard !bot.policy.allowedApps.contains(id) else { return }
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) == nil {
            _ = ToastCenter.shared.show(.warning, "No app with this bundle ID is installed",
                                        description: "\(id) is allowed anyway, in case you install it later.")
        }
        apply(.addApp(id))
    }

    /// Adds a folder once: `~/X` and `/Users/<u>/X` are the same folder. The whole disk and the
    /// whole home folder are refused, as on iPhone.
    private func addFolder(_ raw: String) {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let key = Self.folderKey(path)
        if Self.isTooBroad(key) {
            Self.toastError("Choose a folder inside your home folder", "A bot cannot be allowed the whole disk or your whole home folder.")
            return
        }
        newFolder = ""
        guard !bot.policy.allowedFolders.contains(where: { Self.folderKey($0) == key }) else { return }
        apply(.addFolder(path))
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Allow"
        panel.message = "Choose a folder inside your home folder."
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url { addFolder(url.path) }
    }

    /// One spelling per folder: `~` and `~/X` become the home path, a trailing slash goes.
    static func folderKey(_ path: String, home: String = NSHomeDirectory()) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let h = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
        if p == "~" { p = h } else if p.hasPrefix("~/") { p = h + p.dropFirst(1) }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// `/` or the home folder itself.
    static func isTooBroad(_ key: String, home: String = NSHomeDirectory()) -> Bool {
        key == "/" || key == folderKey(home, home: home)
    }

    /// Apps open now with a Dock icon, for "Add an open app".
    static func runningApps() -> [(id: String, name: String)] {
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { app -> (id: String, name: String)? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, seen.insert(id).inserted else { return nil }
            return (id, app.localizedName ?? id)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Names already looked up: Launch Services is not asked again at every render.
    @MainActor private static var appNames: [String: String] = [:]

    /// Name of an installed app, else the bundle ID.
    static func appName(_ bundleId: String) -> String {
        if let known = appNames[bundleId] { return known }
        // An app that is not installed still gets a readable name, never its bundle id.
        var name = BotAppName.displayName(bundleId)
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        appNames[bundleId] = name
        return name
    }

    // MARK: Limits

    private var limitsSection: some View {
        SSection("Limits", subtitle: quiet ? "" : "A turn that reaches a limit stops and reports which one.") {
            SRow("Turn duration") {
                HStack(spacing: 6) {
                    BotNumberField(shown: BotSettingsPatch.minutesText(bot.limits.maxTurnSecs), range: 1...1440,
                                   label: "Turn duration in minutes") { m in await applyNow(.maxTurnSecs(m * 60)) }
                    Text("min").font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                }
            }
            SRow("Actions per turn") {
                BotNumberField(shown: String(bot.limits.maxActionsPerTurn), range: 1...10_000,
                               label: "Actions per turn") { n in await applyNow(.maxActionsPerTurn(n)) }
            }
            // Whole dollars, at least $1: there is no "no limit" value. An amount with cents set
            // elsewhere is shown as it is and only replaced when the user types a new one. A native
            // bot shows it in its Engine section, next to today's spend.
            if !bot.engine.isNative {
            SRow("Spending per day", "Whole dollars, at least $1. For bots on a native engine, billed by the model's vendor.") {
                HStack(spacing: 6) {
                    Text("$").font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                    BotNumberField(shown: BotSettingsPatch.dollarsText(bot.limits.maxCostUsdPerDay), range: 1...1000,
                                   label: "Spending per day in whole dollars", hint: "Enter whole dollars, at least $1.") { d in await applyNow(.maxCostUsdPerDay(Double(d))) }
                }
            }
            }
        }
    }

    // MARK: Memory

    private var memorySection: some View {
        SSection("Memory", subtitle: quiet ? "" : "MEMORY.md and USER.md, read in full at the start of every turn. The bot writes to MEMORY.md too.") {
            SBlock {
                if memoryFailed {
                    HStack(spacing: 8) {
                        Text("Could not read MEMORY.md").font(.system(size: 12.5)).foregroundStyle(FondationPalette.diffRed)
                        SSmallButton("Try again") { Task { await loadMemory() } }
                    }
                } else if memorySaved == nil {
                    ProgressView().controlSize(.small)
                } else {
                    if memoryConflict {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                                .foregroundStyle(FondationPalette.amber)
                            Text("MEMORY.md changed while you were editing").font(.system(size: 12.5))
                                .foregroundStyle(FStyle.textStrong(scheme))
                            Spacer()
                            SSmallButton("Copy my text") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(memory, forType: .string)
                                _ = ToastCenter.shared.show(.success, "Your text is copied")
                            }
                            .help("Copy your edit before you reload")
                            SSmallButton("Reload") { Task { await loadMemory() } }
                                .help("Show the current file and drop your edit")
                            SSmallButton("Overwrite", prominent: true) { saveMemory(overwrite: true) }
                                .help("Save your text over the current file")
                        }
                    }
                    STextArea(placeholder: "Nothing remembered yet", text: $memory, height: 220, label: "MEMORY.md")
                        .font(.system(size: 12.5, design: .monospaced))
                    HStack(spacing: 8) {
                        Text("\(memory.utf8.count.formatted()) bytes").font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(FStyle.textMuted(scheme))
                        Spacer()
                        SSmallButton("Reload") { Task { await loadMemory() } }
                        SSmallButton("Save memory", prominent: memory != memorySaved && !memoryConflict) { saveMemory(overwrite: false) }
                            .disabled(memory == memorySaved || memoryConflict)
                    }
                }
            }
            BotUserFileEditor(store: store, bot: bot)
        }
    }

    private func loadMemory() async {
        memoryFailed = false
        if let file = await store.botMemoryFile(bot.id) {
            memory = file.text
            memorySaved = file.text
            memoryEtag = file.etag
            memoryConflict = false
        } else {
            memoryFailed = true
        }
    }

    /// Saves only over the version that was read (`If-Match`), unless `overwrite`: the bot may
    /// have written to the file meanwhile.
    private func saveMemory(overwrite: Bool) {
        let text = memory
        let ifMatch = overwrite ? nil : memoryEtag
        Task {
            switch await store.saveBotMemory(bot.id, text, ifMatch: ifMatch) {
            case .saved(let etag):
                memorySaved = text
                memoryConflict = false
                // The 204 has no tag: the daemon's tag is the hash of what was written.
                memoryEtag = etag ?? BotMemoryFile.etag(for: text)
                _ = ToastCenter.shared.show(.success, "Memory saved")
            case .conflict:
                memoryConflict = true
            case .failed(let msg):
                Self.toastError("Could not save the memory", msg)
            }
        }
    }

    // MARK: Schedules

    private var schedulesSection: some View {
        SSection("Scheduled tasks", subtitle: quiet ? "" : "Tasks whose runs go to this bot's inbox. Edit them in Settings, Scheduled tasks.") {
            if let schedules {
                if schedules.isEmpty {
                    SRow("No scheduled task", "Pick this bot as the destination of a scheduled task or a webhook.")
                } else {
                    ForEach(schedules) { t in
                        SRow(t.title.isEmpty ? "Untitled task" : t.title, Self.scheduleSummary(t)) {
                            BotTag(text: t.enabled ? "On" : "Off", color: t.enabled ? FondationPalette.doneGreen : FStyle.textMuted(scheme))
                        }
                    }
                }
            } else {
                SBlock { ProgressView().controlSize(.small) }
            }
        }
    }

    static func scheduleSummary(_ t: ScheduledTask) -> String {
        var parts: [String] = []
        if let cron = t.cronExpr, !cron.isEmpty {
            parts.append("Cron \(cron)")
        } else if t.intervalSecs > 0 {
            let s = t.intervalSecs
            parts.append(s % 3600 == 0 ? "Every \(s / 3600) h" : s % 60 == 0 ? "Every \(s / 60) min" : "Every \(s) s")
        } else {
            parts.append("Webhook or manual")
        }
        if let last = t.lastRunAtMs { parts.append("last run \(FStyle.relative(last))") }
        parts.append(t.runCount == 1 ? "1 run" : "\(t.runCount) runs")
        return parts.joined(separator: " · ")
    }

    // MARK: Delete

    private var deleteSection: some View {
        SSection("Delete") {
            SRow("Delete this bot", "Its queue is dropped and its conversation is archived, not deleted.") {
                SConfirmButton(title: "Delete bot", destructive: true, confirmTitle: "Delete \(bot.name)?",
                               message: "The bot stops at once. Its queue is dropped and its conversation is archived.",
                               confirmLabel: "Delete") {
                    Task {
                        if let msg = await store.deleteBot(bot.id) {
                            Self.toastError("Could not delete the bot", msg)
                        } else {
                            BotSettingsWriter.forget(bot.id)
                            onDeleted()
                        }
                    }
                }
            }
        }
    }

    // MARK: Saving

    private func apply(_ change: BotSettingsChange) {
        Task { _ = await applyNow(change) }
    }

    private func applyNow(_ change: BotSettingsChange) async -> Bool {
        await BotSettingsWriter.shared(for: bot.id).apply(change, to: bot.id, store: store)
    }

    static func toastError(_ title: String, _ message: String) {
        _ = ToastCenter.shared.show(.error, title, description: message)
    }
}

/// A part of a bot's settings (`BotSettingsTab.parts`). `.access` is the allowed apps and folders,
/// `.memory` holds MEMORY.md and USER.md.
enum BotSettingsPart: CaseIterable, Hashable {
    case identity, engine, mode, access, approvals, workspace, limits, channels, team, proactive, memory, schedules, delete
    /// Design v4: the mode as three sentences to pick from (the settings sheet's Approvals page).
    case modeChoices
}

/// Saves the Settings tab changes one at a time. `PATCH /api/bots/{id}` replaces `policy` and
/// `limits` whole, so each change re-reads the bot and applies only itself to that fresh copy:
/// two quick edits, or an edit made elsewhere meanwhile, are never undone by a stale body.
@MainActor
final class BotSettingsWriter {
    private var tail: Task<Void, Never>?

    /// One writer per bot, kept when the tab is closed and opened again, so saves of the same bot
    /// never overlap.
    private static var writers: [String: BotSettingsWriter] = [:]

    static func shared(for botId: String) -> BotSettingsWriter {
        if let w = writers[botId] { return w }
        let w = BotSettingsWriter()
        writers[botId] = w
        return w
    }

    /// The bot was deleted: its writer is not needed any more.
    static func forget(_ botId: String) {
        writers[botId] = nil
    }

    /// True when the change is stored (or already was).
    func apply(_ change: BotSettingsChange, to botId: String, store: FondationStoreViewModel) async -> Bool {
        await run(change, botId: botId, store: store, quietNative: false) == nil
    }

    /// `apply` that hands back the daemon's refusal (nil when stored). A native engine refusal
    /// gets no toast: the caller shows it under its field.
    func applyReporting(_ change: BotSettingsChange, to botId: String, store: FondationStoreViewModel) async -> BotsAPIError? {
        await run(change, botId: botId, store: store, quietNative: true)
    }

    private func run(_ change: BotSettingsChange, botId: String, store: FondationStoreViewModel, quietNative: Bool) async -> BotsAPIError? {
        let previous = tail
        let run = Task { @MainActor () -> BotsAPIError? in
            await previous?.value
            return await Self.save(change, botId: botId, store: store, quietNative: quietNative)
        }
        tail = Task { _ = await run.value }
        return await run.value
    }

    private static func save(_ change: BotSettingsChange, botId: String, store: FondationStoreViewModel, quietNative: Bool) async -> BotsAPIError? {
        guard let fresh = await store.botDetail(botId)?.bot else {
            BotSettingsTab.toastError("Could not save the change", "Could not read the bot from the daemon")
            return BotsAPIError(status: 0, message: "Could not read the bot from the daemon")
        }
        guard let body = BotSettingsPatch.body(applying: change, to: fresh) else {
            // Already stored (a second commit of the same edit): show what the daemon has.
            if let i = store.bots.firstIndex(where: { $0.id == botId }) {
                var bot = fresh
                bot.pending = bot.pending ?? store.bots[i].pending
                bot.screenHolder = store.bots[i].screenHolder
                if store.bots[i] != bot { store.bots[i] = bot }
            }
            return nil
        }
        if let error = await store.updateBotError(botId, patch: body) {
            // Under its engine field only when the editor draws it; else a toast (I6).
            if !(quietNative && error.engineField(nativeEngine: change.setsNativeEngine) != nil) {
                BotSettingsTab.toastError("Could not save the change", error.displayMessage)
            }
            return error
        }
        let saved = store.bots.first { $0.id == botId } ?? fresh
        _ = ToastCenter.shared.show(.success, BotSettingsPatch.confirmation(for: change, saved: saved))
        return nil
    }
}

/// Number field of the bot settings. The value is sent once per commit (Return, then the focus
/// loss that follows, is one commit), shows what the daemon stored once it answered, and a value
/// the user did not touch (like "2.50" or "1.5") is never rewritten.
struct BotNumberField: View {
    /// The stored value, as shown.
    let shown: String
    let range: ClosedRange<Int>
    let label: String
    /// Shown when the user types something that is not a whole number.
    var hint = "Enter a whole number."
    let save: (Int) async -> Bool
    @State private var draft = ""
    @State private var lastSent: Int?
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $draft)
            .textFieldStyle(.plain)
            .font(SFont.ui(13))
            .foregroundStyle(SettingsColors.strong(scheme))
            .multilineTextAlignment(.center)
            .frame(width: 80, height: 28)
            .sField()
            .focused($focused)
            .onAppear { draft = shown }
            .onChange(of: shown) { _, v in
                lastSent = nil
                if !focused { draft = v }
            }
            .onChange(of: focused) { _, f in if !f { commit() } }
            .onSubmit(commit)
            .accessibilityLabel(label)
    }

    @Environment(\.colorScheme) private var scheme

    private func commit() {
        guard let value = BotNumberDraft.valueToSend(draft: draft, shown: shown, lastSent: lastSent, range: range) else {
            // Not a whole number, or clamped onto what is stored: show the stored value again.
            let typed = draft.trimmingCharacters(in: .whitespaces)
            if let sent = lastSent, typed == String(sent) { return }
            if !typed.isEmpty, typed != shown, Int(typed) == nil {
                _ = ToastCenter.shared.show(.warning, "Not saved", description: hint)
            }
            draft = shown
            return
        }
        lastSent = value
        draft = String(value)
        Task {
            if await save(value) { return }
            lastSent = nil
            draft = shown
        }
    }
}
