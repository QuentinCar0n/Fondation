import Foundation

// Listes PR et issues : premier affichage depuis le disque, puis revalidation.
//
// Le daemon répond vite quand sa liste est en cache (`cache.status` = fresh ou stale) et
// revalide en fond. Le client garde aussi la dernière réponse brute sur l'appareil, pour peindre
// la liste avant même le premier aller-retour (utile derrière le relais Fondation Connect).

/// `cache` des réponses de liste du daemon (`forge_cache::CacheMeta`).
public struct ForgeListCacheMeta: Codable, Sendable, Equatable {
    /// miss | fresh | stale
    public let status: String
    public let fetchedAtMs: UInt64
    public let ageMs: UInt64
    enum CodingKeys: String, CodingKey {
        case status
        case fetchedAtMs = "fetched_at_ms", ageMs = "age_ms"
    }
    public var isStale: Bool { status == "stale" }
}

private struct ForgeListCacheEnvelope: Decodable { let cache: ForgeListCacheMeta? }

/// Dernière réponse de chaque liste, rangée dans Caches (le système peut la vider).
public enum ForgeListDiskCache {
    private static let queue = DispatchQueue(label: "fondation.forge-list-cache", qos: .utility)

    private static var dir: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("fondation-forge-lists", isDirectory: true)
    }

    /// Nom de fichier stable et sûr pour une clé (FNV-1a 64 bits).
    static func fileName(_ key: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(format: "%016llx.json", h)
    }

    public static func load<T: Decodable>(_ key: String, as type: T.Type = T.self) -> T? {
        guard let url = dir?.appendingPathComponent(fileName(key)),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    public static func save(_ key: String, _ data: Data) {
        guard let dir else { return }
        queue.async {
            FondationLog.attempt(.persistence, "forge_list_cache.write") {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: dir.appendingPathComponent(fileName(key)), options: .atomic)
            }
        }
    }
}

extension FondationStoreViewModel {
    /// Clé disque d'une liste : un fichier par environnement, liste, état et limite.
    public func forgeListCacheKey(_ kind: String, state: String, limit: Int) -> String {
        "\(baseURL.absoluteString)|\(kind)|\(state)|\(limit)"
    }

    /// GET d'une liste forge du daemon. `fresh` : attendre une lecture récente (tirage,
    /// deuxième passe après une réponse `stale`). Garde la réponse sur le disque.
    func forgeListRequest<T: Decodable>(
        _ path: String, query: [URLQueryItem], fresh: Bool, cacheKey: String, timeout: TimeInterval = 45
    ) async throws -> (T, ForgeListCacheMeta?) {
        var comps = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        // Première passe : le daemon peut rendre sa liste périmée tout de suite (`swr`) ;
        // deuxième passe (`fresh`) : attendre la revalidation qu'il vient de lancer.
        comps.queryItems = query + [fresh ? .init(name: "fresh", value: "true") : .init(name: "swr", value: "true")]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = timeout
        let (data, resp) = try await DaemonClient.shared.data(for: req, via: forgeListSession)
        try Task.checkCancellation()
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
            throw ActivityAPIError(status: status, message: msg)
        }
        let value = try JSONDecoder().decode(T.self, from: data)
        let meta = (try? JSONDecoder().decode(ForgeListCacheEnvelope.self, from: data))?.cache
        ForgeListDiskCache.save(cacheKey, data)
        return (value, meta)
    }
}

private let forgeListSession: URLSession = {
    let cfg = URLSessionConfiguration.default
    cfg.timeoutIntervalForRequest = 45
    cfg.timeoutIntervalForResource = 90
    cfg.waitsForConnectivity = false
    return URLSession(configuration: cfg)
}()
