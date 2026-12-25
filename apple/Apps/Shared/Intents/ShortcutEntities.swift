import AppIntents
import FondationKit
import Foundation

// What a shortcut can pick, pass on and read: chats, projects, worktrees, agents and requests.

// MARK: Chat

enum ChatState: String, AppEnum {
    case needsApproval, needsAnswer, working, failed, idle

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Chat State"
    static let caseDisplayRepresentations: [ChatState: DisplayRepresentation] = [
        .needsApproval: "Needs approval", .needsAnswer: "Needs an answer", .working: "Working", .failed: "Failed", .idle: "Idle",
    ]
}

struct ChatEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Chat", numericFormat: "\(placeholder: .int) chats")
    static let defaultQuery = ChatEntityQuery()

    let id: String
    @Property(title: "Title") var title: String
    @Property(title: "Project") var project: String
    @Property(title: "Branch") var branch: String?
    @Property(title: "State") var state: ChatState
    @Property(title: "Pinned") var isPinned: Bool

    init(_ c: ShortcutDirectory.Chat) {
        id = c.id
        title = c.title
        project = c.projectName
        branch = c.branch
        state = ChatState(rawValue: c.phase.rawValue) ?? .idle
        isPinned = c.pinned
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: project.isEmpty ? nil : "\(project)",
                              image: .init(systemName: isPinned ? "pin" : "bubble.left"))
    }
}

struct ChatEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [ChatEntity] {
        // The saved list first: a shortcut that names its chat starts without waiting for the Mac.
        try await ShortcutDirectory.chosenChats(identifiers, saved: ShortcutService.saved, thread: ShortcutService.thread).map(ChatEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [ChatEntity] {
        try await ShortcutService.known().chats(matching: string).map(ChatEntity.init)
    }

    /// Pinned chats, then the latest.
    @MainActor
    func suggestedEntities() async throws -> [ChatEntity] {
        try await ShortcutService.known().chats.prefix(30).map(ChatEntity.init)
    }
}

// MARK: Project, worktree, agent

struct ProjectEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Project"
    static let defaultQuery = ProjectEntityQuery()

    let id: String
    @Property(title: "Name") var name: String
    @Property(title: "Folder") var folder: String

    init(_ p: ShortcutDirectory.Item) {
        id = p.id
        name = p.name
        folder = p.detail ?? ""
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: .init(systemName: "folder"))
    }
}

struct ProjectEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [ProjectEntity] {
        try await ShortcutDirectory.chosenItems(identifiers, saved: ShortcutService.saved?.projects) {
            try await ShortcutService.known().projects
        }.map(ProjectEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [ProjectEntity] {
        try await ShortcutService.known().projects(matching: string).map(ProjectEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [ProjectEntity] {
        try await ShortcutService.known().projects.map(ProjectEntity.init)
    }
}

struct WorktreeEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Worktree"
    static let defaultQuery = WorktreeEntityQuery()

    /// Its folder on the Mac.
    let id: String
    @Property(title: "Branch") var branch: String
    @Property(title: "Project") var project: String

    init(_ w: ShortcutDirectory.Item) {
        id = w.id
        branch = w.name
        project = w.detail ?? ""
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(branch)", subtitle: "\(project)", image: .init(systemName: "arrow.triangle.branch"))
    }
}

struct WorktreeEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [WorktreeEntity] {
        try await ShortcutDirectory.chosenItems(identifiers, saved: ShortcutService.saved?.worktrees) {
            try await ShortcutService.known().worktrees
        }.map(WorktreeEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [WorktreeEntity] {
        let d = try await ShortcutService.known()
        let found = Set(d.chats(matching: string).compactMap(\.worktreePath))
        return d.worktrees.filter { found.contains($0.id) }.map(WorktreeEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [WorktreeEntity] {
        try await ShortcutService.known().worktrees.map(WorktreeEntity.init)
    }
}

struct AgentEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Agent"
    static let defaultQuery = AgentEntityQuery()

    let id: String
    @Property(title: "Name") var name: String

    init(_ a: ShortcutDirectory.Item) {
        id = a.id
        name = a.name
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: .init(systemName: "cpu"))
    }
}

struct AgentEntityQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [AgentEntity] {
        try await ShortcutDirectory.chosenItems(identifiers, saved: ShortcutService.saved?.agents) {
            try await ShortcutService.known(agents: true).agents
        }.map(AgentEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [AgentEntity] {
        try await ShortcutService.known(agents: true).agents.map(AgentEntity.init)
    }
}

// MARK: Request

/// One approval that waits. Its id names the chat and the request, so an answer never slides to a
/// newer request of the same chat.
struct RequestEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Request", numericFormat: "\(placeholder: .int) requests")
    static let defaultQuery = RequestEntityQuery()

    let id: String
    @Property(title: "Action") var action: String
    @Property(title: "Details") var details: String?
    @Property(title: "Chat") var chat: String
    @Property(title: "Risk") var risk: String?

    init(_ r: ShortcutRequest) {
        id = r.id
        action = r.headline
        details = r.target
        chat = r.chatTitle
        risk = r.risk
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(details ?? action)", subtitle: "\(chat)", image: .init(systemName: "hand.raised"))
    }
}

struct RequestEntityQuery: EntityQuery {
    /// Only requests still open: one already answered is not found, so nothing is answered in its place.
    @MainActor
    func entities(for identifiers: [String]) async throws -> [RequestEntity] {
        try await ShortcutService.requests().filter { identifiers.contains($0.id) }.map(RequestEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [RequestEntity] {
        try await ShortcutService.requests().map(RequestEntity.init)
    }
}

// MARK: Status

struct StatusEntity: TransientAppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Mac Status"

    @Property(title: "Mac") var mac: String
    @Property(title: "Reachable") var isReachable: Bool
    @Property(title: "Working Chats") var workingChats: Int
    @Property(title: "Chats That Need You") var waitingChats: Int

    init() {
        mac = ""
        isReachable = false
        workingChats = 0
        waitingChats = 0
    }

    init(_ d: ShortcutDirectory) {
        self.init()
        mac = d.macName
        isReachable = true
        workingChats = d.chats(.working).count
        waitingChats = d.chats(.needsYou).count
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(mac)", subtitle: isReachable ? "\(workingChats) working, \(waitingChats) need you" : "Not reachable")
    }
}
