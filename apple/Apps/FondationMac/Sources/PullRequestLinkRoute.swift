import FondationKit
import Foundation
import SwiftUI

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

// MARK: Open Pull Request from Shortcuts (#3)

extension ActivityRoute {
    static let foundPullRequest = Notification.Name("fondation.activity.foundPullRequest")
    /// Found by its number and project, for the Pull requests page that is about to show or already does.
    static var found: AggregatedPullRequest?

    /// Opens pull request `number` of the project on the Pull requests page, or says why it can't.
    static func open(number: UInt64, projectId: String?, store: FondationStoreViewModel) async {
        switch await PullRequestLookup.find(number: number, projectId: projectId, list: {
            try await store.fetchAllPullRequests(state: $0, limit: PullRequestLookup.limit).items
        }) {
        case .found(let pr):
            found = pr
            NotificationCenter.default.post(name: .fondationCommand, object: "pullRequests")
            NotificationCenter.default.post(name: foundPullRequest, object: nil)
        case .missing: _ = ToastCenter.shared.show(.error, "Pull request #\(number) not found")
        case .unreadable: _ = ToastCenter.shared.show(.error, "Couldn't load pull requests")
        }
    }
}

/// On the Pull requests page: shows the one found for a shortcut, also when the page was already open.
struct FoundPullRequest: ViewModifier {
    @Binding var selected: AggregatedPullRequest?

    func body(content: Content) -> some View {
        content
            .onAppear(perform: take)
            .onReceive(NotificationCenter.default.publisher(for: ActivityRoute.foundPullRequest)) { _ in take() }
    }

    private func take() {
        guard let pr = ActivityRoute.found else { return }
        ActivityRoute.found = nil
        selected = pr
    }
}
