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
        let label: String = env?.name ?? msHostLabel(store)
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        return alerts(chrome(page(label), label: label), label: label)
    }

    private func page(_ label: String) -> some View {
        let connectionIcon: String = store.isConnected ? "checkmark.circle" : "bolt.horizontal.circle"
        let connectionText: String = store.isConnected ? "Connected" : "Not connected"
        let versionText: String = env.map { "Version \($0.daemonVersion)" } ?? "Version unknown"
        return MSPage(spacing: 21) {
            if !store.isConnected {
                MSNote("Connect this environment to manage it.")
            }
            MSSection("Connection") {
                MSRowLayout(icon: connectionIcon, label: label, description: connectionText)
                    .accessibilityElement(children: .combine)
            }
            if updater.outdated { MSEnvUpdateSection(store: store) }
            if let n = updater.notice {
                Text(n).font(MSType.footnote).foregroundStyle(T3M.muted).padding(.horizontal, 8)
            }
            MSSection("Environment", footer: "Pinned environments come first in environment pickers.") {
                MSRowLayout(icon: "desktopcomputer", label: label, detail: versionText)
                MSSwitch(icon: "pin", label: "Pin", isOn: $pinned, separated: true)
            }
            routesSection
            permissionsSection
            providersSection
            if !updater.outdated && store.isConnected { MSEnvVersionSection(store: store) }
        }
    }

    private var providersSection: some View {
        let providers: [(offset: Int, element: ProviderInstanceStatus)] = Array(store.providers.enumerated())
        return MSSection("Providers") {
            ForEach(providers, id: \.element.id) { i, p in
                providerRows(i, p)
            }
            MSActionRow(icon: "arrow.clockwise", label: "Refresh providers", separated: !store.providers.isEmpty, disabled: refreshing || !store.isConnected, chevron: false) {
                refreshProviders()
            }
        }
    }

    private func providerDescription(_ p: ProviderInstanceStatus, _ st: MSProviderUpdateState?) -> String {
        let first: String? = p.available ? p.version : "Not installed"
        let second: String? = st.flatMap { $0.status == "idle" ? nil : MSEnvUpdate.label($0) }
        return [first, second].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func providerRows(_ i: Int, _ p: ProviderInstanceStatus) -> some View {
        let st = updater.providerStates[p.instanceId]
        let busy: Bool = st.map { ["queued", "running"].contains($0.status) } ?? false
        let updatable: Bool = updater.status?.updatableProviders?.contains(p.instanceId) ?? false
        MSActionRow(icon: "cpu", label: p.label, description: providerDescription(p, st), separated: i > 0, chevron: false) {
            if !updatable { providerUpdate = p.label }
        }
        if updatable {
            MSActionRow(icon: "arrow.up.circle", label: "Update \(p.label)", separated: true, disabled: busy || !store.isConnected, chevron: false) {
                Task { await updater.updateProvider(store, p.instanceId) }
            }
        }
    }

    private func refreshProviders() {
        refreshing = true
        // Réglage de test `env-action-fail` : l'action échoue (« The action could not be completed. Try again. »).
        Task {
            if MSTest.on("env-action-fail") { refreshing = false; actionError = "The action could not be completed. Try again."; return }
            await store.refreshProviders(); refreshing = false; toast = "Provider status refreshed."
        }
    }

    private func chrome<V: View>(_ content: V, label: String) -> some View {
        content
            .msPageChrome(label)
            .task { await updater.refresh(store) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(editing ? "Done" : "Edit") { editing.toggle() }
                }
            }
    }

    private var removingRouteShown: Binding<Bool> {
        Binding(get: { removingRoute != nil }, set: { if !$0 { removingRoute = nil } })
    }
    private var providerUpdateShown: Binding<Bool> {
        Binding(get: { providerUpdate != nil }, set: { if !$0 { providerUpdate = nil } })
    }
    private var toastShown: Binding<Bool> {
        Binding(get: { toast != nil }, set: { if !$0 { toast = nil } })
    }
    private var actionErrorShown: Binding<Bool> {
        Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })
    }

    private func alerts<V: View>(_ content: V, label: String) -> some View {
        let removeTitle: String = "Remove \(removingRoute ?? "")?"
        let updateTitle: String = "Update \(providerUpdate ?? "")"
        let toastTitle: String = toast ?? ""
        let errorTitle: String = actionError ?? ""
        return content
            .alert(removeTitle, isPresented: removingRouteShown) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) { if let r = removingRoute { removedRoutes.insert(r) } }
            } message: { Text("This device stops using this address. Other routes stay.") }
            .alert(updateTitle, isPresented: providerUpdateShown) {
                Button("OK", role: .cancel) {}
            } message: { Text("Update this provider on the environment's machine.") }
            .alert(toastTitle, isPresented: toastShown) { Button("OK", role: .cancel) {} }
            .sheet(isPresented: $addingRoute) { MobileAddEnvironmentSheet(store: store) }
            .alert("Could not pair directly", isPresented: $pairError) { Button("OK", role: .cancel) {} } message: { Text("\(label) did not answer on this route.") }
            .alert(errorTitle, isPresented: actionErrorShown) { Button("OK", role: .cancel) {} }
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
