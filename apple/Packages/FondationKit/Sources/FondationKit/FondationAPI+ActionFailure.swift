import Foundation

// Commands the daemon refused or never got: the failure the app shows with Try again,
// and the words that say what to check.
extension FondationStoreViewModel {
    /// What the composer shows when `api/dispatch` did not accept a message, or nil when it did.
    /// Every non-2xx answer is a failure: a 401, 403, 404, 409 or 422 used to look sent.
    nonisolated static func dispatchFailureMessage(status: Int, body: Data) -> String? {
        if (200..<300).contains(status) { return nil }
        if status == 0 || status >= 500 {
            return "Message not sent. The connection to the host was lost."
        }
        // A JSON body is never shown as it is. The bots error JSON {"error", "code"} is decided
        // on its code, else its `error` string shows; any other JSON gets the generic text.
        if let json = try? JSONSerialization.jsonObject(with: body) {
            let object = json as? [String: Any]
            if object?["code"] as? String == BotRoom.readOnlyCode { return BotRoom.readOnlyMessage }
            let error = (object?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return error.isEmpty ? "An error occurred." : error
        }
        let text = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "An error occurred." : text
    }

    /// Posts a command and, when the daemon refuses it or cannot be reached, keeps an `ActionFailure`
    /// the app shows with Try again: a stop, delete or answer that failed used to look done.
    @discardableResult
    func postDispatch(failure title: String, _ command: [String: Any], requestId: String? = nil) async -> Bool {
        let envelope: [String: Any] = [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": command
        ]
        let (status, data) = await postJSONWithStatus("api/dispatch", body: envelope)
        if (200..<300).contains(status) { return true }
        reportActionFailure(title, status: status, body: data, envelope: envelope, requestId: requestId)
        return false
    }

    func reportActionFailure(_ title: String, status: Int, body: Data, envelope: [String: Any]?, requestId: String? = nil) {
        actionFailureEnvelope = envelope
        actionFailure = ActionFailure(title: title, message: Self.actionFailureMessage(status: status, body: body),
                                      requestId: requestId, canRetry: envelope != nil)
    }

    /// What to check, in words, for a command the daemon did not accept.
    nonisolated static func actionFailureMessage(status: Int, body: Data) -> String {
        switch status {
        case 0: return "Your Mac can't be reached. Check that it's awake and that this device is online."
        case 401, 403: return "This device isn't allowed to do that any more. Pair it again in Settings."
        case 500...: return "Your Mac ran into a problem. Try again in a moment."
        default: return dispatchFailureMessage(status: status, body: body) ?? "Something went wrong."
        }
    }

    /// Sends the failed command again with its idempotency key, so a command that did land is not run twice.
    public func retryFailedAction() async {
        guard let envelope = actionFailureEnvelope, let failed = actionFailure else { return }
        actionFailure = nil
        actionFailureEnvelope = nil
        let (status, data) = await postJSONWithStatus("api/dispatch", body: envelope)
        if !(200..<300).contains(status) {
            reportActionFailure(failed.title, status: status, body: data, envelope: envelope, requestId: failed.requestId)
            return
        }
        await refreshShell()
        let threadId = (envelope["command"] as? [String: Any])?["thread_id"] as? String
        if let threadId, threadId == selectedThreadId { await loadThread(threadId, includeDiff: false, select: false) }
    }

    public func dismissActionFailure() {
        actionFailure = nil
        actionFailureEnvelope = nil
    }
}

/// A thread action that did not happen, in words the user can act on.
public struct ActionFailure: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let title: String
    public let message: String
    /// The approval or question it answered, so its card can be used again.
    public let requestId: String?
    public let canRetry: Bool
}
