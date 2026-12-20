import AppKit
import ApplicationServices
import ComputerHelperCore
import CoreGraphics
import os

/// Permission prompts asked by the Mac app's guided setup (Settings > Remote desktop, "Set up").
///
/// macOS keeps each privacy permission per binary, so only the helper itself can show its own
/// prompt and add "Fondation Computer Helper" to the list in System Settings. The Mac app asks
/// for one permission at a time:
///
/// - helper not running: it opens the helper with `request-permission <kind>`;
/// - helper running: it posts the distributed notification
///   `com.ultra.fondation.computer-helper.request-permission` with the kind as the object.
///
/// `<kind>` is `screen-recording`, `accessibility` or `input-monitoring`. The notification only
/// shows a system prompt (never a grant), so any local poster is harmless; a repeat of the same
/// kind within 2 s is ignored. Socket mode only (the login item helper of the Mac).
@MainActor
enum PermissionRequests {
    static let argument = "request-permission"
    static let notification = Notification.Name("com.ultra.fondation.computer-helper.request-permission")

    private static var observer: NSObjectProtocol?
    private static var lastAsked: [Permissions.Kind: ContinuousClock.Instant] = [:]

    static func kind(_ name: String) -> Permissions.Kind? {
        switch name {
        case "screen-recording": .screenRecording
        case "accessibility": .accessibility
        case "input-monitoring": .inputMonitoring
        default: nil
        }
    }

    /// The kinds named after `request-permission` on the command line.
    static func kinds(arguments: [String]) -> [Permissions.Kind] {
        guard let i = arguments.firstIndex(of: argument) else { return [] }
        return arguments[(i + 1)...].compactMap(kind)
    }

    /// Listens for the Mac app's requests and answers the ones of the launch arguments.
    static func start(arguments: [String], log: Logger) {
        if observer == nil {
            observer = DistributedNotificationCenter.default().addObserver(
                forName: notification, object: nil, queue: .main
            ) { note in
                let name = note.object as? String ?? ""
                MainActor.assumeIsolated {
                    if let kind = kind(name) { request(kind, log: log) }
                }
            }
        }
        for kind in kinds(arguments: arguments) { request(kind, log: log) }
    }

    /// A second helper that lost the instance lock passes its `request-permission` kinds on.
    static func forward(arguments: [String]) {
        guard let i = arguments.firstIndex(of: argument) else { return }
        for name in arguments[(i + 1)...] where kind(name) != nil {
            DistributedNotificationCenter.default().postNotificationName(
                notification, object: name, userInfo: nil, deliverImmediately: true)
        }
    }

    /// Shows the system prompt for `kind`. Nothing when it is already granted.
    static func request(_ kind: Permissions.Kind, log: Logger) {
        guard !Permissions.granted(kind) else { return }
        let now = ContinuousClock.now
        if let last = lastAsked[kind], now - last < .seconds(2) { return }
        lastAsked[kind] = now
        switch kind {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .inputMonitoring:
            _ = CGRequestListenEventAccess()
        }
        log.info("helper_permission_prompted kind=\(String(describing: kind), privacy: .public)")
    }
}
