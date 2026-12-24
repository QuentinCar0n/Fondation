import AppKit
import FondationKit
import SwiftUI

/// Page Tools : copie de `_chat.settings.tools`. "MCP servers" (serveurs gérés par Fondation,
/// offerts à tous les agents) et "Found in your agents" (serveurs lus dans les configurations des
/// agents installés ; Add en fait une copie sans toucher à leurs fichiers).
struct ToolsSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String

    @State private var source = "all"
    @State private var found: [AgentMcpServer] = []
    @State private var loaded = false
    @State private var editor: McpEditorDraft?
    @State private var toRemove: McpServerConfig?
    @State private var signingIn: String?
    @State private var busy: Set<String> = []
    @State private var notice: String?
    @State private var serversChecked = false

    /// Les serveurs MCP valent pour tout l'environnement ; un projet choisi les rend en lecture seule.
    private var projectScoped: Bool { !scopeProject.isEmpty }

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: Host.current().localizedName ?? "This Mac", on: true)
        SSection("MCP servers", accessory: {
            SSmallButton("Add server", icon: "plus") { editor = McpEditorDraft() }
                .accessibilityLabel("Add server")
                .disabled(projectScoped || !store.isConnected)
        }) {
            if projectScoped {
                Text("MCP servers apply to the whole environment. Select All projects to change them.")
                    .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
            if store.mcpServers.isEmpty && !serversChecked {
                SRow("Checking your MCP servers…")
                    .accessibilityAddTraits(.updatesFrequently)
            } else if store.mcpServers.isEmpty {
                SRow("No MCP servers", store.isConnected
                     ? "Add one here, or from the servers your agents use below."
                     : "No MCP servers configured on this environment.")
            }
            ForEach(McpRowGroup.allCases, id: \.self) { g in
                let rows = store.mcpServers.filter { McpRowGroup.of($0, store.mcpSignIns[$0.name]) == g }
                if !rows.isEmpty && groupsShown > 1 {
                    Text(g.title).settingsFont(12, .medium).foregroundStyle(SettingsColors.muted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 2)
                        .accessibilityLabel(g.title)
                }
                ForEach(rows) { m in serverRow(m) }
            }
            if let notice { SRow(notice) }
        }
        SSection("Found in your agents", info: "Servers from your agents' own configs. Adding one copies it to Fondation without changing their files.", accessory: {
            SPicker(value: $source, options: [("all", "All agents")] + agentNames.map { ($0, $0) }, width: 160, label: "Show servers from")
        }) {
            if !loaded {
                SRow("Reading your agents' configs…")
            } else if visibleFound.isEmpty {
                SRow("No MCP servers found", "None of Claude, Codex, Grok Build, Kiro, Antigravity or fx names one in its config.")
            } else {
                foundTable
            }
        }
        Color.clear.frame(height: 1)
            .task {
                if store.mcpServers.isEmpty { await store.refreshAdminData() }
                serversChecked = true
                await store.refreshMcpSignIns()
                // FONDATION_MCP_SIGNIN_OPEN=<serveur> : ouvre la feuille de connexion (preuves, sans presser Sign in).
                if let s = ProcessInfo.processInfo.environment["FONDATION_MCP_SIGNIN_OPEN"], store.mcpServers.contains(where: { $0.name == s }) { signingIn = s }
                // FONDATION_MCP_EDIT=<serveur> : ouvre le dialogue Edit (preuves).
                if let s = ProcessInfo.processInfo.environment["FONDATION_MCP_EDIT"], let m = store.mcpServers.first(where: { $0.name == s }) { editor = McpEditorDraft(editing: m) }
                await store.refreshProviders()
                found = await Task.detached { AgentMcpScanner.scan() }.value
                loaded = true
            }
            .sheet(item: $editor) { d in McpServerEditor(draft: d, existing: store.mcpServers.map(\.name)) { cfg in
                var refused: String?
                if let old = d.editingName, old != cfg.name {
                    refused = await store.renameMcpServer(old, to: cfg)
                } else {
                    await store.addMcpServer(cfg)
                }
                if refused == nil { Task { await store.refreshMcpSignIns() } }
                return refused
            } }
            .sheet(isPresented: Binding(get: { signingIn != nil }, set: { if !$0 { signingIn = nil } })) {
                McpSignInSheet(server: signingIn ?? "") { Task { await store.refreshMcpSignIns() } }
                    .environment(\.timelineStore, store)
            }
            .confirmationDialog("Remove \(toRemove?.name ?? "")?", isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    if let m = toRemove { Task { await store.deleteMcpServer(m.name) } }
                    toRemove = nil
                }
            } message: {
                Text(store.mcpSignIns[toRemove?.name ?? ""]?.signIn == "signed-in"
                     ? "Agents stop getting it from Fondation, and Fondation signs out of it."
                     : "Agents stop getting it from Fondation.")
            }
    }

    private var groupsShown: Int {
        Set(store.mcpServers.map { McpRowGroup.of($0, store.mcpSignIns[$0.name]) }).count
    }

    private var agentNames: [String] {
        var seen: [String] = []
        for f in found { for a in f.agents where !seen.contains(a) { seen.append(a) } }
        return seen.sorted()
    }

    private var visibleFound: [AgentMcpServer] {
        source == "all" ? found : found.filter { $0.agents.contains(source) }
    }

    private func serverRow(_ m: McpServerConfig) -> some View {
        let local = m.transport != "http"
        let st = store.mcpSignIns[m.name]
        let status = McpStatusChip.of(m, st)
        return SRow(m.name, m.transport == "http" ? m.commandOrUrl : ([m.commandOrUrl] + m.args).joined(separator: " ")) {
            HStack(spacing: 8) {
                if let status {
                    HStack(spacing: 6) {
                        Circle().fill(status.color).frame(width: 8, height: 8)
                        Text(status.label).settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                    }
                    .help(status.detail)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(status.label)
                    .accessibilityHint(status.detail)
                }
                action(m, st)
                SSwitch(isOn: Binding(get: { m.enabled }, set: { on in
                    var c = m
                    c.enabled = on
                    Task { await store.addMcpServer(c); await store.refreshMcpSignIns() }
                }), label: "Enable \(m.name)")
                .disabled(projectScoped)
                Menu {
                    Button("Edit") { editor = McpEditorDraft(editing: m) }
                    Button("Remove", role: .destructive) { toRemove = m }
                } label: {
                    LucideIcon(name: "ellipsis", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .disabled(projectScoped)
                .accessibilityLabel("More for \(m.name)")
            }
        }
        .titleExtra {
            LucideIcon(name: local ? "terminal" : "globe", size: 13).foregroundStyle(SettingsColors.muted(scheme))
        }
    }

    /// « Sign out » (connecté), « Sign in » (à connecter), « Check again » (injoignable).
    @ViewBuilder private func action(_ m: McpServerConfig, _ st: McpSignInState?) -> some View {
        let isBusy = busy.contains(m.name)
        if st?.signIn == "signed-in" {
            SSmallButton(isBusy ? "Signing out…" : "Sign out") {
                busy.insert(m.name)
                Task {
                    if case .failure = await store.mcpSignOut(server: m.name) { notice = "Couldn't sign out of \(m.name)." }
                    busy.remove(m.name)
                }
            }
            .disabled(isBusy)
            .accessibilityLabel("Sign out of \(m.name)")
        } else if st?.signIn == "signed-out" && st?.unavailable == nil {
            SSmallButton("Sign in", prominent: true) { signingIn = m.name }
                .accessibilityLabel("Sign in to \(m.name)")
        } else if st?.signIn == "unreachable" {
            SSmallButton(isBusy ? "Checking…" : "Check again") {
                busy.insert(m.name)
                Task { _ = await store.mcpCheckSignIn(server: m.name); busy.remove(m.name) }
            }
            .disabled(isBusy)
            .accessibilityLabel("Check \(m.name) again")
        }
    }

    private var foundTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text("Server").frame(width: 184, alignment: .leading)
                Text("Address or command").frame(maxWidth: .infinity, alignment: .leading)
                Text("From").frame(width: 168, alignment: .leading)
                Color.clear.frame(width: 46)
            }
            .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
            .padding(.horizontal, 16)
            .frame(height: 32)
            ForEach(visibleFound) { f in
                Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1)
                let added = store.mcpServers.contains { $0.name == f.name }
                HStack(spacing: 16) {
                    HStack(spacing: 8) {
                        LucideIcon(name: f.url != nil ? "globe" : "terminal", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                        Text(f.name).settingsFont(14, .medium).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
                    }
                    .frame(width: 184, alignment: .leading)
                    Text(f.address).textFont(12, design: .monospaced).foregroundStyle(SettingsColors.muted(scheme))
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(f.agents.joined(separator: ", ")).settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                        .lineLimit(1)
                        .frame(width: 168, alignment: .leading)
                    SSmallButton(added ? "Added" : "Add") { editor = McpEditorDraft(found: f) }
                        .disabled(added)
                        .help(added ? "Already in Fondation." : "")
                        .accessibilityLabel("Add \(f.name) to Fondation")
                        .frame(width: 46, alignment: .trailing)
                }
                .padding(.horizontal, 16)
                .frame(height: 42)
            }
        }
    }
}

// ── État OAuth des serveurs ──

/// Groupes de la liste : « Signed in », « Needs sign-in », « Other servers ».
enum McpRowGroup: CaseIterable {
    case signedIn, needsSignIn, other

    static func of(_ m: McpServerConfig, _ st: McpSignInState?) -> McpRowGroup {
        guard let st else { return .other }
        if st.signIn == "signed-in" && st.unavailable == nil { return .signedIn }
        if st.signIn == "signed-out" { return .needsSignIn }
        return .other
    }

    var title: String {
        switch self {
        case .signedIn: "Signed in"
        case .needsSignIn: "Needs sign-in"
        case .other: "Other servers"
        }
    }
}

/// Pastille d'état (point coloré + libellé, détail en infobulle).
struct McpStatusChip {
    let label: String
    let detail: String
    let color: Color

    static func of(_ m: McpServerConfig, _ st: McpSignInState?) -> McpStatusChip? {
        let held = st?.signIn == "signed-in"
        let gray = Color.gray.opacity(0.6), amber = FStyle.hex(0xF59E0B), green = FStyle.hex(0x22C55E)
        if !m.enabled {
            return held ? .init(label: "Turned off", detail: "Turned off in settings. Fondation still holds its sign-in.", color: gray)
                        : .init(label: "Turned off", detail: "Turned off in settings.", color: gray)
        }
        if m.transport != "http" {
            return held ? .init(label: "Local", detail: "Runs on this machine. Fondation still holds its sign-in.", color: gray)
                        : .init(label: "Local", detail: "Runs on this machine; agents start it themselves.", color: gray)
        }
        switch (st?.unavailable, st?.signIn) {
        case ("insecure-address", _):
            return held ? .init(label: "Plain HTTP", detail: "Plain HTTP to another machine; Fondation won't send it a sign-in. Fondation still holds its sign-in.", color: amber)
                        : .init(label: "Plain HTTP", detail: "Plain HTTP to another machine; Fondation won't send it a sign-in.", color: amber)
        case ("uses-headers", _):
            return .init(label: "Uses headers", detail: "Uses the headers set here. Every agent gets it.", color: green)
        case (_, "unreachable"):
            return .init(label: "Unreachable", detail: "Couldn't reach it to check for a sign-in.", color: amber)
        case (_, "no-sign-in"):
            return .init(label: "No sign-in", detail: "Needs no sign-in. Every agent gets it.", color: green)
        default:
            return nil
        }
    }
}

// ── Serveurs trouvés dans les configurations des agents ──

struct AgentMcpServer: Identifiable, Hashable {
    var id: String { name + "|" + address }
    let name: String
    var command: String?
    var args: [String] = []
    var url: String?
    var agents: [String]
    /// Clés de la config de l'agent que Fondation ne reprend pas.
    var dropped: [String] = []
    var address: String { url ?? ([command ?? ""] + args).joined(separator: " ") }
}

enum AgentMcpScanner {
    /// Lit Codex (`~/.codex/config.toml`), Claude (`~/.claude.json`), Kiro (`~/.kiro/settings/mcp.json`)
    /// et Antigravity (`~/.gemini/antigravity/mcp_config.json`). Fusionne les serveurs identiques.
    static func scan() -> [AgentMcpServer] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var all: [AgentMcpServer] = []
        if let toml = try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8) {
            all += codex(toml)
        }
        for (agent, path) in [("Claude", ".claude.json"), ("Kiro", ".kiro/settings/mcp.json"), ("Antigravity", ".gemini/antigravity/mcp_config.json")] {
            if let data = try? Data(contentsOf: home.appendingPathComponent(path)),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let servers = obj["mcpServers"] as? [String: Any] {
                for (name, v) in servers.sorted(by: { $0.key < $1.key }) {
                    guard let d = v as? [String: Any] else { continue }
                    let kept: Set<String> = ["command", "args", "url", "serverUrl", "type"]
                    all.append(AgentMcpServer(name: name, command: d["command"] as? String, args: d["args"] as? [String] ?? [],
                                              url: (d["url"] as? String) ?? (d["serverUrl"] as? String), agents: [agent],
                                              dropped: d.keys.filter { !kept.contains($0) }.sorted()))
                }
            }
        }
        var merged: [AgentMcpServer] = []
        for s in all {
            if let i = merged.firstIndex(where: { $0.name == s.name && $0.address == s.address }) {
                if !merged[i].agents.contains(s.agents[0]) { merged[i].agents.append(s.agents[0]) }
            } else {
                merged.append(s)
            }
        }
        return merged.sorted { $0.name < $1.name }
    }

    /// Analyse minimale des tables `[mcp_servers.<nom>]` (command, args, url).
    static func codex(_ toml: String) -> [AgentMcpServer] {
        var out: [AgentMcpServer] = []
        var current: AgentMcpServer?
        func flush() { if let c = current, c.command != nil || c.url != nil { out.append(c) }; current = nil }
        for raw in toml.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                flush()
                let inner = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                let parts = inner.split(separator: ".", maxSplits: 1).map(String.init)
                if parts.count == 2, parts[0] == "mcp_servers", !parts[1].contains(".") {
                    current = AgentMcpServer(name: parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")), agents: ["Codex"])
                }
                continue
            }
            guard current != nil, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "command": current?.command = unquote(value)
            case "url": current?.url = unquote(value)
            case "args": current?.args = array(value)
            default: if !key.isEmpty, !key.hasPrefix("#"), current?.dropped.contains(key) == false { current?.dropped.append(key) }
            }
        }
        flush()
        return out
    }

    private static func unquote(_ s: String) -> String {
        var v = s
        if let hash = v.range(of: " #") { v = String(v[..<hash.lowerBound]) }
        return v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
    }

    private static func array(_ s: String) -> [String] {
        guard let data = s.replacingOccurrences(of: "'", with: "\"").data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return list
    }
}

// ── Fenêtre Add / Edit ──

struct McpEditorDraft: Identifiable {
    let id = UUID()
    var title = "Add an MCP server"
    var subtitle = "Every agent in this environment gets it."
    var name = ""
    var kind = "local"         // "local" | "http"
    var command = ""
    var args = ""
    var url = ""
    var editingName: String?
    /// The server as the daemon keeps it, to know which saved secrets stay.
    var stored: McpServerConfig?
    /// A server that is off stays off when it is edited.
    var enabled = true
    /// Réglages de l'agent que la copie ne garde pas (import depuis « Found in your agents »).
    var dropped: [String] = []
    /// Une seule liste, affichée « Headers » pour une URL et « Environment variables » pour une commande.
    var variables: [McpVariable] = []
    /// « Client registration » : "automatic" | "manual".
    var registration = "automatic"
    var clientId = ""
    var clientSecret = ""
    var clientSecretSaved = false
    var issuer = ""
    var tokenEndpoint = ""

    init() {}

    init(found f: AgentMcpServer) {
        title = "Add \(f.name) to Fondation"
        subtitle = "Every agent gets it from Fondation. The agent's own config stays as it is."
        name = f.name
        kind = f.url != nil ? "http" : "local"
        command = f.command ?? ""
        args = f.args.joined(separator: "\n")
        url = f.url ?? ""
        dropped = f.dropped
    }

    init(editing m: McpServerConfig) {
        title = "Edit \(m.name)"
        name = m.name
        kind = m.transport == "http" ? "http" : "local"
        command = m.transport == "http" ? "" : m.commandOrUrl
        args = m.args.joined(separator: "\n")
        url = m.transport == "http" ? m.commandOrUrl : ""
        editingName = m.name
        stored = m
        enabled = m.enabled
        let source = m.transport == "http" ? m.headers : m.env
        variables = source.keys.sorted().map { k in
            let secret = m.secretKeys.contains(k)
            return McpVariable(name: k, value: source[k] ?? "", sensitive: secret, saved: secret)
        }
        if let o = m.oauth {
            registration = "manual"
            clientId = o.clientId
            clientSecretSaved = o.clientSecretSaved
            issuer = o.issuer ?? ""
            tokenEndpoint = o.tokenEndpoint ?? ""
        }
    }

    /// Valeur envoyée au daemon : nil = Automatic ; un secret vide déjà enregistré est gardé.
    var oauth: McpServerOAuth? {
        guard kind == "http", registration == "manual" else { return nil }
        let t = { (s: String) -> String? in let v = s.trimmingCharacters(in: .whitespaces); return v.isEmpty ? nil : v }
        return McpServerOAuth(clientId: clientId.trimmingCharacters(in: .whitespaces), clientSecret: clientSecret,
                              issuer: t(issuer), tokenEndpoint: t(tokenEndpoint),
                              clientSecretSaved: clientSecret.isEmpty && clientSecretSaved)
    }

    /// Transport, address and client as they are now in the window.
    private var target: McpServerConfig {
        McpServerConfig(name: name, transport: kind == "http" ? "http" : "stdio", commandOrUrl: kind == "http" ? url : command,
                        args: [], enabled: enabled, oauth: oauth)
    }
    /// A saved secret stays only at the address it was made for, under its own name.
    func keepsSaved(_ v: McpVariable) -> Bool { v.keepsSaved && stored?.keepsSecrets(in: target) == true }
    var keepsClientSecret: Bool { stored?.keepsClientSecret(in: target) == true }
}

/// Ligne « Header name / Value / Secret / Remove » du dialogue serveur.
struct McpVariable: Identifiable, Equatable {
    let id = UUID()
    var name = ""
    var value = ""
    var sensitive = false
    /// Secret déjà enregistré par le daemon : valeur vide = garder l'ancienne.
    var saved = false
    var originalName = ""

    /// Une nouvelle ligne est secrète par défaut.
    init(name: String = "", value: String = "", sensitive: Bool = true, saved: Bool = false) {
        self.name = name; self.value = value; self.sensitive = sensitive; self.saved = saved; originalName = name
    }

    /// Un secret enregistré n'est gardé que si son nom ne change pas.
    var keepsSaved: Bool { saved && sensitive && name == originalName }
}

struct McpServerEditor: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State var draft: McpEditorDraft
    /// Les erreurs des lignes n'apparaissent qu'après un Save refusé.
    @State private var showProblems = false
    @State private var saving = false
    /// Why the daemon refused. The sheet stays, with what the person typed.
    @State private var refused: String?
    let existing: [String]
    let onSave: (McpServerConfig) async -> String?

    private var nameError: String? {
        let n = draft.name
        if n.isEmpty { return nil }
        if n.contains(" ") { return "Give it a name without spaces." }
        if n.range(of: "^[a-z][a-z0-9_-]*$", options: .regularExpression) == nil { return "Use lowercase letters, digits, - and _, starting with a letter." }
        if n != draft.editingName && existing.contains(n) { return "Fondation already has a server with this name." }
        return nil
    }

    /// Problème d'une ligne, textes (name / duplicate / value).
    private func problem(_ v: McpVariable) -> String? {
        let n = v.name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty || n.contains(" ") { return "Give it a name without spaces." }
        if draft.variables.filter({ $0.name.trimmingCharacters(in: .whitespaces) == n }).count > 1 { return "This name is already used above." }
        if v.value.isEmpty && !draft.keepsSaved(v) { return "Enter a value, or remove it." }
        return nil
    }

    private var valid: Bool {
        guard !draft.name.isEmpty, nameError == nil else { return false }
        if draft.kind == "http" { return draft.url.hasPrefix("http://") || draft.url.hasPrefix("https://") }
        return !draft.command.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(draft.title).settingsFont(16, .semibold).foregroundStyle(SettingsColors.strong(scheme))
                Text(draft.subtitle).settingsFont(13).foregroundStyle(SettingsColors.muted(scheme))
                if !draft.dropped.isEmpty {
                    let settings = draft.dropped.joined(separator: ", ")
                    Text("Fondation doesn't keep these settings: \(settings).")
                        .settingsFont(12).foregroundStyle(FStyle.hex(0xF59E0B))
                }
            }
            field("Name", error: nameError) { STextField(placeholder: "github", text: $draft.name, width: nil, mono: true) }
            field("How Fondation reaches it") {
                SPicker(value: $draft.kind, options: [("local", "Command"), ("http", "URL")], width: 160, label: "How Fondation reaches it")
            }
            if draft.kind == "http" {
                field("URL", error: draft.url.isEmpty || draft.url.hasPrefix("http") ? nil : "Enter an http:// or https:// URL.") {
                    STextField(placeholder: "https://example.com/mcp", text: $draft.url, width: nil, mono: true)
                }
            } else {
                field("Command", error: showProblems && draft.command.trimmingCharacters(in: .whitespaces).isEmpty ? "Enter the command that starts the server." : nil) { STextField(placeholder: "npx", text: $draft.command, width: nil, mono: true) }
                field("Arguments, one per line") {
                    TextEditor(text: $draft.args)
                        .textFont(12, design: .monospaced)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(height: 72)
                        .sField()
                }
            }
            variablesSection
            if draft.kind == "http" { registrationSection }
            if let refused { Text(refused).settingsFont(12).foregroundStyle(FStyle.hex(0xF87171)) }
            HStack {
                Spacer()
                SButton("Cancel") { dismiss() }
                SButton(draft.editingName == nil ? "Add server" : "Save", prominent: true) {
                    if draft.variables.contains(where: { problem($0) != nil }) { showProblems = true; return }
                    if clientIdError != nil { showProblems = true; return }
                    if !valid { showProblems = true; return }
                    let isHTTP = draft.kind == "http"
                    var pairs: [String: String] = [:]
                    var secrets: [String] = []
                    for v in draft.variables {
                        let n = v.name.trimmingCharacters(in: .whitespaces)
                        pairs[n] = v.value
                        if v.sensitive { secrets.append(n) }
                    }
                    let server = McpServerConfig(
                        name: draft.name,
                        transport: isHTTP ? "http" : "stdio",
                        commandOrUrl: isHTTP ? draft.url : draft.command.trimmingCharacters(in: .whitespaces),
                        args: isHTTP ? [] : draft.args.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                        enabled: draft.enabled,
                        env: isHTTP ? [:] : pairs,
                        headers: isHTTP ? pairs : [:],
                        secretKeys: secrets,
                        oauth: draft.oauth
                    )
                    saving = true
                    Task {
                        refused = await onSave(server)
                        saving = false
                        if refused == nil { dismiss() }
                    }
                }
                .disabled(saving || draft.name.isEmpty || nameError != nil)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    /// Section « Headers » (URL) ou « Environment variables » (Command), bouton « Add header / Add variable ».
    @ViewBuilder private var variablesSection: some View {
        let http = draft.kind == "http"
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(http ? "Headers" : "Environment variables").settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                SButton(http ? "Add header" : "Add variable", systemImage: "plus") { draft.variables.append(McpVariable()) }
            }
            ForEach($draft.variables) { $v in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        TextField(http ? "Authorization" : "API_KEY", text: $v.name)
                            .textFieldStyle(.plain).textFont(12, design: .monospaced)
                            .padding(.horizontal, 8).frame(width: 150, height: 26).sField()
                            .accessibilityLabel(http ? "Header name" : "Variable name")
                        Group {
                            if v.sensitive {
                                SecureField(draft.keepsSaved(v) ? "Saved. Type to replace it." : "Value", text: $v.value)
                            } else {
                                TextField(draft.keepsSaved(v) ? "Saved. Type to replace it." : "Value", text: $v.value)
                            }
                        }
                        .textFieldStyle(.plain).textFont(12, design: .monospaced)
                        .padding(.horizontal, 8).frame(height: 26).frame(maxWidth: .infinity).sField()
                        .accessibilityLabel(http ? "Value of header \(v.name)" : "Value of \(v.name)")
                        Toggle("Secret", isOn: $v.sensitive).toggleStyle(.checkbox)
                            .settingsFont(13).foregroundStyle(SettingsColors.strong(scheme))
                        Button { draft.variables.removeAll { $0.id == v.id } } label: {
                            Image(systemName: "xmark").glyphFont(11, weight: .medium).foregroundStyle(SettingsColors.muted(scheme))
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(http ? "Remove header" : "Remove variable")
                    }
                    if showProblems, let p = problem(v) { Text(p).settingsFont(12).foregroundStyle(FStyle.hex(0xF87171)) }
                }
            }
            if !draft.variables.isEmpty {
                (Text("Write ") + Text("${NAME}").monospaced() + Text(" to read a value from the environment's variables instead of saving it here."))
                    .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
            }
        }
    }

    private var clientIdError: String? {
        draft.kind == "http" && draft.registration == "manual" && draft.clientId.trimmingCharacters(in: .whitespaces).isEmpty
            ? "Enter the client ID you registered." : nil
    }

    /// Section « Client registration » : Automatic / Manual (Client ID, Client secret, Issuer, Token endpoint).
    @ViewBuilder private var registrationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Client registration").settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                SPicker(value: $draft.registration, options: [("automatic", "Automatic"), ("manual", "Manual")], width: 140, label: "Client registration")
            }
            Text(draft.registration == "manual"
                 ? "Use a client you registered with the server, for servers such as Google's that don't let Fondation register one."
                 : "Fondation registers a client itself when the server signs in with OAuth and allows it.")
                .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
            if draft.registration == "manual" {
                field("Client ID", error: showProblems ? clientIdError : nil) {
                    STextField(placeholder: "", text: $draft.clientId, width: nil, mono: true)
                        .accessibilityLabel("Client ID")
                }
                field("Client secret") {
                    SecureField(draft.keepsClientSecret ? "Saved. Type to replace it." : "Only if the client has one", text: $draft.clientSecret)
                        .textFieldStyle(.plain).textFont(12, design: .monospaced)
                        .padding(.horizontal, 8).frame(height: 28).sField()
                        .accessibilityLabel("Client secret")
                }
                field("Issuer, if not the server's own") {
                    STextField(placeholder: "https://accounts.example.com", text: $draft.issuer, width: nil, mono: true)
                        .accessibilityLabel("Issuer, if not the server's own")
                }
                field("Token endpoint, if not on the issuer's address") {
                    STextField(placeholder: "https://oauth2.example.com/token", text: $draft.tokenEndpoint, width: nil, mono: true)
                        .accessibilityLabel("Token endpoint, if not on the issuer's address")
                }
            }
        }
    }

    private func field<V: View>(_ label: String, error: String? = nil, @ViewBuilder content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
            content()
            if let error { Text(error).settingsFont(12).foregroundStyle(FStyle.hex(0xF87171)) }
        }
    }
}
