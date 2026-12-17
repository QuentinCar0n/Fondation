import AppKit
import FondationKit
import SwiftUI

/// Menu bar extra of the bots (SPEC 8.1 and 4.2): Fondation icon, one row per bot with its
/// status, who holds the screen, "Stop all" or "Resume", and "New bot…". Shown once a bot
/// exists (or while bots are stopped), like the sidebar's Bots section.
struct BotsMenuBarExtra: Scene {
    @Bindable var store: FondationStoreViewModel

    var body: some Scene {
        let shown = !store.bots.isEmpty || store.botsStopped
        MenuBarExtra(isInserted: .constant(shown)) {
            BotsMenuBarContent(store: store)
        } label: {
            // Stopped: a stop symbol in place of the mark, so the state shows without opening the menu.
            Image(nsImage: store.botsStopped ? BotsMenuBarContent.stoppedIcon : BotsMenuBarContent.icon)
                .accessibilityLabel(store.botsStopped ? "Fondation bots, all stopped" : "Fondation bots")
        }
        .menuBarExtraStyle(.menu)
    }
}

struct BotsMenuBarContent: View {
    @Bindable var store: FondationStoreViewModel
    @State private var hotkey = BotsStopHotkey.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if store.botsStopped {
            Text("All bots are stopped")
        }
        Text(Self.screenLine(holder: store.botScreenHolder, bots: store.bots))
        Divider()
        ForEach(store.bots) { bot in
            Button(Self.row(bot)) { BotsRouter.shared.request(.openBot(bot.id), openWindow: openWindow) }
        }
        Divider()
        if store.botsStopped {
            Button("Resume") { Task { await store.resumeAllBots() } }
        } else {
            // Same path as the stop shortcut: this Mac's daemon first, then the connected one.
            Button("Stop all") { Task { await BotsStopHotkey.shared.stopAll(connected: store) } }
        }
        if let registered = hotkey.registered {
            Text("Stop shortcut: \(registered.display)")
        }
        Divider()
        Button("New bot…") { BotsRouter.shared.request(.newBot, openWindow: openWindow) }
        Button("Open Fondation") { BotsRouter.shared.request(nil, openWindow: openWindow) }
    }

    /// "Inbox Helper is using the screen", or that no bot is.
    static func screenLine(holder: String?, bots: [Bot]) -> String {
        guard let holder else { return "No bot is using the screen" }
        let name = bots.first { $0.id == holder }?.name ?? "A bot"
        return "\(name) is using the screen"
    }

    /// "🧭 Inbox Helper: Working" (the status reason when blocked).
    static func row(_ bot: Bot) -> String {
        let avatar = bot.avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = !avatar.isEmpty && avatar.count <= 2 ? avatar + " " : ""
        var s = "\(prefix)\(bot.name): \(bot.status.label)"
        if bot.status == .blocked, let reason = bot.statusReason, !reason.isEmpty {
            s += " (\(BotPermission(reason: reason).map { "\($0.title) is off" } ?? reason))"
        }
        return s
    }

    /// The Fondation mark as a template image, sized for the menu bar.
    static let icon: NSImage = {
        let source = NSImage(named: "FondationMark")
            ?? NSImage(systemSymbolName: "cpu", accessibilityDescription: "Fondation bots")
            ?? NSImage()
        let image = (source.copy() as? NSImage) ?? source
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        return image
    }()

    static let stoppedIcon: NSImage = {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        let image = NSImage(systemSymbolName: "stop.circle", accessibilityDescription: "Fondation bots, all stopped")?
            .withSymbolConfiguration(config) ?? icon
        image.isTemplate = true
        return image
    }()
}
