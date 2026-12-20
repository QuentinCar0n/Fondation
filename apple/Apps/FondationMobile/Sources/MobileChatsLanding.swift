import FondationKit
import SwiftUI

// iPhone Chats tab (home redesign, 2026-12-19): the root of the tab is a new chat, answer-app style.
// Top left, the account picture and the "Fondation" wordmark open the full list (Bots, Health, Mac
// screen, Archived chats, Search, Projects, Recent) as a pushed page; the gear of that page is the one
// door to Settings. Above the docked composer, the five most recent chats as plain rows.

// MARK: - Account

/// Name shown for the account: the profile's display name, else its email, else the product name.
@MainActor
enum MobileAccountName {
    static var current: String {
        let account = AccountStore.shared
        guard account.isSignedIn, let p = account.profile else { return MobileBrandTitle.product }
        if !p.displayName.isEmpty { return p.displayName }
        return p.email.isEmpty ? MobileBrandTitle.product : p.email
    }
}

/// Round account picture: the account photo, else its initials, else a person glyph.
struct MobileAccountPicture: View {
    var size: CGFloat = 34
    @State private var account = AccountStore.shared

    private var initials: String {
        guard account.isSignedIn, let p = account.profile else { return "" }
        return T3.monogram(p.displayName.isEmpty ? p.email : p.displayName)
    }

    var body: some View {
        ZStack {
            if account.isSignedIn, let photo = account.avatarImage {
                Image(decorative: photo, scale: 1).resizable().interpolation(.high).scaledToFill()
            } else if initials.isEmpty {
                Circle().fill(T3M.fg.opacity(0.08))
                Image(systemName: "person.fill")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(T3M.fg.opacity(0.75))
            } else {
                Circle().fill(T3M.primary)
                Text(initials)
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(T3M.onPrimary)
                    .minimumScaleFactor(0.6).lineLimit(1)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(T3M.fg.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

// MARK: - Landing header

/// Top left of the landing: account picture and wordmark, one button that opens the full list.
struct MobileLandingAccountButton: View {
    let action: () -> Void
    @State private var taps = 0

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            HStack(spacing: 10) {
                MobileAccountPicture(size: 34)
                Text(MobileBrandTitle.product)
                    .font(.scaled(22, weight: .semibold))
                    .kerning(-0.6)
                    .foregroundStyle(T3M.fg)
                    .lineLimit(1)
                    .fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(MobileBrandTitle.product), chats")
        .accessibilityHint("Opens your chats, projects, bots and settings.")
        .accessibilityIdentifier("fd.chats.avatar")
        .haptic(.tap, trigger: taps)
    }
}

/// Toolbar of the landing: the account button on the left; on the right only the bell, while
/// something waits for an answer.
struct MobileLandingToolbar: ToolbarContent {
    let onOpenList: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            MobileLandingAccountButton(action: onOpenList)
        }.withoutGlass()
        ToolbarItem(placement: .topBarTrailing) {
            if NoticeCenter.shared.needsYouCount > 0 {
                NoticeInboxButton(size: 17)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
    }
}

// MARK: - Recent chats

/// The most recent chats above the landing's composer: a status glyph and the title, one line each.
struct MobileHomeRecents: View {
    @Bindable var store: FondationStoreViewModel
    let onOpen: (String) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Five rows, three at the accessibility text sizes (the composer keeps its room).
    private var limit: Int { typeSize.isAccessibilitySize ? 3 : 5 }

    static func recent(_ store: FondationStoreViewModel, limit: Int) -> [ThreadSummary] {
        let homes = MobileBotsData.homeThreadIds(store)
        let archived = store.archivedThreadIds
        return (store.shell?.activeThreads ?? [])
            .filter { t in
                !archived.contains(t.id) && t.isSideChat != true && t.parentThreadId == nil
                    && !MobileBotsData.hidesThread(projectId: t.projectId, threadId: t.id, homeThreadIds: homes)
            }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
            .prefix(limit)
            .map { $0 }
    }

    var body: some View {
        let items = Self.recent(store, limit: limit)
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(items) { t in
                    MobileHomeRecentRow(thread: t) { onOpen(t.id) }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Recent chats")
            .accessibilityIdentifier("fd.home.recents")
            .transition(.opacity)
        }
    }
}

struct MobileHomeRecentRow: View {
    let thread: ThreadSummary
    let action: () -> Void

    private var needsYou: Bool { thread.runState.isAwaitingInput || thread.pendingApprovals > 0 }
    private var working: Bool { thread.runState.isWorking }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                glyph.frame(width: 18)
                Text(thread.title.isEmpty ? "New chat" : thread.title)
                    .font(.scaled(17))
                    .foregroundStyle(T3M.fg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 26)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .accessibilityLabel(thread.title.isEmpty ? "New chat" : thread.title)
        .accessibilityValue(needsYou ? "Needs you" : (working ? "Working" : ""))
        .accessibilityHint("Opens the chat")
        .accessibilityIdentifier("fd.home.recent.\(thread.id)")
    }

    @ViewBuilder private var glyph: some View {
        if needsYou {
            Circle().fill(T3M.warning).frame(width: 8, height: 8)
        } else if working {
            Circle().fill(T3M.primary).frame(width: 8, height: 8)
        } else {
            Image(systemName: "bubble.left")
                .font(.scaled(14, weight: .regular))
                .foregroundStyle(T3M.fg.opacity(0.55))
        }
    }
}

// MARK: - Full list page

/// Header of the full list page: Settings and Notifications on the left, the account name in the
/// middle, a round arrow on the right that returns to the new chat.
struct MobileChatsPageToolbar: ToolbarContent {
    let onSettings: () -> Void
    let onClose: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(action: onSettings) {
                Image(systemName: "gearshape").font(.scaled(17, weight: .regular)).foregroundStyle(T3M.fg)
            }
            .accessibilityLabel("Settings")
            .accessibilityHint("Opens settings and your Fondation account.")
            .accessibilityIdentifier("fd.settings.open")
        }
        if #available(iOS 26.0, *) { ToolbarSpacer(.fixed, placement: .topBarLeading) }
        ToolbarItem(placement: .topBarLeading) {
            NoticeInboxButton(size: 17)
                .accessibilityIdentifier("fd.chats.notifications")
        }
        ToolbarItem(placement: .principal) {
            Text(MobileAccountName.current)
                .font(.scaled(17, weight: .semibold))
                .foregroundStyle(T3M.fg)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: onClose) {
                Image(systemName: "arrow.right").font(.scaled(17, weight: .medium)).foregroundStyle(T3M.fg)
            }
            .accessibilityLabel("New chat")
            .accessibilityHint("Returns to the new chat screen.")
            .accessibilityIdentifier("fd.chats.list.close")
        }
    }
}

/// One destination row at the top of the full list (Bots, Health, Mac screen, Archived chats, Search).
struct MobileChatsDestinationRow: View {
    let icon: String
    let title: String
    var value: String? = nil
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.scaled(18, weight: .regular))
                    .foregroundStyle(T3M.fg)
                    .frame(width: 24)
                Text(title).font(.scaled(17)).foregroundStyle(T3M.fg).lineLimit(1)
                if let value {
                    Text(value).font(.scaled(15).monospacedDigit()).foregroundStyle(T3M.fg.opacity(0.7))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .listRowInsets(EdgeInsets())
        .listRowBackground(T3M.screen)
        .listRowSeparator(.hidden)
        .accessibilityLabel(value.map { "\(title), \($0)" } ?? title)
        .accessibilityIdentifier(identifier)
    }
}

/// The destinations of the full list, in the order of the old More menu: Bots, Health, the Mac
/// screen (when on), Archived chats and Search.
struct MobileChatsDestinations: View {
    @Bindable var store: FondationStoreViewModel
    let onArchived: () -> Void
    let onSearch: () -> Void
    @State private var desktop = MobileRemoteDesktop.shared

    var body: some View {
        MobileChatsDestinationRow(icon: "sparkles", title: "Bots", value: store.bots.isEmpty ? nil : "\(store.bots.count)",
                                  identifier: "fd.chats.more.bots") {
            MobileScreens.push(.bots()) // New bot is the + of the Bots page
        }
        MobileChatsDestinationRow(icon: "heart.text.square", title: "Health", identifier: "fd.chats.more.health") {
            MobileScreens.push(.health)
        }
        if let s = desktop.status(for: store), s.enabled {
            MobileChatsDestinationRow(icon: "display", title: "Mac screen", identifier: "fd.jumpspace.entry") {
                desktop.open = true
            }
            .accessibilityHint("Connect to \(MobileRemoteDesktop.name(s))")
        }
        MobileChatsDestinationRow(icon: "archivebox", title: "Archived chats",
                                  value: store.archivedThreadIds.isEmpty ? nil : "\(store.archivedThreadIds.count)",
                                  identifier: "fd.chats.more.archived", action: onArchived)
        MobileChatsDestinationRow(icon: "magnifyingglass", title: "Search", identifier: "fd.sidebar.search", action: onSearch)
    }
}

/// Menu of the iPhone "Recent" header: Select chats and recent searches (the old More menu's tail).
struct MobileChatsRecentMenu: View {
    let selecting: Bool
    let history: MobileThreadSearchHistory
    let advanced: Bool
    let onToggleSelect: () -> Void
    let onRecall: (String) -> Void
    let onClear: () -> Void

    var body: some View {
        Menu {
            Button(action: onToggleSelect) {
                Label(selecting ? "Cancel selection" : "Select chats", systemImage: "checkmark.circle")
            }
            if advanced && !history.queries.isEmpty {
                Menu {
                    ForEach(history.queries, id: \.self) { q in Button(q) { onRecall(q) } }
                    Button("Clear search history", role: .destructive) { history.clear(); onClear() }
                } label: { Label("Recent searches", systemImage: "clock") }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.scaled(14, weight: .medium))
                .foregroundStyle(T3M.fg)
                .frame(width: 32, height: 32)
                .background(T3M.fg.opacity(0.06), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .accessibilityLabel("Recent options")
        .accessibilityHint("Select chats or reuse a recent search")
        .accessibilityIdentifier("fd.chats.recent.menu")
    }
}
