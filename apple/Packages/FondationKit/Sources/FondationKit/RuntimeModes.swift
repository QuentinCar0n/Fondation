import Foundation

/// The four runtime modes of fondationd (`RuntimeMode` in `fondation-protocol`), in access order.
/// One place for the composers to turn the picked mode into the wire value (audit SEC3): the
/// iPhone used to send `auto` for anything but `supervised` and `full_access`, so "Auto-accept
/// edits" ran with more access than the user chose.
public enum RuntimeModes {
    public static let supervised = "supervised"
    public static let autoAcceptEdits = "auto_accept_edits"
    public static let auto = "auto"
    public static let fullAccess = "full_access"

    /// Every mode the daemon knows, least access first.
    public static let all = [supervised, autoAcceptEdits, auto, fullAccess]

    /// The mode to send for the one the user picked: unchanged when it is one of the four,
    /// else `supervised`, the most careful one (the daemon reads an unknown mode the same way).
    /// Never more access than asked.
    public static func validated(_ picked: String) -> String {
        all.contains(picked) ? picked : supervised
    }
}
