import AppKit
import FondationKit
import SwiftUI

struct FondationSettingsView: View {
    @Bindable var store: FondationStoreViewModel
    @State private var newMcpName = ""
    @State private var newMcpCmd = ""
    @State private var newSchedTitle = ""
    @State private var newSchedPrompt = ""
    @State private var newSchedMinutes = 60

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("Général", systemImage: "gearshape") }

            providersTab
                .tabItem { Label("Providers", systemImage: "cpu") }

            mcpTab
                .tabItem { Label("MCP", systemImage: "puzzlepiece.extension") }

            schedulesTab
                .tabItem { Label("Schedules", systemImage: "clock.arrow.2.circlepath") }

            pairingTab
                .tabItem { Label("Appairage", systemImage: "qrcode") }

            diagnosticsTab
                .tabItem { Label("Diagnostics", systemImage: "waveform.path.ecg") }
        }
        .frame(width: 640, height: 470)
        .task {
            await store.refreshSettings()
            await store.refreshProviders()
            await store.refreshAdminData()
        }
    }

    private var generalTab: some View {
        Form {
            if let s = store.settings {
                let binding = Binding(
                    get: { store.settings ?? s },
                    set: { updated in
                        store.settings = updated
                        Task { await store.saveSettings(updated) }
                    }
                )
                Section("Apparence & Fenêtre") {
                    Picker("Thème", selection: binding.theme) {
                        Text("Système").tag("system")
                        Text("Sombre (#0D0D0C)").tag("dark")
                        Text("Clair (Warm Paper)").tag("light")
                    }
                    Toggle("Sidebar gauche transparente (Liquid Glass)", isOn: binding.translucentSidebar)
                }
                Section("Orchestration & Sécurité") {
                    Toggle("Empêcher la veille pendant le travail des agents", isOn: binding.keepAwakeWhileWorking)
                    Toggle("Streamer le raisonnement", isOn: binding.streamReasoning)
                    Toggle("Capturer automatiquement un checkpoint Git", isOn: binding.autoCaptureCheckpoints)
                    Toggle("Activer le transport QUIC (mobile 0-RTT)", isOn: binding.enableQuicTransport)
                    TextField("Éditeur externe (cursor, code, zed)", text: binding.preferredEditor)
                }
            } else {
                ProgressView("Chargement des réglages…")
            }
        }
        .formStyle(.grouped)
    }

    private var providersTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Instances de Providers (routage strict par ProviderInstanceId)")
                    .font(.headline)
                Spacer()
                Button("Rafraîchir") { Task { await store.refreshProviders() } }
            }
            List(store.providers) { p in
                HStack {
                    Circle()
                        .fill(p.available ? FondationPalette.doneGreen : FondationPalette.diffRed)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(p.label) (\(p.instanceId))").font(.body.weight(.medium))
                        Text("\(p.driverKind) · \(p.version ?? "non détecté") · \(p.models.count) modèle(s)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(p.available ? "OK" : "Absent")
                        .font(.caption.monospaced())
                        .foregroundStyle(p.available ? FondationPalette.doneGreen : .secondary)
                }
            }
        }
        .padding(16)
    }

    private var mcpTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Serveurs MCP externes configurés")
                .font(.headline)
            HStack {
                TextField("Nom (ex: github)", text: $newMcpName)
                TextField("Commande ou URL", text: $newMcpCmd)
                Button("Ajouter") {
                    let cfg = McpServerConfig(
                        name: newMcpName,
                        transport: newMcpCmd.hasPrefix("http") ? "http" : "stdio",
                        commandOrUrl: newMcpCmd,
                        args: [],
                        enabled: true
                    )
                    newMcpName = ""
                    newMcpCmd = ""
                    Task { await store.addMcpServer(cfg) }
                }
                .buttonStyle(.borderedProminent)
                .tint(FondationPalette.terracotta)
                .disabled(newMcpName.isEmpty || newMcpCmd.isEmpty)
            }
            List(store.mcpServers) { srv in
                HStack {
                    VStack(alignment: .leading) {
                        Text(srv.name).font(.body.weight(.medium))
                        Text("\(srv.transport) · \(srv.commandOrUrl)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(srv.enabled ? "Actif" : "Inactif").font(.caption)
                }
            }
        }
        .padding(16)
    }

    private var schedulesTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tâches planifiées récurrentes")
                .font(.headline)
            HStack {
                TextField("Titre", text: $newSchedTitle)
                TextField("Prompt agent…", text: $newSchedPrompt)
                Stepper("\(newSchedMinutes)m", value: $newSchedMinutes, in: 1...1440)
                Button("Créer") {
                    guard let pid = store.activeProject?.id else { return }
                    let t = newSchedTitle
                    let p = newSchedPrompt
                    newSchedTitle = ""
                    newSchedPrompt = ""
                    Task { await store.addScheduledTask(projectId: pid, title: t, prompt: p, intervalSecs: UInt64(newSchedMinutes * 60)) }
                }
                .buttonStyle(.borderedProminent)
                .tint(FondationPalette.terracotta)
                .disabled(newSchedTitle.isEmpty || newSchedPrompt.isEmpty)
            }
            List(store.schedules) { task in
                HStack {
                    VStack(alignment: .leading) {
                        Text(task.title).font(.body.weight(.medium))
                        Text("toutes les \(task.intervalSecs / 60) min · \(task.runCount) exécution(s)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Exécuter") {
                        Task { await store.runScheduleNow(task.id) }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(16)
    }

    private var pairingTab: some View {
        HStack(spacing: 24) {
            if let pair = store.pairingInfo {
                QRCodeView(payload: pair.uri)
                    .frame(width: 210, height: 210)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Appairer un iPhone ou iPad")
                        .font(.headline)
                    Text("Scannez ce QR code depuis l'application Fondation Mobile sur le même réseau LAN ou Tailscale.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Empreinte Ed25519 : \(pair.fingerprint)")
                        .font(.caption.monospaced())
                    if let ts = store.shell?.environment.tailscaleIp {
                        Text("Tailscale (passif) : \(ts)")
                            .font(.caption.monospaced())
                            .foregroundStyle(FondationPalette.doneGreen)
                    }
                    Button("Copier l'URI d'appairage") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(pair.uri, forType: .string)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(FondationPalette.terracotta)
                }
            } else {
                ProgressView("Génération du ticket Ed25519…")
            }
        }
        .padding(24)
    }

    private var diagnosticsTab: some View {
        Form {
            if let d = store.diagnostics {
                Section("Santé du daemon Rust (`fondationd`)") {
                    LabeledContent("Environnement", value: d.environmentId)
                    LabeledContent("RAM (RSS)", value: String(format: "%.2f MiB", Double(d.rssKb) / 1024.0))
                    LabeledContent("Base SQLite WAL", value: String(format: "%.1f KiB", Double(d.dbSizeBytes) / 1024.0))
                    LabeledContent("Événements journalisés", value: "\(d.totalEvents)")
                    LabeledContent("Threads actifs / archivés", value: "\(d.activeThreads) / \(d.settledThreads)")
                    LabeledContent("Terminaux PTY ouverts", value: "\(d.openTerminals)")
                    LabeledContent("Uptime", value: "\(d.uptimeSecs) s")
                }
                Section("Maintenance") {
                    Button("Compacter SQLite (WAL Truncate + VACUUM)") {
                        Task { await store.reclaimDatabaseSpace() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(FondationPalette.terracotta)
                }
            } else {
                ProgressView()
            }
        }
        .formStyle(.grouped)
    }
}
