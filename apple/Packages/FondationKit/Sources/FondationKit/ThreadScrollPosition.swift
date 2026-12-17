import Foundation

/// Reading position in a thread: the timeline row at the top of the screen and how far the screen
/// is scrolled past its top. Saved per (daemon, thread) while the user scrolls, and put back when
/// the app comes back after a crash, a kill or iOS evicting it from memory (see
/// `ThreadScrollRestore.trigger`). A normal open still starts at the bottom of the thread.
public struct ThreadScrollPosition: Codable, Equatable, Sendable {
    public var threadId: String
    public var baseURL: String
    /// Timeline row at the top of the screen (a block id).
    public var rowId: String
    /// First item of that row and its ordinal: they find the row again when its id changed, and
    /// tell whether it is older than the page on screen.
    public var itemId: String?
    public var ordinal: UInt64?
    /// Points from the top of the row to the top of the visible area (positive: the row starts
    /// above the screen).
    public var offset: Double
    /// At the end of the thread: nothing to restore, a thread opens at its end anyway.
    public var atEnd: Bool
    public var savedAtMs: Int64

    public init(threadId: String, baseURL: String, rowId: String, itemId: String?, ordinal: UInt64?,
                offset: Double, atEnd: Bool, savedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.threadId = threadId
        self.baseURL = baseURL
        self.rowId = rowId
        self.itemId = itemId
        self.ordinal = ordinal
        self.offset = offset
        self.atEnd = atEnd
        self.savedAtMs = savedAtMs
    }

    /// Same place on screen (the save time and sub-point offsets aside).
    func samePlace(as other: ThreadScrollPosition) -> Bool {
        threadId == other.threadId && baseURL == other.baseURL && rowId == other.rowId && atEnd == other.atEnd
            && (atEnd || abs(offset - other.offset) < 1)
    }
}

/// When and how a saved position is put back.
public enum ThreadScrollRestore {
    /// Why this launch restores the last place.
    public enum Trigger: String, Equatable, Sendable {
        /// The previous run crashed or was killed in the foreground.
        case crash
        /// The previous run went to the background shortly before this cold launch: iOS evicted it
        /// from memory (or the user closed it from the app switcher). It comes back like a warm resume.
        case evicted
    }

    /// `uncleanExit`: `LaunchSession.beginRun()`. `lastCleanEnd`: when the previous run went to the
    /// background (`LaunchSession.lastCleanEnd()`). `window`: how long a backgrounded app keeps its
    /// screen (MobileLaunchRoute.resetAfter). nil: a normal launch.
    public static func trigger(uncleanExit: Bool, lastCleanEnd: Date?, now: Date = Date(),
                               window: TimeInterval) -> Trigger? {
        if uncleanExit { return .crash }
        guard let end = lastCleanEnd else { return nil }
        let since = now.timeIntervalSince(end)
        return since >= 0 && since <= window ? .evicted : nil
    }

    /// What to do with the page on screen.
    public enum Plan: Equatable, Sendable {
        /// Put this row at the top, scrolled `offset` points past its top.
        case row(String, offset: Double)
        /// The row is older than the page: load the previous page, then plan again.
        case loadEarlier
        /// The page is the offline copy: wait a little for the daemon's page.
        case wait
        /// Give up: the thread stays at its end.
        case bottom
    }

    /// Earlier pages loaded at most to reach the saved row (80 items each).
    public static let maxEarlierLoads = 5
    /// How long an offline copy of the page is trusted to be replaced by the daemon's page.
    public static let liveWait: TimeInterval = 4

    /// `rows`: the timeline's block rows in order, with the ids of their items.
    public static func plan(_ saved: ThreadScrollPosition, rows: [(id: String, itemIds: [String])],
                            firstOrdinal: UInt64?, hasEarlier: Bool, pageIsCached: Bool, waited: TimeInterval,
                            earlierLoads: Int, maxEarlierLoads: Int = maxEarlierLoads) -> Plan {
        if saved.atEnd { return .bottom }
        if rows.contains(where: { $0.id == saved.rowId }) { return .row(saved.rowId, offset: saved.offset) }
        if let item = saved.itemId, let row = rows.first(where: { $0.itemIds.contains(item) }) {
            // The row was regrouped (a run finished, the page was cut inside a run): its item is still
            // there, the offset inside the row is approximate.
            return .row(row.id, offset: saved.offset)
        }
        if pageIsCached && waited < liveWait { return .wait }
        if hasEarlier, let o = saved.ordinal, let first = firstOrdinal, o < first, earlierLoads < maxEarlierLoads {
            return .loadEarlier
        }
        return .bottom
    }
}

/// Saved reading positions, one per (daemon, thread). Writes are debounced (a scroll reports every
/// frame) and go to UserDefaults, which outlives a kill of the process once written. At most
/// `maxEntries` threads are kept; the oldest go first.
@MainActor
public final class ThreadScrollPositions {
    public static let shared = ThreadScrollPositions()

    private let defaults: UserDefaults
    private let key: String
    let maxEntries: Int
    let debounce: TimeInterval
    private var stored: [String: ThreadScrollPosition]
    private var pending: [String: ThreadScrollPosition] = [:]
    private var flushTask: Task<Void, Never>?
    /// Thread whose saved position waits to be restored: what the screen reports meanwhile (the end
    /// of the thread, before the restore) does not replace it.
    private var armedThread: String?
    private var armedUntil: Date = .distantPast
    private(set) var writes = 0

    public init(defaults: UserDefaults = .standard, key: String = "fondation.scrollPositions.v1",
                maxEntries: Int = 60, debounce: TimeInterval = 0.5) {
        self.defaults = defaults
        self.key = key
        self.maxEntries = maxEntries
        self.debounce = debounce
        if let data = defaults.data(forKey: key),
           let list = try? JSONDecoder().decode([ThreadScrollPosition].self, from: data) {
            stored = Dictionary(list.map { (Self.entryKey($0.baseURL, $0.threadId), $0) }, uniquingKeysWith: { a, b in
                a.savedAtMs >= b.savedAtMs ? a : b
            })
        } else {
            stored = [:]
        }
    }

    static func entryKey(_ base: String, _ thread: String) -> String { base + "\n" + thread }

    /// The last position seen for this thread, written or still pending.
    public func position(threadId: String, baseURL: String) -> ThreadScrollPosition? {
        let k = Self.entryKey(baseURL, threadId)
        return pending[k] ?? stored[k]
    }

    /// The screen moved. Cheap: a dictionary write, the disk write follows `debounce` later.
    public func note(_ p: ThreadScrollPosition) {
        if isArmed(p.threadId) { return }
        let k = Self.entryKey(p.baseURL, p.threadId)
        if let last = pending[k] ?? stored[k], last.samePlace(as: p) { return }
        pending[k] = p
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        let delay = debounce
        flushTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self else { return }
            self.flushTask = nil
            self.flush()
        }
    }

    /// The debounced write waiting to run, if any (tests await it instead of sleeping).
    var pendingFlush: Task<Void, Never>? { flushTask }

    /// Writes what is pending now (going to the background, tests).
    public func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return }
        for (k, p) in pending { stored[k] = p }
        pending.removeAll()
        if stored.count > maxEntries {
            let drop = stored.sorted { $0.value.savedAtMs < $1.value.savedAtMs }.prefix(stored.count - maxEntries)
            for (k, _) in drop { stored[k] = nil }
        }
        guard let data = try? JSONEncoder().encode(Array(stored.values)) else { return }
        defaults.set(data, forKey: key)
        writes += 1
    }

    /// The thread is gone: forget its position.
    public func forget(threadId: String, baseURL: String) {
        let k = Self.entryKey(baseURL, threadId)
        pending[k] = nil
        guard stored.removeValue(forKey: k) != nil else { return }
        if let data = try? JSONEncoder().encode(Array(stored.values)) { defaults.set(data, forKey: key) }
    }

    // MARK: Restore

    /// This launch reopens `threadId` after a crash or an eviction: its saved position is kept
    /// until `finishRestore` (or `ttl` seconds, if the screen never got to it).
    public func arm(threadId: String, ttl: TimeInterval = 30, now: Date = Date()) {
        armedThread = threadId
        armedUntil = now.addingTimeInterval(ttl)
    }

    public func isArmed(_ threadId: String, now: Date = Date()) -> Bool {
        guard let t = armedThread, t == threadId else { return false }
        if now > armedUntil { armedThread = nil; return false }
        return true
    }

    /// The position to restore for this thread, when this launch armed it; nil otherwise. A position
    /// at the end of the thread restores nothing (and disarms).
    public func restoreTarget(threadId: String, baseURL: String, now: Date = Date()) -> ThreadScrollPosition? {
        guard isArmed(threadId, now: now) else { return nil }
        guard let p = position(threadId: threadId, baseURL: baseURL), !p.atEnd else {
            finishRestore(threadId: threadId)
            return nil
        }
        return p
    }

    /// The restore is done (or given up): the screen's position is saved again.
    public func finishRestore(threadId: String) {
        if armedThread == threadId { armedThread = nil }
    }
}
