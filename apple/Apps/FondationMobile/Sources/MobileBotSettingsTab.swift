import FondationKit
import SwiftUI
import UIKit

/// [bots] Settings tab of a bot, same content as the Mac (BotSettingsTab.swift): name, avatar and
/// persona, provider and model, mode, allowed apps and folders, approvals, limits, `MEMORY.md`,
/// the scheduled tasks aimed at it, and Delete. Each change goes to `PATCH /api/bots/{id}` at once,
/// one at a time, re-reading the bot first (`MobileBotSettingsWriter`); memory goes to
/// `PUT .../memory` on Save, guarded by the version it was read at (`If-Match`).
///
/// iPad shows every part in one page. The iPhone profile (MobileBotProfile.swift) shows a few parts
/// per pushed page (`parts`), without the explanatory footers (`mobileBotQuietFooters`).
struct MobileBotSettingsTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    /// The parts shown, in their fixed order.
    var parts: Set<MobileBotSettingsPart> = Set(MobileBotSettingsPart.allCases)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mobileBotQuietFooters) private var quiet
    @State private var name = ""
    @State private var avatar = ""
    @State private var persona = ""
    @State private var memory = ""
    @State private var memorySaved: String?
    @State private var memoryEtag: String?
    @State private var memoryFailed = false
    @State private var memoryConflict = false
    @State private var schedules: [ScheduledTask]?
    @State private var newApp = ""
    @State private var newFolder = ""
    @State private var choosingFolder = false
    /// The Mac's home folder (`/api/sources/browse`), to compare `~/X` with `/Users/<u>/X`.
    @State private var macHome: String?
    @State private var confirmFullAccess = false
    @State private var confirmDelete = false
    @State private var engineRefusal: BotsAPIError?
    @State private var notices = MobileBotNotices.shared
    @FocusState private var focus: Field?

    private enum Field: Hashable { case name, avatar, persona, app, folder, memory }

    var body: some View {
        MSPage(spacing: 18) {
            if parts.contains(.identity) { identitySection }
            if parts.contains(.engine) { engineSection }
            if parts.contains(.mode) { modeSection }
            if parts.contains(.apps) { appsSection }
            if parts.contains(.folders) { foldersSection }
            if parts.contains(.approvals) && !quiet { approvalsSection }
            if parts.contains(.workspace) { MobileBotWorkspaceSection(store: store, bot: bot) }
            if parts.contains(.limits) { limitsSection }
            // iPhone Advanced page: Workspace, Limits, then Approvals.
            if parts.contains(.approvals) && quiet { approvalsSection }
            if parts.contains(.channels) { channelsSection }
            if parts.contains(.team) { MobileBotTeamSection(store: store, bot: bot) }
            if parts.contains(.proactive) { MobileBotProactiveSection(store: store, bot: bot) }
            if parts.contains(.memory) { memorySection }
            if parts.contains(.userFile) { MobileBotUserFileSection(store: store, bot: bot) }
            if parts.contains(.schedules) { schedulesSection }
            if parts.contains(.delete) { deleteSection }
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: bot.id) {
            name = bot.name
            avatar = bot.avatar
            persona = bot.persona
            if parts.contains(.engine), store.providers.isEmpty { await store.refreshProviders() }
            if parts.contains(.memory) { await loadMemory() }
            if parts.contains(.schedules) { schedules = await store.botSchedules(bot.id) }
            if parts.contains(.folders), macHome == nil { macHome = await MobileAddProjectAPI.browse(store.baseURL, path: nil)?.home }
        }
        .onChange(of: bot.name) { old, new in if name == old || focus != .name { name = new } }
        .onChange(of: bot.avatar) { old, new in if avatar == old || focus != .avatar { avatar = new } }
        .onChange(of: bot.persona) { old, new in if persona == old { persona = new } }
        // The bot writes MEMORY.md during its turns: shown again when a turn ends, unless the user
        // is editing it.
        .onChange(of: bot.status) { old, new in
            if old == .working, new != .working, memorySaved != nil, memory == memorySaved, !memoryConflict {
                Task { await loadMemory() }
            }
        }
        .sheet(isPresented: $choosingFolder) {
            MobileBotFolderPicker(base: store.baseURL) { allowFolder($0) }
        }
        .alert("Give \(bot.name) full access?", isPresented: $confirmFullAccess) {
            Button("Cancel", role: .cancel) {}
            Button("Give full access", role: .destructive) { apply(.mode(.fullAccess)) }
        } message: {
            Text("It acts without asking, even outside its allowed apps and folders. Turns started by a webhook still ask.")
        }
        .confirmationDialog("Delete \(bot.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete bot", role: .destructive) { deleteBot() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The bot stops at once. Its queue is dropped and its conversation is archived.")
        }
    }

    // MARK: Identity

    private var identitySection: some View {
        MSSection("Bot") {
            fieldRow("Name") {
                TextField("Name", text: $name)
                    .focused($focus, equals: .name)
                    .submitLabel(.done)
                    .onSubmit(saveName)
                    .multilineTextAlignment(.trailing)
            }
            MSSeparator()
            fieldRow("Avatar", detail: "An emoji") {
                TextField("Emoji", text: $avatar)
                    .focused($focus, equals: .avatar)
                    .submitLabel(.done)
                    .onSubmit(saveAvatar)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
            }
            MSSeparator()
            VStack(alignment: .leading, spacing: 8) {
                Text("Persona").font(MSType.body).foregroundStyle(T3M.fg)
                Text("Who the bot is and how it works. Sent at the start of every turn.")
                    .font(MSType.footnote).foregroundStyle(T3M.muted)
                TextEditor(text: $persona)
                    .focused($focus, equals: .persona)
                    .font(.system(size: 15))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 110)
                    .padding(6)
                    .msInnerField()
                    .accessibilityLabel("Persona")
                HStack(spacing: 8) {
                    Spacer()
                    if persona != bot.persona {
                        MobileBotPillButton(title: "Revert") { persona = bot.persona }
                    }
                    MobileBotPillButton(title: "Save persona", prominent: persona != bot.persona, disabled: persona == bot.persona) {
                        focus = nil
                        apply(.persona(persona))
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .onChange(of: focus) { old, _ in
            if old == .name { saveName() }
            if old == .avatar { saveAvatar() }
        }
    }

    private func saveName() {
        let v = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { name = bot.name; return }
        if v != bot.name { apply(.name(v)) }
    }

    private func saveAvatar() {
        let v = avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        if v != bot.avatar { apply(.avatar(v)) }
    }

    private func fieldRow<F: View>(_ label: String, detail: String? = nil, @ViewBuilder field: () -> F) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(MSType.body).foregroundStyle(T3M.fg)
                if let detail { Text(detail).font(MSType.footnote).foregroundStyle(T3M.muted) }
            }
            Spacer(minLength: 8)
            field().font(MSType.body).foregroundStyle(T3M.fg)
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .frame(minHeight: 44)
    }

    // MARK: Engine and mode

    private var engineSection: some View {
        MobileBotEngineSection(store: store, engine: Binding(get: { bot.engine }, set: setEngine), botId: bot.id,
                               refusal: engineRefusal, costLimitUsd: bot.limits.maxCostUsdPerDay,
                               saveCostLimit: { d in await applyNow(.maxCostUsdPerDay(Double(d))) })
    }

    /// Each engine pick is saved at once. A native refusal (wrong model, unpriced model, key
    /// name) is shown under its field instead of a notice.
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
            engineRefusal = await MobileBotSettingsWriter.shared(for: bot.id).applyReporting(change, to: bot.id, store: store)
        }
    }

    private var modeSection: some View {
        MSSection(quiet ? nil : "Mode", footer: quiet ? nil : modeFooter) {
            ForEach(Array(BotMode.allCases.enumerated()), id: \.offset) { i, mode in
                MSChoice(label: mode.title, description: Self.modeDetail(mode), selected: bot.mode == mode, separated: i > 0) {
                    setMode(mode)
                }
            }
        }
    }

    static func modeDetail(_ mode: BotMode) -> String {
        switch mode {
        case .supervised: "Asks for your OK before each action"
        case .auto: "Acts alone in its allowed apps and folders"
        case .fullAccess: "Acts without asking"
        case .unknown: ""
        }
    }

    private var modeFooter: String {
        switch bot.mode {
        case .supervised: "Every action that changes something waits for your OK."
        case .auto: "Acts alone inside its allowed apps and folders, asks for anything else."
        case .fullAccess: "Acts without asking, even outside its lists. Turns started by a webhook still ask."
        case .unknown: ""
        }
    }

    /// Full access asks first: the bot then acts outside its lists without asking.
    private func setMode(_ mode: BotMode) {
        guard mode != bot.mode else { return }
        if mode == .fullAccess { confirmFullAccess = true } else { apply(.mode(mode)) }
    }

    // MARK: Apps, folders, approvals

    private var appsSection: some View {
        MSSection("Allowed apps", footer: quiet ? nil : "Apps the bot may act in on your Mac, by bundle ID. In Auto mode it acts there without asking.") {
            chips(bot.policy.allowedApps) { apply(.removeApp($0)) }
            MSSeparator()
            addRow(placeholder: "Bundle ID, like com.apple.Notes", text: $newApp, field: .app, fieldLabel: "App bundle ID", label: "Add app") { addApp() }
        }
    }

    private var foldersSection: some View {
        MSSection("Allowed folders", footer: quiet ? nil : "Folders on your Mac the bot may open files in. A path starting with ~ is kept under the Mac's home folder.") {
            chips(bot.policy.allowedFolders) { apply(.removeFolder($0)) }
            MSSeparator()
            addRow(placeholder: "~/Documents/Invoices", text: $newFolder, field: .folder, fieldLabel: "Folder path", label: "Add folder") { addFolder() }
            MSSeparator()
            MSActionRow(icon: "folder", label: "Choose a folder on the Mac") { choosingFolder = true }
        }
    }

    private var approvalsSection: some View {
        MSSection("Approvals") {
            fieldRow("Approval timeout", detail: "A card left unanswered this long counts as denied.") {
                HStack(spacing: 6) {
                    MobileBotNumberField(shown: BotSettingsPatch.minutesText(bot.policy.approvalTimeoutSecs), range: 1...1440,
                                         label: "Approval timeout in minutes") { m in await applyNow(.approvalTimeoutSecs(m * 60)) }
                    Text("min").font(MSType.footnote).foregroundStyle(T3M.muted)
                }
            }
            MSSeparator()
            MSSwitch(label: "Resume on its own",
                     hint: "After you take the mouse or keyboard, the bot goes on once you leave them alone for 2 minutes.",
                     isOn: Binding(get: { bot.policy.autoResume }, set: { apply(.autoResume($0)) }))
        }
    }

    @ViewBuilder
    private func chips(_ items: [String], remove: @escaping (String) -> Void) -> some View {
        if items.isEmpty {
            Text("None yet").font(MSType.footnote).foregroundStyle(T3M.muted)
                .padding(.horizontal, 16).padding(.vertical, 12)
        } else {
            MobileBotFlowLayout(spacing: 6) {
                ForEach(items, id: \.self) { item in
                    HStack(spacing: 5) {
                        Text(item).font(.system(size: 13)).foregroundStyle(T3M.fg).lineLimit(1).truncationMode(.middle)
                        Button { remove(item) } label: {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(T3M.muted)
                                .frame(width: 22, height: 22).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(item)")
                    }
                    .padding(.leading, 10).padding(.trailing, 3)
                    .frame(height: 30)
                    .background(Capsule().fill(T3M.fg.opacity(0.08)))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 11)
        }
    }

    private func addRow(placeholder: String, text: Binding<String>, field: Field, fieldLabel: String, label: String, add: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            TextField(placeholder, text: text)
                .font(.system(size: 15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: field)
                .submitLabel(.done)
                .onSubmit(add)
                .accessibilityLabel(fieldLabel)
            Button(action: add) {
                Image(systemName: "plus.circle.fill").font(.system(size: 22)).foregroundStyle(T3M.primary)
            }
            .buttonStyle(.plain)
            .disabled(text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            .opacity(text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty ? 0.4 : 1)
            .accessibilityLabel(label)
        }
        .padding(.horizontal, 16).frame(minHeight: 48)
    }

    private func addApp() {
        let id = newApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        newApp = ""
        if !bot.policy.allowedApps.contains(id) { apply(.addApp(id)) }
    }

    private func addFolder() {
        let path = newFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        newFolder = ""
        allowFolder(path)
    }

    private func allowFolder(_ path: String) {
        let key = Self.folderKey(path, home: macHome)
        if !bot.policy.allowedFolders.contains(where: { Self.folderKey($0, home: macHome) == key }) { apply(.addFolder(path)) }
    }

    /// One spelling per folder: `~` and `~/X` become the Mac's home path, a trailing slash goes.
    static func folderKey(_ path: String, home: String?) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if let home, !home.isEmpty {
            let h = home.hasSuffix("/") ? String(home.dropLast()) : home
            if p == "~" { p = h } else if p.hasPrefix("~/") { p = h + p.dropFirst(1) }
        }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    // MARK: Limits

    private var limitsSection: some View {
        MSSection("Limits", footer: quiet ? nil : bot.engine.isNative ? "A turn that reaches a limit stops and reports which one." : "A turn that reaches a limit stops and reports which one. Spending is in whole dollars, at least $1, for bots on a native engine.") {
            fieldRow("Turn duration") {
                HStack(spacing: 6) {
                    MobileBotNumberField(shown: BotSettingsPatch.minutesText(bot.limits.maxTurnSecs), range: 1...1440,
                                         label: "Turn duration in minutes") { m in await applyNow(.maxTurnSecs(m * 60)) }
                    Text("min").font(MSType.footnote).foregroundStyle(T3M.muted)
                }
            }
            MSSeparator()
            fieldRow("Actions per turn") {
                MobileBotNumberField(shown: String(bot.limits.maxActionsPerTurn), range: 1...10_000,
                                     label: "Actions per turn") { n in await applyNow(.maxActionsPerTurn(n)) }
            }
            // Whole dollars, at least $1: there is no "no limit" value. An amount with cents set
            // elsewhere is shown as it is and only replaced when the user types a new one. A native
            // bot shows it in its Spending section, next to today's spend (Ruling T14).
            if !bot.engine.isNative {
                MSSeparator()
                fieldRow("Spending per day") {
                    HStack(spacing: 6) {
                        Text("$").font(MSType.footnote).foregroundStyle(T3M.muted)
                        MobileBotNumberField(shown: BotSettingsPatch.dollarsText(bot.limits.maxCostUsdPerDay), range: 1...1000,
                                             label: "Spending per day in whole dollars",
                                             hint: "Enter whole dollars, at least $1.") { d in await applyNow(.maxCostUsdPerDay(Double(d))) }
                    }
                }
            }
        }
    }

    // MARK: Channels

    /// Telegram and iMessage (P3), on their own page inside this sheet's navigation.
    private var channelsSection: some View {
        MSSection("Channels", footer: "Talk to the bot from Telegram or iMessage.") {
            MSLinkRow(icon: "bubble.left.and.bubble.right", label: "Channels", hint: "Telegram and iMessage settings") {
                MobileBotChannels(store: store, botId: bot.id)
            }
        }
    }

    // MARK: Memory

    private var memorySection: some View {
        MSSection("Memory", footer: quiet ? nil : "MEMORY.md, read in full at the start of every turn. The bot writes to it too.") {
            VStack(alignment: .leading, spacing: 10) {
                if memoryFailed {
                    HStack(spacing: 8) {
                        Text("Could not read MEMORY.md").font(MSType.footnote).foregroundStyle(FondationPalette.diffRed)
                        Spacer()
                        MobileBotPillButton(title: "Try again") { Task { await loadMemory() } }
                    }
                } else if memorySaved == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    if memoryConflict { conflictBanner }
                    TextEditor(text: $memory)
                        .focused($focus, equals: .memory)
                        .font(.system(size: 13, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 180)
                        .padding(6)
                        .msInnerField()
                        .accessibilityLabel("MEMORY.md")
                    HStack(spacing: 8) {
                        Text("\(memory.utf8.count.formatted()) bytes").font(.system(size: 12).monospacedDigit()).foregroundStyle(T3M.muted)
                        Spacer()
                        MobileBotPillButton(title: "Reload") { Task { await loadMemory() } }
                        MobileBotPillButton(title: "Save memory", prominent: memory != memorySaved && !memoryConflict,
                                            disabled: memory == memorySaved || memoryConflict) { saveMemory(overwrite: false) }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
    }

    private var conflictBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(FondationPalette.amber)
                Text("MEMORY.md changed while you were editing").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
            }
            HStack(spacing: 8) {
                MobileBotPillButton(title: "Copy my text") {
                    UIPasteboard.general.string = memory
                    notices.success("Your text is copied")
                }
                MobileBotPillButton(title: "Reload") { Task { await loadMemory() } }
                    .accessibilityHint("Shows the current file and drops your edit")
                MobileBotPillButton(title: "Overwrite", prominent: true) { saveMemory(overwrite: true) }
                    .accessibilityHint("Saves your text over the current file")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(FondationPalette.amber.opacity(0.12)))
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
        focus = nil
        let text = memory
        let ifMatch = overwrite ? nil : memoryEtag
        Task {
            switch await store.saveBotMemory(bot.id, text, ifMatch: ifMatch) {
            case .saved(let etag):
                memorySaved = text
                memoryConflict = false
                // The 204 has no tag: the daemon's tag is the hash of what was written.
                memoryEtag = etag ?? BotMemoryFile.etag(for: text)
                notices.success("Memory saved")
            case .conflict:
                memoryConflict = true
            case .failed(let msg):
                notices.error("Could not save the memory", msg)
            }
        }
    }

    // MARK: Schedules

    private var schedulesSection: some View {
        MSSection("Scheduled tasks", footer: quiet ? nil : "Tasks whose runs go to this bot's inbox. Edit them in Settings, Scheduled tasks.") {
            if let schedules {
                if schedules.isEmpty {
                    MSRowLayout(label: "No scheduled task", description: "Pick this bot as the destination of a scheduled task or a webhook.")
                } else {
                    ForEach(Array(schedules.enumerated()), id: \.element.id) { i, t in
                        if i > 0 { MSSeparator() }
                        MSRowLayout(label: t.title.isEmpty ? "Untitled task" : t.title, description: Self.scheduleSummary(t)) {
                            MobileBotTag(text: t.enabled ? "On" : "Off", color: t.enabled ? FondationPalette.doneGreen : T3M.muted)
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 50)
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
        if let last = t.lastRunAtMs { parts.append("last run \(T3.relative(last))") }
        parts.append(t.runCount == 1 ? "1 run" : "\(t.runCount) runs")
        return parts.joined(separator: " · ")
    }

    // MARK: Delete

    private var deleteSection: some View {
        MSSection(footer: quiet ? nil : "Its queue is dropped and its conversation is archived, not deleted.") {
            MSActionRow(icon: "trash", label: "Delete bot", danger: true, chevron: false) { confirmDelete = true }
        }
    }

    private func deleteBot() {
        Task {
            if let msg = await store.deleteBot(bot.id) {
                notices.error("Could not delete the bot", msg)
            } else {
                MobileBotSettingsWriter.forget(bot.id)
                notices.success("Bot deleted")
                dismiss()
            }
        }
    }

    // MARK: Saving

    private func apply(_ change: BotSettingsChange) {
        Task { _ = await applyNow(change) }
    }

    private func applyNow(_ change: BotSettingsChange) async -> Bool {
        await MobileBotSettingsWriter.shared(for: bot.id).apply(change, to: bot.id, store: store)
    }
}

/// Saves the Settings tab changes one at a time. `PATCH /api/bots/{id}` replaces `policy` and
/// `limits` whole, so each change re-reads the bot and applies only itself to that fresh copy:
/// two quick edits, or an edit made on the Mac meanwhile, are never undone by a stale body.
@MainActor
final class MobileBotSettingsWriter {
    private var tail: Task<Void, Never>?
    private static var writers: [String: MobileBotSettingsWriter] = [:]

    /// One writer per bot, kept when the tab is closed and opened again.
    static func shared(for botId: String) -> MobileBotSettingsWriter {
        if let w = writers[botId] { return w }
        let w = MobileBotSettingsWriter()
        writers[botId] = w
        return w
    }

    static func forget(_ botId: String) {
        writers[botId] = nil
    }

    /// True when the change is stored (or already was).
    func apply(_ change: BotSettingsChange, to botId: String, store: FondationStoreViewModel) async -> Bool {
        await run(change, botId: botId, store: store, quietNative: false) == nil
    }

    /// `apply` that hands back the daemon's refusal (nil when stored). A native engine refusal
    /// gets no notice: the caller shows it under its field.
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
        let notices = MobileBotNotices.shared
        guard let fresh = await store.botDetail(botId)?.bot else {
            notices.error("Could not save the change", "Could not read the bot from the daemon")
            return BotsAPIError(status: 0, message: "Could not read the bot from the daemon")
        }
        // `~` stays as typed: the daemon expands it under the Mac's home folder, not this device's.
        guard let body = BotSettingsPatch.body(applying: change, to: fresh, home: "~") else {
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
            // Under its engine field only when the editor draws it; else a notice (I6).
            if !(quietNative && error.engineField(nativeEngine: change.setsNativeEngine) != nil) {
                notices.error("Could not save the change", error.displayMessage)
            }
            return error
        }
        let saved = store.bots.first { $0.id == botId } ?? fresh
        notices.success(BotSettingsPatch.confirmation(for: change, saved: saved))
        return nil
    }
}

/// Number field of the bot settings. The value is sent once per commit (Return or the focus loss),
/// shows what the daemon stored once it answered, and a value the user did not touch (like "2.50")
/// is never rewritten (`BotNumberDraft`).
struct MobileBotNumberField: View {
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
            .keyboardType(.numberPad)
            .font(.system(size: 16).monospacedDigit())
            .foregroundStyle(T3M.fg)
            .multilineTextAlignment(.center)
            .frame(width: 72, height: 34)
            .msInnerField()
            .focused($focused)
            .onAppear { draft = shown }
            .onChange(of: shown) { _, v in
                lastSent = nil
                if !focused { draft = v }
            }
            .onChange(of: focused) { _, f in if !f { commit() } }
            .onSubmit(commit)
            .toolbar {
                if focused {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("Done") { focused = false }
                    }
                }
            }
            .accessibilityLabel(label)
    }

    private func commit() {
        guard let value = BotNumberDraft.valueToSend(draft: draft, shown: shown, lastSent: lastSent, range: range) else {
            // Not a whole number, or clamped onto what is stored: show the stored value again.
            let typed = draft.trimmingCharacters(in: .whitespaces)
            if let sent = lastSent, typed == String(sent) { return }
            if !typed.isEmpty, typed != shown, Int(typed) == nil {
                MobileBotNotices.shared.error("Not saved", hint)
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

/// Lays chips out in rows, wrapping to the next row when one does not fit.
struct MobileBotFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + size.width > width {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += rowHeight + spacing
                x = bounds.minX
                rowHeight = 0
            }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// [bots] "Choose a folder on the Mac": the Mac's folders, browsed through `/api/sources/browse`
/// like Add project (`MobileFolderBrowser`), then added to the bot's allowed folders.
struct MobileBotFolderPicker: View {
    let base: URL
    let onPick: (String) -> Void
    @State private var path = ""
    /// The Mac's home folder, as the daemon spells it (`home`) and as it lists it (`path`).
    @State private var homePaths: Set<String> = []
    @Environment(\.dismiss) private var dismiss

    /// The whole home folder or the disk root is never offered: in Auto mode the bot would open
    /// any file there without asking.
    private var tooBroad: Bool {
        let key = MobileBotSettingsTab.folderKey(path, home: nil)
        return key == "/" || homePaths.contains(key)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(path.isEmpty ? "Loading folders" : path)
                        .font(.system(size: 14, design: .monospaced)).foregroundStyle(T3M.fg)
                        .lineLimit(2).truncationMode(.middle)
                        .padding(.horizontal, 16)
                        .accessibilityLabel("Selected folder, \(path)")
                    if tooBroad && !path.isEmpty {
                        Text("Open a folder inside it. The whole home folder or disk can't be allowed.")
                            .font(.system(size: 13)).foregroundStyle(T3M.muted)
                            .padding(.horizontal, 16)
                    }
                    MobileFolderBrowser(base: base, path: $path)
                }
                .padding(.vertical, 12).padding(.horizontal, 16)
            }
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle("Choose a folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Allow") {
                        onPick(path)
                        dismiss()
                    }
                    .disabled(path.isEmpty || tooBroad)
                }
            }
            .task {
                if let l = await MobileAddProjectAPI.browse(base, path: nil) {
                    homePaths = Set([l.home, l.path].map { MobileBotSettingsTab.folderKey($0, home: nil) })
                }
            }
        }
    }
}

/// A part of a bot's settings (`MobileBotSettingsTab.parts`).
enum MobileBotSettingsPart: CaseIterable, Hashable {
    case identity, engine, mode, apps, folders, workspace, limits, approvals, channels, team, proactive, memory, userFile, schedules, delete
}

extension EnvironmentValues {
    /// [bots] iPhone profile pages: the bot settings leave out their explanatory footers. A footer
    /// that prevents a mistake (VM warnings, the team's chain limit) stays.
    @Entry var mobileBotQuietFooters = false
}
