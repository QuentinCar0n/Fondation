import Foundation

/// Order of the thread list and project folders, shared by the Mac sidebar and the iOS list so
/// both show the same order. Manual ranks live on the daemon (`reorder_threads`, T3 `pinOrderKey`
/// / `activeOrderKey`, fields `pin_order` / `active_order`): a drag on one device moves the row
/// on the other one too.
public enum ThreadListOrder {
    /// Pinned: threads never moved first (newest first), then the manual rank.
    public static func pinned(_ threads: [ThreadSummary]) -> [ThreadSummary] {
        let byRecent = threads.sorted(by: newer)
        let unranked = byRecent.filter { $0.pinOrder == nil }
        let ranked = byRecent.filter { $0.pinOrder != nil }.sorted { ($0.pinOrder ?? 0) < ($1.pinOrder ?? 0) }
        return unranked + ranked
    }

    /// Active: the manual rank first; a thread never moved goes just before the first ranked
    /// thread that is less recent than it, so new activity still rises to the top.
    public static func active(_ threads: [ThreadSummary]) -> [ThreadSummary] {
        let byRecent = threads.sorted(by: newer)
        var placed = byRecent.filter { $0.activeOrder != nil }.sorted { ($0.activeOrder ?? 0) < ($1.activeOrder ?? 0) }
        guard !placed.isEmpty else { return byRecent }
        for t in byRecent where t.activeOrder == nil {
            let i = placed.firstIndex { $0.updatedAtMs < t.updatedAtMs } ?? placed.count
            placed.insert(t, at: i)
        }
        return placed
    }

    /// Projects by their latest thread activity (T3 "Last user message"), then by name.
    public static func projectsByActivity(_ shell: ShellSnapshot?, settled: [ThreadSummary]) -> [Project] {
        guard let shell else { return [] }
        var latest: [String: Int64] = [:]
        for t in shell.activeThreads + settled { latest[t.projectId] = max(latest[t.projectId] ?? .min, t.updatedAtMs) }
        return shell.projects.sorted { a, b in
            let ta = latest[a.id] ?? .min, tb = latest[b.id] ?? .min
            if ta != tb { return ta > tb }
            if a.name != b.name { return a.name < b.name }
            return a.id < b.id
        }
    }

    /// Two-level list shared by the iOS list and the Mac sidebar: standalone chats (the hidden
    /// "No project" project, or a project the shell does not list) first, then one group per
    /// project that has threads, in the order of `projects`. Threads keep the `active` order.
    public struct Organized: Equatable, Sendable {
        public struct Group: Equatable, Sendable, Identifiable {
            public let project: Project
            public let threads: [ThreadSummary]
            public var id: String { project.id }
            /// Latest activity in the group (the time shown on the project row).
            public var lastActivityMs: Int64 { threads.map(\.updatedAtMs).max() ?? project.updatedAtMs }
        }
        public var chats: [ThreadSummary] = []
        public var projects: [Group] = []
    }

    /// A thread with no real project: the built-in "No project" one, or a project id the shell does not know.
    public static func isStandalone(_ thread: ThreadSummary, knownProjects: Set<String>) -> Bool {
        thread.projectId == Project.noProjectId || !knownProjects.contains(thread.projectId)
    }

    /// `projects` gives the folder order (by activity, manual, ...); the "No project" entry is skipped.
    public static func organize(_ threads: [ThreadSummary], projects: [Project]) -> Organized {
        let real = projects.filter { !$0.isNoProject }
        let known = Set(real.map(\.id))
        var byProject: [String: [ThreadSummary]] = [:]
        var chats: [ThreadSummary] = []
        for t in threads {
            if isStandalone(t, knownProjects: known) { chats.append(t) } else { byProject[t.projectId, default: []].append(t) }
        }
        var out = Organized()
        out.chats = active(chats)
        out.projects = real.compactMap { p in
            guard let ts = byProject[p.id], !ts.isEmpty else { return nil }
            return Organized.Group(project: p, threads: active(ts))
        }
        return out
    }

    /// Order after moving `id` just before `before` (nil: to the end) in `current`.
    public static func moving(_ id: String, before: String?, in current: [String]) -> [String] {
        var order = current.filter { $0 != id }
        if let before, let i = order.firstIndex(of: before) { order.insert(id, at: i) } else { order.append(id) }
        return order
    }

    private static func newer(_ a: ThreadSummary, _ b: ThreadSummary) -> Bool {
        a.updatedAtMs != b.updatedAtMs ? a.updatedAtMs > b.updatedAtMs : a.id < b.id
    }
}
