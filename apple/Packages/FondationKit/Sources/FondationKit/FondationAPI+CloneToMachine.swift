import Foundation

/// T3 AddProjectToMachineDialog : source d'un clone vers une autre machine (remote, fichiers ignorés).
public struct CloneSource: Codable, Sendable, Equatable {
    public struct File: Codable, Sendable, Equatable, Hashable, Identifiable {
        public var id: String { path }
        public let path: String
        public let size: UInt64
        /// T3 : au-delà de 1 Mo, la ligne est marquée "Over 1 MB" et ne se coche pas.
        public var overLimit: Bool { size > 1024 * 1024 }
        public init(path: String, size: UInt64) { self.path = path; self.size = size }
    }
    public let rootPath: String
    public let remoteUrl: String?
    public let sshUrl: String?
    public let httpsUrl: String?
    public let files: [File]
    public let total: Int

    enum CodingKeys: String, CodingKey {
        case rootPath = "root_path", remoteUrl = "remote_url", sshUrl = "ssh_url", httpsUrl = "https_url", files, total
    }
}

public struct CloneToMachineError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// Appels du dialogue, vers le démon local (source) et vers le démon de la machine cible.
public enum CloneToMachineAPI {
    private static func request<T: Decodable>(_ base: URL, _ path: String, method: String = "GET",
                                              query: [URLQueryItem] = [], body: Any? = nil,
                                              timeout: TimeInterval = 60) async throws -> T {
        var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await DaemonClient.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw CloneToMachineError(message: String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    public static func source(base: URL, projectId: String, query: String = "") async throws -> CloneSource {
        try await request(base, "api/projects/\(projectId)/clone-source",
                          query: query.isEmpty ? [] : [.init(name: "query", value: query)])
    }

    /// Clone `remoteUrl` dans `destinationPath` sur la machine `target`, puis y copie les fichiers cochés.
    /// Renvoie le projet créé sur la cible.
    @discardableResult
    public static func clone(source: URL, projectId: String, target: URL, remoteUrl: String,
                             destinationPath: String, files: [String]) async throws -> AddedProject {
        let dest = (destinationPath as NSString)
        let parent = dest.deletingLastPathComponent
        let name = dest.lastPathComponent
        let added: AddedProject = try await request(target, "api/sources/clone", method: "POST",
                                                    body: ["url": remoteUrl, "parent": parent, "name": name], timeout: 900)
        if !files.isEmpty {
            struct Content: Codable { let path: String; let content_b64: String }
            let contents: [Content] = try await request(source, "api/projects/\(projectId)/ignored-files/read",
                                                        method: "POST", body: ["paths": files])
            struct Written: Decodable { let written: Int }
            let _: Written = try await request(target, "api/projects/\(added.projectId)/ignored-files/write", method: "POST",
                                               body: ["files": contents.map { ["path": $0.path, "content_b64": $0.content_b64] }])
        }
        return added
    }
}

// MARK: - Repositories in the new worktree (T3, projet multi-dépôts)

public struct ProjectRepository: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { repositoryPath }
    public let name: String
    public let relativePath: String
    public let repositoryPath: String
    public init(name: String, relativePath: String, repositoryPath: String) {
        self.name = name; self.relativePath = relativePath; self.repositoryPath = repositoryPath
    }
    enum CodingKeys: String, CodingKey { case name, relativePath = "relative_path", repositoryPath = "repository_path" }
}

/// Sélection T3 (`RNt`) : sans choix enregistré, tout est coché jusqu'à 8 dépôts ; au-delà, l'utilisateur
/// doit choisir ("Choose repositories", en orange). Libellés : "No repositories", "All repositories",
/// "1 repository", "N repositories".
public enum RepositorySelection {
    public static let autoSelectLimit = 8
    public struct State: Equatable, Sendable {
        public let selected: [String]
        public let label: String
        public let needsChoice: Bool
    }
    public static func resolve(choices: [ProjectRepository], chosen: [String]?) -> State {
        let small = choices.count <= autoSelectLimit
        let chosenSet = chosen.map(Set.init)
        let selected = choices.compactMap { c -> String? in
            (chosenSet.map { $0.contains(c.repositoryPath) } ?? small) ? c.repositoryPath : nil
        }
        let needs = chosen == nil && !small
        let label: String
        if needs { label = "Choose repositories" }
        else if selected.isEmpty { label = "No repositories" }
        else if selected.count != 1 && selected.count == choices.count { label = "All repositories" }
        else { label = selected.count == 1 ? "1 repository" : "\(selected.count) repositories" }
        return State(selected: selected, label: label, needsChoice: needs)
    }
}

public extension CloneToMachineAPI {
    static func repositories(base: URL, projectId: String) async throws -> [ProjectRepository] {
        var req = URLRequest(url: base.appendingPathComponent("api/projects/\(projectId)/repositories"))
        req.timeoutInterval = 20
        let (data, resp) = try await DaemonClient.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return try JSONDecoder().decode([ProjectRepository].self, from: data)
    }
}
