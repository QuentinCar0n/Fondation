import SwiftUI

/// Marqueur sous un message steer (E0) : icône + "Steered" (ou "· waiting to be read"), 12 px muted.
/// Quand le daemon a décidé du message (#11), l'infobulle dit pourquoi et le marqueur ouvre la
/// bascule « Also run after this turn » : l'agent l'a déjà lu, une copie part en file.
struct SteerMarker: View {
    let unread: Bool
    var threadId: String = ""
    var text: String = ""
    @State private var labels = FollowUpLabels.shared

    private var record: FollowUpRecord? { threadId.isEmpty ? nil : labels.steer(thread: threadId, text: text) }

    var body: some View {
        if let record, !record.alsoQueued, let switcher = labels.switcher {
            Menu {
                Section(record.help) {
                    Button {
                        Task { await switcher(threadId, record.clientMsgId) }
                    } label: {
                        Label("Also run after this turn", systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                }
            } label: {
                marker(help: record.help)
            }
            .menuIndicator(.hidden)
            .fixedSize()
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .accessibilityHint("Also run after this turn")
            .accessibilityIdentifier("fd.followup.steered")
        } else {
            marker(help: record.map { $0.alsoQueued ? "\($0.help). Also queued to run after this turn." : $0.help })
        }
    }

    private func marker(help: String?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right").font(.system(size: 10))
            #if os(iOS)
            // iPhone (minimal thread, 2026-12-19): a read steer is a bare arrow; words only while
            // the agent has not read it yet. VoiceOver keeps the full label.
            if unread { Text("Waiting to be read") }
            #else
            Text(unread ? "Steered · waiting to be read" : "Steered")
            #endif
            if record?.alsoQueued == true {
                Image(systemName: "text.line.last.and.arrowtriangle.forward").font(.system(size: 10))
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.trailing, 4)
        .help(help ?? (unread ? "Waiting for the agent to read this. It reads steers between steps, after a running command finishes." : "Steered the active turn"))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(unread ? "Steered · waiting to be read" : "Steered")
        .accessibilityValue(help ?? "")
    }
}

/// Petite ligne sur un message en file que le daemon a mis en file lui-même (#11) : « Queued: <raison> ».
/// Rien quand l'utilisateur l'a choisi. La bascule est le « Send now » de la file.
public struct QueuedFollowUpLabel: View {
    let threadId: String
    let runId: String
    @State private var labels = FollowUpLabels.shared

    public init(threadId: String, runId: String) {
        self.threadId = threadId
        self.runId = runId
    }

    public var body: some View {
        if let record = labels.queued(thread: threadId, runId: runId), record.decidedBy != "user" {
            Text(record.help)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("Send now to steer the running turn with it instead.")
                .accessibilityIdentifier("fd.followup.queued")
        }
    }
}
