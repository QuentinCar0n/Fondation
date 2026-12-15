import Foundation

// Mise en file d'un message avec ses pièces jointes (commande `queue_turn` du daemon), pour le Mac :
// la file vit dans fondationd (crates/fondation-remote/src/turn_queue.rs), plus dans l'app.

extension FondationStoreViewModel {
    /// Met un message en file d'attente du thread. Un thread au repos le démarre tout de suite (daemon).
    /// Renvoie l'id de run créé, ou nil si le daemon a refusé la commande.
    @discardableResult
    public func queueTurn(threadId: String, text: String, attachments: [AssetRef]) async -> String? {
        let rid = "run_\(UUID().uuidString.prefix(8).lowercased())"
        let command: [String: Any] = [
            "type": "queue_turn",
            "thread_id": threadId,
            "run_id": rid,
            "text": text,
            "attachments": attachments.map {
                ["hash_blake3": $0.hashBlake3, "filename": $0.filename, "mime": $0.mime, "size_bytes": $0.sizeBytes] as [String: Any]
            },
        ]
        var req = URLRequest(url: baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": command,
        ])
        guard let (_, resp) = try? await session.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else { return nil }
        await refreshShell()
        return rid
    }
}
