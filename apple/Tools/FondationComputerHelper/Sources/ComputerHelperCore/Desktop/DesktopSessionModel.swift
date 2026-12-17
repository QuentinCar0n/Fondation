import Foundation
import Synchronization

// Remote desktop state that the UI and the controller share, pure so it is unit tested: the
// menu bar indicator's content, the pending consent requests and the capture state reported
// with `state` events.

/// What the menu bar indicator shows for the live sessions (`sessions` command).
public struct DesktopIndicatorModel: Sendable, Equatable {
    /// Shown while at least one session is live.
    public var visible: Bool
    /// Menu header, e.g. "Remote control: 2 devices".
    public var title: String
    /// One line per device, in arrival order; the same name twice shows once with a count.
    public var devices: [String]

    public static let stopAllTitle = "Stop all"
    public static let unnamedDevice = "Unknown device"

    public init(sessions: [DesktopSessionInfo]) {
        visible = !sessions.isEmpty
        var order: [String] = []
        var counts: [String: Int] = [:]
        for s in sessions {
            let trimmed = s.device.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = trimmed.isEmpty ? Self.unnamedDevice : String(trimmed.prefix(64))
            if counts[name] == nil { order.append(name) }
            counts[name, default: 0] += 1
        }
        devices = order.map { name in
            let n = counts[name] ?? 1
            return n > 1 ? "\(name) (\(n))" : name
        }
        let n = sessions.count
        title = n == 1 ? "Remote control: 1 device" : "Remote control: \(n) devices"
    }

    /// Title of the consent panel (the same words as the Mac app's notification and banner).
    public static func consentMessage(device: String) -> String {
        let trimmed = device.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "A device" : String(trimmed.prefix(64))
        return "\(name) wants to control this Mac"
    }
}

/// Pending consent requests by session. A request resolves once: the first of the user's
/// answer, the timeout and a cancel wins, later ones are ignored.
public final class DesktopConsentBook: Sendable {
    private let pending = Mutex<Set<String>>([])

    public init() {}

    /// True if `session` was not already pending (a repeated `consent` is ignored).
    public func begin(_ session: String) -> Bool {
        pending.withLock { $0.insert(session).inserted }
    }

    /// True for the first resolution of `session` only.
    public func resolve(_ session: String) -> Bool {
        pending.withLock { $0.remove(session) != nil }
    }

    /// Every pending session, removed (daemon gone: each is answered as denied).
    public func drain() -> [String] {
        pending.withLock { p in
            defer { p = [] }
            return p.sorted()
        }
    }

    public var count: Int { pending.withLock { $0.count } }
}

/// Capture state of the `state` event. `update` returns the event only when something changed.
public struct DesktopStreamState: Sendable, Equatable {
    public var capturing = false
    public var locked = false
    public var display: UInt32 = 0

    public init(capturing: Bool = false, locked: Bool = false, display: UInt32 = 0) {
        self.capturing = capturing
        self.locked = locked
        self.display = display
    }

    public var event: DesktopEvent { .state(capturing: capturing, locked: locked, display: display) }

    public mutating func update(capturing: Bool? = nil, locked: Bool? = nil, display: UInt32? = nil)
        -> DesktopEvent?
    {
        let before = self
        if let capturing { self.capturing = capturing }
        if let locked { self.locked = locked }
        if let display { self.display = display }
        return self == before ? nil : event
    }
}

/// Whether the hello line authenticates the connection: version 1 and the token of
/// `computer.token` (constant time, `TokenAuth.matches`).
public enum DesktopAuth {
    public static let protocolVersion = 1

    public static func accepts(_ command: DesktopCommand?, expectedToken: String?) -> Bool {
        guard case .hello(let version, let token) = command, version == protocolVersion else {
            return false
        }
        return TokenAuth.matches(token, expected: expectedToken)
    }
}
