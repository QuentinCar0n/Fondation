import Foundation

/// Where the reader was in each thread: the row at the top of the viewport and how far it was
/// scrolled past. Saved while the user scrolls (the caller debounces), read back when a thread
/// reopens after a crash or a kill (`LaunchSession`), so the relaunch lands on the same message
/// instead of the end of the thread. A normal open still starts at the end.
public struct ThreadScrollMemory: @unchecked Sendable { // UserDefaults is thread-safe
    public struct Position: Codable, Equatable, Sendable {
        /// Row (timeline block) id at the top of the viewport.
        public var rowId: String
        /// Ordinal of the row's first item: lets the app load the page around it when the row is
        /// older than the first page of the thread.
        public var ordinal: UInt64?
        /// Viewport top minus the row top, in points (positive once the row is partly scrolled past).
        public var offset: Double
        /// The reader was at the end of the thread: nothing to restore, the thread opens at its end.
        public var atEnd: Bool
        public var savedAtMs: Int64

        public init(rowId: String, ordinal: UInt64?, offset: Double, atEnd: Bool,
                    savedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
            self.rowId = rowId
            self.ordinal = ordinal
            self.offset = offset
            self.atEnd = atEnd
            self.savedAtMs = savedAtMs
        }
    }

    /// Threads remembered at most; the oldest positions go first.
    public static let limit = 50

    public static let shared = ThreadScrollMemory()

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "fondation.threadScroll") {
        self.defaults = defaults
        self.key = key
    }

    private func load() -> [String: Position] {
        guard let data = defaults.data(forKey: key),
              let map = try? JSONDecoder().decode([String: Position].self, from: data) else { return [:] }
        return map
    }

    public func position(threadId: String) -> Position? {
        load()[threadId]
    }

    public func save(_ position: Position, threadId: String) {
        var map = load()
        if map[threadId] == position { return }
        map[threadId] = position
        if map.count > Self.limit {
            let drop = map.sorted { $0.value.savedAtMs < $1.value.savedAtMs }.prefix(map.count - Self.limit)
            for (id, _) in drop { map[id] = nil }
        }
        if let data = try? JSONEncoder().encode(map) { defaults.set(data, forKey: key) }
    }

    public func forget(threadId: String) {
        var map = load()
        guard map.removeValue(forKey: threadId) != nil else { return }
        if let data = try? JSONEncoder().encode(map) { defaults.set(data, forKey: key) }
    }

    /// The position to restore for the thread reopened after an unclean end (`LaunchSession.begin()`),
    /// nil after a clean quit, for a thread never scrolled, or when the reader was at its end.
    public func restoreTarget(after place: LaunchSession.Place?) -> (threadId: String, position: Position)? {
        guard let place, let p = position(threadId: place.threadId), !p.atEnd else { return nil }
        return (place.threadId, p)
    }
}
