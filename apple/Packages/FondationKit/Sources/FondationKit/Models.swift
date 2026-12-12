import Foundation

public struct EnvironmentDescriptor: Codable, Sendable, Equatable {
    public let environmentId: String
    public let name: String
    public let hostname: String
    public let os: String
    public let arch: String
    public let alwaysOn: Bool
    public let protocolVersion: UInt16
    public let daemonVersion: String
    public let idleRssKb: UInt64
    public let routes: [String]
    public let tailscaleIp: String?
    public let quicPort: UInt16?

    enum CodingKeys: String, CodingKey {
        case environmentId = "environment_id"
        case name, hostname, os, arch
        case alwaysOn = "always_on"
        case protocolVersion = "protocol_version"
        case daemonVersion = "daemon_version"
        case idleRssKb = "idle_rss_kb"
        case routes
        case tailscaleIp = "tailscale_ip"
        case quicPort = "quic_port"
    }

    public var rssMegabytes: String {
        String(format: "%.1f Mo", Double(idleRssKb) / 1024.0)
    }
}

public struct Project: Codable, Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let monogram: String
    public let rootPath: String
    public let defaultBranch: String?
    public let defaultRuntimeMode: String
    public let defaultProviderInstanceId: String
    public let defaultModelId: String?
    public let setupScript: String?
    public let autoPull: Bool?
    public let updatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id, name, monogram
        case rootPath = "root_path"
        case defaultBranch = "default_branch"
        case defaultRuntimeMode = "default_runtime_mode"
        case defaultProviderInstanceId = "default_provider_instance_id"
        case defaultModelId = "default_model_id"
        case setupScript = "setup_script"
        case autoPull = "auto_pull"
        case updatedAtMs = "updated_at_ms"
    }
}

public struct RunStateDTO: Codable, Sendable, Equatable, Hashable {
    public let kind: String
    public let runId: String?
    public let message: String?
    public let durationMs: UInt64?
    public let resetAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case kind
        case runId = "run_id"
        case message
        case durationMs = "duration_ms"
        case resetAtMs = "reset_at_ms"
    }

    public var isWorking: Bool {
        kind == "starting" || kind == "running" || kind == "compacting" || kind == "awaiting_checkpoint"
    }

    public var isAwaitingInput: Bool {
        kind == "awaiting_input"
    }

    public var isPausedLimit: Bool {
        kind == "paused_usage_limit"
    }
}

public struct ThreadSummary: Codable, Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let projectId: String
    public let parentThreadId: String?
    public let linkOrigin: String?
    public let title: String
    public let branch: String?
    public let worktreePath: String?
    public let providerInstanceId: String
    public let modelId: String?
    public let runtimeMode: String
    public let interactionMode: String
    public let runState: RunStateDTO
    public let settledAtMs: Int64?
    public let snoozedUntilMs: Int64?
    public let pinned: Bool?
    public let groupName: String?
    public let isSideChat: Bool?
    public let queuedTurns: UInt32?
    public let lastSeq: UInt64
    public let pendingApprovals: UInt32
    public let diffAdded: UInt32
    public let diffRemoved: UInt32
    public let updatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case projectId = "project_id"
        case parentThreadId = "parent_thread_id"
        case linkOrigin = "link_origin"
        case title, branch
        case worktreePath = "worktree_path"
        case providerInstanceId = "provider_instance_id"
        case modelId = "model_id"
        case runtimeMode = "runtime_mode"
        case interactionMode = "interaction_mode"
        case runState = "run_state"
        case settledAtMs = "settled_at_ms"
        case snoozedUntilMs = "snoozed_until_ms"
        case pinned
        case groupName = "group_name"
        case isSideChat = "is_side_chat"
        case queuedTurns = "queued_turns"
        case lastSeq = "last_seq"
        case pendingApprovals = "pending_approvals"
        case diffAdded = "diff_added"
        case diffRemoved = "diff_removed"
        case updatedAtMs = "updated_at_ms"
    }
}

public struct ShellSnapshot: Codable, Sendable, Equatable {
    public let environment: EnvironmentDescriptor
    public let projects: [Project]
    public let activeThreads: [ThreadSummary]
    public let settledCount: UInt64
    public let cursorSeq: UInt64

    enum CodingKeys: String, CodingKey {
        case environment, projects
        case activeThreads = "active_threads"
        case settledCount = "settled_count"
        case cursorSeq = "cursor_seq"
    }
}

public struct TodoEntryDTO: Codable, Sendable, Equatable, Hashable {
    public let title: String
    public let status: String
}

public struct AssetRef: Codable, Sendable, Equatable, Hashable {
    public let hashBlake3: String
    public let filename: String
    public let mime: String
    public let sizeBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case hashBlake3 = "hash_blake3"
        case filename, mime
        case sizeBytes = "size_bytes"
    }
}

public struct TurnItemKindDTO: Codable, Sendable, Equatable {
    public let type: String
    public let text: String?
    public let streaming: Bool?
    public let isSteer: Bool?
    public let attachments: [AssetRef]?
    public let command: String?
    public let commandId: String?
    public let cwd: String?
    public let exitCode: Int32?
    public let durationMs: UInt64?
    public let path: String?
    public let status: String?
    public let query: String?
    public let matches: UInt32?
    public let results: UInt32?
    public let name: String?
    public let summary: String?
    public let title: String?
    public let markdown: String?
    public let approved: Bool?
    public let items: [TodoEntryDTO]?
    public let message: String?
    public let code: String?
    public let level: String?
    public let body: String?
    public let requestId: String?
    public let hookDigest: String?
    public let subagentName: String?
    public let subagentId: String?
    public let role: String?
    public let childThreadId: String?
    public let prompt: String?
    public let options: [String]?
    public let answer: String?
    public let label: String?
    public let delivery: String?
    public let answered: Bool?
    public let response: String?
    public let checkpointId: String?
    public let gitRef: String?
    public let added: UInt32?
    public let removed: UInt32?
    public let tokensBefore: UInt64?
    public let tokensAfter: UInt64?
    public let fromProvider: String?
    public let toProvider: String?
    public let sourceThreadId: String?
    public let sourceOrdinal: UInt64?
    public let initialBranch: String?
    public let reason: String?
    public let html: String?
    public let heightPx: UInt32?

    enum CodingKeys: String, CodingKey {
        case type, text, streaming, attachments, command, cwd, path, status, query, matches, results
        case name, summary, title, markdown, approved, items, message, code, level, body
        case prompt, options, answer, label, delivery, answered, response, added, removed, reason, html
        case isSteer = "is_steer"
        case commandId = "command_id"
        case exitCode = "exit_code"
        case durationMs = "duration_ms"
        case requestId = "request_id"
        case hookDigest = "hook_digest"
        case subagentName = "subagent_name"
        case subagentId = "subagent_id"
        case role
        case childThreadId = "child_thread_id"
        case checkpointId = "checkpoint_id"
        case gitRef = "git_ref"
        case tokensBefore = "tokens_before"
        case tokensAfter = "tokens_after"
        case fromProvider = "from_provider"
        case toProvider = "to_provider"
        case sourceThreadId = "source_thread_id"
        case sourceOrdinal = "source_ordinal"
        case initialBranch = "initial_branch"
        case heightPx = "height_px"
    }
}

public struct TurnItem: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let threadId: String
    public let runId: String
    public let ordinal: UInt64
    public let createdAtMs: Int64
    public let updatedAtMs: Int64
    public let kind: TurnItemKindDTO

    enum CodingKeys: String, CodingKey {
        case id
        case threadId = "thread_id"
        case runId = "run_id"
        case ordinal
        case createdAtMs = "created_at_ms"
        case updatedAtMs = "updated_at_ms"
        case kind
    }
}

public struct TimelinePage: Codable, Sendable, Equatable {
    public let thread: ThreadSummary
    public let items: [TurnItem]
    public let hasEarlier: Bool
    public let gapBeforeOrdinal: UInt64?
    public let totalItems: UInt64

    enum CodingKeys: String, CodingKey {
        case thread, items
        case hasEarlier = "has_earlier"
        case gapBeforeOrdinal = "gap_before_ordinal"
        case totalItems = "total_items"
    }
}

// ── Diff, Files, Git, PR, Issue, PTY, Provider, Settings, Devices, Preview ──

public struct DiffLine: Codable, Sendable, Equatable, Hashable {
    public let kind: String
    public let oldLine: UInt32?
    public let newLine: UInt32?
    public let content: String

    enum CodingKeys: String, CodingKey {
        case kind, content
        case oldLine = "old_line"
        case newLine = "new_line"
    }
}

public struct DiffHunk: Codable, Sendable, Equatable, Hashable {
    public let header: String
    public let lines: [DiffLine]
}

public struct DiffFile: Codable, Identifiable, Sendable, Equatable {
    public var id: String { path }
    public let path: String
    public let status: String
    public let added: UInt32
    public let removed: UInt32
    public let hunks: [DiffHunk]
}

public struct FileEntry: Codable, Identifiable, Sendable, Equatable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let isDir: Bool
    public let sizeBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case name, path
        case isDir = "is_dir"
        case sizeBytes = "size_bytes"
    }
}

public struct FileContent: Codable, Sendable, Equatable {
    public let path: String
    public let content: String
    public let sizeBytes: UInt64
    public let isBinary: Bool

    enum CodingKeys: String, CodingKey {
        case path, content
        case sizeBytes = "size_bytes"
        case isBinary = "is_binary"
    }
}

public struct ContentSearchMatch: Codable, Identifiable, Sendable, Equatable {
    public var id: String { "\(path):\(lineNumber):\(lineText.prefix(16))" }
    public let path: String
    public let lineNumber: UInt32
    public let lineText: String

    enum CodingKeys: String, CodingKey {
        case path
        case lineNumber = "line_number"
        case lineText = "line_text"
    }
}

public struct PushHookInfo: Codable, Sendable, Equatable {
    public let digest: String
    public let hooks: [String]
    public let approved: Bool
}

public struct GitStatusInfo: Codable, Sendable, Equatable {
    public let isRepo: Bool
    public let branch: String?
    public let dirtyFiles: Int
    public let ahead: UInt32
    public let behind: UInt32
    public let pushHooks: PushHookInfo?

    enum CodingKeys: String, CodingKey {
        case isRepo = "is_repo"
        case branch
        case dirtyFiles = "dirty_files"
        case ahead, behind
        case pushHooks = "push_hooks"
    }
}

public struct GitBranchRef: Codable, Identifiable, Sendable, Equatable {
    public var id: String { name }
    public let name: String
    public let isCurrent: Bool
    public let isRemote: Bool

    enum CodingKeys: String, CodingKey {
        case name
        case isCurrent = "is_current"
        case isRemote = "is_remote"
    }
}

public struct GitCommitInfo: Codable, Identifiable, Sendable, Equatable {
    public var id: String { sha }
    public let sha: String
    public let shortSha: String
    public let message: String
    public let author: String
    public let relativeTime: String

    enum CodingKeys: String, CodingKey {
        case sha, message, author
        case shortSha = "short_sha"
        case relativeTime = "relative_time"
    }
}

public struct WorktreeInfo: Codable, Identifiable, Sendable, Equatable {
    public var id: String { path }
    public let path: String
    public let branch: String?
    public let headSha: String
    public let isMain: Bool

    enum CodingKeys: String, CodingKey {
        case path, branch
        case headSha = "head_sha"
        case isMain = "is_main"
    }
}

public struct PullRequestSummary: Codable, Identifiable, Sendable, Equatable {
    public var id: UInt64 { number }
    public let number: UInt64
    public let title: String
    public let state: String
    public let author: String
    public let headRef: String
    public let baseRef: String
    public let url: String
    public let isDraft: Bool
    public let reviewDecision: String?
    public let additions: UInt32
    public let deletions: UInt32
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case number, title, state, author, url, additions, deletions
        case headRef = "head_ref"
        case baseRef = "base_ref"
        case isDraft = "is_draft"
        case reviewDecision = "review_decision"
        case updatedAt = "updated_at"
    }
}

public struct PrCheckRun: Codable, Identifiable, Sendable, Equatable {
    public var id: String { name + status }
    public let name: String
    public let status: String
    public let conclusion: String?
    public let detailsUrl: String?

    enum CodingKeys: String, CodingKey {
        case name, status, conclusion
        case detailsUrl = "details_url"
    }
}

public struct PrComment: Codable, Identifiable, Sendable, Equatable {
    public var id: String { author + createdAt }
    public let author: String
    public let body: String
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case author, body
        case createdAt = "created_at"
    }
}

public struct PullRequestDetail: Codable, Sendable, Equatable {
    public let summary: PullRequestSummary
    public let body: String
    public let checks: [PrCheckRun]
    public let comments: [PrComment]
}

public struct IssueSummary: Codable, Identifiable, Sendable, Equatable {
    public var id: UInt64 { number }
    public let number: UInt64
    public let title: String
    public let state: String
    public let author: String
    public let labels: [String]
    public let url: String
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case number, title, state, author, labels, url
        case updatedAt = "updated_at"
    }
}

public struct DeviceInfo: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let platform: String
    public let runtime: String
    public let state: String
    public let isAvailable: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, platform, runtime, state
        case isAvailable = "is_available"
    }
}

public struct PreviewTabInfo: Codable, Identifiable, Sendable, Equatable {
    public var id: String { tabId }
    public let tabId: String
    public let url: String
    public let title: String
    public let width: UInt32
    public let height: UInt32
    public let appearance: String

    enum CodingKeys: String, CodingKey {
        case tabId = "tab_id"
        case url, title, width, height, appearance
    }
}

public struct TerminalSnapshot: Codable, Sendable, Equatable {
    public let terminalId: String
    public let cols: UInt16
    public let rows: UInt16
    public let cursorRow: UInt16
    public let cursorCol: UInt16
    public var lines: [String]

    enum CodingKeys: String, CodingKey {
        case terminalId = "terminal_id"
        case cols, rows
        case cursorRow = "cursor_row"
        case cursorCol = "cursor_col"
        case lines
    }
}

public struct ModelDescriptor: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let contextWindow: UInt32
    public let supportsReasoning: Bool

    enum CodingKeys: String, CodingKey {
        case id, label
        case contextWindow = "context_window"
        case supportsReasoning = "supports_reasoning"
    }
}

public struct ProviderInstanceStatus: Codable, Identifiable, Sendable, Equatable {
    public var id: String { instanceId }
    public let instanceId: String
    public let label: String
    public let driverKind: String
    public let available: Bool
    public let version: String?
    public let defaultModel: String?
    public let models: [ModelDescriptor]

    enum CodingKeys: String, CodingKey {
        case instanceId = "instance_id"
        case label
        case driverKind = "driver_kind"
        case available, version
        case defaultModel = "default_model"
        case models
    }
}

public struct ServerSettings: Codable, Sendable, Equatable {
    public var keepAwakeWhileWorking: Bool
    public var streamReasoning: Bool
    public var autoCaptureCheckpoints: Bool
    public var requireDeviceApproval: Bool
    public var worktreeCleanupAfterDays: UInt32
    public var preferredEditor: String
    public var maxRuntimeModeCeiling: String?
    public var theme: String
    public var translucentSidebar: Bool
    public var defaultProviderInstanceId: String
    public var defaultRuntimeMode: String
    public var enableQuicTransport: Bool
    public var quicPort: UInt16

    enum CodingKeys: String, CodingKey {
        case keepAwakeWhileWorking = "keep_awake_while_working"
        case streamReasoning = "stream_reasoning"
        case autoCaptureCheckpoints = "auto_capture_checkpoints"
        case requireDeviceApproval = "require_device_approval"
        case worktreeCleanupAfterDays = "worktree_cleanup_after_days"
        case preferredEditor = "preferred_editor"
        case maxRuntimeModeCeiling = "max_runtime_mode_ceiling"
        case theme
        case translucentSidebar = "translucent_sidebar"
        case defaultProviderInstanceId = "default_provider_instance_id"
        case defaultRuntimeMode = "default_runtime_mode"
        case enableQuicTransport = "enable_quic_transport"
        case quicPort = "quic_port"
    }
}

public struct McpServerConfig: Codable, Identifiable, Sendable, Equatable {
    public var id: String { name }
    public var name: String
    public var transport: String
    public var commandOrUrl: String
    public var args: [String]
    public var enabled: Bool

    enum CodingKeys: String, CodingKey {
        case name, transport, args, enabled
        case commandOrUrl = "command_or_url"
    }

    public init(name: String, transport: String, commandOrUrl: String, args: [String], enabled: Bool) {
        self.name = name
        self.transport = transport
        self.commandOrUrl = commandOrUrl
        self.args = args
        self.enabled = enabled
    }
}

public struct ScheduledTask: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public var projectId: String
    public var title: String
    public var prompt: String
    public var providerInstanceId: String
    public var runtimeMode: String
    public var intervalSecs: UInt64
    public var cronExpr: String?
    public var enabled: Bool
    public let webhookToken: String
    public let lastRunAtMs: Int64?
    public let lastThreadId: String?
    public let runCount: UInt64

    enum CodingKeys: String, CodingKey {
        case id, title, prompt, enabled
        case projectId = "project_id"
        case providerInstanceId = "provider_instance_id"
        case runtimeMode = "runtime_mode"
        case intervalSecs = "interval_secs"
        case cronExpr = "cron_expr"
        case webhookToken = "webhook_token"
        case lastRunAtMs = "last_run_at_ms"
        case lastThreadId = "last_thread_id"
        case runCount = "run_count"
    }
}

public struct PeerLink: Codable, Identifiable, Sendable, Equatable {
    public var id: String { environmentId }
    public let environmentId: String
    public let name: String
    public let endpoint: String
    public let hostPubkeyB64: String
    public let status: String
    public let linkedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case environmentId = "environment_id"
        case name, endpoint, status
        case hostPubkeyB64 = "host_pubkey_b64"
        case linkedAtMs = "linked_at_ms"
    }
}

public struct DiagnosticsReport: Codable, Sendable, Equatable {
    public let environmentId: String
    public let rssKb: UInt64
    public let dbSizeBytes: UInt64
    public let totalEvents: UInt64
    public let totalThreads: UInt64
    public let activeThreads: UInt64
    public let settledThreads: UInt64
    public let openTerminals: Int
    public let activeSchedules: Int
    public let uptimeSecs: UInt64

    enum CodingKeys: String, CodingKey {
        case environmentId = "environment_id"
        case rssKb = "rss_kb"
        case dbSizeBytes = "db_size_bytes"
        case totalEvents = "total_events"
        case totalThreads = "total_threads"
        case activeThreads = "active_threads"
        case settledThreads = "settled_threads"
        case openTerminals = "open_terminals"
        case activeSchedules = "active_schedules"
        case uptimeSecs = "uptime_secs"
    }
}

public struct SearchHit: Codable, Identifiable, Sendable, Equatable {
    public var id: String { "\(threadId)#\(ordinal)" }
    public let threadId: String
    public let threadTitle: String
    public let ordinal: UInt64
    public let snippet: String
    public let scoreMillis: UInt32

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case threadTitle = "thread_title"
        case ordinal, snippet
        case scoreMillis = "score_millis"
    }
}

public struct PairingResponse: Codable, Sendable, Equatable {
    public let uri: String
    public let fingerprint: String
}
