import Foundation

/// État Git local d'un dépôt listé dans la feuille Git d'un fil (T3 ThreadRepositoryRows,
/// `GET /api/threads/{id}/repository-status?path=`).
public struct RepositoryRowStatus: Decodable, Equatable, Sendable {
    public let isRepository: Bool
    public let branch: String?
    public let changedFiles: Int
    public let insertions: Int
    public let deletions: Int

    public init(isRepository: Bool, branch: String?, changedFiles: Int, insertions: Int, deletions: Int) {
        self.isRepository = isRepository
        self.branch = branch
        self.changedFiles = changedFiles
        self.insertions = insertions
        self.deletions = deletions
    }

    enum CodingKeys: String, CodingKey {
        case isRepository = "is_repository", branch, changedFiles = "changed_files", insertions, deletions
    }

    /// T3 `repositoryRowDescription` : « Checking status », « Not a Git repository »,
    /// « <branche> · Clean », « <branche> · 2 files · +10 −3 ».
    public static func description(_ s: RepositoryRowStatus?, error: String? = nil) -> String {
        guard let s else { return error ?? "Checking status" }
        guard s.isRepository else { return "Not a Git repository" }
        let branch = s.branch ?? "Detached HEAD"
        if s.changedFiles == 0 { return "\(branch) · Clean" }
        let files = s.changedFiles == 1 ? "1 file" : "\(s.changedFiles) files"
        return "\(branch) · \(files) · +\(diffCount(s.insertions)) \u{2212}\(diffCount(s.deletions))"
    }

    /// T3 formatDiffCount (Intl compact) : 1.2K au-delà de 999.
    public static func diffCount(_ n: Int) -> String {
        guard n >= 1000 else { return "\(n)" }
        let k = Double(n) / 1000
        return k >= 10 ? "\(Int(k))K" : String(format: "%.1fK", k).replacingOccurrences(of: ".0K", with: "K")
    }
}

/// Lecture de l'état d'un dépôt : état, ou message d'erreur du démon.
public enum RepositoryStatusLoad: Equatable, Sendable {
    case loaded(RepositoryRowStatus)
    case failed(String)

    public var description: String {
        switch self {
        case .loaded(let s): RepositoryRowStatus.description(s)
        case .failed(let e): RepositoryRowStatus.description(nil, error: e)
        }
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// État local du dépôt `path` (dans le dossier du fil ou la racine du projet).
    func repositoryStatus(threadId: String, path: String) async -> RepositoryStatusLoad {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/threads/\(threadId)/repository-status"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "path", value: path)]
        guard let url = comps?.url else { return .failed("Invalid path.") }
        do {
            let (d, r) = try await session.data(from: url)
            guard (r as? HTTPURLResponse)?.statusCode == 200 else {
                let text = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .failed(text.isEmpty ? "Could not read the repository status." : text)
            }
            return .loaded(try JSONDecoder().decode(RepositoryRowStatus.self, from: d))
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
