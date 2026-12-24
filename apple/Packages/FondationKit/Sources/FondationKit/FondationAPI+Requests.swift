import Foundation

// Réponses aux cartes de demande de la timeline (FeedbackRequest, HandoffRequest,
// LinkRequest) et "fresh session" du `/clear`.

/// Action émise par une carte de demande de la timeline.
public enum TimelineRequestAction: Sendable, Equatable {
    /// "Send" / "Don't send" ; `includeConversation` = case "Include the conversation".
    case feedback(requestId: String, send: Bool, includeConversation: Bool)
    /// "Move" / "Link and move" (`move`) ou "Not now" (`decline`).
    case handoff(requestId: String, action: String, targetEnvId: String?)
    /// "Use this link" (accepté) ou "Decline".
    case link(requestId: String, approved: Bool)
    /// "Decline" d'une demande de secret (SecretRequestCard).
    case secretDecline(requestId: String)
    /// "Save securely". Une carte sans `fields` a une seule valeur, sous le nom "".
    case secretSave(requestId: String, values: [String: String])
    /// EXTRA Fondation : "Prendre la main" (`take`) ou "Rendre la main" sur l'onglet du navigateur.
    case browserControl(tabId: String, take: Bool)
}

public struct PromptSuggestion: Decodable, Sendable, Equatable {
    public let runId: String
    public let text: String
    enum CodingKeys: String, CodingKey { case runId = "run_id", text }
}

@MainActor
public extension FondationStoreViewModel {
    func respond(to action: TimelineRequestAction, threadId: String? = nil) async {
        guard let tid = threadId ?? selectedThreadId else { return }
        switch action {
        case let .feedback(rid, send, include):
            let response = send ? (include ? "send_with_conversation" : "send") : "decline"
            await requestPost("api/dispatch", [
                "idempotency_key": "k_\(UUID().uuidString)",
                "command": ["type": "respond_feedback", "thread_id": tid, "request_id": rid, "response": response]
            ])
        case let .handoff(rid, act, env):
            var body: [String: Any] = ["action": act]
            if let env { body["target_env_id"] = env }
            await requestPost("api/threads/\(tid)/requests/\(rid)/handoff", body)
        case let .link(rid, ok):
            await requestPost("api/threads/\(tid)/requests/\(rid)/link", ["approved": ok])
        case .secretDecline, .secretSave:
            _ = await respondChecked(to: action, threadId: tid)
            return
        case let .browserControl(tab, take):
            await requestPost("api/preview/\(tab)/control", ["action": take ? "take" : "release", "viewer": PreviewViewerIdentity.id])
            if take { PreviewStreamRouter.open?(tab) }
            return
        }
        await loadThread(tid, includeDiff: false, select: false)
    }

    /// [ios-threads] Réponse attendue d'une carte : nil si le démon l'accepte, sinon son message
    /// d'erreur ("" quand il n'en donne aucun).
    func respondChecked(to action: TimelineRequestAction, threadId: String? = nil) async -> String? {
        guard let tid = threadId ?? selectedThreadId else { return "" }
        let (code, data): (Int, Data)
        switch action {
        case let .feedback(rid, send, include):
            let response = send ? (include ? "send_with_conversation" : "send") : "decline"
            (code, data) = await requestPost("api/dispatch", [
                "idempotency_key": "k_\(UUID().uuidString)",
                "command": ["type": "respond_feedback", "thread_id": tid, "request_id": rid, "response": response]
            ])
        case let .handoff(rid, act, env):
            var body: [String: Any] = ["action": act]
            if let env { body["target_env_id"] = env }
            (code, data) = await requestPost("api/threads/\(tid)/requests/\(rid)/handoff", body)
        case let .secretDecline(rid):
            (code, data) = await answerSecret(tid, rid, ["type": "decline"])
        case let .secretSave(rid, values):
            // The daemon keeps the value in memory only, and the app keeps none.
            (code, data) = await answerSecret(tid, rid, values[""].map { ["type": "save", "secret": $0] } ?? ["type": "save", "values": values])
        case .link, .browserControl:
            await respond(to: action, threadId: tid)
            return nil
        }
        // No answer: a new read of the chat would only wait too.
        guard code != 0 else { return "" }
        await loadThread(tid, includeDiff: false, select: false)
        if (200..<300).contains(code) { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func answerSecret(_ threadId: String, _ requestId: String, _ answer: [String: Any]) async -> (Int, Data) {
        await postJSONWithStatus("api/threads/\(threadId)/requests/\(requestId)/secret", body: ["answer": answer])
    }

    /// `/clear` : oublie la session native du provider (la timeline reste intacte).
    /// Le prochain message démarre une session neuve qui ne voit pas les messages précédents.
    @discardableResult
    func startFreshSession(threadId: String) async -> Bool {
        let (code, _) = await requestPost("api/threads/\(threadId)/fresh-session", [:])
        return code == 200
    }

    /// "Suggest next prompt" : texte fantôme du composer vide après une réponse, accepté par Tab.
    func promptSuggestion(threadId: String) async -> PromptSuggestion? {
        guard let (data, resp) = try? await DaemonClient.shared.data(from: baseURL.appendingPathComponent("api/threads/\(threadId)/prompt-suggestion")),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(PromptSuggestion?.self, from: data) ?? nil
    }

    @discardableResult
    private func requestPost(_ path: String, _ body: [String: Any]) async -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await daemonData(for: req, via: .shared),
              let http = resp as? HTTPURLResponse else { return (0, Data()) }
        return (http.statusCode, data)
    }
}
