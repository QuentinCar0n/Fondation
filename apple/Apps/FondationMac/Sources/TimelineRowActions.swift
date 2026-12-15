import SwiftUI
import FondationKit

// Stable timeline rows (UI stability).
//
// `TurnItemRow` takes a `TurnItemCallbacks` value: about 15 closures. Built inline by the root for
// every row on every pass, they made each visible row look changed, so every row re-evaluated its
// body whenever any unrelated root state changed. `StableTurnItemRow` is `Equatable` on the row data
// and takes one stable actions object instead: SwiftUI skips its body when the data is unchanged.

/// Source of the timeline row callbacks, created once and held by the root as `@State`.
/// The root refreshes `provider` on each timeline pass; rows call it only when their body runs,
/// and the closures it returns read the current root state at call time.
@MainActor
final class TimelineRowActions {
    var provider: (@MainActor (String) -> TurnItemCallbacks)?

    func callbacks(threadId: String) -> TurnItemCallbacks {
        provider?(threadId) ?? TurnItemCallbacks()
    }
}

/// `TurnItemRow` behind an equality check on its data (item, live command output, thread).
struct StableTurnItemRow: View, Equatable {
    let item: TurnItem
    let liveCommandOutput: String?
    let threadId: String
    let actions: TimelineRowActions

    nonisolated static func == (lhs: StableTurnItemRow, rhs: StableTurnItemRow) -> Bool {
        lhs.actions === rhs.actions && lhs.threadId == rhs.threadId
            && lhs.liveCommandOutput == rhs.liveCommandOutput && lhs.item == rhs.item
    }

    var body: some View {
        TurnItemRow(item: item, liveCommandOutput: liveCommandOutput, callbacks: actions.callbacks(threadId: threadId))
    }
}
