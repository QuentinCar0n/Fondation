import AppKit
import FondationKit
import SwiftUI

// [bots] Design v4 on the Mac (docs/bots/SPEC.md 8.1). A bot's page is its home thread. The column
// header shows the bot's face, its name and one live status word (or what it does right now, with
// a shimmer while it works); a gear at the right and the face open its settings sheet
// (BotSettingsSheet.swift). An open approval card sits in the thread, left aligned
// (`MacBotApprovalItem`), and the composer stays usable under it: Command-Return answers Allow, Escape
// answers Not now while the composer is empty and the card has been on screen for a moment.

/// What the bot's page opens: nothing over its thread (`.conversation`), or its settings sheet.
/// `.today`, `.screen` and `.journal` open that live surface in the inspector (BotInspector.swift)
/// (launch setting `FONDATION_BOT_TAB`, links from elsewhere).
enum BotTab: String, CaseIterable {
    case today, conversation, screen, journal, settings
}

// MARK: - Status

/// The one status word of a bot on the Mac, the same in the sidebar, the header and the menu bar.
@MainActor
enum MacBotStatus {
    /// Cards or items waiting for the user: open cards of the shown thread, the home thread's
    /// pending approvals, or a proactive bot's "Needs you" items.
    static func waiting(_ bot: Bot, store: FondationStoreViewModel) -> Bool {
        if !BotApprovalQueue.openCards(bot, page: store.currentPage).isEmpty { return true }
        let home = store.shell?.activeThreads.first { $0.id == bot.homeThreadId }
        if BotSidebarItem.make(bot: bot, homeThread: home).unread > 0 { return true }
        return BotProactiveStore.shared.needsYouCount(bot.id) > 0
    }

    /// Cards waiting in the bot's home thread (its pending approvals, open cards of the shown thread).
    static func homeCards(_ bot: Bot, store: FondationStoreViewModel) -> Int {
        let home = store.shell?.activeThreads.first { $0.id == bot.homeThreadId }
        return max(BotApprovalQueue.openCards(bot, page: store.currentPage).count, BotSidebarItem.make(bot: bot, homeThread: home).unread)
    }

    static func word(_ bot: Bot, store: FondationStoreViewModel) -> BotStatusWord {
        BotStatusWord.of(bot, waiting: waiting(bot, store: store), allStopped: store.botsStopped)
    }
}

/// The status word, or the current action while the bot works. Gray; amber with a small dot only
/// for "Needs you"; shimmers while the bot works.
struct MacBotStatusText: View {
    let word: BotStatusWord
    var action: String? = nil
    var size: CGFloat = 11
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let text = word == .working ? (action ?? word.label) : word.label
        HStack(spacing: 4) {
            if word.isNeedsYou { Circle().fill(BotStyle.amber).frame(width: 6, height: 6) }
            Text(text)
                .textFont(size, weight: word.isNeedsYou ? .semibold : .regular)
                .foregroundStyle(word.isNeedsYou ? BotStyle.amber : FStyle.textMuted(scheme))
                .lineLimit(1)
                .botShimmer(word == .working)
                .contentTransition(.opacity)
        }
        .animation(.snappy(duration: 0.2), value: text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

// MARK: - Header

/// Leading item of the column header on a bot's page: the face (a click opens the settings), the
/// name and the live status. Holds the settings sheet and the approval keys.
struct BotThreadHeader: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @Binding var tab: BotTab
    /// The bot was deleted from its settings: leave the page.
    var onDeleted: () -> Void = {}
    @State private var proactive = BotProactiveStore.shared
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        Group {
            if let bot {
                let word = MacBotStatus.word(bot, store: store)
                HStack(spacing: 9) {
                    Button { tab = .settings } label: {
                        BotAvatar(bot: bot, size: 28)
                            .overlay(Circle().fill(Color.white.opacity(hover ? 0.08 : 0)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hover = $0 }
                    .help("\(bot.name)'s settings")
                    .accessibilityLabel("\(bot.name)'s settings")
                    .accessibilityIdentifier("fd.bot.header.avatar")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(bot.name).textFont(13.5, weight: .semibold).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                            .accessibilityAddTraits(.isHeader)
                        MacBotStatusText(word: word, action: BotCurrentAction.text(page: store.currentPage, bot: bot))
                    }
                    .fixedSize()
                }
                .task(id: bot.id) {
                    await proactive.refresh(bot.id, store: store)
                    proactive.startPolling(store: store)
                }
            } else {
                ProgressView().controlSize(.small)
                    .task(id: botId) { await store.loadBots() }
            }
        }
        .sheet(isPresented: Binding(get: { tab == .settings }, set: { if !$0 { tab = .conversation } }),
               onDismiss: { BotPaneState.shared.settingsStart = nil }) {
            BotSettingsSheet(store: store, botId: botId, start: BotPaneState.shared.settingsStart,
                             close: { tab = .conversation }, onDeleted: onDeleted)
        }
        // A live surface asked for (launch tab, link) opens in the inspector, not in the sheet.
        .onAppear { routeLiveTab(tab) }
        .onChange(of: tab) { _, t in routeLiveTab(t) }
        .background(MacBotApprovalKeys(store: store, botId: botId))
    }

    private func routeLiveTab(_ t: BotTab) {
        guard let pane = BotPane(tab: t) else { return }
        BotPaneState.shared.pane = pane
        tab = .conversation
    }
}

/// Trailing gear of the column header on a bot's page: opens its settings.
struct BotSettingsGear: View {
    @Binding var tab: BotTab
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button { tab = .settings } label: {
            Image(systemName: "gearshape")
                .glyphFont(14, weight: .regular)
                .foregroundStyle(hover ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(FStyle.fg(scheme).opacity(hover ? (scheme == .dark ? 0.06 : 0.07) : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .keyboardShortcut(",", modifiers: [.command, .shift])
        .help("Bot settings (⇧⌘,)")
        .accessibilityLabel("Bot settings")
        .accessibilityIdentifier("fd.bot.header.settings")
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

// MARK: - Approval

/// Answers of the bot cards on the Mac, shared by the card's buttons and the Return and Escape keys.
@MainActor @Observable
final class MacBotApproval {
    static let shared = MacBotApproval()
    /// Cards answered from here whose decision has not come back yet.
    var responding: Set<String> = []
    /// When each open card first appeared on screen. The keys answer only a card that is shown and
    /// has been for `keyGrace`, so a key pressed as the card slides in (Return to send, Escape for
    /// a popover) never answers it.
    @ObservationIgnored private var shownAt: [String: Date] = [:]
    static let keyGrace: TimeInterval = 0.8

    func noteShown(_ reqId: String) {
        if shownAt[reqId] == nil { shownAt[reqId] = Date() }
    }

    /// True when the card has been on screen for at least `keyGrace`.
    func keysMayAnswer(_ reqId: String, now: Date = Date()) -> Bool {
        guard let t = shownAt[reqId] else { return false }
        return now.timeIntervalSince(t) >= Self.keyGrace
    }

    /// Keys: Command-Return is "Allow" (approve_once), Escape is "Not now".
    func respond(store: FondationStoreViewModel, bot: Bot, card: TurnItem, go: Bool) {
        respond(store: store, bot: bot, card: card, answer: ApprovalAnswer(verb: go ? .allow : .notNow, subject: .bot))
    }

    /// [CORE-1] An answer of the card. A session answer counts toward "Always allow"; "Always allow
    /// <App>" answers for the session, then adds the app to the bot. A click or key posted by
    /// Fondation Computer Helper never answers.
    func respond(store: FondationStoreViewModel, bot: Bot, card: TurnItem, answer: ApprovalAnswer) {
        guard let reqId = card.kind.requestId, !responding.contains(reqId) else { return }
        responding.insert(reqId)
        let app = BotApprovalCardText.targetApp(card)
        if answer.scope == .session, answer.verb != .alwaysAllowApp, let app {
            BotGoCounter().recordGo(botId: bot.id, bundleId: app, requestId: reqId,
                                    alreadyAllowed: BotApprovalCardText.isAllowed(app, bot: bot))
        }
        Task {
            await store.respondApproval(threadId: bot.homeThreadId, requestId: reqId, mode: answer.scope.mode, feedback: answer.feedback)
            if answer.verb == .alwaysAllowApp, let app, await store.allowBotApp(bot.id, bundleId: app) == nil {
                BotGoCounter().reset(botId: bot.id, bundleId: app)
            }
            // An answer that did not land gives the buttons back after a while.
            try? await Task.sleep(for: .seconds(15))
            responding.remove(reqId)
        }
    }
}

/// A bot's approval card in its thread (design v4). Open: the shared card, left aligned, at most
/// 420 pt wide ([CORE-1] ApprovalCard). Answered: one gray line ("Allowed for this session · Open
/// TextEdit"), and under the card that took the second Allow for the same app, "TextEdit approved
/// twice. Always allow".
struct MacBotApprovalItem: View {
    @Bindable var store: FondationStoreViewModel
    let item: TurnItem
    let botId: String
    @State private var approval = MacBotApproval.shared
    @State private var allowing = false
    @State private var allowFailed = false
    /// Bumped after "Always allow", so the offer line reads the count again.
    @State private var counted = 0
    @Environment(\.colorScheme) private var scheme

    private var bot: Bot? { store.bots.first { $0.id == botId } }
    private var counter: BotGoCounter { BotGoCounter() }

    var body: some View {
        if item.kind.decision == nil, let reqId = item.kind.requestId, let bot, isOpen(bot) {
            ApprovalCard(
                subject: .bot,
                bot: bot,
                requestId: reqId,
                message: message,
                command: BotApprovalCardText.action(item, message: message),
                newAppLine: BotApprovalCardText.newAppLine(item, bot: bot),
                appName: newApp(bot).map(MacBotApps.name),
                previewPath: item.kind.previewPath,
                previewTarget: item.kind.previewTarget,
                disabled: approval.responding.contains(reqId)
            ) { answer(bot, $0) }
            .frame(maxWidth: 420, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
            .help("Allow: ⌘Return. Not now: Esc.")
            .onAppear { approval.noteShown(reqId) }
            .e2eMarker("fd.approval.card", value: reqId)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                trace
                offer
            }
        }
    }

    /// Open while the thread still waits on it.
    private func isOpen(_ bot: Bot) -> Bool {
        guard let page = store.currentPage, page.thread.id == item.threadId else { return true }
        return BotApprovalQueue.openCards(bot, page: page).contains { $0.kind.requestId == item.kind.requestId }
    }

    private var message: String {
        guard let page = store.currentPage, page.thread.id == item.threadId else { return BotApprovalCardText.fallback(item) }
        return BotApprovalCardText.message(for: item, in: page.items)
    }

    /// The card's app when the bot may not use it yet ("Always allow <App>" in the menu).
    private func newApp(_ bot: Bot) -> String? {
        guard let app = BotApprovalCardText.targetApp(item), !BotApprovalCardText.isAllowed(app, bot: bot) else { return nil }
        return app
    }

    private func answer(_ bot: Bot, _ answer: ApprovalAnswer) {
        guard !HelperEventGuard.ignoresCurrentEvent() else { return }
        approval.respond(store: store, bot: bot, card: item, answer: answer)
        counted += 1
    }

    private var trace: some View {
        ApprovalTraceLine(decision: item.kind.decision, action: BotApprovalCardText.fallback(item), requestId: item.kind.requestId)
    }

    @ViewBuilder
    private var offer: some View {
        let _ = counted
        if item.kind.decision == .approveSession, let reqId = item.kind.requestId, let bot,
           let app = BotApprovalCardText.targetApp(item),
           counter.offers(botId: bot.id, bundleId: app, requestId: reqId, alreadyAllowed: BotApprovalCardText.isAllowed(app, bot: bot)) {
            let name = MacBotApps.name(app)
            VStack(alignment: .leading, spacing: 2) {
                BotAlwaysAllowLine(appName: name, busy: allowing) { allow(app, bot: bot) }
                if allowFailed {
                    Text("Could not add \(name). Try again.").textFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                }
            }
            .frame(maxWidth: 420, alignment: .leading)
        }
    }

    private func allow(_ app: String, bot: Bot) {
        guard !allowing else { return }
        allowing = true
        allowFailed = false
        Task {
            if await store.allowBotApp(bot.id, bundleId: app) == nil {
                counter.reset(botId: bot.id, bundleId: app)
            } else {
                allowFailed = true
            }
            counted += 1
            allowing = false
        }
    }
}

/// Command-Return answers Allow and Escape answers Not now on the oldest open card of the bot's thread,
/// while the main window is key, no sheet is open, no text is being typed (an empty composer counts
/// as not typing) and the card has been on screen for `MacBotApproval.keyGrace`. A plain Return never
/// approves: it is the key that sends a message, and a card can replace the composer under it.
/// Keys posted by Fondation Computer Helper are left alone.
struct MacBotApprovalKeys: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @State private var monitor: Any?

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear { install() }
            .onDisappear { remove() }
    }

    private func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { handle(event) } ? nil : event
        }
    }

    private func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// True when the key answered a card.
    private func handle(_ event: NSEvent) -> Bool {
        let go: Bool
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        switch event.keyCode {
        case 36 where mods == .command, 76 where mods == .command: go = true // Command-Return, Command-keypad Enter
        case 53 where mods.isEmpty: go = false // Escape
        default: return false
        }
        guard !HelperEventGuard.isHelper(event) else { return false }
        guard let window = event.window, window.isKeyWindow, window.isMainWindow, window.attachedSheet == nil else { return false }
        if let text = window.firstResponder as? NSTextView {
            guard !text.hasMarkedText(), text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        }
        guard let bot = store.bots.first(where: { $0.id == botId }),
              let card = BotApprovalQueue.openCards(bot, page: store.currentPage).first,
              let reqId = card.kind.requestId, !MacBotApproval.shared.responding.contains(reqId),
              MacBotApproval.shared.keysMayAnswer(reqId) else { return false }
        MacBotApproval.shared.respond(store: store, bot: bot, card: card, go: go)
        return true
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

/// An app's icon (installed app), a gray app tile (unknown app), or a gray raised hand (no app).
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
                    .background(Color.gray,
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
            .textFont(11, weight: .medium)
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
