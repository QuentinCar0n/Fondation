import Foundation

// [ios-parity2] Données des widgets (T3 apps/mobile/src/widgets : subscriptionUsageSnapshot.ts,
// agentActivityWidgetTimeline.ts). Cible FondationWidgetCore : liée par l'app (qui publie) et l'extension (qui affiche).
// Transport : UserDefaults du groupe d'apps `group.com.ultra.fondation`. Sans ce groupe (build signé sans
// profil qui l'accorde), l'app ne peut rien publier et le widget montre ses états vides
// (« Tap to connect in Fondation », « Open Fondation to load agent activity »).

public struct FondationWidgetSnapshot: Codable, Equatable, Sendable {
    public var usage: Usage?
    public var agents: Agents?

    public init(usage: Usage? = nil, agents: Agents? = nil) {
        self.usage = usage
        self.agents = agents
    }

    /// Limites d'abonnement par fournisseur (T3 SubscriptionUsageSnapshot).
    public struct Usage: Codable, Equatable, Sendable {
        /// Plus ancienne observation des comptes ; 0 si rien n'a été lu.
        public var checkedAt: Date?
        public var providers: [Provider]
        public init(checkedAt: Date?, providers: [Provider]) {
            self.checkedAt = checkedAt
            self.providers = providers
        }
    }

    public struct Provider: Codable, Equatable, Sendable, Identifiable {
        public var name: String
        public var driver: String
        /// Comptes regroupés (« 2 accounts · pooled ») ; 1 pour un seul compte.
        public var accountCount: Int
        public var windows: [Window]
        public var id: String { driver + name }
        public init(name: String, driver: String, accountCount: Int, windows: [Window]) {
            self.name = name
            self.driver = driver
            self.accountCount = accountCount
            self.windows = windows
        }
    }

    public struct Window: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var label: String
        public var remaining: Int
        public var resetsAt: Date?
        public var accounts: [Account]
        public init(id: String, label: String, remaining: Int, resetsAt: Date?, accounts: [Account]) {
            self.id = id
            self.label = label
            self.remaining = remaining
            self.resetsAt = resetsAt
            self.accounts = accounts
        }
    }

    public struct Account: Codable, Equatable, Sendable {
        /// Nom affiché ; jamais d'adresse e-mail (initiales à la place, comme T3 accountName).
        public var name: String
        public var remaining: Int?
        public init(name: String, remaining: Int?) {
            self.name = name
            self.remaining = remaining
        }
    }

    /// Activité des agents (T3 AgentActivityWidgetSource).
    public struct Agents: Codable, Equatable, Sendable {
        /// `signedOut` (aucun environnement), `unavailable` (environnement injoignable), `snapshot`.
        public var state: String
        public var environment: String
        public var updatedAt: Date
        public var rows: [AgentRow]
        public init(state: String, environment: String, updatedAt: Date, rows: [AgentRow]) {
            self.state = state
            self.environment = environment
            self.updatedAt = updatedAt
            self.rows = rows
        }
    }

    public struct AgentRow: Codable, Equatable, Sendable, Identifiable {
        public var threadId: String
        public var title: String
        /// `running`, `waiting_for_approval`, `waiting_for_input`, `failed`, `completed`.
        public var phase: String
        public var id: String { threadId }
        public init(threadId: String, title: String, phase: String) {
            self.threadId = threadId
            self.title = title
            self.phase = phase
        }
    }
}

public enum FondationWidgetStore {
    public static let appGroup = "group.com.ultra.fondation"
    static let key = "fondation.widget.snapshot.v1"
    public static let usageKind = "FondationSubscriptionUsage"
    public static let agentsKind = "FondationAgentActivity"

    /// nil quand le groupe d'apps n'est pas accordé à ce binaire (repli : états vides du widget).
    public static var defaults: UserDefaults? {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) != nil else { return nil }
        return UserDefaults(suiteName: appGroup)
    }

    public static var isAvailable: Bool { defaults != nil }

    public static func read() -> FondationWidgetSnapshot? {
        guard let d = defaults?.data(forKey: key) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .millisecondsSince1970
        return try? dec.decode(FondationWidgetSnapshot.self, from: d)
    }

    /// Écrit le snapshot ; false sans groupe d'apps. Renvoie aussi false si rien n'a changé.
    @discardableResult
    public static func write(_ snapshot: FondationWidgetSnapshot) -> Bool {
        guard let defaults else { return false }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? enc.encode(snapshot) else { return false }
        if defaults.data(forKey: key) == data { return false }
        defaults.set(data, forKey: key)
        return true
    }
}
