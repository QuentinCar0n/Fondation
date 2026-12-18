import SwiftUI
import FondationKit

/// Settings > General > Language: the app's language, applied through AppleLanguages. iOS reads that
/// list when the app starts, so a change shows at the next launch. Strings live in
/// Localizable.xcstrings (English source, French).
enum MobileLanguage {
    static let options: [(String, String, String?)] = [
        ("system", "System default", "Follows the language of this iPhone."), ("en", "English", nil), ("fr", "Français", nil),
    ]

    static func apply(_ raw: String) {
        if raw == "system" || raw.isEmpty {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([raw], forKey: "AppleLanguages")
        }
    }

    /// At launch: AppleLanguages follows the stored choice (also after a restore from a backup).
    static func applyStored() { apply(UserDefaults.standard.string(forKey: MobilePref.language.key) ?? "system") }

    /// Language the app shows now (the one iOS picked at launch).
    static var running: String { Bundle.main.preferredLocalizations.first ?? "en" }
}

extension Text {
    /// Text passed as a String (settings labels, footers): looked up in Localizable.xcstrings like a
    /// literal. A string with "%" stays verbatim, so it is never read as a format.
    init(loc s: String) {
        self = s.contains("%") ? Text(verbatim: s) : Text(LocalizedStringKey(s))
    }
}
