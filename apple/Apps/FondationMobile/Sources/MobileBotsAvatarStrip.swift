import FondationKit
import SwiftUI

// Bots in the full chat list (owner review 2026-12-20): icons only, like a stories strip. Each
// bot's mascot in a circle, in one row that scrolls sideways; a small dot when a bot needs you or
// works; the short name in caption size under it (a test hook draws the strip without names, to
// compare). A tap opens the bot's page. A small "Bots" label with a chevron opens the full page.
// No bot: one "+" circle that creates one. The circles keep one size at every text size, and the
// strip stays one row.

struct MobileBotsAvatarStrip: View {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Fixed at every Dynamic Type size: the strip stays one row.
    static let avatar: CGFloat = 52
    /// `-FONDATION_BOTS_STRIP_NAMES 0` draws the strip without names (comparison shots).
    private var showsNames: Bool { UserDefaults.standard.string(forKey: "FONDATION_BOTS_STRIP_NAMES") != "0" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { MobileScreens.push(.bots()) } label: {
                HStack(spacing: 4) {
                    Text("Bots").textFont(13, weight: .semibold)
                    Image(systemName: "chevron.forward").glyphFont(11, weight: .semibold)
                }
                .foregroundStyle(MStyle.muted)
                // A 44 pt touch target laid out as 32 pt tall: the strip keeps its spacing.
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .padding(.vertical, -6)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .accessibilityLabel(store.bots.isEmpty ? "Bots" : "All bots, \(store.bots.count)")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("fd.chats.more.bots")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    if store.bots.isEmpty {
                        addCircle
                    } else {
                        ForEach(store.bots) { bot in item(bot) }
                    }
                }
                .padding(.horizontal, 20)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
        .listRowInsets(EdgeInsets())
        .listRowBackground(MStyle.screen)
        .listRowSeparator(.hidden)
        .animation(reduceMotion ? nil : MobileMotion.fade, value: store.bots.map(\.id))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.chats.bots.strip")
    }

    private func item(_ bot: Bot) -> some View {
        let word = BotStatusWord.of(bot, waiting: MobileBotsData.waiting(bot, store: store) > 0, allStopped: store.botsStopped)
        return Button { MobileScreens.push(.bot(id: bot.id)) } label: {
            VStack(spacing: 5) {
                BotAvatar(bot: bot, size: Self.avatar, needsYou: false)
                    .overlay(alignment: .bottomTrailing) {
                        if let c = dot(word) {
                            Circle().fill(c).frame(width: 12, height: 12)
                                .overlay(Circle().stroke(MStyle.screen, lineWidth: 2.5))
                                .offset(x: 1, y: 1)
                        }
                    }
                if showsNames {
                    Text(Self.shortName(bot.name))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(MStyle.muted)
                        .lineLimit(1)
                        .frame(width: Self.avatar + 12)
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .mobileZoomSource(.bot(bot.id), cornerRadius: Self.avatar / 2) // [motion]
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(bot.name), \(word.label)")
        .accessibilityShowsLargeContentViewer { Text(bot.name) } // the name under the avatar stays small
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("fd.chats.bot.\(bot.id)")
    }

    /// No bot yet: one round glass "+" that opens New bot.
    private var addCircle: some View {
        Button { MobileScreens.push(.bots(newBot: true)) } label: {
            VStack(spacing: 5) {
                Image(systemName: "plus")
                    .glyphFont(20, weight: .medium)
                    .foregroundStyle(MStyle.fg)
                    .frame(width: Self.avatar, height: Self.avatar)
                    .modifier(MobileRoundGlass())
                if showsNames {
                    Text("New bot").font(.caption2.weight(.medium)).foregroundStyle(MStyle.muted)
                        .lineLimit(1).frame(width: Self.avatar + 12)
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("New bot")
        .accessibilityShowsLargeContentViewer { Label("New bot", systemImage: "plus") }
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("fd.chats.bots.new")
    }

    /// Only the states worth a glance: amber when it needs you, orange while it works.
    private func dot(_ word: BotStatusWord) -> Color? {
        switch word {
        case .needsYou: BotStyle.amber
        case .working: DataHue.orange.mark(scheme)
        case .sleeping, .paused: nil
        }
    }

    /// The first word of the name, short enough for the caption under the circle.
    static func shortName(_ name: String) -> String {
        let first = name.split(separator: " ").first.map(String.init) ?? name
        return first.count > 10 ? String(first.prefix(9)) + "…" : first
    }
}
