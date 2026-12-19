import Foundation

/// Configuration persistée d'une instance de provider (`/api/providers`, `/api/providers/configs`).
public struct ProviderInstanceConfig: Codable, Identifiable, Sendable, Equatable {
    public var id: String { instanceId }
    public var instanceId: String
    public var label: String
    public var driverKind: String
    public var binaryPath: String?
    public var args: [String]
    public var defaultModel: String?
    public var enabled: Bool
    /// T3 `accentColor` (`#rrggbb`), badge label (initials when nil) and typography of the account.
    public var accentColor: String? = nil
    public var badgeLabel: String? = nil
    public var fontDesign: String? = nil
    public var fontWeight: String? = nil

    enum CodingKeys: String, CodingKey {
        case instanceId = "instance_id"
        case label
        case driverKind = "driver_kind"
        case binaryPath = "binary_path"
        case args
        case defaultModel = "default_model"
        case enabled
        case accentColor = "accent_color"
        case badgeLabel = "badge_label"
        case fontDesign = "font_design"
        case fontWeight = "font_weight"
    }

    /// Couleur, badge et typographie de l'instance.
    public var appearance: ProviderAppearance {
        get { ProviderAppearance(accentColor: accentColor, badgeLabel: badgeLabel, fontDesign: fontDesign, fontWeight: fontWeight) }
        set { accentColor = newValue.accentColor; badgeLabel = newValue.badgeLabel; fontDesign = newValue.fontDesign; fontWeight = newValue.fontWeight }
    }

    /// Dossier `CLAUDE_CONFIG_DIR` (T3 `homePath`), nil pour le dossier par défaut `~/.claude`.
    public var claudeConfigDir: String? {
        get { args.first { $0.hasPrefix("CLAUDE_CONFIG_DIR=") }.map { String($0.dropFirst("CLAUDE_CONFIG_DIR=".count)) }.flatMap { $0.isEmpty ? nil : $0 } }
        set {
            args.removeAll { $0.hasPrefix("CLAUDE_CONFIG_DIR=") }
            let d = newValue?.trimmingCharacters(in: .whitespaces) ?? ""
            if !d.isEmpty && d != "~/.claude" { args.insert("CLAUDE_CONFIG_DIR=\(d)", at: 0) }
        }
    }

    public init(instanceId: String, label: String, driverKind: String, binaryPath: String?, args: [String], defaultModel: String?, enabled: Bool) {
        self.instanceId = instanceId
        self.label = label
        self.driverKind = driverKind
        self.binaryPath = binaryPath
        self.args = args
        self.defaultModel = defaultModel
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        instanceId = try c.decode(String.self, forKey: .instanceId)
        label = try c.decode(String.self, forKey: .label)
        driverKind = try c.decode(String.self, forKey: .driverKind)
        binaryPath = try c.decodeIfPresent(String.self, forKey: .binaryPath)
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        accentColor = try c.decodeIfPresent(String.self, forKey: .accentColor)
        badgeLabel = try c.decodeIfPresent(String.self, forKey: .badgeLabel)
        fontDesign = try c.decodeIfPresent(String.self, forKey: .fontDesign)
        fontWeight = try c.decodeIfPresent(String.self, forKey: .fontWeight)
    }
}

/// Appels REST utilisés par la fenêtre Settings (providers, MCP, schedules, peers, kv).
@MainActor
public extension FondationStoreViewModel {
    private var settingsSession: URLSession { DaemonClient.shared.session }

    private func settingsRequest(_ path: String, method: String, body: Data? = nil) async -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 15
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        guard let (data, resp) = try? await daemonData(for: req, via: settingsSession),
              let http = resp as? HTTPURLResponse else { return (0, Data()) }
        return (http.statusCode, data)
    }

    // ── Stockage clé/valeur JSON côté serveur (`/api/kv/{key}`) ──

    /// Code HTTP et corps : distingue une clé absente (404) d'un échec de lecture.
    func fetchKVStatus(_ key: String) async -> (Int, Data) {
        await settingsRequest("api/kv/\(key)", method: "GET")
    }

    func fetchKV(_ key: String) async -> Data? {
        let (code, data) = await settingsRequest("api/kv/\(key)", method: "GET")
        return (200..<300).contains(code) ? data : nil
    }

    @discardableResult
    func putKV(_ key: String, json: Data) async -> Bool {
        let (code, _) = await settingsRequest("api/kv/\(key)", method: "PUT", body: json)
        return (200..<300).contains(code)
    }

    /// Code HTTP de l'écriture (403 : cette connexion ne peut pas changer ce réglage).
    func putKVStatus(_ key: String, json: Data) async -> Int {
        await settingsRequest("api/kv/\(key)", method: "PUT", body: json).0
    }

    func deleteKV(_ key: String) async {
        _ = await settingsRequest("api/kv/\(key)", method: "DELETE")
    }

    // ── Providers ──

    /// Ordre de la liste des fournisseurs (KV `provider-order`, partagé avec les autres appareils) :
    /// appliqué tout de suite ici, le démon renvoie ensuite chaque liste dans cet ordre.
    @discardableResult
    public func saveProviderOrder(_ ids: [String]) async -> Bool {
        let rank = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        providers = providers.enumerated()
            .sorted { (rank[$0.element.instanceId] ?? Int.max, $0.offset) < (rank[$1.element.instanceId] ?? Int.max, $1.offset) }
            .map(\.element)
        guard let data = try? JSONEncoder().encode(ids) else { return false }
        return await putKV("provider-order", json: data)
    }

    func fetchProviderConfigs() async -> [ProviderInstanceConfig] {
        let (_, data) = await settingsRequest("api/providers/configs", method: "GET")
        return (try? JSONDecoder().decode([ProviderInstanceConfig].self, from: data)) ?? []
    }

    func fetchAcpRegistry() async -> [ProviderInstanceConfig] {
        let (_, data) = await settingsRequest("api/providers/acp-registry", method: "GET")
        return (try? JSONDecoder().decode([ProviderInstanceConfig].self, from: data)) ?? []
    }

    func upsertProvider(_ cfg: ProviderInstanceConfig) async {
        _ = await settingsRequest("api/providers", method: "POST", body: try? JSONEncoder().encode(cfg))
        await refreshProviders()
    }

    func deleteProvider(_ instanceId: String) async {
        _ = await settingsRequest("api/providers/\(instanceId)", method: "DELETE")
        await refreshProviders()
    }

    // ── MCP, schedules, peers ──

    func deleteMcpServer(_ name: String) async {
        let escaped = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        _ = await settingsRequest("api/mcp-servers/\(escaped)", method: "DELETE")
        await refreshAdminData()
    }

    func upsertSchedule(_ task: ScheduledTask) async {
        _ = await settingsRequest("api/schedules", method: "POST", body: try? JSONEncoder().encode(task))
        await refreshAdminData()
    }

    func deleteSchedule(_ id: String) async {
        _ = await settingsRequest("api/schedules/\(id)", method: "DELETE")
        await refreshAdminData()
    }

    /// Links the daemon to another machine. With the pairing link's secret (`#secret=`), the
    /// daemon redeems it on that machine for a token of its own (SEC1: calls between machines
    /// carry it). When that machine asks its user to approve, this asks again every 3 s for up
    /// to 5 minutes. Returns why the link has no credential, nil when it has one.
    @discardableResult
    func upsertPeer(environmentId: String, name: String, endpoint: String, hostPubkeyB64: String,
                    pairingSecret: String? = nil) async -> String? {
        var body: [String: Any] = [
            "environment_id": environmentId,
            "name": name,
            "endpoint": endpoint,
            "host_pubkey_b64": hostPubkeyB64,
            "status": "paired",
            "linked_at_ms": Int64(Date().timeIntervalSince1970 * 1000),
        ]
        if let pairingSecret, !pairingSecret.isEmpty { body["pairing_secret"] = pairingSecret }
        let deadline = Date().addingTimeInterval(300)
        var failure: String?
        while true {
            let (code, data) = await settingsRequest("api/peers", method: "POST", body: try? JSONSerialization.data(withJSONObject: body))
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if code == 202, let id = obj?["request_id"] as? String, Date() < deadline, !Task.isCancelled {
                body["request_id"] = id
                try? await Task.sleep(for: .seconds(3))
                continue
            }
            if !(200..<300).contains(code) {
                failure = code == 202 ? "The other machine did not approve this link in time." : "Could not link this machine."
            } else if obj?["credential"] as? String == "refused" {
                failure = (obj?["detail"] as? String) ?? "The other machine refused the pairing link."
            }
            break
        }
        await refreshAdminData()
        return failure
    }

    func deletePeer(_ environmentId: String) async {
        _ = await settingsRequest("api/peers/\(environmentId)", method: "DELETE")
        await refreshAdminData()
    }

    // ── Projets (commande `update_project` / `delete_project`) ──

    /// Code HTTP de la commande (0 : serveur injoignable), pour les toasts « Failed to rename project ».
    @discardableResult
    func updateProject(
        _ projectId: String,
        name: String? = nil,
        defaultBranch: String? = nil,
        setupScript: String? = nil,
        autoPull: Bool? = nil,
        defaultProviderInstanceId: String? = nil
    ) async -> Int {
        let command: [String: Any] = [
            "type": "update_project",
            "project_id": projectId,
            "name": name ?? NSNull(),
            "default_branch": defaultBranch ?? NSNull(),
            "default_provider_instance_id": defaultProviderInstanceId ?? NSNull(),
            "default_runtime_mode": NSNull(),
            "setup_script": setupScript ?? NSNull(),
            "auto_pull": autoPull ?? NSNull(),
        ]
        let code = await dispatchSettingsCommand(command)
        await refreshShell()
        return code
    }

    /// Code HTTP de la commande (403 : cette connexion ne peut pas changer les projets).
    @discardableResult
    public func deleteProject(_ projectId: String) async -> Int {
        let code = await dispatchSettingsCommand(["type": "delete_project", "project_id": projectId])
        await refreshShell()
        return code
    }

    @discardableResult
    private func dispatchSettingsCommand(_ command: [String: Any]) async -> Int {
        let envelope: [String: Any] = ["idempotency_key": "k_\(UUID().uuidString)", "command": command]
        return await settingsRequest("api/dispatch", method: "POST", body: try? JSONSerialization.data(withJSONObject: envelope)).0
    }
}
