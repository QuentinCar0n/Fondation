import ApplicationServices
import CoreGraphics

/// TCC permissions the helper needs. Only checked, never requested: the helper app (Task 19)
/// and the Mac app's onboarding send the user to System Settings. No
/// `CGRequestScreenCaptureAccess`, `CGRequestListenEventAccess` or prompting
/// `AXIsProcessTrustedWithOptions` is called here. Input Monitoring is not per tool: every
/// action is refused while the takeover tap is not running (`SystemBackend.run`).
public enum Permissions {
    public enum Kind: Sendable, Hashable {
        case accessibility
        case screenRecording
        /// Listen-only event tap on keyboard events (takeover detection).
        case inputMonitoring
    }

    /// Accessibility (AX reads and actions, posting events).
    public static var accessibility: Bool { AXIsProcessTrusted() }

    /// Screen Recording (ScreenCaptureKit). Preflight only: it never prompts.
    public static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }

    /// Input Monitoring (the takeover tap). Preflight only: it never prompts.
    public static var inputMonitoring: Bool { CGPreflightListenEventAccess() }

    public static func granted(_ kind: Kind) -> Bool {
        switch kind {
        case .accessibility: return accessibility
        case .screenRecording: return screenRecording
        case .inputMonitoring: return inputMonitoring
        }
    }

    /// What each tool needs. `app_list` and `app_open` only use NSWorkspace (window titles in
    /// `app_list` are left out without Screen Recording).
    static func needed(for tool: String) -> Set<Kind> {
        switch tool {
        case "screenshot":
            return [.screenRecording]
        case "ax_tree", "ax_press", "ax_set_value", "click", "type", "key", "scroll", "drag",
            "window_focus":
            return [.accessibility]
        default:
            return []
        }
    }

    static func failure(_ kind: Kind) -> HelperFailure {
        switch kind {
        case .accessibility:
            return HelperFailure(.permissionMissing, "accessibility permission missing")
        case .screenRecording:
            return HelperFailure(.permissionMissing, "screen recording permission missing")
        case .inputMonitoring:
            return HelperFailure(.permissionMissing, "input monitoring permission missing")
        }
    }

    /// Throws `permission_missing` for the first permission `tool` lacks.
    static func require(for tool: String) throws {
        for kind in [Kind.accessibility, .screenRecording] where needed(for: tool).contains(kind) {
            if !granted(kind) { throw failure(kind) }
        }
    }
}
