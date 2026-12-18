import Foundation

// "Load skipped turns" (T3 `onLoadGap`) : une fenêtre chargée autour d'un message lointain laisse un trou
// entre elle et la page récente. La ligne pointillée charge ce trou par pages de 200.

@MainActor
public extension FondationStoreViewModel {
    /// Charge une fenêtre centrée sur `ordinal` et la fusionne avec la page courante ; le trou est mémorisé.
    func loadThreadAround(_ threadId: String, ordinal: UInt64, span: UInt64 = 20) async {
        guard let page = await fetchPage(threadId, before: ordinal + span / 2 + 1, limit: Int(span)) else { return }
        merge(page, threadId: threadId)
    }

    /// Charge les éléments manquants avant l'item `beforeItemId` (ordinal `before`), au plus 200 par appel.
    func loadSkippedTurns(_ threadId: String, beforeItemId: String, after: UInt64, before: UInt64) async {
        loadingSkippedTurns = true
        defer { loadingSkippedTurns = false }
        let missing = before - after - 1
        guard let page = await fetchPage(threadId, before: before, limit: Int(min(missing, 200))) else { return }
        timelineGapItemIds.remove(beforeItemId)
        merge(page, threadId: threadId)
        if missing > 200, let first = page.items.first { timelineGapItemIds.insert(first.id) }
    }

    /// Rafraîchissement de la page récente : les fenêtres plus anciennes déjà chargées (Load earlier turns,
    /// saut vers un message) sont gardées au lieu d'être effacées à chaque événement.
    func keepingOlderWindows(_ page: TimelinePage) -> TimelinePage {
        guard let existing = currentPage, existing.thread.id == page.thread.id,
              let firstNew = page.items.first?.ordinal else { return page }
        let older = existing.items.filter { $0.ordinal < firstNew }
        guard let lastOld = older.last else { return page }
        if lastOld.ordinal + 1 < firstNew, let head = page.items.first { timelineGapItemIds.insert(head.id) }
        let merged = older + page.items
        let first = merged.first?.ordinal ?? 1
        return TimelinePage(thread: page.thread, items: merged, hasEarlier: first > 1,
                            gapBeforeOrdinal: first > 1 ? first : nil, totalItems: page.totalItems)
    }

    private func fetchPage(_ threadId: String, before: UInt64, limit: Int) async -> TimelinePage? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/threads/\(threadId)"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "before_ordinal", value: "\(before)"), URLQueryItem(name: "limit", value: "\(limit)")]
        guard let url = comps?.url, let (data, _) = try? await session.data(from: url) else { return nil }
        return try? JSONDecoder().decode(TimelinePage.self, from: data)
    }

    /// Fusion triée par ordinal ; un nouveau trou est noté devant le premier item qui ne suit pas la fenêtre.
    private func merge(_ page: TimelinePage, threadId: String) {
        guard let existing = currentPage, existing.thread.id == threadId else { currentPage = page; return }
        var byOrdinal: [UInt64: TurnItem] = [:]
        for it in existing.items { byOrdinal[it.ordinal] = it }
        for it in page.items { byOrdinal[it.ordinal] = it }
        let merged = byOrdinal.values.sorted { $0.ordinal < $1.ordinal }
        if let last = page.items.last, let next = merged.first(where: { $0.ordinal > last.ordinal }),
           next.ordinal > last.ordinal + 1, existing.items.contains(where: { $0.id == next.id }) {
            timelineGapItemIds.insert(next.id)
        }
        let first = merged.first?.ordinal ?? 1
        currentPage = TimelinePage(thread: existing.thread, items: merged, hasEarlier: first > 1,
                                   gapBeforeOrdinal: first > 1 ? first : nil, totalItems: existing.totalItems)
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// "Work locally" (carte T3 "Worktree setup") : le thread quitte son worktree pour le checkout du projet.
    func workLocally(threadId: String) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/threads/\(threadId)/work-locally"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        _ = try? await session.data(for: req)
        await loadThread(threadId, includeDiff: false, select: false)
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// Instantané "Worktree setup" du thread affiché (voir `WorktreeSetupSnapshot.derive`).
    var worktreeSetupSnapshot: WorktreeSetupSnapshot? {
        guard let page = currentPage else { return nil }
        let script = shell?.projects.first { $0.id == page.thread.projectId }?.setupScript
        return WorktreeSetupSnapshot.derive(thread: page.thread, setupScript: script,
                                            override: ProcessInfo.processInfo.environment["FONDATION_WORKTREE_SETUP"])
    }

    /// "Retry" de "Run interrupted" quand la préparation du worktree a échoué : relance le dernier message.
    var retryWorkspaceAction: (@MainActor () -> Void)? {
        guard worktreeSetupSnapshot?.phase == "failed", let page = currentPage,
              let last = page.items.last(where: { $0.kind.type == "user_message" }), let text = last.kind.text else { return nil }
        let tid = page.thread.id
        let attachments = last.kind.attachments ?? []
        // Runs the message again without a second copy of it (daemon retry-turn; resend on an older daemon).
        return { [weak self] in Task { await self?.retryFailedTurn(threadId: tid, fallbackText: text, attachments: attachments) } }
    }
}
