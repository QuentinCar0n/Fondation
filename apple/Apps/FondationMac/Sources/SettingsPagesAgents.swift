import AppKit
import FondationKit
import SwiftUI

// ── Threads ──

struct ThreadsSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.addProjectBaseDir) private var baseDir = ""
    @AppStorage(Pref.cloneIntoHostFolders) private var cloneIntoHost = true
    @AppStorage(Pref.defaultModel) private var defaultModel = ""
    @AppStorage(Pref.defaultEffort) private var defaultEffort = "medium"
    @AppStorage(Pref.fallbackModel) private var fallbackModel = ""
    @AppStorage(Pref.defaultWorkspace) private var defaultWorkspace = "local"
    @AppStorage(Pref.snoozeOptions) private var snoozeJSON = ""
    @AppStorage(Pref.resumeAfterLimits) private var resumeAfterLimits = true
    @AppStorage(Pref.snoozeUntilLimits) private var snoozeUntilLimits = false
    @State private var autoSettle = AutoSettleSettings()
    @AppStorage(Pref.textGenerationModel) private var textGenModel = ""
    @AppStorage(Pref.textGenerationEffort) private var textGenEffort = "low"
    @AppStorage(Pref.threadTitleInstructions) private var titleInstructions = ""
    /// What the daemon has: nil until it answered, and the controls stay off until then (#22).
    @State private var savedTitleSetting: TitleGenerationSetting?
    @AppStorage(Pref.responseStreaming) private var responseStreaming = "live"
    @UIModeSetting private var uiMode

    private var snooze: [SnoozeOption] { PrefJSON.decode(snoozeJSON, as: [SnoozeOption].self) ?? SnoozeOption.defaults }

    var body: some View {
        // On its own view: the scope bar is hidden under Providers, and a hidden view never runs its .task.
        Color.clear.frame(height: 0)
            .task(id: scopeProject) { await autoSettle.load(store, scopeProject) }
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        // [ui-mode] Simple: Default model and Permissions. Everything else is advanced.
        SDeviceScopeNote(scopeProject: scopeProject).advancedOnly()
        SSection("New projects") {
            SRow("Add project starts in", info: "Leave empty to use \"~/\" when the Add Project browser opens.") {
                STextField(placeholder: "~/", text: $baseDir, width: 286)
                    .accessibilityLabel("Add project base directory")
                    .contextMenu { Button("Choose Folder…") { chooseFolder() } }
            }
            SRow("Clone into host folders", info: "Clones go to github.com/owner/repo under the folder above, like ghq.") {
                SSwitch(isOn: $cloneIntoHost, label: "Clone into host folders")
            }
        }
        .disabled(!scopeProject.isEmpty)
        .advancedOnly()
        if scopeProject.isEmpty { MacMainChatSetting() } // #28
        SSection("New chats") {
            SRow(uiMode == .advanced ? "Model" : "Default model", info: defaultModel.isEmpty ? "Default model for new chats, selected automatically. Projects can override it." : "Default model for new chats. Projects can override it.") {
                HStack(spacing: 6) {
                    modelMenu(selection: defaultSelection, allowNone: false) { inst, model in
                        store.serverBinding(\.defaultProviderInstanceId, fallback: "claude-default").wrappedValue = inst
                        defaultModel = model
                    }
                    Menu {
                        ForEach([("low", "Low"), ("medium", "Medium"), ("high", "High"), ("max", "Max")], id: \.0) { o in
                            Button { defaultEffort = o.0 } label: { if o.0 == defaultEffort { Label(o.1, systemImage: "checkmark") } else { Text(o.1) } }
                        }
                    } label: {
                        SCompactLabel(text: ["low": "Low", "medium": "Medium", "high": "High", "max": "Max"][defaultEffort] ?? defaultEffort) {
                            SIcon.view("gauge", size: 16).foregroundStyle(SettingsColors.strong(scheme).opacity(0.8))
                        }
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Effort")
                }
            }
            .titleExtra { SResetIcon(!defaultModel.isEmpty, label: "Reset default model to default") { defaultModel = "" } }
            SRow("Fallback model", info: "Used for new chats when the default model's provider is out of usage.") {
                modelMenu(selection: fallbackModel, allowNone: true) { inst, model in
                    fallbackModel = inst.isEmpty ? "" : "\(inst)/\(model)"
                    // Copie dans le KV du daemon (partagée avec iOS) ; un refus du serveur est signalé.
                    SettingSave.put(store, "settings.fallbackModel", fallbackModel, failure: "Fallback model not saved")
                }
            }
            .advancedOnly()
            SRow("Permissions", info: "Default permissions for new chats. Projects can override them.") {
                SPicker(value: store.serverBinding(\.defaultRuntimeMode, fallback: "auto"), options: Self.runtimeModes, width: 160, label: "Default permissions",
                        icon: ["full_access": "shield-off", "auto": "shield-check", "auto_accept_edits": "file-pen", "supervised": "shield"][store.settings?.defaultRuntimeMode ?? "auto"], details: Self.runtimeModeDetails)
            }
            .titleExtra {
                SResetIcon((store.settings?.defaultRuntimeMode ?? "auto") != "auto", label: "Reset default permissions to default") {
                    store.serverBinding(\.defaultRuntimeMode, fallback: "auto").wrappedValue = "auto"
                }
            }
            SRow("Workspace", info: "Where new chats start. Projects and their fondation.json can override it.") {
                SPicker(value: $defaultWorkspace, options: [("local", "Current checkout"), ("worktree", "New worktree")], width: 160, label: "Default workspace")
            }
            .advancedOnly()
        }
        Group {
        SSection("Snooze", info: "Choices in every snooze menu, listed soonest first. Weekdays mean the next one after today.") {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    SText(text: "Snooze options", size: 14, weight: .medium, lineHeight: 20).foregroundStyle(SettingsColors.strong(scheme))
                    SResetIcon(!snoozeJSON.isEmpty, label: "Reset snooze options to default") { snoozeJSON = "" }
                }
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(snooze.enumerated()), id: \.element.id) { i, opt in snoozeRow(i, opt) }
                }
                .padding(.top, 12)
                HStack {
                    SText(text: "Menu now: " + (sortedSnooze.map(\.label) + ["Indefinitely"]).joined(separator: " · "), size: 12, lineHeight: 18)
                        .foregroundStyle(SettingsColors.muted(scheme))
                    Spacer()
                    // MAX_SNOOZE_PRESETS = 8 : au plafond, le bouton ne fait plus rien et la limite est dite.
                    if snooze.count >= 8 {
                        SText(text: "Up to \(8) options", size: 12, lineHeight: 18).foregroundStyle(SettingsColors.muted(scheme))
                    }
                    SButton("Add option", systemImage: "plus") {
                        guard snooze.count < 8 else { return }
                        saveSnooze(snooze + [SnoozeOption(when: "after", amount: 1, unit: "days")])
                    }
                    .accessibilityHint(snooze.count >= 8 ? "Up to 8 options" : "")
                }
                .padding(.top, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        SSection("Usage limits") {
            SRow("Resume after usage limits", info: "Automatically resume chats when their usage limits reset. You can cancel auto-resume in each chat.") {
                SSwitch(isOn: $resumeAfterLimits, label: "Resume after usage limits")
            }
            SRow("Snooze until limits reset", info: "Snooze chats until their usage limits reset. Enable auto-resume to continue the agent after the reset.") {
                SSwitch(isOn: $snoozeUntilLimits, label: "Snooze until limits reset")
            }
        }
        .unwiredSetting("The daemon does not resume or snooze chats on usage limits from these switches yet.")
        SSection("Auto-settle") {
            SRow("Auto-settle merged chats", info: "Settle a chat when its pull request merges. Closed pull requests still settle automatically.") {
                SSwitch(isOn: Binding(get: { autoSettle.merged }, set: { v in
                    ProjectOverrideIndex.shared.noteWrite(["autoSettleMerged"], scopeProject)
                    Task { await autoSettle.setMerged(store, scopeProject, v) }
                }), label: "Auto-settle merged chats")
            }
            .titleExtra { SInheritance(store: store, scopeProject: scopeProject, names: ["autoSettleMerged"]) { Task { await autoSettle.load(store, scopeProject) } } }
            SRow("Auto-settle inactive chats", info: "Sidebar chats with no activity for this long settle automatically.") {
                SSwitch(isOn: Binding(get: { autoSettle.days != nil },
                                      set: { v in
                                          ProjectOverrideIndex.shared.noteWrite(["autoSettleAfterDays"], scopeProject)
                                          Task { await autoSettle.setDays(store, scopeProject, v ? AutoSettleSettings.defaultDays : nil) }
                                      }),
                        label: "Auto-settle inactive chats")
            }
            .titleExtra {
                HStack(spacing: 2) {
                    SResetIcon(scopeProject.isEmpty && autoSettle.days != AutoSettleSettings.defaultDays, label: "Reset auto-settle to default") {
                        Task { await autoSettle.setDays(store, scopeProject, AutoSettleSettings.defaultDays) }
                    }
                    SInheritance(store: store, scopeProject: scopeProject, names: ["autoSettleAfterDays"]) { Task { await autoSettle.load(store, scopeProject) } }
                }
            }
            if let days = autoSettle.days {
                SRow("Days of inactivity before auto-settle", info: "Any new activity un-settles a chat automatically.") {
                    SStepper(value: Binding(get: { days }, set: { v in Task { await autoSettle.setDays(store, scopeProject, v) } }),
                             range: 1...90, label: "days of inactivity before auto-settle")
                }
            }
            SRow("Keep chats with a PR", info: "Inactivity does not settle chats with a pull request. Merge and close still do.") {
                SSwitch(isOn: Binding(get: { autoSettle.keepPullRequests },
                                      set: { v in
                                          ProjectOverrideIndex.shared.noteWrite(["autoSettleKeepPullRequests"], scopeProject)
                                          Task { await autoSettle.setKeepPullRequests(store, scopeProject, v) }
                                      }),
                        label: "Keep chats with a PR")
            }
            .titleExtra { SInheritance(store: store, scopeProject: scopeProject, names: ["autoSettleKeepPullRequests"]) { Task { await autoSettle.load(store, scopeProject) } } }
            SAdvanced {
                SRow("Stream reasoning", info: "Show the model's reasoning while it thinks. Off: reasoning appears once the turn ends.") {
                    SSwitch(isOn: store.serverBinding(\.streamReasoning, fallback: true), label: "Stream reasoning")
                }
                SRow("Automatic checkpoints", info: "Capture a hidden Git checkpoint after every turn so it can be rolled back.") {
                    SSwitch(isOn: store.serverBinding(\.autoCaptureCheckpoints, fallback: true), label: "Automatic checkpoints")
                }
                SRow("Permission ceiling", info: "Highest permission any chat may use, whatever the project or chat asks for.") {
                    SPicker(value: Binding(
                        get: { store.settings?.maxRuntimeModeCeiling ?? "" },
                        set: { v in store.serverBinding(\.maxRuntimeModeCeiling, fallback: nil).wrappedValue = v.isEmpty ? nil : v }
                    ), options: [("", "No ceiling")] + Self.runtimeModes, width: 200, label: "Permission ceiling")
                }
                // #12: the two limits of Coordinator Mode, kept by the daemon.
                SRow("Sub-agents per chat", info: "In Coordinator Mode, sub-agents of one chat that run at once. The others wait to start.") {
                    SStepper(value: limit(\.coordinatorMaxChildren, CoordinatorMode.defaultMaxChildren),
                             range: CoordinatorMode.limitRange, label: "Sub-agents per chat")
                }
                SRow("Turns per account", info: "Turns one provider account runs at once, across every chat. The others wait for a slot.") {
                    SStepper(value: limit(\.maxTurnsPerAccount, CoordinatorMode.defaultMaxTurnsPerAccount),
                             range: CoordinatorMode.limitRange, label: "Turns per account")
                }
            }
        }
        // Section « Text generation » (modèle des titres et textes générés, Advanced ouvert).
        SSection("Text generation") {
            Color.clear.frame(height: 0)
                // Réglage du démon (thread_titles.rs) : lu à l'ouverture, renvoyé à chaque changement.
                .task(id: store.baseURL) { await loadTitleSetting() }
                // The connection is in the id: a change made during a cut is sent when it is back.
                .task(id: "\(textGenModel)|\(titleInstructions)|\(store.isConnected)") {
                    guard savedTitleSetting != nil else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    var s = TitleGenerationSetting(instructions: titleInstructions)
                    s.setSelection(textGenModel)
                    guard !Task.isCancelled, s != savedTitleSetting else { return }
                    if await store.saveTitleGenerationSetting(s) { savedTitleSetting = s }
                }
            SRow("Text generation model", info: "For chat titles and other generated text. Source control has its own setting. Text generators from Providers also appear here.") {
                HStack(spacing: 6) {
                    titleModelMenu.disabled(savedTitleSetting == nil)
                    SPicker(value: $textGenEffort, options: [("low", "low"), ("medium", "medium"), ("high", "high")], width: 80, label: textGenEffort)
                        .unwiredSetting("The title generation setting sent to the daemon has no effort.")
                }
            }
            SAdvanced {
                SStackRow(title: "Chat title instructions", info: "Appended to the prompt for new and regenerated chat titles.", accessory: {
                    SResetIcon(!titleInstructions.isEmpty, label: "Reset chat title instructions to default") { titleInstructions = "" }
                }) {
                    STextArea(placeholder: "Keep titles to a few words. Lead with the main subject.", text: $titleInstructions, height: 80, label: "Chat title instructions")
                        .disabled(savedTitleSetting == nil)
                }
                SRow("Response streaming") {
                    SPicker(value: $responseStreaming, options: [("live", "Show text as it arrives"), ("paragraph", "Show finished paragraphs"), ("turn", "Wait for the full response")], width: 224, label: "Response streaming")
                }
            }
        }
        }
        .advancedOnly()
    }

    static let runtimeModes: [(String, String)] = [
        ("supervised", "Supervised"), ("auto_accept_edits", "Auto-accept edits"), ("auto", "Auto"), ("full_access", "Full access"),
    ]
    /// Descriptions (runtimeModeConfig) affichées sous chaque mode.
    static let runtimeModeDetails: [String: String] = [
        "supervised": "Ask before commands and file changes.",
        "auto_accept_edits": "Auto-approve edits, ask before other actions.",
        "auto": "Supported providers approve routine actions; others still ask.",
        "full_access": "Allow commands and edits without prompts.",
    ]

    /// A daemon limit (#12) as a stepper value: an older daemon sends none, the default shows.
    private func limit(_ kp: WritableKeyPath<ServerSettings, Int?>, _ fallback: Int) -> Binding<Int> {
        let b = store.serverBinding(kp, fallback: nil)
        return Binding(get: { b.wrappedValue ?? fallback }, set: { b.wrappedValue = $0 })
    }

    private var defaultSelection: String {
        let inst = store.settings?.defaultProviderInstanceId ?? "claude-default"
        return defaultModel.isEmpty ? inst : "\(inst)/\(defaultModel)"
    }

    private var sortedSnooze: [SnoozeOption] {
        snooze.sorted { ($0.targetDate() ?? .distantFuture) < ($1.targetDate() ?? .distantFuture) }
    }

    private func loadTitleSetting() async {
        savedTitleSetting = nil
        guard let s = await store.waitForTitleGenerationSetting() else { return }
        textGenModel = s.selection
        titleInstructions = s.instructions
        savedTitleSetting = s
    }

    /// « Same as the thread » (défaut), « Off », ou un modèle d'un fournisseur.
    private var titleModelMenu: some View {
        let label: String = {
            switch textGenModel {
            case "": return "Same as the chat"
            case "off": return "Off"
            default:
                let parts = textGenModel.split(separator: "/", maxSplits: 1).map(String.init)
                let p = store.providers.first { $0.instanceId == parts[0] }
                if parts.count == 2 { return p?.models.first { $0.id == parts[1] }?.label ?? parts[1] }
                return p?.label ?? parts[0]
            }
        }()
        return Menu {
            Button("Same as the chat") { textGenModel = "" }
            Button("Off") { textGenModel = "off" }
            ForEach(store.providers.filter { ["claude", "codex"].contains($0.driverKind) }) { p in
                Section(p.label) {
                    ForEach(p.models) { m in Button(m.label + (p.available ? "" : " (Unavailable)")) { textGenModel = "\(p.instanceId)/\(m.id)" } }
                    if p.models.isEmpty { Button(p.label) { textGenModel = p.instanceId } }
                }
            }
        } label: {
            SCompactLabel(text: label) {
                if !textGenModel.isEmpty && textGenModel != "off" {
                    let inst = String(textGenModel.split(separator: "/", maxSplits: 1).first ?? "")
                    AgentLogo(id: store.providers.first { $0.instanceId == inst }?.logoKey ?? inst, label: label, size: 16)
                }
            }
        }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Text generation model")
    }

    private func modelMenu(selection: String, allowNone: Bool, pick: @escaping (String, String) -> Void) -> some View {
        let label: String = {
            if selection.isEmpty { return "None" }
            let parts = selection.split(separator: "/", maxSplits: 1).map(String.init)
            let p = store.providers.first { $0.instanceId == parts[0] }
            if parts.count == 2 { return p?.models.first { $0.id == parts[1] }?.label ?? parts[1] }
            return p.flatMap { pr in pr.models.first { $0.id == pr.defaultModel }?.label ?? pr.label } ?? "Default (\(parts[0]))"
        }()
        return Menu {
            if allowNone { Button("None") { pick("", "") } }
            ForEach(store.providers) { p in
                Section(p.label) {
                    ForEach(p.models) { m in Button(m.label + (p.available ? "" : " (Unavailable)")) { pick(p.instanceId, m.id) } }
                    if p.models.isEmpty { Button(p.label) { pick(p.instanceId, "") } }
                }
            }
        } label: {
            SCompactLabel(text: label) {
                if !selection.isEmpty {
                    let inst = String(selection.split(separator: "/", maxSplits: 1).first ?? "")
                    AgentLogo(id: store.providers.first { $0.instanceId == inst }?.logoKey ?? inst, label: label, size: 16)
                }
            }
        }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }

    private func snoozeRow(_ i: Int, _ opt: SnoozeOption) -> some View {
        HStack(spacing: 9) {
            SPicker(value: Binding(get: { opt.when }, set: { v in update(i) { $0.when = v } }), options: [
                ("after", "In"), ("today", "Today"), ("tomorrow", "Tomorrow"), ("monday", "Monday"), ("tuesday", "Tuesday"),
                ("wednesday", "Wednesday"), ("thursday", "Thursday"), ("friday", "Friday"), ("saturday", "Saturday"), ("sunday", "Sunday"),
            ], width: 144, label: "When")
            if opt.when == "after" {
                SStepper(value: Binding(get: { opt.amount }, set: { v in update(i) { $0.amount = v } }), range: 1...99, label: "Amount", bareButtonLabels: true)
                SPicker(value: Binding(get: { opt.unit }, set: { v in update(i) { $0.unit = v } }),
                        options: [("minutes", opt.amount == 1 ? "minute" : "minutes"), ("hours", opt.amount == 1 ? "hour" : "hours"), ("days", opt.amount == 1 ? "day" : "days")],
                        width: 144, label: "Unit")
            } else {
                HStack(spacing: 8) {
                    if opt.when == "today" || opt.when == "tomorrow" {
                        Text("at").settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                    }
                    STimeField(minutes: Binding(
                        get: { let p = opt.time.split(separator: ":").compactMap { Int($0) }; return (p.first ?? 9) * 60 + (p.count > 1 ? p[1] : 0) },
                        set: { m in update(i) { $0.time = String(format: "%02d:%02d", m / 60, m % 60) } }
                    ))
                }
                .padding(.leading, opt.when == "today" || opt.when == "tomorrow" ? -1 : 18)
            }
            Spacer(minLength: 8)
            if let d = opt.targetDate() {
                HStack(spacing: 4) {
                    Text(snoozeTitle(opt)).foregroundStyle(SettingsColors.strong(scheme))
                    Text(snoozeTime(opt, d)).foregroundStyle(SettingsColors.muted(scheme))
                }
                .settingsFont(12)
            }
            Button { saveSnooze(snooze.enumerated().filter { $0.offset != i }.map(\.element)) } label: {
                LucideIcon(name: "x", size: 16).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.leading, -1)
            .accessibilityLabel("Remove snooze option \(i + 1)")
        }
    }

    private func snoozeTitle(_ o: SnoozeOption) -> String {
        switch o.when {
        case "after": return o.label
        case "today": return "This evening"
        case "tomorrow": return "Tomorrow"
        default: return "Next week"
        }
    }

    private func snoozeTime(_ o: SnoozeOption, _ d: Date) -> String {
        let t = d.formatted(date: .omitted, time: .shortened).replacingOccurrences(of: "\u{202F}", with: " ")
        if o.when == "after" || o.when == "today" || o.when == "tomorrow" { return t }
        return d.formatted(.dateTime.weekday(.abbreviated)) + " " + t
    }

    private func timeDate(_ hm: String) -> Date {
        let p = hm.split(separator: ":").compactMap { Int($0) }
        return Calendar.current.date(bySettingHour: p.first ?? 9, minute: p.count > 1 ? p[1] : 0, second: 0, of: Date()) ?? Date()
    }

    private func update(_ i: Int, _ change: (inout SnoozeOption) -> Void) {
        var list = snooze
        guard list.indices.contains(i) else { return }
        change(&list[i])
        saveSnooze(list)
    }

    private func saveSnooze(_ list: [SnoozeOption]) { snoozeJSON = PrefJSON.encode(list) }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url {
            baseDir = (url.path as NSString).abbreviatingWithTildeInPath
        }
    }
}

// ── Browser ──

struct BrowserSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    /// Réglage du démon (`settings.agentBrowserAccess`, défaut ON), lu par fondationd à chaque tour.
    @State private var agentAccess = AgentBrowserAccessSetting()
    @State private var browser = BrowserProfiles.shared
    @AppStorage(Pref.openLinksIn) private var openLinksIn = "system"
    @AppStorage(Pref.autoShowPreview) private var autoShowPreview = true
    @AppStorage(Pref.searchEngine) private var searchEngine = "duckduckgo"
    @AppStorage(BrowserSearch.customKey) private var searchURL = ""
    @State private var removingProfile: BrowserProfile?
    @AppStorage(Pref.browserViewport) private var viewport = "fill"
    @AppStorage(Pref.browserViewportW) private var viewportW = 1280
    @AppStorage(Pref.browserViewportH) private var viewportH = 800
    @AppStorage(Pref.browserZoom) private var zoom = "1"
    @AppStorage(Pref.browserAppearance) private var browserAppearance = "system"
    @AppStorage(Pref.recordingFps) private var fps = "30"
    @AppStorage(Pref.recordKeys) private var recordKeys = true
    @AppStorage(Pref.recordMouse) private var recordMouse = true
    @State private var newProfile = ""
    @State private var addingProfile = false
    @State private var renaming: UUID?
    @State private var renameDraft = ""
    @State private var nameRefusal: BrowserProfileName.Refusal?
    @State private var importingFrom: BrowserCookieReader.Source?

    private func renameProfile(_ id: UUID) {
        do throws(BrowserProfileName.Refusal) {
            try browser.rename(id, to: renameDraft)
            renaming = nil
        } catch { nameRefusal = error }
    }

    @ViewBuilder private var nameProblem: some View {
        if let nameRefusal {
            Text(Self.words(nameRefusal)).settingsFont(12).foregroundStyle(FStyle.removed)
                .accessibilityIdentifier("fd.browser.profileName.problem")
        }
    }

    private static func words(_ refusal: BrowserProfileName.Refusal) -> String {
        switch refusal {
        case .empty: "Enter a name."
        case .characters: "This name can't be used."
        case .tooLong: "Use a shorter name."
        case .taken: "This name is already used."
        }
    }

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        SSection("Agent access") {
            SRow("Agent browser access", info: "Allow agents to use the shared browser. Projects can override it.") {
                SSwitch(isOn: Binding(get: { agentAccess.on }, set: { v in
                    ProjectOverrideIndex.shared.noteWrite(["agentBrowserAccess"], scopeProject)
                    agentAccess.set(store, scopeProject, v)
                }), label: "Agent browser access")
            }
            .titleExtra { SProvenanceButton(environment: store.shell?.environment.name ?? "This Mac", value: agentAccess.on ? "On" : "Off", builtIn: "On", isSet: agentAccess.isSet) }
        }
        .task(id: "\(store.baseURL.absoluteString)|\(scopeProject)") { await agentAccess.load(store, scopeProject) }
        // Politique gérée : « <org>'s policy does not allow importing browser cookies. »
        ManagedPolicyNote("browserCookieImport", base: store.baseURL).padding(.horizontal, 16)
        SSection("Browsing") {
            SStackRow(title: "Browser profiles", info: "Profiles separate cookies and logins. Incognito data is cleared when the app closes.", accessory: {
                Menu {
                    Button("New profile") { newProfile = ""; nameRefusal = nil; addingProfile = true }
                    Button("Blank profile") {
                        var n = 1
                        while (try? browser.add("Blank profile \(n)")) == nil { n += 1 }
                    }
                    Section("Import from") {
                        // Import de cookies (BrowserCookieImport.swift) : lu sur ce Mac, rangé dans le profil choisi.
                        let found = BrowserCookieReader.installed()
                        if found.isEmpty { Text("No supported browsers found") }
                        if !store.isConnected {
                            Button("Connect to an environment to import cookies") {}.disabled(true)
                        } else {
                            ForEach(found) { b in Button(b.name) { importingFrom = b } }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        LucideIcon(name: "plus", size: 14)
                        Text("Add profile").settingsFont(13, .medium)
                    }
                    .foregroundStyle(SettingsColors.strong(scheme))
                    .padding(.horizontal, 10).frame(height: 28).sField()
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Add profile")
                    .popover(isPresented: $addingProfile) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                STextField(placeholder: "Profile name", text: $newProfile, width: 180) { addProfile() }
                                SButton("Add", prominent: true) { addProfile() }
                            }
                            nameProblem
                        }
                        .padding(12)
                    }
            }) {
                VStack(spacing: 0) {
                    ForEach(Array(browser.profiles.enumerated()), id: \.element.id) { i, p in
                        if i > 0 { Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1) }
                        HStack(spacing: 7) {
                            Text(p.name).settingsFont(14).foregroundStyle(SettingsColors.strong(scheme))
                            if p.id == browser.defaultId {
                                Text("Default").settingsFont(12, .medium).foregroundStyle(SettingsColors.switchThumbOn)
                                    .padding(.horizontal, 4).frame(height: 18)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(SettingsColors.switchOn))
                            }
                            Spacer()
                            Menu {
                                Button("Rename \(p.name)") { renameDraft = p.name; nameRefusal = nil; renaming = p.id }
                                Button("Set as default") { browser.setDefault(p.id) }.disabled(p.id == browser.defaultId)
                                Button("Clear cookies and cache") { clearData(p) }
                                Divider()
                                Button("Remove profile and data", role: .destructive) { removingProfile = p }
                                .disabled(browser.profiles.count <= 1)
                            } label: {
                                LucideIcon(name: "ellipsis-vertical", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                                    .frame(width: 24, height: 24).contentShape(Rectangle())
                            }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                            .accessibilityLabel("\(p.name) options")
                            .popover(isPresented: Binding(get: { renaming == p.id }, set: { if !$0 { renaming = nil } })) {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        STextField(placeholder: "Profile name", text: $renameDraft, width: 180) { renameProfile(p.id) }
                                        SButton("Rename", prominent: true) { renameProfile(p.id) }
                                    }
                                    nameProblem
                                }
                                .padding(12)
                            }
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 12)
                        .frame(height: 40)
                    }
                }
                .padding(1)
                .sBorder(scheme == .dark ? Color.white.opacity(0.048) : Color.black.opacity(0.06), radius: 8)
                .padding(.top, -4)
                let lost = browser.profiles.filter(\.lostSignIns).map(\.name)
                if !lost.isEmpty {
                    HStack(spacing: 6) {
                        SMuted("Some sign-ins of \(lost.formatted(.list(type: .and))) could not be kept.")
                            .accessibilityIdentifier("fd.browser.lostSignIns")
                        Button { browser.acknowledgeLostSignIns() } label: {
                            Image(systemName: "xmark").glyphFont(10).foregroundStyle(SettingsColors.muted(scheme))
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("Dismiss")
                    }
                }
            }
            SRow("Open links in", info: "Where links in the chat and terminal open. Hold ⌘ while clicking a link to open it in your default browser either way.") {
                SPicker(value: $openLinksIn, options: [("system", "Your default browser"), ("app", "Fondation browser")], width: 160, label: "Open links in")
            }
            .titleExtra { SResetIcon(openLinksIn != "system", label: "Reset link target to default") { openLinksIn = "system" } }
            SRow("Auto-show floating preview", info: "Show the floating preview when an agent opens a browser or device unless the agent says otherwise, and when you close the right panel.") {
                SSwitch(isOn: $autoShowPreview, label: "Auto-show floating preview")
            }
            .unwiredSetting("The floating preview does not read this switch yet.")
            SRow("Search engine", info: "What the address bar searches when you type something that isn't a URL.") {
                SPicker(value: $searchEngine, options: [("duckduckgo", "DuckDuckGo"), ("google", "Google"), ("bing", "Bing"), ("kagi", "Kagi"), ("custom", "Custom")], width: 160, label: "Search engine")
            }
            if searchEngine == "custom" {
                SStackRow("Custom search URL", BrowserSearch.isValidTemplate(searchURL) ? "" : "Enter an http or https URL containing %s. Searches use DuckDuckGo until then.",
                          info: "Use %s where the search terms go.") {
                    STextField(placeholder: "https://example.com/search?q=%s", text: $searchURL, width: nil, mono: true)
                        .accessibilityLabel("Custom search URL")
                }
            }
            // Desktop : Advanced = viewport, zoom, apparence par défaut (bannière desktop absente, app native).
            SAdvanced {
                SRow("Default browser viewport", info: "Tab size for you and agents. Fill fits the panel; other sizes show the device toolbar.") {
                    HStack(spacing: 4) {
                        if viewport != "fill" {
                            SStepperField(value: $viewportW, label: "Default viewport width")
                            Text("×").settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                            SStepperField(value: $viewportH, label: "Default viewport height")
                            Button { swap(&viewportW, &viewportH); viewport = "responsive" } label: {
                                LucideIcon(name: "rotate-cw", size: 14).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 28, height: 28).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).help("Rotate")
                            .accessibilityLabel(viewportH >= viewportW ? "Rotate to landscape" : "Rotate to portrait")
                        }
                        Menu {
                            Button("Fill panel") { viewport = "fill" }
                            Button("Responsive") { viewport = "responsive" }
                            Section("Standard") {
                                ForEach(Self.viewportPresets, id: \.id) { p in
                                    Button("\(p.label)  \(p.w) × \(p.h)") { viewport = p.id; viewportW = p.w; viewportH = p.h }
                                }
                            }
                        } label: {
                            SDropdownLabel(text: viewportLabel, width: 176)
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Default browser viewport")
                    }
                }
                SRow("Default browser zoom") {
                    SPicker(value: $zoom, options: Self.zoomLevels.map { ($0, "\(Int((Double($0) ?? 1) * 100 + 0.5))%") }, width: 128, label: "Default browser zoom")
                }
                SRow("Default browser appearance", info: "The color scheme pages are told to prefer. System follows your OS setting.") {
                    SPicker(value: $browserAppearance, options: [("system", "System"), ("light", "Light"), ("dark", "Dark")], width: 160, label: "Default browser appearance")
                }
                .titleExtra { SResetIcon(browserAppearance != "system", label: "Reset default browser appearance to default") { browserAppearance = "system" } }
            }
        }
        Color.clear.frame(height: 0)
            .confirmationDialog("Remove \(removingProfile?.name ?? "")?", isPresented: Binding(get: { removingProfile != nil }, set: { if !$0 { removingProfile = nil } }), titleVisibility: .visible) {
                Button("Remove profile", role: .destructive) {
                    if let p = removingProfile { change("Could not remove \(p.name)") { try await browser.remove(p.id) } }
                    removingProfile = nil
                }
            } message: { Text("Its cookies and logins are deleted. Tabs already open in this profile stay open until you close them.") }
            .sheet(item: $importingFrom) { src in
                BrowserCookieImportSheet(store: store, source: src, onClose: { importingFrom = nil })
            }
        SSection("Recordings") {
            SRow("Browser recording frame rate", info: "Maximum recording rate. 30 fps saves CPU and storage; 60 fps is smoother.") {
                SPicker(value: $fps, options: [("30", "30 fps"), ("60", "60 fps")], width: 160, label: "Browser recording frame rate")
            }
            Group {
                SRow("Show key presses in recordings", info: "Show pressed keys and shortcuts in new recordings. Password fields are excluded.") {
                    SSwitch(isOn: $recordKeys, label: "Show key presses in recordings")
                }
                SRow("Show mouse presses in recordings") {
                    SSwitch(isOn: $recordMouse, label: "Show mouse presses in recordings")
                }
            }
            .unwiredSetting("Browser recordings capture page frames only; they draw no key or mouse overlay yet.")
        }
    }

    static let zoomLevels = [".25", ".33", ".5", ".67", ".75", ".8", ".9", "1", "1.1", "1.25", "1.5", "1.75", "2", "2.5", "3", "4", "5"]
    /// Tailles standard du bundle (main-*.js, table bE).
    static let viewportPresets: [(id: String, label: String, w: Int, h: Int)] = [
        ("iphone-se", "iPhone SE", 375, 667), ("iphone-xr", "iPhone XR", 414, 896), ("iphone-12-pro", "iPhone 12 Pro", 390, 844),
        ("iphone-14-pro-max", "iPhone 14 Pro Max", 430, 932), ("pixel-7", "Pixel 7", 412, 915), ("samsung-galaxy-s8-plus", "Samsung Galaxy S8+", 360, 740),
        ("samsung-galaxy-s20-ultra", "Samsung Galaxy S20 Ultra", 412, 915), ("ipad-mini", "iPad Mini", 768, 1024), ("ipad-air", "iPad Air", 820, 1180),
        ("ipad-pro", "iPad Pro", 1024, 1366), ("surface-pro-7", "Surface Pro 7", 912, 1368), ("surface-duo", "Surface Duo", 540, 720),
        ("galaxy-z-fold-5", "Galaxy Z Fold 5", 344, 882), ("asus-zenbook-fold", "Asus Zenbook Fold", 853, 1280),
        ("samsung-galaxy-a51-71", "Samsung Galaxy A51/71", 412, 914), ("nest-hub", "Nest Hub", 1024, 600),
    ]

    private var viewportLabel: String {
        if viewport == "fill" { return "Fill panel" }
        return Self.viewportPresets.first { $0.id == viewport }?.label ?? "Responsive"
    }

    private func addProfile() {
        do throws(BrowserProfileName.Refusal) {
            try browser.add(newProfile)
            addingProfile = false
        } catch { nameRefusal = error }
    }

    private func clearData(_ profile: BrowserProfile) {
        change("Could not clear \(profile.name)'s data") { try await browser.clear(profile.id) }
    }

    private func change(_ failure: String, _ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() } catch {
                ToastCenter.shared.show(.error, failure, description: error.localizedDescription)
            }
        }
    }
}

// ── Devices ──

struct DevicesSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.deviceHub) private var hub = true
    @AppStorage(Pref.agentDeviceAccess) private var agentAccess = true
    @AppStorage(Pref.deviceSources) private var sourcesJSON = ""
    @State private var hubInfo = false
    @State private var agentInfo = false
    @State private var hubTool = "checking"
    @State private var agentTool = "checking"
    @State private var addingSource = false
    @State private var newSource = ""

    private var sources: [String] { PrefJSON.decode(sourcesJSON, as: [String].self) ?? [] }

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        SSection("Devices", accessory: {
            SSmallButton(checkingVersions ? "Checking…" : "Check versions") { Task { await checkVersions() } }
                .disabled(checkingVersions)
        }) {
            SRow("Use devices", "Hub: \(hubTool)", info: "Open simulators and emulators in the Device panel.") {
                SSwitch(isOn: $hub, label: "Device hub")
                    .help("The Device panel uses xcrun simctl on this Mac. Install Xcode and its iOS runtimes to list simulators.")
            }
            .titleExtra { DeviceToolInfoButton(tool: "Device hub", state: hubTool, version: hubVersion) }
            SRow("Agents can use devices", "agent-device: \(agentTool)", info: "New agent sessions can open and drive these devices.") {
                SSwitch(isOn: $agentAccess, label: "Agent device access")
                    .help("Agents drive devices through Fondation's device tools (boot, screenshot, shutdown). agent-device adds taps and typing when installed.")
            }
            .titleExtra { DeviceToolInfoButton(tool: "Agent device", state: agentTool, version: agentVersion) }
        }
        SSection("Device sources", accessory: {
            SButton("Add source", systemImage: "plus", trailingIcon: "chevron-down") { newSource = ""; addingSource = true }
                .popover(isPresented: $addingSource) {
                    HStack {
                        STextField(placeholder: "ssh://user@host", text: $newSource, width: 240, mono: true) { addSource() }
                        SButton("Add", prominent: true) { addSource() }
                    }
                    .padding(12)
                }
        }) {
            SRow("Local simulators", "\(store.devices.count) found.", info: "Simulators and emulators installed on this environment's machine.") {
                SButton("Refresh", systemImage: "arrow.clockwise") { Task { await store.refreshDevices() } }
            }
            ForEach(store.devices) { d in
                SRow(d.name, "\(d.platform) · \(d.runtime) · \(d.state)") {
                    if d.state.lowercased() == "booted" {
                        SButton("Shut down") { Task { await store.shutdownDevice(d.id) } }
                    } else {
                        SButton("Boot") { Task { await store.bootDevice(d.id) } }.disabled(!d.isAvailable)
                    }
                }
            }
            ForEach(sources, id: \.self) { s in
                SRow(s) {
                    SSHDeviceSourceCheck(source: s)
                    Button { sourcesJSON = PrefJSON.encode(sources.filter { $0 != s }) } label: { Image(systemName: "trash") }
                        .buttonStyle(.plain).foregroundStyle(FStyle.removed).accessibilityLabel("Remove \(s)")
                }
            }
        }
        .task {
            await store.refreshDevices()
            await checkVersions()
        }
        .modifier(DeviceSourcesSync(store: store)) // ssh:// sources to the daemon (DeviceSourcesSync.swift)
        // Hôtes Simlock et Expo de l'environnement (SettingsDeviceHosts.swift).
        DeviceHostsSection(store: store)
            .modifier(DeviceAgentAccessSync(store: store)) // "Agents can use devices" follows the daemon's devices.agent_access
        // Bureau à distance du Mac depuis l'iPhone et l'iPad (SettingsRemoteDesktop.swift).
        RemoteDesktopSettingsSection(store: store)
    }

    @State private var checkingVersions = false
    @State private var hubVersion = ""
    @State private var agentVersion = ""

    /// « Check versions » : relit la présence et la version des outils de devices.
    private func checkVersions() async {
        checkingVersions = true
        defer { checkingVersions = false }
        hubTool = (await SettingsShell.capture("xcrun simctl help >/dev/null 2>&1 && echo ok")).output.contains("ok") ? "Installed" : "Not installed"
        hubVersion = hubTool == "Installed" ? (await SettingsShell.capture("xcodebuild -version 2>/dev/null | head -1")).output.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        agentTool = (await SettingsShell.capture("command -v agent-device")).status == 0 ? "Installed" : "Not installed"
        agentVersion = agentTool == "Installed" ? (await SettingsShell.capture("agent-device --version 2>/dev/null | head -1")).output.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    private func addSource() {
        let s = newSource.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, !sources.contains(s) else { return }
        sourcesJSON = PrefJSON.encode(sources + [s])
        addingSource = false
    }
}

// ── Scheduled tasks ──

struct ScheduledSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.confirmDelete) private var confirmDelete = true
    @State private var creating = false
    @State private var toDelete: ScheduledTask?
    @State private var editing: ScheduledTask?
    @State private var deliveries: ScheduledTask?
    /// Options KV par tâche (mode, horaire) : libellé « Daily at… », prochaine exécution.
    @State private var options: [String: MacScheduleOptions] = [:]
    /// nil : premier chargement en cours.
    @State private var loadState: String? = nil
    @State private var loadedOnce = false
    @State private var updateError: String?
    static let openThreadNotification = Notification.Name("fondation.settings.openThread")

    private var tasks: [ScheduledTask] {
        store.schedules.filter { scopeProject.isEmpty || $0.projectId == scopeProject }
    }

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        SSection("Scheduled tasks", accessory: {
            SGhostButton("New chat", icon: "plus") {
                editing = nil
                creating = true
            }
        }) {
            if let e = updateError {
                SRow("Could not update scheduled task", e)
            }
            if !loadedOnce {
                HStack(spacing: 8) { ProgressView().controlSize(.small); SMuted("Loading scheduled tasks…") }
                    .padding(.vertical, 12).accessibilityLabel("Loading scheduled tasks…")
            } else if let e = loadState, tasks.isEmpty {
                SRow("Could not load scheduled tasks: \(store.shell?.environment.name ?? "This Mac")", e)
            } else if tasks.isEmpty {
                SRow("No scheduled tasks", "No tasks match this environment and project selection.")
            }
            ForEach(tasks) { t in
                SRow(t.title, rowStatus(t)) {
                    HStack(spacing: 8) {
                        // Lien vers le thread de destination (titre du thread, sinon « Open thread »).
                        if let tid = t.lastThreadId {
                            Button { NotificationCenter.default.post(name: Self.openThreadNotification, object: tid) } label: {
                                Text(((store.shell?.activeThreads ?? []) + store.settledThreads).first { $0.id == tid }?.title ?? "Open chat")
                                    .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme)).underline().lineLimit(1)
                            }
                            .buttonStyle(.plain).frame(maxWidth: 160)
                        }
                        SSwitch(isOn: Binding(get: { t.enabled }, set: { on in
                            var c = t
                            c.enabled = on
                            Task { await setEnabled(c) }
                        }), label: "Enable \(t.title)")
                        // Menu « Actions for <titre> » : Edit, Run now (ou Deliveries pour une tâche sur webhook), Delete.
                        Menu {
                            Button("Edit") { editing = t; creating = true }
                            if isWebhook(t) {
                                Button("Deliveries") { deliveries = t }
                            } else {
                                Button("Run now") { Task { await store.runScheduleNow(t.id) } }
                            }
                            Divider()
                            Button("Delete", role: .destructive) {
                                if confirmDelete { toDelete = t } else { Task { await store.deleteSchedule(t.id) } }
                            }
                        } label: {
                            LucideIcon(name: "ellipsis", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Actions for \(t.title)")
                    }
                }
            }
        }
        .sheet(isPresented: $creating, onDismiss: { editing = nil; Task { await loadOptions() } }) {
            ScheduledTaskEditorSheet(store: store, task: editing, initialProject: scopeProject) { creating = false }
        }
        .sheet(item: $deliveries) { t in WebhookDeliveriesSheet(store: store, task: t) { deliveries = nil } }
        .confirmationDialog("Delete \"\(toDelete?.title ?? "")\"?", isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let t = toDelete { Task { await store.deleteSchedule(t.id) } }
                toDelete = nil
            }
        } message: { Text("This cannot be undone.") }
        .task { await load() }
    }

    private func isWebhook(_ t: ScheduledTask) -> Bool {
        (options[t.id]?.mode ?? (t.cronExpr == "webhook" ? "webhook" : "interval")) == "webhook"
    }

    /// « <horaire> · Paused | Listening | Next run <relatif> | Not scheduled » puis le nombre d'exécutions.
    private func rowStatus(_ t: ScheduledTask) -> String {
        let o = options[t.id]
        let state: String
        if !t.enabled { state = "Paused" }
        else if isWebhook(t) { state = "Listening" }
        else if let next = MacSchedule.nextRun(t, o) { state = "Next run \(Self.until(next))" }
        else { state = "Not scheduled" }
        let runs = t.runCount == 0 ? "" : " · \(t.runCount) run\(t.runCount == 1 ? "" : "s")"
        return "\(MacSchedule.label(t, o)) · \(state)\(runs) · \(projectName(t.projectId))"
    }

    static func until(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, Int(d.timeIntervalSince(now)))
        if s < 60 { return "in less than a minute" }
        if s < 3600 { return "in \(s / 60) min" }
        if s < 86_400 { return "in \(s / 3600) h" }
        return "in \(s / 86_400) d"
    }

    private func load() async {
        let (code, _) = await MacSchedule.request(store, "api/schedules", method: "GET")
        await store.refreshAdminData()
        loadState = (200..<300).contains(code) ? nil : "The environment did not answer."
        loadedOnce = true
        await loadOptions()
        // Captures de parité : FONDATION_SETTINGS_SHEET=schedule-new | schedule-edit | schedule-deliveries.
        switch ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] {
        case "schedule-new": editing = nil; creating = true
        case "schedule-edit": editing = tasks.first; creating = editing != nil
        case "schedule-deliveries": deliveries = tasks.first { isWebhook($0) }
        default: break
        }
    }

    private func loadOptions() async {
        for t in store.schedules {
            // Échec réseau : on garde l'option déjà affichée ; 404 : réglages par défaut.
            switch await MacScheduleOptions.load(store, t.id) {
            case .some(.some(let o)): options[t.id] = o
            case .some(.none): options[t.id] = nil
            case .none: break
            }
        }
    }

    /// La bascule échoue visiblement (« Could not update scheduled task ») et la ligne garde son état.
    private func setEnabled(_ t: ScheduledTask) async {
        let body = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(t))) ?? [:]
        let (code, data) = await MacSchedule.request(store, "api/schedules", method: "POST", json: body)
        await store.refreshAdminData()
        updateError = (200..<300).contains(code) ? nil : (String(decoding: data, as: UTF8.self).isEmpty ? "The environment did not answer." : String(decoding: data, as: UTF8.self))
    }

    private func projectName(_ id: String) -> String { store.shell?.projects.first { $0.id == id }?.name ?? id }
}

// ── Projects ──

struct ProjectAction: Codable, Hashable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var command: String
    var shortcut: String = ""
    /// fondation.json `runOnSettle` : lancée dans le worktree du fil quand il est réglé (SettingsW3Projects.swift).
    var runOnSettle: Bool? = nil
    /// fondation.json `previewUrl` : ouverte dans le navigateur de l'app quand l'action se lance (app de bureau seulement).
    var previewUrl: String? = nil
}

struct ProjectsSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.confirmDelete) private var confirmDelete = true
    @State private var actions: [ProjectAction] = []
    @State private var deleting = false
    @State private var deletingAction: ProjectAction?
    @State private var actionsReadOnly = false
    @State private var workspaceTick = 0
    @State private var pinnedProjects: [String] = UserDefaults.standard.stringArray(forKey: "fondation.sidebar.pinnedProjects") ?? []
    @UIModeSetting private var uiMode

    /// Appliquée par FondationMacApp (`sb.toggleProjectPin`) : la clé de la sidebar n'est pas écrite ici.
    static let togglePinNotification = Notification.Name("fondation.settings.toggleProjectPin")

    private var project: Project? { store.shell?.projects.first { $0.id == scopeProject } }

    var body: some View {
        // [ui-mode] Simple: Add project, the project list, and per project Name, Pin and Remove project.
        SSection("Import", gap: 28) {
            SRow("Import projects and their chats", store.shell?.environment.name ?? "") {
                SButton("Open") { importProject() }
            }
        }
        .advancedOnly()
        SSection("Projects", gap: 28) {
            SRow("Add project") {
                SButton("Choose folder") { importProject() }
            }
        }
        .simpleOnly()
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
            .padding(.bottom, -8)
        if let p = project {
            SSection("Project", info: uiMode == .advanced ? "Can't find a setting? Keep this project picked above and hop to any other settings page." : "") {
                SRow("Name", info: "The shared name for this project group in the sidebar and chat lists.") {
                    SCommitField(placeholder: p.name, value: p.name, width: 240) { v in
                        let title = v.trimmingCharacters(in: .whitespaces)
                        guard title != p.name else { return }
                        guard !title.isEmpty else { ToastCenter.shared.show(.warning, "Project title cannot be empty"); return }
                        Task {
                            let code = await store.updateProject(p.id, name: title)
                            if code == 0 || code >= 400 { ToastCenter.shared.show(.error, "Failed to rename project", description: Self.failure(code)) }
                        }
                    }
                    .accessibilityLabel("Project name")
                }
                ProjectIconRow(project: p).advancedOnly()
                SRow("Pin", info: "Pinned projects come first in project pickers.") {
                    // Lu sans écrire la clé de la sidebar ; la bascule passe par SidebarState (notification).
                    SSwitch(isOn: Binding(get: { pinnedProjects.contains(p.id) }, set: { _ in
                        NotificationCenter.default.post(name: Self.togglePinNotification, object: p.id)
                    }), label: "Pin project")
                }
                ProjectArchiveRow(project: p).advancedOnly()
                SAdvanced {
                    SRow("Default branch") {
                        SCommitField(placeholder: "main", value: p.defaultBranch ?? "", width: 240, mono: true) { v in
                            Task { await store.updateProject(p.id, defaultBranch: v) }
                        }
                    }
                    SRow("Automatically pull", info: "Keeps the default branch current when the checkout has no local changes.") {
                        SSwitch(isOn: Binding(get: { p.autoPull ?? true }, set: { v in Task { await store.updateProject(p.id, autoPull: v) } }), label: "Automatically pull")
                    }
                    SRow("Setup script", info: "Runs in new worktrees of this project.") {
                        SCommitField(placeholder: "npm install", value: p.setupScript ?? "", width: 240, mono: true) { v in
                            Task { await store.updateProject(p.id, setupScript: v) }
                        }
                    }
                }
                .advancedOnly()
            }
            Group {
            SSection("New chats") {
                SRow("Model") {
                    SPicker(value: Binding(get: { p.defaultProviderInstanceId }, set: { v in Task { await store.updateProject(p.id, defaultProviderInstanceId: v) } }),
                            options: store.providers.map { pr in (pr.instanceId, pr.models.first { m in m.id == pr.defaultModel }?.label ?? pr.label) },
                            width: 176, label: "Project model")
                }
                SRow("Workspace") {
                    SPicker(value: Binding(get: { UserDefaults.standard.string(forKey: "pref.project.workspace.\(p.id)") ?? UserDefaults.standard.string(forKey: Pref.defaultWorkspace) ?? "local" },
                                           set: { UserDefaults.standard.set($0, forKey: "pref.project.workspace.\(p.id)"); workspaceTick += 1 }),
                            options: [("local", "Current checkout"), ("worktree", "New worktree")], width: 160, label: "Project workspace")
                    .id(workspaceTick)
                }
            }
            ProjectRepositoriesSection(project: p, environmentName: store.shell?.environment.name ?? "This Mac",
                                       canBrowse: ["127.0.0.1", "localhost", "::1"].contains(store.baseURL.host ?? ""))
            ProjectCheckoutsSection(project: p, environmentName: store.shell?.environment.name ?? "This Mac", environmentId: store.shell?.environment.environmentId ?? "local")
            ProjectWorktreeLayoutSection(store: store, project: p)
            }
            .advancedOnly()
            SSection("Danger") {
                SRow("Remove checkout", "Deletes the selected machine's checkout entries and their chats.",
                     info: "Other machines and files on disk are not touched.") {
                    SButton("Remove checkout", destructive: true) { deleting = true }
                }
                .advancedOnly()
                SRow("Remove project", "Deletes the project entry and its chats. Files on disk are not touched.") {
                    SButton("Remove project", destructive: true) { deleting = true }
                }
            }
            .confirmationDialog("Remove \(p.name) from Fondation?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    let id = p.id
                    scopeProject = ""
                    Task {
                        let code = await store.deleteProject(id)
                        if code == 0 || code >= 400 { ToastCenter.shared.show(.error, "Failed to remove project", description: Self.failure(code)) }
                    }
                }
            } message: { Text("Its chats are removed from Fondation. Files on disk are kept.") }
        }
        Group {
        SSection("Actions") {
            if actionsReadOnly {
                Text("This connection cannot change project actions.")
                    .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.top, 8)
            }
            SRow("Actions", info: "Commands you run from the top bar or with a shortcut, in the project's checkout or its worktree.") {
                HStack(spacing: 8) {
                    let have = Set(actions.map(\.command))
                    let importable = project.flatMap { ProjectConfigActions.actions(in: $0.rootPath) }?.filter { !have.contains($0.command) } ?? []
                    if !importable.isEmpty {
                        Menu {
                            Section("Import from fondation.json") {
                                Text("Add actions declared by this checkout without editing them first.")
                                ForEach(importable) { a in
                                    Button("\(a.name)  \(a.command)") { actions.append(a); saveActions() }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("Import scripts").settingsFont(12, .medium)
                                LucideIcon(name: "chevron-down", size: 12)
                            }
                            .foregroundStyle(SettingsColors.strong(scheme))
                            .padding(.horizontal, 8).frame(height: 24).contentShape(Rectangle())
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Import scripts")
                    }
                    SSmallButton("Add action", icon: "plus") {
                        actions.append(ProjectAction(name: "New action", command: ""))
                        saveActions()
                    }
                    .disabled(project == nil)
                }
            }
            if actions.isEmpty {
                Text("No actions configured.").settingsFont(14).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 9)
            }
            ForEach($actions) { $a in
                HStack(spacing: 8) {
                    STextField(placeholder: "Name", text: $a.name, width: 140) { saveActions() }
                    ProjectActionBadges(action: a)
                    STextField(placeholder: "Command", text: $a.command, width: nil, mono: true) { saveActions() }
                    STextField(placeholder: "Shortcut", text: $a.shortcut, width: 90, mono: true) { saveActions() }
                    SButton("Run", systemImage: "play") { run(a) }.disabled(a.command.isEmpty)
                    Button { deletingAction = a } label: { LucideIcon(name: "trash-2", size: 16) }
                        .buttonStyle(.plain).foregroundStyle(FStyle.hex(0xF87171))
                        .accessibilityLabel("Delete action")
                }
                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, a.command.trimmingCharacters(in: .whitespaces).isEmpty ? 2 : 10)
                if a.command.trimmingCharacters(in: .whitespaces).isEmpty && a.name != "New action" {
                    Text("Command is required.").settingsFont(12).foregroundStyle(FStyle.hex(0xF87171))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.bottom, 8)
                }
            }
        }
        .padding(.bottom, -8)
        .alert(deleteActionTitle, isPresented: Binding(get: { deletingAction != nil }, set: { if !$0 { deletingAction = nil } })) {
            Button("Cancel", role: .cancel) { deletingAction = nil }
            Button("Delete action", role: .destructive) {
                if let a = deletingAction { actions.removeAll { $0.id == a.id }; saveActions() }
                deletingAction = nil
            }
        } message: { Text("This action cannot be undone.") }
        }
        .advancedOnly()
        if (store.shell?.projects ?? []).isEmpty {
            Text(uiMode == .advanced ? "Add a project from the sidebar to configure it here." : "No projects yet.")
                .settingsFont(14).foregroundStyle(SettingsColors.muted(scheme))
                .frame(height: 20)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
        VStack(spacing: 0) {
            let list = store.shell?.projects ?? []
            ForEach(Array(list.enumerated()), id: \.element.id) { i, p in
                if i > 0 { Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1).padding(.horizontal, 16) }
                Button { scopeProject = scopeProject == p.id ? "" : p.id } label: {
                    HStack(spacing: 12) {
                        ProjectIconView(projectId: p.id, name: p.name, size: 16)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(p.name).settingsFont(14, .medium).foregroundStyle(SettingsColors.strong(scheme)).frame(height: 20)
                            Text(p.rootPath).settingsFont(12).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1).truncationMode(.tail).frame(height: 16)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        LucideIcon(name: scopeProject == p.id ? "chevron-down" : "chevron-right", size: 16).foregroundStyle(SettingsColors.muted(scheme))
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 60)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 32)
        .pageInfoNote("Projects", (store.shell?.projects ?? []).isEmpty ? nil
            : uiMode == .advanced ? "Choose a project to manage its name, icon, checkouts and actions." : "Choose a project to rename, pin or remove it.")
        .task(id: scopeProject) { await loadActions() }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let now = UserDefaults.standard.stringArray(forKey: "fondation.sidebar.pinnedProjects") ?? []
            if now != pinnedProjects { pinnedProjects = now }
        }
        SSection("Editor") {
            SRow("Favorite editor", info: "Opened by Editor: Open Favorite and the Open in editor buttons.") {
                SPicker(value: store.serverBinding(\.preferredEditor, fallback: "cursor"), options: [
                    ("cursor", "Cursor"), ("code", "VS Code"), ("zed", "Zed"), ("xed", "Xcode"), ("subl", "Sublime Text"), ("idea", "IntelliJ IDEA"),
                ], label: "Favorite editor")
            }
        }
        .advancedOnly()
    }

    private func importProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        let base = UserDefaults.standard.string(forKey: Pref.addProjectBaseDir) ?? ""
        panel.directoryURL = URL(fileURLWithPath: (base.isEmpty ? "~/" : base as NSString).expandingTildeInPath)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await store.createProject(name: url.lastPathComponent, rootPath: url.path) }
    }

    private func loadActions() async {
        guard let p = project else { actions = []; return }
        let key = "project-actions.\(p.id)"
        actions = MacKV.cached(store, key, as: [ProjectAction].self) ?? []
        // 404 = aucune action ; échec réseau = la liste affichée reste.
        if let r = await MacKV.read(store, key, as: [ProjectAction].self) { actions = r ?? [] }
    }

    private func saveActions() {
        guard let p = project else { return }
        let data = (try? JSONEncoder().encode(actions)) ?? Data("[]".utf8)
        MacKV.write(store, "project-actions.\(p.id)", data)
        Task { actionsReadOnly = await store.putKVStatus("project-actions.\(p.id)", json: data) == 403 }
    }

    private var deleteActionTitle: String {
        let deleteName = deletingAction?.name ?? ""
        return "Delete action \"\(deleteName)\"?"
    }

    /// Détail des toasts d'échec projet.
    static func failure(_ code: Int) -> String {
        code == 0 ? "Could not reach the server" : code == 403 ? "This connection cannot change projects." : "The server refused the change (\(code))."
    }

    /// Lance l'action dans un terminal PTY du daemon, à la racine du projet.
    private func run(_ a: ProjectAction) {
        guard let p = project else { return }
        let tid = "action_\(UUID().uuidString.prefix(8).lowercased())"
        Task {
            await store.openTerminal(terminalId: tid, cwd: p.rootPath)
            await store.writeTerminal(terminalId: tid, input: a.command + "\n")
        }
        ProjectSettleActions.openPreview(a)
    }
}

// ── Agent browser access (daemon KV, shared with iOS) ──

/// `enableAgentBrowserAccess` (default on). The daemon reads `settings.agentBrowserAccess`, or
/// `settings.project.<id>.agentBrowserAccess` for a project override, on every turn
/// (`crates/fondation-remote/src/agent_browser.rs`); an absent key means on.
/// Older Mac builds kept the switch in UserDefaults only, where the daemon never saw it.
@MainActor @Observable
final class AgentBrowserAccessSetting {
    static let builtIn = true
    var on = AgentBrowserAccessSetting.builtIn
    /// A value is stored on the environment (global or for the project), not the built-in default.
    var isSet = false

    static func key(_ project: String) -> String {
        project.isEmpty ? "settings.agentBrowserAccess" : "settings.project.\(project).agentBrowserAccess"
    }

    /// Same values as the daemon's `parse_switch`: Bool, 0/1, "true"/"false"/"1"/"0".
    static func decode(_ data: Data) -> Bool? {
        if let b = try? JSONDecoder().decode(Bool.self, from: data) { return b }
        if let n = try? JSONDecoder().decode(Int.self, from: data) { return n != 0 }
        if let s = try? JSONDecoder().decode(String.self, from: data) {
            switch s.trimmingCharacters(in: .whitespaces) {
            case "true", "1": return true
            case "false", "0": return false
            default: return nil
            }
        }
        return nil
    }

    func load(_ store: FondationStoreViewModel, _ project: String) async {
        await migrateLegacyPref(store)
        let scopes = project.isEmpty ? [""] : ["", project]
        var value = Self.builtIn, set = false
        for scope in scopes {
            if let d = MacKV.cached(store, Self.key(scope)), let b = Self.decode(d) { value = b; set = true }
        }
        on = value; isSet = set
        value = Self.builtIn; set = false
        for scope in scopes {
            switch await MacKV.read(store, Self.key(scope)) {
            case .value(let d): if let b = Self.decode(d) { value = b; set = true }
            case .absent: break
            case .failed: return
            }
        }
        on = value; isSet = set
    }

    func set(_ store: FondationStoreViewModel, _ project: String, _ value: Bool) {
        on = value
        isSet = true
        MacKV.write(store, Self.key(project), value)
    }

    /// Copies an explicit local choice (`pref.browser.agentAccess`, written only when the user flipped
    /// the old switch) to the daemon when the global key is still absent, then deletes it (once).
    /// A value already on the daemon wins; nothing else is ever written, so an absent key stays on.
    private func migrateLegacyPref(_ store: FondationStoreViewModel) async {
        let d = UserDefaults.standard
        guard AutoSettleSettings.legacyMigrationAllowed, d.object(forKey: Pref.browserAgentAccess) != nil else { return }
        let (code, _) = await store.fetchKVStatus(Self.key(""))
        if code == 404 { MacKV.write(store, Self.key(""), d.bool(forKey: Pref.browserAgentAccess)) }
        guard code == 404 || (200..<300).contains(code) else { return } // network failure: try again later
        d.removeObject(forKey: Pref.browserAgentAccess)
    }
}

// ── Auto-settle (daemon KV, shared with iOS) ──

/// Settings > Threads > Auto-settle, stored in the daemon's KV under the keys iOS writes and the
/// daemon's ticker reads: `settings.autoSettleMerged` (Bool, default true) and
/// `settings.autoSettleAfterDays` (`"N"` days, `""` = off, absent = 7 days), or
/// `settings.project.<id>.…` for a project override (absent = inherits the global value).
@MainActor @Observable
final class AutoSettleSettings {
    /// `DEFAULT_SIDEBAR_AUTO_SETTLE_AFTER_DAYS`.
    static let defaultDays = 7

    /// Debug builds share the release app's UserDefaults domain: pointed at a test daemon
    /// (`FONDATION_DAEMON_URL`), they must not move the user's local settings there and delete them.
    static var legacyMigrationAllowed: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["FONDATION_DAEMON_URL"] == nil
            && UserDefaults.standard.string(forKey: "FONDATION_DAEMON_URL") == nil
        #else
        true
        #endif
    }

    var merged = true
    /// `sidebarAutoSettleKeepPullRequests` (default false): inactivity does not settle a thread
    /// with a pull request; merge and close still do.
    var keepPullRequests = false
    /// Inactive days, or `nil` when "Auto-settle inactive threads" is off.
    var days: Int? = AutoSettleSettings.defaultDays

    private static func key(_ base: String, _ project: String) -> String {
        project.isEmpty ? "settings.\(base)" : "settings.project.\(project).\(base)"
    }

    private static func decodeDays(_ data: Data) -> Int?? {
        if let s = try? JSONDecoder().decode(String.self, from: data) {
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return .some(nil) }
            return Double(t).map { .some(min(90, max(1, Int($0.rounded())))) }
        }
        if let n = try? JSONDecoder().decode(Double.self, from: data) { return .some(min(90, max(1, Int(n.rounded())))) }
        if (try? JSONDecoder().decode(String?.self, from: data)) == .some(nil) { return .some(nil) }
        return nil
    }

    func load(_ store: FondationStoreViewModel, _ project: String) async {
        await migrateLegacyPrefs(store)
        // MacSettingsSync.swift : cache affiché tout de suite, 404 = défaut, échec réseau = valeur gardée.
        let scopes = project.isEmpty ? [""] : ["", project]
        var mergedValue = true
        var keepValue = false
        var daysValue: Int? = Self.defaultDays
        for scope in scopes {
            if let b = MacKV.cached(store, Self.key("autoSettleMerged", scope), as: Bool.self) { mergedValue = b }
            if let b = MacKV.cached(store, Self.key("autoSettleKeepPullRequests", scope), as: Bool.self) { keepValue = b }
            if let d = MacKV.cached(store, Self.key("autoSettleAfterDays", scope)), let v = Self.decodeDays(d) { daysValue = v }
        }
        merged = mergedValue
        keepPullRequests = keepValue
        days = daysValue
        // Global first, then the project override on top (absent override = inherit).
        var failed = false
        mergedValue = true; keepValue = false; daysValue = Self.defaultDays
        for scope in scopes {
            switch await MacKV.read(store, Self.key("autoSettleMerged", scope)) {
            case .value(let d): if let b = try? JSONDecoder().decode(Bool.self, from: d) { mergedValue = b }
            case .absent: break
            case .failed: failed = true
            }
            switch await MacKV.read(store, Self.key("autoSettleKeepPullRequests", scope)) {
            case .value(let d): if let b = try? JSONDecoder().decode(Bool.self, from: d) { keepValue = b }
            case .absent: break
            case .failed: failed = true
            }
            switch await MacKV.read(store, Self.key("autoSettleAfterDays", scope)) {
            case .value(let d): if let v = Self.decodeDays(d) { daysValue = v }
            case .absent: break
            case .failed: failed = true
            }
        }
        guard !failed else { return }
        merged = mergedValue
        keepPullRequests = keepValue
        days = daysValue
    }

    func setMerged(_ store: FondationStoreViewModel, _ project: String, _ on: Bool) async {
        merged = on
        MacKV.write(store, Self.key("autoSettleMerged", project), on)
    }

    func setKeepPullRequests(_ store: FondationStoreViewModel, _ project: String, _ on: Bool) async {
        keepPullRequests = on
        MacKV.write(store, Self.key("autoSettleKeepPullRequests", project), on)
    }

    func setDays(_ store: FondationStoreViewModel, _ project: String, _ value: Int?) async {
        let clamped = value.map { min(90, max(1, $0)) }
        days = clamped
        // Same encoding as iOS (MSServerPrefs strings): "N" or "" for off.
        let raw = clamped.map(String.init) ?? ""
        MacKV.write(store, Self.key("autoSettleAfterDays", project), raw)
    }

    /// Older builds kept these settings in UserDefaults (`pref.threads.autoSettle*`), where the daemon
    /// never saw them. Copies an explicit local choice to the global KV keys when they are still
    /// absent, then deletes the local keys (once).
    private func migrateLegacyPrefs(_ store: FondationStoreViewModel) async {
        let d = UserDefaults.standard
        let keys = [Pref.autoSettleMerged, Pref.autoSettleInactive, Pref.autoSettleDays, Pref.keepThreadsWithPR]
        guard Self.legacyMigrationAllowed, keys.contains(where: { d.object(forKey: $0) != nil }) else { return }
        if d.object(forKey: Pref.autoSettleMerged) != nil, await store.fetchKV(Self.key("autoSettleMerged", "")) == nil {
            await setMerged(store, "", d.bool(forKey: Pref.autoSettleMerged))
        }
        if d.object(forKey: Pref.autoSettleInactive) != nil, await store.fetchKV(Self.key("autoSettleAfterDays", "")) == nil {
            let localDays = d.object(forKey: Pref.autoSettleDays) == nil ? Self.defaultDays : d.integer(forKey: Pref.autoSettleDays)
            await setDays(store, "", d.bool(forKey: Pref.autoSettleInactive) ? localDays : nil)
        }
        if d.object(forKey: Pref.keepThreadsWithPR) != nil, await store.fetchKV(Self.key("autoSettleKeepPullRequests", "")) == nil {
            await setKeepPullRequests(store, "", d.bool(forKey: Pref.keepThreadsWithPR))
        }
        keys.forEach { d.removeObject(forKey: $0) }
    }
}
