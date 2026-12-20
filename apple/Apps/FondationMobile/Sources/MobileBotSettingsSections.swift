import FondationKit
import SwiftUI

// [bots] First page of a bot's settings on iPhone (design review BOT-2): titled sections instead of
// a "More" drawer (BotSettingsLayout in FondationKit), a value on every row, then Stop all bots and
// Delete bot. Pause and Resume live in the page header (MobileBotPauseButton).

/// The sheet page each settings row opens.
extension BotSettingsItem {
    var mobileDest: MobileBotSheetDest {
        switch self {
        case .autonomy: .approvals
        case .canUse: .access
        case .limits: .limits
        case .checksIn: .proactive
        case .schedules: .schedules
        case .engine: .engine
        case .persona: .persona
        case .memory: .memory
        case .channels: .channels
        case .team: .team
        case .workspace: .workspace
        }
    }
}

struct MobileBotSettingsSections: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    /// "Every 30 min" or "Off" (proactive, read by the sheet).
    let checksIn: String
    let open: (MobileBotSheetDest) -> Void
    let deleted: () -> Void
    @State private var values = BotSettingsValues()
    @State private var notices = MobileBotNotices.shared
    @State private var busy = false
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(BotSettingsLayout.sections) { section in
                MSSection(section.title, footer: section.footer) {
                    ForEach(Array(section.items.enumerated()), id: \.element) { i, item in
                        MobileBotSheetRow(label: item.title, value: value(item), glyph: item, separated: i > 0) { open(item.mobileDest) }
                            .accessibilityIdentifier("fd.bot.settings.\(item.rawValue)")
                    }
                }
            }
            MSSection(footer: store.botsStopped ? "None of your bots acts until you resume them." : "Stops every bot at once, mid-turn.") {
                if store.botsStopped {
                    action("Resume all bots") { run("Could not resume the bots") { await store.resumeAllBots(); return nil } }
                } else {
                    action("Stop all bots") { run("Could not stop the bots") { await store.stopAllBots() ? nil : "The Mac did not confirm. Try again." } }
                }
            }
            MSSection(footer: "Its queue is dropped and its conversation is archived, not deleted.") {
                action("Delete bot", destructive: true) { confirmDelete = true }
            }
        }
        .task(id: bot.id) { await values.refresh(bot.id, store: store) }
        .confirmationDialog("Delete \(bot.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete bot", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The bot stops at once. Its queue is dropped and its conversation is archived.")
        }
    }

    private func value(_ item: BotSettingsItem) -> String? {
        switch item {
        case .autonomy: BotSettingsSummary.autonomy(bot.mode)
        case .canUse: MobileBotSheet.appsSummary(bot)
        case .limits: BotSettingsSummary.limits(bot.limits)
        case .checksIn: checksIn
        case .engine: MobileBotSheet.engineLabel(bot, store: store)
        case .persona: BotSettingsSummary.persona(bot.persona)
        case .memory: BotSettingsSummary.memory
        case .workspace: BotSettingsSummary.workspace(bot.workspace)
        case .schedules, .channels, .team: values.value(item)
        }
    }

    private func action(_ title: String, destructive: Bool = false, run: @escaping () -> Void) -> some View {
        Button(role: destructive ? .destructive : nil, action: run) {
            HStack {
                Text(title).font(.scaled(15)).foregroundStyle(destructive ? Color.red : MStyle.fg)
                Spacer()
                if busy && !destructive { ProgressView() }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .disabled(busy && !destructive)
    }

    private func run(_ failure: String, _ action: @escaping () async -> String?) {
        busy = true
        Task {
            if let msg = await action() { notices.error(failure, msg) }
            busy = false
        }
    }

    private func delete() {
        Task {
            if let msg = await store.deleteBot(bot.id) {
                notices.error("Could not delete the bot", msg)
            } else {
                MobileBotSettingsWriter.forget(bot.id)
                notices.success("Bot deleted")
                deleted()
            }
        }
    }
}

/// Pause, Resume or Try again in the bot page's header, next to the gear: an icon in a glass
/// circle, as the header's other buttons.
struct MobileBotPauseButton: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @State private var notices = MobileBotNotices.shared
    @State private var busy = false

    var body: some View {
        if let bot = store.bots.first(where: { $0.id == botId }), let control = BotPauseControl.of(bot.status) {
            let enabled = control.isEnabled(allStopped: store.botsStopped)
            Button { run(control, bot: bot) } label: {
                Group {
                    if busy {
                        ProgressView()
                    } else {
                        Image(systemName: control.systemImage).font(.scaled(14, weight: .semibold))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .foregroundStyle(MStyle.fg).frame(width: 34, height: 34)
                .modifier(FilesGlassCircle(enabled: true))
            }
            .buttonStyle(.plain)
            .disabled(busy || !enabled)
            .opacity(enabled ? 1 : 0.45)
            .haptic(.tap, trigger: bot.status)
            .accessibilityLabel(control.title)
            .accessibilityHint(store.botsStopped && control != .pause ? "All bots are stopped: resume them first" : control.help)
            .accessibilityIdentifier(control.identifier)
        }
    }

    private func run(_ control: BotPauseControl, bot: Bot) {
        Haptics.confirm()
        busy = true
        Task {
            let msg = control == .pause ? await store.pauseBot(bot.id) : await store.resumeBot(bot.id)
            if let msg { notices.error(control.failure, msg) }
            busy = false
        }
    }
}
