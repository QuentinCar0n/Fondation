import FondationKit
import SwiftUI

/// "Team room settings…" (P4): the shared room where member bots post the report of each
/// finished turn. Read-only for you. Each change is sent at once (`PUT /api/bots/room`), and the
/// sheet shows what the daemon stored (`BotRoomState.shared`); the first activation creates the
/// "Team room" thread. A refusal shows at the bottom, chosen on its code (`teamMessage`).
struct BotsRoomSheet: View {
    @Bindable var store: FondationStoreViewModel
    let onDone: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var roomState = BotRoomState.shared
    @State private var loaded = false
    @State private var busy = false
    @State private var error: String?

    private var room: BotRoom? { roomState.room }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Team room").font(.system(size: 16, weight: .semibold))
                Text("Member bots post the report of each finished turn in one shared thread. You read it, they write it.")
                    .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !loaded && room == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 80)
            } else {
                SSection("Room", gap: 0) {
                    SRow("Team room", room?.enabled == true ? "On" : "Off") {
                        SSwitch(isOn: Binding(get: { room?.enabled == true }, set: { save(enabled: $0, members: members) }),
                                label: "Team room")
                            .disabled(busy)
                    }
                }
                SSection("Members", gap: 0) {
                    if store.bots.isEmpty {
                        SBlock { Text("No bot yet.").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme)) }
                    }
                    ForEach(store.bots) { bot in
                        SRow(bot.name, "Posts its reports here") {
                            SSwitch(isOn: Binding(get: { members.contains(bot.id) }, set: { toggle(bot.id, $0) }),
                                    label: "\(bot.name) posts its reports here")
                                .disabled(busy)
                        }
                    }
                }
            }
            if let error {
                Text(verbatim: error).font(SFont.ui(12.5)).foregroundStyle(T3.removed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let tid = room?.threadId, room?.enabled == true {
                    SButton("Open team room") {
                        onDone()
                        Task { await store.loadThread(tid) }
                    }
                }
                Spacer()
                SButton("Done", prominent: true) { onDone() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .task {
            await BotRoomState.shared.refresh(store)
            loaded = true
        }
    }

    private var members: [String] { room?.members ?? [] }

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
