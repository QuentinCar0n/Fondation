import AppKit
import FondationKit
import SwiftUI

/// Commandes d'installation / mise à jour / connexion connues par type de driver.
enum ProviderRecipes {
    static func install(_ kind: String, binary: String) -> String? {
        switch kind {
        case "claude": return "npm install -g @anthropic-ai/claude-code"
        case "codex": return "npm install -g @openai/codex"
        case "acp":
            switch binary {
            case "opencode": return "npm install -g opencode-ai"
            case "gemini": return "npm install -g @google/gemini-cli"
            default: return nil
            }
        default: return nil
        }
    }

    static func update(_ kind: String, binary: String) -> String? {
        switch kind {
        case "claude": return "\(binary.isEmpty ? "claude" : binary) update"
        case "codex": return "npm install -g @openai/codex@latest"
        default: return install(kind, binary: binary).map { $0.replacingOccurrences(of: "install -g ", with: "install -g --force ") }
        }
    }

    /// Choix « Sign-in method » de T3 : liste Gemini (BE dans le bundle T3) pour le CLI Gemini, sinon méthodes du driver.
    static func signInMethods(_ kind: String, binary: String) -> [(String, String)] {
        if (binary as NSString).lastPathComponent.hasPrefix("gemini") {
            return [("oauth-personal", "Google account"), ("oauth-business", "Gemini Enterprise"), ("gemini-api-key", "Gemini API key"), ("agent-platform", "Agent Platform (Vertex AI)")]
        }
        return [("default", "Provider default"), ("subscription", "Subscription"), ("apiKey", "API key")]
    }

    static func signOut(_ kind: String, binary: String) -> String? {
        let bin = binary.isEmpty ? kind : binary
        switch kind {
        case "claude": return "\(bin) /logout"
        case "codex": return "\(bin) logout"
        default: return nil
        }
    }

    static func signIn(_ kind: String, binary: String, method: String) -> String? {
        let bin = binary.isEmpty ? kind : binary
        switch kind {
        case "claude": return method == "apiKey" ? "\(bin) setup-token" : "\(bin) /login"
        case "codex": return method == "apiKey" ? "\(bin) login --with-api-key" : "\(bin) login"
        default: return nil
        }
    }
}

struct ProvidersSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.selectedProvider) private var selectedId = ""
    @AppStorage(Pref.providerHealthInterval) private var healthInterval = 300
    @AppStorage(Pref.compactIdleThreads) private var compactIdle = "onReturn"

    @State private var configs: [ProviderInstanceConfig] = []
    @State private var registry: [ProviderInstanceConfig] = []
    @State private var lastChecked = Date()
    @State private var addingProvider = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"]?.hasPrefix("addprovider") == true
    @State private var policyInfo = false
    @State private var envVars: [EnvVar] = []
    @State private var customModels: [String] = []
    @State private var usageSources: [String] = []
    @State private var generators: [String] = []

    struct EnvVar: Codable, Hashable, Identifiable {
        var id = UUID().uuidString
        var name: String
        var value: String
    }

    private var envName: String { store.shell?.environment.name ?? "This Mac" }

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: envName, on: true)
        HStack(spacing: 4) {
            Text("Providers").font(SFont.ui(16, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
            SIconButton(icon: "plus", label: "Add provider") { addingProvider = true }
                .sheet(isPresented: $addingProvider) {
                    AddProviderSheet(
                        builtIns: configs.filter { $0.instanceId.hasSuffix("-default") },
                        registry: registry,
                        existingIds: Set(store.providers.map(\.instanceId)),
                        onAdd: { c, hex in
                            if let hex { UserDefaults.standard.set(hex, forKey: Pref.providerAccent(c.instanceId)) }
                            Task { await store.upsertProvider(c); await refresh(); selectedId = c.instanceId }
                        },
                        onCancel: { addingProvider = false })
                }
            Spacer()
            SConfirmGhost(
                title: "Update all",
                confirmTitle: "Update all providers?",
                message: "Opens Terminal and runs the update command of every installed provider CLI on this Mac:\n\n" + updateAllCommand,
                confirmLabel: "Run updates"
            ) { SettingsShell.runInTerminal(updateAllCommand) }
            SGhostButton("Checked \(relative(lastChecked))", icon: "refresh-cw") { Task { await refresh() } }
                .accessibilityLabel("Refresh provider status Checked \(relative(lastChecked))")
        }
        .frame(height: 28)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.top, 1)
        .padding(.bottom, 10)
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ForEach(store.providers) { p in providerRow(p) }
                Button { addingProvider = true } label: {
                    HStack(spacing: 8) {
                        LucideIcon(name: "plus", size: 16)
                        Text("Add provider").font(SFont.ui(14))
                        Spacer()
                    }
                    .foregroundStyle(SettingsColors.muted(scheme))
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }
            .frame(width: 271)
            .background(scheme == .dark ? Color.white.opacity(0.012) : Color.black.opacity(0.012))
            Rectangle().fill(SettingsColors.divider(scheme)).frame(width: 1)
            SPaneScroll {
                if let p = selected { providerDetail(p) }
            }
        }
        .frame(height: 702)
        .padding(1)
        .background(SettingsColors.card(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .sBorder(SettingsColors.cardBorder(scheme), radius: 12)
        .padding(.bottom, 32)
        if let p = selected {
            SSection("Usage providers", accessory: {
                HStack(spacing: 8) {
                    SSmallButton("Add hub", icon: "plus") { usageSources.append("hub:") }
                    SSmallButton("Add HTTP source", icon: "plus") { usageSources.append("https://") }
                }
            }) {
                if usageSources.isEmpty {
                    SText(text: "No usage sources configured.", size: 14, weight: .medium, lineHeight: 20).foregroundStyle(SettingsColors.strong(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 12)
                }
                ForEach(usageSources.indices, id: \.self) { i in
                    listField($usageSources, i, placeholder: "https://usage.example.com") { saveList("provider-usage.\(p.instanceId)", usageSources) }
                }
            }
            SSection("Text generators", accessory: {
                SSmallButton("Add generator", icon: "plus") { generators.append("") }
            }) {
                if generators.isEmpty { SRow("No text generators yet", "Add a model API to write thread titles, commit messages, and other short text without starting a coding agent.") }
                ForEach(generators.indices, id: \.self) { i in
                    listField($generators, i, placeholder: "\(p.instanceId)/model-id") { saveList("provider-generators.\(p.instanceId)", generators) }
                }
            }
        }
        SSection("Advanced") {
            SRow("Health check interval", "Refresh provider status, versions, and models in the background. Set to 0 to disable.") {
                HStack(spacing: 8) {
                    Button { policyInfo.toggle() } label: { Image(systemName: "info.circle") }
                        .buttonStyle(.plain).accessibilityLabel("Background policy details")
                        .popover(isPresented: $policyInfo) {
                            Text("Checks pause while the Mac is locked, idle or in Low Power Mode (Maintenance > Background activity).")
                                .font(.system(size: 12.5)).padding(12).frame(width: 260)
                        }
                    SStepper(value: $healthInterval, range: 0...3600, step: 30, label: "provider health check interval", unit: "seconds")
                }
            }
            SRow("Compact idle threads", "When to compact an idle Claude thread over 200,000 tokens: after you return, just before its prompt cache expires, or never. Each Claude provider can override this.") {
                SPicker(value: $compactIdle, options: [("onReturn", "When you return"), ("afterHour", "After 1 hour idle"), ("never", "Never")], label: "Compact idle threads")
            }
        }
        Color.clear.frame(height: 1).task { await refresh() }
            .task(id: healthInterval) {
                while !Task.isCancelled, healthInterval > 0 {
                    try? await Task.sleep(for: .seconds(max(30, healthInterval)))
                    if Task.isCancelled { break }
                    await refresh()
                }
            }
    }

    private var selected: ProviderInstanceStatus? {
        store.providers.first(where: { $0.instanceId == selectedId }) ?? store.providers.first
    }

    private func config(for p: ProviderInstanceStatus) -> ProviderInstanceConfig {
        configs.first(where: { $0.instanceId == p.instanceId })
            ?? ProviderInstanceConfig(instanceId: p.instanceId, label: p.label, driverKind: p.driverKind, binaryPath: nil, args: [], defaultModel: p.defaultModel, enabled: true)
    }

    private var updateAllCommand: String {
        let cmds = store.providers.filter(\.available).compactMap { p -> String? in
            ProviderRecipes.update(p.driverKind, binary: config(for: p).binaryPath ?? "")
        }
        return cmds.isEmpty ? "echo 'No updatable provider CLI found.'" : Array(Set(cmds)).sorted().joined(separator: " && ")
    }

    private func providerRow(_ p: ProviderInstanceStatus) -> some View {
        let cfg = config(for: p)
        let isSel = selected?.instanceId == p.instanceId
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                Button { selectedId = p.instanceId } label: {
                HStack(alignment: .top, spacing: 14) {
                AgentLogo(id: p.driverKind, label: p.label, size: 16).frame(width: 16, height: 16).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(cfg.label.isEmpty ? p.label : cfg.label).font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1).layoutPriority(1)
                        if let v = p.version?.split(separator: " ").first { Text("v\(v)").font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme)) }
                    }
                    .frame(height: 20)
                    HStack(alignment: .top, spacing: 6) {
                        Circle().fill(p.available ? T3.hex(0x00C950) : T3.hex(0xFB2C36)).frame(width: 6, height: 6).padding(.top, 5)
                        Text(p.available ? "Installed · \(p.models.count) models" : "Not found · Could not start \(p.label) CLI (`\(cfg.binaryPath ?? p.driverKind)`). Check the binary path below.")
                            .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme).opacity(0.8)).lineLimit(2).lineSpacing(3)
                    }
                }
                Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Select \(p.label)")
                SSwitch(isOn: Binding(get: { cfg.enabled }, set: { on in
                    var c = cfg
                    c.enabled = on
                    Task { await store.upsertProvider(c); await refresh() }
                }), label: "Enable \(p.label)")
                .padding(.top, 21)
            }
            .padding(.leading, 18)
            .padding(.trailing, 18)
            .padding(.top, 12)
            .frame(height: 82, alignment: .top)
            .background(isSel ? (scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.04)) : .clear)
            Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1)
        }
        .contentShape(Rectangle())
        .onTapGesture { selectedId = p.instanceId }
    }

    @ViewBuilder
    private func providerDetail(_ p: ProviderInstanceStatus) -> some View {
        let cfg = config(for: p)
        let binary = cfg.binaryPath ?? ""
        SSection(cfg.label.isEmpty ? p.label : cfg.label, gap: 24, icon: AnyView(AgentLogo(id: p.driverKind, label: p.label, size: 16)), accessory: {
            HStack(spacing: 4) {
            if !p.instanceId.hasSuffix("-default") {
                SConfirmGhost(
                    title: "", icon: "trash-2",
                    // T3 (An) : « Remove the <provider> provider instance? » + texte sur les réglages ; libellé AX « Delete instance <id> ».
                    confirmTitle: "Remove the \(cfg.label.isEmpty ? p.label : cfg.label) provider instance?",
                    message: "Its saved settings, including any custom binary path, will be removed.",
                    confirmLabel: "Remove",
                    axLabel: "Delete instance \(p.instanceId)"
                ) {
                    Task {
                        await store.deleteProvider(p.instanceId)
                        await store.deleteKV("provider-env.\(p.instanceId)")
                        await store.deleteKV("provider-models.\(p.instanceId)")
                        await refresh()
                    }
                }
            }
            SConfirmGhost(
                title: "", icon: "undo",
                confirmTitle: "Reset \(p.label) provider settings to default?",
                message: "Removes the saved configuration (binary path, arguments, label). Built-in providers come back with their defaults when the daemon restarts.",
                confirmLabel: "Reset",
                axLabel: "Reset \(p.label) provider settings to default"
            ) {
                Task {
                    await store.deleteProvider(p.instanceId)
                    await store.deleteKV("provider-env.\(p.instanceId)")
                    await store.deleteKV("provider-models.\(p.instanceId)")
                    await refresh()
                }
            }
            }
        }) {
            VStack(alignment: .leading, spacing: 4) {
                SText(text: "Status", size: 14, weight: .medium, lineHeight: 20).foregroundStyle(SettingsColors.strong(scheme))
                HStack(spacing: 6) {
                    Circle().fill(p.available ? T3.hex(0x00C950) : T3.hex(0xFB2C36)).frame(width: 6, height: 6)
                    Text(p.available ? "Installed\(p.version.map { " · v\($0)" } ?? "")" : "Not found").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                }
                .frame(height: 16)
                if !p.available {
                    SText(text: "· Could not start \(p.label) CLI (`\(binary.isEmpty ? p.driverKind : binary)`). Check Settings → Providers → \(p.label) → Binary path on the server. Installing a desktop app may not add it to PATH.", size: 12, lineHeight: 16)
                        .foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
                    SSmallButton("Retry", icon: "refresh-cw") { Task { await refresh() } }
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 12)
            SRow("Display name") {
                HStack(spacing: 8) {
                    SProviderAccentButton(
                        hasAccent: UserDefaults.standard.string(forKey: Pref.providerAccent(p.instanceId)) != nil,
                        color: Binding(
                            get: { accent(p.instanceId) },
                            set: { c in UserDefaults.standard.set(hexString(c), forKey: Pref.providerAccent(p.instanceId)) }
                        ),
                        label: "Add accent color for \(p.label)"
                    )
                    SCommitField(placeholder: p.label, value: cfg.label, width: 222) { v in
                        var c = cfg
                        c.label = v.isEmpty ? p.label : v
                        Task { await store.upsertProvider(c); await refresh() }
                    }
                }
            }
            SRow("Usage access", "Reads its session history.") {
                SSwitch(isOn: Binding(
                    get: { UserDefaults.standard.object(forKey: Pref.providerUsageAccess(p.instanceId)) as? Bool ?? true },
                    set: { UserDefaults.standard.set($0, forKey: Pref.providerUsageAccess(p.instanceId)) }
                ), label: "Usage access for \(p.label)")
            }
        }
        SSection("Setup", gap: 24) {
            SRow("Environment", "Device that runs this provider.") { Text(envName).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)) }
            SRow("Runtime", p.available ? "Install and manage \(p.label). Installed." : "Install and manage \(p.label). Not installed.") {
                if let cmd = p.available ? ProviderRecipes.update(p.driverKind, binary: binary) : ProviderRecipes.install(p.driverKind, binary: binary) {
                    SConfirmButton(
                        title: p.available ? "Update now" : "Install \(p.label)",
                        systemImage: p.available ? "arrow.down.circle" : "square.and.arrow.down",
                        prominent: !p.available,
                        confirmTitle: p.available ? "Update \(p.label)?" : "Install \(p.label) on this Mac?",
                        message: "Opens Terminal and runs:\n\n\(cmd)\n\nThis changes software installed on this machine.",
                        confirmLabel: p.available ? "Update" : "Install"
                    ) { SettingsShell.runInTerminal(cmd) }
                    if p.available, let re = ProviderRecipes.install(p.driverKind, binary: binary) {
                        SConfirmButton(
                            title: "Reinstall", systemImage: "arrow.clockwise", prominent: false,
                            confirmTitle: "Reinstall \(p.label)?",
                            message: "Opens Terminal and runs:\n\n\(re)\n\nThis changes software installed on this machine.",
                            confirmLabel: "Reinstall"
                        ) { SettingsShell.runInTerminal(re) }
                    }
                    if p.available {
                        SSmallButton("Copy update command", icon: "copy") { SettingsShell.copy(cmd) }
                    }
                } else {
                    SMuted("No installer known for this driver.")
                }
            }
            SRow("Account", "Sign in on \(envName).") {
                HStack(spacing: 8) {
                    AccountEmailToggle(driverKind: p.driverKind)
                    SPicker(value: Binding(
                        get: { UserDefaults.standard.string(forKey: Pref.providerSignIn(p.instanceId)) ?? ProviderRecipes.signInMethods(p.driverKind, binary: binary)[0].0 },
                        set: { UserDefaults.standard.set($0, forKey: Pref.providerSignIn(p.instanceId)) }
                    ), options: ProviderRecipes.signInMethods(p.driverKind, binary: binary), width: 200, label: "Sign-in method")
                    if let cmd = ProviderRecipes.signIn(p.driverKind, binary: binary, method: UserDefaults.standard.string(forKey: Pref.providerSignIn(p.instanceId)) ?? "default") {
                        SConfirmButton(
                            title: "Sign in", confirmTitle: "Sign in to \(p.label)?",
                            message: "Opens Terminal and runs:\n\n\(cmd)", confirmLabel: "Open Terminal"
                        ) { SettingsShell.runInTerminal(cmd) }
                        // T3 : Sign out / Change account / Copy sign-in link (ici la commande du CLI).
                        if let out = ProviderRecipes.signOut(p.driverKind, binary: binary) {
                            SConfirmButton(title: "Sign out", confirmTitle: "Sign out of \(p.label)?",
                                           message: "Opens Terminal and runs:\n\n\(out)", confirmLabel: "Sign out") { SettingsShell.runInTerminal(out) }
                            SConfirmButton(title: "Change account", confirmTitle: "Change the \(p.label) account?",
                                           message: "Opens Terminal and runs:\n\n\(out) && \(cmd)", confirmLabel: "Open Terminal") { SettingsShell.runInTerminal("\(out) && \(cmd)") }
                        }
                        SSmallButton("Copy sign-in command", icon: "copy") { SettingsShell.copy(cmd) }
                    }
                }
            }
        }
        SSection("Runtime", gap: 24) {
            SRow("Binary path", "Path to the \(p.label) binary used by this instance.") {
                SCommitField(placeholder: p.driverKind, value: binary, width: 260, mono: true) { v in
                    var c = cfg
                    c.binaryPath = v.isEmpty ? nil : v
                    Task { await store.upsertProvider(c); await refresh() }
                }
            }
            if p.driverKind == "codex" {
                SRow("CODEX_HOME path", "Custom Codex home and config directory.") {
                    envField("CODEX_HOME", placeholder: "~/.codex", p)
                }
                SRow("Shadow home path", "Account-specific Codex home. Keeps auth.json separate while sharing state from CODEX_HOME.") {
                    envField("CODEX_SHADOW_HOME", placeholder: "~/.codex-fondation/personal", p)
                }
            }
            SRow("Launch arguments", p.driverKind == "codex" ? "Additional CLI arguments passed to codex app-server on session start." : "Additional CLI arguments passed to the provider on session start.") {
                SCommitField(placeholder: "--flag value", value: cfg.args.joined(separator: " "), width: 260, mono: true) { v in
                    var c = cfg
                    c.args = v.split(separator: " ").map(String.init)
                    Task { await store.upsertProvider(c); await refresh() }
                }
            }
        }
        SSection("Environment", subtitle: "Variables: API keys, base URLs, and other per-instance CLI settings.", accessory: {
            SButton("Add variable", systemImage: "plus") {
                envVars.append(EnvVar(name: "", value: ""))
            }
        }) {
            if envVars.isEmpty { SRow("No variables", "") }
            ForEach($envVars) { $v in
                ProviderEnvVarRow(instanceId: p.instanceId, name: $v.name, value: $v.value, onSave: { saveEnv(p) }) {
                    envVars.removeAll { $0.id == v.id }; saveEnv(p)
                }
            }
            if !envVars.isEmpty {
                SMuted("Sensitive values are stored separately and never returned to the app.")
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
        .task(id: p.instanceId) { await loadExtras(p) }
        SSection("Models", subtitle: "Model preferences and custom models are saved on the selected environment and shared across connected devices.", accessory: {
            SButton("Add custom model", systemImage: "plus") { customModels.append("") }
        }) {
            SRow("\(p.models.count + customModels.filter { !$0.isEmpty }.count) models")
            if p.models.isEmpty && customModels.isEmpty { SRow("No models reported for this provider yet.") }
            ForEach(p.models) { m in
                SRow(m.label, "\(m.id) · \(m.contextWindow / 1000)k context\(m.supportsReasoning ? " · reasoning" : "")") {
                    if m.id == cfg.defaultModel { SMuted("Default") } else {
                        SButton("Make default") {
                            var c = cfg
                            c.defaultModel = m.id
                            Task { await store.upsertProvider(c); await refresh() }
                        }
                    }
                }
            }
            ForEach(customModels.indices, id: \.self) { i in
                HStack {
                    STextField(placeholder: "model-id", text: Binding(get: { customModels[safe: i] ?? "" }, set: { if i < customModels.count { customModels[i] = $0 } }), width: nil, mono: true) { saveModels(p) }
                    Button { customModels.remove(at: i); saveModels(p) } label: { Image(systemName: "trash") }
                        .buttonStyle(.plain).foregroundStyle(T3.removed)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
        }
    }

    private func listField(_ list: Binding<[String]>, _ i: Int, placeholder: String, save: @escaping () -> Void) -> some View {
        HStack {
            STextField(placeholder: placeholder, text: Binding(get: { list.wrappedValue[safe: i] ?? "" }, set: { if i < list.wrappedValue.count { list.wrappedValue[i] = $0 } }), width: nil, mono: true, onCommit: save)
            Button { list.wrappedValue.remove(at: i); save() } label: { Image(systemName: "trash") }
                .buttonStyle(.plain).foregroundStyle(T3.removed)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func envField(_ name: String, placeholder: String, _ p: ProviderInstanceStatus) -> some View {
        SCommitField(placeholder: placeholder, value: envVars.first(where: { $0.name == name })?.value ?? "", width: 260, mono: true) { v in
            envVars.removeAll { $0.name == name }
            if !v.isEmpty { envVars.append(EnvVar(name: name, value: v)) }
            saveEnv(p)
        }
    }

    private var addProviderPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add provider").font(.system(size: 13, weight: .semibold))
            ForEach(registry) { r in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.label).font(.system(size: 13))
                        Text("\(r.driverKind) · \(r.binaryPath ?? "") \(r.args.joined(separator: " "))").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if store.providers.contains(where: { $0.instanceId == r.instanceId }) {
                        Text("Added").font(.system(size: 12)).foregroundStyle(.secondary)
                    } else {
                        SButton("Add") {
                            var c = r
                            c.enabled = true
                            addingProvider = false
                            Task { await store.upsertProvider(c); await refresh(); selectedId = c.instanceId }
                        }
                    }
                }
            }
            if registry.isEmpty { Text("Registry unavailable.").font(.system(size: 12)).foregroundStyle(.secondary) }
        }
        .padding(14)
        .frame(width: 360)
    }

    // ── Données ──

    private func refresh() async {
        await store.refreshProviders()
        configs = await store.fetchProviderConfigs()
        if registry.isEmpty { registry = await store.fetchAcpRegistry() }
        lastChecked = Date()
    }

    private func loadExtras(_ p: ProviderInstanceStatus) async {
        envVars = await decodeKV("provider-env.\(p.instanceId)", as: [EnvVar].self) ?? []
        customModels = await decodeKV("provider-models.\(p.instanceId)", as: [String].self) ?? []
        usageSources = await decodeKV("provider-usage.\(p.instanceId)", as: [String].self) ?? []
        generators = await decodeKV("provider-generators.\(p.instanceId)", as: [String].self) ?? []
    }

    private func decodeKV<T: Decodable>(_ key: String, as: T.Type) async -> T? {
        guard let d = await store.fetchKV(key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    private func saveEnv(_ p: ProviderInstanceStatus) {
        let list = envVars.filter { !$0.name.isEmpty }
        Task { await store.putKV("provider-env.\(p.instanceId)", json: (try? JSONEncoder().encode(list)) ?? Data("[]".utf8)) }
    }

    private func saveModels(_ p: ProviderInstanceStatus) {
        saveList("provider-models.\(p.instanceId)", customModels)
    }

    private func saveList(_ key: String, _ list: [String]) {
        let clean = list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Task { await store.putKV(key, json: (try? JSONEncoder().encode(clean)) ?? Data("[]".utf8)) }
    }

    private func accent(_ id: String) -> Color {
        if let s = UserDefaults.standard.string(forKey: Pref.providerAccent(id)), let v = UInt32(s, radix: 16) { return T3.hex(v) }
        return T3.badgeTint(for: id)
    }

    private func hexString(_ c: Color) -> String {
        let ns = NSColor(c).usingColorSpace(.sRGB) ?? .systemIndigo
        return String(format: "%02X%02X%02X", Int(ns.redComponent * 255), Int(ns.greenComponent * 255), Int(ns.blueComponent * 255))
    }

    private func relative(_ d: Date) -> String {
        let s = Int(-d.timeIntervalSinceNow)
        if s < 60 { return "just now" }
        return "\(s / 60)m ago"
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}


/// "+" discret (ou pastille de couleur) qui ouvre le choix de la couleur d'accent, comme T3.
struct SProviderAccentButton: View {
    @Environment(\.colorScheme) private var scheme
    let hasAccent: Bool
    @Binding var color: Color
    let label: String
    @State private var open = false
    var body: some View {
        Button { open = true } label: {
            Group {
                if hasAccent { Circle().fill(color).frame(width: 12, height: 12) }
                else { LucideIcon(name: "plus", size: 14).foregroundStyle(SettingsColors.muted(scheme)) }
            }
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            ColorPicker("Accent color", selection: $color, supportsOpacity: false).padding(12)
        }
    }
}
