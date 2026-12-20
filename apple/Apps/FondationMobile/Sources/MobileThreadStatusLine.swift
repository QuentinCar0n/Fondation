import FondationKit
import SwiftUI

/// [THR-1] [IOS-4] Above the composer: the Stop pill while a Stop is pending, otherwise the live
/// status line (Working, Needs your OK, Question for you, Failed, View only on this connection).
struct MobileThreadStatusStack: View {
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    let colWidth: CGFloat
    let awayFromEnd: Bool
    @State private var stop = MobileStopState.shared

    private var lastSeenWorking: Bool {
        guard !store.isConnected else { return false }
        let items = store.currentPage?.thread.id == thread.id ? store.currentPage?.items ?? [] : []
        return ThreadStatusLine.of(thread: thread, items: items)?.kind == .working
    }

    var body: some View {
        MobileStopPill(store: store, thread: thread).padding(.bottom, 8)
        // Offline, a running turn reads "last seen working" in the connection chip under the header
        // (MobileConnectionStatus.swift): one status at a time, nothing more above the composer.
        if stop.requestedAt[thread.id] == nil && !lastSeenWorking {
            ThreadStatusStrip(store: store, threadId: thread.id,
                              readOnly: !MobileThreadB2Scopes.shared.canOperateThread, bottomInset: 8,
                              awayFromEnd: awayFromEnd)
                .frame(width: colWidth)
        }
    }
}
