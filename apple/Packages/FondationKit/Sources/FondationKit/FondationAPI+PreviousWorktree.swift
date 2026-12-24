import Foundation

/// "Composer: Previous Worktree" (⌘⇧L) : un nouveau thread reprend le worktree du dernier thread
/// du projet qui en avait un, au lieu d'en créer un neuf ou de travailler dans le checkout courant.
public struct PreviousWorktreeCandidate: Equatable, Sendable {
    public let path: String
    public let branch: String
    public let threadTitle: String

    public init(path: String, branch: String, threadTitle: String) {
        self.path = path; self.branch = branch; self.threadTitle = threadTitle
    }

    /// Libellé du menu Workspace : nom du dossier du worktree.
    public var label: String { (path as NSString).lastPathComponent }
}

@MainActor
public extension FondationStoreViewModel {
    /// Worktree du thread le plus récemment mis à jour de ce projet (threads actifs).
    func previousWorktree(projectId: String?) -> PreviousWorktreeCandidate? {
        guard let projectId else { return nil }
        let threads = (shell?.activeThreads ?? []) + settledThreads
        return threads
            .filter { $0.projectId == projectId && $0.worktreePath?.isEmpty == false && $0.branch?.isEmpty == false }
            .max { $0.updatedAtMs < $1.updatedAtMs }
            .map { PreviousWorktreeCandidate(path: $0.worktreePath!, branch: $0.branch!, threadTitle: $0.title) }
    }

    /// Lie un thread neuf (créé sans worktree) au worktree existant : commande `worktree_bound`.
    func bindWorktree(threadId: String, to c: PreviousWorktreeCandidate) async {
        let envelope: [String: Any] = [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": ["type": "worktree_bound", "thread_id": threadId, "branch": c.branch, "worktree_path": c.path],
        ]
        var req = URLRequest(url: baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: envelope)
        _ = try? await session.data(for: req)
        await refreshShell()
    }
}
