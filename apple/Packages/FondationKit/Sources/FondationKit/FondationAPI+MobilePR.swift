import Foundation

// Écrans PR iOS : liste et détail au format des contrats (`/api/mobile/...`, module
// `mobile_pr.rs`), plus les fils de revue, réactions et métadonnées de commentaires (`pr_code.rs`)
// que le Mac lit déjà. Les écritures passent par `performForgeAction` (confirmées dans l'UI).

public struct MobilePRLabel: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    /// Hexadécimal sans `#`.
    public let color: String?
    public init(name: String, color: String?) { self.name = name; self.color = color }
}

public struct MobilePRStackMembership: Codable, Sendable, Equatable, Hashable {
    public let number: UInt64
    public let position: Int
    public let size: Int
    public let base: String
}

/// `PullRequestListEntry`.
public struct MobilePullRequest: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: String { "\(projectId)#\(number)" }
    public let projectId: String
    public let projectTitle: String
    public let host: String
    public let repository: String
    public let number: UInt64
    public let title: String
    public let url: String
    public let author: String?
    public let headBranch: String
    public let baseBranch: String
    /// open | closed | merged
    public let state: String
    public let isDraft: Bool
    /// mergeable | conflicting | unknown
    public let mergeability: String
    public let additions: UInt32
    public let deletions: UInt32
    public let createdAt: String
    public let updatedAt: String
    public let viewerReviewRequested: Bool
    public let labels: [MobilePRLabel]
    /// approved | changes-requested | review-required
    public let reviewDecision: String?
    /// passing | failing | pending
    public let checksState: String?
    public let visibility: String?
    public let stack: MobilePRStackMembership?
    enum CodingKeys: String, CodingKey {
        case host, repository, number, title, url, author, state, mergeability, additions, deletions, labels, visibility, stack
        case projectId = "project_id", projectTitle = "project_title"
        case headBranch = "head_branch", baseBranch = "base_branch", isDraft = "is_draft"
        case createdAt = "created_at", updatedAt = "updated_at"
        case viewerReviewRequested = "viewer_review_requested"
        case reviewDecision = "review_decision", checksState = "checks_state"
    }
}

public struct MobilePRListError: Codable, Sendable, Equatable, Hashable {
    public let projectId: String
    public let projectTitle: String
    public let message: String
    enum CodingKeys: String, CodingKey { case message, projectId = "project_id", projectTitle = "project_title" }
}

public struct MobilePullRequestList: Codable, Sendable, Equatable {
    public let items: [MobilePullRequest]
    public let errors: [MobilePRListError]
    public let ghAvailable: Bool
    public let viewer: String?
    public let hasMore: Bool
    enum CodingKeys: String, CodingKey {
        case items, errors, viewer
        case ghAvailable = "gh_available", hasMore = "has_more"
    }
}

/// `PullRequestCheck`.
public struct MobilePRCheck: Codable, Sendable, Equatable, Hashable {
    public let name: String
    /// pending | action-required | success | failure | skipped | neutral | cancelled
    public let status: String
    public let description: String?
    public let url: String?
}

public struct MobilePRStackLayer: Codable, Sendable, Equatable, Hashable {
    public let number: UInt64
    public let title: String?
    public let isDraft: Bool
    public let headBranch: String
    public let state: String
    enum CodingKeys: String, CodingKey { case number, title, state, isDraft = "is_draft", headBranch = "head_branch" }
}

public struct MobilePRStack: Codable, Sendable, Equatable, Hashable {
    public let base: String
    public let layers: [MobilePRStackLayer]
}

/// `PullRequestDetail` : le détail Mac (`PullRequestFullDetail`) plus les champs.
public struct MobilePullRequestDetail: Decodable, Sendable, Equatable {
    public let base: PullRequestFullDetail
    public let projectId: String
    public let host: String
    public let repository: String
    public let mergeability: String
    public let checks: [MobilePRCheck]
    public let stack: MobilePRStack?
    public let viewer: String?
    public let visibility: String?
    public let headSha: String?
    public let maintainerCanModify: Bool?
    public let autoMergeEnabled: Bool?
    public let autoMergeMethod: String?
    public let mergeQueuePosition: Int?
    public let workflowApprovalsRequired: Int
    public let labelColors: [String: String]
    /// Erreur de la recherche de pile (« Couldn't check stack membership »).
    public let stackError: String?

    enum Keys: String, CodingKey {
        case host, repository, mergeability, stack, viewer, visibility
        case projectId = "project_id", checks = "mobile_checks", legacyChecks = "t3_checks", headSha = "head_sha"
        case maintainerCanModify = "maintainer_can_modify", autoMergeEnabled = "auto_merge_enabled"
        case autoMergeMethod = "auto_merge_method", mergeQueuePosition = "merge_queue_position"
        case workflowApprovalsRequired = "workflow_approvals_required", labelColors = "label_colors"
        case stackError = "stack_error"
    }

    public init(from decoder: Decoder) throws {
        base = try PullRequestFullDetail(from: decoder)
        let c = try decoder.container(keyedBy: Keys.self)
        projectId = try c.decode(String.self, forKey: .projectId)
        host = try c.decode(String.self, forKey: .host)
        repository = try c.decode(String.self, forKey: .repository)
        mergeability = try c.decode(String.self, forKey: .mergeability)
        checks = try c.decodeIfPresent([MobilePRCheck].self, forKey: .checks)
            ?? c.decode([MobilePRCheck].self, forKey: .legacyChecks)
        stack = try c.decodeIfPresent(MobilePRStack.self, forKey: .stack)
        viewer = try c.decodeIfPresent(String.self, forKey: .viewer)
        visibility = try c.decodeIfPresent(String.self, forKey: .visibility)
        headSha = try c.decodeIfPresent(String.self, forKey: .headSha)
        maintainerCanModify = try c.decodeIfPresent(Bool.self, forKey: .maintainerCanModify)
        autoMergeEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoMergeEnabled)
        autoMergeMethod = try c.decodeIfPresent(String.self, forKey: .autoMergeMethod)
        mergeQueuePosition = try c.decodeIfPresent(Int.self, forKey: .mergeQueuePosition)
        workflowApprovalsRequired = (try? c.decode(Int.self, forKey: .workflowApprovalsRequired)) ?? 0
        labelColors = (try? c.decode([String: String].self, forKey: .labelColors)) ?? [:]
        stackError = try c.decodeIfPresent(String.self, forKey: .stackError)
    }

    /// open | closed | merged.
    public var state: String {
        switch base.state.uppercased() { case "MERGED": "merged"; case "CLOSED": "closed"; default: "open" }
    }
    public var labels: [MobilePRLabel] { base.labels.map { MobilePRLabel(name: $0.name, color: $0.color.isEmpty ? labelColors[$0.name] : $0.color) } }
}

public struct MobileReviewComment: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let databaseId: UInt64?
    public let author: String
    public let body: String
    public let createdAt: String
    public let url: String
    enum CodingKeys: String, CodingKey { case id, author, body, url, databaseId = "database_id", createdAt = "created_at" }
}

public struct MobileReviewThread: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let resolved: Bool
    public let outdated: Bool
    public let path: String
    public let line: UInt64?
    public let side: String
    public let totalComments: UInt64
    public let comments: [MobileReviewComment]
    enum CodingKeys: String, CodingKey { case id, resolved, outdated, path, line, side, comments, totalComments = "total_comments" }
}

public struct MobileCommentMeta: Codable, Sendable, Equatable, Hashable {
    public let url: String
    public let commentId: UInt64?
    public let author: String
    public let createdAt: String
    public let minimized: Bool
    public let reason: String?
    enum CodingKeys: String, CodingKey { case url, author, minimized, reason, commentId = "comment_id", createdAt = "created_at" }
}

public struct MobilePRCommentMeta: Codable, Sendable, Equatable {
    public let viewer: String?
    public let comments: [MobileCommentMeta]
    /// Reactions on the pull request description, by name (`thumbs-up`...). Nil from an older daemon.
    public let reactions: [String: Int]?
}

/// `PullRequestReviewerCandidate` (personne ou équipe).
public struct MobileReviewerCandidate: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let login: String
    public let name: String?
    public let kind: String
    public init(id: String, login: String, name: String?, kind: String) { self.id = id; self.login = login; self.name = name; self.kind = kind }
}

public struct MobileReviewerCandidates: Codable, Sendable, Equatable {
    public let listCandidates: Bool
    public let candidates: [MobileReviewerCandidate]
    enum CodingKeys: String, CodingKey { case listCandidates = "list_candidates", candidates }
}

private let mobilePRSession: URLSession = {
    let cfg = URLSessionConfiguration.default
    cfg.timeoutIntervalForRequest = 90
    return URLSession(configuration: cfg)
}()

extension FondationStoreViewModel {
    private func mobilePRRequest<T: Decodable>(
        _ path: String, method: String = "GET", query: [URLQueryItem] = [], body: [String: Any]? = nil
    ) async throws -> T {
        var comps = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await DaemonClient.shared.data(for: req, via: mobilePRSession)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
            throw ActivityAPIError(status: status, message: msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Liste : `state` = open | closed | merged | all.
    public func fetchMobilePullRequests(state: String = "open", limit: Int = 30) async throws -> MobilePullRequestList {
        try await mobilePRRequest("api/mobile/pull-requests", query: [.init(name: "state", value: state), .init(name: "limit", value: String(limit))])
    }

    /// Liste servie par le cache du daemon ; `fresh` attend une lecture récente. La réponse
    /// est gardée sur l'appareil (`cachedMobilePullRequests`).
    public func fetchMobilePullRequestsCached(state: String, limit: Int, fresh: Bool) async throws -> (MobilePullRequestList, ForgeListCacheMeta?) {
        try await forgeListRequest("api/mobile/pull-requests",
                                   query: [.init(name: "state", value: state), .init(name: "limit", value: String(limit))],
                                   fresh: fresh, cacheKey: forgeListCacheKey("mobile-prs", state: state, limit: limit))
    }

    /// Dernière liste reçue pour cet environnement, cet état et cette limite (premier affichage).
    public func cachedMobilePullRequests(state: String, limit: Int) -> MobilePullRequestList? {
        ForgeListDiskCache.load(forgeListCacheKey("mobile-prs", state: state, limit: limit))
    }

    public func fetchMobilePullRequestDetail(projectId: String, number: UInt64, fresh: Bool = false) async throws -> MobilePullRequestDetail {
        try await mobilePRRequest("api/mobile/projects/\(projectId)/prs/\(number)", query: fresh ? [.init(name: "fresh", value: "true")] : [])
    }

    public func setMobilePullRequestReviewers(projectId: String, number: UInt64, add: [String], remove: [String]) async throws {
        let _: [String: Bool] = try await mobilePRRequest(
            "api/mobile/projects/\(projectId)/prs/\(number)/reviewers", method: "POST", body: ["add": add, "remove": remove, "confirm": true])
    }

    public func fetchMobileReviewerCandidates(projectId: String, number: UInt64) async throws -> MobileReviewerCandidates {
        try await mobilePRRequest("api/mobile/projects/\(projectId)/prs/\(number)/reviewer-candidates")
    }

    /// Auteurs trouvés sur l'hôte des dépôts (filtre Author).
    public func searchMobilePRAuthors(query: String) async throws -> [String] {
        try await mobilePRRequest("api/mobile/authors", query: [.init(name: "q", value: query)])
    }

    /// « Remove from queue ».
    public func dequeueMobilePullRequest(projectId: String, number: UInt64) async throws {
        let _: [String: Bool] = try await mobilePRRequest("api/mobile/projects/\(projectId)/prs/\(number)/dequeue", method: "POST", body: ["confirm": true])
    }

    public func fetchMobileReviewThreads(projectId: String, number: UInt64, comments: Int = 20) async throws -> [MobileReviewThread] {
        try await mobilePRRequest("api/activity/projects/\(projectId)/prs/\(number)/review-threads", query: [.init(name: "comments", value: String(comments))])
    }

    /// `action` : reply | resolve | unresolve.
    public func mobileReviewThreadAction(projectId: String, thread: String, action: String, body: String = "") async throws {
        let _: [String: Bool] = try await mobilePRRequest(
            "api/activity/projects/\(projectId)/review-threads/\(thread)/action", method: "POST",
            body: ["action": action, "body": body, "confirmed": true])
    }

    public func fetchMobileCommentMeta(projectId: String, number: UInt64) async throws -> MobilePRCommentMeta {
        try await mobilePRRequest("api/activity/projects/\(projectId)/prs/\(number)/comment-meta")
    }

    /// Réaction (`thumbs-up`, `heart`…) sur un commentaire de conversation.
    public func mobileReact(projectId: String, commentId: UInt64, reaction: String) async throws {
        let _: [String: Bool] = try await mobilePRRequest(
            "api/activity/projects/\(projectId)/comments/\(commentId)/reactions", method: "POST",
            body: ["reaction": reaction, "confirmed": true])
    }

    /// Réaction sur la description de la PR elle-même, jamais sur un commentaire de la conversation.
    public func mobileReactPullRequest(projectId: String, number: UInt64, reaction: String) async throws {
        let _: [String: Bool] = try await mobilePRRequest(
            "api/activity/projects/\(projectId)/prs/\(number)/reactions", method: "POST",
            body: ["reaction": reaction, "confirmed": true])
    }

    public func mobileEditComment(projectId: String, commentId: UInt64, body: String) async throws {
        let _: [String: Bool] = try await mobilePRRequest(
            "api/activity/projects/\(projectId)/comments/\(commentId)/edit", method: "POST", body: ["body": body, "confirmed": true])
    }

    public func mobileEditReviewComment(projectId: String, commentId: UInt64, body: String) async throws {
        let _: [String: Bool] = try await mobilePRRequest(
            "api/activity/projects/\(projectId)/review-comments/\(commentId)/edit", method: "POST", body: ["body": body, "confirmed": true])
    }
}
