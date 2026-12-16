import Foundation

/// Remembers which thread is open, so a relaunch after a crash (or a kill) reopens it instead of
/// the usual first screen. A clean end (quit on macOS, going to the background on iOS) clears the
/// "running" mark: the next launch then behaves as usual.
public struct LaunchSession: @unchecked Sendable { // UserDefaults is thread-safe
    /// Where the user was when the previous run ended unexpectedly.
    public struct Place: Equatable, Sendable {
        public let threadId: String
        /// The daemon the thread belongs to: never restored against another environment.
        public let baseURL: String
    }

    private let defaults: UserDefaults
    private let prefix: String

    public static let shared = LaunchSession()

    public init(defaults: UserDefaults = .standard, prefix: String = "fondation.launchSession.") {
        self.defaults = defaults
        self.prefix = prefix
    }

    private var runningKey: String { prefix + "running" }
    private var threadKey: String { prefix + "threadId" }
    private var baseKey: String { prefix + "baseURL" }
    private var endedAtKey: String { prefix + "endedAt" }

    /// Call once per launch, before anything selects a thread. Returns the place to reopen when the
    /// previous run did not end cleanly, then marks this run as running.
    public func begin() -> Place? {
        guard beginRun(), let thread = defaults.string(forKey: threadKey), !thread.isEmpty,
              let base = defaults.string(forKey: baseKey) else { return nil }
        return Place(threadId: thread, baseURL: base)
    }

    /// Marks this run as running. Returns whether the previous run ended unexpectedly (crash, kill,
    /// force quit). Call once per launch.
    public func beginRun() -> Bool {
        let unclean = defaults.bool(forKey: runningKey)
        defaults.set(true, forKey: runningKey)
        return unclean
    }

    /// The app is running again (iOS: back from the background).
    public func resume() {
        defaults.set(true, forKey: runningKey)
    }

    /// The app is quitting or going to the background on purpose.
    public func endCleanly(at date: Date = Date()) {
        defaults.set(false, forKey: runningKey)
        defaults.set(date.timeIntervalSince1970, forKey: endedAtKey)
    }

    /// When the previous run last ended cleanly (iOS: went to the background). A cold launch shortly
    /// after it means iOS evicted the app from memory (`ThreadScrollRestore.trigger`).
    public func lastCleanEnd() -> Date? {
        guard defaults.object(forKey: endedAtKey) != nil else { return nil }
        return Date(timeIntervalSince1970: defaults.double(forKey: endedAtKey))
    }

    /// The thread on screen; nil for a draft or no thread.
    public func remember(threadId: String?, baseURL: URL) {
        if let threadId, !threadId.isEmpty {
            defaults.set(threadId, forKey: threadKey)
            defaults.set(baseURL.absoluteString, forKey: baseKey)
        } else {
            defaults.removeObject(forKey: threadKey)
        }
    }
}

extension FondationStoreViewModel {
    /// Reopens `place` when it belongs to this daemon and the thread is still known here (cached
    /// shell). Returns whether it did; never selects a thread that no longer exists.
    @discardableResult
    public func restore(_ place: LaunchSession.Place?) -> Bool {
        guard let place, place.baseURL == baseURL.absoluteString else { return false }
        let known = (shell?.activeThreads ?? []).contains { $0.id == place.threadId }
            || settledThreads.contains { $0.id == place.threadId }
        guard known else { return false }
        draftRequested = false
        selectedThreadId = place.threadId
        return true
    }
}
