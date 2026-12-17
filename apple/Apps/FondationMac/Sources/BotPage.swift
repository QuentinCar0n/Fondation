import AppKit
import FondationKit
import SwiftUI

// [bots] A bot's page on the Mac (docs/bots/SPEC.md 8.1 and 13.7), the same structure as on iPhone:
// the bot's home thread is the page, under a centered header item (round face, name, one gray
// status line, `BotHeaderPrincipal`). A click on it shows the bot's profile in the main column
// (`BotPage`, BotProfile.swift), whose rows open their pages in the same column with a back button
// in the header (`BotHeaderBack`). An open approval card takes the composer's place
// (`MacBotApprovalPanel`); once answered, the thread keeps one gray line for it.

/// What the bot's page shows: its thread (`.conversation`), or its profile (`.settings`).
/// `.today`, `.screen` and `.journal` open the profile with that page on top (launch setting
/// `FONDATION_BOT_TAB`, links from elsewhere).
enum BotTab: String, CaseIterable {
    case today, conversation, screen, journal, settings
}

/// Pages opened from the profile.
enum BotProfileDest: String, Hashable, CaseIterable {
    case today, screen, journal, edit, proactive, autonomy, access, engine, channels, advanced

    var title: String {
        switch self {
        case .today: "Today"
        case .screen: "Screen"
        case .journal: "Journal"
        case .edit: "Edit"
        case .proactive: "Check in on its own"
        case .autonomy: "Autonomy"
        case .access: "Apps & folders"
        case .engine: "Engine"
        case .channels: "Channels"
        case .advanced: "Advanced"
        }
    }
}

/// The pages open over the profile, shared by the page and the column header's back button.
@MainActor @Observable
final class BotPageNav {
    static let shared = BotPageNav()
    var path: [BotProfileDest] = []
    /// The bot the path belongs to: another bot starts on its profile.
    var botId: String?

    func reset(for botId: String) {
        guard self.botId != botId else { return }
        self.botId = botId
        path = []
    }

    /// One page back: the page under the top one, the profile, then the thread.
    func back(_ tab: Binding<BotTab>) {
        if !path.isEmpty {
            withAnimation(.snappy(duration: 0.22)) { _ = path.removeLast() }
        } else {
            tab.wrappedValue = .conversation
        }
    }

    func push(_ d: BotProfileDest) {
        withAnimation(.snappy(duration: 0.22)) { path.append(d) }
    }
}

/// The profile and its pages, in the main column (the thread is drawn by the root view).
struct BotPage: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @Binding var tab: BotTab
    /// The bot was deleted, or no longer exists: leave the page.
    var onClose: () -> Void = {}
    @State private var nav = BotPageNav.shared
    @State private var listChecked = false
    @Environment(\.colorScheme) private var scheme

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        Group {
            if let bot {
                if let top = nav.path.last {
                    BotProfilePage(store: store, bot: bot, dest: top, tab: $tab, onDeleted: onClose)
                        .id(top)
                        .transition(.opacity)
                } else {
                    BotProfile(store: store, bot: bot, tab: $tab)
                        .transition(.opacity)
                }
            } else {
                missing
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.botQuietFooters, true)
        .background {
            // Escape goes one page back, like the back button.
            Button("") { nav.back($tab) }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
        }
        .onAppear {
            nav.reset(for: botId)
            absorb(tab)
            // Launch setting for proofs: `FONDATION_BOT_PAGE=access|advanced|...`, a profile page on top.
            if !Self.launchPageApplied, let raw = ProcessInfo.processInfo.environment["FONDATION_BOT_PAGE"],
               let dest = BotProfileDest(rawValue: raw) {
                Self.launchPageApplied = true
                nav.path = [dest]
            }
        }
        .onChange(of: botId) { _, id in nav.reset(for: id) }
        .onChange(of: tab) { _, t in absorb(t) }
        .task(id: botId) {
            listChecked = false
            if bot == nil { await store.loadBots() }
            listChecked = true
        }
    }

    @MainActor private static var launchPageApplied = false

    /// `.today`, `.screen`, `.journal`: the profile with that page on top.
    private func absorb(_ t: BotTab) {
        let dest: BotProfileDest? = switch t {
        case .today: .today
        case .screen: .screen
        case .journal: .journal
        default: nil
        }
        if let dest {
            nav.path = [dest]
            tab = .settings
        } else if t == .conversation {
            nav.path = []
        }
    }

    @ViewBuilder
    private var missing: some View {
        VStack(spacing: 6) {
            if listChecked {
                Text("This bot no longer exists").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.fg(scheme))
                Text("It was deleted, or this Mac is connected to another environment.")
                    .font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Header

/// Leading item of the column header on the profile and its pages: a back chevron (Escape).
struct BotHeaderBack: View {
    @Binding var tab: BotTab
    @State private var nav = BotPageNav.shared
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    private var parentTitle: String {
        if nav.path.count >= 2 { return nav.path[nav.path.count - 2].title }
        return nav.path.isEmpty ? "Conversation" : "Profile"
    }

    var body: some View {
        if tab != .conversation {
            Button { nav.back($tab) } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(T3.fg(scheme))
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(T3.fg(scheme).opacity(hover ? 0.08 : 0)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .help("Back to \(parentTitle) (Esc)")
            .accessibilityLabel("Back to \(parentTitle)")
        }
    }
}

/// Centered item of the column header. On the thread: the bot's round face, its name and one gray
/// status line; a click shows its profile. On the profile: the bot's name, or the open page's title.
struct BotHeaderPrincipal: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @Binding var tab: BotTab
    @State private var nav = BotPageNav.shared
    @State private var proactive = BotProactiveStore.shared
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let bot = store.bots.first(where: { $0.id == botId }) {
            if tab == .conversation {
                threadItem(bot)
            } else {
                Text(nav.path.last?.title ?? bot.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(T3.fg(scheme))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    private func threadItem(_ bot: Bot) -> some View {
        let waiting = !BotApprovalQueue.openCards(bot, page: store.currentPage).isEmpty
        return Button { tab = .settings } label: {
            HStack(spacing: 8) {
                BotRoundAvatar(bot: bot, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 3) {
                        Text(bot.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                            .foregroundStyle(T3.textMuted(scheme))
                            .opacity(hover ? 1 : 0.6)
                    }
                    BotStatusLineView(bot: bot, feed: proactive.feed(bot.id), waiting: waiting, allStopped: store.botsStopped)
                }
            }
            .padding(.leading, 4).padding(.trailing, 10).padding(.vertical, 3)
            .background(Capsule().fill(T3.fg(scheme).opacity(hover ? 0.07 : 0)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Show \(bot.name)'s profile and settings")
        .accessibilityHint("Shows the bot's profile and settings")
        .task(id: bot.id) {
            await proactive.refresh(bot.id, store: store)
            proactive.startPolling(store: store)
        }
    }
}

/// The gray line under the bot's name (`BotStatusLine`, shared with iPhone); a small amber dot
/// only for "Waiting for you". Ticks every 30 seconds.
struct BotStatusLineView: View {
    let bot: Bot
    let feed: BotTodayFeed?
    let waiting: Bool
    let allStopped: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let line = BotStatusLine.text(bot: bot, feed: feed, waiting: waiting, allStopped: allStopped, now: ctx.date)
            HStack(spacing: 4) {
                if line.waiting { Circle().fill(FondationPalette.amber).frame(width: 6, height: 6) }
                Text(line.text).font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                    .contentTransition(.numericText())
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(line.text)
        }
    }
}

/// The bot's emoji on a soft disc, or its initial.
struct BotRoundAvatar: View {
    let bot: Bot
    var size: CGFloat = 28
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let emoji = bot.avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if !emoji.isEmpty && emoji.count <= 2 {
                Text(emoji).font(.system(size: size * 0.55))
                    .frame(width: size, height: size)
                    .background(Circle().fill(T3.fg(scheme).opacity(scheme == .dark ? 0.12 : 0.07)))
            } else {
                BotAvatar(avatar: bot.avatar, name: bot.name, size: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// What keeps the bot from working, above its thread: a permission it lacks, or every bot stopped.
struct BotThreadIssueBar: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @State private var busy = false

    var body: some View {
        if let bot = store.bots.first(where: { $0.id == botId }),
           let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
            BotIssueCard(issue: issue, busy: busy, primary: store.botsStopped ? {
                Task { busy = true; await store.resumeAllBots(); busy = false }
            } : nil)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }
}

// MARK: - Approval panel

/// An open approval card in place of the composer: the app's tile, "<Bot> wants to" and the action,
/// "1 of N" when several wait, the card's capture when there is one, then "Allow for this session",
/// Decline (Escape) and Allow (Return) at the right. The same answers as the thread's card
/// (`respondApproval` with "once", "session" or "deny"); a click or key posted by Fondation Computer
/// Helper never answers it.
struct MacBotApprovalPanel: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    /// Open cards, oldest first; the panel answers the first one.
    let cards: [TurnItem]
    @State private var responding: Set<String> = []
    @State private var appeared = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let card = cards.first, let reqId = card.kind.requestId {
            let raw = card.kind.command ?? card.kind.title ?? card.kind.name ?? "Approve an action"
            let busy = responding.contains(reqId)
            VStack(alignment: .leading, spacing: 14) {
                if let path = card.kind.previewPath {
                    BotApprovalPreview(path: path, target: card.kind.previewTarget, maxHeight: 150)
                        .frame(maxWidth: 320, alignment: .leading)
                }
                HStack(alignment: .center, spacing: 12) {
                    MacBotAppTile(bundleId: BotAppName.bundleId(inAction: raw), size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(bot.name) wants to").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                        Text(BotApprovalText.humanize(raw))
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.fg(scheme))
                            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    if cards.count > 1 {
                        Text("1 of \(cards.count)").font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(T3.textMuted(scheme))
                    }
                }
                .accessibilityElement(children: .combine)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button("Allow for this session") { respond(reqId, "session") }
                        .buttonStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundStyle(T3.textMuted(scheme))
                        .padding(.trailing, 6)
                        .help("Allow this and the same action again until the bot's session ends")
                    Button("Decline") { respond(reqId, "deny") }
                        .buttonStyle(BotPanelButtonStyle(prominent: false))
                        .keyboardShortcut(.cancelAction)
                        .help("Decline (Esc)")
                    Button("Allow") { respond(reqId, "once") }
                        .buttonStyle(BotPanelButtonStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                        .help("Allow (Return)")
                }
                .disabled(busy)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(T3.fg(scheme).opacity(0.1)))
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.1), radius: 18, y: 6)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 12)
            .onAppear { withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) { appeared = true } }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Approval needed")
            .onChange(of: cards.compactMap(\.kind.requestId)) { _, ids in responding.formIntersection(ids) }
        }
    }

    private func respond(_ reqId: String, _ mode: String) {
        // A bot cannot approve its own action (final review C2).
        guard !HelperEventGuard.ignoresCurrentEvent(), !responding.contains(reqId) else { return }
        responding.insert(reqId)
        Task { await store.respondApproval(threadId: bot.homeThreadId, requestId: reqId, mode: mode) }
    }

    /// Request ids the panel shows for this page, for the thread to leave out (nil: not a bot page).
    static func panelIds(store: FondationStoreViewModel, botId: String?, page: TimelinePage?) -> Set<String>? {
        guard let botId, let bot = store.bots.first(where: { $0.id == botId }) else { return nil }
        return Set(BotApprovalQueue.openCards(bot, page: page).compactMap(\.kind.requestId))
    }
}

/// Regular-size buttons of the approval panel: Allow filled with the accent (also when the window
/// is not key), Decline quiet. Hover lifts them a little.
struct BotPanelButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        PanelButton(configuration: configuration, prominent: prominent)
    }

    private struct PanelButton: View {
        let configuration: Configuration
        let prominent: Bool
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(prominent ? T3.onAccent(scheme) : T3.fg(scheme))
                .frame(minWidth: 84, minHeight: 30)
                .padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(prominent ? T3.accent(scheme) : T3.fg(scheme).opacity(scheme == .dark ? 0.1 : 0.07)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(hover ? 0.08 : 0)))
                .opacity(configuration.isPressed ? 0.75 : enabled ? 1 : 0.5)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onHover { hover = $0 }
        }
    }
}

// MARK: - Apps

/// A Mac app named by its bundle ID: its real name and icon when it is installed, else a readable
/// name (`BotAppName`). Looked up once per bundle ID.
@MainActor
enum MacBotApps {
    private static var names: [String: String] = [:]
    private static var icons: [String: NSImage] = [:]
    private static var missing: Set<String> = []

    static func url(_ bundleId: String) -> URL? {
        if missing.contains(bundleId) { return nil }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
        if url == nil { missing.insert(bundleId) }
        return url
    }

    static func isInstalled(_ bundleId: String) -> Bool { url(bundleId) != nil }

    static func name(_ bundleId: String) -> String {
        if let n = names[bundleId] { return n }
        var n = BotAppName.displayName(bundleId)
        if let url = url(bundleId) {
            n = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        names[bundleId] = n
        return n
    }

    static func icon(_ bundleId: String) -> NSImage? {
        if let i = icons[bundleId] { return i }
        guard let url = url(bundleId) else { return nil }
        let i = NSWorkspace.shared.icon(forFile: url.path)
        icons[bundleId] = i
        return i
    }
}

/// An app's icon (installed app), a gray app tile (unknown app), or an amber raised hand (no app).
struct MacBotAppTile: View {
    let bundleId: String?
    var size: CGFloat = 32

    var body: some View {
        Group {
            if let bundleId, let icon = MacBotApps.icon(bundleId) {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: size, height: size)
            } else {
                Image(systemName: bundleId == nil ? "hand.raised.fill" : "app.fill")
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size * 0.84, height: size * 0.84)
                    .background(bundleId == nil ? FondationPalette.amber : Color.gray,
                                in: RoundedRectangle(cornerRadius: size * 0.2, style: .continuous))
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Small colored label (decision, result, "Webhook").
struct BotTag: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(Capsule().fill(color.opacity(0.14)))
            .lineLimit(1)
            .fixedSize()
    }
}

extension EnvironmentValues {
    /// [bots] The bot's profile pages leave out the explanatory section footers. A line that
    /// prevents a mistake (VM warnings, the team's chain limit, API key warnings) stays.
    @Entry var botQuietFooters = false
}
