import Foundation

/// Go to file sans requête (T3 : « Showing the first {count} files. Search to find the rest. »).
public struct FirstFilesPage: Codable, Sendable, Equatable {
    public let files: [FileEntry]
    public let total: Int
}

extension FondationStoreViewModel {
    /// Les premiers fichiers du projet, dans l'ordre des chemins, et leur total (`/api/projects/{id}/files/first`).
    public func firstFiles(projectId: String, limit: Int = 100) async -> FirstFilesPage? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/projects/\(projectId)/files/first"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "limit", value: String(limit))]
        guard let url = comps?.url,
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(FirstFilesPage.self, from: data)
    }
}
