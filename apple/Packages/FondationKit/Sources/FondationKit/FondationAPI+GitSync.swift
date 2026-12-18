import Foundation

// Pull avec résultat (T3 GitActionsControl `pullResult`) : route `/api/projects/{id}/git/pull`
// enrichie de `status`, `ref_name`, `upstream_ref` (crate fondation-git, `pull_summary`).

public struct GitPullSummary: Codable, Sendable, Equatable {
    public let status: String
    public let refName: String
    public let upstreamRef: String?
    enum CodingKeys: String, CodingKey { case status, refName = "ref_name", upstreamRef = "upstream_ref" }

    /// Texte T3 : « Updated main from origin/main », « Updated main from upstream », « main is already synchronized. »
    public var description: String {
        guard status == "pulled" else { return "\(refName) is already synchronized." }
        if let upstreamRef { return "Updated \(refName) from \(upstreamRef)" }
        return "Updated \(refName) from upstream"
    }
}

extension FondationStoreViewModel {
    /// Pull fast-forward ; `.success` porte le résumé, `.failure` le message de git.
    public func gitPullSummary(projectId: String) async -> Result<GitPullSummary, MergeConflictError> {
        var req = URLRequest(url: gitURL("api/projects/\(projectId)/git/pull", projectId: projectId))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        let result: Result<GitPullSummary, MergeConflictError>
        if let (data, resp) = try? await DaemonClient.shared.data(for: req) {
            if (resp as? HTTPURLResponse)?.statusCode == 200, let s = try? JSONDecoder().decode(GitPullSummary.self, from: data) {
                result = .success(s)
            } else {
                result = .failure(MergeConflictError(message: String(data: data, encoding: .utf8) ?? "Pull failed"))
            }
        } else {
            result = .failure(MergeConflictError(message: "Pull failed: could not reach the server."))
        }
        await refreshGit(projectId: projectId)
        return result
    }
}

extension FondationStoreViewModel {
    private func gitPost(_ path: String, projectId: String, _ body: [String: Any]) async -> (Int, String) {
        var req = URLRequest(url: gitURL(path, projectId: projectId))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let (code, data) = await DaemonClient.shared.statusAndData(for: req)
        return (code, code == 0 ? DaemonClient.errorText(data) ?? "" : String(data: data, encoding: .utf8) ?? "")
    }

    /// Change de branche ; renvoie le message de git si le daemon refuse (T3 « Failed to switch ref. »).
    public func switchBranchReporting(projectId: String, name: String) async -> String? {
        let (code, text) = await gitPost("api/projects/\(projectId)/git/switch", projectId: projectId, ["name": name])
        await refreshGit(projectId: projectId)
        return code == 200 ? nil : (text.isEmpty ? "git refused the switch" : text)
    }

    /// Crée la branche et passe dessus (T3 « Failed to create and switch ref. » en cas de refus).
    public func createBranchReporting(projectId: String, name: String) async -> String? {
        let (code, text) = await gitPost("api/projects/\(projectId)/git/branch", projectId: projectId, ["name": name])
        await refreshGit(projectId: projectId)
        return code == 200 ? nil : (text.isEmpty ? "git refused the branch" : text)
    }
}
