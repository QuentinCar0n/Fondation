import FondationKit
import SwiftUI
import UIKit

// Connecteurs d'appareil sur iPhone (page « Connectors » de Customize) : une ligne par source,
// une page de détail par connecteur (explication, ce que les agents lisent, interrupteur, portée,
// aperçu « Test », journal d'accès, Disconnect). Le canal vers le daemon et les invites
// d'approbation vivent dans FondationKit (DeviceConnectors.swift).

/// Nom gardé pour les réglages, qui listent les connecteurs par ce type.
typealias MobileConnectorKind = DeviceConnectorKind

/// Ligne d'un connecteur, qui ouvre sa page de détail.
struct MobileConnectorRow: View {
    let kind: MobileConnectorKind

    var body: some View {
        NavigationLink {
            MobileConnectorDetail(kind: kind).modifier(MobileHidesDock())
        } label: {
            MobileConnectorRowLabel(kind: kind)
        }
        .buttonStyle(MSPressStyle())
    }
}

/// Contenu de la ligne : icône d'app, titre, état à droite (bleu pour une action), chevron.
struct MobileConnectorRowLabel: View {
    let kind: MobileConnectorKind
    private let service = DeviceConnectorService.shared
    @Environment(\.msMetrics) private var m

    var body: some View {
        let status = service.status(for: kind)
        HStack(spacing: MSMetrics.iconGap) {
            DeviceConnectorIcon(kind: kind, size: MSMetrics.appIcon)
            TextStack(spacing: 4) {
                Text(kind.title).textFont(17).foregroundStyle(MStyle.fg).multilineTextAlignment(.leading).textLines(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(status.label)
                    .textFont(FStyle.status(16))
                    .foregroundStyle(status.isAction ? MStyle.primary : MStyle.muted)
                    .lineLimit(1)
            }
            MSChevron()
        }
        .padding(.horizontal, m.hPad)
        .textRow(height: MSMetrics.iconRow)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind.title), \(status.label)")
    }
}

/// Liste des connecteurs.
struct MobileConnectorsScreen: View {
    @Bindable var store: FondationStoreViewModel
    private let service = DeviceConnectorService.shared

    var body: some View {
        MSPage(spacing: 18) {
            MSSection(info: "Agents use connectors through the fondation-device tools, only while Fondation is open on this iPhone. Contacts, Health, precise Location and secrets ask you first. Nothing is sent to any other service.") {
                ForEach(Array(DeviceConnectorKind.allCases.enumerated()), id: \.element) { i, kind in
                    if i > 0 { MSSeparator(inset: MSMetrics.hig.appIconTextInset) }
                    MobileConnectorRow(kind: kind)
                }
            }
            if !service.otherDevices.isEmpty {
                MSSection("On your other devices") {
                    ForEach(Array(service.otherDevices.enumerated()), id: \.element.id) { i, d in
                        if i > 0 { MSSeparator() }
                        MSRowLayout(label: d.name, description: Self.summary(d), detail: d.online ? "Online" : "Offline")
                    }
                }
            }
        }
        .navigationTitle("Connectors")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(MobileGlassNavBar())
        .task {
            service.start(baseURL: store.baseURL)
            AppleMailConnector.shared.start(baseURL: store.baseURL)
            await AppleMailConnector.shared.refresh()
            await service.refreshVault()
        }
    }

    static func summary(_ d: RemoteConnectorDevice) -> String {
        let on = d.connectors.filter { $0.enabled && $0.status == "connected" }
            .compactMap { DeviceConnectorKind(rawValue: $0.kind)?.title }
        return on.isEmpty ? "No connector on" : on.joined(separator: ", ")
    }
}

/// Détail d'un connecteur.
struct MobileConnectorDetail: View {
    let kind: DeviceConnectorKind
    private let service = DeviceConnectorService.shared
    @State private var preview: String?
    @State private var testing = false
    @State private var log: [ConnectorAccessLogEntry] = []
    @State private var confirmDisconnect = false
    @State private var addingSecret = false
    @State private var deleting: VaultSecretInfo?
    @State private var titleTracker = MSLargeHeaderTitle()

    private var status: ConnectorDisplayStatus { service.status(for: kind) }
    private var settings: ConnectorSettings { service.settings(for: kind) }

    var body: some View {
        MSPage(spacing: 18) {
            MSConnectorHeader(title: kind.title, explanation: kind.explanation, tracker: titleTracker) {
                DeviceConnectorIcon(kind: kind, size: 64)
            }
            switch service.providers.availability(kind) {
            case .unavailable(let why):
                gated(title: "Unavailable", why: why)
            case .comingSoon(let why):
                gated(title: "Coming soon", why: why)
            case .available:
                if kind == .passwords {
                    vaultSections
                } else if kind == .email {
                    appleMailSections
                } else {
                    connectorSections
                }
            }
        }
        .modifier(MSLargeHeaderNavTitle(title: kind.title, tracker: titleTracker))
        .task(id: service.authRevision) { log = await service.accessLog(kind) }
        .sheet(isPresented: $addingSecret) { MobileAddSecretSheet() }
        .confirmationDialog("Disconnect \(kind.title)?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await service.disconnect(kind) } }
        } message: {
            Text("Agents lose access and every \"Always for this chat\" is forgotten. To remove the system permission too, open the Settings app.")
        }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let d = deleting { Task { _ = await service.deleteSecret(d.name) } }
                deleting = nil
            }
        } message: {
            Text("The secret is removed from the Keychain of the Mac running Fondation.")
        }
    }

    /// Connecteur pas encore livré ou indisponible : état vide informatif (icône, titre, raison),
    /// dans la même carte que les autres sections, sans rien d'appuyable.
    @ViewBuilder
    private func gated(title: String, why: String) -> some View {
        MSSection {
            MSEmptyState(symbol: title == "Coming soon" ? "clock" : "nosign", title: title, message: why)
        }
        readsSection()
    }

    /// `tools`: the names of the agent tools, behind the page's info button.
    private func readsSection(tools: String? = nil) -> some View {
        MSSection("What agents can read", info: tools) {
            ForEach(Array(kind.agentReads.enumerated()), id: \.offset) { i, line in
                if i > 0 { MSSeparator(inset: MSInfoRow.textInset) }
                MSInfoRow(text: line, included: MSInfoRow.isIncluded(line))
            }
        }
    }

    // MARK: Apple Mail (on the Mac, read-only here)

    /// Apple Mail lives on the Mac (Fondation Computer Helper reads Mail there). This page only
    /// says how it is set; chats started on this iPhone use it through the Mac's daemon.
    @ViewBuilder
    private var appleMailSections: some View {
        let mail = AppleMailConnector.shared
        MSSection(info: "Set it up and change it on the Mac, in Settings > Connectors > Apple Mail. Chats started on this iPhone use it through the Mac, and each email to send asks you in the chat.") {
            MSRowLayout(label: "On the Mac",
                        description: mail.state.map { $0.enabled ? $0.permissionLine : "Off" } ?? (mail.lastError ?? "Checking…"),
                        detail: status.label)
            if let s = mail.state, s.enabled, s.readable {
                MSSeparator()
                MSRowLayout(label: "Accounts",
                            description: s.accounts.filter { s.allAccounts || $0.allowed }.map(\.label).joined(separator: ", "),
                            detail: s.accountsSummary)
            }
        }
        .task { await mail.refresh() }
        readsSection(tools: "Agent tools on the Mac (fondation-mail): \(kind.tools.joined(separator: ", ")).")
    }

    // MARK: Connecteurs système

    @ViewBuilder
    private var connectorSections: some View {
        MSSection(footer: status == .notAllowed ? "Access is off in the Settings app." : nil) {
            MSSwitch(label: "Let agents use \(kind.title)", subtitle: status.label,
                     isOn: Binding(get: { settings.enabled && status == .connected }, set: { on in
                         Task { on ? await service.connect(kind) : await service.disconnect(kind) }
                     }))
            if status == .notAllowed {
                MSActionRow(label: "Open Settings", separated: true) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        }
        readsSection(tools: "Agent tools: \(kind.tools.joined(separator: ", ")).")
        if settings.enabled, status == .connected {
            scopeSection
            testSection
        }
        logSection
        if settings.enabled {
            MSSection {
                MSActionRow(label: "Disconnect", danger: true, chevron: false) { confirmDisconnect = true }
            }
        }
    }

    @ViewBuilder
    private var scopeSection: some View {
        switch kind {
        case .calendar:
            sourcesSection(title: "Calendars", sources: service.providers.calendars(), selected: settings.calendarIDs) { ids in
                service.update(.calendar) { $0.calendarIDs = ids }
            }
        case .reminders:
            sourcesSection(title: "Lists", sources: service.providers.reminderLists(), selected: settings.reminderListIDs) { ids in
                service.update(.reminders) { $0.reminderListIDs = ids }
            }
        case .location:
            MSSection("Precision") {
                MSChoiceGroup(options: [(false, "Approximate", "Rounded to about 1 km"), (true, "Precise", "Exact position. Asks you each time, unless you allow it for a chat.")],
                              selection: settings.precise) { p in service.update(.location) { $0.precise = p } }
            }
        case .contacts:
            MSSection("Shared fields", footer: "Names and organizations are always shared.") {
                MSSwitch(label: "Email addresses", isOn: Binding(get: { settings.contactEmails }, set: { v in service.update(.contacts) { $0.contactEmails = v } }))
                MSSwitch(label: "Phone numbers", isOn: Binding(get: { settings.contactPhones }, set: { v in service.update(.contacts) { $0.contactPhones = v } }), separated: true)
            }
        case .health:
            MSSection("Types", info: "Each type asks Health for access.") {
                ForEach(Array(HealthType.allCases.enumerated()), id: \.element) { i, t in
                    MSSwitch(label: t.title, isOn: Binding(get: { settings.healthTypes.contains(t.rawValue) }, set: { v in
                        service.update(.health) { s in
                            s.healthTypes.removeAll { $0 == t.rawValue }
                            if v { s.healthTypes.append(t.rawValue) }
                        }
                        if v { Task { await service.connect(.health) } }
                    }), separated: i > 0)
                }
            }
        default:
            EmptyView()
        }
    }

    /// « All … » allumé : un seul interrupteur, la liste est repliée (divulgation progressive, comme
    /// les réglages d'iOS). Éteint : la liste se déplie avec chaque élément allumé et des interrupteurs
    /// actifs, au style standard. Jamais de rangée d'interrupteurs grisés sans effet.
    private func sourcesSection(title: String, sources: [DeviceConnectorProviders.NamedSource], selected: [String]?, apply: @escaping ([String]?) -> Void) -> some View {
        let noun = title.lowercased()
        return MSSection(title, info: selected == nil
                         ? "Agents can read all your \(noun), including new ones. Turn this off to choose."
                         : "Only the \(noun) turned on here are shared.") {
            MSSwitch(label: "All \(noun)", isOn: Binding(get: { selected == nil }, set: { all in
                withAnimation(MobileMotion.snappy) { apply(all ? nil : sources.map(\.id)) }
            }))
            if let selected {
                ForEach(sources) { src in
                    MSSwitch(label: src.title, isOn: Binding(get: { selected.contains(src.id) }, set: { on in
                        var ids = Set(selected)
                        if on { ids.insert(src.id) } else { ids.remove(src.id) }
                        // Tous rallumés un par un : la sélection reste explicite (la liste ne se replie
                        // pas sous le doigt) ; seul « All » repasse en mode « tous, y compris les nouveaux ».
                        apply(sources.map(\.id).filter(ids.contains))
                    }), separated: true)
                    .transition(.opacity)
                }
            }
        }
    }

    private var testSection: some View {
        MSSection("Test", info: "Shows what an agent would get. Nothing is sent.") {
            MSActionRow(label: testing ? "Testing…" : "Test", disabled: testing, chevron: false) {
                testing = true
                Task {
                    preview = await service.testPreview(kind)
                    testing = false
                }
            }
            if let preview {
                MSSeparator()
                ScrollView(.horizontal) {
                    Text(preview.count > 4000 ? String(preview.prefix(4000)) + "\n…" : preview)
                        .textFont(12, design: .monospaced)
                        .foregroundStyle(MStyle.fg)
                        .textSelection(.enabled)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                }
                .frame(maxHeight: 320)
            }
        }
    }

    private var logSection: some View {
        MSSection("Access log") {
            if log.isEmpty {
                MSRowLayout(label: "No agent has used \(kind.title) yet.")
            } else {
                ForEach(Array(log.enumerated()), id: \.element.id) { i, e in
                    if i > 0 { MSSeparator() }
                    MSRowLayout(label: e.line(), detail: e.deviceName)
                }
            }
        }
    }

    // MARK: Coffre

    @ViewBuilder
    private var vaultSections: some View {
        MSSection("Sources",
                  info: "Each source has its own switch. Lists show names only; every value asks you first, in Fondation or in OnePass. OnePass and 1Password run on the Mac.") {
            ForEach(Array(service.passwordSources.enumerated()), id: \.element.id) { i, src in
                if i > 0 { MSSeparator() }
                if src.id == "vault" {
                    MSSwitch(icon: "key", label: src.title, subtitle: src.line,
                             isOn: Binding(get: { src.enabled }, set: { v in Task { await service.setPasswordSourceEnabled(src.id, v) } }),
                             disabled: src.status == "setup")
                } else {
                    NavigationLink {
                        MobilePasswordSourceDetail(id: src.id).modifier(MobileHidesDock())
                    } label: {
                        MSRowLayout(icon: src.id == "onepass" ? "lock.shield" : "key.horizontal", label: src.title, description: src.line) { MSChevron() }
                    }
                    .buttonStyle(MSPressStyle())
                }
            }
            if service.passwordSources.isEmpty { MSRowLayout(label: "Loading sources…") }
        }
        .task { await service.refreshPasswordSources() }
        MobileAlwaysAllowedSecrets()
        MSSection("Fondation vault", footer: "Stored in the Mac's Keychain, never on this iPhone.",
                  info: "Values live in the macOS Keychain of the Mac running Fondation, never on this iPhone and never in a chat. An agent asks for a secret by name and gets it only after you approve that use.", trailing: {
            Button { addingSecret = true } label: { Image(systemName: "plus").glyphFont(15, weight: .semibold) }
                .accessibilityLabel("Add secret")
                .padding(.trailing, MSMetrics.hig.textInset)
        }) {
            if service.vault.isEmpty {
                MSActionRow(label: "Add a secret", hint: "An API key, a token or a password an agent may need.") { addingSecret = true }
            } else {
                ForEach(Array(service.vault.enumerated()), id: \.element.id) { i, s in
                    if i > 0 { MSSeparator() }
                    MSRowLayout(icon: "key", label: s.name, description: Self.secretLine(s)) {
                        Button { deleting = s } label: { Image(systemName: "trash").foregroundStyle(MStyle.danger) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Delete \(s.name)")
                    }
                }
            }
        }
        readsSection(tools: "Agent tools: secret_list, secret_get, onepassword_list, onepassword_get.")
        logSection
    }

    static func secretLine(_ s: VaultSecretInfo) -> String {
        var parts: [String] = []
        if !s.description.isEmpty { parts.append(s.description) }
        if let used = s.lastUsedMs {
            parts.append("Used " + ConnectorAccessLogEntry.relativeText(ms: used))
        } else {
            parts.append("Never used")
        }
        return parts.joined(separator: " · ")
    }
}

/// Ajout d'un secret : nom (style variable d'environnement), valeur masquée, description.
struct MobileAddSecretSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var value = ""
    @State private var note = ""
    @State private var error: String?
    @State private var saving = false
    private let service = DeviceConnectorService.shared

    var body: some View {
        NavigationStack {
            MSPage(spacing: 18) {
                MSSection(footer: "Letters, digits and _, like GITHUB_TOKEN.") {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .textFont(MSType.body)
                        .padding(.horizontal, 16).frame(minHeight: MSMetrics.hig.minRow)
                }
                MSSection {
                    SecureField("Value", text: $value)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textFont(MSType.body)
                        .padding(.horizontal, 16).frame(minHeight: MSMetrics.hig.minRow)
                    MSSeparator()
                    TextField("Description (optional)", text: $note)
                        .textFont(MSType.body)
                        .padding(.horizontal, 16).frame(minHeight: MSMetrics.hig.minRow)
                }
                if let error { MSNote(error).foregroundStyle(MStyle.danger) }
            }
            .navigationTitle("Add secret")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            let err = await service.saveSecret(name: name.trimmingCharacters(in: .whitespaces), value: value, description: note)
                            saving = false
                            if let err { error = err } else { value = ""; dismiss() }
                        }
                    }
                    .disabled(saving || name.isEmpty || value.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Sources de mots de passe

/// Page d'une source externe (OnePass, 1Password), qui tourne sur le Mac : état, étapes,
/// interrupteur, Test (nombres seulement) et Disconnect, à travers le daemon.
struct MobilePasswordSourceDetail: View {
    let id: String
    private let service = DeviceConnectorService.shared
    @State private var testing = false
    @State private var result: PasswordSourceTest?
    @State private var confirmInstall = false
    @State private var confirmDisconnect = false
    @State private var error: String?
    @State private var titleTracker = MSLargeHeaderTitle()

    private var source: PasswordSourceInfo? { service.passwordSource(id) }

    var body: some View {
        MSPage(spacing: 18) {
            if let s = source {
                MSConnectorHeader(title: s.title, explanation: Self.explanation(id), tracker: titleTracker) {
                    Image(systemName: id == "onepass" ? "lock.shield.fill" : "key.horizontal.fill")
                        .glyphFont(30, weight: .semibold)
                        .foregroundStyle(.white)
                        .frame(width: 64, height: 64)
                        .background(RoundedRectangle(cornerRadius: 15, style: .continuous).fill(id == "onepass" ? FStyle.hex(0x30B05A) : FStyle.hex(0x1A73E8)))
                }
                VStack(alignment: .leading, spacing: FMetrics.headerSpacing + 1) {
                    MSSection(info: "Agent tools: \(s.agentTools).") {
                        MSSwitch(label: "Let agents use \(s.title)", subtitle: s.statusLabel,
                                 isOn: Binding(get: { s.enabled }, set: { v in Task { error = await service.setPasswordSourceEnabled(id, v) } }))
                        if s.isConnected, let vaults = s.vaultsLabel {
                            MSSeparator()
                            MSRowLayout(label: vaults, description: s.hidesVaults ? "Share more vaults in \(s.title) on your Mac." : nil)
                        }
                    }
                    // State or error from the Mac: a long footer would move behind the info button.
                    if let message = s.message, !message.isEmpty { MSNote(message) }
                }
                if !s.steps.isEmpty {
                    MSSection("On your Mac") {
                        ForEach(Array(s.steps.enumerated()), id: \.offset) { i, step in
                            if i > 0 { MSSeparator() }
                            MSRowLayout(label: "\(i + 1). \(step)")
                        }
                        if id == "onepassword", s.isLocked {
                            MSActionRow(label: testing ? "Unlocking…" : "Unlock on the Mac", separated: true, disabled: testing, chevron: false) {
                                testing = true
                                Task { result = await service.testPasswordSource(id); testing = false }
                            }
                        }
                        if id == "onepassword", s.status == "cli_missing", s.brewInstalled == true {
                            MSActionRow(label: "Install 1Password CLI on the Mac", separated: true, chevron: false) { confirmInstall = true }
                        }
                    }
                }
                MSSection("Test", info: "Counts items. Names and values are never shown.") {
                    MSActionRow(label: testing ? "Testing…" : "Test", disabled: testing || s.status == "not_installed" || s.status == "cli_missing" || s.status == "installing", chevron: false) {
                        testing = true
                        Task { result = await service.testPasswordSource(id); testing = false }
                    }
                    if let result {
                        MSSeparator()
                        MSRowLayout(label: result.summary, description: result.message)
                    } else if let n = s.items, s.isConnected {
                        MSSeparator()
                        MSRowLayout(label: "Last test: \(n == 1 ? "1 item" : "\(n) items")", description: s.checkedMs.map { "Checked " + ConnectorAccessLogEntry.relativeText(ms: $0) })
                    }
                }
                if s.enabled {
                    MSSection {
                        MSActionRow(label: "Disconnect", danger: true, chevron: false) { confirmDisconnect = true }
                    }
                }
                if let error { MSNote(error).foregroundStyle(MStyle.danger) }
            } else {
                MSSection { MSRowLayout(label: "Loading…") }
            }
        }
        .modifier(MSLargeHeaderNavTitle(title: source?.title ?? "Passwords", tracker: titleTracker))
        .task {
            await service.refreshPasswordSources()
            while !Task.isCancelled, service.passwordSource(id)?.status == "installing" {
                try? await Task.sleep(for: .seconds(3))
                await service.refreshPasswordSources()
            }
        }
        .confirmationDialog("Install the 1Password CLI on the Mac?", isPresented: $confirmInstall, titleVisibility: .visible) {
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
            Text("Fondation runs \"brew install --cask 1password-cli\" on the Mac. Then turn on \"Integrate with 1Password CLI\" in 1Password > Settings > Developer on the Mac.")
        }
        .confirmationDialog("Disconnect \(source?.title ?? "")?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { error = await service.setPasswordSourceEnabled(id, false) } }
        } message: {
            Text(id == "onepass" ? "New agent turns no longer get the OnePass tools. To remove Fondation from OnePass too, unpair it in OnePass on the Mac." : "Agents lose the 1Password tools. The CLI stays installed on the Mac.")
        }
    }

    static func explanation(_ id: String) -> String {
        switch id {
        case "onepass": "OnePass on your Mac. Agents get OnePass's own tools; OnePass asks you to pair each agent and approves every secret use with Touch ID or Face ID."
        case "onepassword": "1Password on your Mac through the official 1Password CLI. Agents list item names; each value asks you first, and 1Password asks you to unlock."
        default: ""
        }
    }
}

// MARK: - Briques des pages de connecteur (mesures `.hig`)

/// Visibilité du titre de barre d'une page à grand en-tête : le titre n'apparaît dans la barre qu'une
/// fois le grand titre passé sous elle, jamais les deux à la fois.
@MainActor
@Observable
final class MSLargeHeaderTitle {
    /// Bas du grand titre, mesuré dans le contenu défilant (marge haute de MSPage comprise).
    var threshold: CGFloat = .greatestFiniteMagnitude
    var showsInline = false
}

/// En-tête centré d'une page de connecteur : icône 64 pt et grand titre. L'explication passe derrière
/// le bouton (i) de la page.
struct MSConnectorHeader<Icon: View>: View {
    let title: String
    let explanation: String
    let tracker: MSLargeHeaderTitle
    @ViewBuilder var icon: Icon

    /// Marges au-dessus du grand titre : haut de MSPage (14) et de l'en-tête (8).
    private static var topInset: CGFloat { 14 + 8 }

    var body: some View {
        VStack(spacing: 10) {
            icon.accessibilityHidden(true)
            Text(title).textFont(22, weight: .semibold).foregroundStyle(MStyle.fg)
                .accessibilityAddTraits(.isHeader)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            tracker.threshold = Self.topInset + h
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .pageInfoNote(PageInfoText.localized(title), PageInfoText.localized(explanation))
    }
}

/// Barre d'une page à grand en-tête : titre en ligne qui apparaît quand le grand titre est passé
/// sous la barre, bouton retour système (verre liquide sur iOS 26), effet de bord doux du système.
struct MSLargeHeaderNavTitle: ViewModifier {
    let title: String
    let tracker: MSLargeHeaderTitle

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.contentInsets.top > tracker.threshold
            } action: { _, past in
                guard past != tracker.showsInline else { return }
                withAnimation(MobileMotion.snappy) { tracker.showsInline = past }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(title).textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                        .lineLimit(1)
                        .opacity(tracker.showsInline ? 1 : 0)
                        .accessibilityHidden(!tracker.showsInline)
                }
                .withoutGlass()
            }
            .modifier(MobileGlassNavBar())
            .modifier(MSSoftTopEdge())
    }
}

/// Effet de bord haut standard d'iOS 26 (flou doux sous la barre de verre).
struct MSSoftTopEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
        }
    }
}

/// Ligne d'information statique (« What agents can read ») : coche pour ce qui est lu, tiret pour ce
/// qui ne l'est pas, texte secondaire. Ni chevron, ni retour d'appui, ni trait de bouton.
struct MSInfoRow: View {
    let text: String
    let included: Bool
    @Environment(\.msMetrics) private var m

    static let glyphWidth: CGFloat = 20
    static let glyphGap: CGFloat = 12
    /// Début du texte, où commence le trait entre deux lignes.
    static var textInset: CGFloat { MSMetrics.hig.hPad + glyphWidth + glyphGap }

    /// Les lignes « Not … » et « Nothing … » disent ce que les agents ne lisent pas.
    static func isIncluded(_ line: String) -> Bool {
        !(line.hasPrefix("Not ") || line.hasPrefix("Nothing"))
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Self.glyphGap) {
            Image(systemName: included ? "checkmark" : "minus")
                .glyphFont(14, weight: .semibold)
                .foregroundStyle(included ? MStyle.fg.opacity(0.7) : MStyle.tertiary)
                .frame(width: Self.glyphWidth)
            Text(text).textFont(15).foregroundStyle(MStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, m.hPad)
        .padding(.vertical, m.vPad)
        .frame(minHeight: m.minRow)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(included ? "Reads: \(text)" : text)
    }
}

/// État vide informatif dans une carte (« Coming soon », « Unavailable ») : symbole, titre, raison.
struct MSEmptyState: View {
    let symbol: String
    let title: String
    let message: String
    @Environment(\.msMetrics) private var m

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .glyphFont(26, weight: .regular)
                .foregroundStyle(MStyle.tertiary)
                .padding(.bottom, 2)
                .accessibilityHidden(true)
            Text(title).textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
            Text(message).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, m.hPad + 4)
        .padding(.vertical, 24)
        .accessibilityElement(children: .combine)
    }
}
