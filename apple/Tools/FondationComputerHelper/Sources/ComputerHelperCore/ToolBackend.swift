import Foundation

/// What runs the twelve tools on the Mac (Task 18: AX, CGEvent, ScreenCaptureKit; tests: a
/// fake). The router has already checked the token, stop, lock, takeover and the never
/// captured app named in `args.app` before calling `run`.
public protocol ToolBackend: Sendable {
    func run(tool: String, args: JSONValue) async throws -> ToolOutput
    func status() async -> HelperStatusDTO
    func inspect(tool: String, args: JSONValue) async -> InspectDTO

    /// What the router calls. A long action (typing text, a drag) calls
    /// `context.checkInterrupted()` between steps, so `set_stopped`, a screen lock, a user
    /// takeover or the daemon hanging up mid-action stops it with a refusal code. A tool that
    /// resolves its target app itself (`ax_tree` of the frontmost app, `screenshot` of a window
    /// or display) must call `context.ensureCapturable(bundleId:)` on that app. The default
    /// checks once, then forwards to `run(tool:args:)`.
    func run(tool: String, args: JSONValue, context: ToolContext) async throws -> ToolOutput
}

extension ToolBackend {
    public func run(tool: String, args: JSONValue, context: ToolContext) async throws
        -> ToolOutput
    {
        try await context.checkInterrupted()
        return try await run(tool: tool, args: args)
    }
}

/// Given to the backend for one tool call.
public struct ToolContext: Sendable {
    /// Apps in force for this call (`never_capture`): screenshots leave their windows out.
    public let neverCapture: [String]
    /// `HelperState.turnGeneration` when the call was admitted. A change tells the backend a
    /// turn started or resumed since its last call (it then drops cached screen content).
    public let turnGeneration: UInt64
    private let check: @Sendable () async -> HelperFailure?

    public init(
        neverCapture: [String], turnGeneration: UInt64 = 0,
        check: @escaping @Sendable () async -> HelperFailure?
    ) {
        self.neverCapture = neverCapture
        self.turnGeneration = turnGeneration
        self.check = check
    }

    /// Failure given when the request's task was cancelled (the daemon closed the connection).
    public static let cancelled = HelperFailure(.stopped, "request cancelled")

    /// The refusal that applies now, if any (`stopped`, `screen_locked`, `user_took_control`).
    public func interruption() async -> HelperFailure? {
        if Task.isCancelled { return Self.cancelled }
        return await check()
    }

    /// Throws the refusal that applies now. Call it between the steps of a long action.
    public func checkInterrupted() async throws {
        do {
            try Task.checkCancellation()
        } catch {
            throw Self.cancelled
        }
        if let failure = await check() { throw failure }
    }

    /// Throws `not_found` when `bundleId` is a never captured app. Call it once the target app
    /// of a read is known.
    public func ensureCapturable(bundleId: String) throws {
        if SelfTarget.isHelper(bundleId: bundleId) { throw HelperFailure.helperItself }
        if NeverCapture.contains(bundleId, in: neverCapture) { throw HelperFailure.neverCaptured }
    }
}

/// Banner shown on screen during a bot's turn
/// (`set_banner {"botId"?, "botName", "state", "resumable"?}`).
public struct BannerState: Sendable, Equatable {
    public enum Phase: String, Sendable { case running, paused, hidden }
    public var botId: String?
    public var botName: String
    public var phase: Phase
    /// A paused bot the banner may resume: true only for a takeover pause (the daemon ignores
    /// a resume request for a pause the user chose). Missing on the wire means false.
    public var resumable: Bool

    public init(botId: String? = nil, botName: String, phase: Phase, resumable: Bool = false) {
        self.botId = botId
        self.botName = botName
        self.phase = phase
        self.resumable = resumable
    }

    /// Paused and resumable from the banner.
    public var offersResume: Bool { phase == .paused && resumable }

    /// One banner per bot: keyed on `botId` when the daemon sends it, else on `botName`.
    public var key: String { botId ?? botName }
}

/// Everything `status` reports from the state, read in one actor hop.
public struct HelperStateSnapshot: Sendable, Equatable {
    public var bootId: String
    public var stopped: Bool
    public var takeover: Bool
    public var lastUserEventMs: Int64?
    public var screenLocked: Bool
    public var resumeRequested: Bool
    public var stopRequested: Bool
}

/// Result of the router's admission check for one tool call, read in one actor hop.
public struct Admission: Sendable {
    public var refusal: HelperFailure?
    public var neverCapture: [String]
    public var turnGeneration: UInt64 = 0
}

/// Helper state shared by the router, the event tap and the banner.
///
/// Banners: one per bot (`BannerState.key`). A turn is active while any banner is `running`
/// and the helper is not stopped; real user events then set the takeover mark.
///
/// Takeover clearing: `set_stopped`, `ack_user_events` (an approval card was answered) and
/// `reset_banners` always clear the mark. A `running` or `hidden` banner
/// clears it only when no other bot is still `running` (another bot's turn keeps its
/// detection). `paused` never clears it. The daemon sends `running` at turn start and on
/// resume, `paused` when it pauses, `hidden` at turn end, `ack_user_events` after a card
/// answer.
///
/// Resync: a new helper process has no banner and is not stopped. It reports a fresh `bootId`
/// in `status`; the daemon then sends `reset_banners`, `set_stopped` and one banner per running
/// turn, so the takeover detection and the refusals come back without waiting for a new turn.
///
/// The screen lock has one source of truth, `setScreenLocked`, which Task 18 drives from the
/// lock notifications; `status` and the refusals both read it.
public actor HelperState {
    /// Random id of this helper process, reported in `status`: a new value tells the daemon
    /// the helper restarted and holds none of its state.
    public nonisolated let bootId: String
    public private(set) var stopped: Bool
    public private(set) var takeover: TakeoverDetector
    public private(set) var banners: [String: BannerState] = [:]
    public private(set) var neverCapture: [String]
    public private(set) var screenLocked: Bool
    /// Set by a banner's Resume button while a paused banner is resumable; read by the daemon
    /// through `status`; cleared by the next `running` banner (the daemon resumed) or as soon
    /// as no paused resumable banner remains (a stale request would resume a later takeover).
    public private(set) var resumeRequested: Bool = false
    /// Set by a banner's Stop button or the stop hotkey while not stopped; cleared by
    /// `set_stopped` (either value: the daemon has answered) and `reset_banners`. Actions are
    /// refused while it is set, before the daemon's next poll turns it into a global stop.
    public private(set) var stopRequested: Bool = false
    /// Counts turn starts and resumes: a banner moving to `running` from any other phase, and
    /// `ack_user_events`. The backend drops its cached ScreenCaptureKit content when it changes.
    public private(set) var turnGeneration: UInt64 = 0

    /// Where the last `never_capture` list is kept (`NeverCaptureStore`); nil keeps it in
    /// memory only (tests, stdio mode).
    private let neverCapturePath: String?

    public init(
        stopped: Bool = false, screenLocked: Bool = false, neverCapturePath: String? = nil,
        bootId: String = UUID().uuidString
    ) {
        self.bootId = bootId
        self.stopped = stopped
        self.takeover = TakeoverDetector()
        self.neverCapturePath = neverCapturePath
        self.neverCapture =
            neverCapturePath.map(NeverCaptureStore.load(path:)) ?? NeverCapture.defaults
        self.screenLocked = screenLocked
    }

    /// The banner to show first: a running one if any, else a paused one.
    public var banner: BannerState? {
        let sorted = banners.values.sorted { $0.key < $1.key }
        return sorted.first { $0.phase == .running } ?? sorted.first
    }

    private var anyRunning: Bool { banners.values.contains { $0.phase == .running } }
    private var anyPaused: Bool { banners.values.contains { $0.phase == .paused } }
    private var anyResumable: Bool { banners.values.contains(where: \.offersResume) }

    /// A turn is running and shown: real user events now count as a takeover.
    public var turnActive: Bool { anyRunning && !stopped }

    public func setStopped(_ value: Bool) {
        stopped = value
        stopRequested = false
        takeover.clear()
    }

    /// `reset_banners`: the daemon is about to send its whole state (after a daemon start, a
    /// helper relaunch or a reconnect). Drops every banner, the takeover mark and the banner's
    /// pending Resume and Stop requests; `lastUserEvent` is kept for the idle count.
    public func resetBanners() {
        banners = [:]
        takeover.clear()
        resumeRequested = false
        stopRequested = false
    }

    public func setBanner(_ value: BannerState) {
        let key = value.key
        if value.phase == .running, banners[key]?.phase != .running { turnGeneration &+= 1 }
        if value.phase == .hidden {
            banners[key] = nil
        } else {
            banners[key] = value
        }
        if value.phase == .running || !anyResumable { resumeRequested = false }
        guard value.phase != .paused else { return }
        let othersRunning = banners.contains { $0.key != key && $0.value.phase == .running }
        if !othersRunning { takeover.clear() }
    }

    /// Replaces the whole list; empty or `nil` restores the defaults.
    public func setNeverCapture(_ list: [String]?) {
        neverCapture = NeverCapture.effective(list)
        // A failed save keeps the list in memory; the daemon re-sends it at each turn start.
        if let neverCapturePath { try? NeverCaptureStore.save(list, path: neverCapturePath) }
    }

    public func setScreenLocked(_ value: Bool) {
        screenLocked = value
    }

    /// Ignored unless a paused banner is resumable (a takeover pause): a request for a user
    /// pause would stay pending and resume a later takeover.
    public func requestResume() {
        if anyResumable { resumeRequested = true }
    }

    /// Ignored while already stopped: the daemon acts on it only when not stopped, so a stale
    /// request would undo the next "resume all".
    public func requestStop() {
        if !stopped { stopRequested = true }
    }

    /// `ack_user_events`: the user's input answered an approval card. Clears the mark even
    /// when other bots run; `lastUserEvent` is kept for the idle count.
    public func ackUserEvents() {
        takeover.clear()
        turnGeneration &+= 1
    }

    /// Event tap entry point. Returns true when the event starts a takeover.
    @discardableResult
    public func observeUserEvent(userData: Int64, at: Date) -> Bool {
        takeover.observe(userData: userData, at: at, turnActive: turnActive)
    }

    /// Drops the takeover mark (for a future control request; the wire clears it through
    /// `setBanner` and `setStopped`).
    public func clearTakeover() {
        takeover.clear()
    }

    /// Refusal for a tool call right now, in the daemon's order (`policy.rs`): stop, lock,
    /// takeover. Reads are refused only by the lock. Stop covers a pending Stop request of the
    /// banner too. Takeover covers the mark and a paused banner while no other bot runs (the
    /// daemon pauses every running turn on a takeover).
    public func refusal(forTool tool: String) -> HelperFailure? {
        let action = HelperTools.isAction(tool)
        if action && (stopped || stopRequested) { return .stopped }
        if screenLocked { return .screenLocked }
        if action && (takeover.takenOver || (anyPaused && !anyRunning)) {
            return .userTookControl
        }
        return nil
    }

    /// Refusal (including a never captured `args.app` for `ax_tree` and `screenshot`) and the
    /// list in force, in one hop.
    public func admit(tool: String, args: JSONValue) -> Admission {
        if let refusal = refusal(forTool: tool) {
            return Admission(refusal: refusal, neverCapture: neverCapture, turnGeneration: turnGeneration)
        }
        if SelfTarget.isHelper(bundleId: SelfTarget.namedBundleId(tool: tool, args: args)) {
            return Admission(
                refusal: .helperItself, neverCapture: neverCapture, turnGeneration: turnGeneration)
        }
        if tool == "ax_tree" || tool == "screenshot", let app = args["app"]?.stringValue,
            NeverCapture.contains(app, in: neverCapture)
        {
            return Admission(
                refusal: .neverCaptured, neverCapture: neverCapture, turnGeneration: turnGeneration)
        }
        return Admission(refusal: nil, neverCapture: neverCapture, turnGeneration: turnGeneration)
    }

    public func snapshot() -> HelperStateSnapshot {
        HelperStateSnapshot(
            bootId: bootId, stopped: stopped, takeover: takeover.takenOver,
            lastUserEventMs: takeover.lastUserEventMs, screenLocked: screenLocked,
            resumeRequested: resumeRequested, stopRequested: stopRequested)
    }
}
