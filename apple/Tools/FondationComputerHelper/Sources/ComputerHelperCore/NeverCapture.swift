/// Apps the helper never reads nor captures. The daemon sends the whole list with
/// `never_capture {"bundleIds": [...]}` (KV `bots.never_capture`); a new list replaces the
/// previous one entirely. An empty or absent list means the defaults.
public enum NeverCapture {
    /// Same five identifiers as `DEFAULT_NEVER_CAPTURE` in `crates/fondation-bots/src/store.rs`.
    public static let defaults: [String] = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
    ]

    /// The list in force after `never_capture` received `list`.
    public static func effective(_ list: [String]?) -> [String] {
        guard let list, !list.isEmpty else { return defaults }
        return list
    }

    /// Bundle identifiers compare without regard to case, like Launch Services does.
    public static func contains(_ bundleId: String, in list: [String]) -> Bool {
        let wanted = bundleId.lowercased()
        return list.contains { $0.lowercased() == wanted }
    }
}
