import FondationKit
import SwiftUI

// [threads-B1] T3 thread outbox (state/use-thread-outbox.ts, thread-outbox-storage.ts,
// pending-thread-feed.ts): a message sent into an existing thread while the environment does not
// answer stays on this device. The feed shows it as the user's message with "Will send when connected" in place of
// its time and a pencil "Edit pending message" (the text returns to the composer and leaves the
// outbox). It sends as soon as the environment answers again. While a thread holds such a message,
// "Continue on another machine" says "A message is still waiting to send from this device. Send or
// discard it first." and refuses the move (ThreadHandoffSheet.tsx outboxWaiting).
// Test hook (DEBUG): FONDATION_TEST_OUTBOX_HOLD=1 keeps the outbox from sending.

struct MobileThreadOutboxMessage: Codable, Identifiable, Equatable {
    let id: String
    let threadId: String
    var text: String
    let createdAtMs: Int64
    var provider: String?
    var model: String?
    var runtimeMode: String?
    /// Same run id and idempotency key on every try: the daemon runs the message once even when
    /// a send went through but its answer was lost (command receipts in fondation-store).
    var runId: String?
    var idempotencyKey: String?
}

@MainActor @Observable
final class MobileThreadOutbox {
    static let shared = MobileThreadOutbox()
    private(set) var messages: [MobileThreadOutboxMessage] = []
    private(set) var flushing = false
    /// Message being sent right now (its row says "Sending…").
    private(set) var sendingId: String?
    /// Text of a message the host refused, per thread: it returns to that thread's composer.
    var rejected: [String: (text: String, reason: String)] = [:]
    private let storeKey = "fondation.mobile.threadOutbox"

    init() {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let list = try? JSONDecoder().decode([MobileThreadOutboxMessage].self, from: data) { messages = list }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(messages) { UserDefaults.standard.set(data, forKey: storeKey) }
    }

    func messages(for threadId: String) -> [MobileThreadOutboxMessage] {
        messages.filter { $0.threadId == threadId }.sorted { $0.createdAtMs < $1.createdAtMs }
    }

    func has(_ threadId: String) -> Bool { messages.contains { $0.threadId == threadId } }

    /// `runId` and `idempotencyKey`: those of a send that got no answer, so its retry cannot run twice.
    func enqueue(threadId: String, text: String, provider: String?, model: String?, runtimeMode: String,
                 runId: String? = nil, idempotencyKey: String? = nil) {
        messages.append(MobileThreadOutboxMessage(id: "msg_\(UUID().uuidString.prefix(12))", threadId: threadId, text: text,
                                                  createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                                                  provider: provider, model: model, runtimeMode: runtimeMode,
                                                  runId: runId ?? Self.newRunId(),
                                                  idempotencyKey: idempotencyKey ?? Self.newIdempotencyKey()))
        persist()
    }

    static func newRunId() -> String { "run_\(UUID().uuidString.prefix(8).lowercased())" }
    static func newIdempotencyKey() -> String { "k_\(UUID().uuidString)" }

    /// "Edit pending message": the message leaves the outbox; the caller puts its text back in the composer.
    func take(_ id: String) -> MobileThreadOutboxMessage? {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return nil }
        let m = messages.remove(at: i)
        persist()
        return m
    }

    private static var held: Bool {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "FONDATION_TEST_OUTBOX_HOLD") == "1"
        #else
        return false
        #endif
    }

    /// Sends every waiting message in order once the environment answers.
    func flush(store: FondationStoreViewModel) async {
        guard store.isConnected, !flushing, !messages.isEmpty, !Self.held else { return }
        flushing = true
        defer { flushing = false }
        for m in messages.sorted(by: { $0.createdAtMs < $1.createdAtMs }) {
            guard store.isConnected else { return }
            guard messages.contains(where: { $0.id == m.id }) else { continue } // canceled meanwhile
            sendingId = m.id
            await store.sendTurn(text: m.text, threadId: m.threadId, provider: m.provider, modelId: m.model,
                                 runtimeMode: m.runtimeMode ?? "auto", runId: m.runId, idempotencyKey: m.idempotencyKey)
            sendingId = nil
            // Kept until a 2xx (same run id and key on the next try). A refusal for good returns to the
            // thread's composer. `sendTurn` resets its result first, steer included (D5).
            switch OutboxSendOutcome.of(status: store.lastSendTurnStatus) {
            case .retryLater: return // unreachable or busy: keep it (and those after it, in order)
            case .refused: rejected[m.threadId] = (m.text, store.sendTurnFailure ?? "An error occurred.")
            case .sent: break
            }
            messages.removeAll { $0.id == m.id }
            persist()
        }
    }

    /// Seconds between two tries while messages wait (D10).
    static let retryEvery: Double = 5

    /// Flushes now, then again every `retryEvery` s while messages wait: a flush that ran only when
    /// `isConnected` changed left messages on "Will send when connected" while connected. `afterPass`
    /// runs after each try (the thread screen takes back its refused text there).
    func keepFlushing(store: FondationStoreViewModel, afterPass: () -> Void) async {
        while !Task.isCancelled {
            await flush(store: store)
            afterPass()
            if messages.isEmpty { return }
            try? await Task.sleep(for: .seconds(Self.retryEvery))
        }
    }
}

/// The thread's waiting messages, as the user's own messages marked "Will send when connected" (cancelable).
struct MobileThreadOutboxRows: View {
    let threadId: String
    let onEdit: (MobileThreadOutboxMessage) -> Void
    private var outbox = MobileThreadOutbox.shared

    init(threadId: String, onEdit: @escaping (MobileThreadOutboxMessage) -> Void) {
        self.threadId = threadId
        self.onEdit = onEdit
    }

    var body: some View {
        let list = outbox.messages(for: threadId)
        if !list.isEmpty {
            VStack(alignment: .trailing, spacing: 10) {
                ForEach(list) { m in row(m) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.bottom, 8)
        }
    }

    private func row(_ m: MobileThreadOutboxMessage) -> some View {
        let sending = outbox.sendingId == m.id
        return VStack(alignment: .trailing, spacing: 4) {
            Text(m.text)
                .font(.scaled(16)).foregroundStyle(T3M.fg)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(T3.hex(0x262626), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(T3M.muted.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                .opacity(0.76)
            HStack(spacing: 4) {
                Image(systemName: sending ? "arrow.up.circle" : "clock")
                    .font(.scaled(11, weight: .medium)).foregroundStyle(T3M.muted)
                Text(sending ? "Sending…" : "Will send when connected")
                    .font(.scaled(12, weight: .medium)).foregroundStyle(T3M.muted)
                    .contentTransition(.opacity)
                if !sending {
                    Button { onEdit(m) } label: {
                        Image(systemName: "pencil").font(.scaled(13)).foregroundStyle(T3M.muted).frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit pending message")
                    Button { withAnimation(MobileMotion.snappy) { _ = outbox.take(m.id) } } label: {
                        Image(systemName: "xmark.circle").font(.scaled(13)).foregroundStyle(T3M.muted).frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel pending message")
                }
            }
        }
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .accessibilityElement(children: .contain)
    }
}
