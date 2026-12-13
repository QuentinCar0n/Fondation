import SwiftUI
import AppKit
import FondationKit

/// Réglages locaux d'un environnement (T3 : nom de machine, glyphe, épingle), enregistrés sur cet appareil.
enum EnvPrefs {
    static func name(_ envId: String) -> String { "pref.env.\(envId).name" }
    static func icon(_ envId: String) -> String { "pref.env.\(envId).icon" }
    static func pinned(_ envId: String) -> String { "pref.env.\(envId).pinned" }

    /// Glyphes T3 « Environment icon » (machine glyph : laptop, desktop, mac mini, studio, server, cloud, vm).
    static let icons: [(id: String, label: String, lucide: String)] = [
        ("laptop", "Laptop", "laptop"), ("desktop", "Desktop", "monitor"), ("mini", "Mac mini", "hard-drive"),
        ("studio", "Studio", "cpu"), ("server", "Server", "server"), ("cloud", "Cloud", "cloud"), ("vm", "Virtual machine", "layers"),
    ]

    static func lucide(_ envId: String) -> String {
        let id = UserDefaults.standard.string(forKey: icon(envId)) ?? "laptop"
        return icons.first { $0.id == id }?.lucide ?? "laptop"
    }

    static func displayName(_ envId: String, fallback: String) -> String {
        let n = UserDefaults.standard.string(forKey: name(envId)) ?? ""
        return n.isEmpty ? fallback : n
    }
}

/// Menu T3 « More actions for this machine » : Pin, Icon, Rename….
struct ThisMachineMenu: View {
    @Environment(\.colorScheme) private var scheme
    let envId: String
    let currentName: String
    @AppStorage private var pinned: Bool
    @AppStorage private var iconId: String
    @AppStorage private var nameOverride: String
    @State private var renaming = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "rename-machine"
    @State private var draft = ""

    init(envId: String, currentName: String) {
        self.envId = envId
        self.currentName = currentName
        _pinned = AppStorage(wrappedValue: false, EnvPrefs.pinned(envId))
        _iconId = AppStorage(wrappedValue: "laptop", EnvPrefs.icon(envId))
        _nameOverride = AppStorage(wrappedValue: "", EnvPrefs.name(envId))
    }

    var body: some View {
        Menu {
            Button(pinned ? "Unpin" : "Pin") { pinned.toggle() }
            Menu("Icon") {
                ForEach(EnvPrefs.icons, id: \.id) { i in
                    Button { iconId = i.id } label: {
                        if iconId == i.id { Label(i.label, systemImage: "checkmark") } else { Text(i.label) }
                    }
                }
            }
            Button("Rename…") { draft = nameOverride.isEmpty ? currentName : nameOverride; renaming = true }
        } label: {
            LucideIcon(name: "ellipsis", size: 14).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .padding(.trailing, -8)
        .accessibilityLabel("More actions for this machine")
        .sheet(isPresented: $renaming) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Rename").font(.system(size: 16, weight: .semibold))
                Text("Machine name").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                STextField(placeholder: currentName, text: $draft, width: 320).accessibilityLabel("Machine name")
                HStack {
                    Spacer()
                    SButton("Cancel") { renaming = false }
                    SButton("Save", prominent: true) {
                        let n = draft.trimmingCharacters(in: .whitespaces)
                        nameOverride = n == currentName ? "" : n
                        renaming = false
                    }
                }
            }
            .padding(20).frame(width: 380)
        }
    }
}

/// Sélecteur T3 « Environment icon » affiché en ligne de réglage.
struct EnvironmentIconPicker: View {
    let envId: String
    @AppStorage private var iconId: String

    init(envId: String) {
        self.envId = envId
        _iconId = AppStorage(wrappedValue: "laptop", EnvPrefs.icon(envId))
    }

    var body: some View {
        SPicker(value: $iconId, options: EnvPrefs.icons.map { ($0.id, $0.label) }, width: 176, label: "Environment icon",
                icon: EnvPrefs.icons.first { $0.id == iconId }?.lucide)
    }
}

// MARK: - Sharing & access : lignes T3 supplémentaires

/// Lignes T3 de Sharing & access : Showing access for, Environment icon, Reach this machine via,
/// Tailscale HTTPS (switch + port), Local environment (switch + confirmation de redémarrage), Routes.
struct SharingAccessRows: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @AppStorage("pref.access.showingFor") private var showingFor = "local"
    @AppStorage("pref.access.defaultEndpoint") private var defaultEndpoint = ""
    @AppStorage("pref.access.hiddenEndpoints") private var hiddenCSV = ""
    @AppStorage("pref.access.tailscaleHttps") private var tailscaleOn = false
    @AppStorage("pref.access.tailscalePort") private var tailscalePort = "443"
    @AppStorage("pref.localEnvironment") private var localEnvironment = true
    @State private var tailscaleSetup = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "tailscale"
    @State private var portDraft = "443"
    @State private var confirmLocal = false
    @State private var confirmTailscaleOff = false

    private var envId: String { store.shell?.environment.environmentId ?? "local" }
    private var hidden: Set<String> { Set(hiddenCSV.split(separator: ",").map(String.init)) }

    /// Adresses où ce Mac répond : routes du serveur, IP Tailscale, boucle locale.
    private var endpoints: [String] {
        var out: [String] = []
        let port = store.baseURL.port ?? 7433
        for r in store.shell?.environment.routes ?? [] where r.hasPrefix("http") && !out.contains(r) { out.append(r) }
        if let ts = store.shell?.environment.tailscaleIp { let u = "http://\(ts):\(port)"; if !out.contains(u) { out.append(u) } }
        let local = "http://127.0.0.1:\(port)"
        if !out.contains(local) { out.append(local) }
        return out
    }

    private var currentEndpoint: String {
        let visible = endpoints.filter { !hidden.contains($0) }
        return visible.contains(defaultEndpoint) ? defaultEndpoint : (visible.first ?? endpoints.first ?? "")
    }

    var body: some View {
        SRow("Showing access for", "Choose which environment's access settings this page shows.") {
            SPicker(value: $showingFor, options: [("local", EnvPrefs.displayName(envId, fallback: store.shell?.environment.name ?? "This Mac"))] + store.peers.map { ($0.environmentId, $0.name) },
                    width: 200, label: "Showing access for", icon: EnvPrefs.lucide(envId))
        }
        if showingFor != "local" {
            SRow("", "Connect to this environment to see its access settings.")
        }
        SRow("Environment icon", "Machine glyph shown in the sidebar and environment pickers.") {
            EnvironmentIconPicker(envId: envId)
        }
        SRow("Reach this machine via", "Endpoint the pairing QR code and URL use.") {
            Menu {
                ForEach(endpoints, id: \.self) { e in
                    Menu(e + (e == currentEndpoint ? " (default)" : "") + (hidden.contains(e) ? " · Hidden" : "")) {
                        Button("Set as default") { defaultEndpoint = e; setHidden(e, false) }
                        Button(hidden.contains(e) ? "Show" : "Hide") { setHidden(e, !hidden.contains(e)) }
                    }
                }
            } label: { SDropdownLabel(text: currentEndpoint, width: 240) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Reach this machine via")
        }
        SRow("Routes", "Each line from here is a saved route to an environment.") { EmptyView() }
        ForEach(endpoints, id: \.self) { e in
            HStack(spacing: 8) {
                LucideIcon(name: e.contains("127.0.0.1") ? "laptop" : "network", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                Text(e).font(.system(size: 12, design: .monospaced)).foregroundStyle(hidden.contains(e) ? SettingsColors.muted(scheme) : SettingsColors.strong(scheme))
                if e == currentEndpoint { Text("Default").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)) }
                Spacer()
                SSmallButton("Copy", icon: "copy") { SettingsShell.copy(e) }.accessibilityLabel("Copy route \(e)")
            }
            .padding(.horizontal, 16).frame(height: 28)
            .accessibilityElement(children: .contain)
        }
        SRow("Tailscale HTTPS", tailscaleOn ? "Served over HTTPS on port \(tailscalePort) of this machine's Tailscale name." : "Serve this machine over HTTPS on your tailnet with tailscale serve.") {
            SSwitch(isOn: Binding(get: { tailscaleOn }, set: { on in
                if on { portDraft = tailscalePort; tailscaleSetup = true } else { confirmTailscaleOff = true }
            }), label: "Enable Tailscale HTTPS")
        }
        SRow("Local environment", "Run agents on this computer. Turn off to use Fondation only with remote environments.") {
            SSwitch(isOn: Binding(get: { localEnvironment }, set: { _ in confirmLocal = true }), label: "Local environment")
        }
        .confirmationDialog(localEnvironment ? "Turn off the local environment?" : "Turn on the local environment?", isPresented: $confirmLocal, titleVisibility: .visible) {
            // Agit sur la machine : redémarre l'app avec ou sans serveur local.
            Button(localEnvironment ? "Restart and turn off" : "Restart and turn on", role: localEnvironment ? .destructive : nil) {
                localEnvironment.toggle()
                SettingsShell.relaunchApp()
            }
        } message: {
            Text(localEnvironment
                 ? "Fondation will restart without running a server on this computer. Any agents and terminals running here will stop, and other devices will no longer be able to connect to this computer. Your projects, history, and remote environments are unaffected."
                 : "Fondation will restart and start running a server on this computer again.")
        }
        .confirmationDialog("Disable Tailscale HTTPS?", isPresented: $confirmTailscaleOff, titleVisibility: .visible) {
            // Agit sur la machine : tailscale serve … off.
            Button("Disable", role: .destructive) {
                SettingsShell.runInTerminal("tailscale serve --https=\(tailscalePort) off")
                tailscaleOn = false
            }
        }
        .sheet(isPresented: $tailscaleSetup) { tailscaleSheet }
    }

    private var tailscaleSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enable Tailscale HTTPS").font(.system(size: 16, weight: .semibold))
            Text("Runs tailscale serve so devices on your tailnet reach this machine over HTTPS. Requires Tailscale with HTTPS certificates turned on.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
            Text("HTTPS port").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            STextField(placeholder: "443", text: $portDraft, width: 120, mono: true).accessibilityLabel("HTTPS port")
            Text(tailscaleCommand).font(.system(size: 12, design: .monospaced)).padding(8).frame(maxWidth: .infinity, alignment: .leading).sField()
            HStack {
                Spacer()
                SButton("Cancel") { tailscaleSetup = false }
                // Agit sur la machine : lance tailscale serve dans Terminal.
                SButton("Set up", prominent: true) {
                    tailscalePort = portDraft
                    SettingsShell.runInTerminal(tailscaleCommand)
                    tailscaleOn = true
                    tailscaleSetup = false
                }
                .disabled(Int(portDraft) == nil)
            }
        }
        .padding(20).frame(width: 440)
    }

    private var tailscaleCommand: String {
        "tailscale serve --bg --https=\(Int(portDraft) ?? 443) http://127.0.0.1:\(store.baseURL.port ?? 7433)"
    }

    private func setHidden(_ e: String, _ h: Bool) {
        var s = hidden
        if h { s.insert(e) } else { s.remove(e) }
        hiddenCSV = s.sorted().joined(separator: ",")
    }
}

// MARK: - Create link (Authorized clients)

/// Feuille T3 « Create link » : Client label, permissions (Read only…), puis Share / Copy link / Copy code / Show code / QR.
struct CreateLinkSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let onDone: () -> Void
    @State private var label = ""
    @State private var picked: Set<String> = ["read-only"]
    @State private var link: ScopedPairing?
    @State private var showCode = false
    @State private var creating = false
    @State private var copied = ""

    static let permissions: [(String, String, String)] = [
        ("read-only", "Read only", "View threads, files, terminals, and diagnostics."),
        ("threads", "Threads", "Start, steer, and review threads."),
        ("terminals", "Terminals", "Open and type in terminals."),
        ("files", "Files", "Read and change files."),
        ("source-control", "Source control", "Commit, push, and manage pull requests."),
        ("settings", "Settings", "Change settings and providers."),
        ("preview", "Preview", "Open and drive previews."),
        ("access", "Access", "Pair and revoke other clients."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create link").font(.system(size: 16, weight: .semibold))
            if let link {
                HStack(alignment: .top, spacing: 18) {
                    QRCodeView(payload: link.uri).frame(width: 168, height: 168)
                        .accessibilityLabel("Pairing link. Scan to open on another device")
                    VStack(alignment: .leading, spacing: 8) {
                        Text(link.label).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                        Text("\(link.scopes.count) permission\(link.scopes.count == 1 ? "" : "s") · expires in 1 hour")
                            .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        if showCode {
                            Text(link.code).font(.system(size: 20, weight: .semibold, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme))
                                .accessibilityLabel("Pairing code \(link.code)")
                        }
                        HStack(spacing: 6) {
                            ShareLink(item: link.uri) { Text("Share") }.accessibilityLabel("Share")
                            SSmallButton(copied == "link" ? "Copied" : "Copy link", icon: "copy") { SettingsShell.copy(link.uri); copied = "link" }
                        }
                        HStack(spacing: 6) {
                            SSmallButton(copied == "code" ? "Copied" : "Copy code", icon: "copy") { SettingsShell.copy(link.code); copied = "code" }
                            SSmallButton(showCode ? "Hide code" : "Show code", icon: showCode ? "eye-off" : "eye") { showCode.toggle() }
                        }
                    }
                }
            } else {
                Text("Client label").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                STextField(placeholder: "e.g. iPad", text: $label, width: 320).accessibilityLabel("Client label")
                Text("Permissions").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Self.permissions, id: \.0) { p in
                        Toggle(isOn: Binding(get: { picked.contains(p.0) }, set: { on in toggle(p.0, on) })) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.1).font(SFont.ui(13))
                                Text(p.2).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                            }
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityLabel(p.1)
                    }
                }
            }
            HStack {
                Spacer()
                if link == nil {
                    SButton("Cancel") { onDone() }
                    SButton(creating ? "Creating…" : "Create link", prominent: true) { create() }
                        .disabled(picked.isEmpty || creating)
                } else {
                    SButton("Done", prominent: true) { onDone() }
                }
            }
        }
        .padding(20).frame(width: 520)
        .task { if ProcessInfo.processInfo.environment["FONDATION_CREATELINK_AUTO"] == "1" { label = "iPad"; create() } }
    }

    /// « Read only » exclut les droits d'écriture, comme la liste T3.
    private func toggle(_ id: String, _ on: Bool) {
        if on {
            if id == "read-only" { picked = ["read-only"] } else { picked.remove("read-only"); picked.insert(id) }
        } else { picked.remove(id) }
    }

    private func create() {
        creating = true
        Task {
            link = await store.createScopedPairing(label: label.isEmpty ? "Client" : label, scopes: Array(picked))
            creating = false
            if link == nil { NSSound.beep() }
        }
    }
}

extension SettingsShell {
    /// Relance l'application (T3 « Restart and turn off / on »).
    static func relaunchApp() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; open \"\(path)\""]
        try? task.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Environments : environnements enregistrés

/// T3 « Saved environments » : par environnement Pin / Unpin, Switch on / off, More (Rename…, Hide routes,
/// Copy MCP URL, Copy trace ID, Remove from this device…), et la liste de ses routes.
struct SavedEnvironmentsSection: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var removing: (id: String, name: String)?
    @State private var renaming: (id: String, name: String)?
    @State private var draft = ""
    @State private var tick = 0

    private struct Env: Identifiable { let id: String; let name: String; let endpoint: String; let status: String }

    private var envs: [Env] {
        var out = store.peers.map { Env(id: $0.environmentId, name: $0.name, endpoint: $0.endpoint, status: $0.status) }
        // FONDATION_SETTINGS_PEERS=1 : environnement fictif pour les preuves (le daemon de démo n'a aucun pair).
        if ProcessInfo.processInfo.environment["FONDATION_SETTINGS_PEERS"] == "1" {
            out.append(Env(id: "env_studio", name: "Studio Mac", endpoint: "http://studio.local:7433", status: "paired"))
        }
        let d = UserDefaults.standard
        return out.sorted { (d.bool(forKey: EnvPrefs.pinned($0.id)) ? 0 : 1, $0.name) < (d.bool(forKey: EnvPrefs.pinned($1.id)) ? 0 : 1, $1.name) }
    }

    var body: some View {
        let _ = tick
        SSection("Saved environments") {
            if envs.isEmpty {
                SRow("No saved environments", "Click “Add environment” to pair another environment.")
            }
            ForEach(envs) { e in row(e) }
        }
        .confirmationDialog("Remove \(removing?.name ?? "") from this device?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let r = removing { Task { await store.deletePeer(r.id) } }
                removing = nil
            }
        } message: { Text("This device forgets the environment and its routes. Pair it again to reconnect.") }
        .sheet(isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Rename").font(.system(size: 16, weight: .semibold))
                STextField(placeholder: renaming?.name ?? "", text: $draft, width: 320).accessibilityLabel("Machine name")
                HStack {
                    Spacer()
                    SButton("Cancel") { renaming = nil }
                    SButton("Save", prominent: true) {
                        if let r = renaming { UserDefaults.standard.set(draft == r.name ? "" : draft, forKey: EnvPrefs.name(r.id)) }
                        renaming = nil; tick += 1
                    }
                }
            }
            .padding(20).frame(width: 380)
        }
    }

    private func row(_ e: Env) -> some View {
        let d = UserDefaults.standard
        let pinned = d.bool(forKey: EnvPrefs.pinned(e.id))
        let on = d.object(forKey: "pref.env.\(e.id).enabled") as? Bool ?? true
        let routesHidden = d.bool(forKey: "pref.env.\(e.id).routesHidden")
        let name = EnvPrefs.displayName(e.id, fallback: e.name)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                LucideIcon(name: EnvPrefs.lucide(e.id), size: 16).foregroundStyle(SettingsColors.strong(scheme))
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                    Text(on ? (e.status == "connected" ? "Connected" : "Not connected yet.") : "Switched off").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                }
                Spacer()
                SSmallButton(pinned ? "Unpin" : "Pin", icon: "pin") { d.set(!pinned, forKey: EnvPrefs.pinned(e.id)); tick += 1 }
                    .accessibilityLabel(pinned ? "Unpin \(name)" : "Pin \(name)")
                SSwitch(isOn: Binding(get: { on }, set: { d.set($0, forKey: "pref.env.\(e.id).enabled"); tick += 1 }), label: on ? "Switch off \(name)" : "Switch on \(name)")
                Menu {
                    Button("Rename…") { draft = name; renaming = (e.id, e.name) }
                    Button(routesHidden ? "Show routes" : "Hide routes") { d.set(!routesHidden, forKey: "pref.env.\(e.id).routesHidden"); tick += 1 }
                    Button("Copy MCP URL") { SettingsShell.copy((URL(string: e.endpoint) ?? store.baseURL).appendingPathComponent("mcp").absoluteString) }
                    Button("Copy trace ID") { SettingsShell.copy(e.id) }
                    Divider()
                    Button("Remove from this device…", role: .destructive) { removing = (e.id, name) }
                } label: {
                    LucideIcon(name: "ellipsis", size: 14).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More actions for \(name)")
            }
            if !routesHidden {
                Text("Routes").font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.muted(scheme)).padding(.leading, 24)
                HStack(spacing: 6) {
                    LucideIcon(name: "network", size: 12).foregroundStyle(SettingsColors.muted(scheme))
                    Text(e.endpoint).font(.system(size: 12, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme))
                }
                .padding(.leading, 24)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Route \(e.endpoint)")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }
}

// MARK: - Add environment

/// Feuille T3 « Add environment » : Remote link (Host + Pairing code, ou lien d'appairage) / SSH (hôte ou alias, Username, Port).
struct AddEnvironmentSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let onDone: () -> Void
    @State private var mode = ProcessInfo.processInfo.environment["FONDATION_ADDENV_MODE"] ?? "link"
    @State private var host = ""
    @State private var code = ""
    @State private var pairURI = ""
    @State private var sshQuery = ""
    @State private var user = NSUserName()
    @State private var port = "22"
    @State private var error: String?
    @State private var busy = false
    @State private var sshHosts: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add environment").font(.system(size: 16, weight: .semibold))
            Picker("Connection", selection: $mode) {
                Text("Remote link").tag("link")
                Text("SSH").tag("ssh")
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 240)
            if mode == "link" { linkForm } else { sshForm }
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.hex(0xF87171)) }
            HStack {
                Spacer()
                SButton("Cancel") { onDone() }
                SButton(busy ? "Adding…" : "Add environment", prominent: true) { submit() }.disabled(busy || !canSubmit)
            }
        }
        .padding(20).frame(width: 480)
        .task { sshHosts = await Self.loadSSHHosts() }
    }

    private var linkForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Enter its address and a pairing code from it instead.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            Text("Host").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            STextField(placeholder: "studio.local:7433", text: $host, width: 320, mono: true).accessibilityLabel("Host")
            Text("Pairing code").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            STextField(placeholder: "PAIRCODE", text: $code, width: 200, mono: true).accessibilityLabel("Pairing code")
            Text("Or paste a pairing link").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            STextField(placeholder: "fondation://pair?env=…&endpoint=…&pk=…", text: $pairURI, width: 440, mono: true).accessibilityLabel("Pairing link")
            Text("From Sharing & access there, or fondationd pair").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
        }
    }

    private var sshForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            STextField(placeholder: "Search hosts or type devbox", text: $sshQuery, width: 320).accessibilityLabel("Search hosts or type devbox")
            let hits = sshHosts.filter { sshQuery.isEmpty || $0.localizedCaseInsensitiveContains(sshQuery) }.prefix(6)
            if !hits.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(hits), id: \.self) { h in
                        Button { sshQuery = h } label: {
                            Text(h).font(.system(size: 12, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("SSH host \(h)")
                    }
                }
            }
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Username").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                    STextField(placeholder: "user", text: $user, width: 180).accessibilityLabel("Username")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Port").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                    STextField(placeholder: "22", text: $port, width: 80, mono: true).accessibilityLabel("Port")
                }
            }
            Text("Opens an SSH tunnel to the Fondation server on that host, then pairs over it.").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
        }
    }

    private var canSubmit: Bool {
        mode == "ssh" ? !sshQuery.isEmpty && Int(port) != nil : (!pairURI.isEmpty || (!host.isEmpty && !code.isEmpty))
    }

    private func submit() {
        error = nil
        if mode == "ssh" {
            // Agit sur la machine : ouvre un tunnel SSH dans Terminal (port local 17433 vers le serveur distant).
            let target = user.isEmpty ? sshQuery : "\(user)@\(sshQuery)"
            SettingsShell.runInTerminal("ssh -N -L 17433:127.0.0.1:7433 -p \(port) \(target)")
            host = "127.0.0.1:17433"; mode = "link"
            return
        }
        busy = true
        Task {
            defer { busy = false }
            var uri = pairURI.trimmingCharacters(in: .whitespaces)
            if uri.isEmpty {
                let base = host.hasPrefix("http") ? host : "http://\(host)"
                guard var c = URLComponents(string: base + "/api/pair/redeem") else { error = "Enter a backend host and pairing code."; return }
                c.queryItems = [URLQueryItem(name: "code", value: code)]
                guard let url = c.url, let (data, resp) = try? await URLSession.shared.data(from: url),
                      (resp as? HTTPURLResponse)?.statusCode == 200,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let u = obj["uri"] as? String
                else { error = "Failed to add backend."; return }
                uri = u
            }
            guard let comps = URLComponents(string: uri), comps.scheme == "fondation" else { error = "Enter a backend host and pairing code."; return }
            let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            guard let env = q["env"], let ep = q["endpoint"] else { error = "Failed to add backend."; return }
            await store.upsertPeer(environmentId: env, name: q["name"] ?? URL(string: ep)?.host ?? env, endpoint: ep, hostPubkeyB64: q["pk"] ?? "")
            onDone()
        }
    }

    /// Alias « Host » de ~/.ssh/config, lus hors du fil principal.
    static func loadSSHHosts() async -> [String] {
        await Task.detached(priority: .utility) {
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { line -> [String]? in
                let t = line.trimmingCharacters(in: .whitespaces)
                guard t.lowercased().hasPrefix("host ") else { return nil }
                return t.dropFirst(5).split(separator: " ").map(String.init).filter { !$0.contains("*") }
            }.flatMap { $0 }
        }.value
    }
}
