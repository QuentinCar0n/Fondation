import Foundation

/// One connection model for every screen of the iPhone app (design review IOS-1). Three levels,
/// one set of delays, one set of words:
/// - calm: connected, or a drop shorter than `graceSeconds`. Nothing shows; cached content stays usable.
/// - reconnecting: down for `graceSeconds` to `offlineAfterSeconds`. One capsule, "Reconnecting to <Mac>".
/// - offline: down for longer, or the device itself has no network. The capsule grows into a card,
///   "<Mac> is offline" or "This iPhone is offline", with Retry and Computers.
/// Pure value: the app feeds it the store's state and the network path, and asks for the level
/// at a given time. `nextChange(after:)` says when the level will change by itself.
public struct ConnectionPresence: Equatable, Sendable {
    public enum Level: Int, Comparable, Sendable {
        case calm, reconnecting, offline
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    /// A drop shorter than this never shows (back from the background, tunnel resuming).
    public static let graceSeconds: TimeInterval = 3
    /// After this long down, the capsule becomes the offline card.
    public static let offlineAfterSeconds: TimeInterval = 20

    /// When the connection was lost, nil while it is up.
    public private(set) var downSince: Date?
    /// False when the device has no network path at all (`NWPathMonitor`).
    public private(set) var deviceOnline = true
    /// True once the daemon answered since launch: the first attempt says "Connecting", later ones "Reconnecting".
    public private(set) var everConnected = false
    /// Delay before the offline card (a test hook can shorten it).
    public var offlineAfter: TimeInterval
    public var grace: TimeInterval

    public init(grace: TimeInterval = ConnectionPresence.graceSeconds,
                offlineAfter: TimeInterval = ConnectionPresence.offlineAfterSeconds) {
        self.grace = grace
        self.offlineAfter = offlineAfter
    }

    /// Feeds the latest state. `lostAt` is when the store itself saw the drop, when known: the grace
    /// then counts from there rather than from when the app noticed.
    public mutating func update(connected: Bool, deviceOnline: Bool, now: Date, lostAt: Date? = nil) {
        self.deviceOnline = deviceOnline
        if connected {
            downSince = nil
            everConnected = true
        } else if downSince == nil {
            downSince = min(lostAt ?? now, now)
        }
    }

    /// Time down at `now`, 0 while connected.
    public func elapsed(at now: Date) -> TimeInterval {
        downSince.map { max(0, now.timeIntervalSince($0)) } ?? 0
    }

    public func level(at now: Date) -> Level {
        guard downSince != nil else { return .calm }
        let t = elapsed(at: now)
        if t < grace { return .calm }
        if !deviceOnline || t >= offlineAfter { return .offline }
        return .reconnecting
    }

    /// Next time the level changes with no new input, nil when it no longer changes by itself.
    public func nextChange(after now: Date) -> Date? {
        guard let since = downSince else { return nil }
        for edge in [grace, offlineAfter] where since.addingTimeInterval(edge) > now {
            return since.addingTimeInterval(edge)
        }
        return nil
    }

    // MARK: Words

    /// Title of the capsule or card, nil when calm. `machine` is the Mac's name, never an address.
    public func title(at now: Date, machine: String, device: String = "iPhone") -> String? {
        switch level(at: now) {
        case .calm: return nil
        case .reconnecting: return everConnected ? "Reconnecting to \(machine)" : "Connecting to \(machine)"
        case .offline: return deviceOnline ? "\(machine) is offline" : "This \(device) is offline"
        }
    }

    /// One-line cause under the offline title.
    public static func cause(_ trouble: ConnectionTrouble?, deviceOnline: Bool) -> String {
        if !deviceOnline { return ConnectionTrouble.noNetwork.message }
        return trouble?.message ?? "The app keeps retrying. Messages you send now wait on this device."
    }

    /// Elapsed time as "0:12", in tabular digits on screen.
    public static func clock(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// Short word for a compact pill next to a title: "Reconnecting" or "Offline".
    public static func shortWord(_ level: Level) -> String? {
        switch level {
        case .calm: return nil
        case .reconnecting: return "Reconnecting"
        case .offline: return "Offline"
        }
    }
}

/// Name shown for a machine reached through a loopback address: never "127.0.0.1".
public enum ConnectionMachineName {
    /// `label` as saved, unless it is a loopback address; then `relayName` (the account machine
    /// behind the Fondation Connect port), else "your Mac".
    public static func display(_ label: String, relayName: String?) -> String {
        let l = label.lowercased()
        let loopback = l.hasPrefix("127.0.0.1") || l.hasPrefix("localhost") || l.hasPrefix("[::1]") || l.hasPrefix("::1")
            || l.contains("://127.0.0.1") || l.contains("://localhost")
        guard loopback else { return label }
        if let relayName, !relayName.isEmpty { return relayName }
        return "your Mac"
    }
}
