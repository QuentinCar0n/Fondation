import SwiftUI
import FondationKit

// États des fiches source control et issue tracker (T3 iOS SettingsSourceControlDetailRouteScreens.tsx) :
// - « Connect this environment to change its settings. » quand l'environnement n'est pas connecté (Unavailable).
// - Section « Sign in » (footer « A far higher API rate limit than a personal token or CLI login. ») de GitHub :
//   app GitHub de Fondation (GET /api/github-app, guide docs/github-app.md). « GitHub App not configured » tant
//   que l'identifiant client n'est pas posé. Le démon mène le flux par code d'appareil et garde le jeton.
// - Section « Projects » d'un traqueur (footer « Pick one or more <tracker> <scope>s for each project… ») quand la
//   clé enregistrée liste des équipes (Linear) ou projets (Jira). Liaisons gardées dans le KV du démon
//   (`issueTracker.<kind>.bindings`). En Debug, FONDATION_LINEAR_API remplace l'URL de l'API Linear (preuves sur
//   un serveur local, jamais de vraie clé).

let msUnavailableText = "Connect this environment to change its settings."

struct MSAppSignIn: Decodable, Equatable {
    let appName: String
    let clientId: String
}

/// Section « Sign in » d'un fournisseur de source control : app GitHub de Fondation, flux par code
/// d'appareil mené par le démon (GitHubAppSignInCard, routes /api/github-app). L'app affiche et copie le
/// code ; le jeton reste dans le trousseau du Mac qui fait tourner le démon, jamais sur l'appareil.
struct MSSourceControlSignInSection: View {
    @Bindable var store: FondationStoreViewModel
    let kind: String
    @State private var model = GitHubAppModel()

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if kind == "github" {
                MSSection("Sign in", footer: "Higher API rate limit than a token.") {
                    GitHubAppSignInCard(model: model, baseURL: store.baseURL, compact: true)
                        .padding(MSMetrics.innerPad)
                }
            }
        }
    }
}

// MARK: - Projets d'un traqueur

struct MSTrackerScope: Hashable, Identifiable {
    let key: String
    let name: String
    var id: String { key }
}

enum MSTrackerAPI {
    static func scopeNoun(_ kind: String) -> String { kind == "jira" ? "project" : "team" }

    static var linearURL: URL {
        #if DEBUG
        if let s = ProcessInfo.processInfo.environment["FONDATION_LINEAR_API"] ?? UserDefaults.standard.string(forKey: "FONDATION_LINEAR_API"), let u = URL(string: s) { return u }
        #endif
        return URL(string: "https://api.linear.app/graphql")!
    }

    /// Équipes Linear de la clé enregistrée (T3 LinearIssueTracker, scopeNoun « team »).
    static func scopes(kind: String, key: String) async -> [MSTrackerScope]? {
        guard kind == "linear" else { return nil }
        var req = URLRequest(url: linearURL, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": "query { teams { nodes { id key name } } }"])
        guard let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let nodes = ((obj["data"] as? [String: Any])?["teams"] as? [String: Any])?["nodes"] as? [[String: Any]] else { return nil }
        return nodes.compactMap { n in
            guard let k = n["key"] as? String, let name = n["name"] as? String else { return nil }
            return MSTrackerScope(key: k, name: name)
        }
    }
}

/// Section « Projects » (IssueTrackerProjectRows) : un menu par projet, « Not bound » ou une ou plusieurs équipes.
struct MSIssueTrackerProjectsSection: View {
    @Bindable var store: FondationStoreViewModel
    let kind: String
    let label: String
    let refreshKey: Int
    @State private var scopes: [MSTrackerScope]?
    @State private var bindings: [String: [String]] = [:]
    @State private var saving = false

    private var kvKey: String { "issueTracker.\(kind).bindings" }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if let scopes, !scopes.isEmpty {
                let noun = MSTrackerAPI.scopeNoun(kind)
                MSSection("Projects", footer: "Agents file new issues in the first one.",
                          info: "Pick one or more \(label) \(noun)s for each project. Their issues list beside the repository's own, and agents file new issues in the first one unless asked for another.") {
                    ForEach(Array((store.shell?.projects ?? []).enumerated()), id: \.element.id) { i, p in
                        let value = bindings[p.id] ?? []
                        Menu {
                            Section("\(label) \(noun) for \(p.name)") {
                                Toggle("Not bound", isOn: Binding(get: { value.isEmpty }, set: { if $0 { set(p.id, []) } }))
                                ForEach(scopes) { s in
                                    Toggle("\(s.name) (\(s.key))", isOn: Binding(get: { value.contains(s.key) },
                                                                                set: { on in set(p.id, on ? value + [s.key] : value.filter { $0 != s.key }) }))
                                }
                            }
                        } label: {
                            MSRowLayout(icon: "folder", label: p.name,
                                        detail: value.isEmpty ? "Not bound" : value.map { k in scopes.first { $0.key == k }?.name ?? k }.joined(separator: ", "),
                                        disabled: saving)
                                .overlay(alignment: .top) { if i > 0 { MSSeparator() } }
                        }
                        .disabled(saving)
                    }
                }
            }
        }
        .task(id: refreshKey) { await load() }
    }

    private func load() async {
        guard let key = MSKeychain.read(MSTrackerCredential.account(kind, 0)) else { scopes = nil; return }
        scopes = await MSTrackerAPI.scopes(kind: kind, key: key)
        if let d = await store.fetchKV(kvKey), let b = try? JSONDecoder().decode([String: [String]].self, from: d) { bindings = b }
    }

    private func set(_ project: String, _ value: [String]) {
        let before = bindings
        bindings[project] = value
        saving = true
        Task {
            let ok = await store.putKV(kvKey, json: (try? JSONEncoder().encode(bindings)) ?? Data())
            if !ok { bindings = before }
            saving = false
        }
    }
}
