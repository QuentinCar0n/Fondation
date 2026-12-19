import FondationKit
import Foundation

/// A pull request link clicked in a reply (FondationKit `PullRequestLinks`, Settings > Diffs > "Open
/// pull requests in Fondation", `Pref.openPRsInApp`) opens the Pull requests page on that pull request.
/// The aggregated list holds several repositories, so the link's URL picks the row, not its number alone.
extension ActivityRoute {
    /// Number and URL of the link being opened.
    static var pendingLink: (number: UInt64, url: String)?

    /// Remembers the URL that came with an open request (nil when the request had none).
    static func noteLink(_ number: UInt64, _ url: String?) {
        guard UserDefaults.standard.object(forKey: Pref.openPRsInApp) as? Bool ?? true, let url else { pendingLink = nil; return }
        pendingLink = (number, url)
    }

    /// Whether the row of pull request `number` at `url` is the one asked for.
    static func linkMatches(_ number: UInt64, _ url: String) -> Bool {
        guard let link = pendingLink, link.number == number else { return true }
        return normalized(link.url) == normalized(url)
    }

    static func normalized(_ url: String) -> String {
        var s = url.lowercased()
        if let cut = s.firstIndex(where: { $0 == "#" || $0 == "?" }) { s = String(s[..<cut]) }
        for suffix in ["/files", "/commits", "/checks", "/diffs", "/"] where s.hasSuffix(suffix) { s.removeLast(suffix.count) }
        return s
    }
}
