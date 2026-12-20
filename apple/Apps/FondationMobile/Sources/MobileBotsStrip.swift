import FondationKit
import SwiftUI

// [bots] "Your bots" at the top of Chats: one solid card per bot (its face, name, one status word, the
// activity of the last hours as bars, what it did today), then "New bot". The data visual language
// (docs/design/2026-12-19-data-visual-language.md). The amber ring shows only when a bot needs you. A long press offers
// Pause or Resume, and Open. This strip is the way into the bots: there is no separate Bots screen.
// The user's own chats follow under the list's "Projects" section.

struct MobileBotsStrip: View {
    @Bindable var store: FondationStoreViewModel
    @State private var showNewBot = false
    @State private var notices = MobileBotNotices.shared
    @State private var busy = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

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
                        Text("All stopped · Resume").font(.scaled(12.5, weight: .medium)).foregroundStyle(MStyle.fg)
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
                    HStack(alignment: .top, spacing: DataMetrics.gridSpacing) {
                        ForEach(store.bots) { bot in item(bot) }
                        newBot
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DataMetrics.pageMargin)
                    .padding(.top, 6)
                    .padding(.bottom, 14)
                }
                .scrollClipDisabled()
            }
            Rectangle().fill(MStyle.borderSubtle).frame(height: 0.5)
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
        let waiting = MobileBotsData.waiting(bot, store: store)
        let word = BotStatusWord.of(bot, waiting: waiting > 0, allStopped: store.botsStopped)
        let proactive = BotProactiveStore.shared
        let digest = BotDayDigest(feed: proactive.feed(bot.id), needsYou: proactive.needsYou(bot.id), status: bot.status,
                                  waitingElsewhere: waiting)
        return Button { MobileScreens.push(.bot(id: bot.id)) } label: {
            BotSummaryCard(bot: bot, statusText: word.label, needsYou: word.isNeedsYou, working: word == .working,
                           digest: digest, size: .compact)
                .frame(width: cardWidth)
                .mobileZoomSource(.bot(bot.id), cornerRadius: DataMetrics.cardRadius) // [motion]
                .contentShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        }
        .buttonStyle(DataCardPressStyle())
        .contextMenu {
            control(bot)
            Button { MobileScreens.push(.bot(id: bot.id)) } label: { Label("Open", systemImage: "arrow.up.right") }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(bot.name), \(word.label)\(waiting > 0 ? ", \(waiting) waiting for your OK" : "")")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("fd.bots.strip.\(bot.id)")
    }

    /// Card width of the strip: wider at large text sizes so names and numbers keep their room.
    private var cardWidth: CGFloat { typeSize.isAccessibilitySize ? 236 : (typeSize >= .xxLarge ? 184 : 156) }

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
            VStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(.title3, weight: .medium))
                    .foregroundStyle(DataHue.accent.ink(scheme))
                    .frame(width: 40, height: 40)
                    .background(DataHue.accent.wash(scheme), in: Circle())
                Text("New bot").font(.system(.footnote, weight: .semibold)).foregroundStyle(DataSurface.secondary(scheme))
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: typeSize.isAccessibilitySize ? 150 : 104)
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous)
                .strokeBorder(DataSurface.separator(scheme), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        }
        .buttonStyle(DataCardPressStyle())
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
            .foregroundStyle(MStyle.primary)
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
