import Foundation

// [ios-parity2] Textes des widgets, mot pour mot ceux de T3 (subscriptionUsageSnapshot.ts subscriptionUsageText,
// agentActivityWidgetTimeline.ts agentActivityText), avec « Fondation » à la place de « T3 ».

public enum FondationWidgetText {
    public static let app = "Fondation"
    /// Un instantané de limites vaut 15 minutes (T3 SNAPSHOT_MAX_AGE).
    public static let usageMaxAge: TimeInterval = 15 * 60
    /// Après 10 minutes sans publication, un agent en cours n'est plus affirmé (T3 AGENT_ACTIVITY_WIDGET_STALE_AFTER_MS).
    public static let agentsStaleAfter: TimeInterval = 10 * 60

    // Limites (subscriptionUsageText).
    public static var refresh: String { "Open \(app) to refresh" }
    public static var noLimits: String { "No subscription limits available." }
    public static var subscriptionRemaining: String { "Subscription remaining" }
    public static var left: String { "left" }
    public static var notApplicable: String { "N/A" }
    public static var openApp: String { "Open \(app)" }
    public static var tapToConnect: String { "Tap to connect in \(app)" }
    public static func asOf(_ time: String) -> String { "As of \(time)" }
    public static func percentLeft(_ remaining: Int) -> String { "\(remaining)% left" }
    public static func windowPercentLeft(_ window: String, _ remaining: Int) -> String { "\(window) · \(remaining)% left" }
    public static func moreInApp(_ count: Int) -> String { "\(count) more in \(app)" }
    public static func providerAccessibility(_ provider: String, _ detail: String) -> String { "\(provider). \(detail)." }
    public static func windowAccessibility(provider: String, window: String, remaining: Int, reset: String, detail: String) -> String {
        "\(provider), \(window), \(remaining) percent remaining. \(reset). \(detail)."
    }
    public static func nextReset(_ time: String) -> String { "Next reset \(time)" }
    public static func reset(_ time: String) -> String { "Reset \(time)" }
    public static var resetUnavailable: String { "Reset time unavailable" }
    public static var noLimitsForProvider: String { "No limits available" }
    public static func pooled(_ count: Int) -> String { count == 1 ? "\(count) account · pooled" : "\(count) accounts · pooled" }
    /// Compte sans nom (T3 accountName) : « Account ».
    public static var unnamedAccount: String { "Account" }

    // Agents (agentActivityText).
    public static var outOfDate: String { "Out of date" }
    public static var failed: String { "Failed" }
    public static var done: String { "Done" }
    public static var workFailed: String { "Agent work failed" }
    public static var workCompleted: String { "Agent work completed" }
    public static var statusOutOfDate: String { "Agent status out of date" }
    public static var approval: String { "Approval" }
    public static var input: String { "Input" }
    public static var noActiveAgents: String { "No active agents" }
    public static var loadingAgents: String { "Loading agents…" }
    public static var openToLoad: String { "Open \(app) to load agent activity" }
    public static var signedOut: String { "Sign in to \(app) to see agents" }
    public static func unreachable(_ environment: String) -> String { "Couldn't reach \(environment)" }
    public static func active(_ count: Int) -> String { "\(count) active" }
    public static func activeAgents(_ count: Int) -> String { count == 1 ? "\(count) active agent" : "\(count) active agents" }
    public static func needAttention(_ count: Int) -> String { count == 1 ? "\(count) needs attention" : "\(count) need attention" }
    public static func needYou(_ count: Int) -> String { count == 1 ? "\(count) needs you" : "\(count) need you" }
}

/// T3 accountName : jamais d'adresse e-mail dans un widget ; initiales locale + domaine, sinon « Account ».
public func fondationWidgetAccountName(label: String?, email: String?) -> String {
    if let label, !label.isEmpty, !label.contains("@") { return label }
    guard let mail = email ?? label, mail.contains("@") else { return FondationWidgetText.unnamedAccount }
    let parts = mail.split(separator: "@", maxSplits: 1).map(String.init)
    return ((parts.first?.first.map(String.init) ?? "") + (parts.dropFirst().first?.first.map(String.init) ?? "")).uppercased()
}

/// Présentation d'un fournisseur à un instant donné (T3 subscriptionUsageProps et subscriptionUsageTimeline).
public struct FondationWidgetProviderView: Equatable, Sendable {
    public let name: String
    public let driver: String
    public let detail: String
    public let windows: [FondationWidgetSnapshot.Window]
    public let fresh: Bool
    public let hasLimits: Bool

    /// Libellé de remise à zéro d'une fenêtre : à venir (« Next reset … ») ou déjà passée (« Reset … »).
    public static func resetLabel(_ window: FondationWidgetSnapshot.Window, checkedAt: Date?, format: (Date) -> String) -> String {
        guard let at = window.resetsAt else { return FondationWidgetText.resetUnavailable }
        if let checkedAt, at <= checkedAt { return FondationWidgetText.reset(format(at)) }
        return FondationWidgetText.nextReset(format(at))
    }

    public var accessibility: String {
        FondationWidgetText.providerAccessibility(name, detail)
    }
}

extension FondationWidgetSnapshot.Usage {
    /// Fin de validité : 15 minutes après l'observation, ou à la première remise à zéro à venir.
    public var expiresAt: Date? {
        guard let checkedAt else { return nil }
        let resets = providers.flatMap { $0.windows.compactMap(\.resetsAt) }.filter { $0 > checkedAt }
        return ([checkedAt.addingTimeInterval(FondationWidgetText.usageMaxAge)] + resets).min()
    }

    public func present(at now: Date, maxWindows: Int) -> [FondationWidgetProviderView] {
        let fresh = expiresAt.map { $0 > now } ?? false
        return providers.map { p in
            guard !p.windows.isEmpty else {
                return FondationWidgetProviderView(name: p.name, driver: p.driver, detail: FondationWidgetText.noLimitsForProvider,
                                                   windows: [], fresh: fresh, hasLimits: false)
            }
            let detail = !fresh ? FondationWidgetText.refresh
                : p.accountCount > 1 ? FondationWidgetText.pooled(p.accountCount) : FondationWidgetText.subscriptionRemaining
            let sorted = p.windows.sorted { $0.remaining < $1.remaining }
            return FondationWidgetProviderView(name: p.name, driver: p.driver, detail: detail,
                                               windows: fresh ? Array(sorted.prefix(maxWindows)) : [], fresh: fresh, hasLimits: true)
        }
    }

    /// Fenêtres cachées faute de place (« N more in Fondation »).
    public func hiddenCount(at now: Date, maxWindows: Int) -> Int {
        present(at: now, maxWindows: maxWindows).reduce(0) { sum, v in
            sum + max(0, (providers.first { $0.driver == v.driver && $0.name == v.name }?.windows.count ?? 0) - v.windows.count) * (v.fresh ? 1 : 0)
        }
    }
}

extension FondationWidgetSnapshot.Agents {
    /// Lignes vues à `now` : après 10 minutes, un agent encore « en cours » passe « Out of date ».
    public func rows(at now: Date) -> [FondationWidgetSnapshot.AgentRow] {
        let stale = now.timeIntervalSince(updatedAt) >= FondationWidgetText.agentsStaleAfter
        let mapped = rows.map { r -> FondationWidgetSnapshot.AgentRow in
            guard stale, r.phase != "completed", r.phase != "failed" else { return r }
            return .init(threadId: r.threadId, title: r.title, phase: "stale")
        }
        return mapped.sorted { Self.priority($0.phase) < Self.priority($1.phase) }
    }

    static func priority(_ phase: String) -> Int {
        switch phase {
        case "waiting_for_approval", "waiting_for_input": return 0
        case "failed": return 1
        case "running", "starting": return 2
        default: return 3
        }
    }

    /// Statut court d'une ligne : « Approval », « Input », « Failed », « Done », « Out of date », sinon « Working ».
    public static func status(_ phase: String) -> String {
        switch phase {
        case "waiting_for_approval": return FondationWidgetText.approval
        case "waiting_for_input": return FondationWidgetText.input
        case "failed": return FondationWidgetText.failed
        case "completed": return FondationWidgetText.done
        case "stale": return FondationWidgetText.outOfDate
        default: return "Working"
        }
    }

    /// Message quand aucune ligne n'est montrée (T3 emptyMessage / sous-titres des états).
    public var emptyMessage: String {
        switch state {
        case "signedOut": return FondationWidgetText.signedOut
        case "unavailable": return FondationWidgetText.unreachable(environment)
        case "loading": return FondationWidgetText.loadingAgents
        default: return FondationWidgetText.noActiveAgents
        }
    }

    /// Résumé en tête (T3 AgentActivityWidget summary) ; `small` : « needs you » au lieu de « needs attention ».
    public func summary(at now: Date, small: Bool) -> String {
        let r = rows(at: now)
        let attention = r.filter { $0.phase == "waiting_for_approval" || $0.phase == "waiting_for_input" }.count
        let working = r.filter { $0.phase == "running" || $0.phase == "starting" }.count
        if attention > 0 { return small ? FondationWidgetText.needYou(attention) : FondationWidgetText.needAttention(attention) }
        if working > 0 { return FondationWidgetText.active(working) }
        if r.contains(where: { $0.phase == "stale" }) { return FondationWidgetText.outOfDate }
        if r.contains(where: { $0.phase == "failed" }) { return FondationWidgetText.failed }
        return r.isEmpty ? "" : FondationWidgetText.done
    }
}
