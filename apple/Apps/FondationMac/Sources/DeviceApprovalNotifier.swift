import AppKit
import FondationKit
import UserNotifications

/// System notification when a new device waits for approval on the Fondation account, with
/// Approve and Deny buttons, so it can be answered without opening Settings > Connect.
/// Polls the device list every 15 s while this Mac is signed in and approved (the full profile
/// refresh runs at most every 5 minutes). Each pending device is announced once per launch.
@MainActor
final class DeviceApprovalNotifier {
    static let shared = DeviceApprovalNotifier()

    static let category = "fondation.device-approval"
    static let approveAction = "fondation.device-approval.approve"
    static let denyAction = "fondation.device-approval.deny"
    /// `userInfo` key holding the device id.
    nonisolated static let deviceKey = "approveDeviceId"

    private static let interval: Duration = .seconds(15)
    private var announced: Set<String> = []
    private var task: Task<Void, Never>?

    func start() {
        guard task == nil else { return }
        let approve = UNNotificationAction(identifier: Self.approveAction, title: "Approve", options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: Self.denyAction, title: "Deny", options: [.destructive])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [approve, deny], intentIdentifiers: []),
        ])
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    private func poll() async {
        guard AccountStore.isSharedLoaded else { return }
        let account = AccountStore.shared
        guard account.isSignedIn, account.profile?.device.status == "approved" else { return }
        await account.refreshDevices()
        let pending = account.devices.filter { $0.status == "pending" && !$0.isCurrent }
        // A device answered elsewhere: its notice goes away.
        let gone = announced.subtracting(pending.map(\.id))
        if !gone.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: gone.map(Self.requestId))
            announced.subtract(gone)
        }
        for d in pending where !announced.contains(d.id) {
            announced.insert(d.id)
            await post(d)
        }
    }

    private static func requestId(_ deviceId: String) -> String { "device-approval-\(deviceId)" }

    private func post(_ d: AccountDeviceRecord) async {
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        let content = UNMutableNotificationContent()
        content.title = "Approve \(d.name)?"
        content.body = "It wants to join your Fondation account. Check that it shows code \(d.approvalCode)."
        content.sound = .default
        content.categoryIdentifier = Self.category
        content.userInfo = [Self.deviceKey: d.id]
        try? await center.add(UNNotificationRequest(identifier: Self.requestId(d.id), content: content, trigger: nil))
    }

    /// The user answered the notice (`ThreadNotifier` forwards it). A plain click opens the app.
    func handle(action: String, deviceId: String) async {
        guard AccountStore.isSharedLoaded else { return }
        let account = AccountStore.shared
        if account.devices.first(where: { $0.id == deviceId }) == nil { await account.refreshDevices() }
        guard let d = account.devices.first(where: { $0.id == deviceId }), d.status == "pending" else { return }
        switch action {
        case Self.approveAction: await account.approve(d)
        case Self.denyAction: await account.deny(d)
        default: NSApp.activate(ignoringOtherApps: true)
        }
    }
}
