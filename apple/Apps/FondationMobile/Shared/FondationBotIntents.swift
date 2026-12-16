import AppIntents
import FondationWidgetCore

// Stop button of the bot Live Activity. Compiled in the app and in the widget extension: the
// extension draws the button, `perform` runs in the app (LiveActivityIntent), which wired
// FondationBotBridge in its `init`. Global stop, like "Stop all" in the bots list. A safety
// button never fails silently: when the bots could not be stopped, the error is shown.

struct BotStopAllIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop all bots"
    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let stop = FondationBotBridge.stopAll else { throw BotStopError.unreachable }
        try await stop()
        return .result()
    }
}

enum BotStopError: Error, CustomLocalizedStringResourceConvertible {
    case unreachable

    var localizedStringResource: LocalizedStringResource {
        "Could not reach your Mac to stop the bots. Open Fondation and use Stop all."
    }
}
