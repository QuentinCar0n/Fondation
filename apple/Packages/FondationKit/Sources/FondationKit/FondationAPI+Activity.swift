import Foundation

// Écrans "activité" et onboarding de T3 : /pull-requests, /issues, /usage, /welcome, flux "Add project".
// Toute la logique (gh, git clone/init, scan des journaux d'agents) tourne dans fondationd.

// ── Modèles ──

public struct ActivityAPIError: Error, LocalizedError, Sendable {
    public let status: Int
    public let message: String
    public var errorDescription: String? { message }
}

public struct ActivitySourceError: Codable, Sendable, Equatable, Identifiable {
    public var id: String { projectId }
    public let projectId: String
    public let projectName: String
    public let message: String
    enum CodingKeys: String, CodingKey {
        case projectId = "project_id", projectName = "project_name", message
    }
}

public struct AggregatedList<Item: Decodable & Sendable>: Decodable, Sendable {
    public let items: [Item]
    public let errors: [ActivitySourceError]
    public let projectsScanned: Int
    public let ghAvailable: Bool
    /// Login gh de l'utilisateur (filtres Involvement), nil s'il est inconnu.
    public var viewer: String? = nil
    /// Faux : `gh` ne peut pas lire le tracker (T3 "This tracker cannot be read.").
    public var trackerReadable: Bool? = nil
    enum CodingKeys: String, CodingKey {
        case items, errors, viewer
        case projectsScanned = "projects_scanned"
        case ghAvailable = "gh_available"
        case trackerReadable = "tracker_readable"
    }
}

private enum ProjectKeys: String, CodingKey {
    case projectId = "project_id", projectName = "project_name"
    case labels, checks, reviewRequests = "review_requests", assignees, mentionsViewer = "mentions_viewer"
}

/// PR d'un projet, telle que listée par `/api/activity/pull-requests`.
public struct AggregatedPullRequest: Decodable, Sendable, Identifiable, Equatable {
    public var id: String { "\(projectId)#\(pr.number)" }
    public let projectId: String
    public let projectName: String
    public let pr: PullRequestSummary
    /// Filtres T3 : libellés, état des checks ("passing" | "failing" | "pending" | ""), revues demandées.
    public var labels: [String] = []
    public var checks: String = ""
    public var reviewRequests: [String] = []

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: ProjectKeys.self)
        projectId = try c.decode(String.self, forKey: .projectId)
        projectName = try c.decode(String.self, forKey: .projectName)
        pr = try PullRequestSummary(from: decoder)
        labels = (try? c.decodeIfPresent([String].self, forKey: .labels)) ?? []
        checks = (try? c.decodeIfPresent(String.self, forKey: .checks)) ?? ""
        reviewRequests = (try? c.decodeIfPresent([String].self, forKey: .reviewRequests)) ?? []
    }
}

public struct AggregatedIssue: Decodable, Sendable, Identifiable, Equatable {
    public var id: String { "\(projectId)#\(issue.number)" }
    public let projectId: String
    public let projectName: String
    public let issue: IssueSummary
    public var assignees: [String] = []
    public var mentionsViewer = false

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: ProjectKeys.self)
        projectId = try c.decode(String.self, forKey: .projectId)
        projectName = try c.decode(String.self, forKey: .projectName)
        issue = try IssueSummary(from: decoder)
        assignees = (try? c.decodeIfPresent([String].self, forKey: .assignees)) ?? []
        mentionsViewer = (try? c.decodeIfPresent(Bool.self, forKey: .mentionsViewer)) ?? false
    }
}

public struct UsageTotals: Codable, Sendable, Equatable {
    public let threads: UInt64
    public let messages: UInt64
    public let runs: UInt64
    public let linesAdded: UInt64
    public let linesRemoved: UInt64
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let costUsd: Double
    /// Raisonnement (déjà dans outputTokens) et coût des modes rapides ; absents des anciens démons.
    public var reasoningTokens: UInt64? = nil
    public var fastCostUsd: Double? = nil
    public var ultrafastCostUsd: Double? = nil
    public var speedPremiumUsd: Double? = nil
    enum CodingKeys: String, CodingKey {
        case reasoningTokens = "reasoning_tokens", fastCostUsd = "fast_cost_usd"
        case ultrafastCostUsd = "ultrafast_cost_usd", speedPremiumUsd = "speed_premium_usd"
        case threads, messages, runs
        case linesAdded = "lines_added", linesRemoved = "lines_removed"
        case inputTokens = "input_tokens", outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens", cacheWriteTokens = "cache_write_tokens"
        case costUsd = "cost_usd"
    }
    public var totalTokens: UInt64 { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
}

public struct DayUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { day }
    public let day: String
    public let messages: UInt64
    public let runs: UInt64
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let costUsd: Double
    /// Part de chaque agent ("claude", "codex") : absent sans journaux d'agents.
    public var sources: [String: SourceAmount]? = nil
    enum CodingKeys: String, CodingKey {
        case day, messages, runs, sources
        case inputTokens = "input_tokens", outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens", cacheWriteTokens = "cache_write_tokens"
        case costUsd = "cost_usd"
    }
    public var totalTokens: UInt64 { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
}

public struct ModelUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(source)/\(provider)/\(model)" }
    /// "fondation" (threads de l'app), "claude" (journaux Claude Code) ou "codex" (sessions Codex)
    public let source: String
    public let provider: String
    public let model: String
    public let threads: UInt64
    public let messages: UInt64
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let costUsd: Double
    /// Prix appliqués (entrée, sortie, lecture cache, écriture cache), USD par million de tokens.
    public var rates: [Double]? = nil
    /// "automatic", "custom" ou "unpriced" ("" pour les threads Fondation sans tokens).
    public var priceSource: String? = nil
    enum CodingKeys: String, CodingKey {
        case source, provider, model, threads, messages
        case inputTokens = "input_tokens", outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens", cacheWriteTokens = "cache_write_tokens"
        case costUsd = "cost_usd", rates, priceSource = "price_source"
    }
    public var totalTokens: UInt64 { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
}

/// Une heure UTC ("AAAA-MM-JJTHH") de la vue "Past 24h".
public struct HourUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { hour }
    public let hour: String
    public let messages: UInt64
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let costUsd: Double
    public var sources: [String: SourceAmount]? = nil
    enum CodingKeys: String, CodingKey {
        case hour, messages, sources
        case inputTokens = "input_tokens", outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens", cacheWriteTokens = "cache_write_tokens"
        case costUsd = "cost_usd"
    }
    public var totalTokens: UInt64 { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
}

/// Coût et tokens d'un agent sur une période (`sources` de `DayUsage` et `HourUsage`).
public struct SourceAmount: Codable, Sendable, Equatable {
    public let costUsd: Double
    public let totalTokens: UInt64
    public init(costUsd: Double, totalTokens: UInt64) { self.costUsd = costUsd; self.totalTokens = totalTokens }
    enum CodingKeys: String, CodingKey { case costUsd = "cost_usd", totalTokens = "total_tokens" }
}

/// Ligne "Model prices" de T3 : prix personnalisés (USD par million de tokens) ou renvoi "Map to".
public struct ModelPrice: Codable, Sendable, Equatable, Identifiable {
    public var id: String { modelId }
    public var modelId: String
    public var mapTo: String?
    public var input: Double?
    public var output: Double?
    public var cacheRead: Double?
    public var cacheWrite: Double?
    public init(modelId: String, mapTo: String? = nil, input: Double? = nil, output: Double? = nil, cacheRead: Double? = nil, cacheWrite: Double? = nil) {
        self.modelId = modelId; self.mapTo = mapTo; self.input = input; self.output = output
        self.cacheRead = cacheRead; self.cacheWrite = cacheWrite
    }
    enum CodingKeys: String, CodingKey {
        case modelId = "model_id", mapTo = "map_to", input, output, cacheRead = "cache_read", cacheWrite = "cache_write"
    }
}

public struct ProjectUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { projectId }
    public let projectId: String
    public let name: String
    public let threads: UInt64
    public let messages: UInt64
    enum CodingKeys: String, CodingKey { case projectId = "project_id", name, threads, messages }
}

/// Conversation (fil Fondation) de la période, lue dans le registre d'usage du daemon. Un fil
/// supprimé garde ses chiffres : `deleted` vaut vrai et le titre est "Deleted conversation".
public struct ThreadUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { threadId }
    public let threadId: String
    public let title: String
    public var deleted: Bool? = nil
    public var projectId: String? = nil
    public let runs: UInt64
    public let messages: UInt64
    public var lastActiveMs: Int64? = nil
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let costUsd: Double
    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id", title, deleted, projectId = "project_id", runs, messages
        case lastActiveMs = "last_active_ms"
        case inputTokens = "input_tokens", outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens", cacheWriteTokens = "cache_write_tokens"
        case costUsd = "cost_usd"
    }
    public var totalTokens: UInt64 { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
    public var isDeleted: Bool { deleted ?? false }
}

public struct AgentScanInfo: Codable, Sendable, Equatable {
    public let filesScanned: UInt64
    public let filesCached: UInt64
    public let bytesScanned: UInt64
    enum CodingKeys: String, CodingKey {
        case filesScanned = "files_scanned", filesCached = "files_cached", bytesScanned = "bytes_scanned"
    }
}

public struct UsageReport: Codable, Sendable, Equatable {
    public let sinceMs: Int64
    public let sinceDay: String
    public let totals: UsageTotals
    public let byDay: [DayUsage]
    public var byHour: [HourUsage]? = nil
    public let byModel: [ModelUsage]
    public let byProject: [ProjectUsage]
    /// Conversations de la période (registre d'usage), fils supprimés compris.
    public var byThread: [ThreadUsage]? = nil
    public let agentScan: AgentScanInfo?
    /// Rapport servi depuis le cache du daemon : heure de calcul (ms epoch).
    public var generatedAtMs: Int64? = nil
    /// Le daemon recalcule ce rapport en arrière-plan : redemander dans un instant.
    public var refreshing: Bool? = nil
    /// Pas encore de rapport : premier balayage des journaux en cours (voir `progress`).
    public var pending: Bool? = nil
    public var progress: UsageScanProgress? = nil
    enum CodingKeys: String, CodingKey {
        case sinceMs = "since_ms", sinceDay = "since_day", totals
        case byDay = "by_day", byHour = "by_hour", byModel = "by_model", byProject = "by_project", agentScan = "agent_scan"
        case byThread = "by_thread"
        case generatedAtMs = "generated_at_ms", refreshing, pending, progress
    }
}

/// Avancement du balayage des journaux d'agents (fichiers et octets).
public struct UsageScanProgress: Codable, Sendable, Equatable {
    public let filesTotal: UInt64
    public let filesDone: UInt64
    public let bytesTotal: UInt64
    public let bytesDone: UInt64
    enum CodingKeys: String, CodingKey {
        case filesTotal = "files_total", filesDone = "files_done", bytesTotal = "bytes_total", bytesDone = "bytes_done"
    }
    /// Part lue, de 0 à 1 (octets, sinon fichiers).
    public var fraction: Double {
        if bytesTotal > 0 { return min(1, Double(bytesDone) / Double(bytesTotal)) }
        return filesTotal > 0 ? min(1, Double(filesDone) / Double(filesTotal)) : 0
    }
}

public struct DiscoveredProject: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let sources: [String]
    public let sessionCount: UInt32
    public let lastUsedMs: Int64
    public let isGit: Bool
    public let alreadyAdded: Bool
    enum CodingKeys: String, CodingKey {
        case path, name, sources
        case sessionCount = "session_count", lastUsedMs = "last_used_ms"
        case isGit = "is_git", alreadyAdded = "already_added"
    }
}

public struct GithubRepo: Codable, Sendable, Equatable, Identifiable {
    public var id: String { nameWithOwner }
    public let nameWithOwner: String
    public let description: String?
    public let url: String
    public let isPrivate: Bool
    public let updatedAt: String
    enum CodingKeys: String, CodingKey {
        case nameWithOwner = "name_with_owner", description, url
        case isPrivate = "is_private", updatedAt = "updated_at"
    }
}

public struct AddedProject: Codable, Sendable, Equatable {
    public let projectId: String
    public let rootPath: String
    public let name: String
    public let alreadyExisted: Bool
    enum CodingKeys: String, CodingKey {
        case projectId = "project_id", rootPath = "root_path", name
        case alreadyExisted = "already_existed"
    }
}

public struct ImportResult: Decodable, Sendable {
    public struct Skipped: Decodable, Sendable { public let path: String; public let reason: String }
    public let imported: [AddedProject]
    public let skipped: [Skipped]
}

public struct AgentEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    /// "core" ou "more"
    public let tier: String
    public let binary: String
    public let installed: Bool
    public let binaryPath: String?
    public let installCommand: [String]?
    public let docsUrl: String?
    public let acpInstanceId: String?
    enum CodingKeys: String, CodingKey {
        case id, label, tier, binary, installed
        case binaryPath = "binary_path", installCommand = "install_command"
        case docsUrl = "docs_url", acpInstanceId = "acp_instance_id"
    }
    public var installCommandLine: String? { installCommand?.joined(separator: " ") }
}

public struct AgentInstallResult: Codable, Sendable, Equatable {
    public let ok: Bool
    public let command: String
    public let stdout: String
    public let stderr: String
    public let installed: Bool
}

public struct AcpRegistryEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { instanceId }
    public let instanceId: String
    public let label: String
    public let binaryPath: String?
    public let enabled: Bool
    enum CodingKeys: String, CodingKey {
        case instanceId = "instance_id", label, binaryPath = "binary_path", enabled
    }
}

// ── Détail PR / issue (gh) ──

public struct ForgeLabel: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    /// Hexadécimal sans `#`, vide si inconnu.
    public let color: String
}

public struct PrReviewer: Codable, Sendable, Equatable, Identifiable {
    public var id: String { login }
    public let login: String
    /// APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED ou PENDING.
    public let state: String
    /// Relecture faite avant le dernier commit de la branche.
    public var outdated: Bool? = nil
}

public struct PrFileStat: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let additions: UInt32
    public let deletions: UInt32
}

public struct ForgeComment: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(author)|\(createdAt)|\(body.hashValue)" }
    public let author: String
    public let body: String
    public let createdAt: String
    public let url: String?
    /// Note interne d'un tracker qui en a (T3 "Internal note") ; absent sur GitHub.
    public let isInternal: Bool?
    enum CodingKeys: String, CodingKey { case author, body, url, createdAt = "created_at", isInternal = "internal" }
}

public struct ForgeTimelineEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(kind)|\(at)|\(author)|\(detail ?? "")|\(text.hashValue)" }
    /// opened, commit, comment, review, merged, closed
    public let kind: String
    public let author: String
    public let at: String
    public let text: String
    public let detail: String?
}

public struct PullRequestFullDetail: Codable, Sendable, Equatable {
    public let number: UInt64
    public let title: String
    public let state: String
    public let body: String
    public let author: String
    public let headRef: String
    public let baseRef: String
    public let url: String
    public let isDraft: Bool
    public let reviewDecision: String?
    public let additions: UInt32
    public let deletions: UInt32
    public let changedFiles: UInt32
    public let createdAt: String
    public let updatedAt: String
    public let mergedAt: String?
    public let closedAt: String?
    public let mergeable: String
    public let mergeStateStatus: String
    public let labels: [ForgeLabel]
    public let reviewers: [PrReviewer]
    public let checks: [PrCheckRun]
    public let comments: [ForgeComment]
    public let files: [PrFileStat]
    public let timeline: [ForgeTimelineEntry]
    public let checkoutCommand: String
    /// Tête affichée (headRefOid), renvoyée pour une fusion ou une mise à jour gardée.
    public let headOid: String?
    /// Fusion automatique armée (`MERGE`, `SQUASH`, `REBASE`) ; nil sinon.
    public var autoMergeMethod: String? = nil
    /// `viewerPermission` du dépôt ; nil si inconnu (l'app laisse essayer).
    public var viewerPermission: String? = nil
    /// Labels : TRIAGE et plus. Nil si inconnu.
    public var viewerCanTriage: Bool? {
        viewerPermission.map { ["ADMIN", "MAINTAIN", "WRITE", "TRIAGE"].contains($0.uppercased()) }
    }
    /// Demander une revue : WRITE et plus. Nil si inconnu.
    public var viewerCanWrite: Bool? {
        viewerPermission.map { ["ADMIN", "MAINTAIN", "WRITE"].contains($0.uppercased()) }
    }
    enum CodingKeys: String, CodingKey {
        case headOid = "head_oid"
        case autoMergeMethod = "auto_merge_method", viewerPermission = "viewer_permission"
        case number, title, state, body, author, url, additions, deletions, mergeable
        case labels, reviewers, checks, comments, files, timeline
        case headRef = "head_ref", baseRef = "base_ref", isDraft = "is_draft"
        case reviewDecision = "review_decision", changedFiles = "changed_files"
        case createdAt = "created_at", updatedAt = "updated_at"
        case mergedAt = "merged_at", closedAt = "closed_at"
        case mergeStateStatus = "merge_state_status", checkoutCommand = "checkout_command"
    }
    public var isOpen: Bool { state.uppercased() == "OPEN" }
}

public struct IssueFullDetail: Codable, Sendable, Equatable {
    public let number: UInt64
    public let title: String
    public let state: String
    public let stateReason: String?
    public let body: String
    public let author: String
    public let url: String
    public let labels: [ForgeLabel]
    public let assignees: [String]
    public let createdAt: String
    public let updatedAt: String
    public let comments: [ForgeComment]
    /// Droit de triage (labels, assignés) ; nil si inconnu.
    public let viewerCanTriage: Bool?
    /// Audiences de commentaire du tracker (`internal`, `public`) ; vide sur GitHub.
    public let commentAudiences: [String]?
    /// Le compte peut commenter (T3 `access.comment`) ; nil si inconnu.
    public var viewerCanComment: Bool? = nil
    /// Le tracker n'a pas rendu les commentaires.
    public var commentsUnavailable: Bool? = nil
    /// Commentaires plus anciens à lire par page (`fetchOlderIssueComments`).
    public var olderComments: UInt64? = nil
    /// Date de fermeture (T3 IssueRouteScreen « Closed … ago ») ; nil si ouverte.
    public var closedAt: String? = nil
    enum CodingKeys: String, CodingKey {
        case number, title, state, body, author, url, labels, assignees, comments
        case closedAt = "closed_at"
        case stateReason = "state_reason", createdAt = "created_at", updatedAt = "updated_at"
        case viewerCanTriage = "viewer_can_triage", commentAudiences = "comment_audiences"
        case viewerCanComment = "viewer_can_comment", commentsUnavailable = "comments_unavailable"
        case olderComments = "older_comments"
    }
    public var isOpen: Bool { state.uppercased() == "OPEN" }
}

/// Page de commentaires plus anciens (`/issues/{n}/comments?before=`).
public struct IssueCommentsPage: Codable, Sendable, Equatable {
    public let comments: [ForgeComment]
    public let older: UInt64
}

/// Personne assignable du dépôt (`/projects/{pid}/assignees`).
public struct ForgePerson: Codable, Sendable, Equatable, Identifiable {
    public var id: String { login }
    public let login: String
    public let name: String?
}

public struct ForgeActionOutcome: Codable, Sendable, Equatable {
    public let ok: Bool
    public let dryRun: Bool
    public let command: [String]
    public let output: String
    enum CodingKeys: String, CodingKey { case ok, command, output, dryRun = "dry_run" }
}

/// Commentaire de ligne en attente, envoyé avec la revue (`comments[]` de l'API GitHub).
public struct ForgeReviewComment: Sendable, Equatable, Hashable {
    public var path: String
    public var line: UInt32
    /// `RIGHT` (ajout ou contexte) | `LEFT` (ligne supprimée).
    public var side: String
    public var body: String
    public init(path: String, line: UInt32, side: String = "RIGHT", body: String) {
        self.path = path; self.line = line; self.side = side; self.body = body
    }
    var payload: [String: Any] { ["path": path, "line": line, "side": side, "body": body] }
}

/// Page de fichiers modifiés (T3 « Load more files » : pages de 30 quand le diff complet est trop gros).
public struct PullRequestDiffPage: Decodable, Sendable, Equatable {
    public let files: [DiffFile]
    public let nextPage: UInt32?
    enum CodingKeys: String, CodingKey { case files, nextPage = "next_page" }
}

/// Actions d'écriture `gh` exposées par le daemon (le numéro vient de l'URL).
public enum ForgeAction: Sendable, Equatable {
    /// `expectedHeadSha` : tête affichée (headRefOid). Obligatoire côté daemon : absente ou
    /// périmée, la fusion est refusée (409 « The pull request changed. Refresh before merging. »).
    case prMerge(method: String, deleteBranch: Bool = false, expectedHeadSha: String?)
    case prClose(comment: String? = nil)
    case prReopen
    case prReady
    case prConvertToDraft
    case prComment(body: String)
    /// `event` : comment, approve, request_changes. `comments` : brouillons de commentaires de
    /// ligne envoyés avec la revue (un seul appel REST, comme T3) ; `expectedHeadSha` : tête relue.
    case prReview(event: String, body: String, comments: [ForgeReviewComment] = [], expectedHeadSha: String? = nil)
    case prEditTitle(String)
    case prCheckout
    case prApproveWorkflow(runId: UInt64)
    /// `reason` : completed, not planned.
    case issueClose(reason: String? = nil)
    case issueReopen
    case issueComment(body: String, internal: Bool = false)
    case issueEditTitle(String)
    case issueEditLabels(add: [String], remove: [String])
    case prEditBody(String)
    case prAutoMerge(method: String, enable: Bool)
    /// Même garde que la fusion (mutation `updatePullRequestBranch` avec `expectedHeadOid`).
    case prUpdateBranch(rebase: Bool, expectedHeadSha: String?)
    case prEditMeta(addLabels: [String], removeLabels: [String], addReviewers: [String])
    /// T3 « take back the review request » (`--remove-reviewer`).
    case prRemoveReviewers([String])
    case issueEditBody(String)
    case issueEditAssignees(add: [String], remove: [String])
    /// T3 "Allow edits from maintainers".
    case prMaintainerEdits(allow: Bool)
    /// T3 "Revert changes" (PR fusionnée).
    case prRevert
    /// T3 "Delete branch" (branche de tête distante).
    case prDeleteBranch(String)

    public var isPullRequest: Bool {
        switch self {
        case .issueClose, .issueReopen, .issueComment, .issueEditTitle, .issueEditLabels, .issueEditBody, .issueEditAssignees: false
        default: true
        }
    }

    var payload: [String: Any] {
        switch self {
        case let .prMerge(method, deleteBranch, head): ["action": "pr_merge", "method": method, "delete_branch": deleteBranch, "expected_head_sha": head ?? ""]
        case let .prClose(comment): comment.map { ["action": "pr_close", "comment": $0] } ?? ["action": "pr_close"]
        case .prReopen: ["action": "pr_reopen"]
        case .prReady: ["action": "pr_ready"]
        case .prConvertToDraft: ["action": "pr_convert_to_draft"]
        case let .prComment(body): ["action": "pr_comment", "body": body]
        case let .prReview(event, body, comments, head):
            comments.isEmpty
                ? ["action": "pr_review", "event": event, "body": body]
                : ["action": "pr_review", "event": event, "body": body, "comments": comments.map(\.payload), "expected_head_sha": head ?? ""]
        case let .prEditTitle(t): ["action": "pr_edit_title", "title": t]
        case .prCheckout: ["action": "pr_checkout"]
        case let .prApproveWorkflow(runId): ["action": "pr_approve_workflow", "run_id": runId]
        case let .issueClose(reason): reason.map { ["action": "issue_close", "reason": $0] } ?? ["action": "issue_close"]
        case .issueReopen: ["action": "issue_reopen"]
        case let .issueComment(body, isInternal): isInternal ? ["action": "issue_comment", "body": body, "internal": true] : ["action": "issue_comment", "body": body]
        case let .issueEditTitle(t): ["action": "issue_edit_title", "title": t]
        case let .issueEditLabels(add, remove): ["action": "issue_edit_labels", "add": add, "remove": remove]
        case let .prEditBody(b): ["action": "pr_edit_body", "body": b]
        case let .prAutoMerge(method, enable): ["action": "pr_auto_merge", "method": method, "enable": enable]
        case let .prUpdateBranch(rebase, head): ["action": "pr_update_branch", "rebase": rebase, "expected_head_sha": head ?? ""]
        case let .prEditMeta(al, rl, ar): ["action": "pr_edit_meta", "add_labels": al, "remove_labels": rl, "add_reviewers": ar]
        case let .prRemoveReviewers(r): ["action": "pr_edit_meta", "remove_reviewers": r]
        case let .issueEditBody(b): ["action": "issue_edit_body", "body": b]
        case let .issueEditAssignees(add, remove): ["action": "issue_edit_assignees", "add": add, "remove": remove]
        case let .prMaintainerEdits(allow): ["action": "pr_maintainer_edits", "allow": allow]
        case .prRevert: ["action": "pr_revert"]
        case let .prDeleteBranch(b): ["action": "pr_delete_branch", "branch": b]
        }
    }
}

// ── Appels daemon ──

private let activitySession: URLSession = {
    let cfg = URLSessionConfiguration.default
    cfg.timeoutIntervalForRequest = 60
    // Clone et installation peuvent durer plusieurs minutes.
    cfg.timeoutIntervalForResource = 1200
    return URLSession(configuration: cfg)
}()

extension FondationStoreViewModel {
    private func activityURL(_ path: String, _ query: [URLQueryItem] = []) -> URL {
        var comps = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        return comps.url!
    }

    private func activityRequest<T: Decodable>(
        _ path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: [String: Any]? = nil,
        timeout: TimeInterval = 60
    ) async throws -> T {
        var req = URLRequest(url: activityURL(path, query))
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await DaemonClient.shared.data(for: req, via: activitySession)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
            throw ActivityAPIError(status: status, message: msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Issues de tous les projets, servies par le cache du daemon ; gardées sur l'appareil.
    public func fetchAllIssuesCached(state: String, limit: Int, fresh: Bool) async throws -> (AggregatedList<AggregatedIssue>, ForgeListCacheMeta?) {
        try await forgeListRequest("api/activity/issues",
                                   query: [.init(name: "state", value: state), .init(name: "limit", value: String(limit))],
                                   fresh: fresh, cacheKey: forgeListCacheKey("activity-issues", state: state, limit: limit))
    }

    /// Dernières issues reçues pour cet environnement, cet état et cette limite.
    public func cachedMobileIssues(state: String, limit: Int) -> AggregatedList<AggregatedIssue>? {
        ForgeListDiskCache.load(forgeListCacheKey("activity-issues", state: state, limit: limit))
    }

    /// PR de tous les projets (via `gh` côté daemon). `state` : open, closed, merged, all.
    /// La réponse est aussi gardée sur disque (`cachedAllPullRequests`).
    public func fetchAllPullRequests(state: String = "open", limit: Int = 30) async throws -> AggregatedList<AggregatedPullRequest> {
        try await activityListRequest("pull-requests", state: state, limit: limit)
    }

    /// Issues de tous les projets. `state` : open, closed, all. Gardées sur disque (`cachedAllIssues`).
    public func fetchAllIssues(state: String = "open", limit: Int = 30) async throws -> AggregatedList<AggregatedIssue> {
        try await activityListRequest("issues", state: state, limit: limit)
    }

    /// Dernière liste de PR lue pour ce démon, cet état et cette limite (premier rendu sans réseau).
    public func cachedAllPullRequests(state: String = "open", limit: Int = 30) -> CachedActivityList<AggregatedPullRequest>? {
        ActivityListCache.load(AggregatedPullRequest.self, base: baseURL, kind: "pull-requests", state: state, limit: limit)
    }

    /// Dernière liste d'issues lue pour ce démon, cet état et cette limite.
    public func cachedAllIssues(state: String = "open", limit: Int = 30) -> CachedActivityList<AggregatedIssue>? {
        ActivityListCache.load(AggregatedIssue.self, base: baseURL, kind: "issues", state: state, limit: limit)
    }

    /// Lecture d'une liste d'activité ; la réponse brute est enregistrée pour le prochain premier rendu.
    /// Une liste où tous les projets ont échoué (réseau coupé) n'écrase pas la précédente.
    private func activityListRequest<Item: Decodable & Sendable>(
        _ kind: String, state: String, limit: Int
    ) async throws -> AggregatedList<Item> {
        var req = URLRequest(url: activityURL("api/activity/\(kind)", [
            .init(name: "state", value: state), .init(name: "limit", value: String(limit)),
        ]))
        req.timeoutInterval = 90
        let (data, resp) = try await DaemonClient.shared.data(for: req, via: activitySession)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
            throw ActivityAPIError(status: status, message: msg)
        }
        let list = try JSONDecoder().decode(AggregatedList<Item>.self, from: data)
        if !list.items.isEmpty || list.errors.isEmpty {
            ActivityListCache.save(data, base: baseURL, kind: kind, state: state, limit: limit)
        }
        return list
    }

    /// Lit le détail d'une issue en fond (survol d'une ligne) ; `fetchIssueDetail` le reprendra.
    public func prefetchIssueDetail(projectId: String, number: UInt64) {
        let req = detailRequest("api/activity/projects/\(projectId)/issues/\(number)")
        ActivityDetailPrefetch.shared.prefetchIssue(projectId, number) { try await Self.decodedDetail(req) }
    }

    /// Lit le détail d'une PR en fond (survol d'une ligne) ; `fetchPullRequestDetail` le reprendra.
    public func prefetchPullRequestDetail(projectId: String, number: UInt64) {
        let req = detailRequest("api/activity/projects/\(projectId)/prs/\(number)")
        ActivityDetailPrefetch.shared.prefetchPull(projectId, number) { try await Self.decodedDetail(req) }
    }

    /// Oublie les détails préchargés (après une écriture sur une PR ou une issue).
    public func clearPrefetchedDetails() { ActivityDetailPrefetch.shared.clear() }

    private func detailRequest(_ path: String) -> URLRequest {
        var req = URLRequest(url: activityURL(path))
        req.timeoutInterval = 90
        return req
    }

    nonisolated private static func decodedDetail<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, resp) = try await DaemonClient.shared.data(for: req, via: activitySession)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
            throw ActivityAPIError(status: status, message: msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Statistiques d'utilisation sur `days` jours ; `includeAgents` ajoute les tokens Claude Code.
    /// `progress` : sans rapport en cache, le daemon répond tout de suite `pending` avec l'avancement
    /// du balayage au lieu d'attendre la fin ; redemander jusqu'à recevoir le rapport.
    public func fetchUsage(days: Int = 30, includeAgents: Bool = false, progress: Bool = false) async throws -> UsageReport {
        var query: [URLQueryItem] = [
            .init(name: "days", value: String(days)),
            .init(name: "agents", value: includeAgents ? "true" : "false"),
        ]
        if progress { query.append(.init(name: "progress", value: "true")) }
        // Jours locaux : le daemon range chaque heure dans le jour du fuseau de l'appareil
        // (un démon plus ancien ignore le paramètre et garde des jours UTC).
        query.append(.init(name: "tz", value: String(TimeZone.current.secondsFromGMT() / 60)))
        return try await activityRequest("api/usage", query: query, timeout: 120)
    }

    /// "Model prices" de la page Usage.
    public func fetchModelPrices() async throws -> [ModelPrice] {
        try await activityRequest("api/usage/prices")
    }

    /// Enregistre tous les prix ; le daemon refuse doublons, prix négatifs et boucles de renvois.
    public func saveModelPrices(_ prices: [ModelPrice]) async throws -> [ModelPrice] {
        var req = URLRequest(url: activityURL("api/usage/prices"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(prices)
        let (data, resp) = try await DaemonClient.shared.data(for: req, via: activitySession)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ActivityAPIError(status: status, message: String(data: data, encoding: .utf8) ?? "HTTP \(status)")
        }
        return try JSONDecoder().decode([ModelPrice].self, from: data)
    }

    /// "Find my projects" : historique Claude Code / Codex.
    public func discoverProjects(limit: Int = 50) async throws -> [DiscoveredProject] {
        try await activityRequest("api/sources/discover", query: [.init(name: "limit", value: String(limit))])
    }

    public func fetchGithubRepos(limit: Int = 100) async throws -> [GithubRepo] {
        try await activityRequest("api/sources/github-repos", query: [.init(name: "limit", value: String(limit))])
    }

    /// "New project" : `parent/name` + `git init`, puis enregistrement du projet.
    @discardableResult
    public func createNewProject(parent: String, name: String) async throws -> AddedProject {
        let r: AddedProject = try await activityRequest("api/sources/new-project", method: "POST", body: ["parent": parent, "name": name])
        await refreshShell()
        return r
    }

    /// "Git URL" / "GitHub repository" : clone dans `parent` (nom déduit de l'URL si `name` est nil).
    @discardableResult
    public func cloneProject(url: String, parent: String, name: String? = nil) async throws -> AddedProject {
        var body: [String: Any] = ["url": url, "parent": parent]
        if let name, !name.isEmpty { body["name"] = name }
        let r: AddedProject = try await activityRequest("api/sources/clone", method: "POST", body: body, timeout: 900)
        await refreshShell()
        return r
    }

    /// "Local folder".
    @discardableResult
    public func addLocalFolder(path: String, name: String? = nil) async throws -> AddedProject {
        var body: [String: Any] = ["path": path]
        if let name, !name.isEmpty { body["name"] = name }
        let r: AddedProject = try await activityRequest("api/sources/local", method: "POST", body: body)
        await refreshShell()
        return r
    }

    /// Import groupé depuis l'onboarding.
    @discardableResult
    public func importProjects(paths: [String]) async throws -> ImportResult {
        let r: ImportResult = try await activityRequest("api/sources/import", method: "POST", body: ["paths": paths])
        await refreshShell()
        return r
    }

    public func fetchAgentCatalog() async throws -> [AgentEntry] {
        try await activityRequest("api/agents/catalog")
    }

    /// Installe un agent. Le daemon refuse sans `confirmed == true` : l'UI doit avoir demandé confirmation.
    public func installAgent(id: String, confirmed: Bool) async throws -> AgentInstallResult {
        let r: AgentInstallResult = try await activityRequest(
            "api/agents/\(id)/install", method: "POST", body: ["confirm": confirmed], timeout: 960
        )
        await refreshProviders()
        return r
    }

    /// "Turn on" : active l'instance ACP de l'agent.
    public func enableAgent(id: String) async throws {
        struct Ack: Decodable { let enabled: String }
        let _: Ack = try await activityRequest("api/agents/\(id)/enable", method: "POST", body: [:])
        await refreshProviders()
    }

    public func fetchAcpRegistryEntries() async throws -> [AcpRegistryEntry] {
        try await activityRequest("api/providers/acp-registry")
    }
    // ── Détail PR / issue ──

    public func fetchPullRequestDetail(projectId: String, number: UInt64) async throws -> PullRequestFullDetail {
        // Préchargé au survol de la ligne il y a moins de 45 s : servi une seule fois.
        if let pre = ActivityDetailPrefetch.shared.takePull(projectId, number), let d = try? await pre.value { return d }
        return try await activityRequest("api/activity/projects/\(projectId)/prs/\(number)", timeout: 90)
    }

    public func fetchPullRequestDiff(projectId: String, number: UInt64) async throws -> [DiffFile] {
        try await activityRequest("api/activity/projects/\(projectId)/prs/\(number)/diff", timeout: 90)
    }

    /// `page == nil` : diff complet s'il tient, sinon page 1 ; sinon cette page (30 fichiers).
    public func fetchPullRequestDiffPage(projectId: String, number: UInt64, page: UInt32?) async throws -> PullRequestDiffPage {
        try await activityRequest("api/activity/projects/\(projectId)/prs/\(number)/diff-page",
                                  query: page.map { [URLQueryItem(name: "page", value: String($0))] } ?? [], timeout: 90)
    }

    public func fetchIssueDetail(projectId: String, number: UInt64) async throws -> IssueFullDetail {
        if let pre = ActivityDetailPrefetch.shared.takeIssue(projectId, number), let d = try? await pre.value { return d }
        return try await activityRequest("api/activity/projects/\(projectId)/issues/\(number)", timeout: 90)
    }

    /// Étiquettes du dépôt (sélecteur "Change labels").
    public func fetchRepoLabels(projectId: String) async throws -> [ForgeLabel] {
        try await activityRequest("api/activity/projects/\(projectId)/labels", timeout: 90)
    }

    /// Personnes assignables (IssueAssigneesScreen).
    public func fetchAssignableUsers(projectId: String) async throws -> [ForgePerson] {
        try await activityRequest("api/activity/projects/\(projectId)/assignees", timeout: 90)
    }

    /// Commentaires d'avant les `before` derniers déjà affichés ("Load older comments").
    public func fetchOlderIssueComments(projectId: String, number: UInt64, before: Int) async throws -> IssueCommentsPage {
        try await activityRequest("api/activity/projects/\(projectId)/issues/\(number)/comments",
                                  query: [URLQueryItem(name: "before", value: String(before))], timeout: 90)
    }

    /// Lance une action `gh`. Le daemon refuse sans `confirmed == true` : l'UI doit avoir confirmé.
    /// `dryRun` renvoie la commande sans rien lancer.
    @discardableResult
    public func performForgeAction(
        projectId: String, number: UInt64, _ action: ForgeAction, confirmed: Bool, dryRun: Bool = false
    ) async throws -> ForgeActionOutcome {
        var body = action.payload
        body["confirm"] = confirmed
        body["dry_run"] = dryRun
        let kind = action.isPullRequest ? "prs" : "issues"
        // Un détail préchargé avant l'écriture ne doit plus servir.
        ActivityDetailPrefetch.shared.clear()
        return try await activityRequest(
            "api/activity/projects/\(projectId)/\(kind)/\(number)/action", method: "POST", body: body, timeout: 240
        )
    }
}

// MARK: - Carte Thread details : automatisations (Pause / Resume)

extension FondationStoreViewModel {
    /// Pause / Resume d'une tâche planifiée (bloc Automations de la carte T3).
    public func setScheduleEnabled(_ task: ScheduledTask, enabled: Bool) async {
        var t = task
        t.enabled = enabled
        await upsertSchedule(t)
    }
}
