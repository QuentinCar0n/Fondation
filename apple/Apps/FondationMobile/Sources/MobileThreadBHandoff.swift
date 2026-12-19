import FondationKit
import SwiftUI

// [threads-B] "Context handoff pending" at the end of the feed (T3 ChatView.tsx timelineFooter,
// HandoffRow `pending`): the change the next send makes. Drawn by FondationKit TimelineHandoffRow,
// the same row as the feed's "Context handoff"; tapping an endpoint shows its account.

struct MobileThreadBHandoffEndpoint: Equatable {
    let instanceId: String
    let model: String?
}

struct MobileThreadBHandoffDivider: View {
    let store: FondationStoreViewModel
    let label: String
    let from: [MobileThreadBHandoffEndpoint]
    let to: MobileThreadBHandoffEndpoint
    var failed = false
    var body: some View {
        // Same row as the feed's "Context handoff" (FondationKit TimelineHandoffRow, T3 HandoffRow).
        TimelineHandoffRow(from: from.map { .init(instanceId: $0.instanceId, model: $0.model) },
                           to: .init(instanceId: to.instanceId, model: to.model),
                           providers: store.providers, pending: label.hasSuffix("pending"), failed: failed)
    }
}
