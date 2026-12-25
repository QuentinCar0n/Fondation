import Foundation
import Observation
import SwiftUI

// Connecteurs d'appareil : sources de données personnelles (Calendrier, Rappels, Contacts,
// Position, Santé, Finances, Mail) que l'utilisateur partage avec les agents, plus le coffre de
// secrets Fondation. Le daemon les expose aux agents par le serveur MCP `fondation-device`
// (crates/fondation-remote/src/device_connectors.rs) ; l'app qui possède les données répond.
//
// Canal : l'app enregistre ses connecteurs (`PUT /api/device-connectors/devices/{id}`), puis
// interroge en long-poll `GET …/poll` et répond par `POST /api/device-connectors/requests/{id}/respond`.
// Sur iPhone, ces appels passent par le tunnel Fondation Connect comme tous les autres. Rien ne
// tourne en arrière-plan : l'app fermée ou en arrière-plan, le daemon répond « iPhone not reachable ».

public enum DeviceConnectorKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case email, calendar, contacts, reminders, passwords, health, finances, location
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .email: "Apple Mail"
        case .calendar: "Calendar"
        case .contacts: "Contacts"
        case .reminders: "Reminders"
        case .passwords: "Passwords"
        case .health: "Health"
        case .finances: "Finances"
        case .location: "Location"
        }
    }

    public var symbol: String {
        switch self {
        case .email: "envelope.fill"
        case .calendar: "calendar"
        case .contacts: "person.crop.circle.fill"
        case .reminders: "checklist"
        case .passwords: "key.fill"
        case .health: "heart.fill"
        case .finances: "creditcard.fill"
        case .location: "location.fill"
        }
    }

    /// Couleur principale de l'icône.
    public var tint: Color {
        switch self {
        case .email: FStyle.hex(0x1F8BFF)
        case .calendar: FStyle.hex(0xFF3B30)
        case .contacts: FStyle.hex(0x8E8E93)
        case .reminders: FStyle.hex(0xFF9500)
        case .passwords: FStyle.hex(0x5E5CE6)
        case .health: FStyle.hex(0xFF2D55)
        case .finances: FStyle.hex(0x30B05A)
        case .location: FStyle.hex(0x0A84FF)
        }
    }

    /// Phrase courte de la page de détail.
    public var explanation: String {
        switch self {
        case .email:
            "Let agents search and read your Apple Mail on this Mac, and send email after you allow each message in the chat. Fondation Computer Helper reads Mail with Full Disk Access; nothing leaves this Mac but what you send."
        case .calendar:
            "Let agents see your events to plan work, find free time or prepare a meeting. Only the calendars you choose are shared."
        case .contacts:
            "Let agents look up a person by name, email or phone. Each search asks you first, unless you allow it for a chat."
        case .reminders:
            "Let agents read your reminders and lists to plan tasks."
        case .passwords:
            "Let agents use credentials from the Fondation vault, OnePass and 1Password. Each source has its own switch, and every secret value asks you first, unless you always allow it. Your iCloud Keychain passwords are never shared."
        case .health:
            "Let agents read a daily summary of the health types you choose. Each read asks you first, unless you allow it for a chat."
        case .finances:
            "Let agents read account balances and transactions from Apple Wallet with FinanceKit."
        case .location:
            "Let agents know where you are when they ask, approximately or precisely. Only while Fondation is open."
        }
    }

    /// Ce que les agents peuvent lire.
    public var agentReads: [String] {
        switch self {
        case .email: AppleMailConnector.agentReads
        case .calendar: ["Event title, start and end, all-day flag", "Event location and calendar name", "Not notes, attendees or attachments"]
        case .contacts: ["Name and organization", "Email addresses and phone numbers, if you allow them", "Not addresses, birthdays, notes or photos"]
        case .reminders: ["Reminder title, due date, priority and list", "Completed reminders only when asked", "Not notes or attachments"]
        case .passwords: ["Secret and item names, never values in a list", "A value only after you approve its use", "Given as a private file or a one-use reference", "Never shown in the chat"]
        case .health: ["Daily steps, sleep hours, heart rate and workouts for the types you choose", "Not clinical records or other types"]
        case .finances: ["Nothing until FinanceKit is available"]
        case .location: ["Latitude and longitude, rounded to about 1 km when Approximate", "Not your location history"]
        }
    }

    /// Outils MCP `fondation-device` de ce connecteur.
    public var tools: [String] {
        switch self {
        case .calendar: ["calendar_events"]
        case .reminders: ["reminders_list"]
        case .contacts: ["contacts_search"]
        case .location: ["location_current"]
        case .health: ["health_summary"]
        case .passwords: ["secret_list", "secret_get", "onepassword_list", "onepassword_get"]
        case .email: AppleMailConnector.tools
        case .finances: []
        }
    }
}

/// Réglages d'un connecteur, gardés sur l'appareil qui possède les données.
public struct ConnectorSettings: Codable, Equatable, Sendable {
    public var enabled = false
    /// Calendriers partagés ; nil = tous.
    public var calendarIDs: [String]?
    /// Listes de rappels partagées ; nil = toutes.
    public var reminderListIDs: [String]?
    /// Position précise (demande une approbation à chaque lecture).
    public var precise = false
    public var contactEmails = true
    public var contactPhones = true
    public var healthTypes: [String] = HealthType.allCases.map(\.rawValue)
    /// HealthKit ne dit pas si la lecture est permise : vrai après la première demande.
    public var healthRequested = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        calendarIDs = try c.decodeIfPresent([String].self, forKey: .calendarIDs)
        reminderListIDs = try c.decodeIfPresent([String].self, forKey: .reminderListIDs)
        precise = try c.decodeIfPresent(Bool.self, forKey: .precise) ?? false
        contactEmails = try c.decodeIfPresent(Bool.self, forKey: .contactEmails) ?? true
        contactPhones = try c.decodeIfPresent(Bool.self, forKey: .contactPhones) ?? true
        healthTypes = try c.decodeIfPresent([String].self, forKey: .healthTypes) ?? HealthType.allCases.map(\.rawValue)
        healthRequested = try c.decodeIfPresent(Bool.self, forKey: .healthRequested) ?? false
    }
}

public enum HealthType: String, CaseIterable, Identifiable, Sendable {
    case steps, sleep, heartRate = "heart_rate", workouts
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .steps: "Steps"
        case .sleep: "Sleep"
        case .heartRate: "Heart rate"
        case .workouts: "Workouts"
        }
    }
}

/// Valeur affichée à droite d'une ligne.
public enum ConnectorDisplayStatus: Equatable, Sendable {
    case connect
    case setUp
    case connected
    case items(Int)
    case notAllowed
    case unavailable(String)
    case comingSoon(String)
    case off

    public var label: String {
        switch self {
        case .connect: "Connect"
        case .setUp: "Set up"
        case .connected: "Connected"
        case .items(let n): n == 1 ? "1 item" : "\(n) items"
        case .notAllowed: "Not allowed"
        case .unavailable: "Unavailable"
        case .comingSoon: "Coming soon"
        case .off: "Off"
        }
    }

    /// Bleu (action) ou atténué (état).
    public var isAction: Bool {
        switch self {
        case .connect, .setUp: true
        default: false
        }
    }

    /// Statut envoyé au daemon (seul `connected` rend les outils visibles aux agents).
    var wire: String {
        switch self {
        case .connected, .items: "connected"
        case .notAllowed: "denied"
        case .unavailable: "unavailable"
        case .comingSoon: "coming_soon"
        case .connect, .setUp: "needs_permission"
        case .off: "off"
        }
    }
}

/// Requête du daemon pour cet appareil.
public struct DeviceConnectorRequest: Decodable, Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: String
    public let tool: String
    public let args: [String: JSONScalar]
    public let approval: Bool
    public let choices: [String]
    public let threadId: String?
    public let threadTitle: String?
    public let summary: String

    enum CodingKeys: String, CodingKey {
        case id, kind, tool, args, approval, choices, summary
        case threadId = "thread_id"
        case threadTitle = "thread_title"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        tool = try c.decode(String.self, forKey: .tool)
        args = (try? c.decode([String: JSONScalar].self, forKey: .args)) ?? [:]
        approval = try c.decodeIfPresent(Bool.self, forKey: .approval) ?? false
        choices = try c.decodeIfPresent([String].self, forKey: .choices) ?? []
        threadId = try c.decodeIfPresent(String.self, forKey: .threadId)
        threadTitle = try c.decodeIfPresent(String.self, forKey: .threadTitle)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
    }

    public init(id: String, kind: String, tool: String, args: [String: JSONScalar] = [:], approval: Bool, choices: [String], threadId: String?, threadTitle: String?, summary: String) {
        self.id = id; self.kind = kind; self.tool = tool; self.args = args; self.approval = approval
        self.choices = choices; self.threadId = threadId; self.threadTitle = threadTitle; self.summary = summary
    }

    public var connectorKind: DeviceConnectorKind? { DeviceConnectorKind(rawValue: kind) }

    /// Détail montré dans l'invite (requête de recherche, nom du secret).
    public var promptDetail: String? {
        switch tool {
        case "contacts_search": args["query"]?.string.map { "Search: \"\($0)\"" }
        case "secret_get": args["name"]?.string.map { "Secret: \($0)" }
        case "onepassword_get": args["item"]?.string.map { "1Password item: \($0) · Field: \(args["field"]?.string ?? "password")" }
        case "location_current": "Precise location"
        case "health_summary": args["days"]?.int.map { "Last \($0) days" }
        default: nil
        }
    }
}

/// Valeur simple d'un argument (texte, nombre, booléen, nul).
public enum JSONScalar: Decodable, Sendable, Equatable {
    case string(String), number(Double), bool(Bool), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else { self = .null }
    }

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var int: Int? { if case .number(let d) = self { return Int(d) }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
}

public enum ApprovalDecision: String, Sendable {
    case allowOnce = "allow_once"
    case alwaysThread = "always_thread"
    case deny
}

public struct ConnectorAccessLogEntry: Decodable, Identifiable, Sendable, Equatable {
    public let id: String
    public let atMs: Int64
    public let kind: String
    public let tool: String
    public let deviceName: String?
    public let threadId: String?
    public let threadTitle: String?
    public let outcome: String
    public let summary: String

    enum CodingKeys: String, CodingKey {
        case id, kind, tool, outcome, summary
        case atMs = "at_ms"
        case deviceName = "device_name"
        case threadId = "thread_id"
        case threadTitle = "thread_title"
    }

    /// « Read 3 events, 2m ago, thread X ».
    public func line(now: Date = Date()) -> String {
        let ago = Self.relative(from: Date(timeIntervalSince1970: Double(atMs) / 1000), to: now)
        var parts = [summary, ago]
        if let t = threadTitle, !t.isEmpty { parts.append(t) }
        return parts.joined(separator: " · ")
    }

    /// « 2m ago » pour un horodatage en millisecondes.
    public static func relativeText(ms: Int64, now: Date = Date()) -> String {
        relative(from: Date(timeIntervalSince1970: Double(ms) / 1000), to: now)
    }

    static func relative(from d: Date, to now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(d)))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86400 { return "\(s / 3600)h ago" }
        return "\(s / 86400)d ago"
    }
}

public struct VaultSecretInfo: Decodable, Identifiable, Sendable, Equatable {
    public let name: String
    public let description: String
    public let createdMs: Int64
    public let lastUsedMs: Int64?
    public var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name, description
        case createdMs = "created_ms"
        case lastUsedMs = "last_used_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        createdMs = try c.decodeIfPresent(Int64.self, forKey: .createdMs) ?? 0
        lastUsedMs = try c.decodeIfPresent(Int64.self, forKey: .lastUsedMs)
    }
}

/// Connecteur vu sur un autre appareil (Mac vu depuis l'iPhone et inversement).
public struct RemoteConnectorDevice: Decodable, Identifiable, Sendable, Equatable {
    public struct Connector: Decodable, Sendable, Equatable {
        public let kind: String
        public let enabled: Bool
        public let status: String
        public let scope: String?
    }
    public let deviceId: String
    public let name: String
    public let platform: String
    public let online: Bool
    public let connectors: [Connector]
    public var id: String { deviceId }

    enum CodingKeys: String, CodingKey {
        case name, platform, online, connectors
        case deviceId = "device_id"
    }
}

// MARK: - Sources de mots de passe

/// Une source du connecteur Passwords : le coffre Fondation, OnePass ou 1Password. Le daemon
/// ne renvoie que des états et des nombres, jamais un nom d'item ni une valeur.
public struct PasswordSourceInfo: Decodable, Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let enabled: Bool
    /// connected | approve | locked | not_installed | cli_missing | integration_off | installing |
    /// unchecked | setup | error
    public let status: String
    public let statusLabel: String
    public let items: Int?
    public let vaults: Int?
    public let message: String?
    public let checkedMs: Int64?
    public let cliInstalled: Bool?
    public let brewInstalled: Bool?
    /// How many vaults Fondation can see, in the daemon's words ("1 of 5 vaults exposed"). It alone
    /// knows whether the manager gives a total: the app never counts one.
    public let vaultsLabel: String?
    /// Vaults the manager keeps from Fondation, nil when it does not say how many it has.
    public let vaultsMissing: Int?

    enum CodingKeys: String, CodingKey {
        case id, title, enabled, status, items, vaults, message
        case vaultsLabel = "vaults_label"
        case vaultsMissing = "vaults_missing"
        case statusLabel = "status_label"
        case checkedMs = "checked_ms"
        case cliInstalled = "cli_installed"
        case brewInstalled = "brew_installed"
    }

    public init(id: String, title: String, enabled: Bool, status: String, statusLabel: String, items: Int? = nil, vaults: Int? = nil, message: String? = nil, checkedMs: Int64? = nil, cliInstalled: Bool? = nil, brewInstalled: Bool? = nil, vaultsLabel: String? = nil, vaultsMissing: Int? = nil) {
        self.vaultsLabel = vaultsLabel; self.vaultsMissing = vaultsMissing
        self.id = id; self.title = title; self.enabled = enabled; self.status = status; self.statusLabel = statusLabel
        self.items = items; self.vaults = vaults; self.message = message; self.checkedMs = checkedMs
        self.cliInstalled = cliInstalled; self.brewInstalled = brewInstalled
    }

    public var isConnected: Bool { status == "connected" }
    /// On, but its password manager is locked: nothing can be used until it is unlocked.
    public var isLocked: Bool { enabled && status == "locked" }
    /// The manager has vaults Fondation cannot see.
    public var hidesVaults: Bool { enabled && isConnected && (vaultsMissing ?? 0) > 0 }

    /// Texte de ligne : « 12 items · Connected », ou l'état seul.
    public var line: String {
        if status == "setup" { return "Set up" }
        if !enabled { return status == "connected" || status == "unchecked" ? "Off" : statusLabel }
        if isConnected, let n = items { return "\(n == 1 ? "1 item" : "\(n) items") · \(vaultsLabel ?? statusLabel)" }
        if isConnected, let vaultsLabel { return vaultsLabel }
        return statusLabel
    }

    /// Étapes affichées sur la page de la source.
    public var steps: [String] {
        switch (id, status) {
        case ("onepass", "not_installed"): ["Install OnePass in /Applications.", "Open OnePass and unlock it.", "Come back and turn OnePass on."]
        case ("onepass", "approve"): ["Open OnePass on this Mac.", "Approve \"fondationd\" in the pairing prompt (Touch ID).", "Press Test again."]
        case ("onepass", "locked"): ["Unlock OnePass on this Mac.", "Press Test again."]
        case ("onepassword", "cli_missing"): ["Install the 1Password CLI: brew install --cask 1password-cli (or use the button below).", "Open 1Password > Settings > Developer.", "Turn on \"Integrate with 1Password CLI\".", "Press Test: 1Password asks you to unlock with Touch ID."]
        case ("onepassword", "integration_off"): ["Open 1Password > Settings > Developer.", "Turn on \"Integrate with 1Password CLI\".", "Press Test: 1Password asks you to unlock with Touch ID."]
        case ("onepassword", "locked"): ["Unlock 1Password (Touch ID) when it asks.", "Press Test again."]
        default: []
        }
    }

    /// Outils des agents pour cette source.
    public var agentTools: String {
        switch id {
        case "vault": "secret_list (names only), secret_get (after your approval)"
        case "onepass": "OnePass's own MCP tools (mcp__onepass__…): list_items and search_items (names only), run_with_secrets, fill_template, reveal_secret (each use approved in OnePass)"
        case "onepassword": "onepassword_list (names only), onepassword_get (after your approval in Fondation)"
        default: ""
        }
    }
}

/// Résultat d'un « Test » : état et nombres seulement.
public struct PasswordSourceTest: Decodable, Sendable, Equatable {
    public let status: String
    public let statusLabel: String
    public let items: Int?
    public let vaults: Int?
    public let message: String?

    enum CodingKeys: String, CodingKey {
        case status, items, vaults, message
        case statusLabel = "status_label"
    }

    public init(status: String, statusLabel: String, items: Int? = nil, vaults: Int? = nil, message: String? = nil) {
        self.status = status; self.statusLabel = statusLabel; self.items = items; self.vaults = vaults; self.message = message
    }

    public var summary: String {
        var parts = [statusLabel]
        if let vaults { parts.append(vaults == 1 ? "1 vault" : "\(vaults) vaults") }
        if let items { parts.append(items == 1 ? "1 item" : "\(items) items") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Service

@Observable
@MainActor
public final class DeviceConnectorService {
    public static let shared = DeviceConnectorService()

    public private(set) var settings: [DeviceConnectorKind: ConnectorSettings] = [:]
    /// Incrémenté quand une permission système change : les statuts se recalculent.
    public private(set) var authRevision = 0
    public private(set) var vault: [VaultSecretInfo] = []
    public private(set) var vaultEnabled = true
    public private(set) var vaultLoaded = false
    /// Sources du connecteur Passwords (coffre, OnePass, 1Password).
    public private(set) var passwordSources: [PasswordSourceInfo] = []
    /// Invites d'approbation en attente, la première est affichée.
    public private(set) var pendingApprovals: [DeviceConnectorRequest] = []
    public private(set) var otherDevices: [RemoteConnectorDevice] = []
    /// Le daemon a accepté le dernier enregistrement.
    public private(set) var linked = false
    public var lastError: String?

    public let deviceID: String
    public let providers: DeviceConnectorProviders

    public private(set) var baseURL: URL?
    private var loop: Task<Void, Never>?
    private var needsRegister = true
    private var lastRegister = Date.distantPast
    private var lastVaultRefresh = Date.distantPast
    private var approvalWaiters: [String: CheckedContinuation<ApprovalDecision, Never>] = [:]
    private let pollSession: URLSession
    private let defaults: UserDefaults
    /// Nil: the session of `DaemonClient`.
    private let session: URLSession?
    private static let settingsKey = "fondation.deviceConnectors.settings.v1"
    private static let deviceKey = "fondation.deviceConnectors.deviceID"

    init(providers: DeviceConnectorProviders = DeviceConnectorProviders(), defaults d: UserDefaults = .standard, session: URLSession? = nil) {
        self.providers = providers
        defaults = d
        self.session = session
        if let id = d.string(forKey: Self.deviceKey) {
            deviceID = id
        } else {
            let id = "dev_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            d.set(id, forKey: Self.deviceKey)
            deviceID = id
        }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 45
        cfg.waitsForConnectivity = false
        pollSession = URLSession(configuration: cfg)
        if let data = d.data(forKey: Self.settingsKey),
           let s = try? JSONDecoder().decode([String: ConnectorSettings].self, from: data) {
            var loaded: [DeviceConnectorKind: ConnectorSettings] = [:]
            for (k, v) in s { if let kind = DeviceConnectorKind(rawValue: k) { loaded[kind] = v } }
            settings = loaded
        }
        providers.onAuthorizationChange = { [weak self] in self?.authorizationChanged() }
    }

    // MARK: Réglages

    public func settings(for kind: DeviceConnectorKind) -> ConnectorSettings {
        settings[kind] ?? ConnectorSettings()
    }

    public func update(_ kind: DeviceConnectorKind, _ change: (inout ConnectorSettings) -> Void) {
        var s = settings(for: kind)
        change(&s)
        settings[kind] = s
        persist()
        needsRegister = true
        kick()
    }

    private func persist() {
        let raw = Dictionary(uniqueKeysWithValues: settings.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(raw) { defaults.set(data, forKey: Self.settingsKey) }
    }

    public func authorizationChanged() {
        authRevision += 1
        needsRegister = true
        kick()
    }

    public func status(for kind: DeviceConnectorKind) -> ConnectorDisplayStatus {
        _ = authRevision
        // Apple Mail belongs to the daemon and its helper, not to this device.
        if kind == .email { return AppleMailConnector.shared.displayStatus(onMac: Self.platform == "macos") }
        switch providers.availability(kind) {
        case .unavailable(let why): return .unavailable(why)
        case .comingSoon(let why): return .comingSoon(why)
        case .available: break
        }
        if kind == .passwords {
            let external = passwordSources.filter { $0.id != "vault" && $0.enabled }
            let vaultOn = vaultEnabled && !vault.isEmpty
            if !vaultOn && external.isEmpty { return vault.isEmpty ? .setUp : .off }
            let counts = (vaultOn ? vault.count : 0) + external.compactMap { $0.isConnected ? $0.items : nil }.reduce(0, +)
            return counts > 0 ? .items(counts) : .connected
        }
        let s = settings(for: kind)
        switch providers.authorization(kind, settings: s) {
        case .notDetermined: return .connect
        case .denied: return s.enabled ? .notAllowed : .connect
        case .authorized: return s.enabled ? .connected : .connect
        }
    }

    /// « Connect » : demande la permission système puis active le connecteur.
    public func connect(_ kind: DeviceConnectorKind) async {
        let ok = await providers.requestAccess(kind, settings: settings(for: kind))
        if kind == .health { update(.health) { $0.healthRequested = true } }
        if ok { update(kind) { $0.enabled = true } }
        authorizationChanged()
    }

    /// « Disconnect » : coupe le connecteur et oublie les « Always for this thread ».
    public func disconnect(_ kind: DeviceConnectorKind) async {
        update(kind) { $0.enabled = false }
        _ = await send("DELETE", "api/device-connectors/grants", query: [URLQueryItem(name: "kind", value: kind.rawValue)])
    }

    /// Aperçu « Test » : ce qu'un agent recevrait avec les arguments par défaut.
    public func testPreview(_ kind: DeviceConnectorKind) async -> String {
        if kind == .passwords {
            let items = vault.map { ["name": $0.name, "description": $0.description] }
            return Self.pretty(["count": items.count, "secrets": items])
        }
        guard let tool = kind.tools.first else { return "No agent tool for this connector yet." }
        do {
            let data = try await providers.run(tool: tool, args: [:], settings: settings(for: kind))
            if let obj = try? JSONSerialization.jsonObject(with: data) { return Self.pretty(obj) }
            return String(decoding: data, as: UTF8.self)
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }

    static func pretty(_ obj: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "" }
        return String(decoding: d, as: UTF8.self)
    }

    // MARK: Boucle

    /// Démarre (ou redirige) le canal vers le daemon. Appelé au premier plan.
    public func start(baseURL: URL) {
        if self.baseURL != baseURL { needsRegister = true; vaultLoaded = false }
        self.baseURL = baseURL
        guard loop == nil else { return }
        loop = Task { [weak self] in await self?.run() }
    }

    /// Arrêt en arrière-plan : le daemon voit l'appareil hors ligne.
    public func stop() {
        loop?.cancel()
        loop = nil
        linked = false
    }

    private var kicked = false

    /// Réveille la boucle et pousse tout de suite l'état au daemon.
    private func kick() {
        kicked = true
        guard baseURL != nil, loop != nil else { return }
        Task { _ = await self.register() }
    }

    private func idle(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !kicked, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(300))
        }
        kicked = false
    }

    /// Il faut une app ouverte : un connecteur actif ici, ou le coffre (pour approuver un secret).
    private var shouldPoll: Bool {
        DeviceConnectorKind.allCases.contains { k in
            k != .passwords && settings(for: k).enabled
        } || (vaultEnabled && !vault.isEmpty)
            || passwordSources.contains { $0.id == "onepassword" && $0.enabled }
    }

    private func run() async {
        while !Task.isCancelled {
            guard baseURL != nil else { await idle(5); continue }
            if !vaultLoaded || Date().timeIntervalSince(lastVaultRefresh) > 60 {
                await refreshVault()
                await refreshPasswordSources()
            }
            if needsRegister || Date().timeIntervalSince(lastRegister) > 30 {
                if await register() == false { await idle(5); continue }
            }
            guard shouldPoll else { await idle(15); continue }
            switch await pollOnce() {
            case .requests(let reqs):
                for r in reqs { Task { await self.handle(r) } }
            case .unregistered:
                needsRegister = true
            case .failed:
                linked = false
                await idle(3)
            }
        }
    }

    /// What the daemon is told of each connector. One that is off is told as "off", and the system is
    /// not asked about it: its permission is read when the person opens its page or turns it on.
    func registration() -> [[String: Any]] {
        DeviceConnectorKind.allCases.filter { $0 != .passwords }.map { k in
            let s = settings(for: k)
            // Apple Mail is served by the daemon's own `fondation-mail` server, never routed to a device.
            let on = s.enabled && k != .email
            var c: [String: Any] = ["kind": k.rawValue, "enabled": on, "status": on ? status(for: k).wire : "off", "precise": k == .location && s.precise]
            if let scope = providers.scopeSummary(k, settings: s) { c["scope"] = scope }
            return c
        }
    }

    private func register() async -> Bool {
        let body: [String: Any] = ["name": Self.deviceName, "platform": Self.platform, "connectors": registration()]
        let (code, data) = await send("PUT", "api/device-connectors/devices/\(deviceID)", body: body)
        guard code == 200 else { linked = false; return false }
        linked = true
        needsRegister = false
        lastRegister = Date()
        if let obj = try? JSONDecoder().decode(OverviewDTO.self, from: data) {
            otherDevices = obj.devices.filter { $0.deviceId != deviceID }
            vaultEnabled = obj.vault.enabled
        }
        return true
    }

    private struct OverviewDTO: Decodable {
        struct Vault: Decodable { let enabled: Bool; let items: Int }
        let devices: [RemoteConnectorDevice]
        let vault: Vault
    }

    private enum PollResult { case requests([DeviceConnectorRequest]), unregistered, failed }

    private struct PollDTO: Decodable { let requests: [DeviceConnectorRequest] }

    private func pollOnce() async -> PollResult {
        guard let base = baseURL,
              var c = URLComponents(url: base.appendingPathComponent("api/device-connectors/devices/\(deviceID)/poll"), resolvingAgainstBaseURL: false)
        else { return .failed }
        c.queryItems = [URLQueryItem(name: "wait_ms", value: "20000")]
        guard let url = c.url else { return .failed }
        var req = URLRequest(url: url)
        req.timeoutInterval = 40
        do {
            let (data, resp) = try await DaemonClient.shared.data(for: req, via: pollSession)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { return .unregistered }
            guard code == 200, let dto = try? JSONDecoder().decode(PollDTO.self, from: data) else { return .failed }
            linked = true
            return .requests(dto.requests)
        } catch {
            return .failed
        }
    }

    private func handle(_ r: DeviceConnectorRequest) async {
        var decision: ApprovalDecision?
        if r.approval {
            #if os(macOS)
            DeviceConnectorAttention.request()
            #endif
            let d = await withCheckedContinuation { (c: CheckedContinuation<ApprovalDecision, Never>) in
                approvalWaiters[r.id] = c
                pendingApprovals.append(r)
            }
            decision = d
            if d == .deny {
                _ = await respond(r.id, ["decision": d.rawValue])
                return
            }
        }
        var body: [String: Any] = [:]
        if let decision { body["decision"] = decision.rawValue }
        // Coffre et 1Password : l'app ne fait qu'approuver, le daemon lit la valeur.
        if r.kind == DeviceConnectorKind.passwords.rawValue {
            _ = await respond(r.id, body)
            return
        }
        guard let kind = r.connectorKind, settings(for: kind).enabled, status(for: kind) == .connected else {
            body["error"] = "This connector is off on \(Self.deviceName)."
            _ = await respond(r.id, body)
            return
        }
        do {
            let args = r.args.compactMapValues { v -> Any? in
                switch v {
                case .string(let s): s
                case .number(let n): n
                case .bool(let b): b
                case .null: nil
                }
            }
            let data = try await providers.run(tool: r.tool, args: args, settings: settings(for: kind))
            body["result"] = try JSONSerialization.jsonObject(with: data)
        } catch {
            body["error"] = error.localizedDescription
        }
        _ = await respond(r.id, body)
    }

    /// Réponse de l'utilisateur à l'invite affichée.
    public func resolveApproval(_ id: String, _ decision: ApprovalDecision) {
        pendingApprovals.removeAll { $0.id == id }
        approvalWaiters.removeValue(forKey: id)?.resume(returning: decision)
    }

    private func respond(_ id: String, _ body: [String: Any]) async -> Bool {
        var b = body
        b["device_id"] = deviceID
        let (code, _) = await send("POST", "api/device-connectors/requests/\(id)/respond", body: b)
        return code == 200
    }

    // MARK: Journal et coffre

    private struct LogDTO: Decodable { let entries: [ConnectorAccessLogEntry] }

    public func accessLog(_ kind: DeviceConnectorKind) async -> [ConnectorAccessLogEntry] {
        let (code, data) = await send("GET", "api/device-connectors/log", query: [URLQueryItem(name: "kind", value: kind.rawValue), URLQueryItem(name: "limit", value: "20")])
        guard code == 200 else { return [] }
        return (try? JSONDecoder().decode(LogDTO.self, from: data))?.entries ?? []
    }

    private struct VaultDTO: Decodable { let enabled: Bool; let secrets: [VaultSecretInfo] }

    private func applyVault(_ code: Int, _ data: Data) -> String? {
        guard code == 200, let v = try? JSONDecoder().decode(VaultDTO.self, from: data) else {
            return (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? "The host did not answer."
        }
        vault = v.secrets
        vaultEnabled = v.enabled
        vaultLoaded = true
        lastVaultRefresh = Date()
        return nil
    }

    public func refreshVault() async {
        let (code, data) = await send("GET", "api/device-connectors/vault")
        _ = applyVault(code, data)
    }

    /// Enregistre un secret. La valeur part chiffrée (tunnel Noise ou boucle locale) et finit dans
    /// le trousseau macOS du daemon ; elle n'est jamais gardée sur cet appareil.
    public func saveSecret(name: String, value: String, description: String) async -> String? {
        let (code, data) = await send("POST", "api/device-connectors/vault", body: ["name": name, "value": value, "description": description])
        let err = applyVault(code, data)
        needsRegister = true
        kick()
        if err == nil { Task { await refreshPasswordSources() } }
        return err
    }

    public func deleteSecret(_ name: String) async -> String? {
        let escaped = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        let (code, data) = await send("DELETE", "api/device-connectors/vault/\(escaped)")
        let err = applyVault(code, data)
        // The row of the vault counts its secrets.
        if err == nil { Task { await refreshPasswordSources() } }
        return err
    }

    public func setVaultEnabled(_ on: Bool) async {
        let (code, data) = await send("PUT", "api/device-connectors/vault/enabled", body: ["enabled": on])
        _ = applyVault(code, data)
        if !on { _ = await send("DELETE", "api/device-connectors/grants", query: [URLQueryItem(name: "kind", value: "passwords")]) }
        kick()
    }

    // MARK: Sources de mots de passe

    private struct SourcesDTO: Decodable { let sources: [PasswordSourceInfo] }

    private func applySources(_ code: Int, _ data: Data) -> String? {
        guard code == 200, let v = try? JSONDecoder().decode(SourcesDTO.self, from: data) else {
            return (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? "The host did not answer."
        }
        passwordSources = v.sources
        return nil
    }

    public func passwordSource(_ id: String) -> PasswordSourceInfo? {
        passwordSources.first { $0.id == id }
    }

    public func refreshPasswordSources() async {
        let (code, data) = await send("GET", "api/device-connectors/password-sources")
        _ = applySources(code, data)
    }

    /// Interrupteur d'une source. OnePass : la première connexion fait demander l'appairage de
    /// Fondation dans OnePass.
    @discardableResult
    public func setPasswordSourceEnabled(_ id: String, _ on: Bool) async -> String? {
        if id == "vault" { await setVaultEnabled(on); await refreshPasswordSources(); return nil }
        let (code, data) = await send("PUT", "api/device-connectors/password-sources/\(id)/enabled", body: ["enabled": on], timeout: 40)
        let err = applySources(code, data)
        needsRegister = true
        kick()
        return err
    }

    /// « Test » : état et nombres d'items, jamais de nom ni de valeur.
    public func testPasswordSource(_ id: String) async -> PasswordSourceTest {
        let (code, data) = await send("POST", "api/device-connectors/password-sources/\(id)/test", timeout: 90)
        await refreshPasswordSources()
        guard code == 200, let t = try? JSONDecoder().decode(PasswordSourceTest.self, from: data) else {
            return PasswordSourceTest(status: "error", statusLabel: "Error", message: "The host did not answer.")
        }
        return t
    }

    /// Lance `brew install --cask 1password-cli` sur le Mac (après confirmation dans l'app).
    public func installOnePasswordCLI() async -> String? {
        let (code, data) = await send("POST", "api/device-connectors/password-sources/onepassword/install", body: ["confirmed": true])
        return applySources(code, data)
    }

    // MARK: HTTP

    @discardableResult
    private func send(_ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil, timeout: TimeInterval = 15) async -> (Int, Data) {
        guard let base = baseURL,
              var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        else { return (0, Data()) }
        if !query.isEmpty { c.queryItems = query }
        guard let url = c.url else { return (0, Data()) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, resp) = try await DaemonClient.shared.data(for: req, via: session)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch {
            return (0, DaemonClient.errorBody(error))
        }
    }

    static var platform: String {
        #if os(iOS)
        "ios"
        #else
        "macos"
        #endif
    }

    @MainActor static var deviceName: String { LocalDeviceName.current }
}

#if os(macOS)
import AppKit

enum DeviceConnectorAttention {
    @MainActor static func request() {
        NSApp?.requestUserAttention(.criticalRequest)
    }
}
#endif

// MARK: - Invite d'approbation

/// À poser sur la racine de l'app : démarre le canal au premier plan, l'arrête en arrière-plan
/// et affiche les invites « Allow once / Always for this thread / Deny ».
public struct DeviceConnectorsHost: ViewModifier {
    let baseURL: URL
    @Environment(\.scenePhase) private var phase
    @State private var service = DeviceConnectorService.shared

    public init(baseURL: URL) { self.baseURL = baseURL }

    public func body(content: Content) -> some View {
        let current = service.pendingApprovals.first
        content
            .task(id: baseURL) { service.start(baseURL: baseURL) }
            .onChange(of: phase) { _, p in
                switch p {
                case .active: service.start(baseURL: baseURL)
                #if os(iOS)
                // iPhone : rien en arrière-plan, le daemon voit l'appareil hors ligne. Le Mac reste
                // joignable tant que l'app tourne, fenêtre réduite ou non.
                case .background: service.stop()
                #endif
                default: break
                }
            }
            .alert(
                current.map(Self.title) ?? "",
                isPresented: Binding(get: { current != nil }, set: { _ in }),
                presenting: current
            ) { r in
                Button("Allow once") { service.resolveApproval(r.id, .allowOnce) }
                if r.choices.contains("always_thread") {
                    Button("Always for this chat") { service.resolveApproval(r.id, .alwaysThread) }
                }
                Button(ApprovalVerb.notNow.title(), role: .cancel) { service.resolveApproval(r.id, .deny) }
            } message: { r in
                Text(Self.message(r))
            }
    }

    static func title(_ r: DeviceConnectorRequest) -> String {
        if r.tool == "secret_get" { return "Use a secret from your vault?" }
        if r.tool == "onepassword_get" { return "Use a 1Password secret?" }
        return "Allow access to \(r.connectorKind?.title ?? "your data")?"
    }

    static func message(_ r: DeviceConnectorRequest) -> String {
        let who = r.threadTitle.map { "The agent in \"\($0)\"" } ?? "An agent"
        var s = "\(who) wants to: \(r.summary)."
        if let d = r.promptDetail { s += "\n\(d)" }
        if r.tool == "secret_get" || r.tool == "onepassword_get" { s += "\nThe value is handed to the agent's tools, never shown in the chat." }
        return s
    }
}

public extension View {
    /// Canal des connecteurs d'appareil et invites d'approbation (voir `DeviceConnectorsHost`).
    func deviceConnectorsHost(baseURL: URL) -> some View {
        modifier(DeviceConnectorsHost(baseURL: baseURL))
    }
}
