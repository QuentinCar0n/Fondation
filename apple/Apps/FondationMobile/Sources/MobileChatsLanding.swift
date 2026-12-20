import FondationKit
import SwiftUI

// iPhone Chats tab (home redesign, 2026-12-19): the root of the tab is a new chat, answer-app style.
// Top left, the account picture and the "Fondation" wordmark open the full list (Bots, Health, Mac
// screen, Archived chats, Search, Projects, Recent) as a pushed page; the gear of that page is the one
// door to Settings. Above the docked composer, the five most recent chats as plain rows.

// MARK: - Account

/// Name shown for the account in page headers: the profile's display name, else the product name.
/// Never the e-mail (owner review 2026-12-20, privacy): it shows only on the account detail page.
@MainActor
enum MobileAccountName {
    static var current: String {
        let account = AccountStore.shared
        guard account.isSignedIn, let p = account.profile, !p.displayName.isEmpty else { return MobileBrandTitle.product }
        return p.displayName
    }
}

/// Round account picture: the account photo, else its initials, else a person glyph.
struct MobileAccountPicture: View {
    var size: CGFloat = 34
    @State private var account = AccountStore.shared

    private var initials: String {
        guard account.isSignedIn, let p = account.profile else { return "" }
        return FStyle.monogram(p.displayName.isEmpty ? p.email : p.displayName)
    }

    var body: some View {
        ZStack {
            if account.isSignedIn, let photo = account.avatarImage {
                Image(decorative: photo, scale: 1).resizable().interpolation(.high).scaledToFill()
            } else if initials.isEmpty {
                Circle().fill(MStyle.fg.opacity(0.08))
                Image(systemName: "person.fill")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(MStyle.fg.opacity(0.75))
            } else {
                Circle().fill(MStyle.primary)
                Text(initials)
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(MStyle.onPrimary)
                    .minimumScaleFactor(0.6).lineLimit(1)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(MStyle.fg.opacity(0.08), lineWidth: 0.5))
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
            // The wordmark keeps its full width: on a narrow bar (iPhone Duo layout) it was squeezed
            // to a clipped "Fondation" (accessibility audit, E2E G3).
            HStack(spacing: 10) {
                MobileAccountPicture(size: 34)
                if !typeSize.isAccessibilitySize {
                    Text(MobileBrandTitle.product)
                        .font(.scaled(22, weight: .semibold))
                        .kerning(-0.6)
                        .foregroundStyle(MStyle.fg)
                        .fixedSize()
                }
                chatsLabel.fixedSize()
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Chats")
        .accessibilityHint("Opens your chats, projects, bots and settings.")
        .accessibilityIdentifier("fd.chats.avatar")
        .haptic(.tap, trigger: taps)
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    private var chatsLabel: some View {
        HStack(spacing: 4) {
            Text("Chats").font(.scaled(16, weight: .medium))
            Image(systemName: "chevron.forward").font(.scaled(12, weight: .semibold))
        }
        .foregroundStyle(MStyle.fg.opacity(0.75))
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
        if NoticeCenter.shared.needsYouCount > 0 {
            ToolbarItem(placement: .topBarTrailing) {
                MobileRoundBell()
            }.withoutGlass()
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

    /// The title's first line, trimmed: a title that still holds the prompt's later lines would
    /// otherwise draw a cut second line.
    private var title: String {
        let first = thread.title.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let t = first.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "New chat" : t
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                glyph.frame(width: 18)
                // Two lines at most: a long title wraps once instead of reading as clipped text
                // (accessibility audit, E2E G3).
                Text(title)
                    .font(.scaled(17))
                    .foregroundStyle(MStyle.fg)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    // Never squeezed by the greeting above: the audit read a compressed row as clipped text.
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 26)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            // [motion] The chat grows from its row, and its Back swipe has a source to return to.
            .mobileZoomSource(.thread(thread.id), cornerRadius: 12)
        }
        .buttonStyle(MobileRowPressStyle())
        .accessibilityLabel(title)
        .accessibilityValue(needsYou ? "Needs you" : (working ? "Working" : ""))
        .accessibilityHint("Opens the chat")
        .accessibilityIdentifier("fd.home.recent.\(thread.id)")
    }

    @ViewBuilder private var glyph: some View {
        if needsYou {
            Circle().fill(MStyle.warning).frame(width: 8, height: 8)
        } else if working {
            Circle().fill(MStyle.primary).frame(width: 8, height: 8)
        } else {
            Image(systemName: "bubble.left")
                .font(.scaled(14, weight: .regular))
                .foregroundStyle(MStyle.fg.opacity(0.55))
        }
    }
}

// MARK: - Full list page

/// Header of the full list page: Settings and Notifications on the left, the account name in the
/// middle, the same New chat button as in a thread on the right.
struct MobileChatsPageToolbar: ToolbarContent {
    let onSettings: () -> Void
    let onClose: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(action: onSettings) { MobileRoundGlyph(symbol: "gearshape", weight: .regular) }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .accessibilityHint("Opens settings and your Fondation account.")
                .accessibilityIdentifier("fd.settings.open")
        }.withoutGlass()
        if #available(iOS 26.0, *) { ToolbarSpacer(.fixed, placement: .topBarLeading) }
        ToolbarItem(placement: .topBarLeading) {
            MobileRoundBell()
                .accessibilityIdentifier("fd.chats.notifications")
        }.withoutGlass()
        ToolbarItem(placement: .principal) {
            Text(MobileAccountName.current)
                .font(.scaled(17, weight: .semibold))
                .foregroundStyle(MStyle.fg)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: onClose) { MobileRoundGlyph.compose() }
                .buttonStyle(.plain)
                .accessibilityLabel("New chat")
                .accessibilityHint("Returns to the new chat screen.")
                .accessibilityIdentifier("fd.chats.list.close")
        }.withoutGlass()
    }
}

/// One destination row at the top of the full list (Bots, Health, Mac screen, Archived chats, Search).
struct MobileChatsDestinationRow: View {
    let icon: String
    let title: String
    var value: String? = nil
    /// A small status dot after the value (Bots: someone needs you, or working), with its words.
    var status: (color: Color, label: String)? = nil
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.scaled(18, weight: .regular))
                    .foregroundStyle(MStyle.fg)
                    .frame(width: 24)
                Text(title).font(.scaled(17)).foregroundStyle(MStyle.fg).lineLimit(1)
                if let value {
                    Text(value).font(.scaled(15).monospacedDigit()).foregroundStyle(MStyle.fg.opacity(0.7))
                }
                if let status {
                    Circle().fill(status.color).frame(width: 7, height: 7)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .listRowInsets(EdgeInsets())
        .listRowBackground(MStyle.screen)
        .listRowSeparator(.hidden)
        .accessibilityLabel([title, value, status?.label].compactMap { $0 }.joined(separator: ", "))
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

    /// Amber when a bot needs you, green while one works, red when all are stopped; else no dot.
    private var botsStatus: (color: Color, label: String)? {
        if store.botsStopped { return (FondationPalette.diffRed, "All stopped") }
        let words = store.bots.map {
            BotStatusWord.of($0, waiting: MobileBotsData.waiting($0, store: store) > 0, allStopped: false)
        }
        if words.contains(.needsYou) { return (FStatus.needsYouColor, "Needs you") }
        if words.contains(.working) { return (BotStatus.working.color, "Working") }
        return nil
    }

    var body: some View {
        // Bots (owner review 2026-12-20): one quiet row, the count and a status dot. No strip of
        // cards here; New bot and the bots themselves live on the Bots page.
        MobileChatsDestinationRow(icon: "sparkles", title: "Bots", value: store.bots.isEmpty ? nil : "\(store.bots.count)",
                                  status: botsStatus, identifier: "fd.chats.more.bots") {
            MobileScreens.push(.bots()) // New bot is the + of the Bots page
        }
        .task(id: store.baseURL) { await store.refreshBots() }
        .task { BotProactiveStore.shared.startPolling(store: store) }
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
                .foregroundStyle(MStyle.fg)
                .frame(width: 32, height: 32)
                .background(MStyle.fg.opacity(0.06), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .accessibilityLabel("Recent options")
        .accessibilityHint("Select chats or reuse a recent search")
        .accessibilityIdentifier("fd.chats.recent.menu")
    }
}
