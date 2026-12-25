import Foundation

// Automations (docs/automations/SPEC.md): models mirrored from `crates/fondation-automations`.
// JSON keys are snake_case except the trigger (camelCase, like scheduled task options). Status
// values stay strings with typed accessors, so a newer daemon never breaks an older app.

public struct AutomationTemplateInfo: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let summary: String
    public let meta: String
    public let glyph: String
    public let tint: [String]
    public let available: Bool

    public init(id: String, name: String, summary: String, meta: String, glyph: String, tint: [String], available: Bool) {
        self.id = id; self.name = name; self.summary = summary; self.meta = meta
        self.glyph = glyph; self.tint = tint; self.available = available
    }
}

public enum AutomationScope: Codable, Hashable, Sendable {
    case all
    case projects([String])

    private enum Keys: String, CodingKey { case kind, project_ids }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let kind = (try? c.decode(String.self, forKey: .kind)) ?? "all"
        if kind == "projects" {
            self = .projects((try? c.decode([String].self, forKey: .project_ids)) ?? [])
        } else {
            self = .all
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .all: try c.encode("all", forKey: .kind)
        case .projects(let ids):
            try c.encode("projects", forKey: .kind)
            try c.encode(ids, forKey: .project_ids)
        }
    }

    public var projectIds: [String]? {
        if case .projects(let ids) = self { return ids }
        return nil
    }
}

public struct AutomationTrigger: Codable, Hashable, Sendable {
    public var timeOfDay: String
    public var endTime: String
    /// 0 = Sunday ... 6 = Saturday.
    public var weekdays: [Int]

    public init(timeOfDay: String = "01:00", endTime: String = "06:00", weekdays: [Int] = Array(0...6)) {
        self.timeOfDay = timeOfDay; self.endTime = endTime; self.weekdays = weekdays
    }
}

public struct AutomationSettings: Codable, Hashable, Sendable {
    public var label: String
    public var budgetUsd: Double
    public var provider: String?
    public var model: String?
    public var maxTries: Int
    public var draftPr: Bool
    public var issueTimeoutMinutes: Int

    enum CodingKeys: String, CodingKey {
        case label, provider, model
        case budgetUsd = "budget_usd"
        case maxTries = "max_tries"
        case draftPr = "draft_pr"
        case issueTimeoutMinutes = "issue_timeout_minutes"
    }

    public init(label: String = "fondation:auto", budgetUsd: Double = 10, provider: String? = nil, model: String? = nil,
                maxTries: Int = 2, draftPr: Bool = true, issueTimeoutMinutes: Int = 90) {
        self.label = label; self.budgetUsd = budgetUsd; self.provider = provider; self.model = model
        self.maxTries = maxTries; self.draftPr = draftPr; self.issueTimeoutMinutes = issueTimeoutMinutes
    }
}

public struct AutomationRun: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let automationId: String
    public let startedAt: Int64
    public let endedAt: Int64?
    public let status: String
    public let stopReason: String?
    public let manual: Bool
    public let spentUsd: Double
    public let digestSeen: Bool

    enum CodingKeys: String, CodingKey {
        case id, status, manual
        case automationId = "automation_id"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case stopReason = "stop_reason"
        case spentUsd = "spent_usd"
        case digestSeen = "digest_seen"
    }

    public init(id: String, automationId: String, startedAt: Int64, endedAt: Int64?, status: String,
                stopReason: String?, manual: Bool, spentUsd: Double, digestSeen: Bool) {
        self.id = id; self.automationId = automationId; self.startedAt = startedAt; self.endedAt = endedAt
        self.status = status; self.stopReason = stopReason; self.manual = manual; self.spentUsd = spentUsd
        self.digestSeen = digestSeen
    }

    public var isRunning: Bool { status == "running" }

    /// "Queue empty", "Window ended"… for the Runs tab.
    public var stopReasonLabel: String {
        switch stopReason {
        case "queue_empty": "Queue empty"
        case "window_end": "Window ended"
        case "budget": "Budget reached"
        case "stopped": "Stopped"
        case "disabled": "Turned off"
        case "interrupted": "Interrupted by a restart"
        case "limit": "Run-now limit"
        case nil: isRunning ? "Running" : "—"
        case let other?: other.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

public struct AutomationQueueItem: Codable, Hashable, Sendable, Identifiable {
    public let automationId: String
    public let projectId: String
    public let projectName: String
    public let number: Int
    public let title: String
    public let url: String
    public let position: Int
    public let state: String
    public let attempts: Int
    public let addedAt: Int64

    enum CodingKeys: String, CodingKey {
        case number, title, url, position, state, attempts
        case automationId = "automation_id"
        case projectId = "project_id"
        case projectName = "project_name"
        case addedAt = "added_at"
    }

    public init(automationId: String, projectId: String, projectName: String, number: Int, title: String, url: String,
                position: Int, state: String = "queued", attempts: Int = 0, addedAt: Int64 = 0) {
        self.automationId = automationId; self.projectId = projectId; self.projectName = projectName
        self.number = number; self.title = title; self.url = url; self.position = position
        self.state = state; self.attempts = attempts; self.addedAt = addedAt
    }

    /// `<project_id>:<number>`, the key of the queue routes.
    public var key: String { "\(projectId):\(number)" }
    public var id: String { key }
}

public struct AutomationFixSummary: Codable, Hashable, Sendable {
    public struct Tests: Codable, Hashable, Sendable {
        public var command: String?
        public var passed: Int?
        public var failed: Int?
        public var total: Int?
        public var notes: String?
    }
    public var status: String?
    public var cause: String?
    public var tests: Tests?
    public var risk: String?
    public var blockedReason: String?
    public var prTitle: String?

    enum CodingKeys: String, CodingKey {
        case status, cause, tests, risk
        case blockedReason = "blocked_reason"
        case prTitle = "pr_title"
    }
}

public enum AutomationItemStatus: String, Sendable {
    /// `waiting`: at work, and its agent waits for the user's answer.
    case queued, running, waiting, fixed, failed, blocked, skipped, unknown
}

public struct AutomationRunItem: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let runId: String
    public let automationId: String
    public let projectId: String
    public let projectName: String
    public let number: Int
    public let title: String
    public let url: String
    public let status: String
    public let tries: Int
    public let startedAt: Int64?
    public let endedAt: Int64?
    public let durationMs: Int64?
    public let costUsd: Double
    public let costSource: String
    public let branch: String?
    public let prUrl: String?
    public let reportPath: String?
    public let threadId: String?
    public let summary: AutomationFixSummary?
    public let log: String
    public let reviewed: Bool

    enum CodingKeys: String, CodingKey {
        case id, number, title, url, status, tries, branch, summary, log, reviewed
        case runId = "run_id"
        case automationId = "automation_id"
        case projectId = "project_id"
        case projectName = "project_name"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case durationMs = "duration_ms"
        case costUsd = "cost_usd"
        case costSource = "cost_source"
        case prUrl = "pr_url"
        case reportPath = "report_path"
        case threadId = "thread_id"
    }

    public init(id: String, runId: String, automationId: String, projectId: String, projectName: String, number: Int,
                title: String, url: String, status: String, tries: Int = 1, startedAt: Int64? = nil, endedAt: Int64? = nil,
                durationMs: Int64? = nil, costUsd: Double = 0, costSource: String = "estimate", branch: String? = nil,
                prUrl: String? = nil, reportPath: String? = nil, threadId: String? = nil,
                summary: AutomationFixSummary? = nil, log: String = "", reviewed: Bool = false) {
        self.id = id; self.runId = runId; self.automationId = automationId; self.projectId = projectId
        self.projectName = projectName; self.number = number; self.title = title; self.url = url
        self.status = status; self.tries = tries; self.startedAt = startedAt; self.endedAt = endedAt
        self.durationMs = durationMs; self.costUsd = costUsd; self.costSource = costSource; self.branch = branch
        self.prUrl = prUrl; self.reportPath = reportPath; self.threadId = threadId; self.summary = summary
        self.log = log; self.reviewed = reviewed
    }

    public var itemStatus: AutomationItemStatus { AutomationItemStatus(rawValue: status) ?? .unknown }
    public var hasPDF: Bool { reportPath?.hasSuffix(".pdf") == true }
    public var hasReport: Bool { reportPath != nil }

    /// Second line of a review row: "Fixed · 2 files · tests 312/312" or the reason it stopped.
    public var reviewLine: String {
        switch itemStatus {
        case .fixed:
            var parts = ["Fixed"]
            if let t = summary?.tests, let total = t.total, total > 0 { parts.append("tests \(t.passed ?? 0)/\(total)") }
            parts.append(tries == 1 ? "1 try" : "\(tries) tries")
            parts.append(AutomationFormat.cost(costUsd))
            return parts.joined(separator: " · ")
        case .blocked:
            let why = summary?.blockedReason.flatMap { $0.isEmpty ? nil : $0 } ?? "needs you"
            return "Blocked · \(why)"
        case .failed:
            let last = log.split(separator: "\n").last.map(String.init) ?? "gave up"
            return "Gave up after \(tries) \(tries == 1 ? "try" : "tries") · \(last)"
        default:
            return status.capitalized
        }
    }
}

public struct AutomationDigest: Codable, Hashable, Sendable {
    public let runId: String
    public let automationId: String
    public let automationName: String
    public let fixed: Int
    public let failed: Int
    public let blocked: Int
    public let skipped: Int
    public let spentUsd: Double
    public let stopReason: String?

    enum CodingKeys: String, CodingKey {
        case fixed, failed, blocked, skipped
        case runId = "run_id"
        case automationId = "automation_id"
        case automationName = "automation_name"
        case spentUsd = "spent_usd"
        case stopReason = "stop_reason"
    }

    public var title: String { "\(automationName): night finished" }
    public var body: String { "\(fixed) fixed · \(failed) failed · \(blocked) blocked · \(AutomationFormat.cost(spentUsd))" }
}

public struct AutomationSummary: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let template: String
    public var name: String
    public var enabled: Bool
    public var scope: AutomationScope
    public var trigger: AutomationTrigger
    public var settings: AutomationSettings
    public let createdAt: Int64
    public let updatedAt: Int64
    public let glyph: String
    public let tint: [String]
    public let queued: Int
    public let needsReview: Int
    public let nextRunAt: Int64?
    public let windowOpen: Bool
    public let running: Bool
    public let activeRunId: String?
    public let lastRun: AutomationRun?
    public let unseenDigest: AutomationDigest?

    enum CodingKeys: String, CodingKey {
        case id, template, name, enabled, scope, trigger, settings, glyph, tint, queued, running
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case needsReview = "needs_review"
        case nextRunAt = "next_run_at"
        case windowOpen = "window_open"
        case activeRunId = "active_run_id"
        case lastRun = "last_run"
        case unseenDigest = "unseen_digest"
    }

    public init(id: String, template: String = "nightly_issue_fixer", name: String, enabled: Bool = true,
                scope: AutomationScope = .all, trigger: AutomationTrigger = .init(), settings: AutomationSettings = .init(),
                createdAt: Int64 = 0, updatedAt: Int64 = 0, glyph: String = "🌙", tint: [String] = ["#1e3a8a", "#7c3aed"],
                queued: Int = 0, needsReview: Int = 0, nextRunAt: Int64? = nil, windowOpen: Bool = false,
                running: Bool = false, activeRunId: String? = nil, lastRun: AutomationRun? = nil,
                unseenDigest: AutomationDigest? = nil) {
        self.id = id; self.template = template; self.name = name; self.enabled = enabled; self.scope = scope
        self.trigger = trigger; self.settings = settings; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.glyph = glyph; self.tint = tint; self.queued = queued; self.needsReview = needsReview
        self.nextRunAt = nextRunAt; self.windowOpen = windowOpen; self.running = running
        self.activeRunId = activeRunId; self.lastRun = lastRun; self.unseenDigest = unseenDigest
    }

    /// "🌙 Tonight 01:00 · 3 queued", "Running · 2 queued", "Off".
    public func nightPill(now: Date = Date(), calendar: Calendar = .current) -> String {
        if !enabled { return "Off · \(queued) queued" }
        if running { return "Running now · \(queued) queued" }
        guard let next = nextRunAt else { return "\(queued) queued" }
        let date = Date(timeIntervalSince1970: TimeInterval(next) / 1000)
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "HH:mm"
        let time = f.string(from: date)
        let when: String
        if windowOpen {
            when = "Window open"
        } else if calendar.isDate(date, inSameDayAs: now) || date.timeIntervalSince(now) < 18 * 3600 {
            when = "Tonight \(time)"
        } else {
            f.dateFormat = "EEE HH:mm"
            when = f.string(from: date)
        }
        return "\(when) · \(queued) queued"
    }

    public var scopeLine: String {
        switch scope {
        case .all: "All projects"
        case .projects(let ids): ids.count == 1 ? "1 project" : "\(ids.count) projects"
        }
    }
}

public struct AutomationStats: Codable, Hashable, Sendable {
    public let fixedThisWeek: Int
    public let successRate: Double?
    public let avgMinutes: Double?
    public let costLastNight: Double?

    enum CodingKeys: String, CodingKey {
        case fixedThisWeek = "fixed_this_week"
        case successRate = "success_rate"
        case avgMinutes = "avg_minutes"
        case costLastNight = "cost_last_night"
    }

    public init(fixedThisWeek: Int, successRate: Double?, avgMinutes: Double?, costLastNight: Double?) {
        self.fixedThisWeek = fixedThisWeek; self.successRate = successRate
        self.avgMinutes = avgMinutes; self.costLastNight = costLastNight
    }
}

public struct AutomationProjectChoice: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let repo: String?

    public init(id: String, name: String, repo: String?) { self.id = id; self.name = name; self.repo = repo }
}

public struct AutomationDetail: Codable, Hashable, Sendable {
    public var automation: AutomationSummary
    public var queue: [AutomationQueueItem]
    public var review: [AutomationRunItem]
    public var lastRun: AutomationRun?
    public var lastRunItems: [AutomationRunItem]
    public var stats: AutomationStats
    public var projects: [AutomationProjectChoice]
    public var stopped: Bool

    enum CodingKeys: String, CodingKey {
        case automation, queue, review, stats, projects, stopped
        case lastRun = "last_run"
        case lastRunItems = "last_run_items"
    }

    public init(automation: AutomationSummary, queue: [AutomationQueueItem], review: [AutomationRunItem],
                lastRun: AutomationRun?, lastRunItems: [AutomationRunItem], stats: AutomationStats,
                projects: [AutomationProjectChoice], stopped: Bool) {
        self.automation = automation; self.queue = queue; self.review = review; self.lastRun = lastRun
        self.lastRunItems = lastRunItems; self.stats = stats; self.projects = projects; self.stopped = stopped
    }
}

/// `GET /api/automations/{id}/runs` row.
public struct AutomationRunRow: Codable, Hashable, Sendable, Identifiable {
    public let run: AutomationRun
    public let digest: AutomationDigest
    public var id: String { run.id }
}

public enum AutomationFormat {
    public static func cost(_ usd: Double) -> String { String(format: "$%.2f", usd) }

    public static func minutes(_ m: Double?) -> String {
        guard let m else { return "—" }
        if m < 1 { return "<1 min" }
        if m < 60 { return "\(Int(m.rounded())) min" }
        return "\(Int(m) / 60) h \(String(format: "%02d", Int(m) % 60))"
    }

    public static func percent(_ r: Double?) -> String {
        guard let r else { return "—" }
        return "\(Int((r * 100).rounded()))%"
    }

    public static func duration(ms: Int64?) -> String {
        guard let ms else { return "—" }
        return minutes(Double(ms) / 60_000)
    }

    /// New order of `keys` after moving the rows at `from` to `to` (SwiftUI `onMove` semantics).
    public static func moved(_ keys: [String], from: IndexSet, to: Int) -> [String] {
        var out = keys
        let moving = from.sorted().map { out[$0] }
        for i in from.sorted(by: >) { out.remove(at: i) }
        let before = from.filter { $0 < to }.count
        out.insert(contentsOf: moving, at: max(0, min(out.count, to - before)))
        return out
    }
}
