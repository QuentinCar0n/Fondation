import FondationKit
import SwiftUI
import UIKit
import UserNotifications

// Push to mobile.
// The app asks iOS for its APNs device token and registers it with the Fondation account as the
// signed-in device (account service push.go). The machine (daemon mobile_push.rs) reads this
// phone's preferences from its registration (MSNotifier.register) and asks the account service to
// notify it when a turn finishes, fails or waits for the user while no app is in use.
// While push reaches this phone, the background watcher leaves those alerts to the push
// (NoticePreferences.remoteCategories), so nothing arrives twice.

@MainActor
final class MSPush {
    static let shared = MSPush()
    /// "Show thread titles" in pushed notifications. Off: "Turn finished in <project>".
    static let titlesKey = "fondation.mobile.push.showTitles"
    private static let lastKey = "fondation.mobile.push.registration"

    /// Hex APNs token iOS gave this launch.
    private(set) var deviceToken: String?
    /// The account service has an APNs key (nil until it answered once).
    private(set) var serviceConfigured: Bool?
    private var syncing = false

    var showTitles: Bool { UserDefaults.standard.bool(forKey: Self.titlesKey) }

    private var last: PushRegistration? {
        get {
            UserDefaults.standard.data(forKey: Self.lastKey).flatMap { d in
                FondationLog.attempt(.persistence, "push.last_registration.read") { try JSONDecoder().decode(PushRegistration.self, from: d) }
            }
        }
        set {
            if let newValue, let d = FondationLog.attempt(.persistence, "push.last_registration.write", { try JSONEncoder().encode(newValue) }) {
                UserDefaults.standard.set(d, forKey: Self.lastKey)
            }
            else { UserDefaults.standard.removeObject(forKey: Self.lastKey) }
        }
    }

    /// The account device id this phone registered its token for: the machine names it when it
    /// asks for a push. Nil while push cannot reach this phone.
    var accountDeviceID: String? { reachable ? last?.deviceID : nil }

    /// The token is on the service and the service can send.
    var reachable: Bool { last != nil && serviceConfigured != false }

    /// Notifications allowed and "Device Notifications" on.
    private static func enabled() async -> Bool {
        let s = await UNUserNotificationCenter.current().notificationSettings()
        let allowed = [.authorized, .provisional, .ephemeral].contains(s.authorizationStatus)
        return allowed && UserDefaults.standard.bool(forKey: "fondation.mobile.deviceNotifications")
    }

    /// Asks iOS for the token (cheap: iOS answers from cache) once notifications are allowed.
    func start() {
        Task {
            if await Self.enabled() { UIApplication.shared.registerForRemoteNotifications() }
            await sync()
        }
    }

    func didRegister(_ token: Data) {
        let hex = PushToken.hex(token)
        guard hex != deviceToken else { return }
        deviceToken = hex
        Task { await sync() }
    }

    func didFail(_ error: Error) {
        AccountRelayTunnel.appendDiagnostic("[push] no APNs token: \(FondationErrorText.describe(error))")
        FondationLog.failure(.notifications, "push.apns_register", error)
    }

    /// Brings the service up to date: register, rotate, refresh daily, or remove the token.
    func sync() async {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        let account = await AccountStore.loadShared()
        let enabled = await Self.enabled()
        let step = PushRegistrar.step(last: last, token: deviceToken, deviceID: account.pushDeviceID,
                                      sandbox: APSEnvironment.currentIsSandbox,
                                      service: account.serviceURL.absoluteString, enabled: enabled)
        let before = reachable
        switch step {
        case .nothing:
            break
        case .register(let r):
            if let configured = await account.registerPushToken(r.token, sandbox: r.sandbox) {
                serviceConfigured = configured
                last = r
            }
        case .unregister:
            if await account.unregisterPushToken() { last = nil }
        case .forget:
            last = nil
        }
        // The machine learns at once that it can reach (or no longer reach) this phone.
        if reachable != before { await MSNotifier.shared.refreshRegistration() }
    }
}

// MARK: App delegate (APNs token, notification taps on a cold launch)

extension MobileShortcutAppDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Before launch ends, so the tap that launched the app reaches MSNotifier.
        UNUserNotificationCenter.current().delegate = MSNotifier.shared
        // Live Activity buttons work on a process iOS launched for them, with no scene (#19).
        MSDictationLaunch.install()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MSPush.shared.didRegister(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MSPush.shared.didFail(error)
    }
}
