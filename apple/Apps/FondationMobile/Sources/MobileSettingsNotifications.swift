import SwiftUI
import UserNotifications
import FondationKit

// « Notifications » de T3 iOS (SettingsNotificationsRouteScreen.tsx). T3 pousse ses alertes par le
// relais T3 Connect (compte cloud). Fondation les produit sur l'appareil : MSNotifier suit l'état des
// fils de l'environnement connecté et poste une notification locale (UNUserNotificationCenter)
// quand un fil attend une réponse, échoue ou, si « Only when a thread needs you » est coupé, termine.
// Live Activities : elles passent par le relais T3 Connect côté T3 ; ici l'état est affiché
// « Live Activities unavailable » faute d'extension ActivityKit.

@MainActor
final class MSNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MSNotifier()
    private var task: Task<Void, Never>?
    private var last: [String: String] = [:]

    /// Lancé au démarrage de l'app et quand le réglage change.
    func start(_ store: FondationStoreViewModel) {
        UNUserNotificationCenter.current().delegate = self
        task?.cancel()
        guard UserDefaults.standard.bool(forKey: "fondation.mobile.deviceNotifications") else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                self?.check(store)
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func check(_ store: FondationStoreViewModel) {
        guard let threads = store.shell?.activeThreads else { return }
        let onlyNeeded = UserDefaults.standard.object(forKey: "fondation.mobile.notifyOnlyWhenNeeded") as? Bool ?? true
        let first = last.isEmpty
        for t in threads {
            let kind = t.runState.kind
            defer { last[t.id] = kind }
            guard !first, let before = last[t.id], before != kind else { continue }
            let body: String?
            switch kind {
            case "awaiting_input", "awaiting_approval": body = "Needs your answer"
            case "failed", "errored": body = "Failed"
            case "idle", "completed", "settled": body = onlyNeeded ? nil : "Finished"
            default: body = nil
            }
            guard let body else { continue }
            let c = UNMutableNotificationContent()
            c.title = t.title.isEmpty ? "Untitled thread" : t.title
            c.body = body
            c.sound = .default
            c.userInfo = ["threadId": t.id]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "\(t.id).\(kind)", content: c, trigger: nil))
        }
    }

    /// Enregistre cet appareil auprès de l'environnement (KV `notifications.devices.<id>` du démon) :
    /// l'environnement sait quels appareils suivent ses fils et avec quel filtre. Faux si l'écriture échoue.
    func register(_ store: FondationStoreViewModel) async -> Bool {
        let id = UIDevice.current.identifierForVendor?.uuidString ?? "device"
        let onlyNeeded = UserDefaults.standard.object(forKey: "fondation.mobile.notifyOnlyWhenNeeded") as? Bool ?? true
        let body: [String: Any] = ["platform": "ios", "onlyWhenNeeded": onlyNeeded]
        return await store.putKV("notifications.devices.\(id)", json: (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
}

struct MobileSettingsNotifications: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.deviceNotifications") private var device = false
    @AppStorage("fondation.mobile.notifyOnlyWhenNeeded") private var onlyNeeded = true
    @State private var status: UNAuthorizationStatus?
    @State private var error: (String, String)?
    @State private var askOpenSettings = false
    @State private var askDisable = false

    var body: some View {
        MSPage(spacing: 21) {
            MSSection("Agent activity") {
                MSSwitch(icon: "bell.badge", label: "Device Notifications", subtitle: subtitle,
                         isOn: Binding(get: { device && status == .authorized }, set: { v in Task { await change(v) } }),
                         disabled: status == nil)
                MSSwitch(icon: "person.badge.clock", label: "Only when a thread needs you", subtitle: "Approvals, questions and failures. Finished turns stay quiet.",
                         isOn: Binding(get: { onlyNeeded }, set: { v in onlyNeeded = v; Task { await updateRegistration() } }), separated: true, disabled: status == nil)
                MSSwitch(icon: "bolt.circle", label: "Live Activity Updates", subtitle: "Live Activities unavailable", isOn: .constant(false), separated: true, disabled: true)
                if status == .denied {
                    MSActionRow(icon: "gear", label: "Open Settings", separated: true, chevron: false) { openSettings() }
                }
            }
        }
        .msPageChrome("Notifications")
        .alert(error?.0 ?? "", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK", role: .cancel) {} } message: { Text(error?.1 ?? "") }
        // T3 handleDeviceNotificationsChange(false) : les notifications se coupent dans les réglages système.
        .alert("Disable notifications", isPresented: $askDisable) {
            Button("Cancel", role: .cancel) {}
            Button("Open Settings") { openSettings() }
        } message: { Text("Open system Settings to disable notifications for Fondation.") }
        .alert("Notifications disabled", isPresented: $askOpenSettings) {
            Button("Cancel", role: .cancel) {}
            Button("Open Settings") { openSettings() }
        } message: { Text("Notifications were denied for this app. Open Settings to enable them.") }
        .task { await refresh() }
    }

    private var subtitle: String? {
        switch status {
        case nil: return "Checking…"
        case .denied?: return "Notifications disabled"
        default: return device ? "Agent activity updates are enabled for eligible environments." : nil
        }
    }

    private func refresh() async {
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func change(_ on: Bool) async {
        if !on {
            askDisable = true
            return
        }
        await refresh()
        // Réglages de test : `notif-fail` (la demande d'autorisation échoue), `notif-register-fail`
        // (accès accordé mais l'appareil n'est pas enregistré auprès de l'environnement).
        if MSTest.on("notif-fail") {
            error = ("Notifications unavailable", "Could not request notification permission.")
            return
        }
        switch status {
        case .denied?:
            askOpenSettings = true
        case .notDetermined?:
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                if !granted { error = ("Notifications disabled", "Notifications were not enabled.") }
                device = granted
            } catch {
                self.error = ("Notifications unavailable", "Could not request notification permission.")
            }
        default:
            device = true
        }
        await refresh()
        // Accès accordé : enregistrement auprès de l'environnement (réglage de test `notif-register-fail` :
        // l'écriture n'est pas tentée et échoue).
        if device && status == .authorized {
            let ok = MSTest.on("notif-register-fail") ? false : await MSNotifier.shared.register(store)
            if !ok {
                error = ("Couldn't finish enabling notifications", "Notification access was granted, but this device could not be registered with \(msHostLabel(store)). Notifications will start once registration succeeds.")
            }
        }
        MSNotifier.shared.start(store)
    }

    /// T3 : le choix reste sur l'appareil ; l'environnement le reçoit à la prochaine ouverture s'il est injoignable.
    private func updateRegistration() async {
        guard device && status == .authorized else { return }
        if !(await MSNotifier.shared.register(store)) {
            error = ("Couldn't update notifications", "Your choice is saved, but this device could not reach \(msHostLabel(store)). It will apply the next time you open the app.")
        }
    }

    private func openSettings() {
        guard let u = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        UIApplication.shared.open(u) { ok in
            if !ok { Task { @MainActor in error = ("Couldn't open Settings", "Open system Settings to disable notifications for Fondation.") } }
        }
    }
}
