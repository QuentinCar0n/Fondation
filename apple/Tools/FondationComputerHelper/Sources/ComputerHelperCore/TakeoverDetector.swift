import Foundation

/// Detects that the user took the Mac back during a bot turn.
///
/// Every input event the helper sees goes through `observe`. Events marked with
/// `EventMarker.value` are the helper's own and are ignored. Any other event refreshes
/// `lastUserEvent` (the daemon uses it for the auto-resume after 120 s idle) and, during an
/// active turn, sets the takeover mark. The mark stays until `clear()`, which `HelperState`
/// calls on `set_banner`, `set_stopped`, `ack_user_events` and `reset_banners` (see
/// `HelperState`).
public struct TakeoverDetector: Sendable, Equatable {
    public private(set) var takenOver: Bool = false
    public var lastUserEvent: Date?

    public init() {}

    /// Returns true when this event starts a takeover (the mark was not set before).
    public mutating func observe(userData: Int64, at: Date, turnActive: Bool) -> Bool {
        if EventMarker.isOwn(userData) { return false }
        if let last = lastUserEvent, last > at {
            // Out of order event: keep the newest time.
        } else {
            lastUserEvent = at
        }
        guard turnActive, !takenOver else { return false }
        takenOver = true
        return true
    }

    /// Drops the takeover mark. `lastUserEvent` is kept: the idle time still counts from the
    /// user's last real event.
    public mutating func clear() {
        takenOver = false
    }

    /// True once `after` seconds passed without a real user event (or none was ever seen).
    public func shouldAutoResume(now: Date, after: TimeInterval = 120) -> Bool {
        guard let last = lastUserEvent else { return true }
        return now.timeIntervalSince(last) >= after
    }

    /// `lastUserEvent` in milliseconds since 1970, as `lastUserEventMs` on the wire.
    public var lastUserEventMs: Int64? {
        lastUserEvent.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }
}
