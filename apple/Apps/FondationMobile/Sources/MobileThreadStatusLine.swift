import FondationKit
import SwiftUI

/// [THR-1] [IOS-4] Above the composer: the Stop pill while a Stop is pending, otherwise the live
/// status line (Working, Needs your OK, Question for you, Failed, View only on this connection).
struct MobileThreadStatusStack: View {
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    let colWidth: CGFloat
    @State private var stop = MobileStopState.shared

    var body: some View {
        MobileStopPill(store: store, thread: thread).padding(.bottom, 8)
        if stop.requestedAt[thread.id] == nil {
            ThreadStatusStrip(store: store, threadId: thread.id,
                              readOnly: !MobileThreadB2Scopes.shared.canOperateThread, bottomInset: 8)
                .frame(width: colWidth)
        }
    }
}
