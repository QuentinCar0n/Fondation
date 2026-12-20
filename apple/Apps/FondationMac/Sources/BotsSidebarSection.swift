import FondationKit
import SwiftUI

/// "Bots" section of the sidebar, above the projects (docs/bots/SPEC.md 8.1, design v4): one row
/// per bot with its face, its name and one status word ("Needs you", "Working", "Sleeping",
/// "Paused"), then "New bot". Amber only for "Needs you". A right click opens the bot's menu in
/// macOS order (design review BOT-5): Open, its tabs, Pause or Resume, Settings, Rename, Delete.
/// The header's "…" (on hover) holds Stop all bots, New bot and Team room. Hidden while the daemon
/// has no bot (the first one comes from File > New Bot…, Settings > Bots or the menu bar).
struct BotsSidebarSection: View {
    @Bindable var store: FondationStoreViewModel
    /// Bot whose page is open: its row is highlighted.
    let activeBotId: String?
    let onOpen: (Bot) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @State private var proactive = BotProactiveStore.shared
    @State private var busy = false
    @State private var headerHover = false
    @State private var showRoom = false
    @State private var renaming: Bot?
    @State private var renameText = ""
    @State private var deleting: Bot?

    var body: some View {
        if !store.bots.isEmpty {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("Bots").font(.system(size: 12, weight: .medium))
                    Spacer()
                    sectionMenu
                        .opacity(headerHover ? 1 : 0)
                        .allowsHitTesting(headerHover)
                    if store.botsStopped {
                        Button { resumeAll() } label: {
                            FPill("All stopped · Resume", systemImage: "stop.circle", tone: .danger)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        .help("Every bot is stopped. Click to resume them.")
                        .accessibilityLabel("All bots are stopped. Resume all")
                    }
                }
                .foregroundStyle(FStyle.textMuted(scheme))
                .padding(.leading, 18).padding(.trailing, 14)
                .frame(height: 26)
                .contentShape(Rectangle())
                .onHover { headerHover = $0 }
                ForEach(store.bots) { bot in
                    let word = MacBotStatus.word(bot, store: store)
                    BotSidebarRow(bot: bot, word: word, active: bot.id == activeBotId,
                                  doneToday: proactive.feed(bot.id)?.done.count ?? 0) { onOpen(bot) }
                        .contextMenu { botMenu(bot) }
                }
                BotSidebarNewRow { BotsRouter.shared.request(.newBot, openWindow: openWindow) }
            }
            .padding(.bottom, 6)
            // Today feeds of every bot: their "Needs you" items.
            .task { proactive.startPolling(store: store) }
            .sheet(isPresented: $showRoom) { BotsRoomSheet(store: store) { showRoom = false } }
            .alert("Rename Bot", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $renameText)
                Button("Cancel", role: .cancel) { renaming = nil }
                Button("Rename") {
                    if let bot = renaming { BotMenuActions.rename(bot, to: renameText, store: store) }
                    renaming = nil
                }
            }
            .confirmationDialog(deleting.map { "Delete \($0.name)?" } ?? "Delete bot?",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button("Delete Bot", role: .destructive) {
                    if let bot = deleting { BotMenuActions.delete(bot, store: store) }
                    deleting = nil
                }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: {
                Text("Its home chat, memory and settings go away with it.")
            }
        }
    }

    /// The header's "…": actions on all the bots.
    private var sectionMenu: some View {
        Menu {
            if store.botsStopped {
                Button("Resume All Bots") { resumeAll() }
            } else {
                Button("Stop All Bots") { BotMenuActions.stopAll(store: store) }
            }
            Button("New Bot…") { BotsRouter.shared.request(.newBot, openWindow: openWindow) }
            Button("Team Room…") { showRoom = true }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 11, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Bots actions")
        .accessibilityLabel("Bots actions")
        .accessibilityIdentifier("fd.bots.sidebar.more")
    }

    /// A bot's context menu, in macOS order: Open first, destructive last.
    @ViewBuilder
    private func botMenu(_ bot: Bot) -> some View {
        Button("Open") { onOpen(bot) }
        Divider()
        ForEach(BotMenuActions.tabs) { t in
            Button(t.title) { BotMenuActions.open(bot.id, tab: t.tab, openWindow: openWindow) }
                .keyboardShortcut(t.key, modifiers: [.option, .command])
        }
        Divider()
        Button(BotMenuActions.isPaused(bot) ? "Resume" : "Pause") { BotMenuActions.pauseOrResume(bot, store: store) }
            .disabled(BotMenuActions.isPaused(bot) && store.botsStopped)
        Button("Settings…") { BotMenuActions.open(bot.id, tab: .settings, openWindow: openWindow) }
            .keyboardShortcut(",", modifiers: [.shift, .command])
        Divider()
        Button("Rename…") { renameText = bot.name; renaming = bot }
        Button("Delete Bot…", role: .destructive) { deleting = bot }
    }

    private func resumeAll() {
        busy = true
        Task {
            await store.resumeAllBots()
            busy = false
        }
    }
}

/// One bot row: its face (22 pt), its name and its status word. Same hover as the sidebar's
/// navigation rows. A resting bot that did something today shows its count instead of "Sleeping"
/// (Wave 2): a green check and "4 today", in tabular digits.
struct BotSidebarRow: View {
    let bot: Bot
    let word: BotStatusWord
    let active: Bool
    var doneToday: Int = 0
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                BotAvatar(bot: bot, size: 22)
                Text(bot.name)
                    .font(.system(size: 13.5, weight: active ? .medium : .regular))
                    .foregroundStyle(active ? FStyle.fg(scheme) : FStyle.text(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if word == .sleeping && doneToday > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                            .foregroundStyle(DataHue.green.ink(scheme))
                        Text("\(doneToday) today").font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(FStyle.textMuted(scheme))
                    }
                    .accessibilityHidden(true)
                } else {
                    MacBotStatusText(word: word, size: 11.5)
                }
            }
            .padding(.leading, 6).padding(.trailing, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(FStyle.fg(scheme).opacity(active ? (scheme == .dark ? 0.08 : 0.07) : hover ? 0.04 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.horizontal, 10)
        .help("\(bot.name): \(word.label)")
        .accessibilityLabel(word == .sleeping && doneToday > 0
                            ? "\(bot.name), \(word.label), \(doneToday) done today" : "\(bot.name), \(word.label)")
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("fd.bots.sidebar.\(bot.id)")
    }
}

/// "New bot", the last row of the section.
struct BotSidebarNewRow: View {
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(FStyle.textMuted(scheme))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(FStyle.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.06)))
                    .accessibilityHidden(true)
                Text("New bot")
                    .font(.system(size: 13.5))
                    .foregroundStyle(FStyle.textMuted(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.leading, 6).padding(.trailing, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(FStyle.fg(scheme).opacity(hover ? 0.04 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.horizontal, 10)
        .help("New bot")
        .accessibilityLabel("New bot")
        .accessibilityIdentifier("fd.bots.sidebar.new")
    }
}
