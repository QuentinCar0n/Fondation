import AppKit
import FondationKit
import SwiftUI

/// Menu bar extra of the bots (SPEC 8.1 and 4.2, design review BOT-6): the Fondation mark, with an
/// amber dot when a bot needs you, a slow pulse while one works, and a stop symbol when all are
/// stopped. One submenu per bot (face, name, status word: Open, Today, Screen, Journal, Pause),
/// who holds the screen, "Stop All Bots" with the global shortcut, "New Bot…". Shown once a bot
/// exists (or while bots are stopped), like the sidebar's Bots section.
struct BotsMenuBarExtra: Scene {
    @Bindable var store: FondationStoreViewModel

    var body: some Scene {
        let shown = !store.bots.isEmpty || store.botsStopped
        MenuBarExtra(isInserted: .constant(shown)) {
            BotsMenuBarContent(store: store)
        } label: {
            BotsMenuBarIcon(store: store)
        }
        .menuBarExtraStyle(.menu)
    }
}

/// The status item's icon. The pulse alternates opacity 1 and 0.6 every 1.2 s, and stays still
/// with Reduce Motion.
struct BotsMenuBarIcon: View {
    @Bindable var store: FondationStoreViewModel
    @State private var dim = false

    private var words: [BotStatusWord] { store.bots.map { MacBotStatus.word($0, store: store) } }

    var body: some View {
        let waiting = words.contains(.needsYou)
        let working = !store.botsStopped && words.contains(.working)
        let image: NSImage = store.botsStopped ? BotsMenuBarContent.stoppedIcon
            : waiting ? BotsMenuBarContent.waitingIcon
            : (working && dim) ? BotsMenuBarContent.dimIcon : BotsMenuBarContent.icon
        Image(nsImage: image)
            .accessibilityLabel(store.botsStopped ? "Fondation bots, all stopped"
                                : waiting ? "Fondation bots, a bot needs you"
                                : working ? "Fondation bots, working" : "Fondation bots")
            .task(id: working && !waiting) {
                dim = false
                guard working, !waiting, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1.2))
                    if Task.isCancelled { break }
                    dim.toggle()
                }
            }
    }
}

struct BotsMenuBarContent: View {
    @Bindable var store: FondationStoreViewModel
    @State private var hotkey = BotsStopHotkey.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if store.botsStopped {
            Text("All bots are stopped")
            Divider()
        }
        ForEach(store.bots) { bot in
            Menu { BotSubmenuItems(store: store, bot: bot) } label: {
                BotMenuLabel(bot: bot, word: MacBotStatus.word(bot, store: store))
            }
        }
        Divider()
        Text(Self.screenLine(holder: store.botScreenHolder, bots: store.bots))
        Divider()
        if store.botsStopped {
            Button("Resume All Bots") { BotMenuActions.resumeAll(store: store) }
        } else {
            // The global stop shortcut shows as the item's shortcut.
            Button("Stop All Bots") { BotMenuActions.stopAll(store: store) }
                .keyboardShortcut(BotMenuActions.stopShortcut(hotkey.registered))
        }
        Divider()
        Button("New Bot…") { BotsRouter.shared.request(.newBot, openWindow: openWindow) }
        Button("Open Fondation") { BotsRouter.shared.request(nil, openWindow: openWindow) }
    }

    /// "Inbox Helper is using the screen", or that no bot is.
    static func screenLine(holder: String?, bots: [Bot]) -> String {
        guard let holder else { return "No bot is using the screen" }
        let name = bots.first { $0.id == holder }?.name ?? "A bot"
        return "\(name) is using the screen"
    }

    /// "Inbox Helper: Needs you", the same words as the sidebar. No emoji, no colored mark.
    static func row(_ bot: Bot, word: BotStatusWord) -> String {
        "\(bot.name): \(word.label)"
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

    /// The mark at 0.6 opacity: the low step of the working pulse.
    static let dimIcon: NSImage = {
        let image = NSImage(size: icon.size, flipped: false) { rect in
            icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.6)
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// The mark in the menu bar's text color with a 5 pt amber dot at the top right: a bot needs you.
    /// Drawn at display time, so the mark follows the menu bar's appearance.
    static let waitingIcon: NSImage = {
        let image = NSImage(size: icon.size, flipped: false) { rect in
            let mark = NSImage(size: rect.size, flipped: false) { r in
                icon.draw(in: r)
                NSColor.labelColor.set()
                r.fill(using: .sourceAtop)
                return true
            }
            mark.draw(in: rect)
            let d: CGFloat = 5
            let dot = NSRect(x: rect.maxX - d, y: rect.maxY - d, width: d, height: d)
            // A 1 pt gap around the dot, cut out of the mark.
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor(FTone.needsYou.color).set()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Fondation bots, a bot needs you"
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
