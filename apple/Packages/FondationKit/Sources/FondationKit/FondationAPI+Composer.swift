import Foundation

// Données des déclencheurs du composer T3 : `@` fichiers et dossiers, `$` skills, `/` commandes.
// Routes servies par `crates/fondation-remote/src/composer.rs`.

/// Chemin du projet proposé par le menu `@` ("Files and folders").
public struct ProjectPathEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: String { path }
    public let path: String
    /// `file` ou `directory`.
    public let kind: String
    public var isDirectory: Bool { kind == "directory" }

    public init(path: String, kind: String) {
        self.path = path
        self.kind = kind
    }
}

/// Skill (`SKILL.md`) ou commande (`.claude/commands/*.md`).
public struct ComposerCatalogEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: String { "\(scope):\(name):\(path)" }
    public let name: String
    public let description: String
    /// `personal` ou `project`.
    public let scope: String
    /// Chemin absolu du fichier d'instructions ("View instructions").
    public let path: String

    public init(name: String, description: String, scope: String, path: String) {
        self.name = name
        self.description = description
        self.scope = scope
        self.path = path
    }
}

public struct ComposerCatalog: Codable, Sendable, Hashable {
    public var skills: [ComposerCatalogEntry]
    public var commands: [ComposerCatalogEntry]

    public init(skills: [ComposerCatalogEntry] = [], commands: [ComposerCatalogEntry] = []) {
        self.skills = skills
        self.commands = commands
    }
}

private let composerSession: URLSession = {
    let cfg = URLSessionConfiguration.default
    cfg.timeoutIntervalForRequest = 10
    return URLSession(configuration: cfg)
}()

extension FondationStoreViewModel {
    /// Fichiers et dossiers du projet filtrés côté daemon (menu `@`).
    public func fetchProjectPaths(projectId: String, query: String, limit: Int = 50) async -> [ProjectPathEntry] {
        guard var comps = URLComponents(
            url: baseURL.appendingPathComponent("api/projects/\(projectId)/paths"),
            resolvingAgainstBaseURL: false
        ) else { return [] }
        comps.queryItems = [.init(name: "q", value: query), .init(name: "limit", value: String(limit))]
        guard let url = comps.url,
              let (data, resp) = try? await DaemonClient.shared.data(from: url, via: composerSession),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return (try? JSONDecoder().decode([ProjectPathEntry].self, from: data)) ?? []
    }

    /// Skills et commandes personnels et du projet (menus `$` et `/`).
    public func fetchComposerCatalog(projectId: String?) async -> ComposerCatalog {
        guard var comps = URLComponents(
            url: baseURL.appendingPathComponent("api/composer/catalog"),
            resolvingAgainstBaseURL: false
        ) else { return ComposerCatalog() }
        if let projectId { comps.queryItems = [.init(name: "project_id", value: projectId)] }
        guard let url = comps.url,
              let (data, resp) = try? await DaemonClient.shared.data(from: url, via: composerSession),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return ComposerCatalog() }
        return (try? JSONDecoder().decode(ComposerCatalog.self, from: data)) ?? ComposerCatalog()
    }

    /// URL de téléchargement d'une pièce jointe déjà envoyée au daemon (aperçu QuickLook).
    public func assetURL(hash: String) -> URL {
        baseURL.appendingPathComponent("api/assets/\(hash)")
    }

    /// Télécharge une pièce jointe dans un fichier temporaire portant son nom (pour QuickLook).
    public func downloadAssetForPreview(_ asset: AssetRef) async -> URL? {
        guard let (data, resp) = try? await DaemonClient.shared.data(from: assetURL(hash: asset.hashBlake3), via: composerSession),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fondation-preview", isDirectory: true)
            .appendingPathComponent(asset.hashBlake3, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeName = asset.filename.replacingOccurrences(of: "/", with: "_")
        let file = dir.appendingPathComponent(safeName.isEmpty ? "attachment" : safeName)
        do {
            try data.write(to: file, options: .atomic)
            return file
        } catch {
            return nil
        }
    }
}
