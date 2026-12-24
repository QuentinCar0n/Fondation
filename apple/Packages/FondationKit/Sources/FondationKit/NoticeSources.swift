import Foundation

// Sources of notices shared by the Mac and iOS apps: they turn state changes into `NoticeDraft`s
// and tell which open notices cleared. Pure value types, covered by NoticeModelTests.

// MARK: - Threads

/// The part of a thread the watcher reads (built from `ThreadSummary`, or directly in tests).
public struct NoticeThreadState: Equatable, Sendable {
    public var id: String
    public var projectId: String?
    public var title: String
    public var kind: String
    public var runId: String?
    public var pendingApprovals: UInt32
    public var pendingRequestKind: String?
    public var message: String?
    public var durationMs: UInt64?
    /// Side chats and subagents notify through their parent's banners, not on their own.
    public var isChild: Bool
    /// The chat this one works for.
    public var parentThreadId: String?
    /// The last request ended with nobody answering it.
    public var requestExpired: Bool
    /// Paused on a usage limit: when it resets.
    public var limitResetAt: Date?
    /// The last event of the chat.
    public var lastSeq: UInt64

    public init(id: String, projectId: String? = nil, title: String, kind: String, runId: String? = nil,
                pendingApprovals: UInt32 = 0, pendingRequestKind: String? = nil, message: String? = nil,
                durationMs: UInt64? = nil, isChild: Bool = false, requestExpired: Bool = false, limitResetAt: Date? = nil,
                lastSeq: UInt64 = 0, parentThreadId: String? = nil) {
        self.id = id
        self.parentThreadId = parentThreadId
        self.projectId = projectId
        self.title = title
        self.kind = kind
        self.runId = runId
        self.pendingApprovals = pendingApprovals
        self.pendingRequestKind = pendingRequestKind
        self.message = message
        self.durationMs = durationMs
        self.isChild = isChild
        self.requestExpired = requestExpired
        self.limitResetAt = limitResetAt
        self.lastSeq = lastSeq
    }

    public init(_ t: ThreadSummary) {
        self.init(id: t.id, projectId: t.projectId, title: t.title, kind: t.runState.kind, runId: t.runState.runId,
                  pendingApprovals: t.pendingApprovals, pendingRequestKind: t.pendingRequestKind,
                  message: t.runState.message, durationMs: t.runState.durationMs,
                  isChild: t.parentThreadId != nil && t.isSideChat != true, requestExpired: t.requestExpired == true,
                  limitResetAt: t.runState.resetAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }, lastSeq: t.lastSeq,
                  parentThreadId: t.parentThreadId)
    }

    static let workingKinds: Set<String> = ["starting", "running", "compacting", "awaiting_checkpoint"]
    var isWorking: Bool { Self.workingKinds.contains(kind) }
    var isAwaiting: Bool { kind == "awaiting_input" || kind == "awaiting_approval" }
    var isFailed: Bool { kind == "failed" || kind == "errored" }
}

/// Keys used for thread notices: one per thread and kind, so repeats coalesce.
public enum NoticeKeys {
    public static func attention(_ thread: String) -> String { "attention:\(thread)" }
    public static func finished(_ thread: String) -> String { "finished:\(thread)" }
    public static func failed(_ thread: String) -> String { "failed:\(thread)" }
    public static func limit(_ thread: String) -> String { "limit:\(thread)" }
    public static func pullRequest(_ repo: String, _ number: UInt64) -> String { "pr:\(repo)#\(number)" }
    public static func host(_ kind: String) -> String { "host:\(kind)" }
}

/// Compares successive thread lists and reports what to notify and what cleared.
public struct NoticeThreadWatcher: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public var drafts: [NoticeDraft]
        /// Keys whose condition cleared (approval answered, thread running again).
        public var resolved: [String]
    }

    private var last: [String: String]
    /// Open requests per thread: a card can open without a change of the run state, and a turn can ask twice.
    private var waiting: [String: UInt32] = [:]
    private var primed: Bool

    /// - Parameter last: kinds from a previous run (kept across launches on iOS), or empty.
    public init(last: [String: String] = [:]) {
        self.last = last
        self.primed = !last.isEmpty
    }

    public var kinds: [String: String] { last }

    public mutating func update(_ threads: [NoticeThreadState]) -> Change {
        var drafts: [NoticeDraft] = []
        var resolved: [String] = []
        let first = !primed
        primed = true
        for t in threads {
            let before = last[t.id]
            let known = waiting[t.id]
            last[t.id] = t.kind
            waiting[t.id] = t.pendingApprovals
            guard !first else { continue }
            guard let before else {
                // A thread first seen already waiting (it started and asked between two lists, or
                // left the list and came back asking): the user is needed all the same. Other
                // states of an unknown thread may be old news and stay quiet.
                if t.isAwaiting, let d = Self.draft(before: "", after: t) { drafts.append(d) }
                continue
            }
            let asksMore = known.map { t.pendingApprovals > $0 } ?? false
            let waited = before == "awaiting_input" || before == "awaiting_approval" || (known ?? 0) > 0
            // Nothing waits any more: the open request notice clears.
            if waited, !t.isAwaiting, t.pendingApprovals == 0 { resolved.append(NoticeKeys.attention(t.id)) }
            if asksMore, !(t.isAwaiting && before != t.kind) { drafts.append(Self.asking(t)) }
            guard before != t.kind else { continue }
            if before == "paused_usage_limit" { resolved.append(NoticeKeys.limit(t.id)) }
            // Running again: an earlier failure is old news.
            if t.isWorking { resolved.append(NoticeKeys.failed(t.id)) }
            if let d = Self.draft(before: before, after: t) { drafts.append(d) }
        }
        let live = Set(threads.map(\.id))
        // A thread that left the list while waiting (archived, deleted, a deleted bot's home
        // thread) waits for nobody any more: its request notice clears, or the bell counted it
        // forever. Kinds kept across launches catch it on the next start too.
        for (id, kind) in last.sorted(by: { $0.key < $1.key })
        where !live.contains(id) && (kind == "awaiting_input" || kind == "awaiting_approval") {
            resolved.append(NoticeKeys.attention(id))
        }
        last = last.filter { live.contains($0.key) }
        waiting = waiting.filter { live.contains($0.key) }
        return Change(drafts: drafts, resolved: resolved)
    }

    /// Open request notices (approval, question) whose thread no longer waits: answered on another
    /// device, answered while the app was closed, or the thread left the list. The watcher only sees
    /// transitions, so a request kept in the saved history from an earlier launch (the Mac primes its
    /// watcher from the current list) stayed open and the bell counted it forever ("16 waiting").
    public static func staleAttention(open records: [NoticeRecord], threads: [NoticeThreadState]) -> [String] {
        let waiting = Set(threads.filter { $0.isAwaiting || $0.pendingApprovals > 0 }.map(\.id))
        return records.compactMap { r in
            guard r.category.staysOpen, !r.resolved, r.key.hasPrefix("attention:") else { return nil }
            let thread = r.threadId ?? String(r.key.dropFirst("attention:".count))
            return waiting.contains(thread) ? nil : r.key
        }
    }

    static func title(_ t: NoticeThreadState) -> String { t.title.isEmpty ? "Untitled chat" : t.title }

    /// `notifications` statuses: approval or input needed, usage limit, failed, completed.
    public static func draft(before: String, after t: NoticeThreadState) -> NoticeDraft? {
        // A subagent or side chat speaks up only when it waits for the user.
        if t.isChild && !t.isAwaiting { return nil }
        let title = title(t)
        let occurrence = "\(t.kind):\(t.runId ?? "")"
        if t.isAwaiting { return asking(t) }
        if t.kind == "paused_usage_limit" {
            return NoticeDraft(key: NoticeKeys.limit(t.id), occurrence: occurrence, category: .limit, title: title,
                               body: UsageLimitPlan.notice(resetAt: t.limitResetAt), threadId: t.id, projectId: t.projectId)
        }
        if t.isFailed {
            let msg = t.message?.trimmingCharacters(in: .whitespacesAndNewlines)
            return NoticeDraft(key: NoticeKeys.failed(t.id), occurrence: occurrence, category: .failed, title: title,
                               body: (msg?.isEmpty == false) ? "Failed: \(msg!)" : "Failed",
                               threadId: t.id, projectId: t.projectId)
        }
        let wasWorking = NoticeThreadState.workingKinds.contains(before) || before == "awaiting_input" || before == "awaiting_approval"
        if wasWorking, ["idle", "completed", "settled", "interrupted"].contains(t.kind) {
            if t.kind == "interrupted" { return nil } // the user stopped it: nothing to tell
            // The lists say "Expired" for this chat: the notice does not call it finished.
            if t.requestExpired {
                return NoticeDraft(key: NoticeKeys.finished(t.id), occurrence: occurrence, category: .expired,
                                   title: title, body: "Request expired", threadId: t.id, projectId: t.projectId)
            }
            return NoticeDraft(key: NoticeKeys.finished(t.id), occurrence: occurrence, category: .turnFinished,
                               title: title, body: t.durationMs.map { "Finished in \(duration($0))" } ?? "Finished",
                               threadId: t.id, projectId: t.projectId)
        }
        return nil
    }

    /// A request that opened. Its place in the chat is part of the occurrence, so two requests of
    /// the same turn are two events.
    static func asking(_ t: NoticeThreadState) -> NoticeDraft {
        let approval = t.kind == "awaiting_approval" || (t.pendingApprovals > 0 && t.pendingRequestKind != "user_input")
        return NoticeDraft(key: NoticeKeys.attention(t.id), occurrence: "\(t.kind):\(t.runId ?? ""):\(t.pendingApprovals):\(t.lastSeq)",
                           category: approval ? .approval : .question, title: title(t),
                           body: approval ? "Needs your approval" : "Needs your answer",
                           threadId: t.id, projectId: t.projectId, parentThreadId: t.isChild ? t.parentThreadId : nil)
    }

    public static func duration(_ ms: UInt64) -> String {
        let s = Int(ms / 1000)
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m \(s % 60)s" : "\(s / 3600)h \((s % 3600) / 60)m"
    }
}

// MARK: - Pull requests

/// The part of a pull request the watcher reads.
public struct NoticePullRequestState: Equatable, Sendable {
    public var repository: String
    public var number: UInt64
    public var title: String
    public var projectId: String?
    public var state: String
    public var checksState: String?
    public var reviewDecision: String?
    public var mine: Bool
    public var reviewRequested: Bool

    public init(repository: String, number: UInt64, title: String, projectId: String? = nil, state: String,
                checksState: String?, reviewDecision: String?, mine: Bool, reviewRequested: Bool) {
        self.repository = repository
        self.number = number
        self.title = title
        self.projectId = projectId
        self.state = state
        self.checksState = checksState
        self.reviewDecision = reviewDecision
        self.mine = mine
        self.reviewRequested = reviewRequested
    }

    public init(_ p: MobilePullRequest, viewer: String?) {
        self.init(repository: p.repository, number: p.number, title: p.title, projectId: p.projectId, state: p.state,
                  checksState: p.checksState, reviewDecision: p.reviewDecision,
                  mine: viewer != nil && p.author == viewer, reviewRequested: p.viewerReviewRequested)
    }
}

/// Reports CI and review changes on the user's pull requests. The first list is a baseline.
public struct NoticePullRequestWatcher: Equatable, Sendable {
    private var last: [String: NoticePullRequestState] = [:]
    private var primed = false

    public init() {}

    /// Unread pull request notices whose pull request is not in the open list.
    static func unlisted(_ records: [NoticeRecord], open: [NoticePullRequestState]) -> [(key: String, projectId: String, number: UInt64)] {
        let listed = Set(open.map { NoticeKeys.pullRequest($0.repository, $0.number) })
        return records.compactMap { r in
            guard r.category == .pullRequest, !r.read, !listed.contains(r.key), let project = r.projectId,
                  let number = r.key.split(separator: "#").last.flatMap({ UInt64($0) }) else { return nil }
            return (r.key, project, number)
        }
    }

    public mutating func update(_ prs: [NoticePullRequestState]) -> [NoticeDraft] {
        defer { primed = true }
        var out: [NoticeDraft] = []
        var next: [String: NoticePullRequestState] = [:]
        for p in prs {
            let key = NoticeKeys.pullRequest(p.repository, p.number)
            next[key] = p
            guard primed else { continue }
            let old = last[key]
            let label = "#\(p.number) \(p.title)"
            if p.mine {
                if p.checksState != old?.checksState, old != nil {
                    switch p.checksState {
                    case "failing"?:
                        out.append(NoticeDraft(key: key, occurrence: "checks:failing", category: .pullRequest,
                                               priority: .high, title: label, body: "Checks failed", projectId: p.projectId))
                    case "passing"? where old?.checksState == "pending":
                        out.append(NoticeDraft(key: key, occurrence: "checks:passing", category: .pullRequest,
                                               title: label, body: "Checks passed", projectId: p.projectId))
                    default: break
                    }
                }
                if p.reviewDecision != old?.reviewDecision, old != nil {
                    switch p.reviewDecision {
                    case "approved"?:
                        out.append(NoticeDraft(key: key, occurrence: "review:approved", category: .pullRequest,
                                               title: label, body: "Approved", projectId: p.projectId))
                    case "changes-requested"?:
                        out.append(NoticeDraft(key: key, occurrence: "review:changes", category: .pullRequest,
                                               title: label, body: "Changes requested", projectId: p.projectId))
                    default: break
                    }
                }
            }
            if p.reviewRequested, old?.reviewRequested != true {
                out.append(NoticeDraft(key: key, occurrence: "review:requested", category: .pullRequest,
                                       title: label, body: "Your review is requested", projectId: p.projectId))
            }
        }
        last = next
        return out
    }
}
