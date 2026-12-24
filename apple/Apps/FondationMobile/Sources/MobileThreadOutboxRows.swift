import FondationKit
import SwiftUI

/// The thread's messages still on this device, as the user's own bubbles with their send state in
/// the foot (design review IOS-2): "Sending…", "Will send when connected" (Edit, Cancel), or
/// "Not sent · Tap to retry" in red (Retry, Edit, Delete). See MessageOutbox (FondationKit).
struct MobileThreadOutboxRows: View {
    let threadId: String
    var store: FondationStoreViewModel?
    let onEdit: (MobileThreadOutboxMessage) -> Void
    private var outbox = MobileThreadOutbox.shared

    init(threadId: String, store: FondationStoreViewModel? = nil, onEdit: @escaping (MobileThreadOutboxMessage) -> Void) {
        self.threadId = threadId
        self.store = store
        self.onEdit = onEdit
    }

    var body: some View {
        let list = outbox.messages(for: threadId)
        if !list.isEmpty {
            VStack(alignment: .trailing, spacing: 10) {
                ForEach(list) { m in
                    MobileOutboxBubble(message: m, store: store, showsText: !onPage(m), queueSending: outbox.isSending(m.id),
                                       sendingSince: outbox.sendingSince[m.id],
                                       onRetry: store.map { s in { Task { await outbox.retry(m.id, host: s) } } },
                                       onEdit: { onEdit(m) },
                                       onDelete: {
                                           if let store, MobileMessageSend.closeUncreated(m, store: store, edit: false) { return }
                                           withAnimation(MobileMotion.snappy) { _ = outbox.take(m.id) }
                                       })
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.bottom, 8)
        }
    }

    /// The conversation already shows this message: the first one of a chat, on screen before the Mac has
    /// it, or one whose answer is late. Only its state is left to say.
    private func onPage(_ m: MobileThreadOutboxMessage) -> Bool {
        guard let page = store?.currentPage, page.thread.id == threadId else { return false }
        return page.items.suffix(12).contains { $0.kind.type == "user_message" && $0.runId == m.runId }
    }
}

private struct MobileOutboxBubble: View {
    let message: MobileThreadOutboxMessage
    let store: FondationStoreViewModel?
    let showsText: Bool
    /// The queue is sending it right now.
    let queueSending: Bool
    let sendingSince: Date?
    let onRetry: (() -> Void)?
    let onEdit: () -> Void
    let onDelete: () -> Void
    /// A direct send stays invisible for its first 0.6 s, so a fast send never flickers.
    @State private var shown: Bool

    init(message: MobileThreadOutboxMessage, store: FondationStoreViewModel?, showsText: Bool, queueSending: Bool, sendingSince: Date?, onRetry: (() -> Void)?,
         onEdit: @escaping () -> Void, onDelete: @escaping () -> Void) {
        self.message = message
        self.store = store
        self.showsText = showsText
        self.queueSending = queueSending
        self.sendingSince = sendingSince
        self.onRetry = onRetry
        self.onEdit = onEdit
        self.onDelete = onDelete
        let since = sendingSince ?? Date()
        _shown = State(initialValue: message.sendState != .sending || MessageSendState.showsSending(since: since, now: Date()))
    }

    private var state: MessageSendState { queueSending ? .sending : message.sendState }
    /// The words, and the artifact they are about: never the line the agent reads (#31).
    private var split: (reference: ArtifactReference?, rest: String) { ArtifactReference.extract(message.text) }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) { // not a Group: with nothing in it yet, its task never ran and the row never came (#16)
            if shown {
                Group { if state == .failed { failedRow } else { row } }
                    .accessibilityIdentifier("fd.message.outbox")
                    .accessibilityValue(state.rawValue)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .task(id: message.sendState) {
            guard message.sendState == .sending, !shown else { shown = true; return }
            let elapsed = Date().timeIntervalSince(sendingSince ?? Date())
            try? await Task.sleep(for: .seconds(max(0, MessageSendState.sendingLabelDelay - elapsed)))
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.18)) { shown = true } }
        }
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    // MARK: Bubble

    private func bubble(dashed: Bool, opacity: Double) -> some View {
        let split = split
        return VStack(alignment: .leading, spacing: 6) {
            if let files = message.filesLine {
                Label(files, systemImage: "paperclip")
                    .textFont(13).foregroundStyle(MStyle.muted).lineLimit(1).truncationMode(.middle)
            }
            if !split.rest.isEmpty { Text(split.rest).textFont(16).foregroundStyle(MStyle.fg) }
            if let artifact = split.reference { ArtifactReferenceChip(reference: artifact, store: store) }
        }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(MStyle.chipStrong, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                if dashed {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(MStyle.mutedDecor.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
            }
            .opacity(opacity)
    }

    private func foot(_ text: String, color: Color = MStyle.muted) -> some View {
        Text(text)
            .textFont(11, weight: .medium).foregroundStyle(color)
            .contentTransition(.opacity)
    }

    /// The row floats over the conversation: without a shape of its own the button left the touch,
    /// even on the thin mark, to the scroll view under it. The 44 pt square takes it, 30 pt of them count for the row.
    private func footButton(_ mark: String, _ name: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: mark).glyphFont(13).foregroundStyle(MStyle.muted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .padding(.vertical, -7)
    }

    /// Sending and queued.
    private var row: some View {
        let sending = state == .sending
        return VStack(alignment: .trailing, spacing: 4) {
            if showsText { bubble(dashed: !sending, opacity: sending ? 0.7 : 0.76) }
            HStack(spacing: 4) {
                if sending {
                    ProgressView().controlSize(.mini).scaleEffect(0.8).frame(width: 10, height: 10)
                } else {
                    Image(systemName: "clock").glyphFont(11, weight: .medium).foregroundStyle(MStyle.muted)
                }
                foot(state.footnote)
                if !sending {
                    HStack(spacing: 0) {
                        footButton("pencil", "Edit pending message", onEdit)
                        footButton("xmark.circle", "Cancel pending message", onDelete)
                    }
                    .padding(.trailing, -7) // the mark stays under the end of the bubble
                }
            }
            .frame(minHeight: sending ? 18 : 30)
        }
        .accessibilityElement(children: .contain)
    }

    /// Failed: red mark at the bubble's right; a tap offers Retry, Edit and Delete.
    private var failedRow: some View {
        Menu {
            if let why = message.failure { Section(why) {} }
            if let onRetry {
                Button { Haptics.play(.send); onRetry() } label: { Label("Retry", systemImage: "arrow.clockwise") }
            }
            Button(action: onEdit) { Label("Edit", systemImage: "pencil") }
            Button(role: .destructive, action: onDelete) { Label("Delete", systemImage: "trash") }
        } label: {
            VStack(alignment: .trailing, spacing: 4) {
                HStack(alignment: .center, spacing: 8) {
                    if showsText { bubble(dashed: false, opacity: 1).allowsHitTesting(false) } // the tap is for the menu
                    Image(systemName: "exclamationmark.circle.fill")
                        .glyphFont(20).foregroundStyle(MStyle.danger)
                        .symbolRenderingMode(.hierarchical)
                }
                foot(MessageSendState.failed.footnote, color: MStyle.danger)
                    .padding(.trailing, 28)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Not sent: \(split.rest.isEmpty ? message.filesLine ?? split.reference?.title ?? "" : split.rest)")
        .accessibilityHint("Shows Retry, Edit and Delete")
    }
}
