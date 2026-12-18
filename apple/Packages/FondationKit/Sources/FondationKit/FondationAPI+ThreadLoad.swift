import Foundation

// The open thread's first page, when it does not load (D11, chat reliability audit 2026-12-17).
// Before, one failed `api/threads/<id>` left the iPhone on its skeleton and the Mac on an empty
// timeline for as long as the thread was idle: nothing asked for the page again. Now the load is
// retried with a backoff while the thread stays open, and after a few failures the thread screen
// shows an error with Retry (`threadLoadFailure`).

/// The open thread's page could not be loaded.
public struct ThreadLoadFailure: Equatable, Sendable {
    public let threadId: String
    public let message: String
}

@MainActor
extension FondationStoreViewModel {
    /// Failures before the thread screen shows the error state (retries go on behind it).
    nonisolated static let threadLoadFailuresShown = 3
    /// Automatic retries before only the Retry button asks again.
    nonisolated static let threadLoadAutoRetries = 8

    /// Whether the thread screen should show the load error for `threadId` (no page to show).
    public func threadLoadFailed(_ threadId: String) -> ThreadLoadFailure? {
        guard let f = threadLoadFailure, f.threadId == threadId, currentPage?.thread.id != threadId else { return nil }
        return f
    }

    /// "Retry" on the error state: asks for the page now, with a fresh backoff.
    public func retryThreadLoad() async {
        guard let tid = selectedThreadId else { return }
        resetThreadLoadRetry(for: tid)
        await loadThread(tid, includeDiff: false, select: false)
    }

    func resetThreadLoadRetry(for threadId: String?) {
        threadLoadRetry?.cancel()
        threadLoadRetry = nil
        threadLoadBackoff.reset()
        threadLoadBackoffThread = threadId
        threadLoadFailure = nil
    }

    func threadPageLoaded(_ threadId: String) {
        guard threadLoadBackoffThread == threadId || threadLoadFailure?.threadId == threadId else { return }
        resetThreadLoadRetry(for: threadId)
    }

    func threadPageLoadFailed(_ threadId: String, message: String) {
        guard selectedThreadId == threadId else { return }
        if threadLoadBackoffThread != threadId { resetThreadLoadRetry(for: threadId) }
        let delay = threadLoadBackoff.next(hostOffline: !isConnected)
        let failures = threadLoadBackoff.failures
        if failures >= Self.threadLoadFailuresShown {
            threadLoadFailure = ThreadLoadFailure(threadId: threadId, message: message)
        }
        threadLoadRetry?.cancel()
        threadLoadRetry = nil
        guard failures <= Self.threadLoadAutoRetries else { return }
        threadLoadRetry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.selectedThreadId == threadId else { return }
            await self.loadThread(threadId, includeDiff: false, select: false)
        }
    }
}
