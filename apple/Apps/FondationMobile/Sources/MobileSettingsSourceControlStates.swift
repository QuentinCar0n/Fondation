import SwiftUI
import FondationKit

// États des fiches source control et issue tracker (T3 iOS SettingsSourceControlDetailRouteScreens.tsx) :
// - « Connect this environment to change its settings. » quand l'environnement n'est pas connecté (Unavailable).
// - Section « Sign in » (footer « A far higher API rate limit than a personal token or CLI login. ») quand le
//   démon annonce une app GitHub (GET /api/source-control/app-sign-in, variables FONDATION_GITHUB_APP_NAME et
//   FONDATION_GITHUB_APP_CLIENT_ID). Connexion par le device flow GitHub (client public, aucun secret) ; le jeton
//   obtenu va dans le trousseau de l'appareil.
// - Section « Projects » d'un traqueur (footer « Pick one or more <tracker> <scope>s for each project… ») quand la
//   clé enregistrée liste des équipes (Linear) ou projets (Jira). Liaisons gardées dans le KV du démon
//   (`issueTracker.<kind>.bindings`). En Debug, FONDATION_LINEAR_API remplace l'URL de l'API Linear (preuves sur
//   un serveur local, jamais de vraie clé).

let msUnavailableText = "Connect this environment to change its settings."

struct MSAppSignIn: Decodable, Equatable {
    let appName: String
    let clientId: String
}

/// Section « Sign in » d'un fournisseur de source control.
struct MSSourceControlSignInSection: View {
    @Bindable var store: FondationStoreViewModel
    let kind: String
    @State private var app: MSAppSignIn?
    @State private var userCode: String?
    @State private var verifyURL: URL?
    @State private var failure: String?
    @State private var signedIn = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if let app, kind == "github" {
                MSSection("Sign in", footer: "A far higher API rate limit than a personal token or CLI login.") {
                    MSActionRow(icon: signedIn ? "checkmark.circle" : "person.badge.key", label: signedIn ? "Signed in with \(app.appName)" : "Sign in with \(app.appName)",
                                description: userCode.map { "Enter \($0) on GitHub to finish." } ?? failure, chevron: false) {
                        if !signedIn { Task { await start(app) } }
                    }
                    if signedIn {
                        MSActionRow(icon: "rectangle.portrait.and.arrow.right", label: "Sign out", separated: true, chevron: false) {
                            MSKeychain.save("sourceControl.github.app", ""); signedIn = false
                        }
                    }
                }
            }
        }
        .task {
            signedIn = MSKeychain.has("sourceControl.github.app")
            guard let (d, r) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/source-control/app-sign-in")),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONDecoder().decode([String: MSAppSignIn].self, from: d) else { return }
            app = obj[kind]
        }
    }

    /// Device flow GitHub : code utilisateur, page de vérification, puis attente du jeton.
    private func start(_ app: MSAppSignIn) async {
        failure = nil
        guard let code = await post("https://github.com/login/device/code", ["client_id": app.clientId]),
              let device = code["device_code"] as? String, let user = code["user_code"] as? String,
              let uri = (code["verification_uri"] as? String).flatMap(URL.init(string:)) else {
            failure = "The request failed."; return
        }
        userCode = user; verifyURL = uri
        openURL(uri)
        var interval = (code["interval"] as? Int) ?? 5
        for _ in 0..<120 {
            try? await Task.sleep(for: .seconds(interval))
            guard let r = await post("https://github.com/login/oauth/access_token",
                                     ["client_id": app.clientId, "device_code": device, "grant_type": "urn:ietf:params:oauth:grant-type:device_code"]) else { continue }
            if let token = r["access_token"] as? String {
                MSKeychain.save("sourceControl.github.app", token)
                signedIn = true; userCode = nil; return
            }
            switch r["error"] as? String {
            case "slow_down": interval += 5
            case "authorization_pending": continue
            default: userCode = nil; failure = "The request failed."; return
            }
        }
        userCode = nil
    }

    private func post(_ url: String, _ form: [String: String]) async -> [String: Any]? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")" }.joined(separator: "&").data(using: .utf8)
        guard let (d, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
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
                MSSection("Projects", footer: "Pick one or more \(label) \(noun)s for each project. Their issues list beside the repository's own, and agents file new issues in the first one unless asked for another.") {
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
