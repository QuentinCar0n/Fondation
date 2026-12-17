import SwiftUI

// Bots (docs/bots/SPEC.md): models mirrored from `crates/fondation-bots` (JSON in camelCase,
// enum values in snake_case). Decoding is tolerant: an unknown field is ignored and an unknown
// enum value becomes `.unknown(raw)`, so a newer daemon never breaks an older app.

/// A snake_case string enum from the daemon that keeps values it does not know.
public protocol BotWireEnum: Codable, Hashable, Sendable {
    /// Known values and their wire names.
    static var wireNames: [(Self, String)] { get }
    static func unknownValue(_ raw: String) -> Self
}

public extension BotWireEnum {
    init(wire: String) {
        self = Self.wireNames.first { $0.1 == wire }?.0 ?? Self.unknownValue(wire)
    }

    var wire: String {
        if let name = Self.wireNames.first(where: { $0.0 == self })?.1 { return name }
        // `.unknown(raw)`: its only associated value.
        return Mirror(reflecting: self).children.first?.value as? String ?? ""
    }

    init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wire)
    }
}

/// "screen_busy" -> "Screen busy": label of a value the app does not know yet.
func botWireLabel(_ raw: String) -> String {
    let words = raw.replacingOccurrences(of: "_", with: " ")
    return words.prefix(1).uppercased() + words.dropFirst()
}

/// Projects `prj_bot_<id>` hold the bots' home threads: hidden from project lists.
public func isBotProject(_ projectId: String) -> Bool {
    projectId.hasPrefix("prj_bot_")
}

public extension Project {
    /// Home project of a bot (`prj_bot_<id>`): never listed with the user's projects.
    var isBotProject: Bool { FondationKit.isBotProject(id) }
}

// MARK: - Enums

public enum BotStatus: BotWireEnum {
    case idle, working, waitingApproval, paused, blocked, stopped
    case unknown(String)

    public static let wireNames: [(BotStatus, String)] = [
        (.idle, "idle"), (.working, "working"), (.waitingApproval, "waiting_approval"),
        (.paused, "paused"), (.blocked, "blocked"), (.stopped, "stopped"),
    ]
    public static func unknownValue(_ raw: String) -> BotStatus { .unknown(raw) }

    /// Status label (spec 8.1).
    public var label: String {
        switch self {
        case .idle: "Idle"
        case .working: "Working"
        case .waitingApproval: "Needs your OK"
        case .paused: "Paused"
        case .blocked: "Needs attention"
        case .stopped: "Stopped"
        case .unknown(let raw): botWireLabel(raw)
        }
    }

    /// Color of the status dot.
    public var color: Color {
        switch self {
        case .idle, .unknown: Color.gray
        case .working: FondationPalette.workingBlue
        case .waitingApproval, .blocked: FondationPalette.amber
        case .paused: FondationPalette.terracotta
        case .stopped: FondationPalette.diffRed
        }
    }
}

public enum BotMode: BotWireEnum {
    case supervised, auto, fullAccess
    case unknown(String)

    public static let wireNames: [(BotMode, String)] = [
        (.supervised, "supervised"), (.auto, "auto"), (.fullAccess, "full_access"),
    ]
    public static func unknownValue(_ raw: String) -> BotMode { .unknown(raw) }
    /// The modes a user can pick.
    public static let allCases: [BotMode] = [.supervised, .auto, .fullAccess]

    public var title: String {
        switch self {
        case .supervised: "Supervised"
        case .auto: "Auto"
        case .fullAccess: "Full access"
        case .unknown(let raw): botWireLabel(raw)
        }
    }
}

/// Template of the "New bot" sheet (spec 8.1).
public enum BotTemplate: BotWireEnum {
    case assistant, opsNight, appOperator, empty
    case unknown(String)

    public static let wireNames: [(BotTemplate, String)] = [
        (.assistant, "assistant"), (.opsNight, "ops_night"), (.appOperator, "app_operator"), (.empty, "empty"),
    ]
    public static func unknownValue(_ raw: String) -> BotTemplate { .unknown(raw) }
    public static let allCases: [BotTemplate] = [.assistant, .opsNight, .appOperator, .empty]

    public var title: String {
        switch self {
        case .assistant: "Assistant"
        case .opsNight: "Ops at night"
        case .appOperator: "App operator"
        case .empty: "Empty"
        case .unknown(let raw): botWireLabel(raw)
        }
    }

    // What the daemon fills in for this template when the request leaves the field out
    // (`crates/fondation-bots/src/templates.rs`). The New bot sheet shows them before creating.

    public var presetPersona: String {
        switch self {
        case .assistant:
            "You are a personal assistant running on the user's Mac. You triage mail, manage the calendar, take notes and keep files tidy. You stay concise and ask before doing anything irreversible."
        case .opsNight:
            "You are a night ops agent. You run builds, tests and simulators while the user is away, watch for failures and leave a clear report of what passed, what failed and what you changed."
        case .appOperator:
            "You operate desktop apps on behalf of the user, one step at a time. You look at the screen before each action and describe what you are about to do. You only touch apps the user has explicitly allowed."
        case .empty, .unknown: ""
        }
    }

    public var presetMode: BotMode {
        switch self {
        case .assistant, .opsNight: .auto
        case .appOperator, .empty, .unknown: .supervised
        }
    }

    public var presetApps: [String] {
        switch self {
        case .assistant: ["com.apple.Safari", "com.apple.mail", "com.apple.iCal", "com.apple.finder", "com.apple.Notes"]
        case .opsNight: ["com.apple.Terminal", "com.apple.dt.Xcode", "com.apple.iphonesimulator"]
        case .appOperator, .empty, .unknown: []
        }
    }
}

/// Global bot settings in the daemon's KV store (`/api/kv/{key}`) and the defaults the daemon
/// uses while a key is unset (`crates/fondation-bots/src/store.rs`). `bots.stopped` belongs to
/// the supervisor: `/api/kv` refuses to write it.
public enum BotsKV {
    public static let stopped = "bots.stopped"
    /// JSON array of bundle IDs.
    public static let neverCapture = "bots.never_capture"
    /// JSON string, `StopHotkey` spec.
    public static let stopHotkey = "bots.stop_hotkey"
    /// JSON number of days.
    public static let journalRetentionDays = "bots.journal_retention_days"

    public static let defaultNeverCapture = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop",
        "com.apple.keychainaccess", "com.apple.Passwords",
    ]
    public static let defaultJournalRetentionDays = 14
    public static let journalRetentionRange = 1...365

    /// `bots.never_capture` value: an absent key (nil) or a value that is not a list of strings
    /// means the defaults, as on the daemon.
    public static func neverCaptureList(_ data: Data?) -> [String] {
        guard let data, let list = try? JSONDecoder().decode([String].self, from: data) else { return defaultNeverCapture }
        return list
    }

    /// `bots.journal_retention_days` value, default when absent or not a whole number of days.
    public static func journalRetentionDays(_ data: Data?) -> Int {
        guard let data, let n = try? JSONDecoder().decode(Int.self, from: data), n >= 0 else { return defaultJournalRetentionDays }
        return n
    }
}

public enum BotJournalDecision: BotWireEnum {
    case auto, approvedOnce, approvedSession, denied, timeout, blocked
    case unknown(String)

    public static let wireNames: [(BotJournalDecision, String)] = [
        (.auto, "auto"), (.approvedOnce, "approved_once"), (.approvedSession, "approved_session"),
        (.denied, "denied"), (.timeout, "timeout"), (.blocked, "blocked"),
    ]
    public static func unknownValue(_ raw: String) -> BotJournalDecision { .unknown(raw) }

    public var label: String {
        switch self {
        case .auto: "Automatic"
        case .approvedOnce: "Approved once"
        case .approvedSession: "Approved for the session"
        case .denied: "Denied"
        case .timeout: "Timed out"
        case .blocked: "Blocked"
        case .unknown(let raw): botWireLabel(raw)
        }
    }
}

public enum BotJournalOutcome: BotWireEnum {
    case ok, error, screenLocked, userTookControl, stopped, screenBusy
    case unknown(String)

    public static let wireNames: [(BotJournalOutcome, String)] = [
        (.ok, "ok"), (.error, "error"), (.screenLocked, "screen_locked"),
        (.userTookControl, "user_took_control"), (.stopped, "stopped"), (.screenBusy, "screen_busy"),
    ]
    public static func unknownValue(_ raw: String) -> BotJournalOutcome { .unknown(raw) }

    public var label: String {
        switch self {
        case .ok: "Done"
        case .error: "Failed"
        case .screenLocked: "Screen locked"
        case .userTookControl: "You took control"
        case .stopped: "Stopped"
        case .screenBusy: "Screen busy"
        case .unknown(let raw): botWireLabel(raw)
        }
    }
}

public enum BotInboxSource: BotWireEnum {
    case app, schedule, bot, imessage, telegram
    case unknown(String)

    public static let wireNames: [(BotInboxSource, String)] = [
        (.app, "app"), (.schedule, "schedule"), (.bot, "bot"), (.imessage, "imessage"), (.telegram, "telegram"),
    ]
    public static func unknownValue(_ raw: String) -> BotInboxSource { .unknown(raw) }
}

public enum BotInboxState: BotWireEnum {
    case pending, running, done, failed, interrupted
    case unknown(String)

    public static let wireNames: [(BotInboxState, String)] = [
        (.pending, "pending"), (.running, "running"), (.done, "done"), (.failed, "failed"), (.interrupted, "interrupted"),
    ]
    public static func unknownValue(_ raw: String) -> BotInboxState { .unknown(raw) }
}

/// Where an inbox entry came from: a webhook-triggered turn runs Supervised at most.
public enum BotInboxOrigin: BotWireEnum {
    case local, webhook
    case unknown(String)

    public static let wireNames: [(BotInboxOrigin, String)] = [(.local, "local"), (.webhook, "webhook")]
    public static func unknownValue(_ raw: String) -> BotInboxOrigin { .unknown(raw) }
}

// MARK: - Bot

/// `{"kind":"provider","providerInstanceId":...,"model":...}` or
/// `{"kind":"native","vendor":...,"model":...,"secretId":...}` (P2). Any other kind decodes too.
public struct BotEngineDTO: Codable, Hashable, Sendable {
    public var kind: String
    public var providerInstanceId: String?
    public var model: String?
    public var vendor: String?
    public var secretId: String?

    public init(kind: String, providerInstanceId: String? = nil, model: String? = nil, vendor: String? = nil, secretId: String? = nil) {
        self.kind = kind
        self.providerInstanceId = providerInstanceId
        self.model = model
        self.vendor = vendor
        self.secretId = secretId
    }

    public static func provider(_ instanceId: String, model: String) -> BotEngineDTO {
        BotEngineDTO(kind: "provider", providerInstanceId: instanceId, model: model)
    }

    /// A native engine: the daemon calls `vendor`'s API itself with the key stored as `secretId`.
    public static func native(vendor: String, model: String, secretId: String) -> BotEngineDTO {
        BotEngineDTO(kind: "native", model: model, vendor: vendor, secretId: secretId)
    }

    public var isNative: Bool { kind == "native" }
}

/// `{"kind":"session"}` in P1, `{"kind":"vm","vmId":...}` later.
public struct BotWorkspaceDTO: Codable, Hashable, Sendable {
    public var kind: String
    public var vmId: String?

    public init(kind: String = "session", vmId: String? = nil) {
        self.kind = kind
        self.vmId = vmId
    }
}

public struct BotPolicyDTO: Codable, Hashable, Sendable {
    public var allowedApps: [String]
    public var allowedFolders: [String]
    public var approvalTimeoutSecs: Int
    /// "Resume on its own" after the user took control (spec 4.2).
    public var autoResume: Bool

    public init(allowedApps: [String] = [], allowedFolders: [String] = [], approvalTimeoutSecs: Int = 1800, autoResume: Bool = true) {
        self.allowedApps = allowedApps
        self.allowedFolders = allowedFolders
        self.approvalTimeoutSecs = approvalTimeoutSecs
        self.autoResume = autoResume
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BotPolicyDTO()
        allowedApps = (try? c.decodeIfPresent([String].self, forKey: .allowedApps)) ?? d.allowedApps
        allowedFolders = (try? c.decodeIfPresent([String].self, forKey: .allowedFolders)) ?? d.allowedFolders
        approvalTimeoutSecs = (try? c.decodeIfPresent(Int.self, forKey: .approvalTimeoutSecs)) ?? d.approvalTimeoutSecs
        autoResume = (try? c.decodeIfPresent(Bool.self, forKey: .autoResume)) ?? d.autoResume
    }
}

public struct BotLimitsDTO: Codable, Hashable, Sendable {
    public var maxTurnSecs: Int
    public var maxActionsPerTurn: Int
    public var maxCostUsdPerDay: Double

    public init(maxTurnSecs: Int = 1800, maxActionsPerTurn: Int = 300, maxCostUsdPerDay: Double = 5) {
        self.maxTurnSecs = maxTurnSecs
        self.maxActionsPerTurn = maxActionsPerTurn
        self.maxCostUsdPerDay = maxCostUsdPerDay
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BotLimitsDTO()
        maxTurnSecs = (try? c.decodeIfPresent(Int.self, forKey: .maxTurnSecs)) ?? d.maxTurnSecs
        maxActionsPerTurn = (try? c.decodeIfPresent(Int.self, forKey: .maxActionsPerTurn)) ?? d.maxActionsPerTurn
        maxCostUsdPerDay = (try? c.decodeIfPresent(Double.self, forKey: .maxCostUsdPerDay)) ?? d.maxCostUsdPerDay
    }
}

/// A bot (`GET /api/bots`, Rust `model::Bot`). `pending` (inbox entries waiting) and
/// `screenHolder` (id of the bot driving the screen now, the same for every bot of the list)
/// come with the list only.
public struct Bot: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var avatar: String
    public var persona: String
    public var engine: BotEngineDTO
    public var mode: BotMode
    public var workspace: BotWorkspaceDTO
    public var policy: BotPolicyDTO
    public var limits: BotLimitsDTO
    public var homeThreadId: String
    public var status: BotStatus
    public var statusReason: String?
    public var createdAt: Int64
    public var updatedAt: Int64
    public var pending: Int?
    public var screenHolder: String?

    enum CodingKeys: String, CodingKey {
        case id, name, avatar, persona, engine, mode, workspace, policy, limits, homeThreadId
        case status, statusReason, createdAt, updatedAt, pending, screenHolder
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? id
        avatar = (try? c.decodeIfPresent(String.self, forKey: .avatar)) ?? ""
        persona = (try? c.decodeIfPresent(String.self, forKey: .persona)) ?? ""
        engine = (try? c.decodeIfPresent(BotEngineDTO.self, forKey: .engine)) ?? BotEngineDTO(kind: "")
        mode = (try? c.decodeIfPresent(BotMode.self, forKey: .mode)) ?? .supervised
        workspace = (try? c.decodeIfPresent(BotWorkspaceDTO.self, forKey: .workspace)) ?? BotWorkspaceDTO()
        policy = (try? c.decodeIfPresent(BotPolicyDTO.self, forKey: .policy)) ?? BotPolicyDTO()
        limits = (try? c.decodeIfPresent(BotLimitsDTO.self, forKey: .limits)) ?? BotLimitsDTO()
        homeThreadId = (try? c.decodeIfPresent(String.self, forKey: .homeThreadId)) ?? ""
        status = (try? c.decodeIfPresent(BotStatus.self, forKey: .status)) ?? .idle
        statusReason = try? c.decodeIfPresent(String.self, forKey: .statusReason)
        createdAt = (try? c.decodeIfPresent(Int64.self, forKey: .createdAt)) ?? 0
        updatedAt = (try? c.decodeIfPresent(Int64.self, forKey: .updatedAt)) ?? 0
        pending = try? c.decodeIfPresent(Int.self, forKey: .pending)
        screenHolder = try? c.decodeIfPresent(String.self, forKey: .screenHolder)
    }
}

/// `GET /api/bots/{id}`: the bot, its waiting and running inbox entries, the turn in progress.
public struct BotDetail: Decodable, Equatable, Sendable {
    public struct ActiveTurn: Decodable, Equatable, Sendable {
        public let inboxId: String
        public let actions: Int
    }

    public let bot: Bot
    public let pending: [BotInboxEntry]
    public let active: ActiveTurn?
    public let screenHolder: String?

    enum CodingKeys: String, CodingKey { case bot, pending, active, screenHolder }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bot = try c.decode(Bot.self, forKey: .bot)
        pending = (try? c.decodeIfPresent([BotInboxEntry].self, forKey: .pending)) ?? []
        active = try? c.decodeIfPresent(ActiveTurn.self, forKey: .active)
        screenHolder = try? c.decodeIfPresent(String.self, forKey: .screenHolder)
    }
}

/// Body of `POST /api/bots`.
public struct BotCreateRequest: Encodable, Sendable {
    public var name: String
    public var avatar: String
    public var template: BotTemplate
    public var engine: BotEngineDTO
    /// Left out (nil): the daemon uses the template's persona.
    public var persona: String?
    /// Left out (nil): the daemon uses the template's mode.
    public var mode: BotMode?

    public init(name: String, avatar: String, template: BotTemplate, engine: BotEngineDTO,
                persona: String? = nil, mode: BotMode? = nil) {
        self.name = name
        self.avatar = avatar
        self.template = template
        self.engine = engine
        self.persona = persona
        self.mode = mode
    }
}

/// A refused bot request: HTTP status (0 when the daemon did not answer), its message and the
/// daemon's stable `code` (`docs/bots/error-codes.json`; nil from an older daemon).
public struct BotsAPIError: Error, Equatable, Sendable {
    public let status: Int
    public let message: String
    public let code: String?

    public init(status: Int, message: String, code: String? = nil) {
        self.status = status
        self.message = message
        self.code = code
    }
}

// MARK: - Inbox and journal

public struct BotInboxEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let botId: String
    public let source: BotInboxSource
    public let sourceRef: String?
    public let coalesceKey: String?
    public let body: String
    public let state: BotInboxState
    public let createdAt: Int64
    public let startedAt: Int64?
    public let finishedAt: Int64?
    /// Entry re-queued after a daemon restart: the id of the entry the restart interrupted.
    public let relaunchOf: String?
    public let origin: BotInboxOrigin

    enum CodingKeys: String, CodingKey {
        case id, botId, source, sourceRef, coalesceKey, body, state, createdAt, startedAt, finishedAt, relaunchOf, origin
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        botId = (try? c.decodeIfPresent(String.self, forKey: .botId)) ?? ""
        source = (try? c.decodeIfPresent(BotInboxSource.self, forKey: .source)) ?? .app
        sourceRef = try? c.decodeIfPresent(String.self, forKey: .sourceRef)
        coalesceKey = try? c.decodeIfPresent(String.self, forKey: .coalesceKey)
        body = (try? c.decodeIfPresent(String.self, forKey: .body)) ?? ""
        state = (try? c.decodeIfPresent(BotInboxState.self, forKey: .state)) ?? .pending
        createdAt = (try? c.decodeIfPresent(Int64.self, forKey: .createdAt)) ?? 0
        startedAt = try? c.decodeIfPresent(Int64.self, forKey: .startedAt)
        finishedAt = try? c.decodeIfPresent(Int64.self, forKey: .finishedAt)
        relaunchOf = try? c.decodeIfPresent(String.self, forKey: .relaunchOf)
        origin = (try? c.decodeIfPresent(BotInboxOrigin.self, forKey: .origin)) ?? .local
    }
}

/// Any JSON value (the `target` of a journal entry).
public enum BotJSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([BotJSONValue])
    case object([String: BotJSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([BotJSONValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: BotJSONValue].self) { self = .object(o) }
        else { self = .null }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// Member of an object, nil otherwise.
    public subscript(key: String) -> BotJSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }
}

/// One tool call of a bot (`GET /api/bots/{id}/journal`, live `bot.journal`).
public struct BotJournalEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let botId: String
    public let inboxId: String
    public let tool: String
    public let target: BotJSONValue
    public let decision: BotJournalDecision
    public let outcome: BotJournalOutcome
    public let durationMs: Int64
    /// Path on the Mac: load the image with `botThumbURL(id)`.
    public let thumbPath: String?
    public let createdAt: Int64
    /// `hasThumb` when the daemon sends it instead of the Mac path.
    let hasThumbFlag: Bool?

    enum CodingKeys: String, CodingKey {
        case id, botId, inboxId, tool, target, decision, outcome, durationMs, thumbPath, createdAt
        case hasThumbFlag = "hasThumb"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        botId = (try? c.decodeIfPresent(String.self, forKey: .botId)) ?? ""
        inboxId = (try? c.decodeIfPresent(String.self, forKey: .inboxId)) ?? ""
        tool = (try? c.decodeIfPresent(String.self, forKey: .tool)) ?? ""
        target = (try? c.decodeIfPresent(BotJSONValue.self, forKey: .target)) ?? .null
        decision = (try? c.decodeIfPresent(BotJournalDecision.self, forKey: .decision)) ?? .unknown("")
        outcome = (try? c.decodeIfPresent(BotJournalOutcome.self, forKey: .outcome)) ?? .unknown("")
        durationMs = (try? c.decodeIfPresent(Int64.self, forKey: .durationMs)) ?? 0
        thumbPath = try? c.decodeIfPresent(String.self, forKey: .thumbPath)
        createdAt = (try? c.decodeIfPresent(Int64.self, forKey: .createdAt)) ?? 0
        hasThumbFlag = try? c.decodeIfPresent(Bool.self, forKey: .hasThumbFlag)
    }

    public var hasThumb: Bool { hasThumbFlag ?? !(thumbPath ?? "").isEmpty }
}

// MARK: - Helper

/// `GET /api/bots/helper`: whether FondationComputerHelper runs and has its permissions.
public struct BotHelperStatus: Codable, Equatable, Sendable {
    public let running: Bool
    public let accessibility: Bool?
    public let screenRecording: Bool?
    /// Needed for actions (takeover detection); nil from a daemon that does not report it yet.
    public let inputMonitoring: Bool?
    public let version: String?

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        running = (try? c.decodeIfPresent(Bool.self, forKey: .running)) ?? false
        accessibility = try? c.decodeIfPresent(Bool.self, forKey: .accessibility)
        screenRecording = try? c.decodeIfPresent(Bool.self, forKey: .screenRecording)
        inputMonitoring = try? c.decodeIfPresent(Bool.self, forKey: .inputMonitoring)
        version = try? c.decodeIfPresent(String.self, forKey: .version)
    }

    enum CodingKeys: String, CodingKey { case running, accessibility, screenRecording, inputMonitoring, version }
}

/// `POST /api/bots/helper/test`: Finder accessibility tree read, then one capture.
public struct BotHelperTestResult: Codable, Equatable, Sendable {
    public let axOk: Bool
    public let nodes: Int
    public let screenshotOk: Bool
    public let width: Int

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        axOk = (try? c.decodeIfPresent(Bool.self, forKey: .axOk)) ?? false
        nodes = (try? c.decodeIfPresent(Int.self, forKey: .nodes)) ?? 0
        screenshotOk = (try? c.decodeIfPresent(Bool.self, forKey: .screenshotOk)) ?? false
        width = (try? c.decodeIfPresent(Int.self, forKey: .width)) ?? 0
    }

    enum CodingKeys: String, CodingKey { case axOk, nodes, screenshotOk, width }
}

// MARK: - Sidebar

/// One row of the Bots section: avatar, name, status dot, unread badge.
public struct BotSidebarItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let avatar: String
    public let name: String
    public let status: BotStatus
    /// Cards waiting in the bot's home thread (its `pending_approvals`).
    public let unread: Int

    public static func make(bot: Bot, homeThread: ThreadSummary?) -> BotSidebarItem {
        BotSidebarItem(id: bot.id, avatar: bot.avatar, name: bot.name, status: bot.status,
                       unread: Int(homeThread?.pendingApprovals ?? 0))
    }
}
