import Foundation
import Observation

// File d'attente des messages d'un thread, routes du module
// crates/fondation-remote/src/turn_queue.rs : liste, retrait, édition, réordonnancement, "Send now".

public struct QueuedTurnDTO: Codable, Sendable, Equatable, Identifiable {
    public var id: String { runId }
    public let runId: String
    public let text: String
    public let attachments: [AssetRef]
    public let queuedAtMs: Int64
    /// Expéditeur quand ce n'est pas l'utilisateur.
    public let sender: QueuedSenderDTO?
    /// Why "Send now" cannot work for this message (#11), a code of the daemon. Nil: it can go.
    public let sendNowBlocked: String?

    public init(runId: String, text: String, attachments: [AssetRef] = [], queuedAtMs: Int64 = 0, sender: QueuedSenderDTO? = nil,
                sendNowBlocked: String? = nil) {
        self.sendNowBlocked = sendNowBlocked
        self.runId = runId
        self.text = text
        self.attachments = attachments
        self.queuedAtMs = queuedAtMs
        self.sender = sender
    }

    enum CodingKeys: String, CodingKey {
        case runId = "run_id"
        case text, attachments, sender
        case queuedAtMs = "queued_at_ms"
        case sendNowBlocked = "send_now_blocked"
    }
}

extension QueuedTurnDTO {
    /// The words of `sendNowBlocked`. Nil for a code this app does not know.
    static func blockedText(_ code: String?) -> String? {
        switch code {
        case "agent_cannot_steer": "Queued: the agent reads it after this turn"
        case "other_provider": "Queued: it goes to another provider"
        case "files": "Queued: files go with the next turn"
        case "not_ready": "Queued: the agent can't read it yet"
        default: nil
        }
    }

    /// The words of the person: what the bubble of a sent message shows, without the encoded links of
    /// a quote, of a context or of an artifact.
    public static func shownText(_ text: String) -> String {
        let health = HealthSummaryAttachment.extract(text).rest
        let artifact = ArtifactReference.extract(health).rest
        let rest = ComposerContextRecord.collect(AssistantCitation.collect(artifact).rest).rest
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { return rest }
        return AssistantCitation.collect(text).citations.first?.label ?? text
    }
}

/// `resolveUserMessagePresentation` : `app` ("Sent by Fondation"), `agent` (titre du thread
/// expéditeur, sinon "Agent"), `automation` (titre de la tâche, sinon "Automation").
public struct QueuedSenderDTO: Codable, Sendable, Equatable {
    public let attribution: String
    public let label: String?
    /// `senderThreadId` : fil expéditeur ("Open thread").
    public let threadId: String?
    /// `scheduledTaskId` : automatisation expéditrice ("Open automation").
    public let taskId: String?

    enum CodingKeys: String, CodingKey {
        case attribution, label
        case threadId = "thread_id"
        case taskId = "task_id"
    }

    public init(attribution: String, label: String? = nil, threadId: String? = nil, taskId: String? = nil) {
        self.attribution = attribution
        self.label = label
        self.threadId = threadId
        self.taskId = taskId
    }

    /// Icône SF Symbol et libellé affichés au-dessus du message, nil pour l'utilisateur.
    public var presentation: (icon: String?, label: String)? {
        let named = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch attribution {
        case "app": return (nil, "Sent by Fondation")
        case "agent": return ("bubble.left.and.bubble.right", named.isEmpty ? "Agent" : named)
        case "automation": return ("calendar.badge.clock", named.isEmpty ? "Automation" : named)
        default: return nil
        }
    }
}

public struct TurnQueueDTO: Codable, Sendable, Equatable {
    public let queued: [QueuedTurnDTO]
    /// `canSendNow` : le thread est au repos, "Send now" démarre un tour.
    public let canSendNow: Bool
    /// `canPromoteToSteer` : un tour travaille, "Send now" le réoriente.
    public let canPromoteToSteer: Bool
    /// `isHeld` : après un arrêt, un échec ou une limite d'usage, la file attend ("Queue paused").
    public let isHeld: Bool

    public init(queued: [QueuedTurnDTO], canSendNow: Bool, canPromoteToSteer: Bool, isHeld: Bool = false) {
        self.queued = queued
        self.canSendNow = canSendNow
        self.canPromoteToSteer = canPromoteToSteer
        self.isHeld = isHeld
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queued = try c.decode([QueuedTurnDTO].self, forKey: .queued)
        canSendNow = try c.decode(Bool.self, forKey: .canSendNow)
        canPromoteToSteer = try c.decode(Bool.self, forKey: .canPromoteToSteer)
        isHeld = try c.decodeIfPresent(Bool.self, forKey: .isHeld) ?? false
    }

    enum CodingKeys: String, CodingKey {
        case queued
        case canSendNow = "can_send_now"
        case canPromoteToSteer = "can_promote_to_steer"
        case isHeld = "is_held"
    }
}

/// Déplacements possibles d'un message : "Move up" passe avant le précédent,
/// "Move down" passe avant celui d'après le suivant (nil = à la fin).
public enum TurnQueueMoves {
    public struct Move: Equatable, Sendable {
        public let id: String
        public let title: String
        public let beforeRunId: String?
        public let enabled: Bool
    }

    public static func moves(_ queue: [QueuedTurnDTO], index: Int) -> [Move] {
        guard queue.count > 1, queue.indices.contains(index) else { return [] }
        let up = index > 0 ? queue[index - 1].runId : nil
        let down: String? = index + 2 < queue.count ? queue[index + 2].runId : nil
        return [
            Move(id: "moveUp", title: "Move up", beforeRunId: up, enabled: index > 0),
            Move(id: "moveDown", title: "Move down", beforeRunId: down, enabled: index < queue.count - 1),
        ]
    }
}

/// The daemon tells every device when the queue of a chat changed. An edit or a move leaves the number of
/// messages as it was: the screens that show a queue read it again when this number goes up (#16).
@MainActor
@Observable
public final class TurnQueueChanges {
    public static let shared = TurnQueueChanges()
    private var counts: [String: Int] = [:]

    public init() {}

    public func revision(_ threadId: String?) -> Int { threadId.flatMap { counts[$0] } ?? 0 }

    /// `event`: a `thread_upserted`. A chat with nothing queued has nothing to read again.
    func note(_ event: [String: Any]) {
        guard let id = event["id"] as? String, let n = (event["queued_turns"] as? NSNumber)?.intValue, n > 0 else { return }
        counts[id, default: 0] += 1
    }
}

extension FondationStoreViewModel {
    private func queueURL(_ threadId: String, _ tail: String = "") -> URL {
        baseURL.appendingPathComponent("api/threads/\(threadId)/queue\(tail)")
    }

    public func loadTurnQueue(threadId: String) async -> TurnQueueDTO? {
        guard let (data, resp) = try? await DaemonClient.shared.data(from: queueURL(threadId)),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        guard let queue = try? JSONDecoder().decode(TurnQueueDTO.self, from: data) else { return nil }
        // Sent from another device: why it waits is read with it (#11).
        if FollowUpLabels.shared.hasNews(queue.queued, thread: threadId) { Task { await loadFollowUps(threadId: threadId) } }
        FollowUpLabels.shared.setQueue(queue.queued, thread: threadId)
        return queue
    }

    private func queueCall(_ url: URL, method: String, body: [String: Any?]? = nil, accepts: Set<Int> = [204]) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body.mapValues { $0 ?? NSNull() })
        }
        guard let (_, resp) = try? await DaemonClient.shared.data(for: req),
              let status = (resp as? HTTPURLResponse)?.statusCode, accepts.contains(status) else { return false }
        await refreshShell()
        return true
    }

    /// "Remove queued message".
    public func removeQueuedTurn(threadId: String, runId: String) async -> Bool {
        await queueCall(queueURL(threadId, "/\(runId)"), method: "DELETE")
    }

    /// Enregistre le message modifié dans le composer ("Editing queued message").
    public func editQueuedTurn(threadId: String, runId: String, text: String, keepAttachments: [AssetRef]? = nil) async -> Bool {
        var body: [String: Any?] = ["text": text]
        if let keepAttachments { body["attachments"] = keepAttachments.map(\.hashBlake3) }
        return await queueCall(queueURL(threadId, "/\(runId)"), method: "PATCH", body: body)
    }

    /// "Move up" / "Move down".
    public func moveQueuedTurn(threadId: String, runId: String, beforeRunId: String?) async -> Bool {
        await queueCall(queueURL(threadId, "/\(runId)/move"), method: "POST", body: ["before_run_id": beforeRunId])
    }

    /// "Send now" : tour immédiat si le thread est au repos, sinon réorientation du tour en cours.
    public func sendQueuedTurnNow(threadId: String, runId: String, reportsFailure: Bool = false) async -> Bool {
        // A message the daemon queued switches to a steer through its record, so its line then reads
        // "Steered". Refused (the thread is idle, or its agent cannot be steered): the plain way.
        if FollowUpLabels.shared.queued(thread: threadId, runId: runId) != nil,
           await switchFollowUp(threadId: threadId, clientMsgId: runId, reportsFailure: false) { return true }
        // 404: the message left the queue at this moment, its own turn runs. Nothing failed.
        let ok = await queueCall(queueURL(threadId, "/\(runId)/send-now"), method: "POST", accepts: [204, 404])
        if ok {
            await loadThread(threadId, includeDiff: false, select: false)
        } else if reportsFailure {
            actionFailure = ActionFailure(title: "Couldn't send the queued message", message: "It stays in the queue.",
                                          requestId: nil, canRetry: false)
        }
        return ok
    }

    /// "Resume queue" : nil si la file repart, sinon le message d'erreur du daemon.
    public func resumeTurnQueue(threadId: String) async -> String? {
        var req = URLRequest(url: queueURL(threadId, "/resume"))
        req.httpMethod = "POST"
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req) else { return "Try again." }
        guard (resp as? HTTPURLResponse)?.statusCode == 204 else {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "Try again." : text
        }
        await refreshShell()
        await loadThread(threadId, includeDiff: false, select: false)
        return nil
    }
}
