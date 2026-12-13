import SwiftUI
import FondationKit

// T3 SettingsProjectOverridesSection.tsx + SettingsServerControlsRouteScreen.tsx (props.page threads | worktrees) :
// quand le filtre choisit un projet, la page commence par la section « Project » avec son nom
// (« Unavailable project » s'il n'existe plus) et un bouton « Use defaults » si le projet a ses propres valeurs.
// Les valeurs propres au projet sont les clés KV « settings.project.<id>.<clé> » (msScopedKey).

struct MSProjectOverridesSection: View {
    @Bindable var store: FondationStoreViewModel
    /// Clés non préfixées que la page peut surcharger pour un projet (PAGE_PROJECT_KEYS de T3).
    let keys: [String]
    /// Appelé après l'effacement, pour que la page relise ses valeurs.
    var onCleared: () -> Void = {}
    @State private var filter = MSFilter.shared
    @State private var overridden: Set<String> = []
    @State private var pending = false
    @State private var error: String?

    var body: some View {
        if let pid = filter.projectId {
            let label = store.shell?.projects.first { $0.id == pid }?.name ?? "Unavailable project"
            MSSection("Project") {
                HStack(spacing: 12) {
                    Text(label).font(MSType.body).foregroundStyle(T3M.fg).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !pending && !overridden.isEmpty {
                        Button("Use defaults") { Task { await clear(pid) } }
                            .font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.primary)
                            .buttonStyle(.plain)
                            .accessibilityHint("Use environment defaults for this project")
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(minHeight: 64)
            }
            .task(id: pid) { await load(pid) }
            .alert("Could not save settings", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
    }

    private func load(_ pid: String) async {
        var found: Set<String> = []
        await withTaskGroup(of: (String, Bool).self) { group in
            for k in keys {
                group.addTask { (k, await store.fetchKV("settings.project.\(pid).\(k)") != nil) }
            }
            for await (k, has) in group where has { found.insert(k) }
        }
        overridden = found
    }

    private func clear(_ pid: String) async {
        pending = true
        for k in overridden { await store.deleteKV("settings.project.\(pid).\(k)") }
        await load(pid)
        pending = false
        if !overridden.isEmpty { error = "Some project values could not be removed." }
        onCleared()
    }
}
