import AppKit
import FondationKit
import SwiftUI
import UserNotifications

/// Settings > Notifications: how and when Fondation tells you something happened
/// (NoticeCenter, design/notifications/inventory.md). Delivery mode and sound, in-app banners,
/// one toggle per category, the Dock badge, the devices that share the notices, and the history.
struct NotificationsSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @AppStorage(Pref.threadNotifications) private var mode = "off"
    @AppStorage(Pref.inAppNotifications) private var inApp = true
    @AppStorage(Pref.notifyDockBadge) private var dockBadge = true
    @State private var center = NoticeCenter.shared
    @State private var permission: UNAuthorizationStatus?
    @State private var askClear = false

    var body: some View {
        SSection("Delivery") {
            SRow("System notifications", "Alerts in Notification Center when Fondation is in the background or you are away from this Mac. While you use another device, it gets them instead.") {
                SPicker(value: $mode, options: [("off", "Off"), ("notifications", "Notifications only"), ("sound", "Sound only"), ("notifications-and-sound", "Notifications with sound")], width: 224, label: "System notifications")
            }
            .onChange(of: mode) { _, v in
                if ThreadNotifier.showsBanner(v) { requestPermission() }
            }
            if permission == .denied && ThreadNotifier.showsBanner(mode) {
                SRow("Notifications are off for Fondation", "Turn them on in System Settings > Notifications.") {
                    SSmallButton("Open System Settings") { openSystemSettings() }
                }
            }
            SRow("Sound", "Play a sound with system notifications.") {
                SSwitch(isOn: Binding(
                    get: { ThreadNotifier.playsSound(mode) },
                    set: { on in mode = Self.mode(banner: ThreadNotifier.showsBanner(mode), sound: on) }),
                        label: "Sound")
            }
            SRow("In-app banners", "A compact banner above the composer when another thread needs you, finishes or fails while Fondation is in front. The thread on screen never notifies.") {
                SSwitch(isOn: $inApp, label: "In-app banners")
            }
            SRow("Dock badge", "Number of unread notifications on the Dock icon.") {
                SSwitch(isOn: Binding(get: { dockBadge }, set: { dockBadge = $0; NoticeCenter.shared.refreshBadge() }), label: "Dock badge")
            }
        }
        SSection("Notify me about") {
            ForEach(NoticeSetting.allCases) { s in
                SRow(s.title, s.detail) {
                    SSwitch(isOn: Binding(
                        get: { UserDefaults.standard.object(forKey: Pref.notifyCategory(s)) as? Bool ?? s.defaultEnabled },
                        set: { UserDefaults.standard.set($0, forKey: Pref.notifyCategory(s)) }),
                            label: s.title)
                }
            }
        }
        SSection("Other devices", subtitle: "Repeats of the same event are grouped into one notice with a count. Reading a thread on one device clears its notifications on the others.") {
            let peers = center.peers
            if peers.isEmpty {
                SRow("No other device", "Your iPhone or iPad shows up here while Fondation is open on it.") { EmptyView() }
            }
            ForEach(peers, id: \.deviceId) { p in
                SRow(Self.platformName(p.platform), p.active ? "In use now: this Mac stays quiet" : "Away") {
                    Circle().fill(p.active ? FStyle.done : FStyle.fgMuted(scheme).opacity(0.5)).frame(width: 8, height: 8)
                }
            }
        }
        SSection("History", subtitle: "Recent notices on this Mac. Click one to open its thread.", accessory: {
            HStack(spacing: 6) {
                SSmallButton("Mark all as read") { center.markAllRead() }
                    .disabled(center.unreadCount == 0)
                SSmallButton("Clear", destructive: true) { askClear = true }
                    .disabled(center.history.isEmpty)
            }
        }) {
            SBlock { NoticeHistoryList(center: center, limit: 50) }
        }
        .confirmationDialog("Clear notification history?", isPresented: $askClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { center.clearHistory() }
            Button("Cancel", role: .cancel) {}
        }
        .task { permission = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
    }

    static func mode(banner: Bool, sound: Bool) -> String {
        switch (banner, sound) {
        case (true, true): return "notifications-and-sound"
        case (true, false): return "notifications"
        case (false, true): return "sound"
        case (false, false): return "off"
        }
    }

    static func platformName(_ p: String) -> String {
        switch p {
        case "ios": return "iPhone or iPad"
        case "macos": return "Another Mac"
        default: return p.capitalized
        }
    }

    private func requestPermission() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            permission = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        }
    }

    private func openSystemSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(u) }
    }
}
