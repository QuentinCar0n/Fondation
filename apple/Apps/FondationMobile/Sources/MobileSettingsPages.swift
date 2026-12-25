import SwiftUI
import AVFoundation
import FondationKit

// Pages de réglages iOS, sur le modèle de l'app iOS (apps/mobile/src/features/settings/*RouteScreen.tsx).
// Une page par ligne de la liste Settings, mêmes sections, libellés, contrôles et pieds que.
// Réglages de l'appareil : @AppStorage "fondation.mobile.*". Réglages de l'environnement : ServerSettings
// (routes settings de fondationd) ou KV "settings.*", lus à l'ouverture et écrits à chaque changement.

/// Aiguillage depuis MobileSettingsPage (MobileNativeTabs.swift) : titre de la ligne vers sa page.
struct MobileSettingsDetail: View {
    @Bindable var store: FondationStoreViewModel
    let title: String

    var body: some View {
        switch title {
        // Les 6 sections et les 4 sections avancées (MobileSettingsHome.swift, plan section 3).
        case "Account": MobileSettingsAccountSection(store: store)
        case "Usage & limits": MobileUsageScreen(store: store, embedded: true)
        case "Advanced": MobileSettingsAdvancedHome(store: store)
        case "General": MobileGeneralSettings(store: store)
        case "Agents": MobileSettingsAgentsSection(store: store)
        case "Projects": MobileSettingsProjectsSection(store: store)
        case "Git & pull requests", "Browser & devices", "Automations & bots", "Data & storage":
            MobileSettingsAdvancedSection(store: store, title: title)
        // Pages existantes, joignables par leur titre (recherche, palette, liens profonds).
        case "Appearance": MobileAppearanceSettings(store: store)
        case "Chat rows": MobileThreadRowsSettings()
        case "Chat": MobileChatSettings(store: store)
        case "Navigation tabs": MobileNavigationTabsSettings()
        case "Keyboard": MobileKeyboardSettings()
        case "Voice": MobileSettingsVoice(store: store)
        case "Notifications": MobileSettingsNotifications(store: store)
        case "Providers": MobileSettingsProviders(store: store)
        case "Threads": MobileThreadsSettings(store: store).msPageChrome("Chat defaults", store: store)
        case "Scheduled tasks": MobileScheduledTasksSettings(store: store)
        case "Project settings": MobileProjectsSettings(store: store).msPageChrome("Project settings", store: store)
        case "Source control & issues": MobileSourceControlSettings(store: store).msPageChrome("Source control & issues", store: store)
        case "Worktrees": MobileWorktreesSettings(store: store).msPageChrome("Worktrees", store: store)
        case "Maintenance": MobileMaintenanceSettings(store: store).msPageChrome("Maintenance", store: store)
        case "Labs": MobileLabsSettings(store: store)
        case "Extensions": MobileExtensionsPage(store: store)
        case "About": MobileAboutSettings(store: store)
        case "Help": MobileHelpPage(store: store) // MobileHelpSettings.swift
        case "Archive": MobileArchivedThreadsScreen(store: store).navigationTitle("Archived chats")
        case "Customize": MobileSettingsAgentsSection(store: store)
        case "Skills": MobileSkillsPage(store: store)
        case "MCP servers": MobileMcpServersPage(store: store)
        case "Connectors": MobileConnectorsScreen(store: store)
        case "Memory": MobileMemorySettings(store: store)
        case "Widgets": MobileMyWidgetsScreen(store: store)
        case "Client Storage": MobileClientStorage(store: store)
        case "Database Storage": MobileDatabaseStoragePage(store: store)
        case "Crash Reports": MobileSettingsDiagnostics(store: store)
        case _ where MobileSettingsTabPage.ids.contains(title): MobileSettingsTabPage(store: store, id: title)
        default:
            if let section = MSLegacyRoutes.section(for: title) {
                MobileSettingsPage(store: store, title: section)
            } else {
                MSPage { MSNote("Nothing to configure here yet.") }
            }
        }
    }
}

/// Nom de la machine du daemon affiche le libellé de l'environnement.
@MainActor
func msHostLabel(_ store: FondationStoreViewModel) -> String {
    store.shell?.environment.hostname ?? "This Mac"
}

// MARK: - General (SettingsProjectGroupingRouteScreen.tsx)

struct MobileGeneralSettings: View {
    var store: FondationStoreViewModel? = nil
    // Language is hidden (MobilePref.hiddenControls) until the app ships another language; its stored
    // value is kept.
    /// Read by the chat list grouped by project (MobileProjectGrouping.swift).
    @AppStorage(MobilePref.projectGrouping.key) private var grouping = ProjectGrouping.default.rawValue
    @AppStorage(MobilePref.workingSection.key) private var workingSection = true
    @AppStorage("fondation.mobile.useLastProject") private var useLastProject = true
    /// Read by the composer field (MobileComposerPromptField) with a hardware keyboard.
    @AppStorage(MobilePref.enterSends.key) private var enterSends = false
    @AppStorage(Haptics.settingKey) private var haptics = true // read by `Haptics` before every vibration
    @UIModeSetting private var uiMode

    /// Section 2 General (plan, 3.1) : Appearance, Voice, Send with, Haptics. Le reste : avancé.
    var body: some View {
        MSPage {
            MSSection {
                MSLinkRow(icon: "paintbrush", label: "Appearance") {
                    MobileAppearanceSettings(store: store).msPageChrome("Appearance")
                }
                if let store {
                    MSLinkRow(icon: "mic", label: "Voice", separated: true) { MobileSettingsVoice(store: store) }
                    // Plan task 4.3: only for a daemon that lists its extensions.
                    if MobileExtensionsEntry.isShown(ExtensionCatalog.shared) {
                        MSLinkRow(icon: "square.grid.2x2", label: "Extensions", separated: true) { MobileExtensionsPage(store: store) }
                    }
                }
            }
            // Plan, 3.3 : « Send with » (iOS Return key, Mac Send shortcut), même réglage que Keyboard.
            MSSection("Send with", info: "With a hardware keyboard.") {
                MSChoiceGroup(options: [(true, "Return", "Return sends the message. Shift-Return inserts a new line."),
                                        (false, "Command-Return", "Return inserts a new line. Command-Return sends the message.")],
                              selection: enterSends) { enterSends = $0 }
            }
            MSSection("Feedback") {
                MSSwitch(label: "Haptics", hint: "Feel taps, sends, successes and errors.", isOn: $haptics)
            }
            if uiMode == .advanced {
                MSSection("Project grouping", info: "Applies when chats are grouped by project.") {
                    MSChoiceGroup(options: ProjectGrouping.options.map { ($0.id, $0.label, $0.detail) }, selection: grouping) { grouping = $0 }
                }
                MSSection("Sidebar", info: "Applies when chats are not grouped by project. Grouped, a working chat stays in its project.") {
                    MSSwitch(icon: "bolt.circle", label: "Working section", hint: "Fold working chats into a Working section. They return to the list when they need you. Off, they stay in the list with their status.", isOn: $workingSection)
                }
                MSSection("New chats") {
                    MSSwitch(icon: "square.and.pencil", label: "Use last project", hint: "Start new chats in the last project you used on this device.", isOn: $useLastProject)
                }
                MobileOpenOnLaunchSection()
                MSSection {
                    MSLinkRow(icon: "bubble.left.and.bubble.right", label: "Chat") { MobileChatSettings(store: store).msPageChrome("Chat") }
                    MSLinkRow(icon: "text.alignleft", label: "Chat rows", separated: true) { MobileThreadRowsSettings().msPageChrome("Chat rows") }
                    MSLinkRow(icon: "line.3.horizontal", label: "Navigation tabs", separated: true) { MobileNavigationTabsSettings().msPageChrome("Navigation tabs") }
                }
            }
        }
        .msPageChrome("General")
    }
}

// MARK: - Chat (SettingsFollowUpRouteScreen.tsx)

struct MobileChatSettings: View {
    var store: FondationStoreViewModel? = nil
    @AppStorage(MobileFollowUp.oldSettingKey) private var followUp = "queue"
    @AppStorage("fondation.mobile.resizeImages") private var resize = true
    @AppStorage(W4OpenThreads.key) private var openAtLastMessage = false
    @AppStorage(MobileModelPickerPrefs.style) private var modelPicker = "full"
    @AppStorage(MobileModelPickerPrefs.chipLabel) private var chipLabel = ""

    var body: some View {
        MSPage {
            MobileFollowUpSection(store: store, localFollowUp: $followUp)
            // [w4] SettingsFollowUpRouteScreen « Opening threads », lu par le fil à son ouverture.
            MSSection("Opening chats") {
                MSSwitch(label: "Open chats at your last message",
                         hint: "Show your last message at the top with the reply below it, instead of jumping to the end.",
                         isOn: $openAtLastMessage)
            }
            MSSection("Model picker") {
                MSChoiceGroup(options: [("full", "Full", "Every provider, with favorites, recent models, and all options."),
                                        ("minimal", "Minimal", "Your current, favorite, and recent models first. More models opens the rest.")],
                              selection: modelPicker) { modelPicker = $0 }
            }
            MSSection("Model label in composer") {
                MSChoiceGroup(options: [("full", "Full", "Model name and reasoning level."),
                                        ("compact", "Compact", "Model name only."),
                                        ("icon", "Icon only", "Provider logo with a small reasoning dot.")],
                              selection: MobileModelPickerPrefs.resolvedChipLabel(chipLabel)) { chipLabel = $0 }
            }
            MSSection("Attachments") {
                MSSwitch(label: "Resize image attachments", hint: "Scale attached images to at most 2000px on the longest edge. Turn off to keep original dimensions up to 10 MB; some providers reject oversized images in long chats.", isOn: $resize)
            }
        }
    }
}

// MARK: - Navigation tabs (SettingsNavigationRouteScreen.tsx, iOS : pas de réordonnancement)

struct MobileNavigationTabsSettings: View {
    /// OPTIONAL_NAVIGATION_ENTRIES, avec leurs icônes (NAVIGATION_TAB_ICONS).
    static let entries: [(id: String, icon: String)] = [("PRs", "arrow.triangle.pull"), ("Issues", "smallcircle.filled.circle"), ("Usage", "chart.bar.xaxis")]
    @AppStorage("fondation.mobile.hiddenTabs") private var hiddenRaw = ""
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }

    var body: some View {
        MSPage(spacing: 14) {
            MSSection("Navigation entries", info: "Settings always stays visible.") {
                ForEach(Array(Self.entries.enumerated()), id: \.element.id) { i, e in
                    let isHidden = hidden.contains(e.id)
                    if i > 0 { MSSeparator(icon: true) }
                    HStack(spacing: MSMetrics.rowIconGap) {
                        Group {
                            if e.id == "PRs" { FIcon(name: .pullRequests, size: 22, color: MStyle.fg, strokeScale: 0.9) } else { Image(systemName: e.icon).glyphFont(19) }
                        }
                        .frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                        .accessibilityHidden(true)
                        Text(e.id).textFont(MSType.body)
                        Spacer()
                        if isHidden { Text("Hidden").textFont(MSType.footnote).foregroundStyle(MStyle.muted) }
                        Button { toggle(e.id) } label: {
                            Image(systemName: isHidden ? "eye.slash" : "eye").glyphFont(18).frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isHidden ? "Show \(e.id)" : "Hide \(e.id)")
                    }
                    .padding(.leading, MSMetrics.hig.hPad).padding(.trailing, 6)
                    .frame(minHeight: MSMetrics.hig.minRow)
                }
            }
            MSTextButton(label: "Reset tabs") { hiddenRaw = "" }
        }
    }

    private func toggle(_ tab: String) {
        var h = hidden
        if h.contains(tab) { h.remove(tab) } else { h.insert(tab) }
        hiddenRaw = h.sorted().joined(separator: ",")
    }
}

// MARK: - Keyboard (SettingsKeyboardRouteScreen.tsx)

struct MobileKeyboardSettings: View {
    @AppStorage(MobilePref.enterSends.key) private var enterSends = false
    var body: some View {
        MSPage {
            MSSection("Return key", info: "With a hardware keyboard.") {
                MSChoiceGroup(options: [(true, "Send message", "Return sends the message. Shift-Return inserts a new line."),
                                        (false, "Insert new line", "Return inserts a new line. Command-Return sends the message.")],
                              selection: enterSends) { enterSends = $0 }
            }
        }
    }
}

// MARK: - Threads / Source control / Worktrees / Maintenance (SettingsServerControlsRouteScreen.tsx)

/// Texte quand aucun environnement connecté n'est sélectionné.
struct MSNoTarget: View {
    let projectSelected: Bool
    var body: some View {
        Text(projectSelected ? "Select a project with a checkout on a connected environment." : "Use the filter above to select a connected environment.")
            .textFont(MSType.body).foregroundStyle(MStyle.muted).padding(.horizontal, MSMetrics.hig.textInset)
    }
}

/// Réglage commun à tous les projets, affiché grisé quand un projet est filtré : dit pourquoi.
let msGlobalOnlyFooter = "Applies to every project. Clear the project filter to change it."

/// Clé KV d'un réglage d'environnement, propre au projet quand le filtre en choisit un (surcharges).
@MainActor
func msScopedKey(_ key: String) -> String {
    MSFilter.shared.projectId.map { "project.\($0).\(key)" } ?? key
}

/// `DEFAULT_SIDEBAR_AUTO_SETTLE_AFTER_DAYS`: auto-settle is on, 7 days, while the key is absent
/// (the daemon's ticker reads the same default). `""` turns it off.
let msAutoSettleDefaultDays = 7

/// Value shown while `autoSettleAfterDays` is absent: the global value for a project (its override
/// inherits it), else 7 days.
@MainActor func msAutoSettleDaysDefault(_ store: FondationStoreViewModel) async -> String {
    let fallback = String(msAutoSettleDefaultDays)
    guard MSFilter.shared.projectId != nil, let data = await store.fetchKV("settings.autoSettleAfterDays") else { return fallback }
    if let s = try? JSONDecoder().decode(String.self, from: data) { return s }
    if let n = try? JSONDecoder().decode(Int.self, from: data) { return String(n) }
    return fallback
}

/// Value shown while `autoSettleMerged` is absent: the global switch for a project, else `true`.
@MainActor func msAutoSettleMergedDefault(_ store: FondationStoreViewModel) async -> Bool {
    guard MSFilter.shared.projectId != nil, let data = await store.fetchKV("settings.autoSettleMerged") else { return true }
    return (try? JSONDecoder().decode(Bool.self, from: data)) ?? true
}

struct MobileThreadsSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @State private var filter = MSFilter.shared
    @State private var targets = MSSettingsTargets.shared

    /// Écrit une clé KV sur toutes les cibles : l'environnement connecté puis les autres.
    private func writeAll(_ key: String, _ v: some Encodable) {
        let data = (try? JSONEncoder().encode(v)) ?? Data()
        Task { await targets.writeKV(key, json: data) }
    }

    private static let workspaces: [(String, String, String?)] = [
        ("inherit", "Inherit", "Use the repository's fondation.json, or the current checkout."),
        ("local", "Current checkout", "Start new chats in the existing workspace."),
        ("worktree", "New worktree", "Give each new chat a separate checkout."),
    ]
    static let modes: [(String, String, String?)] = [
        ("supervised", "Supervised", "Ask before commands and file changes."),
        ("auto_accept_edits", "Auto-accept edits", "Auto-approve edits, ask before other actions."),
        ("auto", "Auto", "Supported providers approve routine actions; others still ask."),
        ("full_access", "Full access", "Allow commands and edits without prompts."),
    ]

    var body: some View {
        let ws = msScopedKey("defaultThreadEnvMode"), inactive = msScopedKey("autoSettleAfterDays")
        MSPage(spacing: 21) {
            if store.settings == nil {
                MSNoTarget(projectSelected: filter.projectId != nil)
            } else {
                MSManagedPolicyNotice(store: store)
                MSProjectOverridesSection(store: store, keys: ["defaultThreadEnvMode", "agentBrowserAccess", "autoSettleMerged", "autoSettleAfterDays"]) {
                    prefs.loaded = false
                    Task { await prefs.load(store, bools: [msScopedKey("agentBrowserAccess"): true, "resumeAfterLimits": false, "snoozeUntilReset": false,
                                                           msScopedKey("autoSettleMerged"): await msAutoSettleMergedDefault(store)],
                                            strings: [msScopedKey("defaultThreadEnvMode"): "inherit", msScopedKey("autoSettleAfterDays"): await msAutoSettleDaysDefault(store)]) }
                }
                MSSection("Default workspace") {
                    MSChoiceGroup(options: Self.workspaces.filter { $0.0 != "inherit" || filter.projectId == nil },
                                  selection: prefs.strings[ws] ?? "inherit") { prefs.set(store, ws, $0) }
                }
                let runtime = targets.uniform(store.settings?.defaultRuntimeMode) { $0.defaultRuntimeMode }
                MSSection("Default permissions", footer: filter.projectId != nil ? msGlobalOnlyFooter : nil, trailing: {
                    if runtime.mixed { MSMixedValuesLabel(projectSelected: filter.projectId != nil) }
                }) {
                    MSChoiceGroup(options: Self.modes, selection: runtime.value, disabled: filter.projectId != nil) { v in
                        guard var s = store.settings else { return }
                        s.defaultRuntimeMode = v
                        Task { await store.saveSettings(s); await targets.writeSettings { $0.defaultRuntimeMode = v } }
                    }
                }
                let streaming = targets.uniform(store.settings?.streamReasoning) { $0.streamReasoning }
                MSSection("Response streaming", footer: filter.projectId != nil ? msGlobalOnlyFooter : nil, trailing: {
                    if streaming.mixed { MSMixedValuesLabel(projectSelected: filter.projectId != nil) }
                }) {
                    MSChoiceGroup(options: [(false, "After the turn", "Show the answer when the agent finishes."),
                                            (true, "Finished paragraphs", "Show each paragraph or code block as it completes.")],
                                  selection: streaming.value, disabled: filter.projectId != nil) { v in
                        guard var s = store.settings else { return }
                        s.streamReasoning = v
                        Task { await store.saveSettings(s); await targets.writeSettings { $0.streamReasoning = v } }
                    }
                }
                if filter.projectId == nil { MobileTitleGenerationSection(store: store) }
                if filter.projectId == nil { MobileMainChatSection() } // #28
                if filter.projectId == nil { MobileCoordinatorLimitsSection(store: store) }
                MSSection("Preview browser") {
                    MSSwitch(icon: "globe", label: "Agent browser access", subtitle: MSManagedPolicy.shared.subtitle("agentBrowserAccess"), hint: "Allow agents to use the in-app preview browser.", isOn: prefs.bool(store, msScopedKey("agentBrowserAccess")), disabled: MSManagedPolicy.shared.locked("agentBrowserAccess"))
                }
                if filter.projectId == nil {
                    MSSection("Usage limits") {
                        // [ios-screens] ListToggleRow + uniformMobileSetting : « Mixed » quand les environnements diffèrent.
                        ForEach([("resumeAfterLimits", "Resume after usage limits", "Automatically resume chats when their usage limits reset. You can cancel auto-resume in each chat."),
                                 ("snoozeUntilReset", "Snooze until limits reset", "Snooze chats until their usage limits reset. Enable auto-resume to continue the agent after the reset.")], id: \.0) { k, label, sub in
                            let local = prefs.bool(store, k)
                            let mixed = targets.remotes.contains { targets.kvBool($0, k, default: false) != local.wrappedValue }
                            MobileScreensListToggleRow(icon: "clock", label: label, hint: sub, value: mixed ? nil : local.wrappedValue, separated: k != "resumeAfterLimits") { v in
                                local.wrappedValue = v
                                Task { await targets.writeKV(k, json: (try? JSONEncoder().encode(v)) ?? Data("false".utf8)) }
                            }
                            // "Mixed" shows a button, not the switch that hands its hint to the info button.
                            .pageInfoNote(PageInfoText.localized(label), mixed ? PageInfoText.localized(sub) : nil)
                        }
                    }
                }
                MSSection("Auto-settle") {
                    let merged = msScopedKey("autoSettleMerged")
                    MSSwitch(icon: "arrow.triangle.branch", label: "Auto-settle merged chats", isOn: Binding(
                        get: { prefs.values[merged] ?? true },
                        set: { prefs.bool(store, merged).wrappedValue = $0; writeAll(merged, $0) }))
                    MSSwitch(icon: "clock", label: "Auto-settle inactive chats", isOn: Binding(
                        get: { (prefs.strings[inactive] ?? "") != "" },
                        set: { let v = $0 ? String(msAutoSettleDefaultDays) : ""; prefs.set(store, inactive, v); writeAll(inactive, v) }), separated: true)
                    if let days = Int(prefs.strings[inactive] ?? "") {
                        MSSeparator(icon: true)
                        HStack(spacing: MSMetrics.rowIconGap) {
                            Color.clear.frame(width: MSMetrics.rowIcon, height: 1)
                            Text("Inactive days").textFont(MSType.body)
                            Spacer()
                            Stepper(value: Binding(get: { days }, set: { prefs.set(store, inactive, String(max(1, $0))); writeAll(inactive, String(max(1, $0))) }), in: 1...90) {
                                Text("\(days)").textFont(MSType.body).monospacedDigit()
                            }
                            .fixedSize()
                            // « Days before auto-settle », valeur « N day(s) ».
                            .accessibilityLabel("Days before auto-settle")
                            .accessibilityValue(days == 1 ? "1 day" : "\(days) days")
                        }
                        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
                        .frame(minHeight: MSMetrics.hig.minRow)
                    }
                }
                MSAutoSettleAcrossEnvironments(store: store, prefs: prefs)
            }
        }
        .alert("Could not save settings", isPresented: Binding(get: { targets.saveFailure != nil }, set: { if !$0 { targets.saveFailure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(targets.saveFailure ?? "") }
        .task(id: "\(filter.projectId ?? "")|\(filter.allEnvironments)") {
            await targets.load(store: store, keys: [msScopedKey("autoSettleMerged"), msScopedKey("autoSettleAfterDays"), "resumeAfterLimits", "snoozeUntilReset"])
            await store.refreshSettings()
            prefs.loaded = false
            await prefs.load(store, bools: [msScopedKey("agentBrowserAccess"): true, "resumeAfterLimits": false, "snoozeUntilReset": false,
                                            msScopedKey("autoSettleMerged"): await msAutoSettleMergedDefault(store)],
                             strings: [ws: "inherit", inactive: await msAutoSettleDaysDefault(store)])
        }
    }
}

// MARK: - Scheduled tasks (SettingsScheduledTasksRouteScreen.tsx)

struct MobileScheduledTasksSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var filter = MSFilter.shared
    @State private var editing: String?
    @State private var creating = false
    @State private var confirmDelete: ScheduledTask?
    @State private var options: [String: MSTaskOptions] = [:]
    /// Tâche webhook dont on lit les livraisons.
    @State private var deliveriesFor: String?
    /// « Loading tasks… » : la première lecture de la liste n'a pas encore répondu.
    @State private var listLoaded = false
    /// [ios-parity2] Erreur du dernier lancement par tâche (kv schedule.<id>.last_error).
    @State private var lastErrors: [String: String] = [:]

    private var tasks: [ScheduledTask] {
        store.schedules.filter { filter.projectId == nil || $0.projectId == filter.projectId }
    }

    private func loadOptions() async {
        guard store.isConnected else { return } // the options shown stay through a cut
        var map: [String: MSTaskOptions] = [:]
        for t in store.schedules {
            if let o = await MSTaskOptions.load(store, t.id) { map[t.id] = o }
        }
        options = map
        var errors: [String: String] = [:]
        for t in store.schedules { if let e = await store.scheduleLastError(t.id) { errors[t.id] = e } }
        lastErrors = errors
    }

    var body: some View {
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        lifecycle(chrome(page))
    }

    private var page: some View {
        MSPage(spacing: 17.5) {
            // Aucun environnement connecté (la copie locale du shell ne compte pas).
            if MobileReconnectRules.replacesPage(connected: store.isConnected, loaded: !store.schedules.isEmpty) {
                MSNote("Connect an environment to view and create scheduled tasks.")
            } else if let pid = filter.projectId, store.shell?.projects.contains(where: { $0.id == pid }) == false {
                // Le projet du filtre n'a de checkout sur aucun environnement connecté.
                MSNote("No environments match these filters. Change the filter above.")
            } else {
                tasksSection
            }
        }
    }

    private var tasksSection: some View {
        let rows: [(offset: Int, element: ScheduledTask)] = Array(tasks.enumerated())
        let emptyText: String = filter.projectId == nil ? "No scheduled tasks yet." : "No tasks in this project."
        return MSSection(msHostLabel(store), titleIcon: "laptopcomputer") {
            if !listLoaded && store.schedules.isEmpty {
                Text("Loading tasks…")
                    .textFont(MSType.body).foregroundStyle(MStyle.muted).padding(.horizontal, 16).padding(.vertical, 12)
            } else if tasks.isEmpty {
                Text(emptyText)
                    .textFont(MSType.body).foregroundStyle(MStyle.muted).padding(.horizontal, 16).padding(.vertical, 12)
            }
            ForEach(rows, id: \.element.id) { i, t in
                taskRow(i, t)
            }
        }
    }

    private func taskRow(_ i: Int, _ t: ScheduledTask) -> some View {
        let described: String = MSTaskText.describe(t, options[t.id])
        let subtitle: String = t.enabled ? described : "\(described) · Paused"
        return VStack(spacing: 0) {
            if i > 0 { MSSeparator() }
            HStack(alignment: .top, spacing: 4) {
                Button { editing = t.id } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t.title).textFont(MSType.body).foregroundStyle(MStyle.fg).textLines(1, large: 3)
                        Text(subtitle)
                            .textFont(MSType.footnote).foregroundStyle(MStyle.muted).textLines(2, large: 4)
                        // [ios-parity2] Échec du dernier lancement, sinon la prochaine exécution.
                        if let e = lastErrors[t.id] {
                            Text("Last run failed: \(e)").textFont(MSType.footnote).foregroundStyle(MStyle.danger).lineLimit(2)
                        } else if t.enabled, let next = MSTaskNextRun.next(t, options[t.id]) {
                            Text(MSTaskNextRun.format(next)).textFont(MSType.footnote).foregroundStyle(MStyle.muted).textLines(1, large: 3)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit \(t.title)")
                Menu { taskMenu(t) } label: {
                    Image(systemName: "ellipsis").glyphFont(17).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Actions for \(t.title)")
            }
            .padding(.leading, MSMetrics.hig.hPad).padding(.trailing, 6).padding(.vertical, MSMetrics.hig.vPad)
        }
    }

    @ViewBuilder private func taskMenu(_ t: ScheduledTask) -> some View {
        Button("Edit") { editing = t.id }
        if let tid = t.lastThreadId { Button("Open chat") { store.selectedThreadId = tid } }
        Button(t.enabled ? "Pause" : "Resume") {
            Task { report("Could not update task", await store.setScheduleEnabledReporting(t, enabled: !t.enabled)) }
        }
        if t.cronExpr != "webhook" && options[t.id]?.mode != "webhook" {
            Button("Run now") { Task { report("Could not run task", await store.runScheduleReporting(t.id)); await loadOptions() } }
        }
        else { Button("Deliveries") { deliveriesFor = t.id } }
        Button("Delete", role: .destructive) { confirmDelete = t }
    }

    /// [ios-parity2] Alert.alert(title, error) après une action refusée par l'environnement.
    private func report(_ title: String, _ failure: String?) {
        let forced = MobileThreadB2Test.on("schedule-fail") ? "The environment refused the request." : nil
        if let message = failure ?? forced { MobileThreadPRLinks.alert(title, message) }
    }

    private func chrome<V: View>(_ content: V) -> some View {
        content
            .mobileConnectionStatus(store, visible: !store.schedules.isEmpty)
            .navigationTitle("Scheduled tasks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { MSFilterMenu(store: store) }
                ToolbarItem(placement: .topBarTrailing) {
                    // Le bouton reste actif ; le formulaire dit pourquoi aucune tâche ne peut être créée.
                    Button { creating = true } label: { Image(systemName: "plus").foregroundStyle(MStyle.fg) }
                        .accessibilityLabel("New chat")
                }
            }
            .navigationDestination(isPresented: $creating) { MobileSettingsTaskEditor(store: store, task: nil).modifier(MobileHidesDock()) }
            .navigationDestination(item: $editing) { id in editorFor(id) }
            .navigationDestination(item: $deliveriesFor) { id in
                if let t = store.schedules.first(where: { $0.id == id }) {
                    MobileSettingsTaskDeliveries(store: store, task: t).modifier(MobileHidesDock())
                }
            }
    }

    private func editorFor(_ id: String) -> some View {
        let task: ScheduledTask? = store.schedules.first { $0.id == id }
        return MobileSettingsTaskEditor(store: store, task: task).modifier(MobileHidesDock())
    }

    private var confirmDeleteShown: Binding<Bool> {
        Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })
    }

    private var reloadKey: String {
        store.schedules.map(\.id).joined(separator: ",") + "|\(store.isConnected)"
    }

    private func lifecycle<V: View>(_ content: V) -> some View {
        content
            .alert("Delete task?", isPresented: confirmDeleteShown, presenting: confirmDelete) { t in
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { Task { report("Could not delete task", await store.deleteScheduleReporting(t.id)) } }
            } message: { t in Text(t.title) }
            .task(id: reloadKey) {
                if store.schedules.isEmpty { await store.refreshAdminData() }
                await loadOptions()
            }
            .onAppear { Task { await store.refreshAdminData(); listLoaded = true; await loadOptions() } }
    }
}

/// Libellés de cadence (scheduledTaskPresentation.ts).
enum MSSchedule {
    static func describe(_ t: ScheduledTask) -> String {
        if let c = t.cronExpr { return c == "webhook" ? "On webhook" : "Cron \(c)" }
        return interval(t.intervalSecs)
    }

    /// Unités semaine, jour, heure, minute, seconde, composées
    /// ("Every 1 day 2 hours"), forme courte quand l'intervalle vaut exactement une unité.
    /// Un intervalle nul n'existe pas (everyMs > 0, 1 min au moins à l'enregistrement, refusé
    /// aussi par le démon) ; une ancienne tâche à 0 ne part jamais (planificateur), d'où "Never".
    static func interval(_ secs: UInt64) -> String {
        guard secs > 0 else { return "Never" }
        let units: [(UInt64, String, String)] = [(604_800, "Every week", "week"), (86_400, "Every day", "day"),
                                                 (3_600, "Every hour", "hour"), (60, "Every minute", "minute"), (1, "Every second", "second")]
        var remaining = secs
        var parts: [String] = []
        for (size, every, unit) in units {
            let count = remaining / size
            if count == 0 { continue }
            if count == 1 && remaining == secs && remaining == size { return every }
            parts.append("\(count) \(unit)\(count == 1 ? "" : "s")")
            remaining %= size
        }
        return "Every \(parts.joined(separator: " "))"
    }
}

// MARK: - Projects (SettingsProjectOverviewRouteScreen.tsx)

struct MobileProjectsSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var filter = MSFilter.shared

    var body: some View {
        if let id = filter.projectId, let p = store.shell?.projects.first(where: { $0.id == id }) {
            MobileProjectOverview(store: store, project: p)
        } else if filter.projectId != nil {
            // [w4] Projet choisi sans checkout sur les environnements filtrés.
            MSPage { Text("This project has no checkout on the selected connected environments. Change the filter above.").textFont(MSType.body).foregroundStyle(MStyle.muted).lineSpacing(MSType.bodyLineSpacing).padding(.horizontal, MSMetrics.hig.textInset) }
        } else {
            MSPage { Text("Choose a project with the filter above to manage its name, checkouts and removal.").textFont(MSType.body).foregroundStyle(MStyle.muted).lineSpacing(MSType.bodyLineSpacing).padding(.horizontal, MSMetrics.hig.textInset) }
        }
    }
}

// MARK: - Source control & issues

/// Réponse de /api/source-control/discovery (module scm_discovery de fondationd).
struct MSSourceControlDiscovery: Decodable {
    struct Host: Decodable { let kind: String; let label: String; let available: Bool; let version: String?; let summary: String }
    struct Tracker: Decodable { let kind: String; let label: String; let summary: String }
    let sourceControlProviders: [Host]
    let issueTrackers: [Tracker]
    enum CodingKeys: String, CodingKey { case sourceControlProviders = "source_control_providers", issueTrackers = "issue_trackers" }

    static func fetch(_ base: URL) async -> MSSourceControlDiscovery? {
        var req = URLRequest(url: base.appendingPathComponent("api/source-control/discovery"))
        req.timeoutInterval = 20
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(MSSourceControlDiscovery.self, from: data)
    }
}

struct MobileSourceControlSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @State private var filter = MSFilter.shared
    @State private var discovery: MSSourceControlDiscovery?
    @State private var failed = false
    @State private var targets = MSSettingsTargets.shared
    @State private var remoteDiscoveries: [(MSRemoteTarget, MSSourceControlDiscovery)] = []

    private static let hostIcons: [String: String] = ["github": "chevron.left.forwardslash.chevron.right", "origin": "cube", "gitlab": "flame",
                                                      "gitcafe": "cup.and.saucer", "forgejo": "arrow.triangle.branch", "bitbucket": "shippingbox",
                                                      "azure": "cloud", "linear": "circle.lefthalf.filled", "jira": "square.stack.3d.up"]

    var body: some View {
        MSPage(spacing: 21) {
            MSManagedPolicyNotice(store: store)
            if filter.projectId == nil {
                if let d = discovery {
                    // « · <environnement> » dans le titre dès que plusieurs environnements sont ciblés.
                    let suffix = targets.remotes.isEmpty ? "" : " · \(msHostLabel(store))"
                    MSSection("Source control providers\(suffix)") {
                        ForEach(Array(d.sourceControlProviders.enumerated()), id: \.element.kind) { i, h in
                            if MSHostCredentials.of(h.kind) != nil {
                                MSManagedProviderRow(icon: Self.hostIcons[h.kind] ?? "arrow.triangle.branch", label: h.label, detail: h.available ? h.version : nil,
                                                     description: h.summary, ready: h.available, separated: i > 0,
                                                     toggleLabel: "Offer \(h.label) when adding or publishing a project",
                                                     isOn: prefs.bool(store, "offerHost.\(h.kind)")) {
                                    MobileSourceControlProviderPage(store: store, kind: h.kind, label: h.label, environmentLabel: msHostLabel(store))
                                }
                            } else {
                                MSProviderRow(icon: Self.hostIcons[h.kind] ?? "arrow.triangle.branch", label: h.label, detail: h.available ? h.version : nil,
                                              description: h.summary, ready: h.available, separated: i > 0,
                                              toggleLabel: "Offer \(h.label) when adding or publishing a project",
                                              isOn: prefs.bool(store, "offerHost.\(h.kind)"))
                            }
                        }
                    }
                    MSSection("Issue trackers\(suffix)") {
                        ForEach(Array(d.issueTrackers.enumerated()), id: \.element.kind) { i, t in
                            MSLinkRow(icon: Self.hostIcons[t.kind], label: t.label, value: MSTrackerCredential.summary(t.kind), separated: i > 0) {
                                MobileIssueTrackerPage(store: store, kind: t.kind, label: t.label)
                            }
                        }
                    }
                    ForEach(remoteDiscoveries, id: \.0.id) { env, rd in
                        MSSection("Source control providers · \(env.label)") {
                            ForEach(Array(rd.sourceControlProviders.enumerated()), id: \.element.kind) { i, h in
                                MSProviderRow(icon: Self.hostIcons[h.kind] ?? "arrow.triangle.branch", label: h.label, detail: h.available ? h.version : nil,
                                              description: h.summary, ready: h.available, separated: i > 0,
                                              toggleLabel: "Offer \(h.label) when adding or publishing a project",
                                              isOn: remoteOffer(env.id, h.kind))
                            }
                        }
                    }
                } else if failed {
                    MSSection("Source control providers", footer: "Could not scan this environment.") {
                        MSTextButton(label: "Scan again", fullWidth: true) { Task { await scan() } }
                    }
                } else {
                    MSNote("Checking…")
                }
            }
            MSSection("Pull requests") {
                MSSwitch(icon: "arrow.triangle.merge", label: "Remove agent credits when merging", subtitle: MSManagedPolicy.shared.subtitle("removeAgentCredits"), hint: "Remove recognized agent credits from merge and squash messages on hosts that support it, keeping human co-authors. Includes auto-merge. Excludes merge queues, stack merges, and existing commits.", isOn: prefs.bool(store, msScopedKey("removeAgentCredits")), disabled: MSManagedPolicy.shared.locked("removeAgentCredits"))
            }
            MSSection("Default branch") {
                MSSwitch(icon: "arrow.down.circle", label: "Automatically pull", subtitle: MSManagedPolicy.shared.subtitle("autoPullDefault"), hint: "Keep the default branch current when there are no local changes.", isOn: prefs.bool(store, msScopedKey("autoPullDefault")), disabled: MSManagedPolicy.shared.locked("autoPullDefault"))
            }
            MSSection("Clones", footer: filter.projectId != nil ? msGlobalOnlyFooter : nil) {
                MSSwitch(icon: "folder", label: "Clone into host folders", hint: "Clones go to github.com/owner/repo under the Add project folder, like ghq.", isOn: prefs.bool(store, "cloneHostFolders"), disabled: filter.projectId != nil)
            }
        }
        .task(id: filter.projectId) {
            prefs.loaded = false
            var bools: [String: Bool] = [msScopedKey("removeAgentCredits"): false, msScopedKey("autoPullDefault"): true, "cloneHostFolders": false]
            for k in Self.offerHostKinds { bools["offerHost.\(k)"] = k != "github" }
            await prefs.load(store, bools: bools)
            if discovery == nil { await scan() }
            await targets.load(store: store, keys: Self.offerHostKinds.map { "offerHost.\($0)" })
            var rds: [(MSRemoteTarget, MSSourceControlDiscovery)] = []
            for t in targets.remotes { if let d = await MSSourceControlDiscovery.fetch(t.url) { rds.append((t, d)) } }
            remoteDiscoveries = rds
        }
        .alert("Could not save settings", isPresented: Binding(get: { targets.saveFailure != nil }, set: { if !$0 { targets.saveFailure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(targets.saveFailure ?? "") }
    }

    private static let offerHostKinds = ["github", "origin", "gitlab", "gitcafe", "forgejo", "bitbucket", "azure"]

    /// Another environment's "Offer <host>" switch: read from and written to that environment only.
    private func remoteOffer(_ envId: String, _ kind: String) -> Binding<Bool> {
        let key = "offerHost.\(kind)"
        return Binding(get: { targets.remote(envId).map { targets.kvBool($0, key, default: kind != "github") } ?? (kind != "github") },
                       set: { v in Task { await targets.writeKV(key, json: Data((v ? "true" : "false").utf8), targetId: envId) } })
    }

    private static var scanFailedOnce = false

    private func scan() async {
        failed = false
        // Réglage de test `scan-fail` : la découverte échoue (« Could not scan this environment. »).
        // Le premier scan seulement échoue : « Scan again » relance une vraie découverte.
        let forceFail = MSTest.on("scan-fail") && !Self.scanFailedOnce
        if forceFail { Self.scanFailedOnce = true }
        discovery = forceFail ? nil : await MSSourceControlDiscovery.fetch(store.baseURL)
        failed = discovery == nil
    }
}

/// SettingsProviderRow : marque + point d'état, nom en gras, version, résumé, interrupteur.
struct MSProviderRow: View {
    let icon: String
    let label: String
    let detail: String?
    let description: String
    let ready: Bool
    let separated: Bool
    let toggleLabel: String
    @Binding var isOn: Bool
    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator(icon: true) }
            HStack(spacing: 12) {
                HStack(spacing: MSMetrics.rowIconGap) {
                    Image(systemName: icon).glyphFont(17).frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                    TextStack(spacing: 4) { // the state goes under the name at the accessibility sizes (#21)
                        Text(label).textFont(MSType.body).textLines(1, large: 3)
                        Spacer(minLength: 0)
                        Text(ready ? (detail ?? "") : "Not installed").textFont(MSType.footnote).foregroundStyle(MStyle.muted).textLines(1, large: 3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityHint(description)
                Toggle(toggleLabel, isOn: $isOn).labelsHidden().tint(MStyle.primary).accessibilityLabel(toggleLabel)
            }
            .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
            .frame(minHeight: MSMetrics.hig.minRow)
        }
    }
}

// MARK: - Worktrees

struct MobileWorktreesSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @State private var filter = MSFilter.shared
    private let submodules: [(String, String, String?)] = [
        ("inherit", "Inherit", "Use the repository's fondation.json, or initialize recursively."),
        ("recursive", "Recursive", "Initialize nested submodules too."),
        ("top-level", "Top level only", "Skip submodules declared inside other submodules."),
        ("none", "Skip", "Leave submodules empty for a setup script."),
    ]
    private let naming: [(String, String, String?)] = [
        ("static", "Static prefix", "Add your prefix to the generated branch name."),
        ("semantic", "Semantic prefix", "Let the model choose feat/, fix/, refactor/, or another prefix."),
        ("custom", "Custom instructions", "Generate the complete name with no added prefix or suffix."),
    ]

    var body: some View {
        let sub = msScopedKey("worktreeSubmodules"), mode = msScopedKey("branchNamingMode")
        let prefix = msScopedKey("branchNamePrefix"), instr = msScopedKey("branchNameInstructions")
        MSPage(spacing: 21) {
            MSManagedPolicyNotice(store: store)
            MSProjectOverridesSection(store: store, keys: ["worktreeFromRemote", "worktreeSubmodules", "branchNamingMode", "branchNamePrefix", "branchNameInstructions"]) {
                prefs.loaded = false
                Task { await prefs.load(store, bools: [msScopedKey("worktreeFromRemote"): true],
                                        strings: [msScopedKey("worktreeSubmodules"): "inherit", msScopedKey("branchNamingMode"): "static",
                                                  msScopedKey("branchNamePrefix"): "fondation/", msScopedKey("branchNameInstructions"): ""]) }
            }
            MSSection("New worktrees") {
                MSSwitch(icon: "arrow.triangle.branch", label: "Start from remote", subtitle: MSManagedPolicy.shared.subtitle("worktreeFromRemote"), hint: "Uses the latest commit of the base branch’s tracked remote branch, even if its name differs. Otherwise uses the same-named branch on origin. Uses your local branch if that remote branch is missing.", isOn: prefs.bool(store, msScopedKey("worktreeFromRemote")), disabled: MSManagedPolicy.shared.locked("worktreeFromRemote"))
            }
            MSSection("Worktree submodules") {
                MSChoiceGroup(options: submodules.filter { $0.0 != "inherit" || filter.projectId == nil }, selection: prefs.strings[sub] ?? "inherit") { prefs.set(store, sub, $0) }
            }
            MSSection("Worktree branch naming", footer: prefs.strings[mode] == "static" ? "Example: fondation/ gives fondation/add-search." : nil) {
                MSChoiceGroup(options: naming, selection: prefs.strings[mode] ?? "static") { prefs.set(store, mode, $0) }
                if prefs.strings[mode] == "static" {
                    MSSeparator()
                    TextField(mixedPrefix ? "Mixed" : "No prefix", text: mixedBinding(prefix, mixed: mixedPrefix))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .padding(.horizontal, 12).frame(minHeight: 40)
                        .msInnerField()
                        .accessibilityLabel("Branch prefix")
                        .accessibilityHint("Use fondation or fondation/ for fondation/add-search. Leave empty for no prefix.")
                        .padding(MSMetrics.innerPad)
                } else if prefs.strings[mode] == "custom" {
                    MSSeparator()
                    VStack(alignment: .leading, spacing: 0) {
                        TextField(mixedInstructions ? "Mixed. Enter instructions for all selected targets." : "Use julius/ followed by the issue ID and a short description.",
                                  text: mixedBinding(instr, mixed: mixedInstructions), axis: .vertical)
                            .lineLimit(4...8)
                            .padding(12)
                            .msInnerField()
                            .accessibilityLabel("Branch naming instructions")
                            .accessibilityHint("Append instructions to the naming prompt.")
                    }
                    .padding(MSMetrics.innerPad)
                }
            }
        }
        .task(id: filter.projectId) {
            prefs.loaded = false
            await prefs.load(store, bools: [msScopedKey("worktreeFromRemote"): true],
                             strings: [sub: "inherit", mode: "static", prefix: "fondation/", instr: ""])
            await targets.load(store: store, keys: [msScopedKey("branchNamePrefix"), msScopedKey("branchNameInstructions")])
        }
    }

    @State private var targets = MSSettingsTargets.shared
    /// Valeurs différentes entre les cibles sélectionnées (« Mixed »).
    private func mixed(_ key: String, default d: String) -> Bool {
        let local = prefs.strings[key] ?? d
        return targets.remotes.contains { targets.kvString($0, key, default: d) != local }
    }
    private var mixedPrefix: Bool { mixed(msScopedKey("branchNamePrefix"), default: "fondation/") }
    private var mixedInstructions: Bool { mixed(msScopedKey("branchNameInstructions"), default: "") }

    /// Champ vide tant que les cibles diffèrent ; une saisie s'écrit sur toutes les cibles.
    private func mixedBinding(_ key: String, mixed: Bool) -> Binding<String> {
        let local = prefs.string(store, key)
        return Binding(get: { mixed ? "" : local.wrappedValue }, set: { v in
            local.wrappedValue = v
            if !targets.remotes.isEmpty {
                Task { await targets.writeKV(key, json: (try? JSONEncoder().encode(v)) ?? Data()) }
            }
        })
    }
}

// MARK: - Maintenance

struct MobileMaintenanceSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @State private var filter = MSFilter.shared
    var body: some View {
        let projectWide = filter.projectId != nil
        MSPage(spacing: 21) {
            MSManagedPolicyNotice(store: store)
            if !projectWide {
                MSDatabaseStorageNotice(store: store)
                MSSection("Manage environments") {
                    MSLinkRow(icon: "server.rack", label: msHostLabel(store), hint: "Server and provider updates") {
                        MobileSettingsEnvironmentDetail(store: store)
                    }
                }
            }
            MSSection("Updates", footer: projectWide ? "Check provider updates and Keep awake apply to every project. Select All projects to change them." : nil) {
                MSSwitch(icon: "arrow.clockwise", label: "Check provider updates",
                         subtitle: MSManagedPolicy.shared.subtitle("checkProviderUpdates"), hint: "Check installed provider CLIs for newer versions and fetch model catalog updates. When off, new models may not appear.",
                         isOn: prefs.bool(store, "checkProviderUpdates"), disabled: projectWide || MSManagedPolicy.shared.locked("checkProviderUpdates"))
                MSSwitch(icon: "arrow.uturn.forward", label: "Resume after restart", subtitle: MSManagedPolicy.shared.subtitle("continueAfterRestart"), hint: "Resume interrupted turns after an update, crash or restart. Off: the turn shows Retry.",
                         isOn: prefs.bool(store, msScopedKey("continueAfterRestart")), separated: true, disabled: MSManagedPolicy.shared.locked("continueAfterRestart"))
                MSSwitch(icon: "bolt.circle", label: "Keep awake while agents work",
                         subtitle: MSManagedPolicy.shared.subtitle("keepAwakeWhileWorking"), hint: "Stop the computer from sleeping while agents work. Closing a laptop lid still sleeps it.",
                         isOn: Binding(get: { store.settings?.keepAwakeWhileWorking ?? false },
                                       set: { v in guard var s = store.settings else { return }; s.keepAwakeWhileWorking = v; Task { await store.saveSettings(s) } }),
                         separated: true, disabled: store.settings == nil || projectWide || MSManagedPolicy.shared.locked("keepAwakeWhileWorking"))
            }
        }
        .task(id: filter.projectId) {
            await store.refreshSettings()
            prefs.loaded = false
            await prefs.load(store, bools: ["checkProviderUpdates": true, msScopedKey("continueAfterRestart"): true])
            await MSSettingsTargets.shared.load(store: store, keys: [])
        }
    }
}

// MARK: - Labs (ThreadSettingsSections.tsx SettingsLabsRouteScreen)

struct MobileLabsSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @AppStorage("fondation.mobile.boringSidebar") private var boringSidebar = true
    /// [guest] Labs > Guest links, tenu par le démon (guest_share.rs) : couper met fin à tous les liens.
    @State private var guestLinks = false
    private let feedback: [(String, String, String?)] = [
        ("off", "Off", "Agents send no feedback to the Fondation team."),
        ("on-request", "When I ask", "When you ask, you see a short report and send it if you approve."),
        ("auto", "Automatic", "Agents also report Fondation problems they hit on their own."),
    ]
    /// [w4] Avertissement avant la première ouverture.
    @AppStorage("fondation.mobile.labsWarningAccepted") private var labsAccepted = false

    var body: some View {
        if labsAccepted { labsPage } else { W4LabsWarning { withAnimation { labsAccepted = true } } }
    }

    @ViewBuilder private var labsPage: some View {
        let host = msHostLabel(store)
        MSPage(spacing: 21) {
            MSSection("Sidebar") {
                MSSwitch(icon: "folder", label: "Group chats by project", hint: "Chats without a project first, then each project with its latest chats. Pinned chats stay on top, and Snoozed and Settled stay below.", isOn: $boringSidebar)
            }
            if store.shell != nil {
                MSSection("Beta: Chat groups", info: "Long-press a chat. Choose More → Add to group, or More → Group if already grouped. Forks and agent-started chats join automatically. Subagents stay separate.") {
                    MSSwitch(icon: "square.grid.2x2", label: host, isOn: prefs.bool(store, "threadGroupsEnabled"))
                }
                VStack(alignment: .leading, spacing: 12) {
                    MSSection("Beta: Guest links", footer: "Needs Fondation Connect. Turning it off stops every guest link.",
                              info: "Share a chat with a guest who watches it live in a browser and sends messages you approve. Needs Fondation Connect: sign in and link this machine in Sharing & access. Turning it off stops every guest link.") {
                        MSSwitch(icon: "person.badge.plus", label: host, isOn: Binding(get: { guestLinks }, set: { on in
                            guestLinks = on
                            Task { try? await store.setGuestShareEnabled(on) }
                        }))
                    }
                }
                .task { if let st = try? await store.guestShareSettings() { guestLinks = st.enabled } }
                MSSection("Beta: Fast worktree checkout", footer: "Turning it off deletes the cache.",
                          info: "On a Mac, clone new worktrees from a checkout cached in the Fondation home folder instead of writing every file. Uses Git’s normal checkout when it can’t. Turning it off deletes the cache.") {
                    MSSwitch(icon: "bolt.circle", label: host, isOn: prefs.bool(store, "fastWorktreeCheckout"))
                }
                MSSection("Beta: Background compaction",
                          info: "Prepare context while the agent works with Codex, Claude, Pi, OpenCode 1.x. In Codex tests, pauses fell from 7–8 seconds to about 20 ms. Codex requires remote compaction v2 and applies changes on the next turn.") {
                    MSSwitch(icon: "arrow.down.right.and.arrow.up.left", label: host, isOn: prefs.bool(store, "backgroundCompaction"))
                }
                MSSection("Beta: Agent feedback", footer: "Reports go to the Fondation team.",
                          info: "Reports go to the Fondation team. A report you ask for is shown to you first in a card, with an outline of recent turns. Turn on Include the conversation there to add the messages of the turns the report is about.") {
                    MSChoiceGroup(options: feedback, selection: prefs.strings["agentFeedback"] ?? "off") { prefs.set(store, "agentFeedback", $0) }
                }
            }
        }
        .task { await prefs.load(store, bools: ["threadGroupsEnabled": false, "fastWorktreeCheckout": false, "backgroundCompaction": false], strings: ["agentFeedback": "off"]) }
    }
}

// MARK: - About (SettingsAboutRouteScreen.tsx)

struct MobileAboutSettings: View {
    @Bindable var store: FondationStoreViewModel
    @UIModeSetting private var uiMode // [ui-mode]
    private var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return b.map { "\(v) (\($0))" } ?? v
    }
    var body: some View {
        MSPage(spacing: 21) {
            // [ui-mode] Simple by default; on: the full interface (FondationKit UIMode).
            MSSection("Interface", info: UIMode.toggleDetail) {
                MSSwitch(icon: "slider.horizontal.3", label: UIMode.toggleTitle, isOn: $uiMode)
            }
            MobileHelpSection(store: store) // MobileHelpSettings.swift
            MSSection("App") {
                // Plan, 3.3 : Licenses, Privacy policy, Version en mode simple ; stockage, diagnostics et
                // Labs en mode avancé (Data & storage les reprend aussi).
                if uiMode == .advanced {
                    MSLinkRow(icon: "internaldrive", label: "Client Storage") { MobileClientStorage(store: store) }
                    MSLinkRow(icon: "stethoscope", label: "Diagnostics", separated: true) { MobileSettingsDiagnostics(store: store) }
                    MSLinkRow(icon: "flask", label: "Labs", separated: true) { MobileLabsSettings(store: store).msPageChrome("Labs") }
                }
                MSLinkRow(icon: "doc.on.doc", label: "Open source licenses", separated: uiMode == .advanced) { MobileLicensesPage() }
                MSSeparator(icon: true)
                MSLegalRow(store: store)
                MSSeparator(icon: true)
                MobileWhatsNewAboutRow() // reopens the release notes (MobileWhatsNew.swift)
                MSSeparator(icon: true)
                MSRowLayout(icon: "info.circle", label: "Version", detail: version)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Version \(version)")
            }
        }
    }
}

/// « Client Storage » (SettingsClientStorageRouteScreen) : préférences gardées sur l'appareil, remise à zéro confirmée.
struct MobileClientStorage: View {
    @Bindable var store: FondationStoreViewModel
    @State private var bytes: Int?
    @State private var confirmEnv = false
    @State private var confirmAll = false
    @State private var clearing = false
    @State private var unavailable = false
    private var host: String { msHostLabel(store) }
    private var size: String { ByteCountFormatter.string(fromByteCount: Int64(bytes ?? 0), countStyle: .file) }
    var body: some View {
        MSPage(spacing: 21) {
            MSSection("Environment caches") {
                if unavailable {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").glyphFont(28).foregroundStyle(MStyle.muted)
                        Text("Storage unavailable").textFont(MSType.body)
                        Text("Client storage is temporarily unavailable. Try again after restarting the app.").textFont(MSType.footnote).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    }.frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 32)
                    .accessibilityElement(children: .combine)
                } else if bytes == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Inspecting cached data…").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    }.frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 32)
                } else if (bytes ?? 0) > 0 {
                    MSActionRow(icon: "laptopcomputer", label: host, value: size, disabled: clearing, danger: true, chevron: false) { confirmEnv = true }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle").glyphFont(28).foregroundStyle(MStyle.muted)
                        Text("No cached data").textFont(MSType.body)
                    }.frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 32)
                }
            }
            MSSection("Actions", footer: "Connections, credentials and preferences stay.") {
                MSActionRow(icon: "trash", label: bytes == nil ? "Clear caches" : "Clear \(size)", disabled: clearing || (bytes ?? 0) == 0, danger: true, chevron: false) { confirmAll = true }
            }
        }
        .msPageChrome("Client Storage")
        .alert("Clear cache for \(host)?", isPresented: $confirmEnv) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Cache", role: .destructive) { clear() }
        } message: { Text("This removes offline chats, server metadata, and cached branches for this environment. The saved connection and credentials stay intact.") }
        .alert("Clear all client caches?", isPresented: $confirmAll) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All Caches", role: .destructive) { clear() }
        } message: { Text("This removes offline data for every environment. Connections, credentials, account data, and app preferences stay intact.") }
        .task { await load() }
    }
    private func load() async {
        // Réglage de test `storage-unavailable` : le stockage client ne répond pas.
        if MSTest.on("storage-unavailable") { unavailable = true; return }
        let n = await Task.detached(priority: .utility) { msClientCacheBytes() }.value
        bytes = n
    }
    private func clear() {
        clearing = true
        Task {
            URLCache.shared.removeAllCachedResponses()
            if let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first, let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for u in items { try? FileManager.default.removeItem(at: u) }
            }
            await load(); clearing = false
        }
    }
}

/// Taille du cache client (URLCache + dossier Caches), hors thread principal.
nonisolated func msClientCacheBytes() -> Int {
    var total = URLCache.shared.currentDiskUsage
    guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
          let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL] else { return total }
    for u in files { total += (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
    return total
}

/// « Diagnostics » : processus du serveur (mêmes données que la fenêtre Diagnostics du Mac).
struct MobileDiagnosticsPage: View {
    @Bindable var store: FondationStoreViewModel
    @State private var tree: DiagProcessTree?
    @State private var loading = false
    var body: some View {
        MSPage(spacing: 21) {
            if let t = tree {
                MSSection("Server") {
                    MSRowLayout(label: "Server PID", detail: String(t.serverPid))
                    MSSeparator()
                    MSRowLayout(label: "Process count", detail: "\(t.processes.count)")
                }
                MSSection("Processes") {
                    ForEach(Array(t.processes.enumerated()), id: \.element.pid) { i, p in
                        VStack(alignment: .leading, spacing: 0) {
                            if i > 0 { MSSeparator() }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.command).textFont(14, design: .monospaced).lineLimit(1).truncationMode(.middle)
                                Text(verbatim: "PID \(p.pid) · \(String(format: "%.1f", p.cpu))% CPU · \(p.rssKb / 1024) MB").textFont(MSType.caption).foregroundStyle(MStyle.muted)
                            }
                            .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, MSMetrics.hig.vPad)
                        }
                    }
                }
            } else {
                MSNote(loading ? "Checking…" : "Connect an environment to see its processes.")
            }
        }
        .msPageChrome("Diagnostics")
        .refreshable { await load() }
        .task { await load() }
    }
    private func load() async {
        loading = true
        tree = await store.diagnosticsProcesses()
        loading = false
    }
}

/// « Open source licenses » : composants tiers de l'app iOS.
struct MSLicenseEntry: Identifiable, Hashable {
    let name: String, version: String?, license: String, sourceURL: URL?, notice: String
    var id: String { name }
}

/// Liste (SettingsOpenSourceLicensesRouteScreen.tsx) : lignes séparées, recherche en bas.
/// L'app iOS n'embarque aucun paquet tiers (FondationKit seul, sans dépendance) : liste vide.
struct MobileLicensesPage: View {
    static let entries: [MSLicenseEntry] = []
    @State private var query = ""
    private var filtered: [MSLicenseEntry] {
        Self.entries.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.license.localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if Self.entries.isEmpty {
                    Text("This build ships no third-party packages.").textFont(MSType.body).foregroundStyle(MStyle.muted)
                        .multilineTextAlignment(.center).padding(.horizontal, 24).padding(.vertical, 48)
                } else if filtered.isEmpty {
                    Text("No licenses match that search.").textFont(MSType.body).foregroundStyle(MStyle.muted)
                        .multilineTextAlignment(.center).padding(.horizontal, 24).padding(.vertical, 48)
                }
                ForEach(filtered) { e in
                    NavigationLink { MobileLicenseNotice(entry: e) } label: {
                        MSRowLayout(label: e.name, description: [e.version, e.license].compactMap { $0 }.joined(separator: " · ")) {
                            Image(systemName: "chevron.right").glyphFont(14, weight: .semibold).foregroundStyle(MStyle.muted)
                        }
                    }.buttonStyle(.plain)
                    Divider()
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(MStyle.muted)
                TextField("Search packages", text: $query).accessibilityLabel("Search open-source licenses")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(MStyle.muted) }
                        .accessibilityLabel("Clear package search")
                }
            }
            .padding(.horizontal, 16).frame(minHeight: 48)
            .mobileGlassCapsule()
            .padding(.horizontal, 20).padding(.bottom, 8)
        }
        .msPageChrome("Open source licenses")
    }
}

struct MobileLicenseNotice: View {
    let entry: MSLicenseEntry
    var body: some View {
        MSPage(spacing: 17.5) {
            VStack(alignment: .leading, spacing: 8) {
                Text(entry.name).textFont(24, weight: .bold)
                Text([entry.version, entry.license].compactMap { $0 }.joined(separator: " · ")).textFont(MSType.body).foregroundStyle(MStyle.muted)
                if let url = entry.sourceURL {
                    Link(destination: url) {
                        HStack(spacing: 8) {
                            Text("Project source").textFont(16, weight: .medium)
                            Image(systemName: "arrow.up.right").glyphFont(16, weight: .semibold)
                        }.frame(minHeight: 48)
                    }.accessibilityHint("Opens the project website")
                }
            }.padding(.horizontal, 4).frame(maxWidth: .infinity, alignment: .leading)
            Text(entry.notice).textFont(16, design: .monospaced).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                .msCard()
        }
        .msPageChrome("License notice")
    }
}

/// SettingsRow fullScreenTarget="SettingsLegal" : le document s'ouvre en modale (modalRoute).
struct MSLegalRow: View {
    @Bindable var store: FondationStoreViewModel
    @State private var open = false
    @Environment(\.openURL) private var openURL
    var body: some View {
        Button { open = true } label: {
            MSRowLayout(icon: "doc.text", label: "Legal") { MSChevron() }.contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Legal")
        .accessibilityAddTraits(.isButton)
        .fullScreenCover(isPresented: $open) {
            NavigationStack {
                MobileLegalPage()
                    .toolbar {
                        // « Close legal document » et action safari « Open legal documents in
                        // external browser ». Le document est servi par l'environnement (GET /legal de fondationd).
                        ToolbarItem(placement: .topBarLeading) {
                            Button { open = false } label: { Image(systemName: "xmark") }
                                .accessibilityLabel("Close legal document")
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { openURL(store.baseURL.appendingPathComponent("legal")) } label: { Image(systemName: "safari") }
                                .accessibilityLabel("Open legal documents in external browser")
                        }
                    }
            }
        }
    }
}

/// « Legal » : document plein écran (texte local natif).
struct MobileLegalPage: View {
    var body: some View {
        // Même politique que le Mac (FondationKit PrivacyPolicy.swift).
        MSPage(spacing: 14) {
            Text(PrivacyPolicy.summary).textFont(MSType.body).foregroundStyle(MStyle.fg)
            ForEach(PrivacyPolicy.sections) { section in
                VStack(alignment: .leading, spacing: 6) {
                    Text(section.title).textFont(MSType.body).fontWeight(.semibold).foregroundStyle(MStyle.fg)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(Array(section.paragraphs.enumerated()), id: \.offset) { _, p in
                        Text(p).textFont(MSType.body).foregroundStyle(MStyle.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("Updated \(PrivacyPolicy.updated)").textFont(MSType.body).foregroundStyle(MStyle.muted)
        }
        .msPageChrome("Legal")
    }
}

// MARK: - Archive : MobileArchivedThreadsScreen (MobileMiscArchive.swift)

/// [ios-parity2] Prochaine exécution d'une tâche.
enum MSTaskNextRun {
    /// Heure fixe (jours de la semaine, 0 = dimanche), une seule fois, ou intervalle depuis le dernier lancement.
    static func next(_ t: ScheduledTask, _ o: MSTaskOptions?, now: Date = Date()) -> Date? {
        let cal = Calendar.current
        switch o?.mode ?? (t.intervalSecs > 0 ? "interval" : "") {
        case "fixed_time":
            guard let o else { return nil }
            let hm = o.timeOfDay.split(separator: ":").compactMap { Int($0) }
            guard hm.count >= 2 else { return nil }
            for offset in 0...7 {
                guard let day = cal.date(byAdding: .day, value: offset, to: now),
                      let at = cal.date(bySettingHour: hm[0], minute: hm[1], second: 0, of: day) else { continue }
                let weekday = cal.component(.weekday, from: at) - 1
                if at > now && (o.weekdays.isEmpty || o.weekdays.contains(weekday)) { return at }
            }
            return nil
        case "once":
            guard let ms = o?.runAtMs, t.lastRunAtMs == nil else { return nil }
            return Date(timeIntervalSince1970: Double(ms) / 1000)
        case "interval":
            guard t.intervalSecs > 0 else { return nil }
            let last = t.lastRunAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? now
            return last.addingTimeInterval(Double(t.intervalSecs))
        default:
            return nil
        }
    }

    static func format(_ next: Date, now: Date = Date()) -> String {
        let remaining = next.timeIntervalSince(now)
        if remaining <= 0 { return "Next run due" }
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: next)).day ?? 0
        if days == 0 {
            if remaining < 60 { return "Next run in less than a minute" }
            let minutes = Int((remaining / 60).rounded())
            if minutes < 60 { return minutes == 1 ? "Next run in 1 minute" : "Next run in \(minutes) minutes" }
            let hours = Int((remaining / 3600).rounded())
            return hours == 1 ? "Next run in 1 hour" : "Next run in \(hours) hours"
        }
        let time = next.formatted(date: .omitted, time: .shortened)
        if days == 1 { return "Next run tomorrow at \(time)" }
        if days <= 7 { return "Next run next \(next.formatted(.dateTime.weekday(.wide))) at \(time)" }
        let sameYear = cal.component(.year, from: next) == cal.component(.year, from: now)
        let date = sameYear ? next.formatted(.dateTime.month(.abbreviated).day()) : next.formatted(.dateTime.month(.abbreviated).day().year())
        return "Next run \(date) at \(time)"
    }
}


/// Réglages > Threads > « Text generation » : modèle qui écrit les
/// titres des fils après le premier message et pour « Regenerate title ». Le démon le lit dans son KV
/// (`text_generation_model`, crates/fondation-remote/src/thread_titles.rs).
struct MobileTitleGenerationSection: View {
    let store: FondationStoreViewModel
    @State private var setting = TitleGenerationSetting()
    @State private var loaded = false

    private var options: [(String, String, String?)] {
        var out: [(String, String, String?)] = [
            ("", "Same as the chat", "The chat's provider, with a small model."),
            ("off", "Off", "Titles come from the first message."),
        ]
        for p in store.providers where ["claude", "codex"].contains(p.driverKind) {
            for m in p.models { out.append(("\(p.instanceId)/\(m.id)", m.label, p.label)) }
            if p.models.isEmpty { out.append((p.instanceId, p.label, nil)) }
        }
        return out
    }

    var body: some View {
        MSSection("Text generation", info: "Writes chat titles with your signed-in provider. A title you rename stays.") {
            MSMenuRow(icon: "textformat.abc", label: "Text generation model", options: options, selection: Binding(
                get: { setting.selection },
                set: { v in
                    let before = setting
                    setting.setSelection(v)
                    // The instructions typed on the Mac stay: only the model changes (#22).
                    Task { setting = await store.changeTitleGenerationSetting { $0.setSelection(v) } ?? before }
                }
            ))
            .disabled(!loaded || !store.isConnected)
        }
        .task(id: "\(store.baseURL.absoluteString)|\(store.isConnected)") {
            loaded = false
            guard let saved = await store.waitForTitleGenerationSetting() else { return }
            setting = saved
            loaded = true
        }
    }
}
