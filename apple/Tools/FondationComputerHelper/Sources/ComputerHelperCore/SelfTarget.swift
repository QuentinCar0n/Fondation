import Darwin
import Foundation

/// The helper app itself is never a target of the bot: not read (`ax_tree`, `screenshot`),
/// not pressed (`ax_press`, `ax_set_value`), not focused (`window_focus`). Its banner holds the
/// Stop and Resume buttons, which must only answer the user. The refusal is `not_found`, the
/// same code a capture of its window gets, with a message that says why.
public enum SelfTarget {
    /// Bundle ID of FondationComputerHelper.app (`Support/Info.plist`).
    public static let bundleId = "com.ultra.fondation.computer-helper"

    /// Case ignored, like Launch Services. Also the running bundle's own ID, for a renamed
    /// build.
    public static func isHelper(bundleId candidate: String?) -> Bool {
        guard let candidate, !candidate.isEmpty else { return false }
        let wanted = candidate.lowercased()
        if wanted == bundleId { return true }
        if let own = Bundle.main.bundleIdentifier?.lowercased(), !own.isEmpty { return wanted == own }
        return false
    }

    public static func isHelper(pid: pid_t, ownPid: pid_t = getpid()) -> Bool {
        pid == ownPid
    }

    /// The bundle ID a tool names in its args (`app`, `bundleId`, or the app of `elementId`).
    static func namedBundleId(tool: String, args: JSONValue) -> String? {
        switch tool {
        case "ax_press", "ax_set_value":
            return args["elementId"]?.stringValue.flatMap(ElementID.parse)?.bundleId
        case "ax_tree", "screenshot", "window_focus":
            return args["app"]?.stringValue
        default:
            return nil
        }
    }
}

extension HelperFailure {
    public static let helperItself = HelperFailure(
        .notFound, "the Fondation helper is not part of the screen you control")
}
