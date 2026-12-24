import FondationWidgetCore
import Foundation

// The main chat (#28): one conversation that oversees every other chat of the daemon.
// Contract: docs/specs/2026-12-23-main-chat.md. Its name is the daemon's, never written here.

public enum MainChat {
    /// A fixed id: there is one main chat per daemon.
    public static let threadId = "thr_main_chat"

    public static func isMain(_ thread: ThreadSummary) -> Bool { thread.id == threadId }
}

/// `GET /api/main-chat`.
public struct MainChatStatus: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let name: String
    public let threadId: String?

    enum CodingKeys: String, CodingKey {
        case enabled, name
        case threadId = "thread_id"
    }

    public init(enabled: Bool, name: String, threadId: String?) {
        self.enabled = enabled
        self.name = name
        self.threadId = threadId
    }

    public enum Offer: Sendable, Equatable {
        /// Never opened: one quiet row opens it.
        case open
        case on
        /// Turned off in Settings: its thread is a plain chat.
        case off
    }

    public var offer: Offer { enabled ? .on : threadId == nil ? .open : .off }
}

// MARK: - `chat_updates`

/// The updates of one item. One that cannot be read is left out, the others stay.
public struct ChatUpdateList: Codable, Sendable, Equatable {
    public let all: [ChatUpdateDTO]

    private struct Lossy: Decodable {
        let value: ChatUpdateDTO?
        init(from decoder: Decoder) throws { value = try? ChatUpdateDTO(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        all = try decoder.singleValueContainer().decode([Lossy].self).compactMap(\.value)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(all)
    }
}

/// What happened in another chat. `title` and `detail` are that chat's words: plain text.
public struct ChatUpdateDTO: Codable, Sendable, Equatable, Identifiable {
    public let key: String
    /// See `happened`.
    public let event: String
    public let threadId: String
    public let title: String
    public let projectId: String
    public let projectName: String
    public let runId: String
    public let atMs: Int64
    public let decision: ChatDecisionDTO?
    public let detail: String?
    public let resetAtMs: Int64?
    /// The state is over: answered here or elsewhere, resumed, stopped.
    public let clearedAtMs: Int64?
    public let refs: [ChatRefDTO]

    public var id: String { key }

    public enum Event: Sendable, Equatable { case needsDecision, blocked, failed, finished, other }

    public var happened: Event {
        switch event {
        case "needs_decision": .needsDecision
        case "blocked": .blocked
        case "failed": .failed
        case "finished": .finished
        default: .other
        }
    }

    /// A decision still waits for the person.
    public var isOpen: Bool { happened == .needsDecision && clearedAtMs == nil }

    enum CodingKeys: String, CodingKey {
        case key, event, title, decision, detail, refs
        case threadId = "thread_id"
        case projectId = "project_id"
        case projectName = "project_name"
        case runId = "run_id"
        case atMs = "at_ms"
        case resetAtMs = "reset_at_ms"
        case clearedAtMs = "cleared_at_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        event = try c.decode(String.self, forKey: .event)
        threadId = try c.decode(String.self, forKey: .threadId)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? ""
        runId = try c.decodeIfPresent(String.self, forKey: .runId) ?? ""
        atMs = try c.decodeIfPresent(Int64.self, forKey: .atMs) ?? 0
        decision = try c.decodeIfPresent(ChatDecisionDTO.self, forKey: .decision)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        resetAtMs = try c.decodeIfPresent(Int64.self, forKey: .resetAtMs)
        clearedAtMs = try c.decodeIfPresent(Int64.self, forKey: .clearedAtMs)
        refs = (try? c.decodeIfPresent([ChatRefDTO].self, forKey: .refs)) ?? []
    }
}

/// The exact decision a chat waits for.
public struct ChatDecisionDTO: Codable, Sendable, Equatable {
    /// `approval`, `user_input`, `secret`, `feedback`, `plan`, `link`, `handoff`.
    public let kind: String
    /// The request to answer, or the plan's item id for `plan`.
    public let requestId: String
    public let question: String
    public let command: String?
    public let options: [String]
    /// Above 1, only the first question is in `question`.
    public let questionCount: Int

    enum CodingKeys: String, CodingKey {
        case kind, question, command, options
        case requestId = "request_id"
        case questionCount = "question_count"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        requestId = try c.decode(String.self, forKey: .requestId)
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        command = try c.decodeIfPresent(String.self, forKey: .command)
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
        questionCount = try c.decodeIfPresent(Int.self, forKey: .questionCount) ?? 1
    }
}

/// A media or artifact item of the other chat. Nothing is copied.
public struct ChatRefDTO: Codable, Sendable, Equatable, Identifiable {
    public let itemId: String
    public let title: String?
    public let media: [MediaFileDTO]
    public let artifact: ArtifactCardDTO?

    public var id: String { itemId }

    enum CodingKeys: String, CodingKey {
        case title, media, artifact
        case itemId = "item_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemId = try c.decode(String.self, forKey: .itemId)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        media = try c.decodeIfPresent([MediaFileDTO].self, forKey: .media) ?? []
        artifact = try c.decodeIfPresent(ArtifactCardDTO.self, forKey: .artifact)
    }
}

extension ChatUpdateDTO {
    func requestItem(fetched: TurnItem?) -> TurnItem? {
        guard isOpen else { return nil }
        return decision?.requestItem(fetched: fetched, threadId: threadId, runId: runId, atMs: atMs)
    }
}

extension ChatDecisionDTO {
    /// The request as an item of the chat that asks, for the request cards. `fetched` is the real
    /// item; without it, an approval or one question is rebuilt from the decision, which holds all
    /// their card needs. A form, a secret, a plan waits for the real one, and so does every request
    /// about a saved secret: what is rebuilt could offer an answer it does not take.
    func requestItem(fetched: TurnItem?, threadId: String, runId: String = "", atMs: Int64) -> TurnItem? {
        if let fetched { return fetched }
        guard !SecretApprovalID.matches(requestId) else { return nil }
        var kind: [String: Any] = ["request_id": requestId]
        switch self.kind {
        case "approval":
            kind["type"] = "approval_request"
            kind["title"] = question
            kind["command"] = command
        case "user_input" where questionCount == 1:
            kind["type"] = "user_input_request"
            kind["prompt"] = question
            kind["options"] = options
        default:
            return nil
        }
        let item: [String: Any] = ["id": requestId, "thread_id": threadId, "run_id": runId, "ordinal": 0,
                                   "created_at_ms": atMs, "updated_at_ms": atMs, "kind": kind]
        guard let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
        return try? JSONDecoder().decode(TurnItem.self, from: data)
    }
}

// MARK: - The live view

/// `GET /api/main-chat/overview`.
public struct MainChatOverview: Codable, Sendable, Equatable {
    /// In the order the view lists them.
    public enum State: String, Sendable, CaseIterable { case waiting, blocked, failed, running, queued, finished }

    public struct Chat: Codable, Sendable, Equatable, Identifiable {
        public let threadId: String
        public let title: String
        public let projectId: String
        public let projectName: String
        /// See `phase`.
        public let state: String
        public let sinceMs: Int64
        public let waitsFor: [ChatDecisionDTO]
        public let detail: String?
        public let resetAtMs: Int64?
        public let parentThreadId: String?
        public let startedByMainChat: Bool
        public let queuedMessages: Int

        public var id: String { threadId }
        /// A state this app does not know reads as running.
        public var phase: State { State(rawValue: state) ?? .running }

        enum CodingKeys: String, CodingKey {
            case title, state, detail
            case threadId = "thread_id"
            case projectId = "project_id"
            case projectName = "project_name"
            case sinceMs = "since_ms"
            case waitsFor = "waits_for"
            case resetAtMs = "reset_at_ms"
            case parentThreadId = "parent_thread_id"
            case startedByMainChat = "started_by_main_chat"
            case queuedMessages = "queued_messages"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            threadId = try c.decode(String.self, forKey: .threadId)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
            projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? ""
            state = try c.decodeIfPresent(String.self, forKey: .state) ?? ""
            sinceMs = try c.decodeIfPresent(Int64.self, forKey: .sinceMs) ?? 0
            waitsFor = try c.decodeIfPresent([ChatDecisionDTO].self, forKey: .waitsFor) ?? []
            detail = try c.decodeIfPresent(String.self, forKey: .detail)
            resetAtMs = try c.decodeIfPresent(Int64.self, forKey: .resetAtMs)
            parentThreadId = try c.decodeIfPresent(String.self, forKey: .parentThreadId)
            startedByMainChat = try c.decodeIfPresent(Bool.self, forKey: .startedByMainChat) ?? false
            queuedMessages = try c.decodeIfPresent(Int.self, forKey: .queuedMessages) ?? 0
        }
    }

    public struct Section: Sendable, Equatable, Identifiable {
        public let state: State
        public let chats: [Chat]
        /// Chats of this state, those the daemon left out included.
        public let count: Int
        public var id: String { state.rawValue }
    }

    public let atMs: Int64
    public let rev: String
    public let counts: [String: Int]
    public let chats: [Chat]
    public let more: Int

    enum CodingKeys: String, CodingKey {
        case rev, counts, chats, more
        case atMs = "at_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        atMs = try c.decodeIfPresent(Int64.self, forKey: .atMs) ?? 0
        rev = try c.decodeIfPresent(String.self, forKey: .rev) ?? ""
        counts = try c.decodeIfPresent([String: Int].self, forKey: .counts) ?? [:]
        chats = try c.decodeIfPresent([Chat].self, forKey: .chats) ?? []
        more = try c.decodeIfPresent(Int.self, forKey: .more) ?? 0
    }

    /// The states that have a chat, in the daemon's order.
    public var sections: [Section] {
        let byState = Dictionary(grouping: chats, by: \.phase)
        return State.allCases.compactMap { state in
            guard let list = byState[state] else { return nil }
            return Section(state: state, chats: list, count: max(list.count, counts[state.rawValue] ?? 0))
        }
    }
}

public enum MainChatWords {
    static func title(_ state: MainChatOverview.State) -> String {
        switch state {
        case .waiting: "Needs you"
        case .blocked: "Blocked"
        case .failed: "Failed"
        case .running: "Running"
        case .queued: "Queued"
        case .finished: "Finished"
        }
    }

    /// The one count a list row has room for. Nil when nothing goes on.
    public static func headline(_ counts: [String: Int]) -> String? {
        summary(counts.filter { $0.key != MainChatOverview.State.finished.rawValue }, limit: 1)
    }

    /// The states that matter most, first. Nil when there is nothing to say.
    public static func summary(_ counts: [String: Int], limit: Int = 2) -> String? {
        // A blocked chat waits by itself: it gives its place to a failure or to work in progress.
        let order: [MainChatOverview.State] = [.waiting, .failed, .blocked, .running, .queued, .finished]
        let parts = order.compactMap { state -> String? in
            guard let n = counts[state.rawValue], n > 0 else { return nil }
            return switch state {
            case .waiting: n == 1 ? "1 needs you" : "\(n) need you"
            default: "\(n) \(title(state).lowercased())"
            }
        }
        // What ended is news only when nothing else goes on.
        let live = counts[MainChatOverview.State.finished.rawValue].map { $0 > 0 } == true && parts.count > 1 ? parts.dropLast() : parts[...]
        return live.isEmpty ? nil : live.prefix(limit).joined(separator: ", ")
    }
}
