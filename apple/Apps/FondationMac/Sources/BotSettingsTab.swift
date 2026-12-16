import AppKit
import FondationKit
import SwiftUI

/// Settings tab of a bot: identity and persona, engine and model, mode, allowed apps and
/// folders, limits, approvals, `MEMORY.md`, the scheduled tasks aimed at it, and Delete.
/// Each change goes to `PATCH /api/bots/{id}` at once (memory: `PUT .../memory` on Save).
struct BotSettingsTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    let onDeleted: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var persona = ""
    @State private var memory = ""
    @State private var memorySaved: String?
    @State private var memoryFailed = false
    @State private var schedules: [ScheduledTask]?
    @State private var newApp = ""
    @State private var newFolder = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                identitySection
                engineSection
                accessSection
                limitsSection
                memorySection
                schedulesSection
                deleteSection
            }
            .padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: bot.id) {
            persona = bot.persona
            await loadMemory()
            schedules = await store.botSchedules(bot.id)
        }
        .onChange(of: bot.persona) { old, new in if persona == old { persona = new } }
    }

    // MARK: Identity

    private var identitySection: some View {
        SSection("Bot") {
            SRow("Name") {
                SCommitField(placeholder: "Name", value: bot.name, width: 260) { v in
                    let name = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty, name != bot.name { save(["name": name], done: "Name saved") }
                }
            }
            SRow("Avatar", "An emoji shown in the sidebar.") {
                SCommitField(placeholder: "Emoji", value: bot.avatar, width: 80) { v in
                    let avatar = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if avatar != bot.avatar { save(["avatar": avatar], done: "Avatar saved") }
                }
            }
            SStackRow("Persona", "Who the bot is and how it works. Sent at the start of every turn.") {
                STextArea(placeholder: "You are a careful assistant who…", text: $persona, height: 120, label: "Persona")
                HStack(spacing: 8) {
                    Spacer()
                    if persona != bot.persona {
                        SSmallButton("Revert") { persona = bot.persona }
                    }
                    SSmallButton("Save persona", prominent: persona != bot.persona) { save(["persona": persona], done: "Persona saved") }
                        .disabled(persona == bot.persona)
                }
            }
        }
    }

    // MARK: Engine and mode

    private var engineSection: some View {
        SSection("Engine") {
            if bot.engine.kind == "provider" {
                SRow("Provider", "The agent that runs the bot's turns, as for a thread.") {
                    SPicker(value: Binding(get: { bot.engine.providerInstanceId ?? "" }, set: setProvider),
                            options: providerOptions, width: 220, label: "Provider")
                }
                SRow("Model") {
                    SPicker(value: Binding(get: { bot.engine.model ?? "" }, set: setModel),
                            options: modelOptions, width: 220, label: "Model")
                }
            } else {
                SRow("Engine", [bot.engine.kind, bot.engine.vendor, bot.engine.model].compactMap { $0 }.joined(separator: " · "))
            }
            SRow("Mode", modeDetail) {
                SPicker(value: Binding(get: { bot.mode.wire }, set: { v in
                    if v != bot.mode.wire { save(["mode": v], done: "Mode saved") }
                }), options: BotMode.allCases.map { ($0.wire, $0.title) }, width: 160, label: "Mode", details: Self.modeDetails)
            }
        }
    }

    static let modeDetails: [String: String] = [
        BotMode.supervised.wire: "Asks for your OK before each action",
        BotMode.auto.wire: "Acts alone in its allowed apps and folders",
        BotMode.fullAccess.wire: "Acts without asking",
    ]

    private var modeDetail: String {
        switch bot.mode {
        case .supervised: "Every action that changes something waits for your OK."
        case .auto: "Acts alone inside its allowed apps and folders, asks for anything else."
        case .fullAccess: "Acts without asking, even outside its lists. Turns started by a webhook still ask."
        case .unknown: ""
        }
    }

    private var providerOptions: [(String, String)] {
        var opts = store.providers.map { ($0.instanceId, $0.label) }
        if let current = bot.engine.providerInstanceId, !opts.contains(where: { $0.0 == current }) {
            opts.append((current, current))
        }
        return opts.isEmpty ? [("", "No providers available")] : opts
    }

    private var modelOptions: [(String, String)] {
        let provider = store.providers.first { $0.instanceId == bot.engine.providerInstanceId }
        var opts = (provider?.models ?? []).map { ($0.id, $0.label) }
        if let current = bot.engine.model, !current.isEmpty, !opts.contains(where: { $0.0 == current }) {
            opts.append((current, current))
        }
        return opts.isEmpty ? [("", "No models available")] : opts
    }

    private func setProvider(_ id: String) {
        guard !id.isEmpty, id != bot.engine.providerInstanceId,
              let p = store.providers.first(where: { $0.instanceId == id }) else { return }
        let model = p.defaultModel ?? p.models.first?.id ?? ""
        saveEngine(provider: id, model: model)
    }

    private func setModel(_ model: String) {
        guard !model.isEmpty, model != bot.engine.model, let p = bot.engine.providerInstanceId else { return }
        saveEngine(provider: p, model: model)
    }

    private func saveEngine(provider: String, model: String) {
        save(["engine": ["kind": "provider", "providerInstanceId": provider, "model": model]], done: "Engine saved")
    }

    // MARK: Apps, folders, approvals

    private var accessSection: some View {
        SSection("Access") {
            SStackRow("Allowed apps", "Apps the bot may act in. In Auto mode it acts there without asking.") {
                chips(bot.policy.allowedApps, display: Self.appName) { id in
                    savePolicy("Apps saved") { $0.allowedApps.removeAll { $0 == id } }
                }
                HStack(spacing: 7) {
                    STextField(placeholder: "Bundle ID, like com.apple.Notes", text: $newApp, width: nil, height: 28) { addApp(newApp) }
                        .accessibilityLabel("Bundle ID to allow")
                    SSmallButton("Add", icon: "plus") { addApp(newApp) }
                        .disabled(newApp.trimmingCharacters(in: .whitespaces).isEmpty)
                    Menu {
                        let open = Self.openApps.filter { !bot.policy.allowedApps.contains($0.id) }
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
                chips(bot.policy.allowedFolders, display: { $0 }) { path in
                    savePolicy("Folders saved") { $0.allowedFolders.removeAll { $0 == path } }
                }
                HStack(spacing: 7) {
                    STextField(placeholder: "~/Documents/Invoices", text: $newFolder, width: nil, height: 28) { addFolder(newFolder) }
                        .accessibilityLabel("Folder to allow")
                    SSmallButton("Add", icon: "plus") { addFolder(newFolder) }
                        .disabled(newFolder.trimmingCharacters(in: .whitespaces).isEmpty)
                    SSmallButton("Choose…", icon: "folder") { chooseFolder() }
                }
            }
            SRow("Approval timeout", "A card left unanswered this long counts as denied.") {
                HStack(spacing: 6) {
                    SStepperField(value: Binding(get: { max(1, bot.policy.approvalTimeoutSecs / 60) }, set: { m in
                        if m * 60 != bot.policy.approvalTimeoutSecs { savePolicy("Approval timeout saved") { $0.approvalTimeoutSecs = m * 60 } }
                    }), range: 1...1440, label: "Approval timeout in minutes")
                    Text("min").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                }
            }
            SRow("Resume on its own", "After you take the mouse or keyboard, the bot goes on once you leave them alone for 2 minutes.") {
                SSwitch(isOn: Binding(get: { bot.policy.autoResume }, set: { on in
                    savePolicy(on ? "The bot resumes on its own" : "The bot waits for you to resume it") { $0.autoResume = on }
                }), label: "Resume on its own")
            }
        }
    }

    @ViewBuilder
    private func chips(_ items: [String], display: @escaping (String) -> String, remove: @escaping (String) -> Void) -> some View {
        if items.isEmpty {
            Text("None yet").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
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
        savePolicy("Apps saved") { $0.allowedApps.append(id) }
    }

    private func addFolder(_ raw: String) {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        newFolder = ""
        guard !bot.policy.allowedFolders.contains(path) else { return }
        savePolicy("Folders saved") { $0.allowedFolders.append(path) }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Allow"
        if panel.runModal() == .OK, let url = panel.url { addFolder(url.path) }
    }

    /// Apps open now with a Dock icon, for "Add an open app".
    static var openApps: [(id: String, name: String)] {
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { app -> (id: String, name: String)? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, seen.insert(id).inserted else { return nil }
            return (id, app.localizedName ?? id)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// "Notes (com.apple.Notes)" for an installed app, else the bundle ID.
    static func appName(_ bundleId: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return bundleId }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    // MARK: Limits

    private var limitsSection: some View {
        SSection("Limits", subtitle: "A turn that reaches a limit stops and reports which one.") {
            SRow("Turn duration") {
                HStack(spacing: 6) {
                    SStepperField(value: Binding(get: { max(1, bot.limits.maxTurnSecs / 60) }, set: { m in
                        if m * 60 != bot.limits.maxTurnSecs { saveLimits { $0.maxTurnSecs = m * 60 } }
                    }), range: 1...1440, label: "Turn duration in minutes")
                    Text("min").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                }
            }
            SRow("Actions per turn") {
                SStepperField(value: Binding(get: { bot.limits.maxActionsPerTurn }, set: { n in
                    if n != bot.limits.maxActionsPerTurn { saveLimits { $0.maxActionsPerTurn = n } }
                }), range: 1...10_000, label: "Actions per turn")
            }
            SRow("Spending per day", "For bots on a native engine, billed by the model's vendor.") {
                HStack(spacing: 6) {
                    Text("$").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    SStepperField(value: Binding(get: { Int(bot.limits.maxCostUsdPerDay.rounded()) }, set: { d in
                        if Double(d) != bot.limits.maxCostUsdPerDay { saveLimits { $0.maxCostUsdPerDay = Double(d) } }
                    }), range: 0...1000, label: "Spending per day in dollars")
                }
            }
        }
    }

    // MARK: Memory

    private var memorySection: some View {
        SSection("Memory", subtitle: "MEMORY.md, read in full at the start of every turn. The bot writes to it too.") {
            SBlock {
                if memoryFailed {
                    HStack(spacing: 8) {
                        Text("Could not read MEMORY.md").font(.system(size: 12.5)).foregroundStyle(FondationPalette.diffRed)
                        SSmallButton("Try again") { Task { await loadMemory() } }
                    }
                } else if memorySaved == nil {
                    ProgressView().controlSize(.small)
                } else {
                    STextArea(placeholder: "Nothing remembered yet", text: $memory, height: 220, label: "MEMORY.md")
                        .font(.system(size: 12.5, design: .monospaced))
                    HStack(spacing: 8) {
                        Text("\(memory.utf8.count.formatted()) bytes").font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(T3.textMuted(scheme))
                        Spacer()
                        SSmallButton("Reload") { Task { await loadMemory() } }
                        SSmallButton("Save memory", prominent: memory != memorySaved) { saveMemory() }
                            .disabled(memory == memorySaved)
                    }
                }
            }
        }
    }

    private func loadMemory() async {
        memoryFailed = false
        if let text = await store.botMemory(bot.id) {
            memory = text
            memorySaved = text
        } else {
            memoryFailed = true
        }
    }

    private func saveMemory() {
        let text = memory
        Task {
            if let msg = await store.saveBotMemory(bot.id, text) {
                Self.toastError("Could not save the memory", msg)
            } else {
                memorySaved = text
                _ = ToastCenter.shared.show(.success, "Memory saved")
            }
        }
    }

    // MARK: Schedules

    private var schedulesSection: some View {
        SSection("Scheduled tasks", subtitle: "Tasks whose runs go to this bot's inbox. Edit them in Settings, Scheduled tasks.") {
            if let schedules {
                if schedules.isEmpty {
                    SRow("No scheduled task", "Pick this bot as the destination of a scheduled task or a webhook.")
                } else {
                    ForEach(schedules) { t in
                        SRow(t.title.isEmpty ? "Untitled task" : t.title, Self.scheduleSummary(t)) {
                            BotTag(text: t.enabled ? "On" : "Off", color: t.enabled ? FondationPalette.doneGreen : T3.textMuted(scheme))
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
        if let last = t.lastRunAtMs { parts.append("last run \(T3.relative(last))") }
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
                        if let msg = await store.deleteBot(bot.id) { Self.toastError("Could not delete the bot", msg) } else { onDeleted() }
                    }
                }
            }
        }
    }

    // MARK: Saving

    private func save(_ patch: [String: Any], done: String) {
        Task {
            if let msg = await store.updateBot(bot.id, patch: patch) {
                Self.toastError("Could not save the change", msg)
            } else {
                _ = ToastCenter.shared.show(.success, done)
            }
        }
    }

    static func toastError(_ title: String, _ message: String) {
        _ = ToastCenter.shared.show(.error, title, description: message)
    }

    private func savePolicy(_ done: String, _ change: (inout BotPolicyDTO) -> Void) {
        var p = bot.policy
        change(&p)
        save(["policy": ["allowedApps": p.allowedApps, "allowedFolders": p.allowedFolders,
                         "approvalTimeoutSecs": p.approvalTimeoutSecs, "autoResume": p.autoResume]], done: done)
    }

    private func saveLimits(_ change: (inout BotLimitsDTO) -> Void) {
        var l = bot.limits
        change(&l)
        save(["limits": ["maxTurnSecs": l.maxTurnSecs, "maxActionsPerTurn": l.maxActionsPerTurn,
                         "maxCostUsdPerDay": l.maxCostUsdPerDay]], done: "Limits saved")
    }
}
