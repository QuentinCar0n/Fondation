import AppIntents
import FondationKit
import FondationWidgetCore
import Foundation

// "New Chat" on iPhone and iPad, and the ready-made shortcuts of the app (#3): Siri, Spotlight and the
// Action button list them with no setup.

struct MacEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Mac"
    static let defaultQuery = MacEntityQuery()

    let id: String
    @Property(title: "Name") var name: String

    init(_ e: MobileSavedEnvironment) {
        id = e.id
        name = e.label
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: .init(systemName: "desktopcomputer"))
    }
}

/// The Macs paired with this device; no network needed.
struct MacEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [MacEntity] {
        MobileEnvironmentStore.shared.saved.filter { identifiers.contains($0.id) }.map(MacEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [MacEntity] {
        MobileEnvironmentStore.shared.saved.filter { $0.label.localizedStandardContains(string) }.map(MacEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [MacEntity] {
        MobileEnvironmentStore.shared.saved.map(MacEntity.init)
    }
}

struct NewChatIntent: AppIntent {
    static let title: LocalizedStringResource = "New Chat"
    static let description = IntentDescription("Opens a new chat, with dictation on if you want. Nothing is sent.", categoryName: "Chats",
                                               searchKeywords: ["conversation", "dictate", "voice", "microphone"])
    static let openAppWhenRun = true

    @Parameter(title: "Dictate", default: false) var dictate: Bool
    @Parameter(title: "Text", inputOptions: String.IntentInputOptions(multiline: true)) var text: String?
    @Parameter(title: "Project") var project: ProjectEntity?
    @Parameter(title: "Agent") var agent: AgentEntity?
    @Parameter(title: "Mac") var mac: MacEntity?

    static var parameterSummary: some ParameterSummary {
        When(\.$dictate, .equalTo, true) {
            Summary("New chat in \(\.$project) and dictate") { \.$dictate; \.$text; \.$agent; \.$mac }
        } otherwise: {
            Summary("New chat in \(\.$project)") { \.$dictate; \.$text; \.$agent; \.$mac }
        }
    }

    init() {}
    init(dictate: Bool) { self.dictate = dictate }

    @MainActor
    func perform() async throws -> some IntentResult {
        // Signed out or Mac asleep: the chat still opens, a dictated draft needs no Mac.
        if AppShortcutHost.shared.blocked == .notPaired { throw ShortcutFailure.notPaired }
        let speaks = dictate && MSGlobalVoice.isAvailable
        AppShortcutHost.shared.open(.newChat(.init(projectId: project?.id, agentId: agent?.id, macId: mac?.id, text: text, dictate: speaks)))
        if dictate, !speaks { throw ShortcutFailure.dictationOff }
        return .result()
    }
}

struct MobileShortcuts: AppShortcutsProvider {
    static let shortcutTileColor: ShortcutTileColor = .grayBlue

    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewChatIntent(dictate: true),
                    phrases: ["Dictate a chat in \(.applicationName)", "Dictate to \(.applicationName)", "Talk to \(.applicationName)"],
                    shortTitle: "Dictate Chat", systemImageName: "mic")
        AppShortcut(intent: NewChatIntent(dictate: false),
                    phrases: ["New chat in \(.applicationName)", "Start a chat in \(.applicationName)"],
                    shortTitle: "New Chat", systemImageName: "square.and.pencil")
        AppShortcut(intent: OpenChatIntent(),
                    phrases: ["Open \(\.$target) in \(.applicationName)", "Open a chat in \(.applicationName)"],
                    shortTitle: "Open Chat", systemImageName: "bubble.left")
        AppShortcut(intent: SendMessageIntent(),
                    phrases: ["Send a message with \(.applicationName)", "Send a message to \(\.$chat) in \(.applicationName)"],
                    shortTitle: "Send Message", systemImageName: "arrow.up")
        AppShortcut(intent: AllowRequestIntent(),
                    phrases: ["Allow a request in \(.applicationName)", "Approve a request in \(.applicationName)"],
                    shortTitle: "Allow Request", systemImageName: "checkmark")
        AppShortcut(intent: GetStatusIntent(),
                    phrases: ["Get \(.applicationName) status", "What is running in \(.applicationName)"],
                    shortTitle: "Get Status", systemImageName: "desktopcomputer")
        AppShortcut(intent: DictationStopIntent(),
                    phrases: ["Stop dictation in \(.applicationName)"],
                    shortTitle: "Stop Dictation", systemImageName: "stop")
    }
}
