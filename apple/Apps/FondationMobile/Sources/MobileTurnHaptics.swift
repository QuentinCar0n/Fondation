import SwiftUI
import FondationKit

/// End of a turn in the open thread, app in the foreground: one light `success` (or `error` when it
/// failed), once per run. Background turns are left to notifications. Design review IOS-7.
private struct MobileTurnEndHaptic: ViewModifier {
    let store: FondationStoreViewModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var lastRun: String?

    private struct Key: Equatable {
        let threadId: String?
        let kind: String
        let runId: String?
    }

    private var key: Key {
        let state = store.selectedThread?.runState
        return Key(threadId: store.selectedThreadId, kind: state?.kind ?? "", runId: state?.runId)
    }

    func body(content: Content) -> some View {
        content.onChange(of: key) { old, new in
            guard scenePhase == .active, old.threadId == new.threadId, new.threadId != nil,
                  let moment = Haptics.Moment.turnEnd(from: old.kind, to: new.kind) else { return }
            let run = "\(new.threadId ?? ""):\(old.runId ?? new.runId ?? "")"
            guard run != lastRun else { return }
            lastRun = run
            Haptics.play(moment)
        }
    }
}

extension View {
    /// Haptic at the end of a turn of the open thread (see `MobileTurnEndHaptic`).
    func mobileTurnHaptics(_ store: FondationStoreViewModel) -> some View {
        modifier(MobileTurnEndHaptic(store: store))
    }
}
