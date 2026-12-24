import SwiftUI
import FondationKit

// « Providers » iOS (SettingsProviderAccountsRouteScreen.tsx, ClaudeAccounts.tsx).
// États par fournisseur : Signed in, Not signed in, Turned off, Not installed, Connect to load models.
// La connexion d'un fournisseur se fait par son CLI sur la machine de l'environnement (même choix que
// le Mac) : l'app n'ouvre ni page de connexion ni OAuth. Comptes Claude : une instance « claude » par
// dossier CLAUDE_CONFIG_DIR déjà connecté, passé au CLI par fondationd (args "CLAUDE_CONFIG_DIR=…").

enum MSProviderDocs {
    /// Réglage de test `docs-open-fail` (Debug) : adresse sans application pour l'ouvrir, openURL échoue.
    private static var unopenable: URL? { MSTest.on("docs-open-fail") ? URL(string: "fondation-test-unhandled://open") : nil }

    /// Page où l'utilisateur crée la clé d'un fournisseur à identifiants.
    static func signInURL(_ p: ProviderInstanceStatus) -> URL? {
        if let u = unopenable { return u }
        if p.instanceId.contains("gemini") || p.label.localizedCaseInsensitiveContains("gemini") { return URL(string: "https://aistudio.google.com/apikey") }
        return url(p.driverKind)
    }

    static func url(_ driver: String) -> URL? {
        if let u = unopenable { return u }
        switch driver {
        case "claude": return URL(string: "https://docs.anthropic.com/en/docs/claude-code/setup")
        case "codex": return URL(string: "https://github.com/openai/codex")
        default: return URL(string: "https://agentclientprotocol.com")
        }
    }
}

struct MobileSettingsProviders: View {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.openURL) private var openURL
    @State private var configs: [ProviderInstanceConfig] = []
    @State private var loaded = false
    @State private var limited = false
    @State private var error: String?
    /// Confirmation « Sign out? » avant de couper la session du fournisseur.
    @State private var signingOut: ProviderInstanceStatus?
    @State private var signInInfo: String?
    @State private var connecting: ProviderInstanceStatus?
    @State private var adding = false
    @State private var editing: ProviderInstanceConfig?
    @State private var removing: ProviderInstanceConfig?

    private var claudeAccounts: [ProviderInstanceConfig] { configs.filter { $0.driverKind == "claude" } }

    var body: some View {
        let host = msHostLabel(store)
        MSPage(spacing: 21) {
            if limited || MSTest.on("providers-limited") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Limited permissions").textFont(16, weight: .semibold)
                    Text("View only. Settings can't be changed from this session.").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                }
                .padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
                .msCard()
            }
            MSSection(host) {
                if MobileReconnectRules.replacesPage(connected: store.isConnected, loaded: loaded && !store.providers.isEmpty) {
                    Text("Select a connected environment.").textFont(MSType.body).foregroundStyle(MStyle.muted).padding(.horizontal, 16).padding(.vertical, 12)
                } else if !loaded || MSTest.on("providers-discovering") {
                    Text("Discovering sign-in methods…").textFont(MSType.body).foregroundStyle(MStyle.muted).padding(.horizontal, 16).padding(.vertical, 12)
                } else if store.providers.isEmpty && offConfigs.isEmpty {
                    Text("No AI accounts yet. Add one in Fondation on the Mac.").textFont(MSType.body).foregroundStyle(MStyle.muted).padding(.horizontal, 16).padding(.vertical, 12)
                }
                ForEach(Array(store.providers.enumerated()), id: \.element.id) { i, p in
                    providerRow(p, cfg: configs.first { $0.instanceId == p.instanceId }, separated: i > 0)
                }
                ForEach(Array(offConfigs.enumerated()), id: \.element.id) { i, c in
                    offRow(c, separated: i > 0 || !store.providers.isEmpty)
                }
            }
            if loaded && !store.providerAccounts.isEmpty {
                MobileAccountsSection(store: store)
            }
            if loaded && (store.providers.contains(where: { $0.driverKind == "claude" }) || !claudeAccounts.isEmpty) {
                MSSection("Claude accounts", info: "Uses a config folder already signed in on \(host).") {
                    ForEach(Array(claudeAccounts.enumerated()), id: \.element.id) { i, c in
                        let dir = claude_dir(c)
                        HStack(spacing: MSMetrics.rowIconGap) {
                            ProviderAccountMark(name: c.label, appearance: c.appearance, badgeSize: 12) {
                                MobileProviderLogo(provider: "claude", size: 21)
                            }
                            .frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.label).textFont(c.appearance.nameFont(size: 16)).lineLimit(1)
                                // [w4] État du compte devant le dossier (Signed in, Not signed in...).
                                let st = claudeStatus(c)
                                Text([st, dir ?? "~/.claude (default)"].compactMap { $0 }.joined(separator: " · "))
                                    .textFont(MSType.footnote).foregroundStyle(MStyle.muted).lineLimit(1).truncationMode(.middle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .combine)
                            Menu {
                                Button("Edit") { editing = c }
                                if c.instanceId != "claude-default" {
                                    Button("Remove", role: .destructive) { removing = c }
                                }
                            } label: { optionsLabel }
                            .accessibilityLabel("\(c.label) options")
                        }
                        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
                        .frame(minHeight: MSMetrics.hig.minRowDescribed)
                        .overlay(alignment: .top) { if i > 0 { MSSeparator(icon: true) } }
                    }
                    MSActionRow(icon: "plus", label: "Add Claude account", separated: !claudeAccounts.isEmpty, chevron: false) { adding = true }
                }
            }
        }
        .msPageChrome("Accounts", store: store)
        .sheet(isPresented: $adding) { MobileSettingsClaudeAccountForm(store: store, existing: nil) { await reload() } }
        .sheet(item: $editing) { c in MobileSettingsClaudeAccountForm(store: store, existing: c) { await reload() } }
        .alert("Remove \(removing?.label ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                if let c = removing { Task { await store.deleteProvider(c.instanceId); await reload() } }
            }
        } message: { Text("It leaves the model picker on \(host). The config folder and its sign-in stay on the server.") }
        .alert(error ?? "", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK", role: .cancel) {} }
        .alert("Sign in to \(signInInfo ?? "")", isPresented: Binding(get: { signInInfo != nil }, set: { if !$0 { signInInfo = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text("Sign in with the \(signInInfo ?? "") CLI on \(host), then come back here. Fondation never opens a sign-in page or asks for your provider password.") }
        .alert("Connect to \(connecting?.label ?? "")", isPresented: Binding(get: { connecting != nil }, set: { if !$0 { connecting = nil } }), presenting: connecting) { p in
            Button("Cancel", role: .cancel) {}
            if let u = MSProviderDocs.signInURL(p) {
                Button("Open sign-in page") { openURL(u) { ok in if !ok { error = "Could not open the sign-in page." } } }
            }
        } message: { p in Text("\(p.label) needs its key on \(host) to load models. Create one on the sign-in page, add it on that machine, then come back here.") }
        .alert("Sign out?", isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }), presenting: signingOut) { p in
            Button("Cancel", role: .cancel) {}
            Button("Sign out", role: .destructive) {
                Task {
                    if !(await MSProviderSignOut.run(base: store.baseURL, instanceId: p.instanceId)) { error = "Could not sign out." }
                    await reload()
                }
            }
        } message: { _ in Text("Running chats sharing this sign-in on \(host) will stop. Chat history is kept.") }
        .task { await reload() }
    }

    private var optionsLabel: some View {
        Image(systemName: "ellipsis").glyphFont(15, weight: .semibold)
            .frame(width: 36, height: 36).background(MStyle.overlay.opacity(0.08), in: Circle())
    }

    private func claude_dir(_ c: ProviderInstanceConfig) -> String? {
        c.args.first { $0.hasPrefix("CLAUDE_CONFIG_DIR=") }.map { String($0.dropFirst("CLAUDE_CONFIG_DIR=".count)) }
    }

    /// [w4] ClaudeAccounts status : Turned off, Signed in, Not signed in, Not installed (instance inconnue : rien).
    private func claudeStatus(_ c: ProviderInstanceConfig) -> String? {
        if c.enabled == false { return "Turned off" }
        guard let p = store.providers.first(where: { $0.instanceId == c.instanceId }) else { return nil }
        if !p.available { return "Not installed" }
        return p.models.isEmpty && p.authRequired == nil ? "Not signed in" : p.models.isEmpty ? nil : "Signed in"
    }

    private func status(_ p: ProviderInstanceStatus, cfg: ProviderInstanceConfig?) -> String {
        if cfg?.enabled == false { return "Turned off" }
        if !p.available { return "Not installed" }
        // NeedsExternalSetup passe avant usesCredentials.
        // Agents ACP : ce que la sonde de modèles a trouvé (liste en direct, connexion demandée...).
        if p.driverKind == "acp", p.authRequired != "credentials", p.modelSource != nil { return p.modelStatusText }
        if p.models.isEmpty {
            // [w4] External, credentials, sinon « Not signed in ».
            switch p.authRequired {
            case "credentials": return "Connect to load models"
            case "external": return "Setup needed"
            default: return "Not signed in"
            }
        }
        return "Signed in"
    }

    /// Email du compte connecté. fondationd ne l'expose pas encore ; le jeton de test `provider-email`
    /// en fournit un factice pour les captures.
    private func email(_ p: ProviderInstanceStatus, cfg: ProviderInstanceConfig?) -> String? {
        guard MSTest.on("provider-email"), cfg?.enabled != false, p.available, !p.models.isEmpty else { return nil }
        return "dev@example.com"
    }

    /// Bascule Turn on / Turn off, relue sur le démon : « Could not update provider sign-in. » si rien n'a changé.
    private func toggle(_ cfg: ProviderInstanceConfig, to enabled: Bool) {
        var c = cfg
        c.enabled = enabled
        Task {
            if !MSTest.on("providers-fail") { await store.upsertProvider(c) }
            await reload()
            if configs.first(where: { $0.instanceId == cfg.instanceId })?.enabled != enabled { error = "Could not update provider sign-in." }
        }
    }

    @ViewBuilder
    private func providerRow(_ p: ProviderInstanceStatus, cfg: ProviderInstanceConfig?, separated: Bool) -> some View {
        VStack(spacing: 0) {
            if separated { MSSeparator(icon: true) }
            HStack(spacing: MSMetrics.rowIconGap) {
                ProviderAccountMark(name: p.label, appearance: p.appearance, badgeSize: 12) {
                    MobileProviderLogo(provider: p.logoKey, size: 21, hint: p.label)
                }
                .frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                MSProviderSummary(name: p.label, status: status(p, cfg: cfg), email: email(p, cfg: cfg), note: nil)
                // Pastille Connect seulement pour un fournisseur à identifiants (usesCredentials).
                if p.available && p.models.isEmpty && p.authRequired == "credentials" && cfg?.enabled != false {
                    Button("Connect") { connecting = p }
                        .textFont(15, weight: .semibold).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 4).frame(minHeight: 36).background(MStyle.primary, in: Capsule())
                        .buttonStyle(.plain)
                        .accessibilityLabel("Connect to \(p.label)")
                }
                Menu {
                    if let cfg {
                        Button(cfg.enabled ? "Turn off" : "Turn on") { toggle(cfg, to: !cfg.enabled) }
                    }
                    if p.available && !p.models.isEmpty && cfg?.enabled != false {
                        Button { signInInfo = p.label } label: { Label("Change account", systemImage: "person.crop.circle") }
                    }
                    if p.available && !p.models.isEmpty && cfg?.enabled != false && MSProviderSignOut.supported(p.driverKind) {
                        Button(role: .destructive) { signingOut = p } label: { Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right") }
                    }
                    if let u = MSProviderDocs.url(p.driverKind) {
                        Button("Docs") { openURL(u) { ok in if !ok { error = "Could not open the provider docs." } } }
                    }
                    if !p.available, let cfg, cfg.instanceId != "replay" {
                        Button("Remove incomplete connection", role: .destructive) { Task { await store.deleteProvider(cfg.instanceId); await reload() } }
                    }
                    if !p.models.isEmpty {
                        Section("Models") { ForEach(p.models, id: \.id) { m in Text(m.id == p.defaultModel ? "\(m.label) · Default" : m.label) } }
                    }
                } label: { optionsLabel }
                .accessibilityLabel("\(p.label) account options")
            }
            .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
            .frame(minHeight: MSMetrics.hig.minRowDescribed)
        }
    }

    /// Fournisseurs configurés mais éteints : le démon ne les liste pas dans /api/providers.
    private var offConfigs: [ProviderInstanceConfig] {
        configs.filter { c in !store.providers.contains { $0.instanceId == c.instanceId } }
    }

    @ViewBuilder
    private func offRow(_ cfg: ProviderInstanceConfig, separated: Bool) -> some View {
        VStack(spacing: 0) {
            if separated { MSSeparator(icon: true) }
            HStack(spacing: MSMetrics.rowIconGap) {
                MobileProviderLogo(provider: cfg.driverKind == "acp" ? (cfg.binaryPath ?? cfg.instanceId) : cfg.driverKind, size: 21, hint: cfg.label).frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(cfg.label).textFont(MSType.body).lineLimit(1)
                    Text("Turned off").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                Menu {
                    Button("Turn on") { toggle(cfg, to: true) }
                    if let u = MSProviderDocs.url(cfg.driverKind) {
                        Button("Docs") { openURL(u) { ok in if !ok { error = "Could not open the provider docs." } } }
                    }
                } label: { optionsLabel }
                .accessibilityLabel("\(cfg.label) account options")
            }
            .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
            .frame(minHeight: MSMetrics.hig.minRowDescribed)
        }
    }

    private func reload() async {
        await store.refreshProviders()
        let fresh = await store.fetchProviderConfigs()
        guard store.isConnected || configs.isEmpty else { return } // the accounts shown stay through a cut
        configs = fresh
        loaded = true
    }
}

/// Formulaire « Add Claude account » / « Edit » (ClaudeAccounts.tsx) : nom, dossier de config,
/// couleur, libellé du badge et typographie, avec aperçu du badge.
struct MobileSettingsClaudeAccountForm: View {
    @Bindable var store: FondationStoreViewModel
    let existing: ProviderInstanceConfig?
    let onDone: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var folder = ""
    @State private var appearance = ProviderAppearance()
    @State private var failed = false

    var body: some View {
        NavigationStack {
            MSPage(spacing: 21) {
                MSSection {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Account name").textFont(MSType.footnoteMedium).foregroundStyle(MStyle.muted)
                        TextField("Name, e.g. Perso or Pro", text: $name).autocorrectionDisabled().textInputAutocapitalization(.words).accessibilityLabel("Account name")
                    }.padding(.horizontal, 16).padding(.vertical, 11)
                    MSSeparator()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Claude config folder").textFont(MSType.footnoteMedium).foregroundStyle(MStyle.muted)
                        TextField("Config folder, e.g. ~/.claude-work", text: $folder)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .textFont(15, design: .monospaced)
                            .accessibilityLabel("Claude config folder")
                    }.padding(.horizontal, 16).padding(.vertical, 11)
                    .pageInfoNote(PageInfoText.localized("Claude config folder"), "A CLAUDE_CONFIG_DIR folder already signed in on \(msHostLabel(store)).")
                }
                MSSection("Appearance", info: "Marks this account across the app.") {
                    ProviderAppearanceEditor(name: name, appearance: $appearance) {
                        MobileProviderLogo(provider: "claude", size: 22)
                    }
                    .padding(16)
                }
            }
            .navigationTitle(existing == nil ? "Add Claude account" : existing!.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "Add" : "Save") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || folder.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .alert("Could not save the Claude account.", isPresented: $failed) { Button("OK", role: .cancel) {} }
        }
        .presentationDetents([.large])
        .onAppear {
            if let e = existing {
                name = e.label
                folder = e.claudeConfigDir ?? "~/.claude"
                appearance = e.appearance
            }
        }
    }

    private func save() {
        let n = name.trimmingCharacters(in: .whitespaces), f = folder.trimmingCharacters(in: .whitespaces)
        let slug = n.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.reduce("") { $0 + String($1) }
        let id = existing?.instanceId ?? "claude-\(slug.isEmpty ? "account" : slug)"
        let base = store.providers.first { $0.driverKind == "claude" }
        var cfg = existing ?? ProviderInstanceConfig(instanceId: id, label: n, driverKind: "claude", binaryPath: nil,
                                                     args: [], defaultModel: base?.defaultModel, enabled: false)
        cfg.label = n
        cfg.claudeConfigDir = f
        cfg.appearance = appearance
        Task {
            if !MSTest.on("providers-fail") { await store.upsertProvider(cfg) }
            let configs = await store.fetchProviderConfigs()
            if let saved = configs.first(where: { $0.instanceId == id }), saved.label == n { await onDone(); dismiss() } else { failed = true }
        }
    }
}

/// Nom + état du fournisseur ; avec un email, un appui le révèle ou le masque (ProviderAccountSummary).
struct MSProviderSummary: View {
    let name: String
    let status: String
    let email: String?
    var note: String?
    @State private var revealed = false

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 2) {
            Text(name).textFont(MSType.body).foregroundStyle(MStyle.fg).lineLimit(1)
            Text(email.map { "\(status) · \(revealed ? $0 : "••••••@••••••")" } ?? status).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
            if let note { Text(note).textFont(MSType.footnote).foregroundStyle(MStyle.muted) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if let email {
            Button { revealed.toggle() } label: { content.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel([name, status, revealed ? email : nil].compactMap { $0 }.joined(separator: ", "))
                .accessibilityHint(revealed ? "Hides the account email" : "Reveals the account email")
        } else {
            content.accessibilityElement(children: .combine)
        }
    }
}

/// Déconnexion d'un fournisseur (POST /api/providers/{id}/sign-out) : le démon arrête les fils en cours
/// de ce fournisseur puis lance la commande de déconnexion de sa CLI (codex logout, claude auth logout).
enum MSProviderSignOut {
    static func supported(_ driverKind: String) -> Bool { ["claude", "codex", "replay"].contains(driverKind) }

    static func run(base: URL, instanceId: String) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("api/providers").appendingPathComponent(instanceId).appendingPathComponent("sign-out"))
        req.httpMethod = "POST"
        req.timeoutInterval = 40
        let code = ((try? await DaemonClient.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode ?? 0
        return (200..<300).contains(code)
    }
}
