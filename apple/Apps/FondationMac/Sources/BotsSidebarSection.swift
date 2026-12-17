import FondationKit
import SwiftUI

/// "Bots" section of the sidebar, above the projects (docs/bots/SPEC.md 8.1, design v4): one row
/// per bot with its face, its name and one status word ("Needs you", "Working", "Sleeping",
/// "Paused"), then "New bot". Amber only for "Needs you". A right click offers Pause or Resume, and
/// Open. Hidden while the daemon has no bot (the first one comes from File > New Bot…, Settings >
/// Bots or the menu bar). The team room is in a bot's settings, More > Team.
struct BotsSidebarSection: View {
    @Bindable var store: FondationStoreViewModel
    /// Bot whose page is open: its row is highlighted.
    let activeBotId: String?
    let onOpen: (Bot) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @State private var proactive = BotProactiveStore.shared
    @State private var busy = false

    var body: some View {
        if !store.bots.isEmpty {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("Bots").font(.system(size: 12, weight: .medium))
                    Spacer()
                    if store.botsStopped {
                        Button { resumeAll() } label: {
                            Text("All stopped · Resume").font(.system(size: 11, weight: .medium))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        .help("Every bot is stopped. Click to resume them.")
                        .accessibilityLabel("All bots are stopped. Resume all")
                    }
                }
                .foregroundStyle(T3.textMuted(scheme))
                .padding(.leading, 18).padding(.trailing, 14)
                .frame(height: 26)
                ForEach(store.bots) { bot in
                    let word = MacBotStatus.word(bot, store: store)
                    BotSidebarRow(bot: bot, word: word, active: bot.id == activeBotId) { onOpen(bot) }
                        .contextMenu {
                            control(bot)
                            Button("Open") { onOpen(bot) }
                        }
                }
                BotSidebarNewRow { BotsRouter.shared.request(.newBot, openWindow: openWindow) }
            }
            .padding(.bottom, 6)
            // Today feeds of every bot: their "Needs you" items.
            .task { proactive.startPolling(store: store) }
        }
    }

    @ViewBuilder
    private func control(_ bot: Bot) -> some View {
        switch bot.status {
        case .paused, .stopped, .blocked:
            Button("Resume") { act("Could not resume the bot") { await store.resumeBot(bot.id) } }
                .disabled(store.botsStopped)
        default:
            Button("Pause") { act("Could not pause the bot") { await store.pauseBot(bot.id) } }
        }
    }

    private func act(_ failure: String, _ action: @escaping () async -> String?) {
        Task {
            if let msg = await action() { BotSettingsTab.toastError(failure, msg) }
        }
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
/// navigation rows.
struct BotSidebarRow: View {
    let bot: Bot
    let word: BotStatusWord
    let active: Bool
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                BotAvatar(bot: bot, size: 22)
                Text(bot.name)
                    .font(.system(size: 13.5, weight: active ? .medium : .regular))
                    .foregroundStyle(active ? T3.fg(scheme) : T3.text(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                MacBotStatusText(word: word, size: 11.5)
            }
            .padding(.leading, 6).padding(.trailing, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(T3.fg(scheme).opacity(active ? (scheme == .dark ? 0.08 : 0.07) : hover ? 0.04 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.horizontal, 10)
        .help("\(bot.name): \(word.label)")
        .accessibilityLabel("\(bot.name), \(word.label)")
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
                    .foregroundStyle(T3.textMuted(scheme))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(T3.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.06)))
                    .accessibilityHidden(true)
                Text("New bot")
                    .font(.system(size: 13.5))
                    .foregroundStyle(T3.textMuted(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.leading, 6).padding(.trailing, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(T3.fg(scheme).opacity(hover ? 0.04 : 0))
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
