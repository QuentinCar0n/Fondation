import AppIntents
import FondationKit
import FondationWidgetCore
import Foundation

// The actions of the iPhone, iPad and Mac apps in Shortcuts and Siri (#3). "New Chat" differs per
// platform and lives beside each app; dictation is iPhone and iPad only.

// MARK: Chats

struct OpenChatIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Chat"
    #if os(iOS)
    static let description = IntentDescription("Opens a chat, with dictation on if you want. Nothing is sent.", categoryName: "Chats",
                                               searchKeywords: ["conversation", "thread", "dictate", "voice", "microphone"])
    #else
    static let description = IntentDescription("Opens a chat.", categoryName: "Chats", searchKeywords: ["conversation", "thread"])
    #endif

    @Parameter(title: "Chat") var target: ChatEntity
    #if os(iOS)
    /// Optional: an OpenIntent may require only its target.
    @Parameter(title: "Dictate") var dictate: Bool?

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$target)") { \.$dictate } }
    #else
    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$target)") }
    #endif

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if os(iOS)
        let speaks = dictate == true && MSGlobalVoice.isAvailable
        AppShortcutHost.shared.open(.chat(id: target.id, text: nil, dictate: speaks))
        if dictate == true, !speaks { throw ShortcutFailure.dictationOff }
        #else
        AppShortcutHost.shared.open(.chat(id: target.id, text: nil, dictate: false))
        #endif
        return .result()
    }
}

struct SendMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Send Message"
    static let description = IntentDescription("Sends a message to the agent of a chat.", categoryName: "Chats",
                                               searchKeywords: ["prompt", "task", "ask"], resultValueName: "Chat")
    /// Work starts on the Mac: the device is unlocked first.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Message", inputOptions: String.IntentInputOptions(multiline: true), requestValueDialog: "What do you want to send?")
    var message: String
    @Parameter(title: "Chat", requestValueDialog: "Which chat?") var chat: ChatEntity

    static var parameterSummary: some ParameterSummary { Summary("Send \(\.$message) to \(\.$chat)") }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<ChatEntity> & ProvidesDialog {
        let text = try ShortcutService.message(message)
        if let blocked = AppShortcutHost.shared.blocked { throw blocked }
        try await AppShortcutHost.shared.send(text, chatId: chat.id)
        return .result(value: chat, dialog: IntentDialog(full: "Sent to \(chat.title).", supporting: "Sent"))
    }
}

struct StartTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Task"
    static let description = IntentDescription("Creates a chat and sends its first message, without opening the app.", categoryName: "Chats",
                                               searchKeywords: ["new", "chat", "agent", "prompt"], resultValueName: "Chat")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Message", inputOptions: String.IntentInputOptions(multiline: true), requestValueDialog: "What is the task?")
    var message: String
    @Parameter(title: "Project", requestValueDialog: "Which project?") var project: ProjectEntity
    @Parameter(title: "Agent") var agent: AgentEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Start \(\.$message) in \(\.$project)") { \.$agent }
    }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<ChatEntity> & ProvidesDialog {
        let text = try ShortcutService.message(message)
        if let blocked = AppShortcutHost.shared.blocked { throw blocked }
        let directory = try? await ShortcutService.known()
        guard let defaults = directory?.defaults[project.id] else { throw directory == nil ? ShortcutFailure.unreachable : .noProject }
        let id = try await AppShortcutHost.shared.start(text, projectId: project.id, agentId: agent?.id, defaults: defaults)
        let chat = (try? await ShortcutService.directory())?.chats(ids: [id]).first
            ?? .started(id: id, text: text, projectId: project.id, projectName: project.name, runtimeMode: defaults.runtimeMode)
        return .result(value: ChatEntity(chat), dialog: IntentDialog(full: "Started in \(project.name).", supporting: "Started"))
    }
}

enum ChatFilter: String, AppEnum {
    case recent, pinned, working, needsYou

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Chat Filter"
    static let caseDisplayRepresentations: [ChatFilter: DisplayRepresentation] = [
        .recent: "Recent", .pinned: "Pinned", .working: "Working", .needsYou: "Needs you",
    ]
}

struct GetChatsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Chats"
    static let description = IntentDescription("Lists recent, pinned, working or waiting chats.", categoryName: "Status",
                                               searchKeywords: ["list", "active", "state"], resultValueName: "Chats")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Show", default: .recent) var filter: ChatFilter
    @Parameter(title: "Project") var project: ProjectEntity?
    @Parameter(title: "Limit", default: 10, inclusiveRange: (1, 50)) var limit: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$filter) chats") { \.$project; \.$limit }
    }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[ChatEntity]> {
        let kind = ShortcutDirectory.Filter(rawValue: filter.rawValue) ?? .recent
        return .result(value: try await ShortcutService.directory().chats(kind, projectId: project?.id, limit: limit).map(ChatEntity.init))
    }
}

struct GetStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Mac Status"
    static let description = IntentDescription("Tells if your Mac answers, and how many chats work or need you.", categoryName: "Status",
                                               searchKeywords: ["daemon", "online", "connection"], resultValueName: "Status")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<StatusEntity> & ProvidesDialog {
        do {
            let s = StatusEntity(try await ShortcutService.directory())
            return .result(value: s, dialog: IntentDialog(full: "\(s.mac) is on. \(s.workingChats) working, \(s.waitingChats) need you.",
                                                          supporting: "\(s.workingChats) working, \(s.waitingChats) need you"))
        } catch ShortcutFailure.unreachable {
            // A state to read, not an error: a shortcut can test "Reachable".
            let s = StatusEntity()
            s.mac = ShortcutDirectory.saved(for: ShortcutService.host.baseURL)?.macName ?? ""
            return .result(value: s, dialog: IntentDialog(full: "Your Mac can't be reached.", supporting: "Not reachable"))
        }
    }
}

// MARK: Requests

struct GetRequestsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Waiting Requests"
    static let description = IntentDescription("Lists what the agents ask you to allow.", categoryName: "Requests",
                                               searchKeywords: ["approval", "permission"], resultValueName: "Requests")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[RequestEntity]> {
        .result(value: try await ShortcutService.requests().map(RequestEntity.init))
    }
}

/// Allows one request, once. The device must be unlocked, the request is shown again just before, and
/// the answer goes to that request only.
struct AllowRequestIntent: AppIntent {
    static let title: LocalizedStringResource = "Allow Request"
    static let description = IntentDescription("Allows one request of an agent, once, after showing it to you.", categoryName: "Requests",
                                               searchKeywords: ["approve", "approval", "permission"])
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Request", requestValueDialog: "Which request?") var request: RequestEntity

    static var parameterSummary: some ParameterSummary { Summary("Allow \(\.$request)") }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Read again: the words confirmed are the ones the Mac holds now for this request.
        let open = try await ShortcutAnswer.current(request)
        guard open.isWhole else {
            // Too long for here, or without detail: it is answered in its chat.
            let words = IntentDialog("\(open.spokenSummary)\nOpen the chat to answer.")
            #if os(iOS)
            try await requestToContinueInForeground(words) { @MainActor in ShortcutAnswer.show(open) }
            #else
            try await requestConfirmation(actionName: .custom(acceptLabel: "Open", acceptAlternatives: [], denyLabel: "Not Now", denyAlternatives: [],
                                                              destructive: false), dialog: words)
            ShortcutAnswer.show(open)
            #endif
            return .result(dialog: IntentDialog(full: "Opening \(open.chatTitle).", supporting: "Opening"))
        }
        try await requestConfirmation(actionName: .custom(acceptLabel: "Allow", acceptAlternatives: [], denyLabel: "Not Now", denyAlternatives: [],
                                                          destructive: open.risk != nil),
                                      dialog: IntentDialog("\(open.spokenSummary)"))
        try await ShortcutAnswer.send(open, allow: true)
        return .result(dialog: IntentDialog(full: "Allowed in \(open.chatTitle).", supporting: "Allowed"))
    }
}

#if os(iOS)
extension AllowRequestIntent: ForegroundContinuableIntent {}
#endif

struct DeclineRequestIntent: AppIntent {
    static let title: LocalizedStringResource = "Decline Request"
    static let description = IntentDescription("Declines one request of an agent.", categoryName: "Requests",
                                               searchKeywords: ["refuse", "deny", "approval"])
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Request", requestValueDialog: "Which request?") var request: RequestEntity

    static var parameterSummary: some ParameterSummary { Summary("Decline \(\.$request)") }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let open = try await ShortcutAnswer.current(request)
        try await ShortcutAnswer.send(open, allow: false)
        return .result(dialog: IntentDialog(full: "Declined in \(open.chatTitle).", supporting: "Declined"))
    }
}

@MainActor
enum ShortcutAnswer {
    static func current(_ request: RequestEntity) async throws -> ShortcutRequest {
        guard let id = ShortcutRequest.split(request.id) else { throw ShortcutFailure.requestClosed }
        guard let open = try await ShortcutService.requests(inChat: id.threadId, title: request.chat).first(where: { $0.requestId == id.requestId })
        else { throw ShortcutFailure.requestClosed }
        return open
    }

    static func show(_ request: ShortcutRequest) {
        AppShortcutHost.shared.open(.chat(id: request.threadId, text: nil, dictate: false))
    }

    static func send(_ request: ShortcutRequest, allow: Bool) async throws {
        if let failure = await AppShortcutHost.shared.answer(request, allow: allow) { throw failure }
    }
}

// MARK: Project, worktree, pull request

struct OpenProjectIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Project"
    static let description = IntentDescription("Opens a new chat in a project.", categoryName: "Projects")

    @Parameter(title: "Project") var target: ProjectEntity

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$target)") }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        AppShortcutHost.shared.open(.project(id: target.id))
        return .result()
    }
}

struct OpenWorktreeIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Worktree"
    static let description = IntentDescription("Opens the latest chat of a worktree.", categoryName: "Projects", searchKeywords: ["branch"])

    @Parameter(title: "Worktree") var target: WorktreeEntity

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$target)") }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        AppShortcutHost.shared.open(.worktree(path: target.id))
        return .result()
    }
}

struct OpenPullRequestIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Pull Request"
    static let description = IntentDescription("Opens a pull request by its number.", categoryName: "Projects", searchKeywords: ["PR", "review"])
    static let openAppWhenRun = true

    @Parameter(title: "Number", inclusiveRange: (1, 10_000_000), requestValueDialog: "Which number?") var number: Int
    @Parameter(title: "Project") var project: ProjectEntity?

    static var parameterSummary: some ParameterSummary { Summary("Open pull request \(\.$number) in \(\.$project)") }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        AppShortcutHost.shared.open(.pullRequest(number: UInt64(max(1, number)), projectId: project?.id))
        return .result()
    }
}
