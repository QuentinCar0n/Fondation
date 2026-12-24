import Foundation

// [ios-parity2] Actions groupées de la barre de sélection :
// Archive et Regenerate titles. Routes du démon (crates/fondation-remote/src/thread_bulk.rs) :
// POST /api/threads/archive, GET /api/threads/archived, POST /api/threads/regenerate-titles,
// et le dispatch `settle_thread` pour un résultat par fil (« Could not settle N threads »).

/// Résultat d'une action groupée : fils traités et refus par fil (message affichable).
public struct ThreadBulkResult: Sendable, Equatable {
    public var done: [String]
    public var failures: [String: String]
    public init(done: [String] = [], failures: [String: String] = [:]) {
        self.done = done
        self.failures = failures
    }
}

extension FondationStoreViewModel {
    private func bulkPost(_ path: String, _ body: [String: Any], timeout: TimeInterval = 60) async -> (ThreadBulkResult, [String: String]) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.timeoutInterval = timeout
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let ids = (body["thread_ids"] as? [String]) ?? []
        guard let (data, resp) = try? await session.data(for: req) else {
            return (ThreadBulkResult(failures: Dictionary(ids.map { ($0, "Check the connection and try again.") }, uniquingKeysWith: { a, _ in a })), [:])
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let message = code == 404
                ? "This environment's server does not support this action yet. Update the server to use it."
                : (text.isEmpty ? "The request failed (\(code))." : text)
            return (ThreadBulkResult(failures: Dictionary(ids.map { ($0, message) }, uniquingKeysWith: { a, _ in a })), [:])
        }
        var result = ThreadBulkResult()
        var titles: [String: String] = [:]
        for d in (o["done"] as? [Any]) ?? [] {
            if let id = d as? String { result.done.append(id) }
            if let r = d as? [String: Any], let id = r["thread_id"] as? String {
                result.done.append(id)
                titles[id] = r["title"] as? String
            }
        }
        for f in (o["failures"] as? [[String: Any]]) ?? [] {
            if let id = f["thread_id"] as? String { result.failures[id] = f["message"] as? String ?? "An error occurred." }
        }
        return (result, titles)
    }

    /// Range les fils dans les archives (réglés et marqués), refuse un fil au travail.
    public func archiveThreads(_ ids: [String], archived: Bool = true) async -> ThreadBulkResult {
        let (r, _) = await bulkPost("api/threads/archive", ["thread_ids": ids, "archived": archived])
        if ids.contains(where: { $0 == selectedThreadId }) && archived && !r.done.isEmpty { selectedThreadId = nil; currentPage = nil }
        await refreshShell()
        await refreshSettledThreads()
        await refreshArchivedThreadIds()
        return r
    }

    /// New titles written by the model of the daemon. A chat whose title could not be written keeps
    /// it and is in `failures`. The daemon may try two accounts, one minute each.
    public func regenerateThreadTitles(_ ids: [String]) async -> ThreadBulkResult {
        let (r, _) = await bulkPost("api/threads/regenerate-titles", ["thread_ids": ids], timeout: 130)
        await refreshShell()
        return r
    }

    /// Fils archivés (réglés et marqués) : la liste les tient hors de l'étagère « Settled ».
    public func refreshArchivedThreadIds() async {
        guard let (d, r) = try? await session.data(from: baseURL.appendingPathComponent("api/threads/archived")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let ids = o["thread_ids"] as? [String] else { return }
        let set = Set(ids)
        if archivedThreadIds != set { archivedThreadIds = set }
    }

    /// Règle ou dérègle un fil et dit si le démon l'a accepté (message du refus sinon).
    public func settleThreadReporting(_ threadId: String, settled: Bool = true) async -> String? {
        await dispatchReporting(["type": "settle_thread", "thread_id": threadId, "settled": settled])
    }

    /// Réveil / fin de snooze avec le motif d'échec, puis shell rafraîchi.
    public func wakeThreadReporting(_ threadId: String) async -> String? {
        let r = await dispatchReporting(["type": "snooze_thread", "thread_id": threadId, "snoozed_until_ms": NSNull()])
        if r == nil { await refreshShell() }
        return r
    }

    /// POST /api/dispatch ; nil si accepté, sinon un message lisible.
    public func dispatchReporting(_ command: [String: Any]) async -> String? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": command,
        ] as [String: Any])
        guard let (data, resp) = try? await session.data(for: req) else { return "Check the connection and try again." }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let t = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? "The request failed (\(code))." : t
        }
        return nil
    }
}

// MARK: - Archive

extension FondationStoreViewModel {
    /// « Archive settled » : archive tous les fils réglés (d'un projet si donné).
    public func archiveSettledThreads(projectId: String? = nil) async -> ThreadBulkResult {
        var body: [String: Any] = ["thread_ids": [String]()]
        if let projectId { body["project_id"] = projectId }
        let (r, _) = await bulkPostArchive("api/threads/archive-settled", body)
        if let sel = selectedThreadId, r.done.contains(sel) { selectedThreadId = nil; currentPage = nil }
        await refreshShell()
        await refreshSettledThreads()
        await refreshArchivedThreads()
        return r
    }

    /// Fils archivés, plus récents d'abord ; `query` filtre sur le titre côté démon.
    public func fetchArchivedThreads(query: String = "", projectId: String? = nil) async -> [ThreadSummary]? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/threads/archived"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = []
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { items.append(URLQueryItem(name: "q", value: q)) }
        if let projectId { items.append(URLQueryItem(name: "project_id", value: projectId)) }
        comps?.queryItems = items.isEmpty ? nil : items
        guard let url = comps?.url, let (d, r) = try? await session.data(from: url),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let raw = o["threads"],
              let data = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
        return try? JSONDecoder().decode([ThreadSummary].self, from: data)
    }

    /// Recharge la liste complète des archivés et leurs identifiants.
    public func refreshArchivedThreads() async {
        guard let list = await fetchArchivedThreads() else { return }
        if archivedThreads != list { archivedThreads = list }
        let ids = Set(list.map(\.id))
        if archivedThreadIds != ids { archivedThreadIds = ids }
    }

    /// Supprime définitivement un fil (commande `delete_thread`) ; nil si accepté.
    public func deleteThreadPermanently(_ threadId: String) async -> String? {
        let r = await dispatchReporting(["type": "delete_thread", "thread_id": threadId])
        if r == nil {
            archivedThreads.removeAll { $0.id == threadId }
            archivedThreadIds.remove(threadId)
            await refreshShell()
        }
        return r
    }

    /// Suivi en direct : un `thread_upserted` porte `archived_at_ms` (champs à plat, tag `type`).
    func noteArchiveEvent(_ type: String, _ ev: [String: Any]) async {
        let id = (ev["id"] as? String) ?? (ev["thread_id"] as? String)
        guard let id else { return }
        // A deleted thread cannot be opened to read its notices: they leave the badge with it.
        if type == "thread_deleted" { NoticeCenter.shared.markThreadReadLocally(id) }
        let archived = type == "thread_upserted" && ev["archived_at_ms"] is NSNumber
        let was = archivedThreadIds.contains(id)
        guard archived != was else { return }
        if archived { archivedThreadIds.insert(id) } else { archivedThreadIds.remove(id) }
        if !archivedThreads.isEmpty || archived { await refreshArchivedThreads() }
    }

    fileprivate func bulkPostArchive(_ path: String, _ body: [String: Any]) async -> (ThreadBulkResult, [String: String]) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await session.data(for: req) else {
            return (ThreadBulkResult(failures: ["": "Check the connection and try again."]), [:])
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let message = code == 404
                ? "This environment's server does not support this action yet. Update the server to use it."
                : "The request failed (\(code))."
            return (ThreadBulkResult(failures: ["": message]), [:])
        }
        var result = ThreadBulkResult()
        result.done = (o["done"] as? [String]) ?? []
        for f in (o["failures"] as? [[String: Any]]) ?? [] {
            if let id = f["thread_id"] as? String { result.failures[id] = f["message"] as? String ?? "An error occurred." }
        }
        return (result, [:])
    }
}
