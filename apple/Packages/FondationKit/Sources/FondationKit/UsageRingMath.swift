import Foundation

/// Pure rules behind the iPhone usage ring and Usage page (`GET /api/usage/limits`):
/// which limit is the most constrained, when the ring turns orange or red, and the short
/// texts of each row. Kept here so they are unit tested.
public enum UsageRingMath {
    /// Colour band of a used percent: accent below 80 %, orange from 80 %, red from 95 %.
    public enum Level: Equatable, Sendable {
        case normal, warning, critical
    }

    public static func level(usedPercent: Double) -> Level {
        if usedPercent >= 95 { return .critical }
        if usedPercent >= 80 { return .warning }
        return .normal
    }

    /// Used percent clamped to 0...100. A window whose reset time has passed is back to 0.
    public static func effectiveUsed(_ usedPercent: Double, resetsAtMs: Int64?, nowMs: Int64) -> Double {
        if let r = resetsAtMs, r <= nowMs { return 0 }
        return max(0, min(100, usedPercent))
    }

    /// One limit window of one account, as the ring compares them.
    public struct Candidate: Equatable, Sendable {
        public let id: String
        public let usedPercent: Double
        public let resetsAtMs: Int64?
        public init(id: String, usedPercent: Double, resetsAtMs: Int64?) {
            self.id = id
            self.usedPercent = usedPercent
            self.resetsAtMs = resetsAtMs
        }
    }

    /// The most constrained window: highest effective used percent; on a tie, the one that
    /// resets last (it stays constrained longer). Nil when there is none.
    public static func mostConstrained(_ candidates: [Candidate], nowMs: Int64) -> Candidate? {
        candidates.max { a, b in
            let ua = effectiveUsed(a.usedPercent, resetsAtMs: a.resetsAtMs, nowMs: nowMs)
            let ub = effectiveUsed(b.usedPercent, resetsAtMs: b.resetsAtMs, nowMs: nowMs)
            if ua != ub { return ua < ub }
            return (a.resetsAtMs ?? .max) < (b.resetsAtMs ?? .max)
        }
    }

    /// "2h 14m", "3d 4h", "12m", "now". Nil without a reset time.
    public static func countdown(resetsAtMs: Int64?, nowMs: Int64) -> String? {
        guard let r = resetsAtMs else { return nil }
        let s = Int((r - nowMs) / 1000)
        if s <= 0 { return "now" }
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return h > 0 ? "\(d)d \(h)h" : "\(d)d" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(max(1, m))m"
    }

    /// Length of a window in words ("5-hour window", "7-day window"). Nil when unknown.
    public static func spanLabel(minutes: Int?) -> String? {
        guard let m = minutes, m > 0 else { return nil }
        if m % 1440 == 0 {
            let d = m / 1440
            return d == 1 ? "Daily window" : (d >= 28 && d <= 31 ? "Monthly window" : "\(d)-day window")
        }
        if m % 60 == 0 { return "\(m / 60)-hour window" }
        return "\(m)-minute window"
    }

    /// Why an account shows no limits, from the daemon's error text.
    public enum AccountIssue: Equatable, Sendable {
        case notSignedIn, signInExpired, usageAccessOff, unreachable, other
        public var title: String {
            switch self {
            case .notSignedIn: "Not signed in"
            case .signInExpired: "Sign-in expired"
            case .usageAccessOff: "Usage access off for this account"
            case .unreachable: "Provider unreachable"
            case .other: "Limits unavailable"
            }
        }
    }

    public static func issue(for message: String?) -> AccountIssue {
        let m = (message ?? "").lowercased()
        if m.contains("usage access") { return .usageAccessOff }
        if m.contains("expired") { return .signInExpired }
        if m.contains("sign in") || m.contains("not signed") || m.contains("log in") { return .notSignedIn }
        if m.contains("could not reach") || m.contains("did not answer") || m.contains("timed out") { return .unreachable }
        return .other
    }

    /// VoiceOver text of the ring.
    public static func accessibilityLabel(usedPercent: Double?, account: String?, window: String?) -> String {
        guard let usedPercent, let account, let window else { return "Usage, no limits reported" }
        return "Usage, \(Int(usedPercent.rounded()))% of \(account) \(window) limit used"
    }
}
