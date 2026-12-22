import Foundation

/// Offline-first thread opening: the latest messages of each thread this device showed stay on
/// disk, so a thread opens at once with its transcript while the daemon is still out of reach
/// (cold launch, relay tunnel reopening, Mac asleep). The page fetched from the daemon replaces
/// it as soon as it arrives (`loadThread` merges by item id, so rows do not jump).
///
/// One file per (daemon URL, thread), under Caches, written with
/// `completeFileProtectionUntilFirstUserAuthentication` on iOS. Only the last `maxItems` items
/// are kept. Never logs content.
public enum ThreadPageCache {
    /// Items kept per thread: enough for a screenful of history and a few turns above it.
    public static let maxItems = 120
    /// Threads kept per daemon; the least recently written go first.
    public static let maxThreads = 80

    /// Writes happen on iOS only: the Mac talks to a daemon on the same machine, and keeps its
    /// copies in memory (`RecentThreadPages`).
    public static var enabled: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    /// Where the copies are not written to disk, the store keeps them in memory (`RecentThreadPages`).
    static var keepsInMemory: Bool { !enabled }

    private static let queue = DispatchQueue(label: "fondation.thread-page-cache", qos: .utility)

    nonisolated(unsafe) static var rootOverride: URL?

    static var root: URL {
        if let rootOverride { return rootOverride }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("fondation-thread-cache-v1", isDirectory: true)
    }

    static func directory(for base: URL) -> URL {
        let key = DaemonIdentity.key(base).map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return root.appendingPathComponent(String(key), isDirectory: true)
    }

    static func fileURL(base: URL, threadId: String) -> URL {
        let safe = threadId.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_" }
        return directory(for: base).appendingPathComponent(String(safe) + ".json")
    }

    private struct Entry: Codable {
        let baseURL: String
        let savedAtMs: Int64
        let page: TimelinePage
    }

    /// The last page saved for this thread on this daemon, or nil.
    public static func load(base: URL, threadId: String) -> TimelinePage? {
        guard let data = try? Data(contentsOf: fileURL(base: base, threadId: threadId)),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              DaemonIdentity.same(entry.baseURL, base), entry.page.thread.id == threadId else { return nil }
        return entry.page
    }

    /// Keeps only the newest `maxItems` items; the page then says it has earlier items.
    static func trimmed(_ page: TimelinePage, maxItems: Int = ThreadPageCache.maxItems) -> TimelinePage {
        guard page.items.count > maxItems else { return page }
        let items = Array(page.items.suffix(maxItems))
        let first = items.first?.ordinal ?? 1
        return TimelinePage(thread: page.thread, items: items, hasEarlier: true,
                            gapBeforeOrdinal: first > 1 ? first : nil, totalItems: page.totalItems)
    }

    /// Saves the page in the background (encoding a long page is not free).
    public static func save(_ page: TimelinePage, base: URL) {
        let small = trimmed(page)
        queue.async { write(small, base: base) }
    }

    /// Synchronous save, for tests.
    static func write(_ page: TimelinePage, base: URL) {
        let entry = Entry(baseURL: base.absoluteString, savedAtMs: Int64(Date().timeIntervalSince1970 * 1000), page: trimmed(page))
        guard let data = FondationLog.attempt(.persistence, "thread_page_cache.encode", { try JSONEncoder().encode(entry) }) else { return }
        let dir = directory(for: base)
        FondationLog.attempt(.persistence, "thread_page_cache.write") {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: fileURL(base: base, threadId: page.thread.id), options: writeOptions)
        }
        prune(dir)
    }

    /// The thread is gone from the daemon: forget its copy.
    public static func remove(base: URL, threadId: String) {
        let url = fileURL(base: base, threadId: threadId)
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Wait for pending writes (tests).
    static func drain() { queue.sync {} }

    static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        return [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        return [.atomic]
        #endif
    }

    private static func prune(_ dir: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys),
              files.count > maxThreads else { return }
        let dated = files.map { f in
            (f, (try? f.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast)
        }
        for (f, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - maxThreads) {
            try? FileManager.default.removeItem(at: f)
        }
    }
}

/// Why the daemon cannot be reached, in words for the thread's connection status. Built from what
/// the app knows: the network path, the Fondation Connect tunnel's last failure and the last
/// request error. nil when nothing explains it yet.
public enum ConnectionTrouble: Equatable, Sendable {
    case noNetwork
    case macUnreachable(String)
    case relayDown
    case notRunning(String)
    case other(String)

    public static func classify(machine: String, networkAvailable: Bool, relayFailure: String?, requestError: String?) -> ConnectionTrouble? {
        if !networkAvailable { return .noNetwork }
        if let r = relayFailure?.lowercased(), !r.isEmpty {
            if r.contains("not reachable") { return .macUnreachable(machine) }
            if r.contains("relay is offline") || r.contains("relay login") || r.contains("rate limit") { return .relayDown }
            return .other(relayFailure ?? "")
        }
        if let e = requestError?.lowercased(), !e.isEmpty {
            if e.contains("could not connect to the server") || e.contains("connection refused") {
                return .notRunning(machine)
            }
            if e.contains("offline") || e.contains("network connection was lost") { return .noNetwork }
            if e.contains("timed out") { return .macUnreachable(machine) }
            return .other(requestError ?? "")
        }
        return nil
    }

    /// One line under "Can't reach <machine>".
    public var message: String {
        switch self {
        case .noNetwork: return "This device is offline. Check Wi-Fi or cellular data."
        case .macUnreachable(let m): return "\(m) may be asleep or offline. Wake it, or check that Fondation is open."
        case .relayDown: return "Fondation Connect is not answering. The app keeps retrying."
        case .notRunning(let m): return "Fondation is not running on \(m), or it is asleep."
        case .other(let s): return s
        }
    }
}
