import FondationKit
import Foundation

// Guided setup of Fondation Computer Helper's permissions for remote desktop (Mac Settings >
// Remote desktop, "Set up"). Pure state: the Mac app feeds it the helper's answers and what the
// person did (asked, came back from System Settings, helper relaunched) and draws what it says.
// The remote desktop needs Screen Recording (to show the screen) and Accessibility (to drive the
// pointer and keyboard). Input Monitoring is only for bots (the takeover tap) and stays in the
// bots permissions sheet.

/// One permission of the helper that remote desktop needs, in setup order.
public enum HelperSetupPermission: String, CaseIterable, Sendable, Identifiable {
    case screenRecording, accessibility

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        }
    }

    public var detail: String {
        switch self {
        case .screenRecording: "Shows this Mac's screen on your iPhone and iPad."
        case .accessibility: "Moves the pointer and types for you from your iPhone and iPad."
        }
    }

    /// The pane in System Settings > Privacy & Security.
    public var pane: String {
        switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        }
    }

    public var settingsURL: URL? {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    /// The kind the helper's `request-permission` takes.
    public var helperArgument: String {
        switch self {
        case .screenRecording: "screen-recording"
        case .accessibility: "accessibility"
        }
    }
}

/// What a permission row shows.
public enum HelperSetupState: Equatable, Sendable {
    /// The helper has not answered yet.
    case unknown
    case granted
    case missing
    /// Still off after the person turned it on: most likely an old entry of another copy of the
    /// helper (a reinstall signed differently). Off and on again, or remove and add it back.
    case stale
}

/// The headline of the page and the sheet.
public enum HelperSetupSummary: Equatable, Sendable {
    case checking
    /// The helper does not start or does not answer.
    case helperOff
    case ready
    case left(Int)

    public var title: String {
        switch self {
        case .checking: "Checking permissions…"
        case .helperOff: "Fondation Computer Helper is not responding"
        case .ready: "Remote desktop is ready"
        case .left(let n): n == 1 ? "1 permission left" : "\(n) permissions left"
        }
    }
}

public struct HelperPermissionSetup: Equatable, Sendable {
    /// After the person comes back to Fondation, how long a permission may stay off before the
    /// page calls the entry stale.
    public static let staleDelay: TimeInterval = 6
    /// Without a return seen (Fondation stayed in front), the same after this long.
    public static let staleFallback: TimeInterval = 60
    /// Screen Recording applies after a relaunch of the helper: relaunched this long after the
    /// person comes back, when it is still off.
    public static let relaunchDelay: TimeInterval = 2
    /// The helper not answering this long after the page opened: "not responding".
    public static let helperTimeout: TimeInterval = 15

    /// nil until the first answer of the helper.
    public private(set) var running: Bool?
    public private(set) var granted: [HelperSetupPermission: Bool] = [:]
    public private(set) var askedAt: [HelperSetupPermission: Date] = [:]
    public private(set) var returnedAt: [HelperSetupPermission: Date] = [:]
    public private(set) var relaunchedAt: [HelperSetupPermission: Date] = [:]
    /// Since when the helper is not running (or does not answer).
    public private(set) var offSince: Date?

    public init() {}

    /// One read of the helper. `running` false (or no answer) keeps the last permissions out:
    /// they are unknown until it answers again.
    public mutating func update(running: Bool, screenRecording: Bool?, accessibility: Bool?, now: Date = Date()) {
        self.running = running
        if running {
            offSince = nil
            granted[.screenRecording] = screenRecording
            granted[.accessibility] = accessibility
            for p in HelperSetupPermission.allCases where granted[p] == true {
                askedAt[p] = nil
                returnedAt[p] = nil
                relaunchedAt[p] = nil
            }
        } else {
            if offSince == nil { offSince = now }
            granted = [:]
        }
    }

    /// The page asked for `p` (helper prompt, System Settings opened).
    public mutating func asked(_ p: HelperSetupPermission, at now: Date = Date()) {
        askedAt[p] = now
        returnedAt[p] = nil
        relaunchedAt[p] = nil
    }

    /// The person came back to Fondation (the app became active again).
    public mutating func returned(at now: Date = Date()) {
        for p in askedAt.keys where granted[p] != true { returnedAt[p] = now }
    }

    /// The page relaunched the helper so a Screen Recording grant applies.
    public mutating func relaunched(_ p: HelperSetupPermission, at now: Date = Date()) {
        relaunchedAt[p] = now
    }

    public func state(_ p: HelperSetupPermission, now: Date = Date()) -> HelperSetupState {
        guard running == true, let g = granted[p] else { return .unknown }
        if g { return .granted }
        guard let asked = askedAt[p] else { return .missing }
        // Screen Recording: an old process does not see a fresh grant; stale only after the
        // relaunch had its chance.
        if p == .screenRecording {
            guard let relaunched = relaunchedAt[p] else { return .missing }
            return now.timeIntervalSince(relaunched) >= Self.staleDelay ? .stale : .missing
        }
        if let back = returnedAt[p], now.timeIntervalSince(back) >= Self.staleDelay { return .stale }
        return now.timeIntervalSince(asked) >= Self.staleFallback ? .stale : .missing
    }

    /// Screen Recording is still off after the person came back (or a long wait): relaunch the
    /// helper once, so a grant made meanwhile applies.
    public func needsRelaunch(now: Date = Date()) -> Bool {
        let p = HelperSetupPermission.screenRecording
        guard running == true, granted[p] == false, let asked = askedAt[p], relaunchedAt[p] == nil else { return false }
        if let back = returnedAt[p] { return now.timeIntervalSince(back) >= Self.relaunchDelay }
        return now.timeIntervalSince(asked) >= Self.staleFallback / 2
    }

    /// The permissions not granted yet (unknown counts once the helper answers), in setup order.
    public func missing(now: Date = Date()) -> [HelperSetupPermission] {
        HelperSetupPermission.allCases.filter {
            let s = state($0, now: now)
            return s == .missing || s == .stale
        }
    }

    /// The first permission still to set up.
    public func next(now: Date = Date()) -> HelperSetupPermission? { missing(now: now).first }

    public func summary(now: Date = Date()) -> HelperSetupSummary {
        guard running == true else {
            if let offSince, now.timeIntervalSince(offSince) >= Self.helperTimeout { return .helperOff }
            return .checking
        }
        // A daemon that does not report one of them: unknown, not "left".
        if HelperSetupPermission.allCases.contains(where: { granted[$0] == nil }) { return .checking }
        let n = missing(now: now).count
        return n == 0 ? .ready : .left(n)
    }

    /// Whether any row says stale.
    public func hasStale(now: Date = Date()) -> Bool {
        HelperSetupPermission.allCases.contains { state($0, now: now) == .stale }
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// "Show on Mac" (iPhone and iPad, "Permissions needed on the Mac"): asks the Mac app to open
    /// Settings > Remote desktop with the guided setup in front (`POST /api/desktop/setup/show`).
    /// The Mac app sees it within about 2 s while it runs. False when the daemon cannot be
    /// reached or predates the route (404).
    func showDesktopSetupOnMac() async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/desktop/setup/show"))
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        guard let (_, resp) = try? await daemonData(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }
}
