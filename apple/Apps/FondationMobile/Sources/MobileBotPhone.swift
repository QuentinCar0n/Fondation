import FondationKit
import SwiftUI
import UIKit

// [bots] A bot's page on iPhone (compact width), design v4: the chat with the bot under a slim
// header (back, the mascot on its tint, the name, one live status word or the current action, a
// gear), then a compact segmented control Chat · Today · Screen · Journal (design review BOT-1, the
// same surfaces and order as the Mac inspector and the iPad page). The gear or a tap on the face
// opens the bot's settings sheet (MobileBotSheet.swift). An open approval card sits in the thread
// itself, with Go and Not now (MobileBotApprovalItem in FondationKit); the composer stays visible.

struct MobileBotPhonePage: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    /// Tab opened first (`FONDATION_BOT_TAB`, a link): Today, Screen or Journal as the segment,
    /// Settings as the sheet. Nil: the chat.
    let start: MobileBotTab?
    @State private var segment: MobileBotTab = .conversation
    @State private var proactive = BotProactiveStore.shared
    @State private var notices = MobileBotNotices.shared
    @State private var selection = MobileBotsSelection.shared
    @State private var showSettings = false
    @State private var listChecked = false
    @State private var startedOnce = false
    /// Read-aloud controller of the thread view, only when the app has none yet (as MobileBotPage).
    @State private var spareVoice: VoiceController?
    @Environment(\.dismiss) private var dismiss

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        Group {
            if let bot {
                VStack(spacing: 0) {
                    header(bot)
                    segmentContent(bot)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .id(bot.id)
            } else {
                missing
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(MStyle.screen.ignoresSafeArea())
        .toolbar(bot == nil ? .visible : .hidden, for: .navigationBar)
        .mobileKeepsSwipeBack() // the bar is hidden: keep the edge swipe back to the list
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
        .sheet(isPresented: $showSettings) {
            MobileBotSheet(store: store, botId: botId, close: { showSettings = false }, onDeleted: { dismiss() })
        }
        .task(id: botId) {
            listChecked = false
            if bot == nil { await store.refreshBots() }
            listChecked = true
            if !startedOnce, let start, bot != nil {
                startedOnce = true
                if start == .settings { showSettings = true } else { segment = start }
            }
            await proactive.refresh(botId, store: store)
            proactive.startPolling(store: store)
        }
        // The tab bar and the app's dock would cover the composer, as on a thread.
        .toolbar(.hidden, for: .tabBar)
        .modifier(MobileHidesDock())
        .onAppear { selection.activeBotId = botId }
        .onDisappear { if selection.activeBotId == botId { selection.activeBotId = nil } }
    }

    // MARK: Header

    private func header(_ bot: Bot) -> some View {
        let waiting = !BotApprovalQueue.openCards(bot, page: store.currentPage).isEmpty || MobileBotsData.waiting(bot, store: store) > 0
        let word = BotStatusWord.of(bot, waiting: waiting, allStopped: store.botsStopped)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").glyphFont(16, weight: .semibold)
                        .foregroundStyle(MStyle.fg).frame(width: 40, height: 40)
                        .modifier(FilesGlassCircle(enabled: true))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
                Button { showSettings = true } label: {
                    HStack(spacing: 10) {
                        BotAvatar(bot: bot, size: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(bot.name).textFont(15, weight: .semibold).foregroundStyle(MStyle.fg).lineLimit(1)
                            MobileBotStatusText(word: word, action: BotCurrentAction.text(page: store.currentPage, bot: bot), size: 12)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens the bot's settings")
                Spacer(minLength: 8)
                MobileBotPauseButton(store: store, botId: bot.id) // BOT-2: Pause and Resume in the header
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape").glyphFont(15, weight: .medium)
                        .foregroundStyle(MStyle.fg).frame(width: 34, height: 34)
                        .modifier(FilesGlassCircle(enabled: true))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
            }
            if let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
                MobileBotIssuePill(issue: issue) { showSettings = true }
            }
            segmentPicker(bot)
        }
        .padding(.horizontal, 14)
        .padding(.top, 2)
        .padding(.bottom, 10)
        .background(MStyle.screen)
        .overlay(alignment: .bottom) { Rectangle().fill(MStyle.borderSubtle).frame(height: 0.5) }
    }

    // MARK: Segments

    /// Chat · Today · Screen · Journal; Today carries the "Needs you" count.
    private func segmentPicker(_ bot: Bot) -> some View {
        let n = MobileBotsData.waiting(bot, store: store)
        // Solid tabs, the same control as the iPad page and the Mac header (Wave 2), not the
        // glassy system chips.
        return BotSegmentedTabs(MobileBotTab.segments.map { t in
            BotSegment(id: t, title: t.segmentTitle, badge: t == .today ? n : 0)
        }, selection: segment) { t in
            withAnimation(MobileMotion.fade) { segment = t }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Section")
        .haptic(.switchChoice, trigger: segment)
        .accessibilityIdentifier("fd.bot.segments")
    }

    @ViewBuilder
    private func segmentContent(_ bot: Bot) -> some View {
        switch segment {
        case .today:
            MobileBotTodayTab(store: store, bot: bot, openChat: { segment = .conversation }, openSettings: { showSettings = true })
                .transition(.opacity)
        case .screen:
            MobileBotScreenTab(store: store, bot: bot).transition(.opacity)
        case .journal:
            MobileBotJournalTab(store: store, bot: bot).transition(.opacity)
        case .conversation, .settings:
            conversation(bot)
                .environment(\.timelineBotThread, bot.id)
        }
    }

    // MARK: Chat

    @ViewBuilder
    private func conversation(_ bot: Bot) -> some View {
        if bot.homeThreadId.isEmpty {
            Text("This bot has no conversation yet.").textFont(14).foregroundStyle(MStyle.muted)
                .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let voice = VoiceController.active ?? spareVoice {
            MobileShellView(store: store, voice: voice, embeddedThreadId: bot.homeThreadId, embedded: true)
                .environment(\.mobileBotChrome, MobileBotChrome(name: bot.name, avatar: bot.avatar, id: bot.id))
                .id(bot.homeThreadId)
                .mobileConnectionStatus(store, threadId: bot.homeThreadId)
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                .onAppear { spareVoice = VoiceController() }
        }
    }

    @ViewBuilder
    private var missing: some View {
        VStack(spacing: 8) {
            if listChecked {
                Text("This bot no longer exists").textFont(18, weight: .bold).foregroundStyle(MStyle.fg)
                Text("It was deleted, or this device is connected to another environment.")
                    .textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
            } else {
                ProgressView()
                Text("Loading bot…").textFont(14).foregroundStyle(MStyle.muted)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Status word

/// The bot's one status word ("Needs you", "Working", "Sleeping", "Paused"), or what it does right
/// now while it works. Gray; amber with a small dot only for "Needs you"; "Working" shimmers.
struct MobileBotStatusText: View {
    let word: BotStatusWord
    var action: String? = nil
    var size: CGFloat = 12

    var body: some View {
        let text = word == .working ? (action ?? word.label) : word.label
        HStack(spacing: 5) {
            if word.isNeedsYou { Circle().fill(BotStyle.amber).frame(width: 6, height: 6) }
            Text(text)
                .textFont(size, weight: word.isNeedsYou ? .semibold : .regular)
                .foregroundStyle(word.isNeedsYou ? BotStyle.amber : MStyle.muted)
                .lineLimit(1)
                .botShimmer(word == .working)
                .contentTransition(.opacity)
        }
        .animation(MobileMotion.snappy, value: text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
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
        "com.apple.textedit": ("TextEdit", "doc.text", FStyle.hex(0x8E8E93)),
        "com.apple.notes": ("Notes", "note.text", FStyle.hex(0xF5B800)),
        "com.apple.safari": ("Safari", "safari", FStyle.hex(0x0A84FF)),
        "com.apple.mail": ("Mail", "envelope.fill", FStyle.hex(0x0A84FF)),
        "com.apple.ical": ("Calendar", "calendar", FStyle.hex(0xFF453A)),
        "com.apple.reminders": ("Reminders", "checklist", FStyle.hex(0xFF9F0A)),
        "com.apple.mobilesms": ("Messages", "message.fill", FStyle.hex(0x30D158)),
        "com.apple.finder": ("Finder", "folder.fill", FStyle.hex(0x0A84FF)),
        "com.apple.terminal": ("Terminal", "terminal.fill", FStyle.hex(0x3A3A3C)),
        "com.apple.dt.xcode": ("Xcode", "hammer.fill", FStyle.hex(0x0A84FF)),
        "com.apple.preview": ("Preview", "eye.fill", FStyle.hex(0x64D2FF)),
        "com.apple.music": ("Music", "music.note", FStyle.hex(0xFF375F)),
        "com.apple.photos": ("Photos", "photo.on.rectangle", FStyle.hex(0xFF9F0A)),
        "com.apple.addressbook": ("Contacts", "person.crop.circle.fill", FStyle.hex(0x8E8E93)),
        "com.apple.iwork.numbers": ("Numbers", "tablecells.fill", FStyle.hex(0x30D158)),
        "com.apple.iwork.pages": ("Pages", "doc.richtext.fill", FStyle.hex(0xFF9F0A)),
        "com.apple.iwork.keynote": ("Keynote", "play.rectangle.fill", FStyle.hex(0x0A84FF)),
        "com.apple.systempreferences": ("System Settings", "gearshape.fill", FStyle.hex(0x8E8E93)),
        "com.apple.facetime": ("FaceTime", "video.fill", FStyle.hex(0x30D158)),
        "com.apple.maps": ("Maps", "map.fill", FStyle.hex(0x30D158)),
        "com.apple.shortcuts": ("Shortcuts", "square.stack.3d.up.fill", FStyle.hex(0x5E5CE6)),
    ]

    static func from(bundleId raw: String) -> MobileBotApp {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let k = known[id.lowercased()] { return MobileBotApp(bundleId: id, name: k.0, symbol: k.1, tint: k.2) }
        return MobileBotApp(bundleId: id, name: displayName(id), symbol: "app.fill", tint: FStyle.hex(0x636366))
    }

    /// "com.apple.TextEdit" gives "TextEdit", "com.example.my-app" gives "My app".
    static func displayName(_ bundleId: String) -> String {
        BotAppName.displayName(bundleId)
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

/// Rounded-square icon tile of an app; a raised hand when the action names no app. Monochrome
/// (design v4): the bot screens keep color for "Needs you" only.
struct MobileBotAppTile: View {
    let app: MobileBotApp?
    var size: CGFloat = 40

    var body: some View {
        Image(systemName: app?.symbol ?? "hand.raised.fill")
            .glyphFont(size * 0.45, weight: .semibold)
            .foregroundStyle(MStyle.fg)
            .frame(width: size, height: size)
            .background(MStyle.fg.opacity(0.1),
                        in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}
