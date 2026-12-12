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

    enum CodingKeys: String, CodingKey {
        case environmentId = "environment_id"
        case name, hostname, os, arch
        case alwaysOn = "always_on"
        case protocolVersion = "protocol_version"
        case daemonVersion = "daemon_version"
        case idleRssKb = "idle_rss_kb"
        case routes
    }

    public var rssMegabytes: String {
        let mb = Double(idleRssKb) / 1024.0
        return String(format: "%.1f Mo", mb)
    }
}

public struct Project: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let monogram: String
    public let rootPath: String
    public let defaultBranch: String?
    public let defaultRuntimeMode: String
    public let defaultProviderInstanceId: String
    public let defaultModelId: String?
    public let updatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id, name, monogram
        case rootPath = "root_path"
        case defaultBranch = "default_branch"
        case defaultRuntimeMode = "default_runtime_mode"
        case defaultProviderInstanceId = "default_provider_instance_id"
        case defaultModelId = "default_model_id"
        case updatedAtMs = "updated_at_ms"
    }
}

public struct RunStateDTO: Codable, Sendable, Equatable {
    public let kind: String
    public let runId: String?
    public let message: String?
    public let durationMs: UInt64?

    enum CodingKeys: String, CodingKey {
        case kind
        case runId = "run_id"
        case message
        case durationMs = "duration_ms"
    }

    public var isWorking: Bool {
        kind == "starting" || kind == "running" || kind == "compacting" || kind == "awaiting_checkpoint"
    }
}

public struct ThreadSummary: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let projectId: String
    public let parentThreadId: String?
    public let title: String
    public let branch: String?
    public let worktreePath: String?
    public let providerInstanceId: String
    public let modelId: String?
    public let runtimeMode: String
    public let interactionMode: String
    public let runState: RunStateDTO
    public let settledAtMs: Int64?
    public let lastSeq: UInt64
    public let pendingApprovals: UInt32
    public let diffAdded: UInt32
    public let diffRemoved: UInt32
    public let updatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case projectId = "project_id"
        case parentThreadId = "parent_thread_id"
        case title, branch
        case worktreePath = "worktree_path"
        case providerInstanceId = "provider_instance_id"
        case modelId = "model_id"
        case runtimeMode = "runtime_mode"
        case interactionMode = "interaction_mode"
        case runState = "run_state"
        case settledAtMs = "settled_at_ms"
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

public struct TurnItemKindDTO: Codable, Sendable, Equatable {
    public let type: String
    public let text: String?
    public let command: String?
    public let commandId: String?
    public let exitCode: Int32?
    public let durationMs: UInt64?
    public let path: String?
    public let title: String?
    public let markdown: String?
    public let message: String?
    public let requestId: String?
    public let hookDigest: String?
    public let gitRef: String?
    public let added: UInt32?
    public let removed: UInt32?
    public let options: [String]?
    public let answer: String?

    enum CodingKeys: String, CodingKey {
        case type, text, command, path, title, markdown, message, added, removed, options, answer
        case commandId = "command_id"
        case exitCode = "exit_code"
        case durationMs = "duration_ms"
        case requestId = "request_id"
        case hookDigest = "hook_digest"
        case gitRef = "git_ref"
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
