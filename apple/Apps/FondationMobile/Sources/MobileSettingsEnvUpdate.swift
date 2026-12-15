import SwiftUI
import FondationKit

// Mise à jour d'un environnement (T3 iOS OutdatedServerUpdateSection.tsx, SettingsEnvironmentDetailRouteScreen.tsx :
// « Check for updates », « Update to <v> », « Update <env>? », Downloading / Installing update…,
// Restarting and reconnecting…, Updated to <v>.) et mise à jour d'un fournisseur (Update queued / running /
// succeeded / failed / unchanged).
// Source : canal de mise à jour de fondationd (fondation-remote self_update.rs) :
//   GET  /api/server/update          état, version, release vérifiée, états des fournisseurs
//   POST /api/server/update/check    lit le manifeste de version et compare
//   POST /api/server/update          télécharge, vérifie SHA-256 et signature, remplace le binaire, redémarre
//   POST /api/providers/{id}/update  commande de mise à jour du fournisseur

struct MSReleaseCheck: Decodable, Equatable {
    let fromVersion: String
    let targetVersion: String?
    let required: Bool
}

struct MSServerUpdateState: Decodable, Equatable {
    let status: String
    let stage: String?
    let fromVersion: String?
    let targetVersion: String?
    let message: String?
}

struct MSProviderUpdateState: Decodable, Equatable {
    let status: String
    let message: String?
}

struct MSUpdateStatus: Decodable, Equatable {
    let serverVersion: String
    let channelConfigured: Bool
    let serverSelfUpdate: String?
    let state: MSServerUpdateState
    let release: MSReleaseCheck?
    let providers: [String: MSProviderUpdateState]
    let updatableProviders: [String]?
}

@Observable
@MainActor
final class MSEnvUpdate {
    static let shared = MSEnvUpdate()
    var status: MSUpdateStatus?
    var release: MSReleaseCheck?
    var checking = false
    /// downloading, installing, resuming (pendant une mise à jour lancée depuis l'app).
    var stage: String?
    var notice: String?
    var error: String?
    var providerStates: [String: MSProviderUpdateState] = [:]

    /// Version sous le minimum du manifeste, vue par une vérification silencieuse à l'ouverture
    /// (T3 : un serveur trop ancien est détecté à la connexion, avant tout « Check for updates »).
    var belowMinimum = false
    var outdated: Bool { belowMinimum || release?.required == true }
    var targetVersion: String? { release?.targetVersion }
    var canSelfUpdate: Bool { status?.serverSelfUpdate != nil }
    var running: Bool { stage != nil }

    private func url(_ base: URL, _ path: String) -> URL { base.appendingPathComponent(path) }

    func refresh(_ store: FondationStoreViewModel) async {
        guard let (d, r) = try? await URLSession.shared.data(from: url(store.baseURL, "api/server/update")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let s = try? JSONDecoder().decode(MSUpdateStatus.self, from: d) else { return }
        status = s
        providerStates = s.providers
        if release == nil, let r = s.release, r.fromVersion == s.serverVersion { release = r }
        if stage == nil, s.state.status == "running" { stage = s.state.stage }
        if s.state.status == "failed", let m = s.state.message { error = Self.failureText(s.state, m) }
        if s.channelConfigured, release == nil, !running {
            var req = URLRequest(url: url(store.baseURL, "api/server/update/check"), timeoutInterval: 20)
            req.httpMethod = "POST"
            if let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
               let c = try? JSONDecoder().decode(MSReleaseCheck.self, from: d) {
                belowMinimum = c.required
            }
        }
    }

    func check(_ store: FondationStoreViewModel) async {
        guard !checking, !running else { return }
        checking = true; error = nil; notice = nil
        defer { checking = false }
        var req = URLRequest(url: url(store.baseURL, "api/server/update/check"), timeoutInterval: 25)
        req.httpMethod = "POST"
        do {
            let (d, r) = try await URLSession.shared.data(for: req)
            if (r as? HTTPURLResponse)?.statusCode == 200, let c = try? JSONDecoder().decode(MSReleaseCheck.self, from: d) {
                release = c
            } else if (r as? HTTPURLResponse)?.statusCode == 403 {
                // T3 updatesDenial : jeton de connexion sans la portée environment:maintain.
                error = "This connection does not have permission to manage the environment."
            } else {
                error = Self.apiError(d) ?? "Could not check for updates."
            }
        } catch {
            self.error = (error as? URLError)?.code == .timedOut ? "Checking for updates timed out. Try again." : "Could not check for updates."
        }
    }

    /// Lance l'installation puis suit le démon jusqu'à son retour dans la nouvelle version.
    func update(_ store: FondationStoreViewModel, target: String) async {
        guard !running else { return }
        error = nil; notice = nil; stage = "downloading"
        var req = URLRequest(url: url(store.baseURL, "api/server/update"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["targetVersion": target])
        guard let (d, r) = try? await URLSession.shared.data(for: req) else {
            stage = nil; error = "The action could not be completed. Try again."; return
        }
        guard (r as? HTTPURLResponse)?.statusCode == 202 else {
            stage = nil; error = Self.apiError(d) ?? "The action could not be completed. Try again."; return
        }
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(700))
            var poll = URLRequest(url: url(store.baseURL, "api/server/update"), timeoutInterval: 3)
            poll.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (pd, pr) = try? await URLSession.shared.data(for: poll),
                  (pr as? HTTPURLResponse)?.statusCode == 200,
                  let s = try? JSONDecoder().decode(MSUpdateStatus.self, from: pd) else {
                // Le démon redémarre : plus de réponse pendant quelques instants.
                if stage == "installing" || stage == "resuming" { stage = "resuming" }
                continue
            }
            status = s
            if s.serverVersion == target {
                stage = nil
                release = MSReleaseCheck(fromVersion: target, targetVersion: nil, required: false)
                belowMinimum = false
                notice = "Updated to \(target)."
                await store.refreshShell()
                return
            }
            if s.state.status == "failed" {
                stage = nil
                error = Self.failureText(s.state, s.state.message ?? "")
                return
            }
            if let st = s.state.stage { stage = st }
        }
        stage = nil
        error = "The update did not finish. Check the environment and try again."
    }

    func updateProvider(_ store: FondationStoreViewModel, _ id: String) async {
        var req = URLRequest(url: url(store.baseURL, "api/providers/\(id)/update"))
        req.httpMethod = "POST"
        guard let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 202 else {
            error = "The action could not be completed. Try again."
            return
        }
        _ = d
        providerStates[id] = MSProviderUpdateState(status: "queued", message: nil)
        for _ in 0..<600 {
            try? await Task.sleep(for: .milliseconds(500))
            await refresh(store)
            if let s = providerStates[id], !["queued", "running"].contains(s.status) {
                await store.refreshProviders()
                return
            }
        }
    }

    static func label(_ state: MSProviderUpdateState) -> String {
        state.message ?? (["queued": "Update queued", "running": "Update running", "succeeded": "Update succeeded", "failed": "Update failed", "unchanged": "Update unchanged"][state.status] ?? state.status)
    }

    /// T3 serverUpdateFailureText : message d'échec du serveur, tel quel.
    static func failureText(_ s: MSServerUpdateState, _ message: String) -> String {
        message.isEmpty ? "The action could not be completed. Try again." : message
    }

    static func apiError(_ d: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["error"] as? String
    }
}

/// Texte d'étape pendant l'installation.
func msUpdateStageText(_ stage: String?) -> String {
    switch stage {
    case "resuming": return "Restarting and reconnecting…"
    case "installing": return "Installing update…"
    default: return "Downloading update…"
    }
}

/// Section « Fondation » d'un environnement dont la version est sous le minimum (OutdatedServerUpdateSection).
struct MSEnvUpdateSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var updater = MSEnvUpdate.shared
    @State private var confirm = false

    var body: some View {
        let host = store.shell?.environment.name ?? msHostLabel(store)
        let release = updater.release
        MSSection("Fondation") {
            VStack(alignment: .leading, spacing: 4) {
                Text(release.map { "Version \($0.fromVersion)" } ?? "Update required").font(.system(size: 16)).foregroundStyle(T3M.fg)
                Text(statusText).font(MSType.footnote).foregroundStyle(T3M.muted)
                if let e = updater.error {
                    Text(e).font(MSType.footnote).foregroundStyle(T3M.danger).textSelection(.enabled).accessibilityAddTraits(.isStaticText)
                }
            }
            .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, MSMetrics.hig.vPad).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            MSActionRow(icon: "arrow.clockwise", label: updater.checking ? "Checking…" : "Check for updates", separated: true, disabled: updater.checking || updater.running, chevron: false) {
                Task { await updater.check(store) }
            }
            if let t = release?.targetVersion {
                MSActionRow(icon: "arrow.up.circle", label: updater.error != nil ? "Retry update" : "Update to \(t)", separated: true, disabled: updater.running, chevron: false) { confirm = true }
            }
        }
        .alert("Update \(host)?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Update") { if let t = release?.targetVersion { Task { await updater.update(store, target: t) } } }
        } message: { Text("Install Fondation \(release?.targetVersion ?? ""). Fondation restarts on that machine and reconnects. Running threads may be interrupted.") }
    }

    private var statusText: String {
        if updater.running { return msUpdateStageText(updater.stage) }
        if let r = updater.release {
            return r.targetVersion.map { "Version \($0) is available." } ?? "No newer version is available yet."
        }
        return "This app needs a newer version of Fondation on this machine."
    }
}

/// Section « Fondation » d'un environnement à jour ou non (SettingsEnvironmentDetailRouteScreen, section T3 Code).
struct MSEnvVersionSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var updater = MSEnvUpdate.shared
    @State private var confirm = false

    var body: some View {
        let host = store.shell?.environment.name ?? msHostLabel(store)
        let version = updater.status?.serverVersion ?? store.shell?.environment.daemonVersion ?? "unknown"
        let checked = updater.release?.fromVersion == version ? updater.release : nil
        MSSection("Fondation") {
            VStack(alignment: .leading, spacing: 4) {
                Text("Version \(version)").font(.system(size: 16)).foregroundStyle(T3M.fg)
                MSManagedByLine(store: store)
                if updater.running {
                    Text(updater.stage == "resuming" ? "Restarting and reconnecting…" : "Downloading update…").font(MSType.footnote).foregroundStyle(T3M.muted)
                } else if let e = updater.error {
                    Text(e).font(MSType.footnote).foregroundStyle(T3M.danger).textSelection(.enabled)
                }
                if let c = checked {
                    Text(c.targetVersion.map { "Version \($0) is available." } ?? "You are up to date.").font(MSType.footnote).foregroundStyle(T3M.muted)
                    if c.targetVersion != nil, !updater.canSelfUpdate {
                        Text("Update and restart Fondation on this machine.").font(MSType.footnote).foregroundStyle(T3M.muted)
                    }
                }
            }
            .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, MSMetrics.hig.vPad).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            MSManagedSupportRow(store: store)
            MSActionRow(icon: "arrow.clockwise", label: updater.checking ? "Checking…" : "Check for updates", separated: true, disabled: updater.checking || updater.running || !store.isConnected, chevron: false) {
                Task { await updater.check(store) }
            }
            if let t = checked?.targetVersion, updater.canSelfUpdate {
                MSActionRow(icon: "arrow.up.circle", label: "Update to \(t)", separated: true, disabled: updater.running || !store.isConnected, chevron: false) { confirm = true }
            }
        }
        .alert("Update \(host)?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Update") { if let t = checked?.targetVersion { Task { await updater.update(store, target: t) } } }
        } message: {
            // T3 desktop-managed : fondationd lancé par l'app Mac (serverSelfUpdate "app").
            Text(updater.status?.serverSelfUpdate == "app"
                 ? "Install Fondation \(checked?.targetVersion ?? ""). The desktop app will close and relaunch. Running threads may be interrupted."
                 : "Install Fondation \(checked?.targetVersion ?? ""). The server will restart and reconnect. Running threads may be interrupted.")
        }
    }
}
