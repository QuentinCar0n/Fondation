import Foundation

/// Whether an open card of a chat still waits for its answer.
public enum PendingRequest {
    /// The run id the daemon gives a card opened outside any turn (`STANDALONE_REQUEST_RUN_ID`).
    /// The run state of the chat says nothing about such a card: it waits until it is closed.
    public static let standaloneRunId = "secret"

    /// The turn that asked is still waiting, or no turn asked.
    public static func isLive(_ item: TurnItem, runState: RunStateDTO) -> Bool {
        item.runId == standaloneRunId || (runState.isAwaitingInput && runState.runId == item.runId)
    }
}
