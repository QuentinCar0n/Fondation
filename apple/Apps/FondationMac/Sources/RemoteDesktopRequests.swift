import AppKit
import Foundation
import FondationKit
import FondationJumpspace

/// Remote desktop requests on the Mac app side: a device (most often the iPhone through
/// Fondation Connect) asks to control this Mac and waits for one answer.
///
/// The daemon lists the pending requests in `GET /api/desktop/status` (`requests`). This loop
/// reads them every 2 s and posts each one to `NoticeCenter`, which shows it the same way as
/// every other approval: banner, bell inbox and system notification (Allow once / Always allow
/// / Deny, works with the app in the background). The helper's floating panel shows the same
/// request; whichever is answered first wins and the daemon closes the others. A request
/// answered elsewhere, expired or cancelled by the device disappears here at the next read and
/// its notice is withdrawn.
@MainActor
final class RemoteDesktopRequests {
    static let shared = RemoteDesktopRequests()

    private weak var store: FondationStoreViewModel?
    private var task: Task<Void, Never>?
    private var known: [String: DesktopRequest] = [:]
    /// Last `setup_asked_ms` seen ("Show on Mac" from a device); nil before the first read.
    private var setupSeenMs: Int64?

    func start(_ store: FondationStoreViewModel) {
        self.store = store
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                let enabled = await self?.poll() ?? false
                // Remote desktop off: nothing can ask, read less often.
                try? await Task.sleep(for: .seconds(enabled ? 2 : 10))
            }
        }
    }

    /// One read of the pending requests. Returns whether remote desktop is on.
    private func poll() async -> Bool {
        guard let store else { return false }
        // Jumpspace turned off (Settings > Extensions): no request can come, pending banners go.
        guard Jumpspace.isEnabled() else { apply([]); return false }
        guard let status = await store.desktopStatus() else { return false }
        apply(status.requests)
        showSetupIfAsked(status.setupAskedMs)
        return status.enabled
    }

    /// "Show on Mac" (`POST /api/desktop/setup/show` from the iPhone or iPad): opens Settings >
    /// Remote desktop with the guided setup, once per new value. At launch, only a request of
    /// the last 2 minutes counts.
    private func showSetupIfAsked(_ askedMs: Int64) {
        defer { setupSeenMs = max(setupSeenMs ?? 0, askedMs) }
        guard askedMs > 0 else { return }
        if let seen = setupSeenMs {
            guard askedMs > seen else { return }
        } else {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            guard nowMs - askedMs < 120_000 else { return }
        }
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .fondationCommand, object: "remoteDesktopSetup")
        RemoteDesktopSetupController.shared.showFromDevice()
    }

    private func apply(_ requests: [DesktopRequest]) {
        let live = Set(requests.map(\.id))
        for (id, r) in known where !live.contains(id) {
            // Answered from the helper's panel, expired or cancelled: every surface lets it go.
            // A notice answered here is already resolved, so this does nothing then.
            let expired = r.deadline.map { $0 <= Date() } ?? false
            NoticeCenter.shared.withdraw(notice: AppNoticeID.remoteDesktop(id), expired: expired)
            known[id] = nil
        }
        for r in requests where known[r.id] == nil {
            known[r.id] = r
            announce(r)
        }
    }

    private func announce(_ r: DesktopRequest) {
        guard let store else { return }
        let id = r.id
        NoticeCenter.shared.post(AppNotice(
            id: AppNoticeID.remoteDesktop(id), kind: .remoteDesktopConsent,
            title: r.title, body: Self.detail(r), source: r.name,
            // nil: the kind's standard actions (Allow once / Always allow / Deny).
            actions: r.canAlways ? nil : [.allowOnce, .deny],
            expiresAt: r.deadline)) { [weak store] action in
            guard let store else { return false }
            return await store.answerDesktopRequest(id, Self.decision(action), replace: nil)
        }
    }

    /// Notice action id to the daemon's decision.
    static func decision(_ action: String) -> DesktopDecision {
        switch action {
        case AppNoticeAction.alwaysAllow.id: return .always
        case AppNoticeAction.allowOnce.id: return .allowOnce
        default: return .deny
        }
    }

    /// Daemon decision to the notice action id (Settings answers through the notice).
    static func action(_ decision: DesktopDecision) -> String {
        switch decision {
        case .always: return AppNoticeAction.alwaysAllow.id
        case .allowOnce: return AppNoticeAction.allowOnce.id
        case .deny: return AppNoticeAction.deny.id
        }
    }

    /// The second line, the same in the notice and Settings.
    static func detail(_ r: DesktopRequest) -> String {
        var parts: [String] = []
        if r.known {
            parts.append("Allowed device. Remote desktop asks every time for it.")
        } else if let stale = r.stale {
            let added = stale.addedMs > 0 ? " added \(DesktopDevice.shortDate(stale.addedMs))" : ""
            parts.append("New identity for \(stale.name)\(added), likely after a reinstall. Always allow replaces the old entry.")
        } else {
            parts.append(r.via == "tunnel" ? "Through Fondation Connect. Screen, pointer and keyboard." : "Screen, pointer and keyboard.")
        }
        if let d = r.deadline, d > Date() {
            let f = DateFormatter()
            f.timeStyle = .short
            parts.append("Expires at \(f.string(from: d)).")
        }
        return parts.joined(separator: " ")
    }
}
