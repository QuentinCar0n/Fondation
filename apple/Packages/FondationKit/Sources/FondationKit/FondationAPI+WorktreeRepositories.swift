import Foundation

/// Choix T3 "Repositories in the new worktree" transmis au daemon : chaque dépôt coché reçoit son
/// worktree sur la branche du thread (`PUT /api/projects/{id}/worktree-repositories`).
public enum WorktreeRepositoriesAPI {
    /// Enregistre les dépôts cochés du projet (chemins absolus). À appeler avant `create_thread`.
    @discardableResult
    public static func save(base: URL, projectId: String, repositories: [String]) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("api/projects/\(projectId)/worktree-repositories"))
        req.httpMethod = "PUT"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["repositories": repositories])
        guard let (_, resp) = try? await DaemonClient.shared.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }
}
