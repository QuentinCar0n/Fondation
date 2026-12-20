import FondationKit
import SwiftUI

/// "Team" section of a bot's Settings tab (P4): which other bots this one may message with
/// `bot_send` (and sees in `bot_list`). Empty by default. Each switch is sent at once
/// (`PUT /api/bots/{id}/team`) and the section shows what the daemon stored; a refusal shows
/// under the switches, chosen on its code (`teamMessage`).
///
/// The bot page keeps its views when the sidebar switches bots, so the content is identified by
/// the bot: a load or save that answers after the switch lands in the old bot's discarded state,
/// never in the new bot's switches (which would then send one bot's list as another's).
struct BotTeamSettingsSection: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot

    static let footer = "Bot-to-bot chains stop after 10 messages without a message from you."

    var body: some View {
        BotTeamSettingsContent(store: store, bot: bot).id(bot.id)
    }
}

/// The Team section of one bot (`BotTeamSettingsSection`).
private struct BotTeamSettingsContent: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @Environment(\.colorScheme) private var scheme
    @State private var reachable: [String]?
    @State private var loadFailed = false
    @State private var busy = false
    @State private var error: String?

    private var others: [Bot] { store.bots.filter { $0.id != bot.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SSection("Team", gap: 0) {
                if others.isEmpty {
                    SBlock { muted("No other bot yet. Create one to let them work together.") }
                } else if reachable == nil {
                    SBlock {
                        if loadFailed { errorText("Could not read the team settings.") } else { ProgressView().controlSize(.small) }
                    }
                } else {
                    ForEach(others) { other in
                        SRow("Can message \(other.name)") {
                            SSwitch(isOn: Binding(get: { reachable?.contains(other.id) == true },
                                                  set: { set(other.id, $0) }),
                                    label: "Can message \(other.name)")
                                .disabled(busy)
                        }
                    }
                }
                if let error { SBlock { errorText(error) } }
            }
            Text(BotTeamSettingsSection.footer)
                .font(.system(size: 12)).foregroundStyle(SettingsColors.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 32)
        }
        .task(id: bot.id) { await load() }
    }

    private func load() async {
        reachable = nil
        loadFailed = false
        error = nil
        if let team = await store.botTeam(bot.id) { reachable = team.reachable } else { loadFailed = true }
    }

    private func set(_ id: String, _ on: Bool) {
        guard let current = reachable, !busy else { return }
        var next = current.filter { $0 != id }
        if on { next.append(id) }
        busy = true
        error = nil
        Task {
            switch await store.saveBotTeam(bot.id, BotTeamSettings(reachable: next)) {
            case .success(let stored): reachable = stored.reachable
            case .failure(let e): error = e.teamMessage
            }
            busy = false
        }
    }

    private func muted(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
    }

    private func errorText(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
            .fixedSize(horizontal: false, vertical: true)
    }
}
