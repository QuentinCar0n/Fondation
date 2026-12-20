import AppKit
import FondationKit
import SwiftUI

// Connecteurs d'appareil sur Mac (réglages > Customize > Connectors) : liste des sources, puis
// détail d'un connecteur (explication, ce que les agents lisent, interrupteur, portée, « Test »,
// journal d'accès, Disconnect). Le Mac répond lui-même aux outils fondation-device de ses
// connecteurs ; le canal et les invites d'approbation sont dans FondationKit (DeviceConnectors.swift).

struct MacConnectorsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var selected: DeviceConnectorKind?
    private let service = DeviceConnectorService.shared

    var body: some View {
        Group {
            if let kind = selected {
                MacConnectorDetail(kind: kind) { selected = nil }
            } else {
                list
            }
        }
        .task {
            service.start(baseURL: store.baseURL)
            await service.refreshVault()
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            SSection("Connectors", subtitle: "Data on this Mac that agents can use through the fondation-device tools. Contacts, precise Location and secrets ask you first. Nothing is sent to any other service.") {
                ForEach(DeviceConnectorKind.allCases) { kind in
                    MacConnectorRow(kind: kind) { selected = kind }
                }
            }
            if !service.otherDevices.isEmpty {
                SSection("On your other devices") {
                    ForEach(service.otherDevices) { d in
                        SRow(d.name, Self.summary(d)) {
                            Text(d.online ? "Online" : "Offline").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
                        }
                    }
                }
                .advancedOnly()
            }
        }
    }

    static func summary(_ d: RemoteConnectorDevice) -> String {
        let on = d.connectors.filter { $0.enabled && $0.status == "connected" }
            .compactMap { DeviceConnectorKind(rawValue: $0.kind)?.title }
        return on.isEmpty ? "No connector on" : on.joined(separator: ", ")
    }
}

/// Ligne : icône d'app, titre, état à droite (bleu pour une action), chevron.
struct MacConnectorRow: View {
    @Environment(\.colorScheme) private var scheme
    let kind: DeviceConnectorKind
    let open: () -> Void
    private let service = DeviceConnectorService.shared

    var body: some View {
        let status = service.status(for: kind)
        Button(action: open) {
            HStack(spacing: 12) {
                DeviceConnectorIcon(kind: kind, size: 28)
                Text(kind.title).font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer(minLength: 8)
                Text(status.label).font(SFont.ui(13, status.isAction ? .medium : .regular))
                    .foregroundStyle(status.isAction ? FStyle.accent(scheme) : SettingsColors.muted(scheme))
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(SettingsColors.muted(scheme).opacity(0.6))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(kind.title), \(status.label)")
    }
}

struct MacConnectorDetail: View {
    @Environment(\.colorScheme) private var scheme
    let kind: DeviceConnectorKind
    let back: () -> Void
    private let service = DeviceConnectorService.shared
    @State private var preview: String?
    @State private var testing = false
    @State private var log: [ConnectorAccessLogEntry] = []
    @State private var confirmDisconnect = false
    @State private var newName = ""
    @State private var newValue = ""
    @State private var newNote = ""
    @State private var vaultError: String?
    @State private var deleting: VaultSecretInfo?
    @State private var source: String?

    private var status: ConnectorDisplayStatus { service.status(for: kind) }
    private var settings: ConnectorSettings { service.settings(for: kind) }

    var body: some View {
        if let source {
            MacPasswordSourceDetail(id: source) { self.source = nil }
        } else {
            page
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 0) {
            SGhostButton("Connectors", icon: "chevron.left", action: back).padding(.horizontal, 10).padding(.bottom, 12)
            header
            switch service.providers.availability(kind) {
            case .unavailable(let why):
                SSection("Status") { SRow("Unavailable", why) }
                reads
            case .comingSoon(let why):
                SSection("Status") { SRow("Coming soon", why) }
                reads
            case .available:
                if kind == .passwords { vault } else { connector }
            }
        }
        .task(id: service.authRevision) { log = await service.accessLog(kind) }
        .confirmationDialog("Disconnect \(kind.title)?", isPresented: $confirmDisconnect) {
            Button("Disconnect", role: .destructive) { Task { await service.disconnect(kind) } }
        } message: {
            Text("Agents lose access and every \"Always for this thread\" is forgotten. To remove the system permission too, open System Settings > Privacy & Security.")
        }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) {
                if let d = deleting { Task { _ = await service.deleteSecret(d.name) } }
                deleting = nil
            }
        } message: {
            Text("The secret is removed from this Mac's Keychain.")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            DeviceConnectorIcon(kind: kind, size: 48)
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title).font(SFont.ui(18, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Text(kind.explanation).font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 620, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
    }

    private var reads: some View {
        SSection("What agents can read") {
            ForEach(Array(kind.agentReads.enumerated()), id: \.offset) { _, line in SRow(line) }
        }
    }

    // MARK: Connecteurs système

    @ViewBuilder
    private var connector: some View {
        SSection("Access") {
            SRow("Let agents use \(kind.title)", status == .notAllowed ? "Access is off in System Settings > Privacy & Security. Turn it on there, then come back." : status.label) {
                SSwitch(isOn: Binding(get: { settings.enabled && status == .connected }, set: { on in
                    Task { on ? await service.connect(kind) : await service.disconnect(kind) }
                }), label: "Let agents use \(kind.title)")
            }
            if status == .notAllowed {
                SRow("Privacy settings") {
                    SButton("Open System Settings") { NSWorkspace.shared.open(Self.privacyURL(kind)) }
                }
            }
        }
        reads
        if settings.enabled, status == .connected {
            scope
            test
        }
        logSection
        if settings.enabled {
            SSection("Disconnect") {
                SRow("Disconnect \(kind.title)", "Agents lose access to \(kind.title) on this Mac.") {
                    SButton("Disconnect", destructive: true) { confirmDisconnect = true }
                }
            }
        }
        Text("Agent tools: \(kind.tools.joined(separator: ", "))").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            .padding(.horizontal, 16)
    }

    static func privacyURL(_ kind: DeviceConnectorKind) -> URL {
        let anchor = switch kind {
        case .calendar: "Privacy_Calendars"
        case .reminders: "Privacy_Reminders"
        case .contacts: "Privacy_Contacts"
        case .location: "Privacy_LocationServices"
        default: "Privacy"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }

    @ViewBuilder
    private var scope: some View {
        switch kind {
        case .calendar:
            sources("Calendars", service.providers.calendars(), settings.calendarIDs) { ids in service.update(.calendar) { $0.calendarIDs = ids } }
        case .reminders:
            sources("Lists", service.providers.reminderLists(), settings.reminderListIDs) { ids in service.update(.reminders) { $0.reminderListIDs = ids } }
        case .location:
            SSection("Precision") {
                SRow("Precise location", "Off: rounded to about 1 km. On: exact position, and each read asks you first unless you allow it for a thread.") {
                    SSwitch(isOn: Binding(get: { settings.precise }, set: { v in service.update(.location) { $0.precise = v } }), label: "Precise location")
                }
            }
        case .contacts:
            SSection("Shared fields", subtitle: "Names and organizations are always shared with a search you approve.") {
                SRow("Email addresses") {
                    SSwitch(isOn: Binding(get: { settings.contactEmails }, set: { v in service.update(.contacts) { $0.contactEmails = v } }), label: "Email addresses")
                }
                SRow("Phone numbers") {
                    SSwitch(isOn: Binding(get: { settings.contactPhones }, set: { v in service.update(.contacts) { $0.contactPhones = v } }), label: "Phone numbers")
                }
            }
        default:
            EmptyView()
        }
    }

    private func sources(_ title: String, _ list: [DeviceConnectorProviders.NamedSource], _ selected: [String]?, apply: @escaping ([String]?) -> Void) -> some View {
        SSection(title, subtitle: "Only the \(title.lowercased()) turned on here are shared.") {
            SRow("All \(title.lowercased())") {
                SSwitch(isOn: Binding(get: { selected == nil }, set: { all in apply(all ? nil : list.map(\.id)) }), label: "All \(title.lowercased())")
            }
            ForEach(list) { src in
                SRow(src.title) {
                    SSwitch(isOn: Binding(get: { selected?.contains(src.id) ?? true }, set: { on in
                        var ids = Set(selected ?? list.map(\.id))
                        if on { ids.insert(src.id) } else { ids.remove(src.id) }
                        apply(ids.count == list.count ? nil : list.map(\.id).filter(ids.contains))
                    }), label: src.title)
                    .disabled(selected == nil)
                    .opacity(selected == nil ? 0.5 : 1)
                }
            }
        }
    }

    private var test: some View {
        SSection("Test", subtitle: "Runs the tool on this Mac with default arguments and shows what an agent would get. Nothing is sent.", accessory: {
            SSmallButton(testing ? "Testing…" : "Test") {
                testing = true
                Task { preview = await service.testPreview(kind); testing = false }
            }
            .disabled(testing)
        }) {
            if let preview {
                ScrollView {
                    Text(preview.count > 6000 ? String(preview.prefix(6000)) + "\n…" : preview)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(SettingsColors.strong(scheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .frame(maxHeight: 280)
            } else {
                SRow("No preview yet", "Press Test.")
            }
        }
    }

    private var logSection: some View {
        SSection("Access log") {
            if log.isEmpty {
                SRow("No agent has used \(kind.title) yet.")
            } else {
                ForEach(log) { e in SRow(e.line(), e.deviceName ?? "") }
            }
        }
    }

    // MARK: Coffre

    @ViewBuilder
    private var vault: some View {
        SSection("Sources", subtitle: "Each source has its own switch. Lists show names only; every value asks you first, in Fondation or in OnePass.") {
            ForEach(service.passwordSources) { src in
                MacPasswordSourceRow(source: src, open: src.id == "vault" ? nil : { source = src.id })
            }
            if service.passwordSources.isEmpty {
                SRow("Loading sources…")
            }
        }
        .task { await service.refreshPasswordSources() }
        SSection("Fondation vault", subtitle: "Values live in this Mac's Keychain, never in a chat. An agent asks for a secret by name and gets it only after you approve that use, as a private file or a one-use reference.") {
            ForEach(service.vault) { s in
                SRow(s.name, MacConnectorDetail.secretLine(s)) {
                    SIconButton(icon: "trash", label: "Delete \(s.name)") { deleting = s }
                }
            }
            SStackRow("Add a secret", "Letters, digits and _, like an environment variable: GITHUB_TOKEN.") {
                HStack(spacing: 8) {
                    STextField(placeholder: "NAME", text: $newName, width: 180, mono: true)
                    SecureField("", text: $newValue, prompt: Text("Value"))
                        .textFieldStyle(.plain).font(SFont.ui(14))
                        .padding(.horizontal, 11).frame(width: 200, height: 28).sField()
                    STextField(placeholder: "Description (optional)", text: $newNote, width: 200)
                    SButton("Add", prominent: true) {
                        Task {
                            vaultError = await service.saveSecret(name: newName.trimmingCharacters(in: .whitespaces), value: newValue, description: newNote)
                            if vaultError == nil { newName = ""; newValue = ""; newNote = "" }
                        }
                    }
                    .disabled(newName.isEmpty || newValue.isEmpty)
                }
                if let vaultError { Text(vaultError).font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF87171)) }
            }
        }
        reads
        logSection
    }

    static func secretLine(_ s: VaultSecretInfo) -> String {
        var parts: [String] = []
        if !s.description.isEmpty { parts.append(s.description) }
        parts.append(s.lastUsedMs.map { "Used " + ConnectorAccessLogEntry.relativeText(ms: $0) } ?? "Never used")
        return parts.joined(separator: " · ")
    }
}

// MARK: - Sources de mots de passe

/// Ligne d'une source : icône, titre, état et nombre d'items, interrupteur, chevron.
struct MacPasswordSourceRow: View {
    @Environment(\.colorScheme) private var scheme
    let source: PasswordSourceInfo
    let open: (() -> Void)?
    private let service = DeviceConnectorService.shared

    var body: some View {
        HStack(spacing: 12) {
            MacPasswordSourceIcon(id: source.id, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.title).font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                Text(source.line).font(SFont.ui(12)).foregroundStyle(source.isConnected || !source.enabled ? SettingsColors.muted(scheme) : FStyle.accent(scheme))
            }
            Spacer(minLength: 8)
            SSwitch(isOn: Binding(get: { source.enabled }, set: { v in Task { await service.setPasswordSourceEnabled(source.id, v) } }), label: "Let agents use \(source.title)")
                .disabled(source.id == "vault" && source.status == "setup")
            if let open {
                Button(action: open) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(SettingsColors.muted(scheme).opacity(0.6))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(source.title)")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { open?() }
        .accessibilityElement(children: .contain)
    }
}

/// Icône de l'app quand elle est installée, sinon un symbole.
struct MacPasswordSourceIcon: View {
    let id: String
    let size: CGFloat

    var body: some View {
        let path = id == "onepass" ? "/Applications/OnePass.app" : id == "onepassword" ? "/Applications/1Password.app" : nil
        if let path, FileManager.default.fileExists(atPath: path) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: size, height: size)
        } else {
            DeviceConnectorIcon(kind: .passwords, size: size)
        }
    }
}

/// Page d'une source externe (OnePass, 1Password) : état, étapes, Test, installation, Disconnect.
struct MacPasswordSourceDetail: View {
    @Environment(\.colorScheme) private var scheme
    let id: String
    let back: () -> Void
    private let service = DeviceConnectorService.shared
    @State private var testing = false
    @State private var result: PasswordSourceTest?
    @State private var confirmInstall = false
    @State private var confirmDisconnect = false
    @State private var error: String?

    private var source: PasswordSourceInfo? { service.passwordSource(id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SGhostButton("Passwords", icon: "chevron.left", action: back).padding(.horizontal, 10).padding(.bottom, 12)
            if let s = source {
                HStack(alignment: .top, spacing: 14) {
                    MacPasswordSourceIcon(id: id, size: 48)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(s.title).font(SFont.ui(18, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                        Text(Self.explanation(id)).font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 620, alignment: .leading)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                SSection("Access") {
                    SRow("Let agents use \(s.title)", s.statusLabel) {
                        SSwitch(isOn: Binding(get: { s.enabled }, set: { v in Task { error = await service.setPasswordSourceEnabled(id, v) } }), label: "Let agents use \(s.title)")
                    }
                    if let m = s.message, !m.isEmpty { SRow("Status", m) }
                }
                if !s.steps.isEmpty {
                    SSection("What to do") {
                        ForEach(Array(s.steps.enumerated()), id: \.offset) { i, step in SRow("\(i + 1). \(step)") }
                        if id == "onepassword", s.status == "cli_missing" {
                            SRow("Install with Homebrew", s.brewInstalled == true ? "Runs brew install --cask 1password-cli on this Mac." : "Homebrew is not installed. Use the 1Password website instead.") {
                                if s.brewInstalled == true {
                                    SButton("Install 1Password CLI", prominent: true) { confirmInstall = true }
                                } else {
                                    SButton("Open download page") { NSWorkspace.shared.open(URL(string: "https://developer.1password.com/docs/cli/get-started/")!) }
                                }
                            }
                        }
                        if id == "onepassword", s.status == "integration_off" || s.status == "cli_missing" {
                            SRow("1Password settings") {
                                SButton("Open 1Password") { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/1Password.app")) }
                            }
                        }
                        if id == "onepass", s.status == "approve" || s.status == "locked" {
                            SRow("OnePass") {
                                SButton("Open OnePass") { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/OnePass.app")) }
                            }
                        }
                    }
                }
                SSection("Test", subtitle: "Connects like an agent and counts items. Names and values are never shown.", accessory: {
                    SSmallButton(testing ? "Testing…" : "Test") {
                        testing = true
                        Task { result = await service.testPasswordSource(id); testing = false }
                    }
                    .disabled(testing || s.status == "not_installed" || s.status == "cli_missing" || s.status == "installing")
                }) {
                    if let result {
                        SRow(result.summary, result.message ?? "")
                    } else if let n = s.items, s.isConnected {
                        SRow("Last test: \(n == 1 ? "1 item" : "\(n) items")", s.checkedMs.map { "Checked " + ConnectorAccessLogEntry.relativeText(ms: $0) } ?? "")
                    } else {
                        SRow("No test yet", "Press Test.")
                    }
                }
                SSection("Agent tools") { SRow(s.agentTools) }
                if s.enabled {
                    SSection("Disconnect") {
                        SRow("Disconnect \(s.title)", "Agents stop getting \(s.title) tools in new turns.") {
                            SButton("Disconnect", destructive: true) { confirmDisconnect = true }
                        }
                    }
                }
                if let error { Text(error).font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF87171)).padding(.horizontal, 16) }
            } else {
                SSection("Status") { SRow("Loading…") }
            }
        }
        .task {
            await service.refreshPasswordSources()
            // Pendant l'installation, l'état se rafraîchit tout seul.
            while !Task.isCancelled, service.passwordSource(id)?.status == "installing" {
                try? await Task.sleep(for: .seconds(3))
                await service.refreshPasswordSources()
            }
        }
        .confirmationDialog("Install the 1Password CLI?", isPresented: $confirmInstall) {
            Button("Install") {
                Task {
                    error = await service.installOnePasswordCLI()
                    while service.passwordSource(id)?.status == "installing" {
                        try? await Task.sleep(for: .seconds(3))
                        await service.refreshPasswordSources()
                    }
                }
            }
        } message: {
            Text("Fondation runs \"brew install --cask 1password-cli\" on this Mac. Then turn on \"Integrate with 1Password CLI\" in 1Password > Settings > Developer.")
        }
        .confirmationDialog("Disconnect \(source?.title ?? "")?", isPresented: $confirmDisconnect) {
            Button("Disconnect", role: .destructive) { Task { error = await service.setPasswordSourceEnabled(id, false) } }
        } message: {
            Text(id == "onepass" ? "New agent turns no longer get the OnePass tools. To remove Fondation from OnePass too, unpair it in OnePass > Settings > Developer." : "Agents lose the 1Password tools. The 1Password CLI stays installed.")
        }
    }

    static func explanation(_ id: String) -> String {
        switch id {
        case "onepass": "Your OnePass app on this Mac. Agents get OnePass's own MCP server; OnePass asks you to pair each agent and approves every secret use with Touch ID or Face ID."
        case "onepassword": "1Password through the official 1Password CLI (op) and the 1Password app. Agents list item names; each value asks you first in Fondation, and 1Password asks you to unlock."
        default: ""
        }
    }
}
