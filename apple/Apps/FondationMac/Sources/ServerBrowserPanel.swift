import SwiftUI
import FondationKit

/// Browser panel of the Mac: a tab the agent opened in the daemon's headless browser is watched
/// through `/api/preview-stream` (server tabs stream like any other client tab,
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
        // FONDATION_SERVER_TAB: shows that daemon tab at launch (parity and proof captures).
        let requested = ServerBrowserSelection.requestedTabId ?? ProcessInfo.processInfo.environment["FONDATION_SERVER_TAB"]
        if let r = requested, let t = server.first(where: { $0.tabId == r }) { return t }
        let mine = server.filter { $0.threadId == nil || $0.threadId == store.selectedThreadId }
        return mine.last
    }

    /// Handle on the stream shown, so the address bar drives the remote page (same idiom as iPhone).
    @State private var remote = PreviewStreamRemote()

    var body: some View {
        Group {
            if let t = tab {
                VStack(spacing: 0) {
                    RemoteTabAddressBar(tab: t, remote: remote, base: store.baseURL, agentTabs: agentTabs) {
                        ServerBrowserSelection.requestedTabId = nil
                        Task { await refresh() }
                    }
                    Rectangle().fill(.primary.opacity(0.08)).frame(height: 1)
                    PreviewStreamView(base: store.baseURL, threadId: t.threadId ?? "", tabId: t.tabId, remote: remote, pageURL: t.url, fillsPane: true)
                        .id(t.tabId)
                        .overlay { ReconnectingPreviewOverlay(remote: remote) }
                        // Agent browser access: the daemon's tabs are the agent's (fondation-browser MCP).
                        .overlay(alignment: .bottomLeading) { AgentTabBadge().padding(10) }
                }
            } else {
                fallback()
            }
        }
        .task(id: store.baseURL) {
            // Long polled: the daemon answers when its tab list changes (LongPoll).
            var watch = LongPoll(store.baseURL.appendingPathComponent("api/preview"), fallback: .seconds(2))
            while let d = await watch.next() { apply(d) }
        }
    }

    /// Daemon tabs the agent drives for the thread shown.
    private var agentTabs: [PreviewTabInfo] {
        tabs.filter { $0.headless == true && ($0.threadId == nil || $0.threadId == store.selectedThreadId) }
    }

    private func refresh() async {
        if let (d, r) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/preview")),
           (r as? HTTPURLResponse)?.statusCode == 200 {
            apply(d)
        }
    }

    private func apply(_ d: Data) {
        if let list = try? JSONDecoder().decode([PreviewTabInfo].self, from: d), list != tabs {
            tabs = list
        }
    }
}

/// Address bar of a daemon tab: back, forward, reload and an editable URL. Navigation goes
/// through the stream's operate channel, so it needs control of the tab (Take control first when
/// the agent or another viewer has it); the buttons stay dim until then.
struct RemoteTabAddressBar: View {
    @Environment(\.colorScheme) private var scheme
    let tab: PreviewTabInfo
    let remote: PreviewStreamRemote
    let base: URL
    let agentTabs: [PreviewTabInfo]
    let onClosed: () -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var canOperate: Bool {
        guard let c = remote.client?.control else { return false }
        return c.canOperate && c.controller != "another-viewer"
    }

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                button("arrow.left", help: "Back") { remote.client?.goBack() }
                button("arrow.right", help: "Forward") { remote.client?.goForward() }
                button("arrow.clockwise", help: "Refresh (⌘R)") { remote.client?.reload() }
            }
            TextField("Search or enter URL", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(focused ? FStyle.textStrong(scheme) : FStyle.text(scheme).opacity(0.85))
                .focused($focused)
                .disabled(!canOperate)
                .onSubmit {
                    let raw = draft.trimmingCharacters(in: .whitespaces)
                    guard !raw.isEmpty else { return }
                    remote.client?.navigate(raw.contains("://") ? raw : "https://" + raw)
                    focused = false
                }
                .onExitCommand { draft = tab.url; focused = false }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(focused ? FStyle.pill(scheme).opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityLabel("Search or enter URL")
                .help(canOperate ? tab.url : "Take control to navigate this tab")
            Button { openHere() } label: {
                Image(systemName: "arrow.up.right.square").font(.system(size: 13))
                    .foregroundStyle(FStyle.textMuted(scheme)).frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(URL(string: tab.url)?.scheme?.hasPrefix("http") != true)
            .help("Open on this computer")
            .accessibilityLabel("Open on this computer")
            LocalhostForwardButton(pageURL: tab.url, base: base)
            CloseAgentBrowsersButton(base: base, tabs: agentTabs, onClosed: onClosed)
            if let control = remote.client?.control {
                Text(control.label)
                    .font(.system(size: 11))
                    .foregroundStyle(FStyle.textDim(scheme))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .onAppear { draft = tab.url }
        .onChange(of: tab.url) { _, u in if !focused { draft = u } }
    }

    private func openHere() {
        guard let u = URL(string: tab.url), u.scheme?.hasPrefix("http") == true else { return }
        // Un localhost d'une autre machine ne s'ouvre ici que transféré.
        if let port = BrowserLocalhost.port(of: tab.url), !BrowserLocalhost.isLocal(base), !LocalPortForwards.shared.isForwarding(port) {
            ToastCenter.shared.show(.error, "Unable to open in browser", description: LocalPortForwards.unavailable(port))
            return
        }
        NSWorkspace.shared.open(u)
    }

    private func button(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13))
                .foregroundStyle(FStyle.textMuted(scheme))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canOperate)
        .opacity(canOperate ? 1 : 0.4)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Small "Agent" badge on a tab the agent drives.
struct AgentTabBadge: View {
    var body: some View {
        Label("Agent", systemImage: "sparkles")
            .font(.system(size: 11, weight: .semibold))
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
            .accessibilityLabel("Agent tab")
            .help("The agent opened this page with Agent browser access.")
    }
}

/// Opens the Browser panel when an agent opens a page for the selected thread (agent browser
/// access). Long polls `/api/preview` like the panel; a new daemon tab of the selected thread, or a
/// new URL in it, selects that tab and posts `.fondationOpenInPreviewBrowser`.
@MainActor
final class AgentBrowserWatcher {
    static let shared = AgentBrowserWatcher()
    private var task: Task<Void, Never>?
    private var seen: [String: String] = [:]
    private var primed = false

    func start(store: FondationStoreViewModel) {
        guard task == nil else { return }
        task = Task { [weak self] in
            var watch: LongPoll?
            while !Task.isCancelled {
                let url = store.baseURL.appendingPathComponent("api/preview")
                if watch?.url != url { watch = LongPoll(url, fallback: .seconds(1.5)) }
                guard let d = await watch?.next() else { return }
                if let list = try? JSONDecoder().decode([PreviewTabInfo].self, from: d) {
                    self?.update(list.filter { $0.headless == true }, selected: store.selectedThreadId)
                }
            }
        }
    }

    private func update(_ tabs: [PreviewTabInfo], selected: String?) {
        defer {
            seen = Dictionary(tabs.map { ($0.tabId, $0.url) }, uniquingKeysWith: { _, b in b })
            primed = true
        }
        // Tabs already open at launch do not pop the panel.
        guard primed else { return }
        let changed = tabs.last { t in
            guard t.threadId == nil || t.threadId == selected else { return false }
            guard !t.url.isEmpty, t.url != "about:blank" else { return false }
            return seen[t.tabId] != t.url
        }
        guard let t = changed else { return }
        ServerBrowserSelection.requestedTabId = t.tabId
        NotificationCenter.default.post(name: .fondationOpenInPreviewBrowser, object: nil)
    }
}
