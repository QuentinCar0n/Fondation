import FondationKit
import SwiftUI

// Wave 4A, Providers > ACP (T3 AddProviderInstanceDialog) :
// - sondage `initialize` d'un agent du registre ACP : « Limited support » / « Incompatible » ;
// - « Native sessions » : `session/list` de l'agent, « Load more », import en thread Fondation
//   (create_thread puis provider_session_bound) ;
// - suivi d'une mise à jour lancée dans Terminal (« Updating »).

/// Valeur JSON passée d'un fil à l'autre sans copie partagée (lue une seule fois de chaque côté).
struct UncheckedW4<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Client JSON-RPC 2.0 minimal sur stdio (Agent Client Protocol), lancé sur ce Mac.
enum AcpWire {
    struct Failure: Error { let message: String }

    static var initializeParams: [String: Any] {
        [
            "protocolVersion": 1,
            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false],
            "clientInfo": ["name": "Fondation", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"],
        ]
    }

    /// Lance l'agent, envoie `initialize` puis `method` s'il y en a un, et rend les deux résultats.
    static func call(binary: String, args: [String], cwd: String?, method: String?, params: [String: Any],
                     timeout: TimeInterval = 20) async -> Result<(initialize: [String: Any], result: [String: Any]?), Failure> {
        let box = UncheckedW4(params)
        let out = await withCheckedContinuation { (cont: CheckedContinuation<UncheckedW4<Result<(initialize: [String: Any], result: [String: Any]?), Failure>>, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: UncheckedW4(run(binary: binary, args: args, cwd: cwd, method: method, params: box.value, timeout: timeout)))
            }
        }
        return out.value
    }

    private static func run(binary: String, args: [String], cwd: String?, method: String?, params: [String: Any],
                            timeout: TimeInterval) -> Result<(initialize: [String: Any], result: [String: Any]?), Failure> {
        let p = Process()
        // Shell de login pour le PATH de l'utilisateur ; le binaire et ses arguments restent des arguments.
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "exec \"$0\" \"$@\"", binary] + args
        if let cwd, FileManager.default.fileExists(atPath: cwd) { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return .failure(Failure(message: error.localizedDescription)) }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        defer {
            killer.cancel()
            if p.isRunning { p.terminate() }
        }
        var buffer = Data()
        func send(_ obj: [String: Any]) {
            guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
            d.append(0x0A)
            try? input.fileHandleForWriting.write(contentsOf: d)
        }
        /// Lit jusqu'à la réponse `id` ; refuse les requêtes de l'agent (méthode inconnue).
        func waitFor(_ id: Int) -> Result<[String: Any], Failure> {
            while true {
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                    if obj["method"] != nil, let rid = obj["id"] {
                        send(["jsonrpc": "2.0", "id": rid, "error": ["code": -32601, "message": "Method not found"]])
                        continue
                    }
                    guard (obj["id"] as? Int) == id else { continue }
                    if let err = obj["error"] as? [String: Any] {
                        return .failure(Failure(message: err["message"] as? String ?? "The agent returned an error."))
                    }
                    return .success(obj["result"] as? [String: Any] ?? [:])
                }
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { return .failure(Failure(message: "The agent closed the connection.")) }
                buffer.append(chunk)
            }
        }
        send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": initializeParams])
        let initResult: [String: Any]
        switch waitFor(1) {
        case .failure(let f): return .failure(f)
        case .success(let r): initResult = r
        }
        guard let method else { return .success((initResult, nil)) }
        send(["jsonrpc": "2.0", "id": 2, "method": method, "params": params])
        switch waitFor(2) {
        case .failure(let f): return .failure(f)
        case .success(let r): return .success((initResult, r))
        }
    }

    /// Niveau de support d'après la réponse à `initialize` (nil : support complet).
    static func supportLabel(_ initialize: [String: Any]) -> String? {
        if (initialize["protocolVersion"] as? Int) != 1 { return "Incompatible" }
        let caps = initialize["agentCapabilities"] as? [String: Any] ?? [:]
        let list = (caps["sessionCapabilities"] as? [String: Any])?["list"] != nil
        return (caps["loadSession"] as? Bool == true || list) ? nil : "Limited support"
    }

    static func canListSessions(_ initialize: [String: Any]) -> Bool {
        let caps = initialize["agentCapabilities"] as? [String: Any] ?? [:]
        return (caps["sessionCapabilities"] as? [String: Any])?["list"] != nil
    }
}

/// Niveau de support des agents du registre ACP, sondés à la sélection.
@MainActor
@Observable
final class AcpSupportCache {
    static let shared = AcpSupportCache()
    /// instanceId -> « Limited support », « Incompatible », ou "" (support complet).
    private(set) var labels: [String: String] = [:]
    private var probing: Set<String> = []

    func probe(_ c: ProviderInstanceConfig) {
        guard c.driverKind == "acp", labels[c.instanceId] == nil, !probing.contains(c.instanceId), let bin = c.binaryPath else { return }
        probing.insert(c.instanceId)
        Task {
            let found = await SSHDeviceSourceCheck.run("/bin/zsh", ["-lc", "command -v \"$0\"", bin]).0 == 0
            guard found else { probing.remove(c.instanceId); return }
            switch await AcpWire.call(binary: bin, args: c.args, cwd: nil, method: nil, params: [:], timeout: 12) {
            case .success(let r): labels[c.instanceId] = AcpWire.supportLabel(r.initialize) ?? ""
            case .failure: labels[c.instanceId] = "Incompatible"
            }
            probing.remove(c.instanceId)
        }
    }
}

/// Badge affiché à côté d'un agent du registre.
struct AcpSupportBadge: View {
    @Environment(\.colorScheme) private var scheme
    let instanceId: String
    @State private var cache = AcpSupportCache.shared
    var body: some View {
        if let l = cache.labels[instanceId], !l.isEmpty {
            Text(l).font(SFont.ui(11, .medium))
                .foregroundStyle(l == "Incompatible" ? T3.removed : SettingsColors.muted(scheme))
                .padding(.horizontal, 6).frame(height: 18)
                .background(Capsule().fill(SettingsColors.muted(scheme).opacity(0.12)))
        }
    }
}

/// « Native sessions » d'un fournisseur ACP : sessions de l'agent, importées en threads.
struct AcpNativeSessionsSection: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let instanceId: String
    let label: String
    let binary: String
    let args: [String]

    struct Session: Identifiable, Hashable { let id: String; let title: String; let cwd: String; let updated: String }

    @State private var projectId = ""
    @State private var sessions: [Session] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var loaded = false
    @State private var error: String?
    @State private var importing: String?

    private var projects: [Project] { store.shell?.projects ?? [] }
    private var project: Project? { projects.first { $0.id == projectId } ?? projects.first }
    private var isLocal: Bool { ["localhost", "127.0.0.1", "::1"].contains(store.baseURL.host ?? "") }

    var body: some View {
        SSection("Native sessions", subtitle: "Resume agent-owned conversations as Fondation threads.", gap: 24, accessory: {
            HStack(spacing: 6) {
                if projects.count > 1 {
                    SPicker(value: Binding(get: { project?.id ?? "" }, set: { projectId = $0; sessions = []; cursor = nil; loaded = false }),
                            options: projects.map { ($0.id, $0.name) }, width: 160, label: "Project")
                }
                SSmallButton(loading ? "Loading" : (loaded ? "Refresh" : "List providers"), icon: "refresh-cw") {
                    Task { await load(reset: true) }
                }
                .disabled(loading || project == nil || !isLocal || binary.isEmpty)
            }
        }) {
            if projects.isEmpty {
                SRow("Add a project before importing sessions.")
            } else if !isLocal {
                SRow("Open Settings on \(store.shell?.environment.name ?? "the environment") to list its native sessions.")
            } else if let error {
                SRow("Could not list sessions", error)
            } else if loaded && sessions.isEmpty {
                SRow("No native sessions", "\(label) has no saved sessions for \(project?.name ?? "this project").")
            }
            ForEach(sessions) { s in
                SRow(s.title, [s.cwd, s.updated].filter { !$0.isEmpty }.joined(separator: " · ")) {
                    SButton(importing == s.id ? "Importing" : "Import") { Task { await importSession(s) } }
                        .disabled(importing != nil)
                }
            }
            if cursor != nil {
                SSmallButton(loading ? "Loading" : "Load more") { Task { await load(reset: false) } }
                    .disabled(loading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
    }

    private func load(reset: Bool) async {
        guard let project else { return }
        loading = true
        defer { loading = false }
        if reset { cursor = nil }
        var params: [String: Any] = ["cwd": project.rootPath]
        if let cursor { params["cursor"] = cursor }
        switch await AcpWire.call(binary: binary, args: args, cwd: project.rootPath, method: "session/list", params: params) {
        case .failure(let f):
            error = f.message
        case .success(let r):
            error = nil
            if !AcpWire.canListSessions(r.initialize) {
                error = "\(label) does not list its sessions over ACP."
                loaded = true
                return
            }
            let page = (r.result?["sessions"] as? [[String: Any]] ?? []).compactMap { s -> Session? in
                guard let id = s["sessionId"] as? String else { return nil }
                return Session(id: id, title: (s["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id,
                               cwd: s["cwd"] as? String ?? "", updated: s["updatedAt"] as? String ?? "")
            }
            sessions = reset ? page : sessions + page.filter { p in !sessions.contains { $0.id == p.id } }
            cursor = r.result?["nextCursor"] as? String
            loaded = true
        }
    }

    /// Crée le thread sur ce fournisseur puis y rattache la session de l'agent.
    private func importSession(_ s: Session) async {
        guard let project else { return }
        importing = s.id
        defer { importing = nil }
        let tid = await store.createThread(projectId: project.id, title: s.title, provider: instanceId)
        if let failure = store.createThreadFailure {
            _ = ToastCenter.shared.show(.error, "Could not import ACP session", description: failure)
            return
        }
        let (code, data) = await W3HTTP.send(store.baseURL, "api/dispatch", method: "POST", json: [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": ["type": "provider_session_bound", "thread_id": tid, "session_id": s.id],
        ])
        if (200..<300).contains(code) {
            _ = ToastCenter.shared.show(.success, "ACP session imported", description: s.title)
        } else {
            _ = ToastCenter.shared.show(.error, "Could not import ACP session",
                                        description: String(data: data, encoding: .utf8) ?? "An error occurred.")
        }
    }
}

/// Mises à jour de fournisseurs lancées en arrière-plan : un fichier témoin signale la fin.
@MainActor
@Observable
final class ProviderUpdateTracker {
    static let shared = ProviderUpdateTracker()
    private(set) var running: Set<String> = []

    func isUpdating(_ instanceId: String) -> Bool { running.contains(instanceId) }

    /// Suit le témoin écrit en fin de commande (30 min au plus). Il contient le code de sortie.
    func track(_ instanceId: String, marker: URL, log: URL? = nil) {
        running.insert(instanceId)
        Task {
            let deadline = Date().addingTimeInterval(1800)
            while Date() < deadline, !FileManager.default.fileExists(atPath: marker.path) {
                try? await Task.sleep(for: .seconds(1))
            }
            running.remove(instanceId)
            let status = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            try? FileManager.default.removeItem(at: marker)
            guard let status else {
                _ = ToastCenter.shared.show(.error, "Update timed out", description: log.map { "Details: \($0.path)" } ?? "The update did not finish in 30 minutes.")
                return
            }
            if status.isEmpty || status == "0" {
                if let log { try? FileManager.default.removeItem(at: log) }
                _ = ToastCenter.shared.show(.success, "Update finished", description: "Refresh the provider list to see the new version.")
                NotificationCenter.default.post(name: Self.finished, object: instanceId)
            } else {
                let tail = log.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
                    .split(separator: "\n").suffix(3).joined(separator: "\n") ?? ""
                _ = ToastCenter.shared.show(.error, "Update failed (exit \(status))",
                                            description: tail.isEmpty ? (log?.path ?? "") : tail)
            }
        }
    }

    static let finished = Notification.Name("fondation.providers.updateFinished")
}
