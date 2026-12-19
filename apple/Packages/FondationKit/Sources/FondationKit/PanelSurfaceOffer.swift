import Foundation

/// Which right-panel surfaces the Mac's "+" launcher (New tab) and its ⌥⌘ shortcuts offer.
///
/// One rule for both, so the list and the shortcuts never disagree:
/// - simple mode hides the advanced surfaces, advanced mode shows them all;
/// - Device is the exception: it follows Settings > Devices > "Use devices" alone, in both modes
///   (on: listed and reachable with its shortcut; off: neither).
public enum PanelSurfaceOffer {
    public static func offered<S: Equatable>(
        order: [S],
        advancedMode: Bool,
        isAdvanced: (S) -> Bool,
        device: S,
        deviceHub: Bool
    ) -> [S] {
        order.filter { s in
            if s == device { return deviceHub }
            return advancedMode || !isAdvanced(s)
        }
    }
}

/// Turns what the daemon or `simctl` answered into one short sentence for the Device panel.
/// The raw text stays available to the caller for a "Details" disclosure; the banner never dumps it.
public enum DeviceErrorText {
    /// Longest sentence shown in the banner before it is cut.
    public static let limit = 160

    public static func readable(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if text.isEmpty { return "The device action failed. Try again." }
        if lower.contains("unreachable") || lower.contains("could not connect") || lower.contains("connection refused") {
            return "Can't reach the Fondation server on this Mac. Check that it is running, then try again."
        }
        if lower.contains("current state: booted") { return "This device is already running." }
        if lower.contains("current state: shutdown") { return "This device is already stopped." }
        if lower.contains("invalid device") || lower.contains("no devices are booted") {
            return "This device is no longer available. Refresh devices."
        }
        if lower.contains("unable to find utility") || lower.contains("xcrun: error") || lower.contains("xcode-select") {
            return "Xcode's command line tools are missing. Install Xcode to use simulators."
        }
        if lower.contains("runtime") && (lower.contains("not available") || lower.contains("unavailable")) {
            return "This simulator's iOS runtime is not installed. Install it from Xcode > Settings > Components."
        }
        // simctl prefixes its message with "An error was encountered processing the command
        // (domain=..., code=...):" then puts the useful sentence on the next line.
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("an error was encountered") }
        var first = lines.first ?? text
        if let r = first.range(of: "Underlying error"), r.lowerBound > first.startIndex {
            first = String(first[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        if first.count > limit { first = String(first.prefix(limit - 1)) + "…" }
        return first
    }
}
