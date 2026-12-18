import FondationKit
import Foundation

// T3 iOS ThreadFeed.tsx, bouton "Fork from this response" :
// - titre du nouveau fil "<titre source> fork" ;
// - échec de la commande : alerte "Could not confirm fork" / "Reconnect and check the thread list before trying again." ;
// - fil créé mais absent du shell de ce client : alerte "Fork created" / "Its thread data did not reach this client.
//   Reconnect and try opening it from the thread list." ;
// - sinon ouverture du nouveau fil.

@MainActor
enum MobileThreadFork {
    static func title(source: String) -> String { "\(source) fork" }

    /// Renvoie l'id du fork prêt à ouvrir, ou nil après avoir montré l'alerte T3.
    static func fork(store: FondationStoreViewModel, item: TurnItem) async -> String? {
        let newId = "thr_\(UUID().uuidString.prefix(8).lowercased())"
        let source = store.shell?.activeThreads.first { $0.id == item.threadId }?.title
            ?? store.currentPage?.thread.title ?? "Thread"
        let body: [String: Any] = [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": [
                "type": "fork_thread", "new_thread_id": newId, "source_thread_id": item.threadId,
                "up_to_ordinal": item.ordinal, "title": title(source: source),
            ] as [String: Any],
        ]
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let code = ((try? await DaemonClient.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            MobileThreadPRLinks.alert("Could not confirm fork", "Reconnect and check the thread list before trying again.")
            return nil
        }
        // T3 waitForThreadShell : quelques relectures du shell avant de conclure.
        // FONDATION_FORK_SHELL_MISS=1 (preuves) : ce client ne voit jamais le fork dans son shell.
        let miss = (ProcessInfo.processInfo.environment["FONDATION_FORK_SHELL_MISS"]
            ?? UserDefaults.standard.string(forKey: "FONDATION_FORK_SHELL_MISS")) == "1"
        for _ in 0..<6 where !miss {
            await store.refreshShell()
            if store.shell?.activeThreads.contains(where: { $0.id == newId }) == true {
                store.selectedThreadId = newId
                await store.loadThread(newId)
                return newId
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        MobileThreadPRLinks.alert("Fork created",
                                  "Its thread data did not reach this client. Reconnect and try opening it from the thread list.")
        return nil
    }
}
