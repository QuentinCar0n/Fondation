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

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([MobileSavedEnvironment].self, from: data) {
            saved = list
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: key) }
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

    /// [ios-screens] Server name only while connected: a cached shell from another daemon must not rename this row.
    private var liveName: String? { store.isConnected ? store.shell?.environment.name : nil }

    var body: some View {
        let pinned = envs.saved.filter(\.pinned)
        let others = envs.saved.filter { !$0.pinned }
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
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
                MobileAccountEnvironmentsSection(store: store) // [account] CloudEnvironmentRows, MobileAccountScreens.swift
                MobileScreensEnvironmentLinks(store: store) // [ios-screens] LinkedEnvironmentsSection + LinkSeveralEnvironmentsAction
                MobilePRRoutingSettings(environments: envs.saved) // [ios-pr] PullRequestRoutingSettings
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 36)
        }
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle("Environments")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { adding = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add environment")
            }
        }
        .onAppear { envs.syncCurrent(url: store.baseURL, label: liveName) }
        .onChange(of: liveName) { envs.syncCurrent(url: store.baseURL, label: liveName) }
        .sheet(isPresented: $adding) {
            MobileAddEnvironmentSheet(store: store)
        }
        .confirmationDialog(removing.map { "Remove \($0.label)?" } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { env in
            Button("Remove environment", role: .destructive) {
                envs.remove(env.id)
                if expandedId == env.id { expandedId = nil }
            }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("The environment is removed from this device. Its threads stay on the machine.")
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(T3M.muted)
            .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func list(_ items: [MobileSavedEnvironment]) -> some View {
        if items.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 20)).foregroundStyle(T3M.muted)
                    .frame(width: 48, height: 48)
                    .background(T3.hex(0x1F1F1F), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                (Text("No environments connected yet.\nTap ") + Text("+").bold().foregroundColor(T3M.fg) + Text(" to add one."))
                    .font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32).padding(.horizontal, 24)
            .background(T3M.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        } else {
            VStack(spacing: 0) {
                ForEach(items) { env in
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
            .background(T3M.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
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

    /// connectionStatusLabel: "Off" when switched off, else the connection phase.
    private var status: String { !active ? "Off" : connected ? "Connected" : "Connecting…" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button(action: onToggle) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle().fill(active && connected ? T3M.emerald : active ? T3M.warning : T3M.tertiary)
                                .frame(width: 8, height: 8)
                            Image(systemName: "desktopcomputer").font(.system(size: 12)).foregroundStyle(T3M.muted)
                            Text(env.label).font(.system(size: 16, weight: .bold)).foregroundStyle(T3M.fg).lineLimit(1)
                        }
                        Text(env.url).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
                        if !MobileScreensEnvironmentProbe.shared.hasDiagnosis(env.url, active: active, connected: connected) { // [ios-screens]
                            Text(status).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
                        }
                        MobileScreensEnvironmentStatus(env: env, active: active, connected: connected) // [ios-screens] diagnostic
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Collapse details for \(env.label)" : "Expand details for \(env.label)")

                Button(action: onPin) {
                    Image(systemName: "pin").font(.system(size: 15))
                        .foregroundStyle(env.pinned ? T3M.fg : T3M.muted)
                        .opacity(env.pinned ? 1 : 0.45)
                        .frame(minWidth: 40, minHeight: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(env.pinned ? "Unpin \(env.label)" : "Pin \(env.label)")
                .accessibilityAddTraits(env.pinned ? .isSelected : [])

                Toggle("", isOn: Binding(get: { active }, set: { onEnable($0) }))
                    .labelsHidden()
                    .tint(T3M.primary)
                    .disabled(active)
                    .accessibilityLabel("Enable \(env.label)")

                Button(action: onToggle) {
                    Image(systemName: "chevron.down").font(.system(size: 12)).foregroundStyle(T3M.muted)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    if active && !connected, let r = MobileScreensEnvironmentProbe.shared.results[env.url], !r.ok { // [ios-screens]
                        MobileScreensConnectionDiagnosisDetails(host: env.label, diagnosis: .make(host: env.label, result: r, offline: false))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("URL").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.muted)
                        TextField("192.168.1.100:7433", text: $url)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .font(.system(size: 15))
                            .padding(.horizontal, 12).frame(height: 42)
                            .background(T3.hex(0x1A1A1A), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(T3M.border))
                            .accessibilityLabel("URL")
                    }
                    HStack(spacing: 8) {
                        Button {
                            // [ios-screens] ConnectionEnvironmentRow.tsx:111 : Dialog.alert "Could not update environment".
                            urlError = onSave(url) ? nil : "The environment could not be updated."
                        } label: {
                            Text("SAVE").font(.system(size: 12, weight: .bold)).tracking(0.8)
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 42)
                                .background(T3M.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .accessibilityLabel("Save")
                        .alert("Could not update environment", isPresented: Binding(get: { urlError != nil }, set: { if !$0 { urlError = nil } })) {
                            Button("OK", role: .cancel) { }
                        } message: { Text(urlError ?? "") }
                        Button(action: onReconnect) {
                            Image(systemName: "arrow.clockwise").font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(T3M.fg)
                                .frame(width: 42, height: 42)
                                .background(T3.hex(0x1A1A1A), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(T3M.border))
                        }
                        .disabled(!active)
                        .opacity(active ? 1 : 0.4)
                        .accessibilityLabel("Reconnect environment")
                        Button(action: onRemove) {
                            Image(systemName: "trash").font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(T3M.danger)
                                .frame(width: 42, height: 42)
                                .background(T3M.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(T3M.danger.opacity(0.4)))
                        }
                        .accessibilityLabel("Remove environment")
                    }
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
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var scanning = false
    @State private var error: String?
    @State private var invalidQR = false // [ios-screens] ConnectionsNewRouteScreen.tsx:191 alerte Invalid QR code

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Button { scanning = true } label: {
                        VStack(spacing: 10) {
                            Image(systemName: "qrcode.viewfinder").font(.system(size: 34)).foregroundStyle(T3M.fg)
                            Text("Tap to scan").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                            Text("On desktop, open Sharing & access or run fondationd pair.")
                                .font(.system(size: 13)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, minHeight: 200)
                        .background(T3M.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Scan QR code")

                    Text("Or enter the address and code").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Address").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.muted)
                        field("192.168.1.100:7433", text: $address, label: "Address")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Code").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.muted)
                        field("Pairing code", text: $code, label: "Pairing code")
                    }
                    Text("For machines on your local network or tailnet. The machine keeps its own provider credentials.")
                        .font(.system(size: 13)).foregroundStyle(T3M.muted)
                    if let error { Text(error).font(.system(size: 13)).foregroundStyle(T3M.danger) }
                }
                .padding(20)
            }
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle("Add environment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { add() }
                        .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityLabel("Add environment")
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
            .font(.system(size: 15))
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
        dismiss()
    }
}
