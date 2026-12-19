import FondationKit
import SwiftUI

// [bots] Design v4 on iPhone: "Your bots" at the top of Chats, one face per bot with its name and one
// status word, then "New bot". The amber ring shows only when a bot needs you. A long press offers
// Pause or Resume, and Open. This strip is the way into the bots: there is no separate Bots screen.
// The user's own chats follow under the list's "Projects" section.

struct MobileBotsStrip: View {
    @Bindable var store: FondationStoreViewModel
    @State private var showNewBot = false
    @State private var notices = MobileBotNotices.shared
    @State private var busy = false

    var body: some View {
        // BOT-9: without bots, one 44 pt row "Bots" with "New bot"; with bots, the strip under a
        // sentence-case title like the other sections of the list.
        let empty = store.bots.isEmpty
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text(empty ? "Bots" : "Your bots").modifier(MobileSectionTitleStyle())
                Spacer()
                if store.botsStopped {
                    Button { resumeAll() } label: {
                        Text("All stopped · Resume").font(.scaled(12.5, weight: .medium)).foregroundStyle(T3M.fg)
                            .frame(minHeight: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityLabel("All bots are stopped. Resume all")
                }
                if empty { newBotInline }
            }
            .padding(.horizontal, 20)
            .frame(minHeight: empty ? 44 : nil)
            if !empty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(store.bots) { bot in item(bot) }
                        newBot
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 6)
                    .padding(.bottom, 14)
                }
                .scrollClipDisabled()
            }
            Rectangle().fill(T3M.borderSubtle).frame(height: 0.5)
        }
        .padding(.top, 4)
        .padding(.bottom, 6)
        // The strip is the only bots screen on iPhone: it loads the list itself.
        .task(id: store.baseURL) { await store.refreshBots() }
        .sheet(isPresented: $showNewBot) {
            MobileNewBotSheet(store: store) { bot in
                showNewBot = false
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    MobileScreens.push(.bot(id: bot.id))
                }
            }
        }
    }

    private func item(_ bot: Bot) -> some View {
        let word = BotStatusWord.of(bot, waiting: MobileBotsData.waiting(bot, store: store) > 0, allStopped: store.botsStopped)
        return Button { MobileScreens.push(.bot(id: bot.id)) } label: {
            VStack(spacing: 6) {
                BotAvatar(bot: bot, size: 58, needsYou: word.isNeedsYou, ringGap: T3M.screen)
                    .padding(4)
                    .mobileZoomSource(.bot(bot.id), cornerRadius: 33) // [motion]
                VStack(spacing: 1) {
                    Text(bot.name).font(.scaled(11.5, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                    Text(word.label)
                        .font(.scaled(10.5, weight: word.isNeedsYou ? .semibold : .regular))
                        .foregroundStyle(word.isNeedsYou ? BotStyle.amber : T3M.muted)
                        .lineLimit(1)
                        .botShimmer(word == .working)
                }
                .padding(.top, -4)
            }
            .frame(width: 70)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .contextMenu {
            control(bot)
            Button { MobileScreens.push(.bot(id: bot.id)) } label: { Label("Open", systemImage: "arrow.up.right") }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(bot.name), \(word.label)")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("fd.bots.strip.\(bot.id)")
    }

    @ViewBuilder
    private func control(_ bot: Bot) -> some View {
        switch bot.status {
        case .paused, .stopped, .blocked:
            Button { act("Could not resume the bot") { await store.resumeBot(bot.id) } } label: {
                Label("Resume", systemImage: "play")
            }
            .disabled(store.botsStopped)
        default:
            Button { act("Could not pause the bot") { await store.pauseBot(bot.id) } } label: {
                Label("Pause", systemImage: "pause")
            }
        }
    }

    private var newBot: some View {
        Button { showNewBot = true } label: {
            // Same 2 pt gap as before, without the negative padding that clipped the label (G3 textClipped).
            VStack(spacing: 2) {
                Image(systemName: "plus")
                    .font(.scaled(22, weight: .regular))
                    .foregroundStyle(T3M.muted)
                    .frame(width: 58, height: 58)
                    .background(T3M.groupedCard, in: Circle())
                    .padding(4)
                Text("New bot").font(.scaled(11.5, weight: .medium)).foregroundStyle(T3M.muted).lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 70)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .accessibilityLabel("New bot")
        .accessibilityIdentifier("fd.bots.strip.new")
    }

    /// "New bot" of the empty row: plus and label on one line, 44 pt target.
    private var newBotInline: some View {
        Button { showNewBot = true } label: {
            // Plus and text at their natural size: a Label in this row measured its text a little
            // shorter than drawn (G3 textClipped).
            HStack(spacing: 6) {
                Image(systemName: "plus")
                Text("New bot").lineLimit(1).fixedSize()
            }
            .font(.scaled(15, weight: .medium))
            .foregroundStyle(T3M.primary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New bot")
        .accessibilityIdentifier("fd.bots.strip.new")
    }

    private func act(_ failure: String, _ action: @escaping () async -> String?) {
        Task {
            if let msg = await action() { notices.error(failure, msg) }
        }
    }

    private func resumeAll() {
        busy = true
        Task {
            await store.resumeAllBots()
            if store.botsStopped { notices.error("Could not resume the bots", "The Mac did not confirm. Try again.") }
            busy = false
        }
    }
}
