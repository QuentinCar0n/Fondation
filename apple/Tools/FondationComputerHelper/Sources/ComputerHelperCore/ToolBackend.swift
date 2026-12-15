import Foundation

/// What runs the twelve tools on the Mac (Task 18: AX, CGEvent, ScreenCaptureKit; tests: a
/// fake). The router has already checked the token, stop, lock, takeover and the never
/// captured apps before calling `run`.
public protocol ToolBackend: Sendable {
    func run(tool: String, args: JSONValue) async throws -> ToolOutput
    func status() async -> HelperStatusDTO
    func inspect(tool: String, args: JSONValue) async -> InspectDTO

    /// What the router calls. A long action (typing text, a drag) calls
    /// `context.checkInterrupted()` between steps, so `set_stopped`, a screen lock or a user
    /// takeover arriving mid-action stops it with the right code. The default forwards to
    /// `run(tool:args:)` for backends that only have short actions.
    func run(tool: String, args: JSONValue, context: ToolContext) async throws -> ToolOutput
}

extension ToolBackend {
    public func run(tool: String, args: JSONValue, context: ToolContext) async throws
        -> ToolOutput
    {
        try await run(tool: tool, args: args)
    }
}

/// Given to the backend for one tool call.
public struct ToolContext: Sendable {
    /// Apps in force for this call (`never_capture`): screenshots leave their windows out.
    public let neverCapture: [String]
    private let check: @Sendable () async -> HelperFailure?

    public init(neverCapture: [String], check: @escaping @Sendable () async -> HelperFailure?) {
        self.neverCapture = neverCapture
        self.check = check
    }

    /// The refusal that applies now, if any (`stopped`, `screen_locked`, `user_took_control`).
    public func interruption() async -> HelperFailure? { await check() }

    /// Throws the refusal that applies now. Call it between the steps of a long action.
    public func checkInterrupted() async throws {
        if let failure = await check() { throw failure }
    }
}

/// Banner shown on screen during a turn (`set_banner {"botName", "state"}`).
public struct BannerState: Sendable, Equatable {
    public enum Phase: String, Sendable { case running, paused, hidden }
    public var botName: String
    public var phase: Phase

    public init(botName: String, phase: Phase) {
        self.botName = botName
        self.phase = phase
    }
}

/// Helper state shared by the router, the event tap and the banner.
///
/// Takeover clearing: the mark is dropped on every `set_banner` and on `set_stopped`. The
/// daemon sends `set_banner` `running` at turn start and on resume (after a takeover pause
/// or a user pause), `paused` when it pauses, `hidden` at turn end, and `set_stopped` on a
/// global stop or resume. The daemon does not send anything to the helper when an approval
/// card is answered (it only acknowledges the events on its side), see the Task 17 report.
public actor HelperState {
    public private(set) var stopped: Bool
    public private(set) var takeover: TakeoverDetector
    public private(set) var banner: BannerState?
    public private(set) var neverCapture: [String]
    public private(set) var screenLocked: Bool
    /// Set by the banner's Resume button; read by the daemon through `status`; cleared by the
    /// next `set_banner` (the daemon resumed).
    public private(set) var resumeRequested: Bool = false
    /// Set by the banner's Stop button or the stop hotkey; cleared by `set_stopped`.
    public private(set) var stopRequested: Bool = false

    public init(stopped: Bool = false, screenLocked: Bool = false) {
        self.stopped = stopped
        self.takeover = TakeoverDetector()
        self.banner = nil
        self.neverCapture = NeverCapture.defaults
        self.screenLocked = screenLocked
    }

    /// A turn is running and shown: real user events now count as a takeover.
    public var turnActive: Bool { banner?.phase == .running && !stopped }

    public func setStopped(_ value: Bool) {
        stopped = value
        stopRequested = false
        takeover.clear()
    }

    public func setBanner(_ value: BannerState) {
        banner = value.phase == .hidden ? nil : value
        resumeRequested = false
        takeover.clear()
    }

    /// Replaces the whole list; empty or `nil` restores the defaults.
    public func setNeverCapture(_ list: [String]?) {
        neverCapture = NeverCapture.effective(list)
    }

    public func setScreenLocked(_ value: Bool) {
        screenLocked = value
    }

    public func requestResume() { resumeRequested = true }

    public func requestStop() { stopRequested = true }

    /// Event tap entry point. Returns true when the event starts a takeover.
    @discardableResult
    public func observeUserEvent(userData: Int64, at: Date) -> Bool {
        takeover.observe(userData: userData, at: at, turnActive: turnActive)
    }

    /// Drops the takeover mark (also done by `setBanner` and `setStopped`).
    public func clearTakeover() {
        takeover.clear()
    }

    /// Refusal for a tool call right now, in the daemon's order: stop, lock, takeover.
    /// Reads are refused only by the lock.
    public func refusal(forTool tool: String) -> HelperFailure? {
        let action = HelperTools.isAction(tool)
        if action && stopped { return .stopped }
        if screenLocked { return .screenLocked }
        if action && takeover.takenOver { return .userTookControl }
        return nil
    }
}
