import FondationKit
import SwiftUI

// Coordinator Mode in a chat's menu on the Mac (#12): a switch, checked while on. For an agent
// that cannot run sub-agents the switch is off and the reason shows under it. An agent nobody asked
// yet is asked at the switch: a quiet "Checking" toast, then the daemon's own reason if it refuses.
@MainActor
enum CoordinatorMenu {
    static func items(_ thread: ThreadSummary, store: FondationStoreViewModel) -> [SMItem] {
        guard CoordinatorMode.canSwitch(thread) else { return [] }
        let state = store.coordinatorSwitch(thread)
        guard state.isEnabled else {
            return [SMItem(title: CoordinatorMode.title, icon: CoordinatorMode.symbol, enabled: false)]
                + (state.line.map { [.header($0)] } ?? [])
        }
        let on = !thread.isCoordinator
        return [SMItem(title: CoordinatorMode.title, icon: CoordinatorMode.symbol, checked: thread.isCoordinator) {
            Task { await turn(on, thread: thread, store: store) }
        }]
    }

    private static func turn(_ on: Bool, thread: ThreadSummary, store: FondationStoreViewModel) async {
        let toasts = ToastCenter.shared
        let checking = on ? CoordinatorMode.agentToAsk(thread, providers: store.providers).map {
            toasts.show(.loading, CoordinatorMode.checking($0), duration: nil)
        } : nil
        let ok = await store.setCoordinatorMode(threadId: thread.id, on: on)
        if let checking { toasts.dismiss(checking) }
        if ok {
            _ = toasts.show(.success, CoordinatorMode.confirmation(on))
        } else if let failure = store.actionFailure {
            _ = toasts.show(.error, failure.title, description: failure.message, duration: 10)
            store.dismissActionFailure()
        }
    }
}
