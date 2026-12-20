import Foundation

// Thread scope of the project git routes (daemon `git_scope.rs`, the app runs git in the thread's
// own working directory). `/api/projects/{id}/git/*` and the pull request routes take
// `?thread_id=`: the daemon then works in that thread's worktree, on its branch, instead of the
// project's main checkout. Without it, a commit from a worktree thread would land on the main
// checkout's branch.

extension FondationStoreViewModel {
    /// Thread whose working directory receives the git actions of `projectId`: the selected
    /// thread when it belongs to that project.
    public func gitScopeThreadId(projectId: String) -> String? {
        guard let tid = selectedThreadId else { return nil }
        let thread = selectedThread ?? shell?.activeThreads.first(where: { $0.id == tid })
        guard let thread, thread.projectId == projectId else { return nil }
        return tid
    }

    /// URL of a project git route, scoped to the selected thread of that project.
    public func gitURL(_ path: String, projectId: String) -> URL {
        Self.gitURL(baseURL: baseURL, path: path, threadId: gitScopeThreadId(projectId: projectId))
    }

    /// `baseURL/path`, plus `?thread_id=` when `threadId` is set.
    public nonisolated static func gitURL(baseURL: URL, path: String, threadId: String?) -> URL {
        let url = baseURL.appendingPathComponent(path)
        guard let threadId, !threadId.isEmpty,
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        comps.queryItems = (comps.queryItems ?? []) + [URLQueryItem(name: "thread_id", value: threadId)]
        return comps.url ?? url
    }

    /// POST of a project git route, scoped like `gitURL`.
    func postGit(_ path: String, projectId: String, body: [String: Any]) async -> (Int, Data) {
        var req = URLRequest(url: gitURL(path, projectId: projectId))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return (0, Data()) }
        return (http.statusCode, data)
    }
}
