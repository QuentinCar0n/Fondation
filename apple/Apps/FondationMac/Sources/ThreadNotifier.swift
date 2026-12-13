import AppKit
import Observation
import UserNotifications
import FondationKit

/// Réglage T3 « Thread notifications » (Off / Notifications only / Sound only / Notifications with sound) :
/// alerte système quand un thread finit, échoue ou attend une réponse, tant que l'app est ouverte.
/// Observe `store.shell` (Observation, pas de sondage) et compare les états d'exécution.
@MainActor
final class ThreadNotifier {
    static let shared = ThreadNotifier()
    private weak var store: FondationStoreViewModel?
    private var lastKinds: [String: String] = [:]
    private var started = false

    func start(_ store: FondationStoreViewModel) {
        guard !started else { return }
        started = true
        self.store = store
        lastKinds = Self.kinds(store)
        track()
    }

    private static func kinds(_ store: FondationStoreViewModel) -> [String: String] {
        var out: [String: String] = [:]
        for t in store.shell?.activeThreads ?? [] { out[t.id] = t.runState.kind }
        return out
    }

    private func track() {
        guard let store else { return }
        withObservationTracking {
            _ = store.shell?.activeThreads.count
            _ = store.shell?.activeThreads.map(\.runState.kind)
        } onChange: { [weak self] in
            Task { @MainActor in self?.diff(); self?.track() }
        }
    }

    /// Statut T3 (`notifications`) : libellé et ton du toast, ou nil si l'évènement ne notifie pas.
    static func event(before: String, after t: ThreadSummary) -> (title: String, kind: ToastCenter.Kind)? {
        let wasWorking = ["starting", "running", "compacting", "awaiting_checkpoint"].contains(before)
        if t.runState.isAwaitingInput { return t.pendingApprovals > 0 ? ("Approval needed", .warning) : ("Input needed", .warning) }
        if t.runState.isPausedLimit { return ("Usage limit reached", .warning) }
        if t.runState.kind == "failed" { return ("Thread failed", .error) }
        if wasWorking && !t.runState.isWorking { return ("Thread completed", .success) }
        return nil
    }

    private func diff() {
        guard let store else { return }
        let now = Self.kinds(store)
        let mode = UserDefaults.standard.string(forKey: Pref.threadNotifications) ?? "off"
        let inApp = UserDefaults.standard.object(forKey: Pref.inAppNotifications) as? Bool ?? true
        defer { lastKinds = now }
        guard mode != "off" || inApp else { return }
        for t in store.shell?.activeThreads ?? [] {
            guard let before = lastKinds[t.id], before != t.runState.kind,
                  let ev = Self.event(before: before, after: t) else { continue }
            // T3 : toast dans l'app (si elle a le focus et que le thread n'est pas celui affiché), sinon alerte système.
            if NSApp.isActive {
                guard inApp, store.selectedThreadId != t.id else { continue }
                let id = t.id
                ToastCenter.shared.show(ev.kind, ev.title, description: t.title,
                                        action: .init(title: "Open thread") { [weak store] in store?.selectedThreadId = id })
            } else if mode != "off" {
                notify(title: ev.title, body: t.title, mode: mode)
            }
        }
    }

    static func showsBanner(_ mode: String) -> Bool { mode == "notifications" || mode == "notifications-and-sound" }
    static func playsSound(_ mode: String) -> Bool { mode == "sound" || mode == "notifications-and-sound" }

    private func notify(title: String, body: String, mode: String) {
        if Self.playsSound(mode) { NSSound(named: "Glass")?.play() }
        guard Self.showsBanner(mode) else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}
