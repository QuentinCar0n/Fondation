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

/// The account as a round 44 pt header button: the photo, else initials in a tinted circle.
/// Signed in it opens Settings (profile at the top); signed out, `person.crop.circle` opens sign-in,
/// and Settings stays one tap away from there. Never the e-mail.
struct MobileAccountBarButton: View {
    let onSettings: () -> Void
    @State private var account = AccountStore.shared
    @State private var signingIn = false

    /// E2E: `-FONDATION_TEST_ACCOUNT_NAME <name>` draws the bar as signed in (initials), Debug only.
    private var testName: String? {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "FONDATION_TEST_ACCOUNT_NAME")
        #else
        return nil
        #endif
    }
    private var signedIn: Bool { account.isSignedIn || testName != nil }
    private var name: String { testName ?? MobileAccountName.current }

    var body: some View {
        Button { if signedIn { onSettings() } else { signingIn = true } } label: {
            if let testName {
                ZStack {
                    Circle().fill(MStyle.primary)
                    Text(FStyle.monogram(testName)).textFont(16, weight: .semibold).foregroundStyle(MStyle.onPrimary)
                }
                .frame(width: MobileRoundGlyph.diameter, height: MobileRoundGlyph.diameter)
            } else if account.isSignedIn {
                MobileAccountPicture(size: MobileRoundGlyph.diameter)
                    .contentShape(Circle())
            } else {
                MobileRoundGlyph(symbol: "person.crop.circle", size: 19, weight: .regular)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(signedIn ? "Account, \(name)" : "Account, signed out")
        .accessibilityHint(signedIn ? "Opens your account and settings." : "Opens sign-in.")
        .accessibilityIdentifier("fd.settings.open")
        .sheet(isPresented: $signingIn) {
            NavigationStack {
                MobileAccountSignIn()
                    .navigationTitle("Sign in")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { signingIn = false } }
                        ToolbarItem(placement: .primaryAction) {
                            Button("Settings") { signingIn = false; onSettings() }
                                .accessibilityIdentifier("fd.account.signin.settings")
                        }
                    }
            }
            .accessibilityIdentifier("fd.account.signin")
        }
        .onChange(of: account.isSignedIn) { _, on in if on { signingIn = false } }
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
                        .textFont(22, weight: .semibold)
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
            Text("Chats").textFont(16, weight: .medium)
            Image(systemName: "chevron.forward").glyphFont(12, weight: .semibold)
        }
        .foregroundStyle(MStyle.fg.opacity(0.75))
    }
}

/// Toolbar of the landing: the account button on the left; on the right only the bell, while
/// something waits for an answer.
struct MobileLandingToolbar: ToolbarContent {
    let onOpenList: () -> Void
    /// A chat opens over the landing: the bar draws the chat's title at once, so the wordmark goes first
    /// (the two were drawn over each other for the length of the zoom).
    var hidden = false

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            MobileLandingAccountButton(action: onOpenList)
                .opacity(hidden ? 0 : 1)
                // Gone at once with the push, whole again on the first frame of Back (issue #13): no curve,
                // not even the one of the navigation that changes it.
                .animation(nil, value: hidden)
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
        let threads = store.shell?.activeThreads ?? []
        let main = threads.filter(MainChatCenter.shared.owns) // #28: first, once
        return main + threads
            .filter { t in
                !archived.contains(t.id) && t.isSideChat != true && t.parentThreadId == nil && !MainChatCenter.shared.owns(t)
                    && !MobileBotsData.hidesThread(projectId: t.projectId, threadId: t.id, homeThreadIds: homes)
            }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
            .prefix(limit - main.count)
    }

    var body: some View {
        let items = Self.recent(store, limit: limit)
        if !items.isEmpty {
            Group {
                if typeSize.isAccessibilitySize {
                    // Only the rows the screen has room for: squeezed, they ran into each other.
                    ViewThatFits(in: .vertical) {
                        ForEach((1...items.count).reversed(), id: \.self) { n in rows(Array(items.prefix(n))) }
                    }
                } else {
                    rows(items)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Recent chats")
            .accessibilityIdentifier("fd.home.recents")
            .transition(.opacity)
        }
    }

    private func rows(_ items: [ThreadSummary]) -> some View {
        let asked = WaitingChats.above(store.shell?.activeThreads ?? [])
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { t in
                MobileHomeRecentRow(thread: t, childWaits: asked.contains(t.id)) { onOpen(t.id) }
            }
        }
    }
}

struct MobileHomeRecentRow: View {
    let thread: ThreadSummary
    /// A sub-agent or a side chat of it waits for an answer (`WaitingChats`, #12).
    var childWaits = false
    let action: () -> Void

    /// The main chat (#28) needs you when any chat does.
    private var isMain: Bool { MainChatCenter.shared.owns(thread) }
    private var needsYou: Bool {
        thread.waitsOnAnswer || childWaits || (isMain && (MainChatCenter.shared.overview?.counts["waiting"] ?? 0) > 0)
    }
    private var working: Bool { thread.runState.isWorking }
    /// Text of the person that did not leave (#16).
    private var unsent: Bool { MessageOutbox.shared.holdsUnsent(thread.id) }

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
                // (accessibility audit, E2E G3). Six at the accessibility text sizes (issue #21).
                Text(title)
                    // A chat that waits for you stands out by its weight too, not only by the dot's color.
                    .textFont(ReadingMetrics.mobileListTitle, weight: needsYou ? .medium : .regular)
                    .foregroundStyle(MStyle.fg)
                    .multilineTextAlignment(.leading)
                    .textLines(2, large: 6)
                    .truncationMode(.tail)
                    // Never squeezed by the greeting above: the audit read a compressed row as clipped text.
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 26)
            .textRow(height: 44)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(Rectangle())
            // [motion] The chat grows out of the home composer, not the row (MobileComposerZoom).
        }
        .buttonStyle(MobileRowPressStyle())
        .accessibilityLabel(title)
        .accessibilityValue(unsent ? "Not sent" : needsYou ? "Needs you" : (working ? "Working" : ""))
        .accessibilityHint("Opens the chat")
        .accessibilityIdentifier("fd.home.recent.\(thread.id)")
    }

    @ViewBuilder private var glyph: some View {
        if unsent {
            Image(systemName: "exclamationmark.circle").glyphFont(14, weight: .medium).foregroundStyle(MStyle.danger)
        } else if needsYou {
            Circle().fill(MStyle.warning).frame(width: 8, height: 8)
        } else if working {
            Circle().fill(MStyle.primary).frame(width: 8, height: 8)
        } else {
            Image(systemName: isMain ? MobileMainChat.symbol : "bubble.left")
                .glyphFont(14, weight: .regular)
                .foregroundStyle(MStyle.fg.opacity(0.55))
        }
    }
}

// MARK: - Full list page

/// Header of the full list page: the account (Settings) and Notifications on the left, the account name in the
/// middle, the same New chat button as in a thread on the right.
struct MobileChatsPageToolbar: ToolbarContent {
    let onSettings: () -> Void
    let onClose: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            // The account in the bar (owner review 2026-12-20): its picture opens the account and
            // Settings page (profile at the top); signed out, a neutral glyph opens sign-in.
            MobileAccountBarButton(onSettings: onSettings)
        }.withoutGlass()
        if #available(iOS 26.0, *) { ToolbarSpacer(.fixed, placement: .topBarLeading) }
        ToolbarItem(placement: .topBarLeading) {
            MobileRoundBell()
                .accessibilityIdentifier("fd.chats.notifications")
        }.withoutGlass()
        ToolbarItem(placement: .principal) {
            Text(MobileAccountName.current)
                .textFont(17, weight: .semibold)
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

/// One destination row at the top of the full list (Bots, Health, Mac screen, Archived chats).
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
                    .glyphFont(18, weight: .regular)
                    .foregroundStyle(MStyle.fg)
                    .frame(width: 24)
                Text(title).textFont(17).foregroundStyle(MStyle.fg).multilineTextAlignment(.leading).textLines(1)
                if let value {
                    Text(value).textFont(15).monospacedDigit().foregroundStyle(MStyle.fg.opacity(0.7))
                }
                if let status {
                    Circle().fill(status.color).frame(width: 7, height: 7)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .textRow(height: 46)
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
/// screen (when on), the screens of declarative extensions and Archived chats. Search is the field above them (MobileChatsSearch).
struct MobileChatsDestinations: View {
    @Bindable var store: FondationStoreViewModel
    let onArchived: () -> Void
    @State private var desktop = MobileRemoteDesktop.shared

    var body: some View {
        // Bots (owner review 2026-12-20): their mascots in one sideways row, a tap opens a bot,
        // "Bots ›" opens the full page (MobileBotsAvatarStrip.swift).
        MobileBotsAvatarStrip(store: store)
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
        MobileExtensionSurfaceRows()
        MobileChatsDestinationRow(icon: "archivebox", title: "Archived chats",
                                  value: store.archivedThreadIds.isEmpty ? nil : "\(store.archivedThreadIds.count)",
                                  identifier: "fd.chats.more.archived", action: onArchived)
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
                .glyphFont(14, weight: .medium)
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
