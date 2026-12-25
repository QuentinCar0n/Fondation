import Foundation

/// Une extension annoncée par le démon (`EnvironmentDescriptor.extensions`).
public struct ExtensionDescriptor: Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let version: String
    /// Absent from older daemons: read as enabled.
    public var enabled: Bool? = nil
    /// Absent from older daemons: read as not built in.
    public var builtin: Bool? = nil

    public init(id: String, version: String, enabled: Bool? = nil, builtin: Bool? = nil) {
        self.id = id
        self.version = version
        self.enabled = enabled
        self.builtin = builtin
    }
}

public struct EnvironmentDescriptor: Codable, Sendable, Equatable {
    public let environmentId: String
    public let name: String
    public let hostname: String
    public let os: String
    public let arch: String
    public let alwaysOn: Bool
    public let protocolVersion: UInt16
    /// Oldest app protocol the daemon accepts. Absent from older daemons (read as 1).
    public var minProtocolVersion: UInt16? = nil
    public let daemonVersion: String
    public let idleRssKb: UInt64
    public let routes: [String]
    public let tailscaleIp: String?
    /// Fonctions optionnelles annoncées par le démon, ex. "triage".
    public var capabilities: [String]? = nil
    /// Extensions installées, chacune avec sa version. Absent chez un démon plus ancien.
    public var extensions: [ExtensionDescriptor]? = nil

    enum CodingKeys: String, CodingKey {
        case capabilities, extensions
        case environmentId = "environment_id"
        case name, hostname, os, arch
        case alwaysOn = "always_on"
        case protocolVersion = "protocol_version"
        case minProtocolVersion = "min_protocol_version"
        case daemonVersion = "daemon_version"
        case idleRssKb = "idle_rss_kb"
        case routes
        case tailscaleIp = "tailscale_ip"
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
    /// paused_usage_limit : reprise automatique à la réinitialisation.
    public let autoResume: Bool?
    /// Start of the current run (running / awaiting_input), for the "Working 3m" row timer.
    public let startedAtMs: Int64?
    /// failed : provider error code ([threads-B] ChatGPT usage limit codes, UsageLimitRecoveryCard).
    public var code: String? = nil

    enum CodingKeys: String, CodingKey {
        case kind, code
        case runId = "run_id"
        case startedAtMs = "started_at_ms"
        case message
        case durationMs = "duration_ms"
        case resetAtMs = "reset_at_ms"
        case autoResume = "auto_resume"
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
    /// [threads-A] Arrange threads : rang manuel dans Pinned / Active.
    public let pinOrder: Int64?
    public let activeOrder: Int64?
    /// [threads-A] « Auto-settle behavior > Never ».
    public let autoSettleDisabledAtMs: Int64?
    /// Fil archivé (hors des listes, retrouvé par la recherche).
    public let archivedAtMs: Int64?
    public let lastSeq: UInt64
    public let pendingApprovals: UInt32
    /// Type de demande en attente (`approval`, `user_input`, `secret`...), nil si rien n'attend.
    public let pendingRequestKind: String?
    /// The last turn ended while a request still waited for an answer, and no turn started since.
    public var requestExpired: Bool? = nil
    /// `coordinator` when the chat hands real work to sub-agents (#12); nil or `normal` otherwise.
    public let mode: String?
    public let diffAdded: UInt32
    public let diffRemoved: UInt32
    public let updatedAtMs: Int64

    /// The chat is in coordinator mode (#12).
    public var isCoordinator: Bool { mode == "coordinator" }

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
        case pinOrder = "pin_order"
        case activeOrder = "active_order"
        case autoSettleDisabledAtMs = "auto_settle_disabled_at_ms"
        case archivedAtMs = "archived_at_ms"
        case lastSeq = "last_seq"
        case pendingApprovals = "pending_approvals"
        case pendingRequestKind = "pending_request_kind"
        case requestExpired = "request_expired"
        case mode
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
    /// `command_execution`: started in the background, the agent went on. No exit code and no duration.
    public let background: Bool?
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
    /// [wave19] `user_input_request` : fichiers joints à la réponse.
    public let answerAttachments: [AssetRef]?
    /// `user_input_request` : question à choix multiples.
    public let multiSelect: Bool?
    /// `user_input_request` à plusieurs questions, vide sinon.
    public let questions: [UserInputQuestionDTO]?
    /// Réponses par question une fois envoyées.
    public let answers: [String: UserInputAnswerDTO]?
    /// `dismissible` : "Dismiss without answering".
    public let dismissible: Bool?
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
    /// `handoff` : modèle avant et après. Deux providers
    /// égaux : changement de modèle seul.
    public let fromModel: String?
    public let toModel: String?
    public let sourceThreadId: String?
    public let sourceOrdinal: UInt64?
    public let initialBranch: String?
    public let reason: String?
    public let html: String?
    public let heightPx: UInt32?
    /// `handoff_request` : machine cible ; `link_request` : indice ; `compaction` : fork en arrière-plan.
    public let targetEnvId: String?
    public let hint: String?
    /// `link_request` : adresse que l'agent demande de lier.
    public let url: String?
    /// `created_thread` : fil sur un environnement lié (lu en lecture seule via le lien).
    public let environmentId: String?
    /// `error` : limite d'usage (`usage_limit`) et vérification de compte du fournisseur.
    public let resetAtMs: Int64?
    public let verificationUrl: String?
    /// `error` : détail technique (code de sortie, fin du stderr du CLI) et compte qui a échoué
    /// (le fil a pu changer de provider depuis).
    public let detail: String?
    public let providerInstanceId: String?
    public let backgroundFork: Bool?
    /// `handoff_request` : machines proposées ("Machine to continue on").
    public let candidates: [HandoffCandidate]?
    /// `fork` posé dans le thread source : id du fork créé.
    public let targetThreadId: String?
    /// `dynamic_tool` : serveur MCP et document d'app MCP (cadre "Show app").
    public let server: String?
    public let appHtml: String?
    /// `approval_request` : décision rendue (absente tant que la demande est ouverte).
    public let decision: ApprovalDecisionValue?
    /// `user_message` : expéditeur quand ce n'est pas l'utilisateur (`senderThreadId`,
    /// `scheduledTaskId`) : "Open thread" / "Open automation".
    public let sender: QueuedSenderDTO?
    /// `created_thread` : le fil créé est un side chat.
    public let sideChat: Bool?
    /// `workflow_opening` : bloc d'ouverture du workflow.
    public let workflow: WorkflowOpeningDTO?
    /// `feedback_request` : champs du rapport et plan de la conversation.
    public let preview: FeedbackPreviewDTO?
    public let trace: FeedbackTraceDTO?
    /// `secret_request` : plusieurs valeurs dans une carte et texte d'exemple.
    public let fields: [SecretRequestFieldDTO]?
    public let placeholder: String?
    /// `browser_intervention` (EXTRA Fondation) : onglet du navigateur et ce que la page demande.
    public let tabId: String?
    public let reasons: [String]?
    /// `approval_request` of a bot: capture shown on the card (daemon path
    /// `/api/bots/{id}/cards/{request_id}/preview`, see `botPreviewURL`).
    public let previewPath: String?
    /// `preview_target` as sent: any shape decodes, see `previewTarget`.
    let previewTargetValue: BotJSONValue?
    /// `subagent` card (#12): start and end of the child's run, what it waits on.
    public let startedAtMs: Int64?
    public let endedAtMs: Int64?
    public let pendingRequestKind: String?
    /// `subagent_report` (#12): `completed`, `failed` or `cancelled`.
    public let outcome: String?
    /// `html_visual`: identity, state and versions of the artifact (#30). Absent on a visual made
    /// before artifacts, or when the daemon is older.
    public let artifact: ArtifactCardDTO?
    /// `media` (#29): images sent together, or one video or audio file, and the line for the group.
    public let media: [MediaFileDTO]?
    public let caption: String?
    /// `chat_updates` (#28): news of other chats in the main chat, and how many were left out.
    public let updates: ChatUpdateList?
    public let more: Int?

    enum CodingKeys: String, CodingKey {
        case updates, more
        case previewPath = "preview_path"
        case previewTargetValue = "preview_target"
        case startedAtMs = "started_at_ms"
        case endedAtMs = "ended_at_ms"
        case pendingRequestKind = "pending_request_kind"
        case outcome
        case artifact, media, caption
        case sender, workflow, preview, trace
        case fields, placeholder, reasons
        case tabId = "tab_id"
        case sideChat = "side_chat"
        case server, decision
        case appHtml = "app_html"
        case candidates
        case targetThreadId = "target_thread_id"
        case type, text, streaming, attachments, command, cwd, path, status, query, matches, results
        case name, summary, title, markdown, approved, items, message, code, level, body
        case prompt, options, answer, label, delivery, answered, response, added, removed, reason, html
        case isSteer = "is_steer"
        case multiSelect = "multi_select"
        case questions, answers, dismissible
        case answerAttachments = "answer_attachments"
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
        case fromModel = "from_model"
        case toModel = "to_model"
        case sourceThreadId = "source_thread_id"
        case sourceOrdinal = "source_ordinal"
        case initialBranch = "initial_branch"
        case heightPx = "height_px"
        case targetEnvId = "target_env_id"
        case hint, url
        case environmentId = "environment_id"
        case resetAtMs = "reset_at_ms"
        case verificationUrl = "verification_url"
        case detail
        case providerInstanceId = "provider_instance_id"
        case backgroundFork = "background_fork"
        case background
    }
}

public extension TurnItemKindDTO {
    /// Target `[x, y, width, height]` on the bot card capture, in fractions of the image
    /// (`previewRingRect`); nil when absent or not four numbers.
    public var previewTarget: [Double]? {
        guard case .array(let values)? = previewTargetValue, values.count == 4 else { return nil }
        let numbers = values.compactMap { v -> Double? in if case .number(let n) = v { n } else { nil } }
        return numbers.count == 4 ? numbers : nil
    }
}

/// Champs d'un rapport de feedback.
public struct FeedbackPreviewDTO: Codable, Sendable, Equatable, Hashable {
    public let kind: String
    public let subject: String?
    public let expected: String?
    public let actual: String?
    public let workaround: String?
}

/// Plan des derniers tours joint par "Include the conversation".
public struct FeedbackTraceDTO: Codable, Sendable, Equatable, Hashable {
    public let turns: UInt32
    public let textTurns: UInt32?
    public let truncated: Bool?
    public let entries: [FeedbackTraceEntryDTO]?
    enum CodingKeys: String, CodingKey {
        case turns, truncated, entries
        case textTurns = "text_turns"
    }
}

public struct FeedbackTraceEntryDTO: Codable, Sendable, Equatable, Hashable {
    public let type: String
    public let turn: UInt32?
    public let tool: String?
    public let outcome: String?
    public let durationMs: UInt64?
    public let length: UInt32?
    public let text: String?
    enum CodingKeys: String, CodingKey {
        case type, turn, tool, outcome, length, text
        case durationMs = "duration_ms"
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

extension TimelinePage {
    /// Lossy `items`: one item this app cannot read (a newer kind, a field of another shape) is
    /// skipped and logged instead of failing the whole page, which blanked the thread and made the
    /// app fetch it again forever.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        thread = try c.decode(ThreadSummary.self, forKey: .thread)
        items = try c.decodeIfPresent(LossyTurnItems.self, forKey: .items)?.items ?? []
        hasEarlier = try c.decodeIfPresent(Bool.self, forKey: .hasEarlier) ?? false
        gapBeforeOrdinal = try c.decodeIfPresent(UInt64.self, forKey: .gapBeforeOrdinal)
        totalItems = try c.decodeIfPresent(UInt64.self, forKey: .totalItems) ?? UInt64(items.count)
    }
}

/// Decodes an array of turn items, skipping (and logging) the elements that do not decode.
struct LossyTurnItems: Decodable {
    let items: [TurnItem]
    /// Elements skipped (tests).
    let skipped: Int

    /// Reads nothing, so it decodes from any element (object, string, null) and moves past it.
    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        var items: [TurnItem] = []
        var skipped = 0
        while !c.isAtEnd {
            do {
                items.append(try c.decode(TurnItem.self))
            } catch {
                // Move past the element: an unkeyed container only advances on a successful decode.
                _ = try? c.decode(Skip.self)
                skipped += 1
                FondationStoreViewModel.diagnostic?("[store] skipped a timeline item that does not decode: \(error)")
            }
        }
        self.items = items
        self.skipped = skipped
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
    /// Ancien chemin d'un fichier renommé.
    public var previousPath: String? = nil

    enum CodingKeys: String, CodingKey {
        case path, status, added, removed, hunks
        case previousPath = "previous_path"
    }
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
    /// `hasUpstream` / `hasPrimaryRemote` (absents d'un démon plus ancien).
    public var hasUpstream: Bool? = nil
    public var hasRemote: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case isRepo = "is_repo"
        case branch
        case dirtyFiles = "dirty_files"
        case ahead, behind
        case pushHooks = "push_hooks"
        case hasUpstream = "has_upstream"
        case hasRemote = "has_remote"
    }
}

public struct GitBranchRef: Codable, Identifiable, Sendable, Equatable {
    public var id: String { name }
    public let name: String
    public let isCurrent: Bool
    public let isRemote: Bool
    /// Worktree où la branche est extraite, s'il y en a un.
    public var worktreePath: String? = nil

    enum CodingKeys: String, CodingKey {
        case name
        case isCurrent = "is_current"
        case isRemote = "is_remote"
        case worktreePath = "worktree_path"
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
    /// Étiquettes GitHub (clé ajoutée par le daemon, absente sur les anciens daemons).
    public let labels: [String]?
    /// Relecteurs demandés ou ayant relu.
    public let reviewers: [String]?
    /// Tête de la PR (headRefOid), renvoyée telle quelle pour une fusion gardée.
    public let headSha: String?
    enum CodingKeys: String, CodingKey {
        case summary, body, checks, comments, labels, reviewers
        case headSha = "head_sha"
    }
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
    /// `headless` : onglet du navigateur du démon, regardé par `/api/preview-stream`.
    public var headless: Bool?
    public var threadId: String?

    enum CodingKeys: String, CodingKey {
        case tabId = "tab_id"
        case url, title, width, height, appearance, headless
        case threadId = "thread_id"
    }
}

/// Un champ d'une carte secret à plusieurs valeurs.
public struct SecretRequestFieldDTO: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let label: String
    public let placeholder: String?
    /// `false` : la saisie reste visible (un email, par exemple).
    public let secret: Bool?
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
    /// `fastMode` / `serviceTier` "Fast" : le sélecteur montre Standard / Fast seulement si vrai.
    public let supportsFastMode: Bool?
    /// `agent` (OpenCode : `build`, `plan`) : ligne "Agent" du sélecteur, le premier par défaut.
    public let agents: [String]?
    /// [wave19] Descripteurs `select` génériques (lignes de la section Options de Thread settings).
    public let options: [ModelSelectDescriptor]?
    /// Niveaux d'effort du modèle (manifeste, catalogue Codex), parmi low/medium/high/xhigh/max.
    /// nil ou vide : liste inconnue (démon ancien) ou modèle sans effort (Haiku 4.5, Thinking seul).
    public let efforts: [String]?
    /// Effort par défaut du modèle (`isDefault` du manifeste, `default_reasoning_level` Codex).
    public let defaultEffort: String?
    /// Fournisseur amont d'un modèle qu'un agent route ailleurs (OpenCode `azure/...` : « Azure »).
    /// Le sélecteur groupe et sous-titre le nom court avec ; l'id complet reste dans `id`.
    public var upstream: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, label, agents, options, efforts, upstream
        case contextWindow = "context_window"
        case supportsReasoning = "supports_reasoning"
        case supportsFastMode = "supports_fast_mode"
        case defaultEffort = "default_effort"
    }

    public init(id: String, label: String, contextWindow: UInt32 = 200_000, supportsReasoning: Bool = true,
                supportsFastMode: Bool? = nil, agents: [String]? = nil, options: [ModelSelectDescriptor]? = nil,
                efforts: [String]? = nil, defaultEffort: String? = nil, upstream: String? = nil) {
        self.upstream = upstream
        self.id = id
        self.label = label
        self.contextWindow = contextWindow
        self.supportsReasoning = supportsReasoning
        self.supportsFastMode = supportsFastMode
        self.agents = agents
        self.options = options
        self.efforts = efforts
        self.defaultEffort = defaultEffort
    }
}

/// [wave19] Descripteur d'option `select` d'un modèle : libellé facultatif (écran de choix titré
/// « Option » sans libellé), choix, choix par défaut (le premier sinon).
public struct ModelSelectDescriptor: Codable, Sendable, Hashable, Identifiable {
    public struct Choice: Codable, Sendable, Hashable, Identifiable {
        public let id: String
        public let label: String
    }
    public let id: String
    public let label: String?
    public let choices: [Choice]
    public let `default`: String?
    public var defaultChoice: String? { `default` ?? choices.first?.id }
}

/// `WorkflowOpening` (ReadOnlyThreadTimeline `z1`).
public struct WorkflowOpeningDTO: Codable, Sendable, Equatable {
    public let title: String
    public let description: String?
    public let agents: String?
    public let phases: [WorkflowPhaseDTO]
    public let unphasedMembers: [WorkflowMemberDTO]
    public let script: String

    enum CodingKeys: String, CodingKey {
        case title, description, agents, phases, script
        case unphasedMembers = "unphased_members"
    }
}

public struct WorkflowPhaseDTO: Codable, Sendable, Equatable {
    public let title: String
    public let members: [WorkflowMemberDTO]
    /// `settledCount` : membres ni en attente ni en cours.
    public var settledCount: Int { members.filter(\.isSettled).count }
}

public struct WorkflowMemberDTO: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let status: String
    public let progress: String?
    public let childThreadId: String?

    public var isSettled: Bool { !["pending", "running", "waiting"].contains(status) }

    enum CodingKeys: String, CodingKey {
        case id, title, status, progress
        case childThreadId = "child_thread_id"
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
    /// `credentials` (Connect to load models) or `external` (setup outside the app) while no model is listed.
    public var authRequired: String? = nil
    /// `auth.subscriptionSharing`: signed in with a ChatGPT account whose plan pays for eligible usage.
    public var subscriptionSharing: Bool? = nil
    /// `auth.email`: account shown first in "ChatGPT sharing is on".
    public var authEmail: String? = nil
    /// Couleur, badge et typographie du compte ; `badgeText` = texte affiché.
    public var accentColor: String? = nil
    public var badgeLabel: String? = nil
    public var badgeText: String? = nil
    public var fontDesign: String? = nil
    public var fontWeight: String? = nil
    /// Dossier Claude (`CLAUDE_CONFIG_DIR`, `homePath`), `~` conservé.
    public var configDir: String? = nil
    /// Produit derrière l'instance pour son logo (`opencode`, `gemini`, `kiro`, `pi`...), lu du binaire
    /// ACP (toutes les instances ACP ont le driver `acp`). nil : le driver suffit.
    public var brand: String? = nil
    /// Binaire lancé par l'instance : chemin trouvé, sinon le nom cherché (ligne « Not found »).
    public var binary: String? = nil
    /// Origine de `models` : `agent` (liste en direct), `default` (modèle par défaut de l'agent seul),
    /// `signin` (l'agent demande une connexion), `unresponsive` (pas de réponse). nil : catalogue intégré.
    public var modelSource: String? = nil
    /// Heure Unix (secondes) de la dernière liste lue chez le fournisseur.
    public var modelsRefreshedAt: Double? = nil
    /// What the provider can do; read here for coordinator mode (#12).
    public var capabilities: ProviderCapabilityFlags? = nil

    /// Clé de logo : la marque, sinon le driver (`claude`, `codex`), sinon l'id d'instance.
    public var logoKey: String { brand ?? (driverKind == "acp" ? instanceId : driverKind) }

    enum CodingKeys: String, CodingKey {
        case brand, binary, capabilities
        case modelSource = "model_source"
        case modelsRefreshedAt = "models_refreshed_at"
        case instanceId = "instance_id"
        case label
        case driverKind = "driver_kind"
        case available, version
        case defaultModel = "default_model"
        case models
        case authRequired = "auth_required"
        case subscriptionSharing = "subscription_sharing"
        case authEmail = "auth_email"
        case accentColor = "accent_color"
        case badgeLabel = "badge_label"
        case badgeText = "badge_text"
        case fontDesign = "font_design"
        case fontWeight = "font_weight"
        case configDir = "config_dir"
    }

    public var appearance: ProviderAppearance {
        ProviderAppearance(accentColor: accentColor, badgeLabel: badgeText ?? badgeLabel, fontDesign: fontDesign, fontWeight: fontWeight)
    }
}

/// The provider capabilities the apps read (the daemon sends more).
public struct ProviderCapabilityFlags: Codable, Sendable, Equatable {
    /// The agent takes Fondation's MCP servers: needed for coordinator mode (#12).
    public var canInjectMcp: Bool?
    /// The agent has not said yet if it takes them: the daemon asks it at the switch.
    public var mcpUnchecked: Bool?
    enum CodingKeys: String, CodingKey { case canInjectMcp = "can_inject_mcp", mcpUnchecked = "mcp_unchecked" }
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
    /// "always" | "outside_local_network" | "never". Optional: older daemons do not send it, and
    /// a save that omits it keeps the daemon's default (always).
    public var deviceApproval: String?
    /// Kept so a save from this app never resets the daemon's preview tunnel switch.
    public var enablePreviewTunnel: Bool?
    /// "offer" | "switch" | "wait": what happens when an account reaches its limit.
    public var accountLimitAction: String?

    /// "auto" | "ask" | "queue" | "steer": Queue or Steer for a message sent during a turn, shared by
    /// the Mac and the iPhone (#11). Nil: never set (auto); an app then imports its old choice once.
    public var followUpMode: String?

    /// Sub-agents of one coordinator chat that run at once (#12). Nil: an older daemon (4).
    public var coordinatorMaxChildren: Int?
    /// Turns one provider account runs at once across every chat (#12). Nil: an older daemon (6).
    public var maxTurnsPerAccount: Int?

    /// Settings > Accounts > When an account reaches its limit.
    public var limitAction: String {
        get { accountLimitAction ?? "offer" }
        set { accountLimitAction = newValue }
    }

    /// Settings > Sharing & access > Approve new devices.
    public var deviceApprovalMode: String {
        get { deviceApproval ?? "always" }
        set { deviceApproval = newValue }
    }

    enum CodingKeys: String, CodingKey {
        case deviceApproval = "device_approval"
        case enablePreviewTunnel = "enable_preview_tunnel"
        case accountLimitAction = "account_limit_action"
        case followUpMode = "follow_up_mode"
        case coordinatorMaxChildren = "coordinator_max_children"
        case maxTurnsPerAccount = "max_turns_per_account"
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
    }
}

public struct McpServerConfig: Codable, Identifiable, Sendable, Equatable {
    public var id: String { name }
    public var name: String
    public var transport: String
    public var commandOrUrl: String
    public var args: [String]
    public var enabled: Bool
    /// Environment variables for a command server.
    public var env: [String: String]
    /// HTTP headers for a URL server.
    public var headers: [String: String]
    /// Names marked "Secret": the daemon sends their values back empty.
    public var secretKeys: [String]
    /// "Client registration: Manual". nil = Automatic.
    public var oauth: McpServerOAuth?

    enum CodingKeys: String, CodingKey {
        case name, transport, args, enabled, env, headers, oauth
        case commandOrUrl = "command_or_url"
        case secretKeys = "secret_keys"
    }

    public init(name: String, transport: String, commandOrUrl: String, args: [String], enabled: Bool,
                env: [String: String] = [:], headers: [String: String] = [:], secretKeys: [String] = [],
                oauth: McpServerOAuth? = nil) {
        self.name = name
        self.transport = transport
        self.commandOrUrl = commandOrUrl
        self.args = args
        self.enabled = enabled
        self.env = env
        self.headers = headers
        self.secretKeys = secretKeys
        self.oauth = oauth
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        transport = try c.decode(String.self, forKey: .transport)
        commandOrUrl = try c.decode(String.self, forKey: .commandOrUrl)
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        headers = try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        secretKeys = try c.decodeIfPresent([String].self, forKey: .secretKeys) ?? []
        oauth = try c.decodeIfPresent(McpServerOAuth.self, forKey: .oauth)
    }
}

/// Client registered by hand with the server's OAuth provider.
/// The daemon sends the secret back empty with `clientSecretSaved`; an empty secret keeps it.
public struct McpServerOAuth: Codable, Sendable, Equatable {
    public var clientId: String
    public var clientSecret: String
    public var issuer: String?
    public var tokenEndpoint: String?
    public var clientSecretSaved: Bool

    enum CodingKeys: String, CodingKey {
        case issuer
        case clientId = "client_id"
        case clientSecret = "client_secret"
        case tokenEndpoint = "token_endpoint"
        case clientSecretSaved = "client_secret_saved"
    }

    public init(clientId: String, clientSecret: String = "", issuer: String? = nil, tokenEndpoint: String? = nil,
                clientSecretSaved: Bool = false) {
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.issuer = issuer
        self.tokenEndpoint = tokenEndpoint
        self.clientSecretSaved = clientSecretSaved
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clientId = try c.decodeIfPresent(String.self, forKey: .clientId) ?? ""
        clientSecret = try c.decodeIfPresent(String.self, forKey: .clientSecret) ?? ""
        issuer = try c.decodeIfPresent(String.self, forKey: .issuer)
        tokenEndpoint = try c.decodeIfPresent(String.self, forKey: .tokenEndpoint)
        clientSecretSaved = try c.decodeIfPresent(Bool.self, forKey: .clientSecretSaved) ?? false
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
    /// Auteur du passage : `user` ou `agent` (daemon récent), nil sinon.
    public var source: String? = nil

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case threadTitle = "thread_title"
        case ordinal, snippet, source
        case scoreMillis = "score_millis"
    }
}

public struct PairingResponse: Codable, Sendable, Equatable {
    public let uri: String
    public let fingerprint: String
}


public extension ThreadSummary {
    /// Badge de liste (thread-list-v2-items) : « Approval » pour une approbation, « Input » pour une
    /// question. Un daemon ancien sans `pending_request_kind` garde « Approval ».
    var waitsOnApproval: Bool { pendingApprovals > 0 && pendingRequestKind != "user_input" }
}
