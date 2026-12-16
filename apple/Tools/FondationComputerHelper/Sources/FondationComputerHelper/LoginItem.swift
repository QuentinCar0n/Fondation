import ComputerHelperCore
import Foundation
import ServiceManagement
import os

/// The helper opens at login (`SMAppService.mainApp`), so bots find it after a restart.
/// Registering is idempotent: done only when the system has no record of it.
enum LoginItem {
    static let bundleId = SelfTarget.bundleId

    @MainActor
    static func registerIfNeeded(log: Logger) {
        // A bare `swift run` binary, a renamed copy or a local `.build/` bundle is not the
        // shipped app: never register it.
        // `FONDATION_HELPER_NO_LOGIN_ITEM=1` turns it off for local builds.
        guard Bundle.main.bundleIdentifier == bundleId,
            !LoginItemPlan.isDevBundle(path: Bundle.main.bundleURL.path),
            ProcessInfo.processInfo.environment["FONDATION_HELPER_NO_LOGIN_ITEM"] != "1"
        else { return }
        let service = SMAppService.mainApp
        guard let status = plan(service.status), LoginItemPlan.shouldRegister(status) else {
            return
        }
        do {
            try service.register()
            log.info("helper_login_item_registered")
        } catch {
            log.error("helper_login_item_failed error=\(String(describing: error), privacy: .public)")
        }
    }

    /// `nil` for a status this build does not know: left alone.
    static func plan(_ status: SMAppService.Status) -> LoginItemPlan.Status? {
        switch status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return nil
        }
    }
}
