import Foundation

// Actions Git de la carte environnement de T3 (GitActionsControl) : dialogue Commit (fichiers,
// message auto-généré, branche neuve), "Initialize Git" et "Publish repository".
// Routes : crate fondation-remote, git_actions.rs.

public struct GitChangedFile: Codable, Sendable, Hashable, Identifiable {
    public let path: String
    public let status: String
    public var id: String { path }
    public init(path: String, status: String) { self.path = path; self.status = status }
}

extension FondationStoreViewModel {
    private func gitActionRequest(_ path: String, method: String = "POST", body: [String: Any]? = nil) async -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return (0, Data()) }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    public func gitChangedFiles(projectId: String) async -> [GitChangedFile] {
        let (code, data) = await gitActionRequest("api/projects/\(projectId)/git/changed-files", method: "GET")
        guard code == 200 else { return [] }
        return (try? JSONDecoder().decode([GitChangedFile].self, from: data)) ?? []
    }

    /// Commit des fichiers choisis ; `message` vide : message auto-généré. Renvoie une erreur lisible ou nil.
    public func gitCommitSelected(projectId: String, files: [String], message: String, newBranch: String?) async -> String? {
        var body: [String: Any] = ["files": files, "message": message]
        if let newBranch { body["new_branch"] = newBranch }
        let (code, data) = await gitActionRequest("api/projects/\(projectId)/git/commit-selected", body: body)
        await refreshGit(projectId: projectId)
        return code == 200 ? nil : (String(data: data, encoding: .utf8) ?? "Action failed")
    }

    public func gitInit(projectId: String) async -> String? {
        let (code, data) = await gitActionRequest("api/projects/\(projectId)/git/init", body: [:])
        await refreshGit(projectId: projectId)
        return code == 200 ? nil : (String(data: data, encoding: .utf8) ?? "Git initialization failed")
    }

    public func gitPublish(projectId: String, repository: String, remote: String, provider: String, name: String, isPublic: Bool) async -> String? {
        let (code, data) = await gitActionRequest("api/projects/\(projectId)/git/publish", body: [
            "repository": repository, "remote": remote, "provider": provider, "name": name, "public": isPublic,
        ])
        await refreshGit(projectId: projectId)
        return code == 200 ? nil : (String(data: data, encoding: .utf8) ?? "Action failed")
    }
}
