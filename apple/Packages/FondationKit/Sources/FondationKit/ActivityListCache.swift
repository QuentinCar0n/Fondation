import Foundation

// Cache client des listes Issues / Pull requests : premier rendu immédiat depuis le disque,
// puis revalidation réseau en fond. Une entrée par démon, liste, état et limite.
//
// Le fichier est la réponse JSON brute du démon : le décodage reste celui de l'appel réseau,
// et un champ ajouté plus tard côté démon n'invalide pas le cache.

/// Liste d'activité mise en cache, avec la date de la lecture réseau qui l'a produite.
public struct CachedActivityList<Item: Decodable & Sendable>: Sendable {
    public let list: AggregatedList<Item>
    public let savedAt: Date
}

public enum ActivityListCache {
    /// Au-delà, une entrée n'est plus montrée (trop vieille pour aider).
    public static let maxAge: TimeInterval = 7 * 24 * 3600

    /// `~/Library/Caches/<bundle id>/activity-lists/` : un dossier par app, donc une build
    /// Debug à part ne lit jamais le cache de l'app installée.
    static var directory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let bundle = Bundle.main.bundleIdentifier ?? "fondation"
        return caches.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("activity-lists", isDirectory: true)
    }

    static func fileURL(base: URL, kind: String, state: String, limit: Int) -> URL {
        let raw = "\(base.absoluteString.lowercased())|\(kind)|\(state)|\(limit)"
        let key = String(raw.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        return directory.appendingPathComponent("\(key).json")
    }

    static func save(_ data: Data, base: URL, kind: String, state: String, limit: Int) {
        let url = fileURL(base: base, kind: kind, state: state, limit: limit)
        // Écriture hors du fil principal : la liste vient d'être rendue, rien n'attend ce fichier.
        DispatchQueue.global(qos: .utility).async {
            FondationLog.attempt(.persistence, "activity_list_cache.write") {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            }
        }
    }

    static func load<Item: Decodable & Sendable>(
        _: Item.Type, base: URL, kind: String, state: String, limit: Int
    ) -> CachedActivityList<Item>? {
        let url = fileURL(base: base, kind: kind, state: state, limit: limit)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let saved = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(saved) < maxAge,
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode(AggregatedList<Item>.self, from: data)
        else { return nil }
        return CachedActivityList(list: list, savedAt: saved)
    }
}

/// Pages suivantes des listes Issues / Pull requests (défilement infini) : gardées en mémoire
/// pour la session. Le disque ne garde que la première page ; une liste déjà déroulée revient
/// telle quelle (même nombre de lignes) quand on rouvre la page, puis se revalide.
@MainActor
public enum ActivityListSession {
    private static var entries: [String: (limit: Int, value: Any)] = [:]

    /// Retient la dernière liste lue pour `key` (environnement, liste, état) et sa limite.
    public static func remember<T>(_ value: T, key: String, limit: Int) {
        entries[key] = (limit, value)
    }

    /// Liste gardée pour `key`, seulement si elle couvre plus que `beyond` lignes demandées.
    public static func recall<T>(_: T.Type, key: String, beyond: Int) -> (limit: Int, value: T)? {
        guard let e = entries[key], e.limit > beyond, let v = e.value as? T else { return nil }
        return (e.limit, v)
    }
}

extension FondationStoreViewModel {
    /// Clé de session d'une liste d'activité : environnement, liste et état (pas la limite).
    public func activitySessionKey(_ kind: String, state: String) -> String {
        "\(baseURL.absoluteString.lowercased())|\(kind)|\(state)"
    }
}

/// Détails lus au survol d'une ligne : l'ouverture qui suit les reprend au lieu de relire `gh`.
/// Un détail préchargé ne sert qu'une fois et seulement pendant `ttl` : après une action,
/// la page détail relit toujours le démon.
@MainActor
final class ActivityDetailPrefetch {
    static let shared = ActivityDetailPrefetch()
    static let ttl: TimeInterval = 45

    private var issues: [String: (task: Task<IssueFullDetail, Error>, at: Date)] = [:]
    private var pulls: [String: (task: Task<PullRequestFullDetail, Error>, at: Date)] = [:]

    private func key(_ projectId: String, _ number: UInt64) -> String { "\(projectId)#\(number)" }

    func prefetchIssue(_ projectId: String, _ number: UInt64, _ load: @escaping @Sendable () async throws -> IssueFullDetail) {
        let k = key(projectId, number)
        if let e = issues[k], Date().timeIntervalSince(e.at) < Self.ttl { return }
        issues[k] = (Task { try await load() }, Date())
    }

    func takeIssue(_ projectId: String, _ number: UInt64) -> Task<IssueFullDetail, Error>? {
        guard let e = issues.removeValue(forKey: key(projectId, number)),
              Date().timeIntervalSince(e.at) < Self.ttl else { return nil }
        return e.task
    }

    func prefetchPull(_ projectId: String, _ number: UInt64, _ load: @escaping @Sendable () async throws -> PullRequestFullDetail) {
        let k = key(projectId, number)
        if let e = pulls[k], Date().timeIntervalSince(e.at) < Self.ttl { return }
        pulls[k] = (Task { try await load() }, Date())
    }

    func takePull(_ projectId: String, _ number: UInt64) -> Task<PullRequestFullDetail, Error>? {
        guard let e = pulls.removeValue(forKey: key(projectId, number)),
              Date().timeIntervalSince(e.at) < Self.ttl else { return nil }
        return e.task
    }

    /// Après une écriture (fermeture, fusion…) : aucun détail préchargé ne doit resservir.
    func clear() {
        issues.removeAll()
        pulls.removeAll()
    }
}
