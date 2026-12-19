import FondationKit
import SwiftUI

// [threads-B2] Raccords de la vague threads-B2 :
// - skills connus et titres de fils pour les menus des liens d'une réponse (T3 ThreadFeed.tsx fileContextMenu) ;
// - ouverture d'un lien de fil `fondation://thread/<id>` (« Open thread ») ;
// - portées de la connexion (T3 useEnvironmentScope) : GET /api/connection/scopes du démon.

enum MobileThreadB2 {
    /// Catalogue des skills du projet du fil -> rendu Markdown (`$nom` en lien).
    @MainActor static func loadSkills(_ store: FondationStoreViewModel, projectId: String?) async {
        MarkdownThreadLinks.open = { id in NotificationCenter.default.post(name: .mobileB2PushThread, object: id) }
        MarkdownThreadLinks.title = { id in
            MainActor.assumeIsolated {
                let all = (store.shell?.activeThreads ?? []) + store.settledThreads
                return all.first { $0.id == id }?.title
            }
        }
        guard let projectId else { return }
        let skills = await store.fetchComposerCatalog(projectId: projectId).skills
        var map: [String: String] = [:]
        for s in skills { map[s.name] = s.path }
        if map != MarkdownSkillReferences.skills { MarkdownSkillReferences.skills = map }
    }

    /// `fondation://thread/<id>` : ouvre le fil s'il est connu.
    @MainActor static func openThreadLink(_ url: URL, store: FondationStoreViewModel) -> Bool {
        guard let id = MarkdownThreadLinks.threadId(of: url) else { return false }
        // T3 : navigation vers le fil (pile de MobileNativeRoot) ; selectedThreadId suit la vue du fil.
        NotificationCenter.default.post(name: .mobileB2PushThread, object: id)
        return true
    }
}

/// Portées accordées à cette connexion (T3 AuthScope). Le démon les donne par GET /api/connection/scopes ;
/// sans réponse (ancien démon), toutes les portées sont supposées accordées.
@MainActor
@Observable
final class MobileThreadB2Scopes {
    static let shared = MobileThreadB2Scopes()
    /// A paired device knows its grant before any request (kept with its token).
    private(set) var granted: Set<String>? = PairedClientTokens.shared.scopes(for: MobileActiveEnvironment.launchURL())
    private var loadedFor: URL?

    func has(_ scope: String) -> Bool { granted?.contains(scope) ?? true }
    var canOperateThread: Bool { has("orchestration:operate") }
    var canWriteSourceControl: Bool { has("source-control:write") }
    var canReadFiles: Bool { has("filesystem:read") }

    func load(_ base: URL, force: Bool = false) async {
        // Paired again (other scopes) or another environment: the token's grant at once.
        let paired = PairedClientTokens.shared.scopes(for: base)
        if let paired, paired != granted { granted = paired }
        if loadedFor == base && !force { return }
        loadedFor = base
        struct R: Decodable { let scopes: [String] }
        // With this device's client token: the daemon answers for this device, not for loopback.
        var req = URLRequest(url: base.appendingPathComponent("api/connection/scopes"))
        LocalDaemonAuth.shared.authorize(&req)
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
              let v = try? JSONDecoder().decode(R.self, from: d) else { granted = paired; return }
        granted = Set(v.scopes)
    }
}

extension MobileThreadB2 {
    /// T3 refreshProviders : POST /api/providers/refresh ; erreur lisible ou nil.
    @MainActor static func refreshModels(_ store: FondationStoreViewModel) async -> String? {
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/providers/refresh"))
        req.httpMethod = "POST"
        guard let (d, r) = try? await DaemonClient.shared.data(for: req) else {
            return "Could not reach the environment."
        }
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            if let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let e = o["error"] as? String { return e }
            let t = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? "The request failed (\(code))." : t
        }
        await store.refreshProviders()
        return nil
    }
}

/// Réglages de test (Debug seulement) : `-FONDATION_B2_TEST copy-fail,open-fail` force les échecs que le simulateur
/// ne produit pas (presse-papiers refusé, lien externe refusé).
enum MobileThreadB2Test {
    static let tokens: Set<String> = {
        #if DEBUG
        let raw = ProcessInfo.processInfo.environment["FONDATION_B2_TEST"]
            ?? UserDefaults.standard.string(forKey: "FONDATION_B2_TEST") ?? ""
        return Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        #else
        return []
        #endif
    }()

    static func on(_ token: String) -> Bool { tokens.contains(token) }
}

extension MobileThreadB2 {
    /// [threads-B2] T3 ThreadRouteScreen renderFilesInspector : `selectedThreadProject?.title ?? "Files"`.
    static func filesTitle(_ name: String?) -> String {
        guard let n = name?.trimmingCharacters(in: .whitespaces), !n.isEmpty else { return "Files" }
        return n
    }
}

extension MobileThreadB2 {
    /// [threads-B2] Le projet n'a pas de remote origin : T3 n'a pas de dépôt pour chercher les PR.
    @MainActor static func remoteMissing(_ store: FondationStoreViewModel, projectId: String) async -> Bool {
        var c = URLComponents(url: store.baseURL.appendingPathComponent("api/projects/\(projectId)/clone-source"),
                              resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "query", value: "\u{1}")]
        guard let url = c?.url, let (d, r) = try? await DaemonClient.shared.data(from: url),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
        return ((o["remote_url"] as? String) ?? "").isEmpty
    }
}

/// [threads-B2] Machine proposée par le menu `@` (T3 ComposerEnvironmentItem).
struct MobileThreadB2Environment: Hashable, Sendable {
    let id: String
    let name: String

    /// T3 COMPOSER_CONTEXT_MAX_RECORDS (contracts/composerContext.ts). Debug : `context-max=N` pour la preuve.
    static var maxRecords: Int {
        for t in MobileThreadB2Test.tokens where t.hasPrefix("context-max=") {
            if let n = Int(t.dropFirst("context-max=".count)) { return n }
        }
        return 200
    }

    /// Machines liées à la machine courante (GET /api/peers), sans la machine courante.
    @MainActor static func load(_ store: FondationStoreViewModel) async -> [MobileThreadB2Environment] {
        guard let (d, _) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/peers")),
              let list = try? JSONDecoder().decode([PeerLink].self, from: d) else { return [] }
        let current = store.shell?.environment.environmentId
        return list.filter { $0.environmentId != current }.map { .init(id: $0.environmentId, name: $0.name) }
    }

    /// T3 matchComposerEnvironmentItems : requête non vide, nom qui la contient (casse ignorée).
    static func items(_ envs: [MobileThreadB2Environment], query: String) -> [ComposerTriggerItem] {
        let q = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        guard !q.isEmpty else { return [] }
        return envs.filter { $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).contains(q) }
            .map { e in
                ComposerTriggerItem(id: "environment:\(e.id)\u{1F}\(e.name)", kind: .mention, title: e.name,
                                    subtitle: "Machine", glyph: .none, action: .insert(""))
            }
    }

    static func selected(_ item: ComposerTriggerItem) -> MobileThreadB2Environment? {
        guard item.id.hasPrefix("environment:") else { return nil }
        let rest = item.id.dropFirst("environment:".count).split(separator: "\u{1F}", maxSplits: 1).map(String.init)
        guard let id = rest.first else { return nil }
        return .init(id: id, name: rest.count > 1 ? rest[1] : item.title)
    }

    /// T3 environmentComposerContext : une fiche par machine (`environment_<id>`).
    static func record(_ e: MobileThreadB2Environment) -> ComposerContextRecord {
        var r = ComposerContextRecord(kind: "environment", contextId: "environment_\(e.id)")
        r.label = e.name
        r.environmentId = e.id
        return r
    }
}

extension Notification.Name {
    /// [threads-B2] Pousse la route d'un fil (lien `fondation://thread/<id>`).
    static let mobileB2PushThread = Notification.Name("mobileB2PushThread")
}
