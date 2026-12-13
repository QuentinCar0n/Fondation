import SwiftUI
import FondationKit

// Fiche d'un environnement (T3 iOS SettingsEnvironmentDetailRouteScreen.tsx, EnvironmentRoutesSection.tsx,
// OutdatedServerUpdateSection.tsx). Routes : celles annoncées par fondationd (descriptor.routes,
// « Found automatically ») et l'adresse enregistrée sur l'appareil (« Paired directly »).
// Mises à jour : canal de fondationd (self_update.rs, MobileSettingsEnvUpdate.swift). « Check for updates »
// lit le manifeste de version ; sous la version minimale, la section « Update required » remplace la section.

/// Portées T3 (AuthScope) affichées sous « Your permissions ».
enum MSScopes {
    static let all: [(String, String)] = [
        ("orchestration:read", "View threads"), ("orchestration:operate", "Run agents"), ("settings:write", "Change settings"),
        ("providers:manage", "Manage providers"), ("environment:maintain", "Update the environment"), ("terminal:operate", "Use terminals"),
        ("filesystem:write", "Edit files"), ("source-control:write", "Push and open pull requests"), ("diagnostics:read", "Read diagnostics"),
    ]
}

struct MobileSettingsEnvironmentDetail: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.envPinned") private var pinned = false
    @State private var editing = false
    @State private var removingRoute: String?
    @State private var addingRoute = false
    @State private var checking = false
    @State private var updateMessage: String?
    @State private var refreshing = false
    @State private var toast: String?
    @State private var providerUpdate: String?
    @State private var removedRoutes: Set<String> = []
    @State private var updater = MSEnvUpdate.shared
    @State private var actionError: String?
    @State private var pairError = false

    /// Version minimale du démon attendue par cette app.
    static let requiredDaemonVersion = "0.1.0"

    private var env: EnvironmentDescriptor? { store.shell?.environment }

    var body: some View {
        let label = env?.name ?? msHostLabel(store)
        MSPage(spacing: 21) {
            if !store.isConnected {
                MSNote("Connect this environment to manage it.")
            }
            MSSection("Connection") {
                MSRowLayout(icon: store.isConnected ? "checkmark.circle" : "bolt.horizontal.circle", label: label, description: store.isConnected ? "Connected" : "Not connected")
                    .accessibilityElement(children: .combine)
            }
            if updater.outdated { MSEnvUpdateSection(store: store) }
            if let n = updater.notice {
                Text(n).font(MSType.footnote).foregroundStyle(T3M.muted).padding(.horizontal, 8)
            }
            MSSection("Environment", footer: "Pinned environments come first in environment pickers.") {
                MSRowLayout(icon: "desktopcomputer", label: label, detail: env.map { "Version \($0.daemonVersion)" } ?? "Version unknown")
                MSSwitch(icon: "pin", label: "Pin", isOn: $pinned, separated: true)
            }
            routesSection
            permissionsSection
            MSSection("Providers") {
                ForEach(Array(store.providers.enumerated()), id: \.element.id) { i, p in
                    let st = updater.providerStates[p.instanceId]
                    let busy = st.map { ["queued", "running"].contains($0.status) } ?? false
                    let updatable = updater.status?.updatableProviders?.contains(p.instanceId) ?? false
                    MSActionRow(icon: "cpu", label: p.label, description: [p.available ? p.version : "Not installed", st.flatMap { $0.status == "idle" ? nil : MSEnvUpdate.label($0) }].compactMap { $0 }.joined(separator: " · "), separated: i > 0, chevron: false) {
                        if !updatable { providerUpdate = p.label }
                    }
                    if updatable {
                        MSActionRow(icon: "arrow.up.circle", label: "Update \(p.label)", separated: true, disabled: busy || !store.isConnected, chevron: false) {
                            Task { await updater.updateProvider(store, p.instanceId) }
                        }
                    }
                }
                MSActionRow(icon: "arrow.clockwise", label: "Refresh providers", separated: !store.providers.isEmpty, disabled: refreshing || !store.isConnected, chevron: false) {
                    refreshing = true
                    // Réglage de test `env-action-fail` : l'action échoue (« The action could not be completed. Try again. »).
                    Task {
                        if MSTest.on("env-action-fail") { refreshing = false; actionError = "The action could not be completed. Try again."; return }
                        await store.refreshProviders(); refreshing = false; toast = "Provider status refreshed."
                    }
                }
            }
            if !updater.outdated && store.isConnected { MSEnvVersionSection(store: store) }
        }
        .msPageChrome(label)
        .task { await updater.refresh(store) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(editing ? "Done" : "Edit") { editing.toggle() }
            }
        }
        .alert("Remove \(removingRoute ?? "")?", isPresented: Binding(get: { removingRoute != nil }, set: { if !$0 { removingRoute = nil } })) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { if let r = removingRoute { removedRoutes.insert(r) } }
        } message: { Text("This device stops using this address. Other routes stay.") }
        .alert("Update \(providerUpdate ?? "")", isPresented: Binding(get: { providerUpdate != nil }, set: { if !$0 { providerUpdate = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text("Update this provider on the environment's machine.") }
        .alert(toast ?? "", isPresented: Binding(get: { toast != nil }, set: { if !$0 { toast = nil } })) { Button("OK", role: .cancel) {} }
        .sheet(isPresented: $addingRoute) { MobileAddEnvironmentSheet(store: store) }
        .alert("Could not pair directly", isPresented: $pairError) { Button("OK", role: .cancel) {} } message: { Text("\(label) did not answer on this route.") }
        .alert(actionError ?? "", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) { Button("OK", role: .cancel) {} }
    }

    @ViewBuilder private var routesSection: some View {
        let paired = store.baseURL.absoluteString
        let found = (env?.routes ?? []).filter { !removedRoutes.contains($0) }
        let all: [(String, Bool)] = [(paired, false)] + found.map { ($0, true) }
        MSSection("Routes") {
            ForEach(Array(all.enumerated()), id: \.offset) { i, r in
                VStack(spacing: 0) {
                    if i > 0 { MSSeparator() }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.0).font(.system(size: 14, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            HStack(spacing: 6) {
                                Text(r.1 ? "Found automatically" : "Paired directly").font(MSType.footnote).foregroundStyle(T3M.muted)
                                if i == 0 && store.isConnected {
                                    Text("In use").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.primary)
                                        .padding(.horizontal, 6).padding(.vertical, 2).background(T3M.primary.opacity(0.15), in: Capsule())
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(r.0) · \(r.1 ? "found automatically" : "paired directly")\(i == 0 && store.isConnected ? ", In use" : ""), Route \(i + 1) of \(all.count)")
                        if editing && r.1 {
                            Button { removingRoute = r.0 } label: { Image(systemName: "minus.circle.fill").foregroundStyle(T3M.danger) }
                                .buttonStyle(.plain).accessibilityLabel("Remove \(r.0) route")
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
            }
            MSActionRow(icon: "plus", label: "Add route", separated: true, chevron: false) { addingRoute = true }
            MSActionRow(icon: "link", label: "Pair directly", separated: true, chevron: false) {
                // Réglage de test `pair-fail` : la route ne répond pas (« Could not pair directly »).
                if MSTest.on("pair-fail") { pairError = true } else { addingRoute = true }
            }
        }
    }

    private var permissionsSection: some View {
        MSSection("Your permissions", footer: "Applies to the route marked In use. Other routes may have different permissions and have not been checked.") {
            ForEach(Array(MSScopes.all.enumerated()), id: \.offset) { i, s in
                let allowed = store.isConnected
                MSRowLayout(label: s.1, detail: allowed ? "Allowed" : "Not granted")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(s.1): \(allowed ? "Allowed" : "Not granted")")
                    .overlay(alignment: .top) { if i > 0 { MSSeparator() } }
            }
        }
    }
}
