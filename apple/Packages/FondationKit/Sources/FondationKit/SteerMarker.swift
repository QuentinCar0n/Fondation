import SwiftUI

// How a message sent during a running turn reached the agent (#11): one short line under it.
//
// SteerMarker           under a steered message: "Steered", and "Also run after this turn" while the
//                       turn runs (the agent has read it, so the switch queues a copy).
// SentFromQueueMarker   under a message the daemon queued, once its own turn has started: "Queued".
// QueuedFollowUpLabel   on a message still in the queue: "Queued: <reason>", next to Send now.
//
// iPhone (minimal thread, 2026-12-19): once nothing is left to switch or to wait for, the line is a
// bare glyph. VoiceOver and the help keep the words and the reason.

/// What the line under a message shows.
struct FollowUpLine: Equatable {
    /// Nil: the bare glyph.
    var text: String?
    /// The one-tap switch is offered.
    var canSwitch = false

    /// `live`: the message's turn runs now. `compact`: iPhone and iPad.
    /// `undelivered`: the agent never got it, the daemon queued it (its "Send now" is in the queue).
    /// `missed`: the same once its copy has left the queue.
    static func steered(_ record: FollowUpRecord?, unread: Bool, undelivered: Bool = false, missed: Bool = false, live: Bool,
                        compact: Bool) -> FollowUpLine {
        if undelivered || missed && live && record?.alsoQueued == true { return FollowUpLine(text: "Not read, queued") }
        // Its copy was removed while the turn still runs: one tap puts it in the queue again.
        if missed { return FollowUpLine(text: "Not read", canSwitch: live && record != nil) }
        let text = record?.alsoQueued == true ? "Steered, also queued" : unread ? "Steered · waiting to be read" : "Steered"
        guard let record, live else { return FollowUpLine(text: compact ? (unread ? "Waiting to be read" : nil) : text) }
        return FollowUpLine(text: text, canSwitch: !record.alsoQueued)
    }

    /// Nil: no line. A message the person queued needs none.
    static func sentFromQueue(_ record: FollowUpRecord?, live: Bool, compact: Bool) -> FollowUpLine? {
        guard let record, !record.isSteer, record.decidedBy != "user" else { return nil }
        return FollowUpLine(text: compact && !live ? nil : "Queued")
    }
}

/// Glyph and words of the line, in secondary text.
private struct FollowUpLineLabel: View {
    let symbol: String
    let text: String?
    let spoken: String
    let help: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).glyphFont(10)
            if let text { Text(text) }
        }
        .textFont(12)
        .foregroundStyle(.secondary)
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityValue(help == spoken ? "" : help)
    }
}

/// Line under a steered message.
struct SteerMarker: View {
    let unread: Bool
    var threadId: String = ""
    var text: String = ""
    /// The turn that read the message still runs.
    var live = false
    @Environment(\.timelineStore) private var store
    @State private var labels = FollowUpLabels.shared
    @State private var switching = false

    private var record: FollowUpRecord? { threadId.isEmpty ? nil : labels.steer(thread: threadId, text: text) }
    private var undelivered: Bool { record.map { labels.undelivered[threadId]?.contains($0.clientMsgId) == true } ?? false }
    private var missed: Bool { !undelivered && record.map { $0.undelivered || labels.unread[threadId]?.contains($0.clientMsgId) == true } ?? false }
    /// Changes when a message enters or leaves the queue, from any device. Read only while it matters.
    private var queuedTurns: Int? {
        live ? store?.shell?.activeThreads.first { $0.id == threadId }.map { Int($0.queuedTurns ?? 0) } : nil
    }

    var body: some View {
        #if os(iOS)
        let line = FollowUpLine.steered(record, unread: unread, undelivered: undelivered, missed: missed, live: live, compact: true)
        #else
        let line = FollowUpLine.steered(record, unread: unread, undelivered: undelivered, missed: missed, live: live, compact: false)
        #endif
        Group {
            if line.canSwitch, let record, let switcher = labels.switcher {
                // One line; the button goes under the words when large text leaves no room.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { label(line); switchButton(record, switcher) }
                    VStack(alignment: .trailing, spacing: 6) { label(line); switchButton(record, switcher) }
                }
            } else {
                label(line)
            }
        }
        .padding(.trailing, 4)
        .task(id: queuedTurns) {
            guard queuedTurns != nil else { return }
            await store?.refreshFollowUps(threadId: threadId)
        }
    }

    private func label(_ line: FollowUpLine) -> some View {
        FollowUpLineLabel(symbol: "arrow.turn.down.right", text: line.text,
                          spoken: undelivered ? "Not read, queued" : missed ? "Not read" : unread ? "Steered · waiting to be read" : "Steered", help: help)
            .accessibilityIdentifier("fd.followup.steered")
    }

    private var help: String {
        if undelivered { return "The agent could not read this. It waits in the queue." }
        if missed { return "The agent could not read this. Its copy left the queue." }
        if let record { return record.alsoQueued ? "\(record.help). Also queued to run after this turn." : record.help }
        return unread ? "Waiting for the agent to read this. It reads steers between steps, after a running command finishes."
            : "Steered the active turn"
    }

    private func switchButton(_ record: FollowUpRecord, _ switcher: @escaping (String, String) async -> Void) -> some View {
        Button {
            switching = true
            Task {
                await switcher(threadId, record.clientMsgId)
                switching = false
            }
        } label: {
            Text("Also run after this turn")
                .textFont(12, weight: .medium)
                .foregroundStyle(.primary)
                // A larger target than the line, without a taller line.
                .padding(.vertical, 12)
                .contentShape(Rectangle())
                .padding(.vertical, -12)
        }
        .buttonStyle(.plain)
        .disabled(switching)
        .opacity(switching ? 0.4 : 1)
        .accessibilityIdentifier("fd.followup.switch")
    }
}

/// Line under a message the daemon held in the queue, once its own turn has started.
struct SentFromQueueMarker: View {
    let threadId: String
    let runId: String
    var live = false
    @State private var labels = FollowUpLabels.shared

    var body: some View {
        let record = labels.queued(thread: threadId, runId: runId)
        #if os(iOS)
        let line = FollowUpLine.sentFromQueue(record, live: live, compact: true)
        #else
        let line = FollowUpLine.sentFromQueue(record, live: live, compact: false)
        #endif
        if let line, let record {
            FollowUpLineLabel(symbol: "text.line.last.and.arrowtriangle.forward", text: line.text, spoken: "Queued", help: record.help)
                .padding(.trailing, 4)
                .accessibilityIdentifier("fd.followup.sentFromQueue")
        }
    }
}

/// Petite ligne sur un message en file que le daemon a mis en file lui-même (#11) : « Queued: <raison> ».
/// Rien quand l'utilisateur l'a choisi. La bascule est le « Send now » de la file.
/// A message that "Send now" cannot take says why in its place.
public struct QueuedFollowUpLabel: View {
    let threadId: String
    let runId: String
    let blocked: String?
    /// Said when nothing else is.
    let otherwise: String?
    @State private var labels = FollowUpLabels.shared

    public init(threadId: String, runId: String, blocked: String? = nil, otherwise: String? = nil) {
        self.threadId = threadId
        self.runId = runId
        self.blocked = blocked
        self.otherwise = otherwise
    }

    static func text(record: FollowUpRecord?, blocked: String?, otherwise: String?) -> String? {
        if let words = QueuedTurnDTO.blockedText(blocked) { return words }
        if let record, record.decidedBy != "user" { return record.help }
        return otherwise
    }

    public var body: some View {
        if let text = Self.text(record: labels.queued(thread: threadId, runId: runId), blocked: blocked, otherwise: otherwise) {
            Text(text)
                .textFont(11)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(blocked == nil ? "Send now to steer the running turn with it instead." : text)
                .accessibilityIdentifier("fd.followup.queued")
        }
    }
}
