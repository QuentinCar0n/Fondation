import FondationKit
import SwiftUI

/// "Bots" section of the sidebar, above the projects (docs/bots/SPEC.md 8.1): one row per bot with
/// its avatar, name, status dot and the cards waiting in its home thread. Hidden while the daemon
/// has no bot (the first one comes from File > New Bot…, Settings > Bots or the menu bar); the
/// header's "+" opens the New bot sheet.
struct BotsSidebarSection: View {
    @Bindable var store: FondationStoreViewModel
    /// Bot whose page is open: its row is highlighted.
    let activeBotId: String?
    let onOpen: (Bot) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @State private var proactive = BotProactiveStore.shared
    @State private var roomState = BotRoomState.shared
    @State private var showRoomSettings = false

    var body: some View {
        if !store.bots.isEmpty {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("Bots").font(.system(size: 12, weight: .medium))
                    Spacer()
                    if store.botsStopped {
                        Text("All stopped")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(FondationPalette.diffRed)
                            .help("Every bot is stopped. Resume them from a bot's page or the menu bar.")
                    }
                    Menu {
                        Button("Team room settings…") { showRoomSettings = true }
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: 11, weight: .medium))
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help("Bots actions")
                    .accessibilityLabel("Bots actions")
                    Button { BotsRouter.shared.request(.newBot, openWindow: openWindow) } label: {
                        Image(systemName: "plus").font(.system(size: 11, weight: .medium))
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("New bot")
                    .accessibilityLabel("New bot")
                }
                .foregroundStyle(T3.textMuted(scheme))
                .padding(.leading, 18).padding(.trailing, 14)
                .frame(height: 26)
                ForEach(items) { item in
                    BotSidebarRow(item: item, active: item.id == activeBotId,
                                  proactive: proactive.isProactive(item.id),
                                  // Cards come live from the shell, the rest with the feed (every minute).
                                  needsYou: max(proactive.needsYouCount(item.id), item.unread)) {
                        if let bot = store.bots.first(where: { $0.id == item.id }) { onOpen(bot) }
                    }
                }
                if let room = roomState.room, room.enabled, let tid = room.threadId {
                    TeamRoomSidebarRow(active: activeBotId == nil && store.selectedThreadId == tid) {
                        Task { await store.loadThread(tid) }
                    }
                    .contextMenu { Button("Team room settings…") { showRoomSettings = true } }
                }
            }
            .padding(.bottom, 6)
            // The room as the daemon has it: on each daemon change and when the section shows.
            .task(id: store.baseURL) { await BotRoomState.shared.refresh(store) }
            .sheet(isPresented: $showRoomSettings) {
                BotsRoomSheet(store: store) { showRoomSettings = false }
            }
            // Today feeds of every bot: the ✦ marks and the "Needs you" badges.
            .task { proactive.startPolling(store: store) }
        }
    }

    private var items: [BotSidebarItem] {
        let threads = store.shell?.activeThreads ?? []
        return store.bots.map { bot in
            BotSidebarItem.make(bot: bot, homeThread: threads.first { $0.id == bot.homeThreadId })
        }
    }
}

/// "Team room" row under the bots while the room is on: opens its read-only thread.
struct TeamRoomSidebarRow: View {
    let active: Bool
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "person.3")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(T3.textMuted(scheme))
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                Text("Team room")
                    .font(.system(size: 13.5, weight: active ? .medium : .regular))
                    .foregroundStyle(active ? T3.fg(scheme) : T3.text(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.leading, 8).padding(.trailing, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(T3.fg(scheme).opacity(active ? (scheme == .dark ? 0.08 : 0.07) : hover ? 0.04 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.horizontal, 10)
        .help("Team room: bots post their reports here")
        .accessibilityLabel("Team room")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// One bot row: same height and hover as the sidebar's navigation rows.
struct BotSidebarRow: View {
    let item: BotSidebarItem
    let active: Bool
    /// Proactive bot: a ✦ after the name and a pink "Needs you" count instead of the amber cards count.
    var proactive = false
    var needsYou = 0
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                BotAvatar(avatar: item.avatar, name: item.name, size: 18)
                Text(item.name)
                    .font(.system(size: 13.5, weight: active ? .medium : .regular))
                    .foregroundStyle(active ? T3.fg(scheme) : T3.text(scheme))
                    .lineLimit(1)
                if proactive {
                    Image(systemName: BotProactiveStyle.sparkle)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(BotProactiveStyle.pink)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 4)
                if proactive, needsYou > 0 {
                    Text("\(needsYou)")
                        .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Capsule().fill(BotProactiveStyle.pink))
                        .contentTransition(.numericText())
                        .accessibilityHidden(true)
                } else if !proactive, item.unread > 0 {
                    Text("\(item.unread)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.black.opacity(0.85))
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Capsule().fill(FondationPalette.amber))
                        .accessibilityHidden(true)
                }
                BotStatusDot(status: item.status)
            }
            .padding(.leading, 8).padding(.trailing, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(T3.fg(scheme).opacity(active ? (scheme == .dark ? 0.08 : 0.07) : hover ? 0.04 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.horizontal, 10)
        .help("\(item.name): \(item.status.label)")
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var accessibilityText: String {
        var s = "\(item.name), \(item.status.label)"
        if proactive { s += ", proactive" }
        if proactive, needsYou > 0 {
            s += ", \(needsYou) need you"
        } else if !proactive, item.unread > 0 {
            s += ", \(item.unread) waiting for your OK"
        }
        return s
    }
}

/// The bot's emoji, or its initial on a tinted disc when it has none.
struct BotAvatar: View {
    let avatar: String
    let name: String
    var size: CGFloat = 18

    var body: some View {
        let emoji = avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if !emoji.isEmpty && emoji.count <= 2 {
                Text(emoji).font(.system(size: size * 0.82))
            } else {
                Text(T3.monogram(name))
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Circle().fill(T3.badgeTint(for: name)))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Status mark of a bot (`BotStatus.color`): a dot while it runs or waits, a glyph when it
/// cannot act (paused, blocked, stopped), so those read apart without relying on color.
struct BotStatusDot: View {
    let status: BotStatus
    var size: CGFloat = 7

    var body: some View {
        Group {
            if let glyph = Self.glyph(status) {
                Image(systemName: glyph)
                    .font(.system(size: size + 4, weight: .semibold))
                    .foregroundStyle(status.color)
                    .frame(width: size + 4, height: size + 4)
            } else {
                Circle().fill(status.color).frame(width: size, height: size)
            }
        }
        .accessibilityLabel(status.label)
    }

    static func glyph(_ status: BotStatus) -> String? {
        switch status {
        case .paused: "pause.circle.fill"
        case .blocked: "exclamationmark.circle.fill"
        case .stopped: "stop.circle.fill"
        default: nil
        }
    }
}
