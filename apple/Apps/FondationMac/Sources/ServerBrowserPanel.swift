import SwiftUI
import FondationKit

/// Browser panel of the Mac: a tab the agent opened in the daemon's headless browser is watched
/// through `/api/preview-stream` (T3 desktop streams server tabs like other clients,
/// `PreviewSessionSnapshot.headless`). Without such a tab, the local browser preview stays.
@MainActor
enum ServerBrowserSelection {
    /// Set by "Prendre la main" so the panel shows that tab.
    static var requestedTabId: String?
}

struct ServerBrowserPanel<Fallback: View>: View {
    @Bindable var store: FondationStoreViewModel
    @ViewBuilder var fallback: () -> Fallback
    @State private var tabs: [PreviewTabInfo] = []

    private var tab: PreviewTabInfo? {
        let server = tabs.filter { $0.headless == true }
        if let r = ServerBrowserSelection.requestedTabId, let t = server.first(where: { $0.tabId == r }) { return t }
        let mine = server.filter { $0.threadId == nil || $0.threadId == store.selectedThreadId }
        return mine.last
    }

    var body: some View {
        Group {
            if let t = tab {
                PreviewStreamView(base: store.baseURL, threadId: t.threadId ?? "", tabId: t.tabId)
                    .id(t.tabId)
            } else {
                fallback()
            }
        }
        .task {
            while !Task.isCancelled {
                if let (d, r) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/preview")),
                   (r as? HTTPURLResponse)?.statusCode == 200,
                   let list = try? JSONDecoder().decode([PreviewTabInfo].self, from: d), list != tabs {
                    tabs = list
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
