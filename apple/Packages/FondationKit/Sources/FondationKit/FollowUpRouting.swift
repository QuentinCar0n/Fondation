import Foundation
import Observation

// Queue or Steer decided by the daemon (#11, crates/fondation-remote/src/follow_up_api.rs).
// A message typed during a running turn goes to `POST /api/threads/{id}/followup`; the answer
// says where it went and why, shown as a small "Steered" / "Queued" label with a one-tap switch.

/// One routed message (`FollowUpRecord` in the daemon).
public struct FollowUpRecord: Codable, Sendable, Equatable, Identifiable {
    public let clientMsgId: String
    /// "steer" | "queue"
    public let mode: String
    /// "rule" | "model" | "fallback" | "user"
    public let decidedBy: String
    public let reason: String
    public let text: String
    public let atMs: Int64
    public var alsoQueued: Bool
    public var startedTurn: Bool
    /// The agent did not read this steer: the daemon put a copy in the queue.
    public var undelivered: Bool

    public var id: String { clientMsgId }
    public var isSteer: Bool { mode == "steer" }
    /// The label's help text: "Steered: about the running task".
    public var help: String { "\(isSteer ? "Steered" : "Queued"): \(reason)" }

    public init(clientMsgId: String, mode: String, decidedBy: String, reason: String, text: String,
                atMs: Int64 = 0, alsoQueued: Bool = false, startedTurn: Bool = false, undelivered: Bool = false) {
        self.clientMsgId = clientMsgId
        self.mode = mode
        self.decidedBy = decidedBy
        self.reason = reason
        self.text = text
        self.atMs = atMs
        self.alsoQueued = alsoQueued
        self.startedTurn = startedTurn
        self.undelivered = undelivered
    }

    enum CodingKeys: String, CodingKey {
        case clientMsgId = "client_msg_id", mode, decidedBy = "decided_by", reason, text
        case atMs = "at_ms", alsoQueued = "also_queued", startedTurn = "started_turn", undelivered
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clientMsgId = try c.decode(String.self, forKey: .clientMsgId)
        mode = try c.decode(String.self, forKey: .mode)
        decidedBy = try c.decodeIfPresent(String.self, forKey: .decidedBy) ?? "user"
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        atMs = try c.decodeIfPresent(Int64.self, forKey: .atMs) ?? 0
        alsoQueued = try c.decodeIfPresent(Bool.self, forKey: .alsoQueued) ?? false
        startedTurn = try c.decodeIfPresent(Bool.self, forKey: .startedTurn) ?? false
        undelivered = try c.decodeIfPresent(Bool.self, forKey: .undelivered) ?? false
    }
}

/// What the composer showed when a message was sent during a turn (`TurnChoices` in the daemon, the names of
/// `send_turn`). The message runs with it when its own turn starts. Nil is left out: the chat keeps its own.
public struct FollowUpChoices: Sendable, Equatable {
    public var provider: String?
    public var modelId: String?
    public var runtimeMode: String?
    public var interactionMode: String?
    public var effort: String?
    public var thinking: Bool?
    public var fastMode: Bool?
    public var agent: String?
    public var selects: [String: String]?

    public init(provider: String? = nil, modelId: String? = nil, runtimeMode: String? = nil, interactionMode: String? = nil,
                effort: String? = nil, thinking: Bool? = nil, fastMode: Bool? = nil, agent: String? = nil,
                selects: [String: String]? = nil) {
        self.provider = provider; self.modelId = modelId; self.runtimeMode = runtimeMode; self.interactionMode = interactionMode
        self.effort = effort; self.thinking = thinking; self.fastMode = fastMode; self.agent = agent; self.selects = selects
    }

    var json: [String: Any] {
        var o: [String: Any] = [:]
        o["provider_instance_id"] = provider
        o["model_id"] = modelId
        o["runtime_mode"] = runtimeMode
        o["interaction_mode"] = interactionMode
        o["model_options"] = TurnModelOptionsPayload.json(effort: effort, thinking: thinking, fastMode: fastMode, agent: agent, selects: selects)
        return o
    }
}

/// Shared follow-up setting values (`follow_up_mode`).
public enum FollowUpSettingValue {
    public static let auto = "auto", ask = "ask", queue = "queue", steer = "steer"
    public static let all = [auto, ask, queue, steer]

    /// Value an app imports once from its old local choice: only one the user set explicitly
    /// (the key exists) and only when the daemon has none yet. Nil: nothing to import.
    public static func migrated(daemon: String?, oldLocal: String?) -> String? {
        guard daemon == nil, let old = oldLocal, old == queue || old == steer else { return nil }
        return old
    }

    /// A daemon from before the follow-up route takes a steer or a turn, which it queues behind the running
    /// one: "Queue" chosen for this message, or in the old local setting of the app, stays a queue.
    static func queuesOnOldDaemon(_ mode: String, oldLocal: String?) -> Bool {
        mode == queue || mode == auto && oldLocal == queue
    }

    /// The old local choice of the iPhone, then of the Mac.
    static var oldLocal: String? {
        ["fondation.mobile.followUp", "pref.chat.followUpBehavior"].lazy.compactMap { UserDefaults.standard.string(forKey: $0) }.first
    }
}

/// Recent routing decisions per thread, read by the timeline labels. Separate from the store so
/// a label updates without re-rendering its row (rows are diffed by value on the Mac).
@Observable
@MainActor
public final class FollowUpLabels {
    public static let shared = FollowUpLabels()
    public private(set) var byThread: [String: [FollowUpRecord]] = [:]
    /// Set by the store: performs the switch of one message.
    @ObservationIgnored public var switcher: ((_ threadId: String, _ clientMsgId: String) async -> Void)?

    /// Steered messages the agent never got: the daemon put them in the queue (by thread).
    public private(set) var undelivered: [String: Set<String>] = [:]
    /// The same ones once their copy has left the queue: the agent did not read this line, even when it reads
    /// the copy later.
    public private(set) var unread: [String: Set<String>] = [:]

    /// The queue as last read: it is often there before the decisions.
    @ObservationIgnored private var queues: [String: [QueuedTurnDTO]] = [:]

    /// Threads whose decisions were read once this session.
    @ObservationIgnored var loaded: Set<String> = []
    /// Queued messages without a decision here, already looked up once.
    @ObservationIgnored private var asked: Set<String> = []

    /// Whether the queue holds a message sent from another device since the decisions were read. Each message
    /// counts once: a message sent by an older app has no decision at all.
    func hasNews(_ queued: [QueuedTurnDTO], thread: String) -> Bool {
        let new = queued.map(\.runId).filter { self.queued(thread: thread, runId: $0) == nil && !asked.contains($0) }
        asked.formUnion(new)
        return !new.isEmpty
    }

    public func set(_ records: [FollowUpRecord], thread: String) {
        guard byThread[thread] != records else { return }
        byThread[thread] = records
        if let queued = queues[thread] { setQueue(queued, thread: thread) }
    }

    /// Compares the steers with the thread's queue.
    func setQueue(_ queued: [QueuedTurnDTO], thread: String) {
        queues[thread] = queued
        let lost = Self.undelivered(byThread[thread] ?? [], queued: queued)
        let gone = (undelivered[thread] ?? []).subtracting(lost)
        if !gone.isEmpty { unread[thread, default: []].formUnion(gone) }
        if undelivered[thread] ?? [] != lost { undelivered[thread] = lost }
    }

    /// A steer whose copy waits in the queue although nobody queued one. The copy is found by its id, or by
    /// its text with an older daemon.
    static func undelivered(_ records: [FollowUpRecord], queued: [QueuedTurnDTO]) -> Set<String> {
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let texts = Set(queued.map { trimmed($0.text) }), ids = Set(queued.map(\.runId))
        return Set(records.filter {
            $0.isSteer && (ids.contains("str_\($0.clientMsgId)_unread") || !$0.alsoQueued && texts.contains(trimmed($0.text)))
        }.map(\.clientMsgId))
    }

    public func upsert(_ record: FollowUpRecord, thread: String) {
        var list = byThread[thread] ?? []
        list.removeAll { $0.clientMsgId == record.clientMsgId }
        list.append(record)
        byThread[thread] = list
    }

    /// Decision of the steered message with this text (a steer row carries no client id): the
    /// newest one wins.
    public func steer(thread: String, text: String) -> FollowUpRecord? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return byThread[thread]?.last { $0.isSteer && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == t }
    }

    /// Decision of a queued message (its run id is the client id).
    public func queued(thread: String, runId: String) -> FollowUpRecord? {
        byThread[thread]?.last { $0.clientMsgId == runId && !$0.isSteer }
    }
}

extension FondationStoreViewModel {
    /// Sends a message typed during a running turn; the daemon steers or queues it. `mode`:
    /// "auto" (follows the shared setting), "queue", "steer" or "opposite" (Cmd+Enter).
    /// Nil with `unsupported` true: an older daemon without the route, use the old path.
    /// `clientMsgId`: the same one on every try of a message, so the daemon takes it once even when the
    /// answer to a first try was lost. `status` 0: the daemon did not answer.
    public func sendFollowUp(threadId: String, text: String, attachments: [AssetRef] = [],
                             mode: String = "auto", clientMsgId: String? = nil,
                             choices: FollowUpChoices = FollowUpChoices()) async -> (record: FollowUpRecord?, unsupported: Bool, status: Int, failure: String?) {
        let id = clientMsgId ?? "fu_\(UUID().uuidString.prefix(12).lowercased())"
        var body = choices.json
        body["client_msg_id"] = id
        body["text"] = text
        body["mode"] = mode
        body["attachments"] = attachments.map {
            ["hash_blake3": $0.hashBlake3, "filename": $0.filename, "mime": $0.mime, "size_bytes": $0.sizeBytes] as [String: Any]
        }
        let (status, data) = await postJSONWithStatus("api/threads/\(threadId)/followup", body: body)
        if status == 404 || status == 405 {
            // 404 also means an unknown thread, but the old path then reports it the same way.
            return (nil, true, status, nil)
        }
        guard (200..<300).contains(status), let rec = try? JSONDecoder().decode(FollowUpRecord.self, from: data) else {
            let failure = String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "Couldn't send the message"
            sendTurnFailure = failure
            return (nil, false, status, failure)
        }
        sendTurnFailure = nil
        if !rec.startedTurn { FollowUpLabels.shared.upsert(rec, thread: threadId) }
        installFollowUpSwitcher()
        return (rec, false, status, nil)
    }

    /// Reads the thread's recent decisions for the labels (other devices' sends included).
    @discardableResult
    public func loadFollowUps(threadId: String) async -> Bool {
        installFollowUpSwitcher()
        guard let (d, resp) = try? await daemonData(from: baseURL.appendingPathComponent("api/threads/\(threadId)/followups")),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode([FollowUpRecord].self, from: d) else { return false }
        FollowUpLabels.shared.set(list, thread: threadId)
        return true
    }

    /// Reads the decisions and the queue again, for a label on screen: another device may have
    /// switched the message, or the agent did not get it.
    func refreshFollowUps(threadId: String) async {
        await loadFollowUps(threadId: threadId)
        _ = await loadTurnQueue(threadId: threadId)
    }

    /// Reads a thread's decisions the first time it opens (sends from another device show too).
    func loadFollowUpsOnce(_ threadId: String) {
        guard FollowUpLabels.shared.loaded.insert(threadId).inserted else { return }
        Task {
            // Read again at the next refresh of the chat when this one did not work.
            if !(await loadFollowUps(threadId: threadId)) { FollowUpLabels.shared.loaded.remove(threadId) }
        }
    }

    /// The one-tap switch: Queued becomes Steered now; Steered is also queued to run after the turn.
    @discardableResult
    public func switchFollowUp(threadId: String, clientMsgId: String, reportsFailure: Bool = true) async -> Bool {
        let (status, data) = await postJSONWithStatus("api/threads/\(threadId)/followups/\(clientMsgId)/switch", body: [:])
        guard (200..<300).contains(status), let rec = try? JSONDecoder().decode(FollowUpRecord.self, from: data) else {
            guard reportsFailure else { return false }
            actionFailure = ActionFailure(title: "Couldn't switch the message",
                                          message: String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 }
                                              ?? "The daemon did not answer.",
                                          requestId: nil, canRetry: false)
            return false
        }
        FollowUpLabels.shared.upsert(rec, thread: threadId)
        await loadThread(threadId, includeDiff: false, select: false)
        return true
    }

    /// The store that last sent or loaded follow-ups performs the switch (the open environment).
    func installFollowUpSwitcher() {
        FollowUpLabels.shared.switcher = { [weak self] tid, cid in
            await self?.switchFollowUp(threadId: tid, clientMsgId: cid)
        }
    }

    /// Saves the shared setting (`follow_up_mode`).
    @discardableResult
    public func setFollowUpSetting(_ value: String) async -> Bool {
        guard var s = settings, FollowUpSettingValue.all.contains(value) else { return false }
        s.followUpMode = value
        return await saveSettingsChecked(s)
    }

    /// Imports the app's old local Queue / Steer choice into the shared setting once: only a choice
    /// the user made (the key exists) and only while the daemon has none, so the first app wins.
    public func migrateFollowUpSettingIfNeeded(oldKey: String) async {
        let done = "fondation.followUp.migrated"
        guard !UserDefaults.standard.bool(forKey: done), let s = settings else { return }
        if let value = FollowUpSettingValue.migrated(daemon: s.followUpMode,
                                                       oldLocal: UserDefaults.standard.string(forKey: oldKey)) {
            guard await setFollowUpSetting(value) else { return }
        }
        UserDefaults.standard.set(true, forKey: done)
    }

    /// The shared setting, "auto" when the daemon has none.
    public var followUpSetting: String { settings?.followUpMode ?? FollowUpSettingValue.auto }
}
