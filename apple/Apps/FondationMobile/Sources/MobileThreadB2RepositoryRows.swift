import FondationKit
import SwiftUI

// [threads-B2] Section « Repositories » de la feuille Git (T3 git/ThreadRepositoryRows.tsx, GitOverviewSheet.tsx 473) :
// - fil en place : dépôts épinglés (MobileThreadARepositoryPins), « Other repositories… » / « Add a tracked
//   repository to this thread » ; liste ouverte vide -> « No other repositories » ; dossier du fil qui n'est pas un
//   dépôt et sans dépôt listé -> « Repositories appear here once this thread changes them. » ;
// - fil à dossier de tâche (worktree d'un projet dont la racine n'est pas un dépôt, thread_task_folder.rs) : ses
//   worktrees de dépôts, « This thread has no repository worktrees yet. », « Add a worktree of a tracked
//   repository », « Adding a worktree of <nom>… », échec « Could not add <nom> » avec la raison du démon ;
// - au-delà de 4 dépôts : « Show <n> more » / « Show fewer ».
// Comme T3, l'ajout ne propose que si la connexion lit les fichiers (filesystem:read).

struct MobileThreadB2TaskFolder: Decodable, Equatable {
    struct Repo: Decodable, Equatable, Identifiable {
        let name: String
        let relativePath: String
        let repositoryPath: String
        let worktreePath: String
        var id: String { repositoryPath }
        enum CodingKeys: String, CodingKey {
            case name, relativePath = "relative_path", repositoryPath = "repository_path", worktreePath = "worktree_path"
        }
    }
    let root: String
    let branch: String?
    let repositories: [Repo]
}

struct MobileThreadB2RepositoryRows: View {
    let store: FondationStoreViewModel
    let threadId: String
    let projectId: String
    /// T3 explainsEmpty = !isRepo (dossier du fil sans dépôt à sa racine).
    let threadFolderIsRepo: Bool
    @State private var pins = MobileThreadARepositoryPins.shared
    @State private var scopes = MobileThreadB2Scopes.shared
    @State private var taskFolder: MobileThreadB2TaskFolder?
    @State private var taskLoaded = false
    @State private var showAll = false
    @State private var pickerOpen = false
    @State private var addingName: String?
    @State private var failure: (title: String, message: String)?
    /// État Git local de chaque ligne (T3 repositoryRowDescription), par dossier.
    @State private var statuses: [String: RepositoryStatusLoad] = [:]

    static let visibleCount = 4

    private struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let detail: String
        let pinned: MobileThreadARepository?
        /// Dossier dont on lit l'état : le worktree du dossier de tâche, sinon le dépôt épinglé.
        let path: String
    }

    private var tracked: [MobileThreadARepository] {
        (pins.tracked[projectId] ?? []).filter { $0.relativePath != "." }
    }

    private var rows: [Row] {
        if let tf = taskFolder {
            return tf.repositories.map { Row(id: $0.repositoryPath, name: $0.name, detail: $0.relativePath, pinned: nil, path: $0.worktreePath) }
        }
        return pins.pinned(threadId).map { Row(id: $0.repositoryPath, name: $0.name, detail: $0.relativePath, pinned: $0, path: $0.repositoryPath) }
    }

    private var others: [MobileThreadARepository] {
        let taken = Set(rows.map(\.id))
        return tracked.filter { !taken.contains($0.repositoryPath) }
    }

    /// T3 reachesTracked : le projet suit des dépôts.
    private var reachesTracked: Bool { !tracked.isEmpty }
    private var offersPicker: Bool { reachesTracked && scopes.canReadFiles }
    private var explainsEmpty: Bool { rows.isEmpty && reachesTracked && (taskFolder != nil || !threadFolderIsRepo) }

    var body: some View {
        Group {
            if taskLoaded && (!rows.isEmpty || explainsEmpty || offersPicker) {
                Section("Repositories") {
                    if explainsEmpty {
                        Text(taskFolder == nil ? "Repositories appear here once this thread changes them."
                             : "This thread has no repository worktrees yet.")
                            .font(.system(size: 13)).foregroundStyle(T3M.muted)
                    }
                    let all = rows
                    let shown = showAll || all.count <= Self.visibleCount ? all : Array(all.prefix(Self.visibleCount))
                    ForEach(shown) { row in
                        if let repo = row.pinned {
                            NavigationLink {
                                MobileThreadAPinnedRepositorySheet(threadId: threadId, repo: repo)
                            } label: { rowLabel(row) }
                        } else {
                            rowLabel(row)
                        }
                    }
                    let hidden = all.count - shown.count
                    if hidden > 0 || (showAll && all.count > Self.visibleCount) {
                        Button { showAll.toggle() } label: {
                            Label {
                                Text(showAll ? "Show fewer" : "Show \(hidden) more").font(.system(size: 15)).foregroundStyle(T3M.fg)
                            } icon: { Image(systemName: showAll ? "chevron.up" : "chevron.down").foregroundStyle(T3M.fg) }
                        }
                    }
                    if offersPicker {
                        Button { pickerOpen.toggle() } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(addingName.map { "Adding a worktree of \($0)…" } ?? "Other repositories…")
                                        .font(.system(size: 15)).foregroundStyle(T3M.fg)
                                    if !pickerOpen && addingName == nil {
                                        Text(taskFolder == nil ? "Add a tracked repository to this thread"
                                             : "Add a worktree of a tracked repository")
                                            .font(.system(size: 12)).foregroundStyle(T3M.muted)
                                    }
                                }
                            } icon: { Image(systemName: "folder.badge.plus").foregroundStyle(T3M.fg) }
                        }
                        .disabled(addingName != nil)
                        if pickerOpen {
                            if others.isEmpty {
                                Text("No other repositories").font(.system(size: 13)).foregroundStyle(T3M.muted)
                            } else {
                                ForEach(others) { repo in
                                    Button { pick(repo) } label: {
                                        Label {
                                            Text(repo.name).font(.system(size: 15)).foregroundStyle(T3M.fg)
                                        } icon: { Image(systemName: "plus").foregroundStyle(T3M.fg) }
                                    }
                                }
                            }
                        }
                    }
                }
            } else if !taskLoaded {
                // Un Group vide ne lance pas son .task : ligne invisible le temps du chargement.
                Color.clear.frame(height: 0).listRowBackground(Color.clear).accessibilityHidden(true)
            }
        }
        .task(id: threadId) { await load() }
        .alert(failure?.title ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure?.message ?? "") }
    }

    private func rowLabel(_ row: Row) -> some View {
        let description = statuses[row.path]?.description ?? RepositoryRowStatus.description(nil)
        return VStack(alignment: .leading, spacing: 2) {
            Text(row.name).font(.system(size: 15)).foregroundStyle(T3M.fg)
            Text(description).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
        }
        .task(id: row.path) {
            if statuses[row.path] == nil { statuses[row.path] = await store.repositoryStatus(threadId: threadId, path: row.path) }
        }
    }

    private func load() async {
        await pins.loadTracked(store: store, projectId: projectId)
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/task-folder")
        if let (d, r) = try? await URLSession.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200 {
            taskFolder = (try? JSONDecoder().decode(MobileThreadB2TaskFolder?.self, from: d)) ?? nil
        }
        taskLoaded = true
        statuses = [:]
    }

    private func pick(_ repo: MobileThreadARepository) {
        guard taskFolder != nil else {
            // Pins au-delà des premiers seraient repliés hors de vue (T3).
            if pins.pinned(threadId).count >= Self.visibleCount { showAll = true }
            pins.pin(threadId, repo)
            pickerOpen = false
            return
        }
        guard addingName == nil else { return }
        addingName = repo.name
        pickerOpen = false
        Task {
            var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(threadId)/task-folder/repositories"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["repository_path": repo.repositoryPath])
            let res = try? await URLSession.shared.data(for: req)
            addingName = nil
            let code = (res?.1 as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                let text = res.flatMap { String(data: $0.0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                failure = ("Could not add \(repo.name)", text.isEmpty ? "An error occurred." : text)
                return
            }
            await load()
            showAll = true
        }
    }
}
