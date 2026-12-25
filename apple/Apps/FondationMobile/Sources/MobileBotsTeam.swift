import FondationKit
import SwiftUI

// [bots] P4 on iPhone and iPad, same behavior as the Mac (BotTeamSettingsSection.swift,
// BotsRoomSheet.swift): the "Team" section of a bot's settings, the team room card of the bots
// list, its settings sheet, and the read-only bar that replaces the composer in the room thread.
// Every change is sent at once; what shows is what the daemon stored. A refusal is chosen on its
// code (`teamMessage`), never on its text.

/// "Team" section of a bot's Settings tab: which other bots this one may message.
struct MobileBotTeamSection: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var reachable: [String]?
    @State private var loadFailed = false
    @State private var busy = false
    @State private var error: String?

    static let footer = "Bot-to-bot chains stop after 10 messages without a message from you."

    private var others: [Bot] { store.bots.filter { $0.id != bot.id } }

    var body: some View {
        MSSection("Team", footer: Self.footer) {
            if others.isEmpty {
                note("No other bot yet. Create one to let them work together.")
            } else if reachable == nil {
                if loadFailed { errorText("Could not read the team settings.") } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 48)
                }
            } else {
                ForEach(Array(others.enumerated()), id: \.element.id) { i, other in
                    MSSwitch(label: "Can message \(other.name)",
                             isOn: Binding(get: { reachable?.contains(other.id) == true }, set: { set(other.id, $0) }),
                             separated: i > 0, disabled: busy)
                }
            }
            if let error { errorText(error) }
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

    private func note(_ text: String) -> some View {
        Text(text).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func errorText(_ text: String) -> some View {
        Text(verbatim: text).font(.footnote).foregroundStyle(FondationPalette.diffRed)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

/// Team room settings: on or off, and which bots post their reports there.
struct MobileBotsRoomSheet: View {
    @Bindable var store: FondationStoreViewModel
    /// "Open team room": the presenter opens the thread once the sheet is gone (its `onDismiss`).
    var onOpenRoom: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var roomState = BotRoomState.shared
    @State private var loaded = false
    @State private var busy = false
    @State private var error: String?

    private var room: BotRoom? { roomState.room }
    private var members: [String] { room?.members ?? [] }

    var body: some View {
        NavigationStack {
            MSPage(spacing: 18) {
                if !loaded && room == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    MSSection(footer: "Member bots post the report of each finished turn in one shared chat. You read it, they write it.") {
                        MSSwitch(label: "Team room", isOn: Binding(get: { room?.enabled == true }, set: { save(enabled: $0, members: members) }),
                                 disabled: busy)
                        if let tid = room?.threadId, room?.enabled == true {
                            MSActionRow(icon: "person.3", label: "Open team room", separated: true) {
                                onOpenRoom(tid)
                                dismiss()
                            }
                        }
                    }
                    MSSection("Members") {
                        if store.bots.isEmpty {
                            Text("No bot yet.").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16).padding(.vertical, 12)
                        }
                        ForEach(Array(store.bots.enumerated()), id: \.element.id) { i, bot in
                            MSSwitch(label: bot.name, subtitle: "Posts its reports here",
                                     isOn: Binding(get: { members.contains(bot.id) }, set: { toggle(bot.id, $0) }),
                                     separated: i > 0, disabled: busy)
                        }
                    }
                }
                if let error {
                    Text(verbatim: error).textFont(MSType.footnote).foregroundStyle(FondationPalette.diffRed)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                }
            }
            .navigationTitle("Team room")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task {
            await BotRoomState.shared.refresh(store)
            loaded = true
        }
    }

    private func toggle(_ id: String, _ on: Bool) {
        var next = members.filter { $0 != id }
        if on { next.append(id) }
        save(enabled: room?.enabled == true, members: next)
    }

    private func save(enabled: Bool, members: [String]) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            if case .failure(let e) = await store.saveBotRoom(enabled: enabled, members: members) {
                error = e.teamMessage
            }
            busy = false
        }
    }
}

/// Team room card under the bots list: opens the room while it is on, and its settings.
struct MobileBotsRoomCard: View {
    @Bindable var store: FondationStoreViewModel
    @State private var roomState = BotRoomState.shared
    @State private var showSettings = false
    /// Room thread to open once the settings sheet has gone.
    @State private var openAfterDismiss: String?

    var body: some View {
        let room = roomState.room
        VStack(spacing: 0) {
            if let room, room.enabled, let tid = room.threadId {
                MSActionRow(icon: "person.3", label: "Team room", description: "Bots post their reports here") {
                    NotificationCenter.default.post(name: .mobileB2PushThread, object: tid)
                }
                MSSeparator(icon: true)
            }
            MSActionRow(icon: "gearshape", label: "Team room settings", value: room?.enabled == true ? "On" : "Off") {
                showSettings = true
            }
        }
        .background(MStyle.groupedCard)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .sheet(isPresented: $showSettings, onDismiss: {
            guard let tid = openAfterDismiss else { return }
            openAfterDismiss = nil
            NotificationCenter.default.post(name: .mobileB2PushThread, object: tid)
        }) {
            MobileBotsRoomSheet(store: store) { openAfterDismiss = $0 }
        }
        .task(id: store.baseURL) { await BotRoomState.shared.refresh(store) }
    }
}

/// Replaces the composer in the team room thread: the daemon refuses a human turn there.
struct MobileBotsRoomBar: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock")
                .glyphFont(14, weight: .medium)
                .foregroundStyle(MStyle.muted)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(BotRoom.readOnlyBarText)
                .textFont(14)
                .foregroundStyle(MStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(MStyle.groupedCard))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(MStyle.borderSubtle, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Read-only. \(BotRoom.readOnlyBarText)")
    }
}
