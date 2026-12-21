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

    /// Choix « Sign-in method » : liste Gemini (BE dans le bundle) pour le CLI Gemini, sinon méthodes du driver.
    static func signInMethods(_ kind: String, binary: String) -> [(String, String)] {
        if (binary as NSString).lastPathComponent.hasPrefix("gemini") {
            return [("oauth-personal", "Google account"), ("oauth-business", "Gemini Enterprise"), ("gemini-api-key", "Gemini API key"), ("agent-platform", "Agent Platform (Vertex AI)")]
        }
        return [("default", "Provider default"), ("subscription", "Subscription"), ("apiKey", "API key")]
    }

    static func signOut(_ kind: String, binary: String) -> String? {
        let bin = binary.isEmpty ? kind : binary
        switch kind {
        case "claude": return "\(bin) auth logout"
        case "codex": return "\(bin) logout"
        default: return nil
        }
    }

    static func signIn(_ kind: String, binary: String, method: String) -> String? {
        let bin = binary.isEmpty ? kind : binary
        switch kind {
        case "claude": return method == "apiKey" ? "\(bin) setup-token" : "\(bin) auth login"
        case "codex": return method == "apiKey" ? "\(bin) login --with-api-key" : "\(bin) login"
        default: return nil
        }
    }
}

extension ProviderRecipes {
    /// Variables d'environnement de l'instance (`CLAUDE_CONFIG_DIR=~/.claude-personal`, …) placées
    /// devant une commande, pour que connexion et déconnexion visent le bon compte.
    static func withInstanceEnv(_ command: String, args: [String]) -> String {
        // Account folders live under Application Support: a value with spaces is single-quoted.
        let env = args.compactMap { arg -> String? in
            if ProviderRecipesQuoting.isEnvAssignment(arg) { return arg }
            guard let eq = arg.firstIndex(of: "="),
                  arg[..<eq].range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else { return nil }
            let value = arg[arg.index(after: eq)...].replacingOccurrences(of: "'", with: "'\\''")
            return "\(arg[..<eq])='\(value)'"
        }
        return env.isEmpty ? command : env.joined(separator: " ") + " " + command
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
    @State private var configsLoaded = false
    @State private var registryFetched = false
    @State private var modelQuery = ""
    /// Nom, options et visibilité par modèle (SettingsProviderModels.swift).
    @State private var modelMeta: [String: ProviderModelMetaW4] = [:]
    @State private var editingModel: String?
    @State private var updates = ProviderUpdateTracker.shared
    /// « Refresh models » : sonde forcée en cours, et l'erreur du dernier essai.
    @State private var refreshingModels = false
    @State private var modelsRefreshError: String?
    @UIModeSetting private var uiMode

    struct EnvVar: Codable, Hashable, Identifiable {
        var id = UUID().uuidString
        var name: String
        var value: String
        /// Valeur lue depuis un fournisseur de secrets (secret_providers.rs), sinon `value`.
        var secret: SecretRefW3? = nil
        /// Texte en clair (chemin, URL) : le démon garde la valeur dans la ligne et la renvoie.
        var plain: Bool? = nil
        /// Valeur rangée par le démon dans le trousseau (SEC2) : `value` vaut le masque, et le
        /// renvoyer telle quelle garde la valeur enregistrée.
        var stored: Bool? = nil
    }

    private var envName: String { store.shell?.environment.name ?? "This Mac" }

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: envName, on: true)
        HStack(spacing: 4) {
            // [ui-mode] Simple: "AI providers", each one's status, install or update, and sign-in.
            // Add provider, Update all, runtime, environment, models and the Advanced section are advanced.
            Text(uiMode == .advanced ? "Providers" : "AI providers").font(SFont.ui(15, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
            SIconButton(icon: "plus", label: "Add provider") { addingProvider = true }
                .opacity(uiMode == .advanced ? 1 : 0)
                .disabled(uiMode != .advanced)
                .sheet(isPresented: $addingProvider) {
                    AddProviderSheet(
                        builtIns: configs.filter { $0.instanceId.hasSuffix("-default") },
                        registry: registry,
                        existingIds: Set(store.providers.map(\.instanceId)),
                        onAdd: { c, hex in
                            var c = c
                            if let hex { c.accentColor = "#" + hex }
                            Task {
                                // Un ACP mal configuré a son propre titre d'erreur.
                                let ok = await ProviderSettingsWriter.upsert(store, c, environment: envName,
                                                                             failureTitle: c.driverKind == "acp" ? "Could not configure ACP provider" : "Could not update provider instance")
                                await refresh()
                                if ok { selectedId = c.instanceId }
                            }
                        },
                        onCancel: { addingProvider = false },
                        environmentName: envName,
                        registryLoading: registry.isEmpty && !registryFetched)
                }
            Spacer()
            SConfirmGhost(
                title: "Update all",
                confirmTitle: "Update all providers?",
                message: "Opens Terminal and runs the update command of every installed provider CLI on this Mac:\n\n" + updateAllCommand,
                confirmLabel: "Run updates"
            ) { SettingsShell.runInTerminal(updateAllCommand) }
                .advancedOnly()
            SGhostButton(refreshingModels ? "Refreshing models…" : "Checked \(relative(lastChecked))", icon: "refresh-cw") { Task { await refreshModels() } }
                .disabled(refreshingModels)
                .help("Refresh provider status and list each provider's models again")
                .accessibilityLabel("Refresh provider status and models. Checked \(relative(lastChecked))")
        }
        .frame(height: 28)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.top, 1)
        .padding(.bottom, 10)
        if let ph = ProviderSettingsPlaceholder.state(connected: store.isConnected, configsLoaded: configsLoaded, hasProviders: !store.providers.isEmpty, environment: envName) {
            ProviderSettingsPlaceholder(title: ph.0, detail: ph.1)
                .background(SettingsColors.card(scheme))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .sBorder(SettingsColors.cardBorder(scheme), radius: 12)
                .padding(.bottom, 32)
        } else {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
            ScrollView(.vertical) {
            VStack(spacing: 0) {
                // Ordre choisi par glisser-déposer (KV `provider-order`, partagé avec l'iPhone et repris
                // par le sélecteur de modèle) ; un fournisseur ajouté arrive en tête.
                ForEach(store.providers) { p in
                    providerRow(p)
                        .id(p.instanceId)
                        .draggable(p.instanceId) {
                            HStack(spacing: 8) {
                                AgentLogo(id: p.logoKey, label: p.label, size: 16)
                                Text(p.label).font(SFont.ui(13, .medium))
                            }
                            .padding(8)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .dropDestination(for: String.self) { items, _ in
                            guard let moved = items.first, moved != p.instanceId else { return false }
                            moveProvider(moved, before: p.instanceId)
                            return true
                        }
                }
                // Une config dont le driver manque à ce build reste listée, intacte.
                ForEach(configs.filter { c in !store.providers.contains { $0.instanceId == c.instanceId } && !["claude", "codex", "acp", "replay", "opencode", "gemini", "kiro"].contains(c.driverKind) }, id: \.instanceId) { c in
                    ProviderUnavailableDriverRow(config: c)
                }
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
                .advancedOnly()
                Spacer(minLength: 0)
            }
            }
            .scrollIndicators(.automatic)
            // La ligne choisie reste visible (OpenCode sous la ligne de flottaison, fournisseur ajouté).
            .onAppear { if let id = selected?.instanceId { proxy.scrollTo(id, anchor: .center) } }
            .onChange(of: selectedId) { _, id in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) } }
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
        }
        Group {
        if selected != nil {
            // Environnement entier : sources de quotas et générateurs de texte, lus par le démon.
            UsageLimitSourcesSection(store: store)
            TextGeneratorsSection(store: store)
        }
        SSection("Advanced") {
            SRow("Health check interval", "Refresh provider status, versions, and models in the background. Set to 0 to disable.") {
                HStack(spacing: 8) {
                    Button { policyInfo.toggle() } label: { Image(systemName: "info.circle") }
                        .buttonStyle(.plain).accessibilityLabel("Background policy details")
                        .popover(isPresented: $policyInfo) {
                            Text("This interval is configured here, then the shared Background activity policy decides whether provider probes may run when the timer fires. Custom intervals appear as Advanced in Maintenance settings.")
                                .font(.system(size: 12.5)).padding(12).frame(width: 260)
                        }
                    SStepper(value: $healthInterval, range: 0...3600, step: 30, label: "provider health check interval", unit: "seconds")
                }
            }
            SRow("Compact idle threads", "When to compact an idle Claude thread over 200,000 tokens: after you return, just before its prompt cache expires, or never. Each Claude provider can override this.") {
                SPicker(value: $compactIdle, options: [("onReturn", "When you return"), ("afterHour", "After 1 hour idle"), ("never", "Never")], label: "Compact idle threads")
            }
            .titleExtra { SResetIcon(compactIdle != "onReturn", label: "Reset compact idle threads to default") { compactIdle = "onReturn" } }
            .unwiredSetting("The daemon does not compact idle threads on a schedule yet.")
        }
        }
        .advancedOnly()
        // Ouverture des réglages : statut tout de suite, puis modèles relus chez chaque fournisseur.
        Color.clear.frame(height: 1).task { await refresh(); await refreshModels() }
            .onReceive(NotificationCenter.default.publisher(for: ProviderUpdateTracker.finished)) { _ in Task { await refresh() } }
            .task(id: healthInterval) {
                while !Task.isCancelled, healthInterval > 0 {
                    try? await Task.sleep(for: .seconds(max(30, healthInterval)))
                    if Task.isCancelled { break }
                    // Politique « Background activity » (Maintenance) : sonde en pause si elle l'interdit.
                    guard BackgroundActivity.shared.allowsProbes() else { continue }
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
                ProviderAccountMark(name: p.label, appearance: p.appearance, badgeSize: 10) {
                    AgentLogo(id: p.logoKey, label: p.label, size: 16)
                }
                .frame(width: 16, height: 16).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(cfg.label.isEmpty ? p.label : cfg.label).font(p.appearance.fontDesign == nil && !p.appearance.isBold ? SFont.ui(14, .medium) : p.appearance.nameFont(size: 14, base: .medium)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1).layoutPriority(1)
                        if let v = p.versionTag { Text(v).font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme)) }
                    }
                    .frame(height: 20)
                    HStack(alignment: .top, spacing: 6) {
                        Circle().fill(p.available ? FStyle.hex(0x00C950) : FStyle.hex(0xFB2C36)).frame(width: 6, height: 6).padding(.top, 5)
                        Text(p.available ? "Installed · \(p.modelStatusText)" : "Not found · `\(cfg.binaryPath ?? p.binary ?? p.driverKind)` is not on this Mac's PATH or in the usual install folders. Set its binary path below.")
                            .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme).opacity(0.8)).lineLimit(2).lineSpacing(3)
                    }
                }
                Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Select \(p.label)")
                if p.instanceId.hasSuffix("-default") && !cfg.enabled {
                    // La bascule d'une instance par défaut changée se remet à sa valeur d'origine.
                    SIconButton(icon: "undo", label: "Reset \(p.label) enablement to default") {
                        var c = cfg
                        c.enabled = true
                        Task { await ProviderSettingsWriter.upsert(store, c, environment: envName); await refresh() }
                    }
                    .padding(.top, 19)
                }
                SSwitch(isOn: Binding(get: { cfg.enabled }, set: { on in
                    var c = cfg
                    c.enabled = on
                    Task { await ProviderSettingsWriter.upsert(store, c, environment: envName); await refresh() }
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
        SSection(cfg.label.isEmpty ? p.label : cfg.label, gap: 24, icon: AnyView(AgentLogo(id: p.logoKey, label: p.label, size: 16)), accessory: {
            HStack(spacing: 4) {
            if uiMode == .advanced {
            if !p.instanceId.hasSuffix("-default") {
                SConfirmGhost(
                    title: "", icon: "trash-2",
                    // « Remove the <provider> provider instance? » + texte sur les réglages ; libellé AX « Delete instance <id> ».
                    confirmTitle: "Remove the \(cfg.label.isEmpty ? p.label : cfg.label) provider instance?",
                    message: "Its saved settings, including any custom binary path, will be removed.",
                    confirmLabel: "Remove",
                    axLabel: "Delete instance \(p.instanceId)"
                ) {
                    Task {
                        guard await ProviderSettingsWriter.delete(store, p.instanceId, environment: envName) else { return }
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
                    guard await ProviderSettingsWriter.delete(store, p.instanceId, environment: envName) else { return }
                    await store.deleteKV("provider-env.\(p.instanceId)")
                    await store.deleteKV("provider-models.\(p.instanceId)")
                    await refresh()
                }
            }
            }
            }
        }) {
            VStack(alignment: .leading, spacing: 4) {
                SText(text: "Status", size: 14, weight: .medium, lineHeight: 20).foregroundStyle(SettingsColors.strong(scheme))
                HStack(spacing: 6) {
                    Circle().fill(p.available ? FStyle.hex(0x00C950) : FStyle.hex(0xFB2C36)).frame(width: 6, height: 6)
                    Text(p.available ? "Installed\(p.versionTag.map { " · \($0)" } ?? "")" : "Not found").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                }
                .frame(height: 16)
                if !p.available {
                    SText(text: "· `\(binary.isEmpty ? (p.binary ?? p.driverKind) : binary)` was not found on the server's PATH or in the usual install folders (Homebrew, ~/.local/bin, ~/.bun/bin, ~/.opencode/bin). Set its full path in Binary path below.", size: 12, lineHeight: 16)
                        .foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
                    SSmallButton("Retry", icon: "refresh-cw") { Task { await refresh() } }
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 12)
            Group {
            SRow("Display name") {
                HStack(spacing: 8) {
                    SProviderAppearanceButton(
                        name: cfg.label.isEmpty ? p.label : cfg.label,
                        driverKind: p.logoKey,
                        appearance: cfg.appearance
                    ) { a in
                        var c = cfg
                        c.appearance = a
                        Task { await ProviderSettingsWriter.upsert(store, c, environment: envName); await refresh() }
                    }
                    SCommitField(placeholder: p.label, value: cfg.label, width: 222, identity: p.instanceId, autosave: true) { v in
                        var c = cfg
                        c.label = v.isEmpty ? p.label : v
                        Task { await ProviderSettingsWriter.upsert(store, c, environment: envName); await refresh() }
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
            .advancedOnly()
        }
        SSection("Setup", gap: 24) {
            SRow("Environment", "Device that runs this provider.") { Text(envName).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)) }
                .advancedOnly()
            SRow("Runtime", p.driverKind == "codex" && p.available
                 ? (p.version.map { "Using your installed Codex · v\($0.split(separator: " ").last.map(String.init) ?? $0)." } ?? "Using your installed Codex.")
                 : p.available ? "Install and manage \(p.label). Installed." : "Install and manage \(p.label). Not installed.") {
                if updates.isUpdating(p.instanceId) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Updating").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    }
                    .accessibilityElement(children: .combine)
                } else if let cmd = p.available ? ProviderRecipes.update(p.driverKind, binary: binary) : ProviderRecipes.install(p.driverKind, binary: binary) {
                    SConfirmButton(
                        title: p.available ? (p.driverKind == "codex" ? "Update Codex" : "Update now") : "Install \(p.label)",
                        systemImage: p.available ? "arrow.down.circle" : "square.and.arrow.down",
                        prominent: !p.available,
                        confirmTitle: p.available ? "Update \(p.label)?" : "Install \(p.label) on this Mac?",
                        message: (p.available ? "Runs in the background:\n\n" : "Opens Terminal and runs:\n\n") + "\(cmd)\n\nThis changes software installed on this machine.",
                        confirmLabel: p.available ? "Update" : "Install"
                    ) { if p.available { _ = ProviderSettingsWriter.runUpdate(cmd, instanceId: p.instanceId) } else { SettingsShell.runInTerminal(cmd) } }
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
                            .help("Run it in a terminal when you are ready to update.")
                    }
                } else {
                    SMuted("No installer known for this driver.")
                }
            }
            ProviderAccountRow(provider: p, binary: binary, environmentName: envName)
        }
        Group {
        SSection("Runtime", gap: 24) {
            SRow("Binary path", "Path to the \(p.label) binary used by this instance.") {
                SCommitField(placeholder: p.binary ?? p.driverKind, value: binary, width: 260, mono: true) { v in
                    var c = cfg
                    c.binaryPath = v.isEmpty ? nil : v
                    Task { await ProviderSettingsWriter.upsert(store, c, environment: envName); await refresh() }
                }
            }
            if p.driverKind == "claude" {
                SRow("Config folder", "Claude config directory (CLAUDE_CONFIG_DIR) already signed in on \(envName). One folder per Claude account.") {
                    SCommitField(placeholder: "~/.claude", value: cfg.claudeConfigDir ?? "", width: 260, mono: true) { v in
                        var c = cfg
                        c.claudeConfigDir = v
                        Task { await ProviderSettingsWriter.upsert(store, c, environment: envName); await refresh() }
                    }
                }
            }
            if p.driverKind == "codex" {
                SRow("CODEX_HOME path", "Custom Codex home and config directory.") {
                    envField("CODEX_HOME", placeholder: "~/.codex", p).accessibilityLabel("Codex home path")
                }
                SRow("Shadow home path", "Account-specific Codex home. Keeps auth.json separate while sharing state from CODEX_HOME.") {
                    envField("CODEX_SHADOW_HOME", placeholder: "~/.codex-fondation/personal", p).accessibilityLabel("Codex shadow home path")
                }
            }
            SRow("Launch arguments", p.driverKind == "codex" ? "Additional CLI arguments passed to codex app-server on session start." : "Additional CLI arguments passed to the provider on session start.") {
                // Un argument littéral par ligne (les espaces restent dans l'argument).
                // Les entrées CLAUDE_CONFIG_DIR= sont gérées par la ligne Config folder.
                ProviderArgsEditor(args: cfg.args.filter { !$0.hasPrefix("CLAUDE_CONFIG_DIR=") }) { v in
                    var c = cfg
                    c.args = cfg.args.filter { $0.hasPrefix("CLAUDE_CONFIG_DIR=") } + v
                    Task { await ProviderSettingsWriter.upsert(store, c, environment: envName); await refresh() }
                }
            }
        }
        if p.driverKind == "acp" {
            AcpNativeSessionsSection(store: store, instanceId: p.instanceId, label: cfg.label.isEmpty ? p.label : cfg.label,
                                     binary: binary, args: cfg.args)
        }
        SSection("Environment", subtitle: "Variables: API keys, base URLs, and other per-instance CLI settings.", accessory: {
            SButton("Add variable", systemImage: "plus") {
                envVars.append(EnvVar(name: "", value: ""))
            }
        }) {
            if envVars.isEmpty { SRow("No variables", "") }
            ForEach($envVars) { $v in
                ProviderEnvVarRow(instanceId: p.instanceId, name: $v.name, value: $v.value, secret: $v.secret, stored: v.stored == true, baseURL: store.baseURL, onSave: { saveEnv(p) }) {
                    envVars.removeAll { $0.id == v.id }; saveEnv(p)
                }
            }
            if !envVars.isEmpty {
                SMuted("Sensitive values are stored separately and never returned to the app. Enter a new value to rename a saved one or make it plain text.")
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
        .task(id: p.instanceId) { await loadExtras(p) }
        SSection("Models", subtitle: p.modelsListedText().map { "\($0). Model preferences and custom models are saved on the selected environment and shared across connected devices." } ?? "Model preferences and custom models are saved on the selected environment and shared across connected devices.", accessory: {
            SSmallButton(refreshingModels ? "Refreshing…" : "Refresh models", icon: "refresh-cw") { Task { await refreshModels() } }
                .disabled(refreshingModels)
                .accessibilityLabel("Refresh models")
        }) {
            if let err = modelsRefreshError { SRow("Could not refresh models", err) }
            if let help = p.modelStatusHelp { SRow(p.modelStatusText, help) }
            // Les modèles personnalisés arrivent aussi dans p.models (daemon, provider-models.<id>) : comptés une fois.
            let builtIn = p.models.filter { !customModels.contains($0.id) }
            let shown = builtIn.filter { ProviderModelFilterField.matches($0, modelQuery) }
            SRow("\(builtIn.count + customModels.filter { !$0.isEmpty }.count) models")
            if p.models.isEmpty && customModels.isEmpty { SRow("No models reported for this provider yet.") }
            if builtIn.count > 6 { ProviderModelFilterField(query: $modelQuery) }
            if shown.isEmpty && !modelQuery.isEmpty { SRow("No models match.") }
            ForEach(shown) { m in
                SRow(m.label, p.driverKind == "acp" ? (m.routeSubtitle ?? m.id) : "\(m.id) · \(m.contextWindow / 1000)k context\(m.supportsReasoning ? " · reasoning" : "")") {
                    ModelPickerVisibilityButton(model: m.label, hidden: modelMeta[m.id]?.hidden == true) { toggleHidden(m.id, p) }
                    if m.id == cfg.defaultModel { SMuted("Default") } else {
                        SButton("Make default") {
                            var c = cfg
                            c.defaultModel = m.id
                            Task { await ProviderSettingsWriter.upsert(store, c, environment: envName); await refresh() }
                        }
                    }
                }
            }
            ForEach(customModels.indices, id: \.self) { i in
                let slug = customModels[safe: i] ?? ""
                let meta = modelMeta[slug]
                SRow(meta?.name ?? slug, meta?.name == nil ? "Custom model" : "Custom model · \(slug)") {
                    ModelPickerVisibilityButton(model: meta?.name ?? slug, hidden: meta?.hidden == true) { toggleHidden(slug, p) }
                    SSmallButton("Edit name and options", icon: "pencil") { editingModel = slug }
                    SIconButton(icon: "trash-2", label: "Remove \(slug.isEmpty ? "model" : slug)") {
                        customModels.remove(at: i)
                        modelMeta[slug] = nil
                        saveModels(p)
                        ProviderModelMetaStore.save(store, p.instanceId, modelMeta)
                    }
                }
            }
            ProviderCustomModelAdder(builtIn: builtIn.map(\.id), existing: customModels) { slug in
                customModels.append(slug)
                saveModels(p)
            }
        }
        .sheet(item: Binding(get: { editingModel.map { EditingModelW4(slug: $0) } }, set: { editingModel = $0?.slug })) { e in
            CustomModelOptionsSheet(slug: e.slug, builtIn: p.models.filter { !customModels.contains($0.id) },
                                    meta: modelMeta[e.slug] ?? ProviderModelMetaW4(), onSave: { m in
                modelMeta[e.slug] = m
                ProviderModelMetaStore.save(store, p.instanceId, modelMeta)
                editingModel = nil
            }, onClose: { editingModel = nil })
        }
        }
        .advancedOnly()
    }

    private func listField(_ list: Binding<[String]>, _ i: Int, placeholder: String, save: @escaping () -> Void) -> some View {
        HStack {
            STextField(placeholder: placeholder, text: Binding(get: { list.wrappedValue[safe: i] ?? "" }, set: { if i < list.wrappedValue.count { list.wrappedValue[i] = $0 } }), width: nil, mono: true, onCommit: save)
            Button {
                guard list.wrappedValue.indices.contains(i) else { return } // a second click before the row leaves
                list.wrappedValue.remove(at: i); save()
            } label: { Image(systemName: "trash") }
                .buttonStyle(.plain).foregroundStyle(FStyle.removed)
                .accessibilityLabel("Remove")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func envField(_ name: String, placeholder: String, _ p: ProviderInstanceStatus) -> some View {
        // Chemins en clair (`plain`) ; une valeur déjà rangée dans le trousseau n'est pas réaffichée.
        let stored = envVars.first(where: { $0.name == name })?.stored == true
        return SCommitField(placeholder: stored ? "Saved, hidden. Enter a new value to replace it" : placeholder,
                            value: stored ? "" : envVars.first(where: { $0.name == name })?.value ?? "", width: 260, mono: true) { v in
            if v.isEmpty && stored { return }
            envVars.removeAll { $0.name == name }
            if !v.isEmpty { envVars.append(EnvVar(name: name, value: v, plain: true)) }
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
                            Task {
                                // Un ACP mal configuré a son propre titre d'erreur.
                                let ok = await ProviderSettingsWriter.upsert(store, c, environment: envName,
                                                                             failureTitle: c.driverKind == "acp" ? "Could not configure ACP provider" : "Could not update provider instance")
                                await refresh()
                                if ok { selectedId = c.instanceId }
                            }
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
        configsLoaded = true
        // Couleurs d'accent d'avant (préférence locale du Mac) : passées une fois au démon, partagées avec iOS.
        for c in configs where c.accentColor == nil {
            guard let hex = UserDefaults.standard.string(forKey: Pref.providerAccent(c.instanceId)) else { continue }
            var m = c
            m.accentColor = "#" + hex
            UserDefaults.standard.removeObject(forKey: Pref.providerAccent(c.instanceId))
            await store.upsertProvider(m)
            configs = await store.fetchProviderConfigs()
        }
        if registry.isEmpty { registry = await store.fetchAcpRegistry() }
        registryFetched = true
        lastChecked = Date()
    }

    /// Glisser-déposer d'une ligne : `moved` passe juste avant `target`, ordre enregistré chez le démon.
    private func moveProvider(_ moved: String, before target: String) {
        var ids = store.providers.map(\.instanceId)
        guard let from = ids.firstIndex(of: moved) else { return }
        ids.remove(at: from)
        let to = ids.firstIndex(of: target) ?? ids.count
        ids.insert(moved, at: to)
        Task { await store.saveProviderOrder(ids) }
    }

    /// Relit les modèles chez chaque fournisseur (démon : sonde ACP, `codex debug models`), sans cache.
    private func refreshModels() async {
        guard !refreshingModels else { return }
        refreshingModels = true
        modelsRefreshError = await store.refreshModels()
        refreshingModels = false
        lastChecked = Date()
    }

    private func loadExtras(_ p: ProviderInstanceStatus) async {
        // MacSettingsSync.swift : cache tout de suite, 404 = vide, échec réseau = valeur affichée gardée.
        let id = p.instanceId
        envVars = MacKV.cached(store, "provider-env.\(id)", as: [EnvVar].self) ?? []
        customModels = MacKV.cached(store, "provider-models.\(id)", as: [String].self) ?? []
        usageSources = MacKV.cached(store, "provider-usage.\(id)", as: [String].self) ?? []
        generators = MacKV.cached(store, "provider-generators.\(id)", as: [String].self) ?? []
        modelMeta = ProviderModelMetaStore.cached(store, id)
        if let r = await ProviderModelMetaStore.load(store, id) { modelMeta = r }
        if let r = await MacKV.read(store, "provider-env.\(id)", as: [EnvVar].self) { envVars = r ?? [] }
        if let r = await MacKV.read(store, "provider-models.\(id)", as: [String].self) { customModels = r ?? [] }
        if let r = await MacKV.read(store, "provider-usage.\(id)", as: [String].self) { usageSources = r ?? [] }
        if let r = await MacKV.read(store, "provider-generators.\(id)", as: [String].self) { generators = r ?? [] }
    }

    private func toggleHidden(_ model: String, _ p: ProviderInstanceStatus) {
        var m = modelMeta[model] ?? ProviderModelMetaW4()
        m.hidden.toggle()
        modelMeta[model] = m
        ProviderModelMetaStore.save(store, p.instanceId, modelMeta)
    }

    private func saveEnv(_ p: ProviderInstanceStatus) {
        // Les lignes cochées « en clair » (ProviderEnvVarRow) le disent au démon ; les autres
        // valeurs vont au trousseau et ne sont plus jamais renvoyées (SEC2).
        let plainNames = Set((UserDefaults.standard.string(forKey: "pref.provider.plainVars.\(p.instanceId)") ?? "")
            .split(separator: ",").map(String.init))
        let list = envVars.filter { !$0.name.isEmpty }.map { v in
            var v = v
            if v.plain != true { v.plain = plainNames.contains(v.name) ? true : nil }
            return v
        }
        MacKV.write(store, "provider-env.\(p.instanceId)", list)
    }

    private func saveModels(_ p: ProviderInstanceStatus) {
        saveList("provider-models.\(p.instanceId)", customModels)
    }

    private func saveList(_ key: String, _ list: [String]) {
        let clean = list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        MacKV.write(store, key, clean)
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


/// Pastille de couleur du compte (ou « + » sans couleur) : ouvre l'éditeur d'apparence partagé
/// (palette, couleur libre, libellé du badge, typographie, aperçu). Enregistré à la fermeture.
struct SProviderAppearanceButton: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    let driverKind: String
    let appearance: ProviderAppearance
    let onCommit: (ProviderAppearance) -> Void
    @State private var open = false
    @State private var draft = ProviderAppearance()

    var body: some View {
        Button { draft = appearance; open = true } label: {
            Group {
                if appearance.showsBadge { ProviderAccountBadge(name: name, appearance: appearance, size: 16) }
                else { LucideIcon(name: "plus", size: 14).foregroundStyle(SettingsColors.muted(scheme)) }
            }
            .frame(minWidth: 28, minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(appearance.showsBadge ? "Change accent color for \(name)" : "Add accent color for \(name)")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                ProviderAppearanceEditor(name: name, appearance: $draft) {
                    AgentLogo(id: driverKind, label: name, size: 18)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { draft = appearance; open = false }
                    Button("Save") { open = false }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(width: 340)
            .onDisappear { if draft != appearance { onCommit(draft) } }
        }
    }
}

/// Modèle personnalisé ouvert dans « Edit name and options ».
private struct EditingModelW4: Identifiable { let slug: String; var id: String { slug } }
