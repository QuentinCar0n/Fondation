import Foundation

/// Delay before the next reconnect attempt, shared by the relay tunnel and the store's event
/// stream. A value type with an injectable random source, so the policy is unit tested.
///
/// - The first retry after a working link is almost immediate (the session resumes).
/// - Then exponential from `base`, capped at `cap`, plus up to 25 % jitter so many devices
///   that lost the same Mac do not hit the relay in lockstep.
/// - `hostOffline`: the relay answered but the Mac is not there (daemon restarting, Mac
///   waking up). Retrying is cheap and the Mac usually comes back within seconds, so the
///   delay stays short (`hostOfflineCap`) instead of growing to `cap`.
public struct ReconnectBackoff: Sendable, Equatable {
    public var base: TimeInterval
    public var cap: TimeInterval
    public var firstRetry: TimeInterval
    public var hostOfflineCap: TimeInterval
    /// Consecutive failed attempts since the last success.
    public private(set) var failures = 0

    public init(base: TimeInterval = 1, cap: TimeInterval = 8, firstRetry: TimeInterval = 0.3, hostOfflineCap: TimeInterval = 2) {
        self.base = base
        self.cap = cap
        self.firstRetry = firstRetry
        self.hostOfflineCap = hostOfflineCap
    }

    /// Records a failure and returns the delay before the next attempt. `random` is in 0...1.
    public mutating func next(hostOffline: Bool = false, random: Double = Double.random(in: 0...1)) -> TimeInterval {
        failures += 1
        let raw: TimeInterval
        if failures == 1 {
            raw = firstRetry
        } else {
            let exp = base * pow(2, Double(min(failures - 1, 16)))
            raw = min(hostOffline ? hostOfflineCap : cap, exp)
        }
        return raw + raw * 0.25 * min(max(random, 0), 1)
    }

    /// A link came up: the next drop retries at once again.
    public mutating func reset() { failures = 0 }
}
