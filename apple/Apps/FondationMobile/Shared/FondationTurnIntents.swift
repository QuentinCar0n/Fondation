import AppIntents
import FondationWidgetCore

// Buttons of the turn Live Activity ([IOS-4]): Stop while it works, Allow and Not now while it
// waits for an approval. Compiled in the app and in the widget extension: the extension draws the
// buttons, `perform` runs in the app (LiveActivityIntent), which wired FondationTurnBridge in its
// `init`. An answer goes to the one request the activity showed, never "the latest open one".

struct TurnStopIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop the turn"
    static let isDiscoverable = false

    @Parameter(title: "Thread") var threadId: String

    init() {}
    init(threadId: String) { self.threadId = threadId }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let stop = FondationTurnBridge.stop else { throw TurnIntentError.unreachable }
        try await stop(threadId)
        return .result()
    }
}

struct TurnApprovalIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer the approval"
    static let isDiscoverable = false

    @Parameter(title: "Thread") var threadId: String
    @Parameter(title: "Request") var requestId: String
    @Parameter(title: "Allow") var allow: Bool

    init() {}
    init(threadId: String, requestId: String, allow: Bool) {
        self.threadId = threadId
        self.requestId = requestId
        self.allow = allow
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let respond = FondationTurnBridge.respond else { throw TurnIntentError.unreachable }
        try await respond(threadId, requestId, allow)
        return .result()
    }
}

enum TurnIntentError: Error, CustomLocalizedStringResourceConvertible {
    case unreachable

    var localizedStringResource: LocalizedStringResource {
        "Could not reach your Mac. Open Fondation to answer."
    }
}
