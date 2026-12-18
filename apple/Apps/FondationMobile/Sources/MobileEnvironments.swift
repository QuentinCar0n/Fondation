import SwiftUI
import FondationKit

// Environments screen, T3 iOS parity (area ios-lists).
// Sources: features/connection/ConnectionsRouteScreen.tsx, LocalEnvironmentList.tsx, ConnectionEnvironmentRow.tsx,
// ConnectionsNewRouteScreen.tsx, settings/SettingsEnvironmentsRouteScreen.tsx (Pinned / Other environments).
// Fondation keeps one live daemon connection: turning an environment on switches the app to it.

// MARK: - Saved environments (this device)

struct MobileSavedEnvironment: Codable, Identifiable, Equatable {
    var id: String
    var label: String
    var url: String
    var pinned = false
}

@MainActor
@Observable
final class MobileEnvironmentStore {
    static let shared = MobileEnvironmentStore()
    private let key = "fondation.mobile.environments"
    private(set) var saved: [MobileSavedEnvironment] = []
    /// Catalogue local illisible ou non enregistré (T3 catalog-store), affiché en tête d'Environments.
    private(set) var catalogError: String?

    private init() {
        if let data = UserDefaults.standard.data(forKey: key) {
            do { saved = try JSONDecoder().decode([MobileSavedEnvironment].self, from: data) } catch {
                catalogError = "Could not decode the local connection catalog: \(FondationErrorText.describe(error))"
            }
        }
    }

    private func persist() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: key)
            catalogError = nil
        } catch {
            catalogError = "Could not encode the local connection catalog: \(FondationErrorText.describe(error))"
        }
    }

    /// The connected daemon is always listed; its label follows the server's environment name.
    func syncCurrent(url: URL, label: String?) {
        let u = url.absoluteString
        if let i = saved.firstIndex(where: { $0.url == u }) {
            if let label, saved[i].label != label { saved[i].label = label; persist() }
        } else {
            saved.append(.init(id: UUID().uuidString, label: label ?? (url.host ?? u), url: u))
            persist()
        }
    }

    func add(url: String, label: String) {
        guard !saved.contains(where: { $0.url == url }) else { return }
        saved.append(.init(id: UUID().uuidString, label: label, url: url))
        persist()
    }

    func update(_ id: String, url: String) {
        guard let i = saved.firstIndex(where: { $0.id == id }) else { return }
        saved[i].url = url
        persist()
    }

    func setPinned(_ id: String, _ pinned: Bool) {
        guard let i = saved.firstIndex(where: { $0.id == id }) else { return }
        saved[i].pinned = pinned
        persist()
    }

    func remove(_ id: String) {
        saved.removeAll { $0.id == id }
        persist()
    }
}

/// "http://host:port" from what the user typed ("192.168.1.100:7433" or a full URL).
enum MobileEnvironmentAddress {
    static func url(from raw: String) -> URL? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let full = s.contains("://") ? s : "http://\(s)"
        guard let u = URL(string: full), u.host != nil else { return nil }
        return u
    }
}

// MARK: - Screen (SettingsEnvironmentsRouteScreen / ConnectionsRouteScreen)

struct MobileEnvironmentsScreen: View {
    @Bindable var store: FondationStoreViewModel
    private let envs = MobileEnvironmentStore.shared
    @State private var expandedId: String?
    @State private var adding = false
    @State private var removing: MobileSavedEnvironment?
    @UIModeSetting private var uiMode

    /// [ios-screens] Server name only while connected: a cached shell from another daemon must not rename this row.
    private var liveName: String? { store.isConnected ? store.shell?.environment.name : nil }

    var body: some View {
        let pinned = envs.saved.filter(\.pinned)
        let others = envs.saved.filter { !$0.pinned }
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Bureau à distance de l'hôte connecté (MobileRemoteDesktop.swift), quand il est activé.
                MobileRemoteDesktopEntry(store: store)
                if let err = envs.catalogError {
                    Text(err).font(.scaled(13)).foregroundStyle(T3M.danger).padding(.horizontal, 7)
                }
                if !pinned.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        heading("Pinned")
                        list(pinned)
                    }
                }
                if !others.isEmpty || pinned.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        if !pinned.isEmpty { heading("Other environments") }
                        list(others)
                    }
                }
                // Plan, 3.3 : Computers (liste, état, ajout) en mode simple ; relance, liens et partage
                // des pull requests en mode avancé.
                if uiMode == .advanced && (store.isConnected || store.hasAttemptedConnection) {
                    MobileHostControlSection(store: store) // Relaunch Mac app / Restart Fondation service, MobileHostRelaunch.swift
                }
                MobileAccountEnvironmentsSection(store: store) // [account] CloudEnvironmentRows, MobileAccountScreens.swift
                if uiMode == .advanced {
                    MobileScreensEnvironmentLinks(store: store) // [ios-screens] LinkedEnvironmentsSection + LinkSeveralEnvironmentsAction
                    MobilePRRoutingSettings(environments: envs.saved) // [ios-pr] PullRequestRoutingSettings
                }
            }
            .padding(.horizontal, MSMetrics.hig.hPad)
            .padding(.top, 12)
            .padding(.bottom, 36)
        }
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle("Computers")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if AccountStore.shared.isSignedIn {
                // T3 SettingsEnvironmentsRouteScreen : machines Fondation Connect relues à la demande.
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await AccountStore.shared.reload() } } label: { Image(systemName: "arrow.clockwise") }
                        .tint(T3M.fg)
                        .disabled(AccountStore.shared.busy)
                        .accessibilityLabel("Refresh cloud environments")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { adding = true } label: { Image(systemName: "plus") }
                    .tint(T3M.fg)
                    .accessibilityLabel("Add environment")
            }
        }
        .onAppear { envs.syncCurrent(url: store.baseURL, label: liveName) }
        .onChange(of: liveName) { envs.syncCurrent(url: store.baseURL, label: liveName) }
        .sheet(isPresented: $adding) {
            MobileAddEnvironmentSheet(store: store)
        }
        .confirmationDialog(removing != nil ? "Remove from this device?" : "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { env in
            Button("Remove environment", role: .destructive) {
                envs.remove(env.id)
                if expandedId == env.id { expandedId = nil }
            }
            Button("Cancel", role: .cancel) { }
        } message: { env in
            Text("Forget \(env.label) and its cached threads on this device. Switch it off instead to keep it saved. This doesn't change your Fondation Connect account.")
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(MSType.footnoteMedium)
            .foregroundStyle(T3M.muted)
            .padding(.horizontal, MSMetrics.hig.textInset)
    }

    @ViewBuilder
    private func list(_ items: [MobileSavedEnvironment]) -> some View {
        if items.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.scaled(20)).foregroundStyle(T3M.muted)
                    .frame(width: 48, height: 48)
                    .background(T3.hex(0x1F1F1F), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                Text("Connect your Mac to start coding from here.")
                    .font(.scaled(14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                Button("Add environment") { adding = true }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32).padding(.horizontal, 24)
            .background(T3M.card, in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
        } else {
            VStack(spacing: 0) {
                ForEach(items) { env in
                    if env.id != items.first?.id { MSSeparator(inset: MSMetrics.hig.hPad + 19) }
                    MobileEnvironmentRow(
                        env: env,
                        active: env.url == store.baseURL.absoluteString,
                        connected: env.url == store.baseURL.absoluteString && store.isConnected,
                        expanded: expandedId == env.id,
                        onToggle: { expandedId = expandedId == env.id ? nil : env.id },
                        onEnable: { on in
                            if on, let u = URL(string: env.url) { store.reconnect(to: u) }
                        },
                        onPin: { envs.setPinned(env.id, !env.pinned) },
                        onSave: { raw in
                            guard let u = MobileEnvironmentAddress.url(from: raw) else { return false }
                            let wasActive = env.url == store.baseURL.absoluteString
                            envs.update(env.id, url: u.absoluteString)
                            if wasActive { store.reconnect(to: u) }
                            return true
                        },
                        onReconnect: { if let u = URL(string: env.url) { store.reconnect(to: u) } },
                        onRemove: { removing = env })
                }
            }
            .background(T3M.groupedCard)
            .clipShape(RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
        }
    }
}

// MARK: - Row (ConnectionEnvironmentRow.tsx)

struct MobileEnvironmentRow: View {
    let env: MobileSavedEnvironment
    let active: Bool
    let connected: Bool
    let expanded: Bool
    let onToggle: () -> Void
    let onEnable: (Bool) -> Void
    let onPin: () -> Void
    let onSave: (String) -> Bool
    let onReconnect: () -> Void
    let onRemove: () -> Void
    @State private var url = ""
    @State private var urlError: String?

    /// Adresse locale d'un tunnel Fondation Connect (127.0.0.1) : gérée par le relais.
    private var relayManaged: Bool { URL(string: env.url)?.host == "127.0.0.1" }

    /// connectionStatusLabel: "Off" when switched off, else the connection phase.
    private var status: String { !active ? "Off" : connected ? "Connected" : "Connecting…" }

    /// Une seule ligne : l'état, et l'adresse seulement quand elle dit quelque chose
    /// (le port local du tunnel 127.0.0.1 devient « Fondation Connect »).
    private var subtitle: String {
        let host = URL(string: env.url).flatMap { u in u.host.map { h in u.port.map { "\(h):\($0)" } ?? h } } ?? env.url
        let via = host.hasPrefix("127.0.0.1") || host.hasPrefix("localhost") ? "Fondation Connect" : host
        // T3 platform.ts : un environnement du relais sans session ne peut pas se connecter.
        if relayManaged && !AccountStore.shared.isSignedIn { return "Sign in to Fondation Connect to connect this environment." }
        return "\(status) · \(via)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 12) {
                    Circle().fill(active && connected ? T3M.emerald : active ? T3M.warning : T3M.tertiary)
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(env.label).font(.scaled(16, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                            if env.pinned { Image(systemName: "pin.fill").font(.scaled(10)).foregroundStyle(T3M.muted) }
                        }
                        Text(subtitle).font(.scaled(13)).foregroundStyle(T3M.muted).lineLimit(1)
                        MobileScreensEnvironmentStatus(env: env, active: active, connected: connected) // [ios-screens] diagnostic
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.down").font(.scaled(12, weight: .medium)).foregroundStyle(T3M.tertiary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Collapse details for \(env.label)" : "Expand details for \(env.label)")
            .accessibilityValue(status)
            .contextMenu {
                if !active { Button { onEnable(true) } label: { Label("Use this environment", systemImage: "checkmark.circle") } }
                Button(action: onPin) { Label(env.pinned ? "Unpin" : "Pin", systemImage: env.pinned ? "pin.slash" : "pin") }
                if active { Button(action: onReconnect) { Label("Reconnect", systemImage: "arrow.clockwise") } }
                Button(role: .destructive, action: onRemove) { Label("Remove", systemImage: "trash") }
            }
            .padding(.horizontal, MSMetrics.hig.hPad)
            .padding(.vertical, MSMetrics.hig.vPad)
            .frame(minHeight: MSMetrics.hig.minRowDescribed)

            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    if active && !connected, let r = MobileScreensEnvironmentProbe.shared.results[env.url], !r.ok { // [ios-screens]
                        MobileScreensConnectionDiagnosisDetails(host: env.label, diagnosis: .make(host: env.label, result: r, offline: false))
                    }
                    if relayManaged {
                        // T3 ConnectionEnvironmentRow : l'adresse locale du tunnel n'est pas modifiable.
                        Text("Managed by Fondation Connect.")
                            .font(.scaled(13)).foregroundStyle(T3M.muted)
                    } else {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("192.168.1.100:7433", text: $url)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .font(.scaled(15))
                            .padding(.horizontal, 12).frame(height: 42)
                            .background(T3M.fg.opacity(0.05), in: RoundedRectangle(cornerRadius: MSMetrics.innerRadius, style: .continuous))
                            .accessibilityLabel("URL")
                    }
                    }
                    HStack(spacing: 18) {
                        if !relayManaged {
                        Button("Save") {
                            // [ios-screens] ConnectionEnvironmentRow.tsx:111 : Dialog.alert "Could not update environment".
                            urlError = onSave(url) ? nil : "The environment could not be updated."
                        }
                        .font(.scaled(15, weight: .semibold)).foregroundStyle(T3M.fg)
                        .disabled(url == env.url)
                        .opacity(url == env.url ? 0.4 : 1)
                        .alert("Could not update environment", isPresented: Binding(get: { urlError != nil }, set: { if !$0 { urlError = nil } })) {
                            Button("OK", role: .cancel) { }
                        } message: { Text(urlError ?? "") }
                        }
                        if active {
                            Button("Reconnect", action: onReconnect).font(.scaled(15)).foregroundStyle(T3M.muted)
                                .accessibilityLabel("Reconnect environment")
                        } else {
                            Button("Use") { onEnable(true) }.font(.scaled(15)).foregroundStyle(T3M.muted)
                                .accessibilityLabel("Enable \(env.label)")
                        }
                        Button(env.pinned ? "Unpin" : "Pin", action: onPin).font(.scaled(15)).foregroundStyle(T3M.muted)
                        Spacer()
                        Button("Remove", role: .destructive, action: onRemove).font(.scaled(15)).foregroundStyle(T3M.danger)
                            .accessibilityLabel("Remove environment")
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
        .onAppear { url = env.url }
        .onChange(of: env.url) { url = env.url }
    }
}

// MARK: - Add environment (ConnectionsNewRouteScreen.tsx)

struct MobileAddEnvironmentSheet: View {
    @Bindable var store: FondationStoreViewModel
    /// Machine liée depuis l'environnement courant (T3 « Connect to <env> ») : adresse préremplie.
    var linkedLabel: String? = nil
    var linkedAddress: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var scanning = false
    @State private var error: String?
    @State private var invalidQR = false // [ios-screens] ConnectionsNewRouteScreen.tsx:191 alerte Invalid QR code
    /// T3 « Connecting » : le bouton attend la première connexion avant de fermer la feuille.
    @State private var connecting = false
    @State private var signingIn = false // [w4]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Button { scanning = true } label: {
                        VStack(spacing: 10) {
                            Image(systemName: "qrcode.viewfinder").font(.scaled(34)).foregroundStyle(T3M.fg)
                            Text("Tap to scan").font(.scaled(15, weight: .semibold)).foregroundStyle(T3M.fg)
                            Text("On desktop, open Sharing & access or run fondationd pair.")
                                .font(.scaled(13)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, minHeight: 200)
                        .background(T3M.card, in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Scan QR code")

                    Text("Or enter the address and code").font(.scaled(13, weight: .semibold)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Address").font(.scaled(13, weight: .semibold)).foregroundStyle(T3M.muted)
                        field("192.168.1.100:7433", text: $address, label: "Address")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Code").font(.scaled(13, weight: .semibold)).foregroundStyle(T3M.muted)
                        field("Pairing code", text: $code, label: "Pairing code")
                    }
                    Text(linkedLabel.map { "Create a pairing code on \($0), in its Settings → Sharing & access or with `fondationd pair`, and enter it here." }
                         ?? "For machines on your local network or tailnet. The machine keeps its own provider credentials.")
                        .font(.scaled(13)).foregroundStyle(T3M.muted)
                    if let error { Text(error).font(.scaled(13)).foregroundStyle(T3M.danger).accessibilityIdentifier("fd.pair.error") } // E2E contract
                    // [w4] T3 ConnectionsNewRouteScreen : sans compte, « Sign in to Fondation Connect » et sa promesse.
                    if !AccountStore.shared.isSignedIn {
                        VStack(spacing: 8) {
                            Button { signingIn = true } label: {
                                Text("Sign in to \(W4Connect.product)").font(.scaled(16, weight: .semibold)).foregroundStyle(T3M.onPrimary)
                                    .frame(maxWidth: .infinity, minHeight: 48)
                                    .background(T3M.primary, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            Text("Connect to all your computers automatically.")
                                .font(.scaled(13)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                        }
                        .padding(.top, 6)
                        .sheet(isPresented: $signingIn) { NavigationStack { MobileAccountScreen(store: store) } }
                    }
                    // T3 ConnectionsNewRouteScreen : machines du compte, sans adresse ni code.
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Or use the managed relay").font(.scaled(13, weight: .medium)).foregroundStyle(T3M.muted).padding(.horizontal, 4)
                        MobileAccountEnvironmentsSection(store: store)
                    }
                    .padding(.top, 6)
                }
                .padding(20)
            }
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle(linkedLabel.map { "Connect to \($0)" } ?? "Add environment")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { if address.isEmpty, let a = linkedAddress { address = a } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Group {
                        if connecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Add") { add() }
                        }
                    }
                    .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || connecting)
                    .accessibilityLabel(connecting ? "Connecting" : "Add environment")
                }
            }
            .mobileScreensCameraGate($scanning) // [ios-screens] Camera access needed
            .alert("Invalid QR code", isPresented: $invalidQR) {
                Button("OK", role: .cancel) {}
            } message: { Text("Scanned QR code was not recognized.") }
            .sheet(isPresented: $scanning) {
                QRScannerSheet { uri in
                    if store.applyPairingURI(uri) {
                        MobileEnvironmentStore.shared.syncCurrent(url: store.baseURL, label: nil)
                        dismiss()
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { invalidQR = true }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func field(_ placeholder: String, text: Binding<String>, label: String) -> some View {
        TextField(placeholder, text: text)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .font(.scaled(15))
            .padding(.horizontal, 12).frame(height: 44)
            .background(T3.hex(0x1A1A1A), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(T3M.border))
            .accessibilityLabel(label)
    }

    private func add() {
        guard let u = MobileEnvironmentAddress.url(from: address) else {
            error = "Enter an address such as 192.168.1.100:7433."
            return
        }
        let trimmedCode = code.trimmingCharacters(in: .whitespaces)
        if !trimmedCode.isEmpty, let host = u.host { KeychainVault.save(key: "pair_code_\(host)", value: trimmedCode) }
        MobileEnvironmentStore.shared.add(url: u.absoluteString, label: u.host ?? u.absoluteString)
        store.reconnect(to: u)
        connecting = true
        Task {
            // Ferme dès la connexion, ou après 8 s : la ligne garde alors son diagnostic.
            for _ in 0..<32 where !store.isConnected { try? await Task.sleep(for: .milliseconds(250)) }
            connecting = false
            dismiss()
        }
    }
}
