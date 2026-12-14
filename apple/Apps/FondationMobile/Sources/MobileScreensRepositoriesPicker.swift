import FondationKit
import SwiftUI

// [ios-screens] T3 iOS NewTaskRepositoriesPickerRouteScreen (NewTaskContextPickerScreens.tsx) : dans un
// projet qui suit plusieurs dépôts, choix des dépôts qui reçoivent un worktree sur la branche du thread.
// Liste GET /api/projects/{id}/repositories, choix enregistré par PUT /api/projects/{id}/worktree-repositories
// (WorktreeRepositoriesAPI) ; le démon crée un worktree par dépôt coché (worktree_repositories.rs).
// Puce "Repositories" dans la ligne du brouillon quand "New worktree" est choisi et que le projet a 2 dépôts ou plus.

@MainActor @Observable
final class MobileScreensRepositoriesModel {
    var choices: [MSProjectRepo]?
    /// Chemins cochés ; nil = jamais choisi (présélection T3 : tous, 8 au plus).
    var saved: [String]?
    var failed = false

    var selected: Set<String> {
        if let saved { return Set(saved) }
        // [threads-B1] T3 resolveWorktreeRepositorySelection : tous par défaut jusqu'à 8, aucun au-delà (choix requis).
        let all = choices ?? []
        return all.count <= 8 ? Set(all.map(\.repositoryPath)) : []
    }

    /// [threads-B1] T3 worktreeRepositorySelection.label.
    var selectionLabel: String {
        guard let choices else { return "Repositories" }
        if needsChoice { return "Choose repositories" }
        let n = selected.count
        if n == 0 { return "No repositories" }
        if n != 1 && n == choices.count { return "All repositories" }
        return n == 1 ? "1 repository" : "\(n) repositories"
    }

    /// T3 selection.needsChoice : plus de 8 dépôts et aucun choix enregistré.
    var needsChoice: Bool { saved == nil && (choices?.count ?? 0) > 8 }

    func load(store: FondationStoreViewModel, projectId: String) async {
        failed = false
        if let s = UserDefaults.standard.string(forKey: "FONDATION_REPOS_SLOW"), let n = Double(s) {
            try? await Task.sleep(for: .seconds(n)) // test : "Loading repositories…"
        }
        let base = store.baseURL
        guard let (d, r) = try? await URLSession.shared.data(from: base.appendingPathComponent("api/projects/\(projectId)/repositories")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode([MSProjectRepo].self, from: d) else {
            failed = true
            choices = []
            return
        }
        struct Choice: Decodable { let repositories: [String]? }
        if let (cd, cr) = try? await URLSession.shared.data(from: base.appendingPathComponent("api/projects/\(projectId)/worktree-repositories")),
           (cr as? HTTPURLResponse)?.statusCode == 200, let c = try? JSONDecoder().decode(Choice.self, from: cd) {
            saved = c.repositories
        }
        choices = list.filter { $0.relativePath != "." || list.count == 1 }
    }

    func set(_ paths: [String], store: FondationStoreViewModel, projectId: String) {
        saved = paths
        Task { await WorktreeRepositoriesAPI.save(base: store.baseURL, projectId: projectId, repositories: paths) }
    }
}

struct MobileScreensRepositoriesPicker: View {
    let store: FondationStoreViewModel
    let projectId: String
    /// Modèle de la puce ; nil = modèle propre à l'écran (route de test).
    var shared: MobileScreensRepositoriesModel?
    @State private var own = MobileScreensRepositoriesModel()
    @Environment(\.dismiss) private var dismiss
    private var model: MobileScreensRepositoriesModel { shared ?? own }

    var body: some View {
        NavigationStack {
            Group {
                if let choices = model.choices, !choices.isEmpty {
                    List {
                        Section {
                            ForEach(choices, id: \.repositoryPath) { c in row(c, choices: choices) }
                        } header: { header(choices) }
                    }
                } else {
                    VStack(spacing: 12) {
                        if model.choices == nil { ProgressView() }
                        Text(model.choices == nil ? "Loading repositories…" : "This project tracks no repositories")
                            .font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(16)
                }
            }
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle("Repositories")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .task { if model.choices == nil { await model.load(store: store, projectId: projectId) } }
    }

    private func header(_ choices: [MSProjectRepo]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.needsChoice ? "Choose the repositories this thread works on." : "Each gets its own worktree on the thread's branch.")
                .font(.system(size: 13)).foregroundStyle(T3M.muted).textCase(nil)
            HStack(spacing: 8) {
                Button("Select all") { model.set(choices.map(\.repositoryPath), store: store, projectId: projectId) }
                    .disabled(model.selected.count == choices.count)
                Button("Select none") { model.set([], store: store, projectId: projectId) }
                    .disabled(!model.needsChoice && model.selected.isEmpty)
            }
            .buttonStyle(.bordered).controlSize(.small).textCase(nil)
        }
        .padding(.bottom, 4)
    }

    private func row(_ c: MSProjectRepo, choices: [MSProjectRepo]) -> some View {
        let on = model.selected.contains(c.repositoryPath)
        return Button {
            let sel = model.selected
            let next = choices.map(\.repositoryPath).filter { ($0 == c.repositoryPath) != sel.contains($0) }
            model.set(next, store: store, projectId: projectId)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder").foregroundStyle(T3M.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.name).foregroundStyle(T3M.fg)
                    if c.relativePath != c.name { Text(c.relativePath).font(.system(size: 12)).foregroundStyle(T3M.muted) }
                }
                Spacer()
                Image(systemName: on ? "checkmark.square.fill" : "square").foregroundStyle(on ? T3M.primary : T3M.muted)
            }
        }
        .accessibilityLabel(c.name)
        .accessibilityValue(on ? "checked" : "unchecked")
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// Puce "Repositories" de la ligne du brouillon (worktree, projet à plusieurs dépôts).
struct MobileScreensRepositoriesChip: View {
    let store: FondationStoreViewModel
    let projectId: String
    @State private var model = MobileScreensRepositoriesModel()
    @State private var open = false

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 0, height: 0) // [threads-B1] keeps the view alive so the load task runs
            if (model.choices?.count ?? 0) > 1 {
                Button { open = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder.badge.plus").font(.system(size: 12))
                        Text(model.selectionLabel).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(model.needsChoice ? T3M.warning : T3M.muted).padding(.horizontal, 8).frame(height: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // [threads-B1] T3 NewTaskDraftScreen : libellé et indice de la puce des dépôts.
                .accessibilityLabel("Repositories in the new worktree: \(model.selectionLabel)")
                .accessibilityHint("Chooses the repositories the new worktree holds")
            }
        }
        .task(id: projectId) { model = MobileScreensRepositoriesModel(); await model.load(store: store, projectId: projectId) }
        .sheet(isPresented: $open) { MobileScreensRepositoriesPicker(store: store, projectId: projectId, shared: model) }
    }
}
