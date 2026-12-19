import Foundation

// Actions de cycle de vie partagées Mac / iOS (swipe iOS : Pin, Unpin, Settle, Wake).
extension FondationStoreViewModel {
    /// Snooze (date) ou réveil (`nil`) d'un thread : commande `snooze_thread`.
    public func snoozeThread(_ threadId: String, until: Date?) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let ms: Any = until.map { Int64($0.timeIntervalSince1970 * 1000) } ?? NSNull()
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": ["type": "snooze_thread", "thread_id": threadId, "snoozed_until_ms": ms],
        ])
        _ = try? await DaemonClient.shared.data(for: req)
        await refreshShell()
    }
}
