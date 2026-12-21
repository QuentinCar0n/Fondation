import Foundation

// Coordinator chats, issue #12: a per-chat switch, off by default (owner decision 1). In
// coordinator mode the chat stays free: it answers quick questions and starts sub-agents in the
// background for real work, each shown as a live card, each result as a report card.

public enum CoordinatorMode {
    /// Menu words, the same on the Mac and on iPhone and iPad.
    public static let title = "Coordinator Mode"
    public static let symbol = "person.2.wave.2"
    /// Toast after the switch.
    public static func confirmation(_ on: Bool) -> String {
        on ? "Coordinator mode on: real work goes to background agents" : "Coordinator mode off"
    }

    /// A sub-agent cannot coordinate (one level only, owner decision 6): no switch on its menu.
    public static func canSwitch(_ thread: ThreadSummary) -> Bool {
        thread.linkOrigin != "delegate" && thread.isSideChat != true
    }
}

extension FondationStoreViewModel {
    /// Turns coordinator mode on or off for one chat (`set_thread_mode`).
    @discardableResult
    public func setCoordinatorMode(threadId: String, on: Bool) async -> Bool {
        let ok = await postDispatch(failure: "Couldn't change coordinator mode", [
            "type": "set_thread_mode",
            "thread_id": threadId,
            "mode": on ? "coordinator" : "normal",
        ])
        await refreshShell()
        return ok
    }
}
