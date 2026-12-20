import Foundation

/// Text meant for the composer of a thread or draft screen that may not be on screen yet
/// (PR "Start thread", "Ask about this"). It waits here, per destination, until that screen
/// takes it on appear or on the `changed` notification: no timed notification that a screen
/// still being pushed, or a draft screen with no receiver, would miss.
@MainActor
enum MobileComposerInbox {
    static let changed = Notification.Name("fondation.mobile.composerInbox.changed")
    private static var pending: [String: String] = [:]
    /// What the receiving screen does once it holds the text (Chats ask bar): send it, or open a control.
    enum Action: Equatable { case send, model, attach, dictate }
    private static var actions: [String: Action] = [:]

    /// A thread screen is keyed by its thread; a draft screen by its project.
    static func key(threadId: String?, projectId: String?) -> String {
        if let threadId { return "thread:\(threadId)" }
        return "draft:\(projectId ?? "none")"
    }

    static func deliver(_ text: String, threadId: String?, projectId: String?, action: Action? = nil) {
        let k = key(threadId: threadId, projectId: projectId)
        if !text.isEmpty || pending[k] != nil { pending[k] = appending(text, to: pending[k] ?? "") }
        if let action { actions[k] = action }
        NotificationCenter.default.post(name: changed, object: k)
    }

    /// The action waiting for this screen, removed so it runs once.
    static func takeAction(threadId: String?, projectId: String?) -> Action? {
        actions.removeValue(forKey: key(threadId: threadId, projectId: projectId))
    }

    /// The waiting text of this screen, removed so it lands once.
    static func take(threadId: String?, projectId: String?) -> String? {
        pending.removeValue(forKey: key(threadId: threadId, projectId: projectId))
    }

    /// `text` on its own line after the draft.
    static func appending(_ text: String, to draft: String) -> String {
        draft + (draft.isEmpty || draft.hasSuffix("\n") ? "" : "\n") + text
    }

    static func reset() { pending = [:]; actions = [:] }
}
