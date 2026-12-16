import AppIntents
import FondationWidgetCore

// Stop button of the bot Live Activity. Compiled in the app and in the widget extension: the
// extension draws the button, `perform` runs in the app (LiveActivityIntent), which wired
// FondationBotBridge at launch. Global stop, like "Stop all" in the bots list.

struct BotStopAllIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop all bots"
    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        // App not ready or not connected: nothing to stop from here, the button does nothing.
        await FondationBotBridge.stopAll?()
        return .result()
    }
}
