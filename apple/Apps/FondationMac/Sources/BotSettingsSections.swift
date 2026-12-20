import AppKit
import FondationKit
import SwiftUI

// [bots] First page of a bot's settings on the Mac (design review BOT-2): titled sections instead
// of a "More" drawer (BotSettingsLayout in FondationKit), a value on every row, then Stop all bots
// and Delete bot. Pause and Resume live in the page header (BotPauseButton).

/// The sheet page each settings row opens.
extension BotSettingsItem {
    var macDest: BotSheetDest {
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

struct BotSettingsSections: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    /// "Every 30 min" or "Off" (proactive, read by the sheet).
    let checksIn: String
    let open: (BotSheetDest) -> Void
    let deleted: () -> Void
    @State private var values = BotSettingsValues()
    @State private var busy = false
    @State private var confirmDelete = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(BotSettingsLayout.sections) { section in
                VStack(alignment: .leading, spacing: 6) {
                    FSectionHeader(section.title)
                    BotRowGroup(dividerInset: BotSheetRow.glyphDividerInset) {
                        ForEach(section.items, id: \.self) { item in
                            BotSheetRow(title: item.title, value: value(item), glyph: item) { open(item.macDest) }
                                .accessibilityIdentifier("fd.bot.settings.\(item.rawValue)")
                        }
                    }
                    if let note = section.footer { footer(note) }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                BotRowGroup {
                    if store.botsStopped {
                        BotSheetAction(title: "Resume all bots", busy: busy) {
                            run("Could not resume the bots") { await store.resumeAllBots(); return nil }
                        }
                    } else {
                        BotSheetAction(title: "Stop all bots", busy: busy) {
                            run("Could not stop the bots") { await store.stopAllBots() ? nil : "The Mac did not confirm. Try again." }
                        }
                    }
                }
                footer(store.botsStopped ? "None of your bots acts until you resume them." : "Stops every bot at once, mid-turn.")
            }
            VStack(alignment: .leading, spacing: 6) {
                BotRowGroup {
                    BotSheetAction(title: "Delete bot", destructive: true) { confirmDelete = true }
                }
                footer("Its queue is dropped and its conversation is archived, not deleted.")
            }
        }
        .task(id: bot.id) { await values.refresh(bot.id, store: store) }
        .confirmationDialog("Delete \(bot.name)?", isPresented: $confirmDelete) {
            Button("Delete bot", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The bot stops at once. Its queue is dropped and its conversation is archived.")
        }
    }

    private func value(_ item: BotSettingsItem) -> String? {
        switch item {
        case .autonomy: BotSettingsSummary.autonomy(bot.mode)
        case .canUse: BotSettingsSheet.appsSummary(bot)
        case .limits: BotSettingsSummary.limits(bot.limits)
        case .checksIn: checksIn
        case .engine: BotSettingsSheet.engineLabel(bot, store: store)
        case .persona: BotSettingsSummary.persona(bot.persona)
        case .memory: BotSettingsSummary.memory
        case .workspace: BotSettingsSummary.workspace(bot.workspace)
        case .schedules, .channels, .team: values.value(item)
        }
    }

    private func footer(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme)).padding(.horizontal, 12)
    }

    private func run(_ failure: String, _ action: @escaping () async -> String?) {
        busy = true
        Task {
            if let msg = await action() { BotSettingsTab.toastError(failure, msg) }
            busy = false
        }
    }

    private func delete() {
        Task {
            if let msg = await store.deleteBot(bot.id) {
                BotSettingsTab.toastError("Could not delete the bot", msg)
            } else {
                BotSettingsWriter.forget(bot.id)
                deleted()
            }
        }
    }
}

/// Pause, Resume or Try again in the bot page's header, next to the gear.
struct BotPauseButton: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @State private var busy = false

    var body: some View {
        if let bot = store.bots.first(where: { $0.id == botId }), let control = BotPauseControl.of(bot.status) {
            Button {
                run(control, bot: bot)
            } label: {
                HStack(spacing: 5) {
                    if busy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: control.systemImage).font(.system(size: 10, weight: .semibold))
                    }
                    Text(control.title)
                }
            }
            .buttonStyle(BotCapsuleButtonStyle())
            .disabled(busy || !control.isEnabled(allStopped: store.botsStopped))
            .help(store.botsStopped && control != .pause ? "All bots are stopped: resume them first" : control.help)
            .accessibilityLabel(control.title)
            .accessibilityIdentifier(control.identifier)
            .animation(.snappy(duration: 0.2), value: control)
        }
    }

    private func run(_ control: BotPauseControl, bot: Bot) {
        busy = true
        Task {
            let msg = control == .pause ? await store.pauseBot(bot.id) : await store.resumeBot(bot.id)
            if let msg { BotSettingsTab.toastError(control.failure, msg) }
            busy = false
        }
    }
}
