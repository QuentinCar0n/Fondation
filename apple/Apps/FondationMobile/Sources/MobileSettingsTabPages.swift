import SwiftUI
import FondationKit

/// The pages of the navigation tabs a user hid (Settings > Navigation tabs): their rows in Settings and
/// the "Usage" search result open the real page inside the settings stack, not an empty one.
struct MobileSettingsTabPage: View {
    @Bindable var store: FondationStoreViewModel
    /// "PRs", "Issues" or "Usage" (MobileNavigationTabsSettings.entries).
    let id: String

    static let ids: Set<String> = Set(MobileNavigationTabsSettings.entries.map(\.id))

    var body: some View {
        switch id {
        case "Usage":
            MobileUsageScreen(store: store, embedded: true)
        case "Issues":
            list { MobileIssuesListContent(store: store, query: "") }.navigationTitle("Issues")
        default:
            list { MobilePRListContent(store: store, query: "") }.navigationTitle("Pull requests")
        }
    }

    /// Same loading as the Pull requests tab: the active project's pull requests and issues.
    private func list<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .background(MStyle.screen.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .task(id: store.shell?.projects.count) {
                if let pid = store.activeProject?.id ?? store.shell?.projects.first?.id {
                    await store.refreshPullRequestsAndIssues(projectId: pid)
                }
            }
    }
}
