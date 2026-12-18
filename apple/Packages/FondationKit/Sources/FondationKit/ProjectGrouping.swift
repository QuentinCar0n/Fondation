import Foundation

/// Repository of a project, from the daemon (`GET /api/project-repositories`): the git top level that
/// holds the project folder and its origin URL, both nil outside git.
public struct ProjectRepositoryInfo: Codable, Sendable, Equatable, Hashable {
    public let projectId: String
    public let repoRoot: String?
    public let remoteUrl: String?

    public init(projectId: String, repoRoot: String?, remoteUrl: String?) {
        self.projectId = projectId
        self.repoRoot = repoRoot
        self.remoteUrl = remoteUrl
    }

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id", repoRoot = "repo_root", remoteUrl = "remote_url"
    }
}

/// iOS Settings > General > Project grouping (`MobilePref.projectGrouping`): how the chat list puts
/// projects together.
public enum ProjectGrouping: String, Sendable, CaseIterable {
    /// Projects of the same repository (same origin, or same folder without one) show as one.
    case repository
    /// Same repository and same path inside it: monorepo folders stay apart, clones of one repo merge.
    case repositoryPath = "repository_path"
    /// Every project on its own.
    case separate

    public static let `default` = ProjectGrouping.repository

    public init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .default }

    public static let options: [(id: String, label: String, detail: String)] = [
        ("repository", "Group by repository", "Matching repositories appear as one project."),
        ("repository_path", "Group by repository path", "Keep monorepo paths separate."),
        ("separate", "Keep separate", "Show every workspace as its own project."),
    ]

    /// Same repository whatever its URL form: `git@github.com:o/r.git`, `https://github.com/o/r` and
    /// `ssh://git@github.com/o/r.git` all read `github.com/o/r`. A port is not part of the identity.
    public static func normalizedRemote(_ url: String) -> String {
        var u = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["https://", "http://", "ssh://", "git://"] where u.hasPrefix(scheme) { u.removeFirst(scheme.count) }
        if let at = u.firstIndex(of: "@"), !u[..<at].contains("/") { u = String(u[u.index(after: at)...]) }
        if let colon = u.firstIndex(of: ":"), !u[..<colon].contains("/") {
            // scp form `host:owner/repo`, or `host:port/owner/repo`.
            let after = u[u.index(after: colon)...]
            let rest = after.drop { $0.isNumber }
            u = String(u[..<colon]) + "/" + (rest.hasPrefix("/") ? String(rest.dropFirst()) : String(after))
        }
        while u.hasSuffix("/") { u.removeLast() }
        if u.hasSuffix(".git") { u.removeLast(4) }
        return u
    }

    /// Path of `root` inside `repoRoot`, "" for the top level, nil when it is not inside.
    static func relativePath(_ root: String, in repoRoot: String) -> String? {
        let r = Self.trimmed(root), top = Self.trimmed(repoRoot)
        if r == top { return "" }
        guard r.hasPrefix(top + "/") else { return nil }
        return String(r.dropFirst(top.count + 1))
    }

    private static func trimmed(_ p: String) -> String {
        var s = p
        while s.count > 1, s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Group of a project: projects with the same key show as one.
    public func key(projectId: String, rootPath: String, repository: ProjectRepositoryInfo?) -> String {
        guard self != .separate, let repository, let top = repository.repoRoot else { return "project:\(projectId)" }
        let repo = repository.remoteUrl.map { "remote:" + Self.normalizedRemote($0) } ?? "root:" + Self.trimmed(top)
        switch self {
        case .repository: return repo
        case .repositoryPath: return repo + "|" + (Self.relativePath(rootPath, in: top) ?? Self.trimmed(rootPath))
        case .separate: return "project:\(projectId)"
        }
    }

    /// Name of a group of several projects: the repository name, with the path inside it when the
    /// grouping keeps paths apart ("fondation", "fondation/apps/web").
    public func name(rootPath: String, repository: ProjectRepositoryInfo) -> String? {
        guard let top = repository.repoRoot else { return nil }
        let base = repository.remoteUrl.map { Self.normalizedRemote($0) } ?? Self.trimmed(top)
        let repoName = base.split(separator: "/").last.map(String.init) ?? base
        guard self == .repositoryPath, let rel = Self.relativePath(rootPath, in: top), !rel.isEmpty else { return repoName }
        return repoName + "/" + rel
    }

    /// Project ids of each group, in the order of `projects`: the first project of a group stands for it.
    public func groups(_ projects: [(id: String, rootPath: String)],
                       repositories: [String: ProjectRepositoryInfo]) -> [(key: String, projectIds: [String])] {
        var order: [String] = []
        var members: [String: [String]] = [:]
        for p in projects {
            let k = key(projectId: p.id, rootPath: p.rootPath, repository: repositories[p.id])
            if members[k] == nil { order.append(k) }
            members[k, default: []].append(p.id)
        }
        return order.map { ($0, members[$0] ?? []) }
    }
}

public extension FondationStoreViewModel {
    /// Repository of each project (`GET /api/project-repositories`). Empty with a daemon that does not
    /// serve it: the chat list then keeps every project separate.
    func projectRepositories() async -> [ProjectRepositoryInfo] {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/project-repositories"))
        req.timeoutInterval = 30
        guard let (data, resp) = try? await daemonData(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return (try? JSONDecoder().decode([ProjectRepositoryInfo].self, from: data)) ?? []
    }
}
