import Foundation

/// One page of `GET /api/shell/active?offset=&limit=`: active threads past the ones the shell
/// carries, most recently updated first, and how many active threads the daemon has in all.
public struct ActiveThreadsPage: Decodable, Sendable, Equatable {
    public let threads: [ThreadSummary]
    public let total: UInt64?
    public let offset: Int?
}

/// Paging of the active threads the shell leaves out (audit C10). The shell carries at most
/// `shellActiveCap` active threads and does not say how many exist: when it carries exactly the
/// cap, the rest is paged with `/api/shell/active` and appended to `shell.activeThreads`, which
/// every list (Mac sidebar, iPhone chats list) reads.
struct ActivePagingState {
    var task: Task<Void, Never>?
    /// The shell as the daemon sent it, before the paged threads were appended.
    var base: ShellSnapshot?
    /// Active threads past the shell's, from the last paging run.
    var extras: [ThreadSummary] = []
    /// A shell arrived while a run was in flight: run once more when it ends.
    var rerun = false
    /// Bumped by an environment switch: a run of the daemon that was left applies nothing.
    var generation = 0
}

extension FondationStoreViewModel {
    /// Most active threads `/api/shell` carries (`SHELL_ACTIVE_LIMIT` in fondation-store).
    nonisolated static let shellActiveCap = 1000
    nonisolated static let activePageSize = 500
    /// Safety stop: 100 pages of 500 past the shell's 1000.
    nonisolated static let activePageMax = 100

    /// Whether the shell may have left active threads out: it carried the cap, and says no total.
    nonisolated static func needsActivePaging(_ snap: ShellSnapshot) -> Bool {
        snap.activeThreads.count >= shellActiveCap
    }

    /// The offset of the next page, nil when paging is done: an empty page, the total reached,
    /// or (no total given) a short page.
    nonisolated static func nextActiveOffset(offset: Int, received: Int, limit: Int, total: UInt64?) -> Int? {
        guard received > 0 else { return nil }
        let next = offset + received
        if let total { return UInt64(next) >= total ? nil : next }
        return received < limit ? nil : next
    }

    /// `shell` with `extras` appended after its own threads (the daemon's order: shell first, then
    /// the pages), each thread once, minus `excluding` (settled or archived since the page was read).
    nonisolated static func mergingActive(_ shell: ShellSnapshot, extras: [ThreadSummary], excluding: Set<String> = []) -> ShellSnapshot {
        var seen = Set(shell.activeThreads.map(\.id))
        var added: [ThreadSummary] = []
        for t in extras where !excluding.contains(t.id) && seen.insert(t.id).inserted {
            added.append(t)
        }
        guard !added.isEmpty else { return shell }
        return ShellSnapshot(environment: shell.environment, projects: shell.projects,
                             activeThreads: shell.activeThreads + added,
                             settledCount: shell.settledCount, cursorSeq: shell.cursorSeq)
    }

    /// One page of active threads past the shell's; nil if the daemon fails (mirrors `fetchSettledPage`).
    public func fetchActivePage(offset: Int, limit: Int) async -> ActiveThreadsPage? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/shell/active"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "offset", value: "\(offset)"), URLQueryItem(name: "limit", value: "\(limit)")]
        guard let url = comps?.url, let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(ActiveThreadsPage.self, from: data)
    }

    /// A shell from the daemon (`/api/shell` or a stream `shell` frame). Returns what `shell` should
    /// hold: the snapshot with the threads paged last time appended (no flicker while the next run
    /// reads them again), and starts that run when the shell carried the cap.
    func shellArrived(_ snap: ShellSnapshot) -> ShellSnapshot {
        guard Self.needsActivePaging(snap) else {
            // Everything fits in the shell again: nothing to page.
            activePaging.task?.cancel()
            activePaging.task = nil
            activePaging.generation += 1
            activePaging.base = nil
            activePaging.extras = []
            activePaging.rerun = false
            return withCreating(snap)
        }
        activePaging.base = snap
        scheduleActivePaging()
        return withCreating(Self.mergingActive(snap, extras: activePaging.extras, excluding: closedThreadIds))
    }

    /// Environment switch (`reconnect(to:)`): the paged threads belong to the daemon that was left.
    func resetActivePaging() {
        activePaging.task?.cancel()
        activePaging = ActivePagingState(generation: activePaging.generation + 1)
    }

    /// Threads that left the active list since a page was read.
    private var closedThreadIds: Set<String> {
        archivedThreadIds.union(settledThreads.map(\.id))
    }

    private func scheduleActivePaging() {
        guard activePaging.task == nil else { activePaging.rerun = true; return }
        let generation = activePaging.generation
        activePaging.task = Task { [weak self] in
            await self?.runActivePaging(generation: generation)
        }
    }

    private func runActivePaging(generation: Int) async {
        let base = baseURL
        guard let start = activePaging.base?.activeThreads.count else { activePaging.task = nil; return }
        var collected: [ThreadSummary] = []
        var offset = start
        var complete = false
        for _ in 0..<Self.activePageMax {
            let page = await fetchActivePage(offset: offset, limit: Self.activePageSize)
            guard !Task.isCancelled, generation == activePaging.generation, baseURL == base else { return }
            guard let page else { break }
            collected += page.threads
            guard let next = Self.nextActiveOffset(offset: offset, received: page.threads.count,
                                                    limit: Self.activePageSize, total: page.total) else {
                complete = true
                break
            }
            offset = next
        }
        activePaging.task = nil
        // A failed page keeps the threads read before (the list never loses them); a full run
        // replaces them, so threads settled or deleted meanwhile go away.
        var seen = Set<String>()
        activePaging.extras = (complete ? collected : collected + activePaging.extras).filter { seen.insert($0.id).inserted }
        if let snap = activePaging.base {
            let merged = withCreating(Self.mergingActive(snap, extras: activePaging.extras, excluding: closedThreadIds))
            if shell != merged { shell = merged }
        }
        if activePaging.rerun {
            activePaging.rerun = false
            if let snap = activePaging.base, Self.needsActivePaging(snap) { scheduleActivePaging() }
        }
    }
}
