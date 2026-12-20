import Foundation

/// Answer of `POST /api/threads/{id}/retry-turn` (fondationd `turn_retry.rs`).
public enum TurnRetryOutcome: Equatable, Sendable {
    /// The failed turn runs again for the message already in the timeline.
    case started
    /// The daemon refused (the last turn did not fail, or a turn is running): nothing to do.
    case refused
    /// A daemon without the route (older build): the caller falls back to sending the text again.
    case unsupported
}

@MainActor
public extension FondationStoreViewModel {
    /// Retry of a failed turn: the daemon runs the last user message again without adding a copy
    /// of it to the timeline (the old Retry sent the text as a new message, one copy per tap).
    @discardableResult
    func retryFailedTurn(threadId: String) async -> TurnRetryOutcome {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/threads/\(threadId)/retry-turn"))
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        guard let (body, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return .refused }
        let outcome = Self.retryOutcome(status: http.statusCode)
        // The daemon stopped the retries (too fast, too many, or no account to run on): say why,
        // once, instead of a Retry that silently does nothing (issue #6).
        if Self.retryRefusalIsShown(status: http.statusCode) {
            reportActionFailure("Retry stopped", status: http.statusCode, body: body, envelope: nil)
        }
        if outcome == .started {
            if threadId == sideChatThreadId { await loadSideChat(threadId) } else { await loadThread(threadId, includeDiff: false, select: false) }
        }
        return outcome
    }

    /// 2xx started, 404/405 from a daemon that predates the route, anything else refused.
    nonisolated static func retryOutcome(status: Int) -> TurnRetryOutcome {
        switch status {
        case 200..<300: .started
        case 404, 405: .unsupported
        default: .refused
        }
    }

    /// 422 (no account to run on) and 429 (backoff, attempts cap) carry a reason worth showing;
    /// a 409 is a double tap or a turn already running, which needs nothing.
    nonisolated static func retryRefusalIsShown(status: Int) -> Bool {
        status == 422 || status == 429
    }

    /// Retry of a failed turn from the timeline: the daemon's retry, else (older daemon) the
    /// message sent again as before.
    func retryFailedTurn(threadId: String, fallbackText: String, attachments: [AssetRef]) async {
        guard await retryFailedTurn(threadId: threadId) == .unsupported else { return }
        await sendTurn(text: fallbackText, threadId: threadId, attachments: attachments)
    }
}
