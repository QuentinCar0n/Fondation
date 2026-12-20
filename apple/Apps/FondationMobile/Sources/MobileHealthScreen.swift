import FondationKit
import SwiftUI
import UIKit

/// Health on iPhone and iPad (heart button of the chats list header), pushed on the Chats stack
/// (`MobileScreensRoute.health`): system title, Liquid Glass back button and swipe back. The phone is
/// where the data comes from: it reads Apple Health (read only) and syncs daily summaries to the Mac.
/// A chat opened from here is pushed on top, so back returns to Health.
struct MobileHealthScreen: View {
    @Bindable var store: FondationStoreViewModel
    @State private var model = HealthModel.shared

    init(store: FondationStoreViewModel) {
        self.store = store
        // The last state stays on this iPhone: Health renders at once, with or without a Mac.
        if let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            HealthModel.shared.configureCache(dir.appendingPathComponent("health-snapshot.json"))
        }
    }

    var body: some View {
        HealthPage(model: model, platform: .phone, chats: store.healthChats,
                   onAsk: { title, message in
                       Task {
                           guard let tid = await store.startHealthChat(title: title, message: message) else { return }
                           open(tid)
                       }
                   },
                   onOpenChat: { id in open(id) })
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

    private func open(_ threadId: String) {
        NotificationCenter.default.post(name: .mobileB2PushThread, object: threadId)
    }
}

/// Header button that opens Health.
struct MobileHealthButton: View {
    #if DEBUG
    /// -FONDATION_OPEN_HEALTH 1 (captures) opens Health once per launch.
    @MainActor static var debugOpened = false
    #endif
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "heart.text.square").foregroundStyle(MStyle.fg) }
            .accessibilityLabel("Health")
            .accessibilityHint("Opens your Apple Health summaries.")
    }
}
