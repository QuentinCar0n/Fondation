import FondationKit
import SwiftUI

// Coordinator Mode in a chat's menu on the Mac (#12): a switch, checked while on. For an agent
// that cannot run sub-agents the switch is off and the reason shows under it.
@MainActor
enum CoordinatorMenu {
    static func items(_ thread: ThreadSummary, store: FondationStoreViewModel) -> [SMItem] {
        guard CoordinatorMode.canSwitch(thread) else { return [] }
        if let reason = CoordinatorMode.unavailableReason(thread, providers: store.providers) {
            return [SMItem(title: CoordinatorMode.title, icon: CoordinatorMode.symbol, enabled: false), .header(reason)]
        }
        let on = !thread.isCoordinator
        return [SMItem(title: CoordinatorMode.title, icon: CoordinatorMode.symbol, checked: thread.isCoordinator) {
            Task {
                if await store.setCoordinatorMode(threadId: thread.id, on: on) {
                    _ = ToastCenter.shared.show(.success, CoordinatorMode.confirmation(on))
                }
            }
        }]
    }
}
