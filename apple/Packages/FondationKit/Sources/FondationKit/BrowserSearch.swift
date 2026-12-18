import Foundation

/// Moteur de la barre d'adresse (réglage Browser > Search engine, clés partagées avec l'app Mac).
public enum BrowserSearch {
    public static let engineKey = "pref.browser.searchEngine"
    public static let customKey = "pref.browser.searchURL"

    /// Un modèle personnalisé valide : URL http(s) contenant `%s`.
    public static func isValidTemplate(_ t: String) -> Bool {
        let v = t.trimmingCharacters(in: .whitespaces)
        return (v.hasPrefix("http://") || v.hasPrefix("https://")) && v.contains("%s") && URL(string: v.replacingOccurrences(of: "%s", with: "q")) != nil
    }

    public static func url(for query: String, defaults: UserDefaults = .standard) -> String {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        switch defaults.string(forKey: engineKey) ?? "duckduckgo" {
        case "google": return "https://www.google.com/search?q=" + q
        case "bing": return "https://www.bing.com/search?q=" + q
        case "kagi": return "https://kagi.com/search?q=" + q
        case "custom":
            let t = defaults.string(forKey: customKey) ?? ""
            // T3 : tant que le modèle est invalide, les recherches passent par DuckDuckGo.
            return isValidTemplate(t) ? t.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%s", with: q) : "https://duckduckgo.com/?q=" + q
        default: return "https://duckduckgo.com/?q=" + q
        }
    }
}
