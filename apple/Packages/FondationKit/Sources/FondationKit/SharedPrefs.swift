import Foundation

/// Preferences that FondationKit views read and the Mac Settings write: one key and one default
/// each, so a fresh install shows in Settings what the views actually do. The Mac `Pref` enum
/// points at these constants instead of repeating the strings.
public enum SharedPrefs {
    /// "stacked" | "split".
    public static let diffLayout = "pref.diff.layout"
    public static let diffLayoutDefault = "stacked"
    /// Bool: the diff panel ignores whitespace-only edits when it opens.
    public static let diffHideWhitespace = "pref.diff.hideWhitespace"
    public static let diffHideWhitespaceDefault = false
    /// "collapsed" | "expanded": files of the diff panel when it opens.
    public static let diffFileState = "pref.diff.fileState"
    public static let diffFileStateDefault = "expanded"
    /// Bool: wrap long lines in code blocks, diffs and file previews by default.
    public static let wordWrap = "pref.appearance.wordWrap"
    public static let wordWrapDefault = false
    /// Bool: Settings > General > Terminal close confirmation (Mac).
    public static let confirmTerminalClose = "pref.confirmTerminalClose"
    public static let confirmTerminalCloseDefault = true

    public static func diffHidesWhitespace(_ d: UserDefaults = .standard) -> Bool {
        d.object(forKey: diffHideWhitespace) as? Bool ?? diffHideWhitespaceDefault
    }

    public static func diffFilesExpanded(_ d: UserDefaults = .standard) -> Bool {
        (d.string(forKey: diffFileState) ?? diffFileStateDefault) != "collapsed"
    }

    public static func wrapsLines(_ d: UserDefaults = .standard) -> Bool {
        d.object(forKey: wordWrap) as? Bool ?? wordWrapDefault
    }

    public static func confirmsTerminalClose(_ d: UserDefaults = .standard) -> Bool {
        d.object(forKey: confirmTerminalClose) as? Bool ?? confirmTerminalCloseDefault
    }

    public static func diffIsSplit(_ d: UserDefaults = .standard) -> Bool {
        (d.string(forKey: diffLayout) ?? diffLayoutDefault) == "split"
    }
}
