import AppIntents
import FondationWidgetCore

// Action of the "New Chat" and "Dictate" controls (Control Center, Lock Screen, Action button; #3).
// Compiled in the app and in the widget extension: an `OpenIntent` opens the app only when both have it,
// and `perform` then runs in the app. The action waits in PendingShortcutStore until a screen is up.

enum NewChatStart: String, AppEnum {
    case writing, dictating

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "New Chat Start"
    static let caseDisplayRepresentations: [NewChatStart: DisplayRepresentation] = [.writing: "Writing", .dictating: "Dictating"]
}

struct OpenNewChatControlIntent: OpenIntent {
    static let title: LocalizedStringResource = "New Chat Control"
    /// "New Chat" in Shortcuts does the same with more choices.
    static let isDiscoverable = false

    @Parameter(title: "Start") var target: NewChatStart

    init() {}
    init(_ start: NewChatStart) { target = start }

    @MainActor
    func perform() async throws -> some IntentResult {
        PendingShortcutStore().put(.newChat(.init(dictate: target == .dictating)))
        return .result()
    }
}
