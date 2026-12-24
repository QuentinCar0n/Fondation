import AppIntents
import AppKit
import FondationKit
import FondationWidgetCore

// Siri and Shortcuts on the Mac (#3). The intents live in Apps/Shared/Intents; this file sends, answers
// and opens through the store and the commands the main window already uses.
//
// An agent with a shell or the computer helper can run a shortcut on this Mac. An answer to a request
// therefore asks for Touch ID or the password every time, as "Always allow" does (HelperEventGuard).

typealias AppShortcutHost = MacShortcutHost

@MainActor
final class MacShortcutHost {
    static let shared = MacShortcutHost()

    private weak var store: FondationStoreViewModel?
    private var headless: FondationStoreViewModel?
    private let pending = PendingShortcutStore()
    /// Run id and key of a message whose answer was lost: the same words to the same chat are that message.
    private var unanswered: [String: (runId: String, key: String, at: Date)] = [:]
    /// Id and key of a new chat whose first message is not confirmed yet, by project and words.
    private var starting: [String: (chatId: String, key: String, at: Date)] = [:]

    /// Called once the main window is up; an action asked while the app was closed runs then.
    func attach(_ store: FondationStoreViewModel) {
        self.store = store
        headless = nil
        Task {
            try? await Task.sleep(for: .seconds(1))
            runPending()
        }
    }

    var baseURL: URL { store?.baseURL ?? FondationStoreViewModel.defaultBaseURL }
    /// The Mac app talks to its own service: nothing to pair or sign in to.
    var blocked: ShortcutFailure? { nil }

    // MARK: Send

    private func connectedStore() async throws -> FondationStoreViewModel {
        let s = store ?? headless ?? {
            let s = FondationStoreViewModel(baseURL: baseURL)
            s.draftRequested = true
            headless = s
            return s
        }()
        let deadline = Date().addingTimeInterval(ShortcutService.patience)
        while true {
            await s.refreshShell()
            if s.isConnected { return s }
            guard Date() < deadline, !Task.isCancelled else { throw ShortcutFailure.unreachable }
            try await Task.sleep(for: .milliseconds(700))
        }
    }

    func send(_ text: String, chatId: String) async throws {
        let store = try await connectedStore()
        // No mode: the chat keeps its own.
        try await deliver(text, chatId: chatId, runtimeMode: nil, store: store)
    }

    private func deliver(_ text: String, chatId: String, runtimeMode: String?, store: FondationStoreViewModel) async throws {
        unanswered = unanswered.filter { Date().timeIntervalSince($0.value.at) < 600 }
        let same = chatId + "\n" + text
        let ids = unanswered[same] ?? ("run_\(UUID().uuidString.prefix(8).lowercased())", "k_\(UUID().uuidString)", Date())
        unanswered[same] = ids
        // `sendTurn` tries a lost connection again by itself, with the same key.
        await store.sendTurn(text: text, threadId: chatId, runtimeMode: runtimeMode, runId: ids.runId, idempotencyKey: ids.key)
        switch OutboxSendOutcome.of(status: store.lastSendTurnStatus) {
        case .sent: unanswered[same] = nil
        case .refused:
            unanswered[same] = nil
            throw ShortcutFailure.refused(store.sendTurnFailure ?? "the message was not taken.")
        case .retryLater: throw ShortcutFailure.unreachable
        }
    }

    func start(_ text: String, projectId: String, agentId: String?, defaults: ShortcutDirectory.ProjectDefaults) async throws -> String {
        let store = try await connectedStore()
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        starting = starting.filter { Date().timeIntervalSince($0.value.at) < 600 }
        let same = projectId + "\n" + text
        let ids = starting[same] ?? ("thr_\(UUID().uuidString.prefix(8).lowercased())", "k_\(UUID().uuidString)", Date())
        starting[same] = ids
        let chatId = ids.chatId
        _ = await store.createThread(projectId: projectId, title: String(line.prefix(60)), provider: agentId ?? defaults.agentId,
                                     modelId: agentId == nil || agentId == defaults.agentId ? defaults.modelId : nil,
                                     runtimeMode: defaults.runtimeMode, threadId: chatId, idempotencyKey: ids.key, select: false)
        switch OutboxSendOutcome.of(status: store.lastCreateThreadStatus) {
        case .sent: break
        case .refused:
            starting[same] = nil
            throw ShortcutFailure.refused(store.createThreadFailure ?? "the chat was not created.")
        case .retryLater: throw ShortcutFailure.unreachable
        }
        try await deliver(text, chatId: chatId, runtimeMode: defaults.runtimeMode, store: store)
        starting[same] = nil
        return chatId
    }

    // MARK: Answer

    func answer(_ r: ShortcutRequest, allow: Bool) async -> ShortcutFailure? {
        guard await OwnerAuthentication.confirm(reason: allow ? "allow this request" : "decline this request") else { return .notConfirmedByOwner }
        guard let store = try? await connectedStore() else { return .unreachable }
        // Still open after the password: another window may have answered meanwhile.
        do {
            guard try await ShortcutService.requests(inChat: r.threadId, title: r.chatTitle).contains(where: { $0.requestId == r.requestId })
            else { return .requestClosed }
        } catch { return error as? ShortcutFailure ?? .unreachable }
        let taken = await store.respondApproval(threadId: r.threadId, requestId: r.requestId, mode: allow ? "once" : "deny")
        await store.refreshShell()
        return taken ? nil : .answerUnconfirmed
    }

    // MARK: Open

    func open(_ link: ShortcutLink) {
        pending.put(link)
        if store != nil { runPending() }
    }

    private func runPending() {
        guard let store, let link = pending.take() else { return }
        Task {
            await showMainWindow()
            await run(link, store: store)
        }
    }

    private func showMainWindow() async {
        NSApp.activate()
        if let w = BotsRouter.mainWindow() {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
            return
        }
        // No window left: opening the running app again gives one, as a click on its Dock icon.
        _ = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: .init())
        let deadline = Date().addingTimeInterval(4)
        while BotsRouter.mainWindow() == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(80)) }
        try? await Task.sleep(for: .milliseconds(300)) // its views listen to the commands
    }

    private func command(_ c: String) { NotificationCenter.default.post(name: .fondationCommand, object: c) }
    private func show(chat id: String) { NotificationCenter.default.post(name: ScheduledSettingsPage.openThreadNotification, object: id) }

    private func run(_ link: ShortcutLink, store: FondationStoreViewModel) async {
        switch link {
        case .newChat(let n): command(n.projectId.map { "draftIn:\($0)" } ?? "newThread")
        case .project(let id): command("draftIn:\(id)")
        case .chat(let id, _, _): show(chat: id)
        case .worktree(let path):
            if let chat = (try? await ShortcutService.known())?.newestChat(inWorktree: path) { show(chat: chat.id) }
        case .pullRequest(let number, let projectId):
            guard (try? await connectedStore()) != nil else {
                _ = ToastCenter.shared.show(.error, "Couldn't open the pull request", description: "Fondation's service is not running.")
                return
            }
            await ActivityRoute.open(number: number, projectId: projectId, store: store)
        case .approvals:
            if let chat = (try? await ShortcutService.directory())?.chats(.needsYou).min(by: { $0.updatedAtMs < $1.updatedAtMs }) { show(chat: chat.id) }
        case .status: command("devicesSettings")
        case .mac, .dictation: break // iPhone and iPad only
        }
    }
}

struct NewChatIntent: AppIntent {
    static let title: LocalizedStringResource = "New Chat"
    static let description = IntentDescription("Opens a new chat. Nothing is sent.", categoryName: "Chats", searchKeywords: ["conversation"])
    static let openAppWhenRun = true

    @Parameter(title: "Project") var project: ProjectEntity?

    static var parameterSummary: some ParameterSummary { Summary("New chat in \(\.$project)") }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        AppShortcutHost.shared.open(.newChat(.init(projectId: project?.id)))
        return .result()
    }
}

struct MacShortcuts: AppShortcutsProvider {
    static let shortcutTileColor: ShortcutTileColor = .grayBlue

    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewChatIntent(), phrases: ["New chat in \(.applicationName)", "Start a chat in \(.applicationName)"],
                    shortTitle: "New Chat", systemImageName: "square.and.pencil")
        AppShortcut(intent: OpenChatIntent(), phrases: ["Open a chat in \(.applicationName)"], shortTitle: "Open Chat", systemImageName: "bubble.left")
        AppShortcut(intent: SendMessageIntent(), phrases: ["Send a message with \(.applicationName)"], shortTitle: "Send Message", systemImageName: "arrow.up")
        AppShortcut(intent: AllowRequestIntent(), phrases: ["Allow a request in \(.applicationName)", "Approve a request in \(.applicationName)"],
                    shortTitle: "Allow Request", systemImageName: "checkmark")
        AppShortcut(intent: GetStatusIntent(), phrases: ["Get \(.applicationName) status"], shortTitle: "Get Status", systemImageName: "desktopcomputer")
    }
}
