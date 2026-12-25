import SwiftUI

/// "Ask each time" in the side chat (#11): the button and the Return key open the same two choices.
struct SideChatSendQuestion: ViewModifier {
    @Binding var isPresented: Bool
    let onSend: (String) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog("Choose how to send this message", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Queue") { onSend(FollowUpSettingValue.queue) }
            Button("Steer now") { onSend(FollowUpSettingValue.steer) }
        }
    }
}

/// The messages that wait in the side chat, above its field (#11): their words, why they wait, "Send now" and
/// Remove, as in the main chat.
struct SideChatQueue: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    @State private var queue: TurnQueueDTO?
    @State private var busy: String?
    #if os(iOS)
    private static let target: CGFloat = 44
    #else
    private static let target: CGFloat = 28
    #endif

    /// What can change the queue: another side chat, a message in or out, a turn that starts or ends.
    struct Key: Equatable {
        let thread: String?
        let queued: Int
        let run: String?

        init(_ thread: ThreadSummary?) {
            self.thread = thread?.id
            queued = Int(thread?.queuedTurns ?? 0)
            run = thread.map { "\($0.runState.kind) \($0.runState.runId ?? "")" }
        }
    }

    private var thread: ThreadSummary? { store.sideChatPage?.thread }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let thread, Key(thread).queued > 0 {
                ForEach(queue?.queued ?? [], id: \.runId) { row($0, thread: thread.id) }
                Color.clear.frame(height: 2) // with the spacing, the gap above the field
            }
        }
        .task(id: Key(thread)) {
            guard let thread, Key(thread).queued > 0 else { queue = nil; return }
            queue = await store.loadTurnQueue(threadId: thread.id)
        }
    }

    private func row(_ run: QueuedTurnDTO, thread: String) -> some View {
        let words = QueuedTurnDTO.shownText(run.text)
        return HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text(words.isEmpty ? run.attachments.first?.filename ?? "Queued message" : words)
                    .textFont(13).foregroundStyle(FStyle.text(scheme)).lineLimit(1)
                QueuedFollowUpLabel(threadId: thread, runId: run.runId, blocked: run.sendNowBlocked,
                                    otherwise: queue?.isHeld == true ? "Queue paused" : "Queued")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if queue?.canSendNow == true || queue?.canPromoteToSteer == true, run.sendNowBlocked == nil {
                Button { act(run) { await store.sendQueuedTurnNow(threadId: thread, runId: run.runId, reportsFailure: true) } } label: {
                    Text("Send now").textFont(12, weight: .medium).foregroundStyle(FStyle.textStrong(scheme))
                        .padding(.horizontal, 8).frame(minHeight: Self.target).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("fd.sidechat.sendNow")
            }
            Button { act(run) { await store.removeQueuedTurn(threadId: thread, runId: run.runId) } } label: {
                Image(systemName: "xmark").glyphFont(11).foregroundStyle(FStyle.textMuted(scheme))
                    .frame(width: Self.target, height: Self.target).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove from queue")
            .accessibilityLabel("Remove queued message")
        }
        .disabled(busy != nil)
        .opacity(busy == run.runId ? 0.4 : 1)
        .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 4)
        .background(FStyle.pill(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.sidechat.queued")
    }

    private func act(_ run: QueuedTurnDTO, _ work: @escaping @MainActor () async -> Bool) {
        guard busy == nil, let id = thread?.id else { return }
        busy = run.runId
        Task {
            _ = await work()
            if store.sideChatThreadId == id { await store.loadSideChat(id) } // not when its panel closed meanwhile
            queue = await store.loadTurnQueue(threadId: id) ?? queue
            busy = nil
        }
    }
}
