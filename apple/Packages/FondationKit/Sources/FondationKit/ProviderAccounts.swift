import Foundation
import Observation

/// One usage window of an account, as the limits report reads it.
public struct ProviderAccountUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var usedPercent: Double?
    public var windowMinutes: Int?
    public var resetsAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case id, label
        case usedPercent = "used_percent"
        case windowMinutes = "window_minutes"
        case resetsAtMs = "resets_at_ms"
    }
}

/// A shared link the daemon could not make: a real file sits where the link should be.
public struct ProviderAccountProblem: Codable, Sendable, Equatable, Hashable {
    public var item: String
    public var path: String
    public var issue: String
}

/// One Claude or Codex account (`GET /api/accounts`). Named `ProviderAccount`: `Account`
/// belongs to the Fondation account service.
public struct ProviderAccount: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var provider: String
    public var label: String
    public var color: String?
    /// `main`, `managed` or `external`.
    public var kind: String
    public var configDir: String
    public var shared: [String]
    public var instanceId: String
    public var createdAtMs: Int64
    public var lastUsedAtMs: Int64?
    public var signedIn: Bool
    public var plan: String?
    public var limitedUntilMs: Int64?
    public var usage: [ProviderAccountUsage]
    public var sameAccountAs: String?
    public var problems: [ProviderAccountProblem]

    public var isMain: Bool { kind == "main" }
    public var isManaged: Bool { kind == "managed" }

    /// Limited at `now`: the daemon skips it until `limitedUntilMs`.
    public func isLimited(at now: Date) -> Bool {
        guard let until = limitedUntilMs else { return false }
        return Double(until) > now.timeIntervalSince1970 * 1000
    }

    enum CodingKeys: String, CodingKey {
        case id, provider, label, color, kind, shared, plan, usage, problems
        case configDir = "config_dir"
        case instanceId = "instance_id"
        case createdAtMs = "created_at_ms"
        case lastUsedAtMs = "last_used_at_ms"
        case signedIn = "signed_in"
        case limitedUntilMs = "limited_until_ms"
        case sameAccountAs = "same_account_as"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        provider = try c.decode(String.self, forKey: .provider)
        label = try c.decode(String.self, forKey: .label)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "managed"
        configDir = try c.decodeIfPresent(String.self, forKey: .configDir) ?? ""
        shared = try c.decodeIfPresent([String].self, forKey: .shared) ?? []
        instanceId = try c.decodeIfPresent(String.self, forKey: .instanceId) ?? id
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        lastUsedAtMs = try c.decodeIfPresent(Int64.self, forKey: .lastUsedAtMs)
        signedIn = try c.decodeIfPresent(Bool.self, forKey: .signedIn) ?? false
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        limitedUntilMs = try c.decodeIfPresent(Int64.self, forKey: .limitedUntilMs)
        usage = try c.decodeIfPresent([ProviderAccountUsage].self, forKey: .usage) ?? []
        sameAccountAs = try c.decodeIfPresent(String.self, forKey: .sameAccountAs)
        problems = try c.decodeIfPresent([ProviderAccountProblem].self, forKey: .problems) ?? []
    }
}

/// Items an account can share with the main folder, in display order, with their labels.
public enum ProviderAccountSharing {
    public static let items: [(id: String, label: String)] = [
        ("instructions", "Instructions"),
        ("memory", "Memory and history"),
        ("mcp", "MCP servers"),
        ("skills", "Skills, agents and commands"),
        ("settings", "Settings and hooks"),
    ]
}

/// Label of the account a thread runs on.
public enum ProviderAccountLookup {
    public static let deletedLabel = "Deleted account"

    /// The instance label, or "Deleted account" for an account id (`acc_`) no provider has.
    public static func label(instanceId: String, providers: [ProviderInstanceStatus]) -> String {
        if let p = providers.first(where: { $0.instanceId == instanceId }) { return p.label }
        return isDeleted(instanceId: instanceId, providers: providers) ? deletedLabel : instanceId
    }

    public static func isDeleted(instanceId: String, providers: [ProviderInstanceStatus]) -> Bool {
        instanceId.hasPrefix("acc_") && !providers.contains { $0.instanceId == instanceId }
    }

    /// The account of `instanceId` in the list.
    public static func account(instanceId: String, in accounts: [ProviderAccount]) -> ProviderAccount? {
        accounts.first { $0.instanceId == instanceId }
    }

    /// "<name> · Limited until <time>" when the account of `instanceId` is limited at `now`: the
    /// model pickers title its section this way, and the account stays selectable.
    public static func limitedTitle(_ name: String, instanceId: String, accounts: [ProviderAccount], now: Date) -> String? {
        guard let a = account(instanceId: instanceId, in: accounts), a.isLimited(at: now), let ms = a.limitedUntilMs else { return nil }
        let time = Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .omitted, time: .shortened)
        return "\(name) · Limited until \(time)"
    }

    /// The thread header shows its account when the provider has more than one account, or
    /// when the account was deleted.
    public static func showsBadge(instanceId: String, accounts: [ProviderAccount], providers: [ProviderInstanceStatus]) -> Bool {
        if isDeleted(instanceId: instanceId, providers: providers) { return true }
        guard let a = account(instanceId: instanceId, in: accounts) else { return false }
        return accounts.filter { $0.provider == a.provider }.count > 1
    }
}

/// Accounts a limited thread can continue on.
public enum ContinueOptions {
    /// Same provider as the thread's account, not that account, signed in, not limited at
    /// `now`; never limited first, then oldest (as the daemon orders them).
    public static func accounts(threadInstance: String, accounts: [ProviderAccount], now: Date) -> [ProviderAccount] {
        guard let from = accounts.first(where: { $0.instanceId == threadInstance }) else { return [] }
        return accounts
            .filter { $0.provider == from.provider && $0.instanceId != threadInstance && $0.signedIn && !$0.isLimited(at: now) }
            .sorted { ($0.limitedUntilMs ?? Int64.min, $0.createdAtMs) < ($1.limitedUntilMs ?? Int64.min, $1.createdAtMs) }
    }

    /// False for "wait". A "switch" setting falls back to offers after the hourly switch.
    public static func showsOffers(limitAction: String) -> Bool {
        limitAction != "wait"
    }
}

/// `KEY=value` arguments the Mac passes as environment to a provider command.
public enum ProviderRecipesQuoting {
    /// `value` is `\S*`, or single-quoted (`'...'`, with `'\''` escapes).
    public static func isEnvAssignment(_ s: String) -> Bool {
        guard let eq = s.firstIndex(of: "=") else { return false }
        let key = s[..<eq]
        guard let first = key.first, first == "_" || first.isLetter,
              key.allSatisfy({ $0 == "_" || $0.isLetter || $0.isNumber }) else { return false }
        let value = s[s.index(after: eq)...]
        if !value.hasPrefix("'") { return !value.contains { $0.isWhitespace } }
        // Single-quoted pieces joined by \' escapes: '...'\''...'
        var rest = Substring(value)
        while true {
            guard rest.hasPrefix("'") else { return false }
            rest = rest.dropFirst()
            guard let close = rest.firstIndex(of: "'") else { return false }
            rest = rest[rest.index(after: close)...]
            if rest.isEmpty { return true }
            guard rest.hasPrefix("\\'") else { return false }
            rest = rest.dropFirst(2)
            if rest.isEmpty { return true }
        }
    }
}

/// Colors offered for a new account, in order (the daemon picks the first unused one).
public enum ProviderAccountColors {
    public static let palette = ["#3b82f6", "#22c55e", "#f59e0b", "#ef4444", "#a855f7", "#14b8a6", "#ec4899", "#64748b"]

    /// Spoken name of a palette color (VoiceOver reads it instead of the hex code).
    public static func name(_ hex: String) -> String {
        switch hex.lowercased() {
        case "#3b82f6": return String(localized: "Blue")
        case "#22c55e": return String(localized: "Green")
        case "#f59e0b": return String(localized: "Amber")
        case "#ef4444": return String(localized: "Red")
        case "#a855f7": return String(localized: "Purple")
        case "#14b8a6": return String(localized: "Teal")
        case "#ec4899": return String(localized: "Pink")
        case "#64748b": return String(localized: "Slate")
        default: return String(localized: "Custom color")
        }
    }
}

/// The store's account list, for views that get no store (the Mac and iOS model pickers).
/// `FondationStoreViewModel.providerAccounts` writes it.
@MainActor @Observable
public final class ProviderAccountBook {
    public static let shared = ProviderAccountBook()
    public internal(set) var accounts: [ProviderAccount] = []
}
