import FondationKit
import SwiftUI
import UIKit

// [bots] A bot's page on iPhone (compact width), in the style of Messages: the chat with the bot
// under a centered header (round face, name, one gray status line). A tap on the header pushes the
// bot's profile (MobileBotProfile.swift). An open approval card rises from the bottom in place of
// the composer (MobileBotApprovalPanel); once answered, the thread keeps one gray line for it.
// iPad keeps MobileBotPage's segmented layout.

struct MobileBotPhonePage: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    /// Page pushed over the chat at launch: `.settings` is the profile, `.today`, `.screen` and
    /// `.journal` the profile with that page pushed. Nil: the chat alone.
    let start: MobileBotTab?
    @State private var proactive = BotProactiveStore.shared
    @State private var notices = MobileBotNotices.shared
    @State private var selection = MobileBotsSelection.shared
    @State private var showProfile = false
    @State private var profileStart: MobileBotTab?
    @State private var listChecked = false
    @State private var startedOnce = false
    /// Read-aloud controller of the thread view, only when the app has none yet (as MobileBotPage).
    @State private var spareVoice: VoiceController?
    @Environment(\.dismiss) private var dismiss

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        Group {
            if let bot {
                let cards = Self.openCards(bot, page: store.currentPage)
                VStack(spacing: 0) {
                    header(bot, waiting: !cards.isEmpty)
                    conversation(bot)
                        .environment(\.timelineBotApprovalPanel, Set(cards.compactMap(\.kind.requestId)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .overlay(alignment: .bottom) {
                    if !cards.isEmpty {
                        MobileBotApprovalPanel(store: store, bot: bot, cards: cards)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.38, dampingFraction: 0.86), value: cards.map(\.id))
                .id(bot.id)
            } else {
                missing
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(T3M.screen.ignoresSafeArea())
        .toolbar(bot == nil ? .visible : .hidden, for: .navigationBar)
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
        .navigationDestination(isPresented: $showProfile) {
            MobileBotProfile(store: store, botId: botId, start: profileStart) { showProfile = false }
        }
        .task(id: botId) {
            listChecked = false
            if bot == nil { await store.refreshBots() }
            listChecked = true
            if !startedOnce, let start, bot != nil {
                startedOnce = true
                profileStart = start == .settings ? nil : start
                showProfile = true
            }
            await proactive.refresh(botId, store: store)
            proactive.startPolling(store: store)
        }
        .onChange(of: showProfile) { _, shown in if !shown { profileStart = nil } }
        // The tab bar and the app's dock would cover the composer and the approval panel, as on a thread.
        .toolbar(.hidden, for: .tabBar)
        .modifier(MobileHidesDock())
        .onAppear { selection.activeBotId = botId }
        .onDisappear { if selection.activeBotId == botId { selection.activeBotId = nil } }
    }

    /// Open cards of the bot's home thread, oldest first: no decision yet, and the thread still
    /// waits on them (its run awaits input, or the bot says it waits for an OK).
    static func openCards(_ bot: Bot, page: TimelinePage?) -> [TurnItem] {
        guard let page, page.thread.id == bot.homeThreadId else { return [] }
        guard page.thread.runState.isAwaitingInput || bot.status == .waitingApproval else { return [] }
        return page.items.filter { $0.kind.type == "approval_request" && $0.kind.requestId != nil && $0.kind.decision == nil }
    }

    // MARK: Header

    private func header(_ bot: Bot, waiting: Bool) -> some View {
        VStack(spacing: 8) {
            ZStack(alignment: .top) {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(T3M.fg).frame(width: 40, height: 40)
                            .modifier(FilesGlassCircle(enabled: true))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                    Spacer()
                }
                .padding(.top, 2)
                Button { showProfile = true } label: {
                    VStack(spacing: 3) {
                        MobileBotRoundAvatar(bot: bot, size: 44)
                        HStack(spacing: 2) {
                            Text(bot.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.fg).lineLimit(1)
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(T3M.muted)
                        }
                        MobileBotStatusLine(bot: bot, feed: proactive.feed(bot.id), waiting: waiting, allStopped: store.botsStopped)
                    }
                    .frame(maxWidth: 220)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows the bot's profile and settings")
            }
            if let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
                MobileBotIssuePill(issue: issue) { showProfile = true }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 8)
        .background(T3M.screen)
        .overlay(alignment: .bottom) { Rectangle().fill(T3M.borderSubtle).frame(height: 0.5) }
    }

    // MARK: Chat

    @ViewBuilder
    private func conversation(_ bot: Bot) -> some View {
        if bot.homeThreadId.isEmpty {
            Text("This bot has no conversation yet.").font(.system(size: 14)).foregroundStyle(T3M.muted)
                .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let voice = VoiceController.active ?? spareVoice {
            MobileShellView(store: store, voice: voice, embeddedThreadId: bot.homeThreadId, embedded: true)
                .environment(\.mobileBotChrome, MobileBotChrome(name: bot.name, avatar: bot.avatar))
                .id(bot.homeThreadId)
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                .onAppear { spareVoice = VoiceController() }
        }
    }

    @ViewBuilder
    private var missing: some View {
        VStack(spacing: 8) {
            if listChecked {
                Text("This bot no longer exists").font(.system(size: 18, weight: .bold)).foregroundStyle(T3M.fg)
                Text("It was deleted, or this device is connected to another environment.")
                    .font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
            } else {
                ProgressView()
                Text("Loading bot…").font(.system(size: 14)).foregroundStyle(T3M.muted)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Status line

/// The gray line under the bot's name: "Asleep until 08:00", "Next check in 12 min", "Working",
/// or "Waiting for you" with a small amber dot (the only colored case).
struct MobileBotStatusLine: View {
    let bot: Bot
    let feed: BotTodayFeed?
    let waiting: Bool
    let allStopped: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let line = Self.text(bot: bot, feed: feed, waiting: waiting, allStopped: allStopped, now: ctx.date)
            HStack(spacing: 4) {
                if line.waiting { Circle().fill(FondationPalette.amber).frame(width: 6, height: 6) }
                Text(line.text).font(.system(size: 11.5)).foregroundStyle(T3M.muted).lineLimit(1)
                    .contentTransition(.numericText())
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(line.text)
        }
    }

    static func text(bot: Bot, feed: BotTodayFeed?, waiting: Bool, allStopped: Bool, now: Date) -> (text: String, waiting: Bool) {
        if allStopped || bot.status == .stopped { return ("Stopped", false) }
        switch bot.status {
        case .waitingApproval: return ("Waiting for you", true)
        case .paused: return ("Paused", false)
        case .blocked: return ("Needs attention", false)
        default: break
        }
        if waiting { return ("Waiting for you", true) }
        if bot.status == .working { return ("Working", false) }
        guard let feed, feed.proactive.enabled, let at = feed.proactive.nextCheckAt else { return ("Idle", false) }
        if feed.proactive.quietNow { return ("Asleep until \(BotProactiveText.clock(at))", false) }
        let mins = Int(((Double(at) / 1000 - now.timeIntervalSince1970) / 60).rounded(.up))
        if mins <= 0 { return ("Checking now", false) }
        if mins < 60 { return ("Next check in \(mins) min", false) }
        return ("Next check at \(BotProactiveText.clock(at))", false)
    }
}

/// The bot's face in a round tile: its emoji on a soft disc, or its initial.
struct MobileBotRoundAvatar: View {
    let bot: Bot
    var size: CGFloat = 44

    var body: some View {
        let emoji = bot.avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if !emoji.isEmpty && emoji.count <= 2 {
                Text(emoji).font(.system(size: size * 0.55))
                    .frame(width: size, height: size)
                    .background(Circle().fill(T3M.fg.opacity(0.1)))
            } else {
                MobileBotAvatar(avatar: bot.avatar, name: bot.name, size: size)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Approval panel

/// Bottom panel of an open card, over the composer: what the bot wants to do, Allow (primary) and
/// Decline stacked under the thumb, "Allow for this session" as a small link. The same answers as
/// the thread's card (`respondApproval` with "once", "deny" or "session").
struct MobileBotApprovalPanel: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    /// Open cards, oldest first; the panel answers the first one.
    let cards: [TurnItem]
    @State private var responding: Set<String> = []

    private var card: TurnItem? { cards.first }
    private var canOperate: Bool { MobileThreadB2Scopes.shared.canOperateThread }

    var body: some View {
        if let card, let reqId = card.kind.requestId {
            let raw = card.kind.command ?? card.kind.title ?? card.kind.name ?? "Approve an action"
            let busy = responding.contains(reqId) || !canOperate
            VStack(spacing: 0) {
                Capsule().fill(T3M.fg.opacity(0.22)).frame(width: 36, height: 5)
                    .padding(.top, 8).padding(.bottom, 14)
                    .accessibilityHidden(true)
                if let path = card.kind.previewPath {
                    BotApprovalPreview(path: path, target: card.kind.previewTarget, maxHeight: 110)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 14)
                }
                HStack(alignment: .center, spacing: 12) {
                    MobileBotAppTile(app: MobileBotApp.inAction(raw), size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(bot.name) wants to").font(.system(size: 13)).foregroundStyle(T3M.muted)
                        Text(BotApprovalText.humanize(raw))
                            .font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    if cards.count > 1 {
                        Text("1 of \(cards.count)").font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(T3M.muted)
                    }
                }
                .accessibilityElement(children: .combine)
                .padding(.bottom, 16)
                VStack(spacing: 8) {
                    bigButton("Allow", fill: T3M.primary, label: T3M.onPrimary, disabled: busy) { respond(reqId, "once") }
                    bigButton("Decline", fill: T3M.fg.opacity(0.12), label: T3M.fg, disabled: busy) { respond(reqId, "deny") }
                }
                Button { respond(reqId, "session") } label: {
                    Text("Allow for this session").font(.system(size: 14)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                if !canOperate {
                    Text("This connection cannot respond to approvals.")
                        .font(.system(size: 12)).foregroundStyle(T3M.muted).padding(.bottom, 4)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity)
            .background {
                UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous)
                    .fill(T3M.groupedCard)
                    .shadow(color: .black.opacity(0.35), radius: 24, y: -6)
                    .ignoresSafeArea(edges: .bottom)
            }
            .environment(\.timelineStore, store)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Approval needed")
            .onChange(of: cards.compactMap(\.kind.requestId)) { _, ids in responding.formIntersection(ids) }
        }
    }

    private func bigButton(_ title: String, fill: Color, label: Color, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(label)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(MT3LikePressStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .accessibilityLabel(title)
    }

    private func respond(_ reqId: String, _ mode: String) {
        guard !responding.contains(reqId) else { return }
        responding.insert(reqId)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task { await store.respondApproval(threadId: bot.homeThreadId, requestId: reqId, mode: mode) }
    }
}

/// Dims a pressed button, like the thread's cards.
private struct MT3LikePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Apps

/// A Mac app named by its bundle ID, as shown on iPhone: a readable name and an icon tile. iOS
/// cannot read the Mac's app icons, so known apps get an SF Symbol tile and others a generic one.
struct MobileBotApp: Equatable {
    let bundleId: String?
    let name: String
    let symbol: String
    let tint: Color

    /// Apple apps by exact bundle ID: (name, symbol, tint).
    private static let known: [String: (String, String, Color)] = [
        "com.apple.textedit": ("TextEdit", "doc.text", T3.hex(0x8E8E93)),
        "com.apple.notes": ("Notes", "note.text", T3.hex(0xF5B800)),
        "com.apple.safari": ("Safari", "safari", T3.hex(0x0A84FF)),
        "com.apple.mail": ("Mail", "envelope.fill", T3.hex(0x0A84FF)),
        "com.apple.ical": ("Calendar", "calendar", T3.hex(0xFF453A)),
        "com.apple.reminders": ("Reminders", "checklist", T3.hex(0xFF9F0A)),
        "com.apple.mobilesms": ("Messages", "message.fill", T3.hex(0x30D158)),
        "com.apple.finder": ("Finder", "folder.fill", T3.hex(0x0A84FF)),
        "com.apple.terminal": ("Terminal", "terminal.fill", T3.hex(0x3A3A3C)),
        "com.apple.dt.xcode": ("Xcode", "hammer.fill", T3.hex(0x0A84FF)),
        "com.apple.preview": ("Preview", "eye.fill", T3.hex(0x64D2FF)),
        "com.apple.music": ("Music", "music.note", T3.hex(0xFF375F)),
        "com.apple.photos": ("Photos", "photo.on.rectangle", T3.hex(0xFF9F0A)),
        "com.apple.addressbook": ("Contacts", "person.crop.circle.fill", T3.hex(0x8E8E93)),
        "com.apple.iwork.numbers": ("Numbers", "tablecells.fill", T3.hex(0x30D158)),
        "com.apple.iwork.pages": ("Pages", "doc.richtext.fill", T3.hex(0xFF9F0A)),
        "com.apple.iwork.keynote": ("Keynote", "play.rectangle.fill", T3.hex(0x0A84FF)),
        "com.apple.systempreferences": ("System Settings", "gearshape.fill", T3.hex(0x8E8E93)),
        "com.apple.facetime": ("FaceTime", "video.fill", T3.hex(0x30D158)),
        "com.apple.maps": ("Maps", "map.fill", T3.hex(0x30D158)),
        "com.apple.shortcuts": ("Shortcuts", "square.stack.3d.up.fill", T3.hex(0x5E5CE6)),
    ]

    static func from(bundleId raw: String) -> MobileBotApp {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let k = known[id.lowercased()] { return MobileBotApp(bundleId: id, name: k.0, symbol: k.1, tint: k.2) }
        return MobileBotApp(bundleId: id, name: displayName(id), symbol: "app.fill", tint: T3.hex(0x636366))
    }

    /// "com.apple.TextEdit" gives "TextEdit", "com.example.my-app" gives "My app".
    static func displayName(_ bundleId: String) -> String {
        if let k = known[bundleId.lowercased()] { return k.0 }
        guard let last = bundleId.split(separator: ".").last, !last.isEmpty else { return bundleId }
        var name = last.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        if let first = name.first, first.isLowercase { name = first.uppercased() + name.dropFirst() }
        return name
    }

    /// The app an approval's action names: a bundle ID in its text, or a known Apple app's name.
    static func inAction(_ text: String) -> MobileBotApp? {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\"" || $0 == "'" || $0 == "(" || $0 == ")" || $0 == "," })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".:;")) }
        for w in words {
            let parts = w.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) {
                return from(bundleId: w)
            }
        }
        for (id, k) in known where words.contains(k.0) { return MobileBotApp(bundleId: id, name: k.0, symbol: k.1, tint: k.2) }
        return nil
    }
}

/// Rounded-square icon tile of an app; a raised hand when the action names no app.
struct MobileBotAppTile: View {
    let app: MobileBotApp?
    var size: CGFloat = 40

    var body: some View {
        Image(systemName: app?.symbol ?? "hand.raised.fill")
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(app?.tint ?? FondationPalette.amber,
                        in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}
