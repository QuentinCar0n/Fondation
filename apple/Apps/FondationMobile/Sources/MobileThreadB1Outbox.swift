import FondationKit
import SwiftUI

// [threads-B1] Thread outbox (state/use-thread-outbox.ts, thread-outbox-storage.ts,
// pending-thread-feed.ts): a message sent into an existing thread while the environment does not
// answer stays on this device. The feed shows it as the user's message with "Will send when connected" in place of
// its time and a pencil "Edit pending message" (the text returns to the composer and leaves the
// outbox). It sends as soon as the environment answers again. While a thread holds such a message,
// "Continue on another machine" says "A message is still waiting to send from this device. Send or
// discard it first." and refuses the move (ThreadHandoffSheet.tsx outboxWaiting).
// Every message the user sends into a thread goes through here (design review IOS-2), so each
// bubble has one visible state, like Messages (MessageSendState, FondationKit): "Sending…" after
// 0.6 s on a slow network, "Will send when connected" while queued, "Not sent · Tap to retry" in red
// when the host failed (Retry, Edit, Delete). A delivered message leaves this list and shows in the
// thread with its time. A refusal for good still goes back to the composer with "Message not sent".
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
    /// nil in entries saved before send states: queued.
    var state: MessageSendState?
    /// Why the last try failed, for VoiceOver and the bubble's menu.
    var failure: String?
    /// Files of a failed send, sent again on Retry.
    var attachments: [AssetRef]?
    var effort: String?
    var thinking: Bool?
    var fastMode: Bool?
    var agent: String?
    var selects: [String: String]?

    var sendState: MessageSendState { state ?? .queued }
}

/// Turn options kept with a message so a retry sends it the same way.
typealias MobileOutboxTurnOptions = (effort: String?, thinking: Bool?, fastMode: Bool?, agent: String?, selects: [String: String]?)

@MainActor @Observable
final class MobileThreadOutbox {
    static let shared = MobileThreadOutbox()
    private(set) var messages: [MobileThreadOutboxMessage] = []
    private(set) var flushing = false
    /// Message being sent right now by the queue (its row says "Sending…").
    private(set) var sendingId: String?
    /// When each direct send started (not saved): "Sending…" shows after `MessageSendState.sendingLabelDelay`.
    private(set) var sendingSince: [String: Date] = [:]
    /// Text of a message the host refused, per thread: it returns to that thread's composer.
    var rejected: [String: (text: String, reason: String)] = [:]
    private let storeKey = "fondation.mobile.threadOutbox"

    init() {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let list = try? JSONDecoder().decode([MobileThreadOutboxMessage].self, from: data) {
            // A send cut by the app quitting: queued again (same run id and key, so it runs once);
            // with files it waits for Retry.
            messages = list.map { m in
                var m = m
                if m.sendState == .sending { m.state = (m.attachments ?? []).isEmpty ? .queued : .failed }
                return m
            }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(messages) { UserDefaults.standard.set(data, forKey: storeKey) }
    }

    func messages(for threadId: String) -> [MobileThreadOutboxMessage] {
        messages.filter { $0.threadId == threadId }.sorted { $0.createdAtMs < $1.createdAtMs }
    }

    func has(_ threadId: String) -> Bool { messages.contains { $0.threadId == threadId } }

    /// True while a message waits for the connection (the thread screen keeps flushing then).
    var hasQueued: Bool { messages.contains { $0.sendState == .queued } }

    /// `runId` and `idempotencyKey`: those of a send that got no answer, so its retry cannot run twice.
    func enqueue(threadId: String, text: String, provider: String?, model: String?, runtimeMode: String,
                 runId: String? = nil, idempotencyKey: String? = nil) {
        messages.append(MobileThreadOutboxMessage(id: Self.newMessageId(), threadId: threadId, text: text,
                                                  createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                                                  provider: provider, model: model, runtimeMode: runtimeMode,
                                                  runId: runId ?? Self.newRunId(),
                                                  idempotencyKey: idempotencyKey ?? Self.newIdempotencyKey(),
                                                  state: .queued))
        persist()
    }

    static func newRunId() -> String { "run_\(UUID().uuidString.prefix(8).lowercased())" }
    static func newIdempotencyKey() -> String { "k_\(UUID().uuidString)" }
    private static func newMessageId() -> String { "msg_\(UUID().uuidString.prefix(12))" }

    /// "Edit pending message": the message leaves the outbox; the caller puts its text back in the composer.
    func take(_ id: String) -> MobileThreadOutboxMessage? {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return nil }
        let m = messages.remove(at: i)
        sendingSince[id] = nil
        persist()
        return m
    }

    // MARK: Direct send (online)

    /// Sends a message now, with a bubble that shows its state until the host takes it. Returns the
    /// outcome: `.refuse` means the caller gives the text back and shows the refusal.
    @discardableResult
    func send(store: FondationStoreViewModel, threadId: String, text: String, attachments: [AssetRef],
              provider: String?, model: String?, runtimeMode: String, options: MobileOutboxTurnOptions,
              runId: String, idempotencyKey: String) async -> MessageSendState.Outcome {
        let m = MobileThreadOutboxMessage(id: Self.newMessageId(), threadId: threadId, text: text,
                                          createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                                          provider: provider, model: model, runtimeMode: runtimeMode,
                                          runId: runId, idempotencyKey: idempotencyKey, state: .sending,
                                          attachments: attachments.isEmpty ? nil : attachments,
                                          effort: options.effort, thinking: options.thinking, fastMode: options.fastMode,
                                          agent: options.agent, selects: options.selects)
        messages.append(m)
        persist()
        return await perform(m, store: store)
    }

    /// "Retry" on a failed bubble: same run id and key, same options and files.
    func retry(_ id: String, store: FondationStoreViewModel) async {
        guard let m = messages.first(where: { $0.id == id }), m.sendState == .failed else { return }
        await perform(m, store: store)
    }

    @discardableResult
    private func perform(_ m: MobileThreadOutboxMessage, store: FondationStoreViewModel) async -> MessageSendState.Outcome {
        update(m.id) { $0.state = .sending; $0.failure = nil }
        sendingSince[m.id] = Date()
        let files = m.attachments ?? []
        await store.sendTurn(text: m.text, threadId: m.threadId, attachments: files, provider: m.provider, modelId: m.model,
                             runtimeMode: m.runtimeMode ?? "auto", effort: m.effort, thinking: m.thinking, fastMode: m.fastMode,
                             agent: m.agent, selects: m.selects, runId: m.runId, idempotencyKey: m.idempotencyKey)
        sendingSince[m.id] = nil
        let outcome = MessageSendState.outcome(status: store.lastSendTurnStatus, hasAttachments: !files.isEmpty)
        if let next = MessageSendState.after(outcome) {
            update(m.id) { $0.state = next; $0.failure = next == .failed ? store.sendTurnFailure : nil }
            if next == .failed { Haptics.play(.failure) }
        } else {
            withAnimation(.easeOut(duration: 0.18)) { messages.removeAll { $0.id == m.id } }
            persist()
        }
        return outcome
    }

    private func update(_ id: String, _ change: (inout MobileThreadOutboxMessage) -> Void) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(.easeOut(duration: 0.18)) { change(&messages[i]) }
        persist()
    }

    // MARK: Queue (offline)

    private static var held: Bool {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "FONDATION_TEST_OUTBOX_HOLD") == "1"
        #else
        return false
        #endif
    }

    /// Sends every queued message in order once the environment answers. Failed and in-flight
    /// messages are left alone. `only`: messages of these chats, for a caller that has no chat open and
    /// must not send to another Mac what was written for this one.
    func flush(store: FondationStoreViewModel, only chats: Set<String>? = nil) async {
        guard store.isConnected, !flushing, hasQueued, !Self.held else { return }
        flushing = true
        defer { flushing = false }
        for m in messages.filter({ $0.sendState == .queued && chats?.contains($0.threadId) != false }).sorted(by: { $0.createdAtMs < $1.createdAtMs }) {
            guard store.isConnected else { return }
            guard messages.contains(where: { $0.id == m.id && $0.sendState == .queued }) else { continue } // canceled meanwhile
            sendingId = m.id
            await store.sendTurn(text: m.text, threadId: m.threadId, provider: m.provider, modelId: m.model,
                                 runtimeMode: m.runtimeMode ?? "auto", effort: m.effort, thinking: m.thinking, fastMode: m.fastMode,
                                 agent: m.agent, selects: m.selects, runId: m.runId, idempotencyKey: m.idempotencyKey)
            sendingId = nil
            // Kept until a 2xx (same run id and key on the next try). A refusal for good returns to the
            // thread's composer. `sendTurn` resets its result first, steer included (D5).
            switch OutboxSendOutcome.of(status: store.lastSendTurnStatus) {
            case .retryLater: return // unreachable or busy: keep it (and those after it, in order)
            case .refused: rejected[m.threadId] = (m.text, store.sendTurnFailure ?? "An error occurred.")
            case .sent: break
            }
            withAnimation(.easeOut(duration: 0.18)) { messages.removeAll { $0.id == m.id } }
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
            if !hasQueued { return }
            try? await Task.sleep(for: .seconds(Self.retryEvery))
        }
    }
}
