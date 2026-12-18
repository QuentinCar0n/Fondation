import SwiftUI
import FondationKit

// [ios-thread] Menu « Git controls » (T3 ThreadGitControls.tsx useThreadGitMenuDefinition) :
// - « Merge back to source » (sous-titre « Bring this thread's latest turn into its source ») sur un fork
//   dont le dernier tour est fini (ThreadRouteScreen.tsx handleMergeBack, puis ouverture du fil source ;
//   échec « Couldn't merge back »). Démon : GET / POST /api/threads/{id}/merge-back (thread_merge_back.rs) :
//   transfert de contexte vers le fil source, aucune action git. Confirmation avant l'envoi.
// - Projets multi-dépôts : dossier qui n'est pas un dépôt (repositoriesOnly) = ligne d'état
//   « Repository worktrees », pas d'action rapide, Review « Turn diffs », More « Repositories » ; dépôt racine
//   avec dépôts imbriqués (tracksRepositories) = More « Commit, branches, repositories ».
//   Démon : GET /api/projects/{id}/repositories (project_repositories.rs).

struct MobileMergeBackInfo: Decodable, Equatable {
    let available: Bool
    let targetThreadId: String?
    let targetTitle: String?
    let runId: String?
    enum CodingKeys: String, CodingKey {
        case available
        case targetThreadId = "target_thread_id"
        case targetTitle = "target_title"
        case runId = "run_id"
    }
}

/// Forme Git du projet du fil (T3 `repositoriesOnly` / `tracksRepositories`).
struct MobileRepositoryShape: Equatable {
    var repositoriesOnly = false
    var tracksRepositories = false
}

@MainActor
@Observable
final class MobileThreadMergeBackStore {
    static let shared = MobileThreadMergeBackStore()
    var infos: [String: MobileMergeBackInfo] = [:]
    var shapes: [String: MobileRepositoryShape] = [:]
    /// Fil dont la fusion attend la confirmation.
    var confirming: String?
    var busy = false

    func refresh(_ store: FondationStoreViewModel, threadId: String, projectId: String?) async {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/merge-back")
        if let (data, resp) = try? await DaemonClient.shared.data(from: url),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let info = try? JSONDecoder().decode(MobileMergeBackInfo.self, from: data), infos[threadId] != info {
            infos[threadId] = info
        }
        guard let projectId else { return }
        struct Repo: Decodable { let relative_path: String }
        let rurl = store.baseURL.appendingPathComponent("api/projects/\(projectId)/repositories")
        guard let (data, resp) = try? await DaemonClient.shared.data(from: rurl),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let repos = try? JSONDecoder().decode([Repo].self, from: data) else { return }
        let rootIsRepo = repos.contains { $0.relative_path == "." }
        let shape = MobileRepositoryShape(repositoriesOnly: !rootIsRepo && !repos.isEmpty,
                                          tracksRepositories: rootIsRepo && repos.count > 1)
        if shapes[projectId] != shape { shapes[projectId] = shape }
    }

    /// T3 handleMergeBack : envoie, puis ouvre le fil source.
    func mergeBack(_ store: FondationStoreViewModel, threadId: String) async {
        guard !busy, let info = infos[threadId], info.available, let target = info.targetThreadId else { return }
        busy = true
        defer { busy = false }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(threadId)/merge-back"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["run_id": info.runId ?? ""])
        let result = try? await DaemonClient.shared.data(for: req)
        guard ((result?.1 as? HTTPURLResponse)?.statusCode ?? 0) == 200 else {
            let text = result.flatMap { String(data: $0.0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            MobileThreadPRLinks.alert("Couldn't merge back", text.isEmpty ? "Try again." : text)
            return
        }
        infos[threadId] = nil
        await store.refreshShell()
        NotificationCenter.default.post(name: .mobileOpenThreadFromIssue, object: target)
    }
}

/// Ligne « Merge back to source » du menu Git controls (absente hors fork prêt).
struct MobileThreadMergeBackMenuItem: View {
    var store: FondationStoreViewModel
    @State private var merge = MobileThreadMergeBackStore.shared

    var body: some View {
        if let tid = store.selectedThread?.id, merge.infos[tid]?.available == true {
            Button { merge.confirming = tid } label: {
                Label("Merge back to source", systemImage: "arrow.triangle.merge")
                Text("Bring this thread's latest turn into its source")
            }
        }
    }
}

/// Charge l'état de fusion et la forme du projet, et pose la confirmation sur l'écran du fil.
struct MobileThreadMergeBackHost: ViewModifier {
    var store: FondationStoreViewModel
    @State private var merge = MobileThreadMergeBackStore.shared

    func body(content: Content) -> some View {
        let tid = store.selectedThread?.id
        content
            .task(id: "\(tid ?? "")|\(store.selectedThread?.runState.isWorking == true)") {
                guard let tid else { return }
                await merge.refresh(store, threadId: tid, projectId: store.selectedThread?.projectId)
            }
            .confirmationDialog(confirmTitle, isPresented: confirmBinding, titleVisibility: .visible) {
                Button("Merge back") {
                    if let id = merge.confirming { Task { await merge.mergeBack(store, threadId: id) } }
                    merge.confirming = nil
                }
                Button("Cancel", role: .cancel) { merge.confirming = nil }
            } message: {
                Text("Its latest turn goes to the source thread with its next message. Files and branches stay as they are.")
            }
    }

    private var confirmTitle: String {
        let title = merge.confirming.flatMap { merge.infos[$0]?.targetTitle }
        return title.map { "Merge back to \($0)?" } ?? "Merge back to source?"
    }

    private var confirmBinding: Binding<Bool> {
        Binding(get: { merge.confirming != nil }, set: { if !$0 { merge.confirming = nil } })
    }
}

extension FondationStoreViewModel {
    /// Forme multi-dépôts du projet du fil affiché (vide tant qu'elle n'est pas chargée).
    var mobileRepositoryShape: MobileRepositoryShape {
        guard let pid = selectedThread?.projectId else { return MobileRepositoryShape() }
        return MobileThreadMergeBackStore.shared.shapes[pid] ?? MobileRepositoryShape()
    }
}
