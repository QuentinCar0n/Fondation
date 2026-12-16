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
            Image(nsImage: BotsMenuBarContent.icon)
                .accessibilityLabel(store.botsStopped ? "Fondation bots, all stopped" : "Fondation bots")
        }
        .menuBarExtraStyle(.menu)
    }
}

struct BotsMenuBarContent: View {
    @Bindable var store: FondationStoreViewModel
    @State private var hotkey = BotsStopHotkey.shared

    var body: some View {
        if store.botsStopped {
            Text("All bots are stopped")
        }
        Text(Self.screenLine(holder: store.botScreenHolder, bots: store.bots))
        Divider()
        ForEach(store.bots) { bot in
            Button(Self.row(bot)) { postToMainWindow(.fondationOpenBot, object: bot.id) }
        }
        Divider()
        if store.botsStopped {
            Button("Resume") { Task { await store.resumeAllBots() } }
        } else {
            Button("Stop all") { Task { await store.stopAllBots() } }
        }
        if let registered = hotkey.registered {
            Text("Stop shortcut: \(registered.display)")
        }
        Divider()
        Button("New bot…") { postToMainWindow(.fondationNewBot) }
        Button("Open Fondation") { postToMainWindow() }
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
            s += " (\(BotPermissionLink.message(forReason: reason) ?? reason))"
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
}
