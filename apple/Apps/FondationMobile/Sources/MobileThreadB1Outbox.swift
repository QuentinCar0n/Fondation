import FondationKit
import SwiftUI

// [threads-B1] T3 thread outbox (state/use-thread-outbox.ts, thread-outbox-storage.ts,
// pending-thread-feed.ts): a message sent into an existing thread while the environment does not
// answer stays on this device. The feed shows it as the user's message with "Pending" in place of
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
}

@MainActor @Observable
final class MobileThreadOutbox {
    static let shared = MobileThreadOutbox()
    private(set) var messages: [MobileThreadOutboxMessage] = []
    private(set) var flushing = false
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

    func enqueue(threadId: String, text: String, provider: String?, model: String?, runtimeMode: String) {
        messages.append(MobileThreadOutboxMessage(id: "msg_\(UUID().uuidString.prefix(12))", threadId: threadId, text: text,
                                                  createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                                                  provider: provider, model: model, runtimeMode: runtimeMode))
        persist()
    }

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
            await store.sendTurn(text: m.text, threadId: m.threadId, provider: m.provider, modelId: m.model,
                                 runtimeMode: m.runtimeMode ?? "auto")
            if store.lastSendTurnStatus == 0 { return } // still unreachable: keep it for the next try
            if let refusal = store.sendTurnFailure { rejected[m.threadId] = (m.text, refusal) }
            messages.removeAll { $0.id == m.id }
            persist()
        }
    }
}

/// The thread's waiting messages, as the user's own messages marked "Pending".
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
        VStack(alignment: .trailing, spacing: 4) {
            Text(m.text)
                .font(.system(size: 16)).foregroundStyle(T3M.fg)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(T3.hex(0x262626), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .opacity(0.76)
            HStack(spacing: 6) {
                Text("Pending").font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(T3M.muted)
                Button { onEdit(m) } label: {
                    Image(systemName: "pencil").font(.system(size: 14)).foregroundStyle(T3M.muted).frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit pending message")
            }
        }
        .accessibilityElement(children: .contain)
    }
}
