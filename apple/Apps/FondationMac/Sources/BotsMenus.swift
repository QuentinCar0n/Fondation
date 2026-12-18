import AppKit
import FondationKit
import SwiftUI

// [menus] Design review NAV-3, BOT-5, BOT-6: the "Bots" menu of the menu bar and the pieces the
// bot menus share (menu bar extra, sidebar context menu, palette). Every entry calls a path that
// already exists: BotsRouter, the store's pause / resume / stop calls, BotSettingsWriter.

/// The bot whose page is open in a main window, for the Bots menu (Today, Screen, Journal, Pause).
@MainActor @Observable
final class MacBotFocus {
    static let shared = MacBotFocus()
    var botId: String?
    private init() {}
}

extension Notification.Name {
    /// object: bot id. A bot was deleted from a menu; its page closes if it is open.
    static let fondationBotDeleted = Notification.Name("fondation.bots.deleted")
}

/// Shared actions of the bot menus.
@MainActor
enum BotMenuActions {
    struct TabItem: Identifiable {
        let tab: BotTab
        let title: String
        let key: KeyEquivalent
        var id: String { title }
    }

    /// The tabs a menu can open, with their shortcut key (Option-Command 1, 2, 3).
    static let tabs: [TabItem] = [
        TabItem(tab: .today, title: "Today", key: "1"), TabItem(tab: .screen, title: "Screen", key: "2"),
        TabItem(tab: .journal, title: "Journal", key: "3"),
    ]

    static func open(_ id: String, tab: BotTab? = nil, openWindow: OpenWindowAction) {
        BotsRouter.shared.request(tab.map { .openBotTab(id, $0) } ?? .openBot(id), openWindow: openWindow)
    }

    /// Paused, stopped or blocked: the menu offers Resume.
    static func isPaused(_ bot: Bot) -> Bool {
        switch bot.status {
        case .paused, .stopped, .blocked: true
        default: false
        }
    }

    static func pauseOrResume(_ bot: Bot, store: FondationStoreViewModel) {
        Task {
            if isPaused(bot) {
                if let msg = await store.resumeBot(bot.id) { BotSettingsTab.toastError("Could not resume the bot", msg) }
            } else {
                if let msg = await store.pauseBot(bot.id) { BotSettingsTab.toastError("Could not pause the bot", msg) }
            }
        }
    }

    /// Same path as the global stop shortcut: this Mac's daemon first, then the connected one.
    static func stopAll(store: FondationStoreViewModel) {
        Task { await BotsStopHotkey.shared.stopAll(connected: store) }
    }

    static func resumeAll(store: FondationStoreViewModel) {
        Task { await store.resumeAllBots() }
    }

    /// Same save path as the Name field of the bot's settings.
    static func rename(_ bot: Bot, to raw: String, store: FondationStoreViewModel) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != bot.name else { return }
        Task { _ = await BotSettingsWriter.shared(for: bot.id).apply(.name(name), to: bot.id, store: store) }
    }

    /// Same path as "Delete bot" in the bot's settings.
    static func delete(_ bot: Bot, store: FondationStoreViewModel) {
        Task {
            if let msg = await store.deleteBot(bot.id) {
                BotSettingsTab.toastError("Could not delete the bot", msg)
            } else {
                BotSettingsWriter.forget(bot.id)
                NotificationCenter.default.post(name: .fondationBotDeleted, object: bot.id)
            }
        }
    }

    /// The registered global stop shortcut as a menu shortcut ("⌃⌥⌘."), nil for keys a menu cannot show.
    static func stopShortcut(_ hotkey: StopHotkey?) -> KeyboardShortcut? {
        guard let display = hotkey?.display, let (key, flags) = ShellMenu.parse(display), key.count == 1,
              let ch = key.first else { return nil }
        var mods: EventModifiers = []
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.command) { mods.insert(.command) }
        return KeyboardShortcut(KeyEquivalent(ch), modifiers: mods)
    }

    /// The bot's face at 16 pt for a menu row.
    static func avatarImage(_ bot: Bot) -> NSImage? {
        let renderer = ImageRenderer(content: BotAvatar(bot: bot, size: 16))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        return renderer.nsImage
    }
}

/// A bot's face and name, with its status word as the menu row's subtitle.
struct BotMenuLabel: View {
    let bot: Bot
    let word: BotStatusWord

    var body: some View {
        if let image = BotMenuActions.avatarImage(bot) {
            Label { Text("\(bot.name)  ·  \(word.label)") } icon: { Image(nsImage: image) }
        } else {
            Text("\(bot.name)  ·  \(word.label)")
        }
    }
}

/// One bot's submenu: Open, its tabs, Pause or Resume, Settings.
struct BotSubmenuItems: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open") { BotMenuActions.open(bot.id, openWindow: openWindow) }
        Divider()
        ForEach(BotMenuActions.tabs) { t in
            Button(t.title) { BotMenuActions.open(bot.id, tab: t.tab, openWindow: openWindow) }
        }
        Divider()
        Button(BotMenuActions.isPaused(bot) ? "Resume" : "Pause") { BotMenuActions.pauseOrResume(bot, store: store) }
            .disabled(BotMenuActions.isPaused(bot) && store.botsStopped)
        Button("Settings…") { BotMenuActions.open(bot.id, tab: .settings, openWindow: openWindow) }
    }
}

/// "Bots" menu of the menu bar, shown once a bot exists (or while bots are stopped), like the
/// sidebar's Bots section.
struct BotsCommands: Commands {
    var store: FondationStoreViewModel

    var body: some Commands {
        CommandMenu("Bots") { BotsMenuContent(store: store) }
    }
}

struct BotsMenuContent: View {
    @Bindable var store: FondationStoreViewModel
    @State private var focus = MacBotFocus.shared
    @State private var hotkey = BotsStopHotkey.shared
    @Environment(\.openWindow) private var openWindow

    private var current: Bot? { focus.botId.flatMap { id in store.bots.first { $0.id == id } } }

    var body: some View {
        ForEach(store.bots) { bot in
            Menu { BotSubmenuItems(store: store, bot: bot) } label: {
                BotMenuLabel(bot: bot, word: MacBotStatus.word(bot, store: store))
            }
        }
        if !store.bots.isEmpty { Divider() }
        // The open bot's tabs, Pause and Settings.
        ForEach(BotMenuActions.tabs) { t in
            Button(t.title) { if let id = current?.id { BotMenuActions.open(id, tab: t.tab, openWindow: openWindow) } }
                .keyboardShortcut(t.key, modifiers: [.option, .command])
                .disabled(current == nil)
        }
        Button(current.map { BotMenuActions.isPaused($0) ? "Resume" : "Pause" } ?? "Pause") {
            if let bot = current { BotMenuActions.pauseOrResume(bot, store: store) }
        }
        .disabled(current == nil || (current.map(BotMenuActions.isPaused) == true && store.botsStopped))
        Button("Bot Settings…") { if let id = current?.id { BotMenuActions.open(id, tab: .settings, openWindow: openWindow) } }
            .keyboardShortcut(",", modifiers: [.shift, .command])
            .disabled(current == nil)
        Divider()
        if store.botsStopped {
            Button("Resume All Bots") { BotMenuActions.resumeAll(store: store) }
        } else {
            Button("Stop All Bots") { BotMenuActions.stopAll(store: store) }
                .keyboardShortcut(BotMenuActions.stopShortcut(hotkey.registered))
        }
        Divider()
        Button("New Bot…") { BotsRouter.shared.request(.newBot, openWindow: openWindow) }
    }
}

/// "Bots" section of the command palette (design review NAV-4): open each bot, stop or resume all.
@MainActor
enum PaletteBots {
    static func entries(store: FondationStoreViewModel, open: @escaping (String) -> Void) -> [PaletteEntry] {
        guard !store.bots.isEmpty || store.botsStopped else { return [] }
        var out = store.bots.map { bot in
            PaletteEntry(id: "bot:" + bot.id, title: "Open", bold: bot.name, icon: .bot, symbol: "cpu",
                         badge: MacBotStatus.word(bot, store: store).label, terms: ["bot", bot.name],
                         kind: .action { open(bot.id) })
        }
        if store.botsStopped {
            out.append(PaletteEntry(id: "bots:resume", title: "Resume all bots", icon: .bot, symbol: "play.circle", terms: ["bot", "start"],
                                    kind: .action { BotMenuActions.resumeAll(store: store) }))
        } else {
            out.append(PaletteEntry(id: "bots:stop", title: "Stop all bots", icon: .bot, symbol: "stop.circle", terms: ["bot", "halt", "panic"],
                                    kind: .action { BotMenuActions.stopAll(store: store) }))
        }
        return out
    }

    /// The first bot that needs you, for the Suggested section.
    static func suggestion(store: FondationStoreViewModel, open: @escaping (String) -> Void) -> PaletteEntry? {
        guard let bot = store.bots.first(where: { MacBotStatus.word($0, store: store) == .needsYou }) else { return nil }
        return PaletteEntry(id: "bot:" + bot.id, title: "Open", bold: bot.name, icon: .bot, symbol: "cpu",
                            badge: BotStatusWord.needsYou.label, terms: ["bot", bot.name], kind: .action { open(bot.id) })
    }
}
