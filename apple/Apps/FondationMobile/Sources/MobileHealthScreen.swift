import FondationKit
import SwiftUI
import UIKit

/// Health on iPhone and iPad (heart button of the chats list header). The phone is where the data
/// comes from: it reads Apple Health (read only) and syncs daily summaries to the user's Mac.
struct MobileHealthScreen: View {
    @Bindable var store: FondationStoreViewModel
    let onOpen: (String) -> Void
    let onClose: () -> Void
    @State private var model = HealthModel.shared

    var body: some View {
        HealthPage(model: model, platform: .phone, chats: store.healthChats,
                   onAsk: { title, message in
                       Task {
                           guard let tid = await store.startHealthChat(title: title, message: message) else { return }
                           onClose()
                           onOpen(tid)
                       }
                   },
                   onOpenChat: { id in onClose(); onOpen(id) },
                   onClose: onClose)
            .task(id: store.baseURL) {
                if model.phoneSync == nil { model.attachPhoneCollector(device: UIDevice.current.name) }
                await model.load(store.baseURL)
                // Keeps the Mac current: a quiet sync of the last two weeks when the page opens.
                if model.snapshot.enabled && model.snapshot.lastSyncMs > 0
                    && Date().timeIntervalSince1970 * 1000 - Double(model.snapshot.lastSyncMs) > 3600_000 {
                    await model.syncNow()
                }
            }
    }
}

/// Header button that opens Health.
struct MobileHealthButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "heart.text.square").foregroundStyle(T3M.fg) }
            .accessibilityLabel("Health")
            .accessibilityHint("Opens your Apple Health summaries.")
    }
}
