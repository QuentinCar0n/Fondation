import FondationKit
import SwiftUI

/// The last message that waits, above the composer (#11): its words, why it waits, and "Send now" in one
/// tap, as on the Mac. The pill opens the others; a tap on the words opens the queue too.
struct MobileQueuedRow: View {
    let store: FondationStoreViewModel
    let threadId: String
    let count: Int
    let onOpen: () -> Void
    @State private var queue: TurnQueueDTO?
    @State private var sending = false

    private var last: QueuedTurnDTO? { queue?.queued.last }
    private var state: RunStateDTO? { store.shell?.activeThreads.first { $0.id == threadId }?.runState }

    var body: some View {
        VStack(spacing: 8) {
            if count > 1 || last == nil { MobileQueuePill(count: count, onOpen: onOpen) }
            if let last { row(last) }
        }
        .padding(.bottom, 8)
        // Read again when a message enters or leaves the queue, from any device, and when the turn becomes
        // ready to read one.
        .task(id: "\(count) \(state?.kind ?? "") \(state?.runId ?? "")") { queue = await store.loadTurnQueue(threadId: threadId) ?? queue }
    }

    private func row(_ run: QueuedTurnDTO) -> some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(MobileThreadQueueSheet.title(run)).textFont(14).foregroundStyle(MStyle.fg).lineLimit(1)
                    QueuedFollowUpLabel(threadId: threadId, runId: run.runId, blocked: run.sendNowBlocked, otherwise: queue?.isHeld == true ? "Queue paused" : "Queued")
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens queued messages to send now, edit, or remove")
            .accessibilityIdentifier("fd.queue.open")
            if queue?.canSendNow == true || queue?.canPromoteToSteer == true, run.sendNowBlocked == nil {
                Button { send(run) } label: {
                    Text("Send now").textFont(14, weight: .medium).foregroundStyle(MStyle.fg)
                        .padding(.horizontal, 14).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(sending)
                .opacity(sending ? 0.4 : 1)
                .accessibilityIdentifier("fd.queue.sendNow")
            }
        }
        .padding(.leading, 16).padding(.trailing, 4).padding(.vertical, 4)
        .background(MStyle.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(MStyle.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.queue.row")
    }

    private func send(_ run: QueuedTurnDTO) {
        guard !sending else { return }
        sending = true
        Haptics.select()
        Task {
            _ = await store.sendQueuedTurnNow(threadId: threadId, runId: run.runId, reportsFailure: true)
            sending = false
            queue = await store.loadTurnQueue(threadId: threadId) ?? queue
        }
    }
}
