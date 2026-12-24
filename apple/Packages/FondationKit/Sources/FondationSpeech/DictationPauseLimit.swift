import Foundation

/// How long a take stays paused before it ends by itself, saved (owner decision, #19). Past that time, only a
/// tap on Resume opens the microphone again.
///
/// iOS suspends the app during a long pause, and the tap on Resume in the Live Activity is what wakes it up:
/// the monitor of the pause then runs before the tap is handled. So the first seconds after a hole in its
/// turns never end the take.
struct DictationPauseLimit {
    static let seconds: Double = 600
    /// Longer than this between two turns (0.25 s apart), or before the first one: the app was suspended.
    static let suspendedSeconds: Double = 5
    /// Time left to the tap after the app woke up.
    static let tapSeconds: Double = 3

    private var lastTurn: Date?
    private var wokeAt: Date?

    /// One turn of the monitor during a pause that began at `since`. True when the take must end.
    mutating func isOver(since: Date, limit: Double, now: Date) -> Bool {
        if now.timeIntervalSince(max(lastTurn ?? since, since)) > Self.suspendedSeconds { wokeAt = now }
        lastTurn = now
        guard now.timeIntervalSince(since) >= limit else { return false }
        return wokeAt.map { now.timeIntervalSince($0) >= Self.tapSeconds } ?? true
    }
}
