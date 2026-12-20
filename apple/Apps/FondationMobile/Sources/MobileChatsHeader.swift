import FondationKit
import FondationJumpspace
import SwiftUI
import UIKit

// iPhone Chats list header (navigation flow, 2026-12-19): the list is the root of the Chats tab, its header
// carries the bell (only while something waits), a "More" menu, New chat and the account bubble that opens
// Settings. Search, Notifications, Health, the Mac screen, Bots, Archived chats, Select chats and recent
// searches live in the menu. The usage ring becomes a badge on the Usage tab when a limit passes the alert
// threshold. The iPad sidebar keeps its own header.

/// Section title of the chats list: one style for every group (15 pt semibold, secondary, sentence case).
struct MobileSectionTitleStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.scaled(FMetrics.headerSize, weight: .semibold))
            .foregroundStyle(T3M.muted)
            .accessibilityAddTraits(.isHeader)
    }
}

/// "More" menu of the iPhone chats list header.
struct MobileChatsMoreMenu: View {
    @Bindable var store: FondationStoreViewModel
    let selecting: Bool
    let onSearch: () -> Void
    let onToggleSelect: () -> Void
    let onArchived: () -> Void
    let history: MobileThreadSearchHistory
    let showRecentSearches: Bool
    let onRecall: (String) -> Void
    let onClearHistory: () -> Void
    @State private var desktop = MobileRemoteDesktop.shared

    var body: some View {
        Menu {
            // Search and Notifications left the header (minimal list, 2026-12-19): both stay here.
            Section {
                Button(action: onSearch) { Label("Search", systemImage: "magnifyingglass") }
                    .accessibilityIdentifier("fd.sidebar.search")
                Button { NoticeCenter.shared.toggleInbox() } label: {
                    let n = NoticeCenter.shared.needsYouCount
                    Label(n > 0 ? "Notifications (\(n))" : "Notifications", systemImage: "bell")
                }
            }
            Section {
                Button { MobileScreens.push(.health) } label: { Label("Health", systemImage: "heart.text.square") }
                    .accessibilityIdentifier("fd.chats.more.health")
                if let s = desktop.status(for: store), s.enabled {
                    Button { desktop.open = true } label: { Label("Mac screen", systemImage: "display") }
                        .accessibilityLabel("Connect to \(MobileRemoteDesktop.name(s))")
                        .accessibilityIdentifier("fd.jumpspace.entry")
                }
            }
            // Bots: the strip of the list shows them once one exists; the way in stays here too.
            Section {
                Button { MobileScreens.push(.bots()) } label: { Label("Bots", systemImage: "sparkles") }
                    .accessibilityIdentifier("fd.chats.more.bots")
                if store.bots.isEmpty {
                    Button { MobileScreens.push(.bots(newBot: true)) } label: { Label("New bot", systemImage: "plus") }
                }
            }
            Section {
                Button(action: onArchived) {
                    Label(store.archivedThreadIds.isEmpty ? "Archived chats" : "Archived chats (\(store.archivedThreadIds.count))",
                          systemImage: "archivebox")
                }
                .accessibilityIdentifier("fd.chats.more.archived")
                Button(action: onToggleSelect) {
                    Label(selecting ? "Cancel selection" : "Select chats", systemImage: "checkmark.circle")
                }
            }
            if showRecentSearches && !history.queries.isEmpty {
                Menu {
                    ForEach(history.queries, id: \.self) { q in Button(q) { onRecall(q) } }
                    Button("Clear search history", role: .destructive) { history.clear(); onClearHistory() }
                } label: { Label("Recent searches", systemImage: "clock") }
            }
        } label: {
            Image(systemName: "ellipsis.circle").foregroundStyle(T3M.fg)
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("fd.chats.more")
        .modifier(MobileRemoteDesktopHost(store: store))
    }
}

/// Keeps the Mac screen state fresh (every 30 s and on return) and hosts its full-screen view,
/// as the header button did before it moved into the menu.
struct MobileRemoteDesktopHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @State private var model = MobileRemoteDesktop.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task(id: store.baseURL) {
                while !Task.isCancelled {
                    await model.reload(store)
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await model.reload(store) } }
            }
            .fullScreenCover(isPresented: $model.open, onDismiss: { Task { await model.reload(store) } }) {
                RemoteDesktopView(store: store) { model.open = false }.accessibilityIdentifier("fd.jumpspace.view")
            }
    }
}

/// New chat button of the iPhone chats list header: opens the home (new chat).
struct MobileChatsComposeButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil").foregroundStyle(T3M.fg)
        }
        .accessibilityLabel("New chat")
        .accessibilityIdentifier("fd.sidebar.newThread") // E2E contract
    }
}

/// Last row of the iPhone chats list: Archived chats and their count, opens the archive.
struct MobileChatsArchivedRow: View {
    let count: Int
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text("Archived chats").font(.scaled(15)).foregroundStyle(T3M.muted)
                Text("\(count)").font(.scaled(15).monospacedDigit()).foregroundStyle(T3M.muted.opacity(0.8))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .padding(.top, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .listRowBackground(T3M.screen)
        .listRowSeparator(.hidden)
        .accessibilityLabel("Archived chats, \(count)")
        .accessibilityIdentifier("fd.chats.archived")
    }
}

// MARK: - Usage tab badge

extension MobileUsageStore {
    /// Badge of the Usage tab: the most constrained limit once it passes the alert threshold, else nil.
    func tabBadge(now: Date) -> Text? {
        guard let ring = ring(now: now), ring.level != .normal else { return nil }
        return Text("\(Int(ring.usedPercent.rounded()))%")
    }
}

/// Reads the limits every two minutes while connected, for the Usage tab badge (the header ring did it).
struct MobileUsageBadgeRefresh: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    /// iPhone only: the iPad sidebar keeps its ring, which reads the limits itself.
    let enabled: Bool

    func body(content: Content) -> some View {
        content.task(id: "\(store.baseURL.absoluteString)-\(store.isConnected)-\(enabled)") {
            guard enabled else { return }
            let usage = MobileUsageStore.shared
            usage.attach(store.baseURL)
            guard store.isConnected else { return }
            while !Task.isCancelled {
                await usage.refresh(store.baseURL)
                try? await Task.sleep(for: .seconds(120))
            }
        }
    }
}

// MARK: - Search

/// Search of the chats list. iPhone: the field always sits under the title and hides on scroll
/// (pull down to reveal, as in Mail), so the header needs no magnifier. iPad: the field shows
/// once the magnifier is tapped (mobileSearch).
struct MobileChatsSearch: ViewModifier {
    let phone: Bool
    @Binding var query: String
    @Binding var searching: Bool
    let prompt: String

    func body(content: Content) -> some View {
        if phone {
            content.searchable(text: $query, isPresented: $searching,
                               placement: .navigationBarDrawer(displayMode: .automatic), prompt: prompt)
        } else {
            content.mobileSearch(text: $query, isPresented: $searching, prompt: prompt)
        }
    }
}
