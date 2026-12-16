import CoreGraphics
import Foundation
import Synchronization

/// The real `ToolBackend`: ScreenCaptureKit, accessibility, CGEvent and NSWorkspace.
///
/// The router has already refused stop, lock, takeover and a never captured `args.app`. Here:
/// - the lock is read again from the session (the monitor polls once a second);
/// - each tool checks its TCC permission (`permission_missing`), never asking for it;
/// - a target app the tool resolves itself (frontmost app of `ax_tree`, owner of a window
///   capture) goes through `context.ensureCapturable(bundleId:)`;
/// - long actions (`type`, key sequences, `drag`, double clicks) call
///   `context.checkInterrupted()` between steps; a drag cut mid-way releases the button;
/// - `click`, `drag`, `type` and `key` check, before each step, that the active app is still
///   the one the daemon judged (`expectPid`, `expectApp`, `expectApps`): `target_changed`
///   otherwise;
/// - every action is refused (`permission_missing`, Input Monitoring) while the takeover tap
///   is not running: without it a user takeover would go unseen;
/// - every action result carries a display capture taken after it (when Screen Recording is
///   granted), which also becomes the coordinate frame of the next `click`, `scroll`, `drag`.
///
/// Never in a result: typed text, a set value, a password field's value.
public final class SystemBackend: ToolBackend {
    private let version: String
    private let last = Mutex<LastCapture?>(nil)
    private let monitors = Mutex<Monitors>(Monitors())
    private let content = ContentCache()
    /// Last `ToolContext.turnGeneration` seen: a new turn or a resume drops the cached
    /// ScreenCaptureKit content.
    private let seenTurn = Mutex<UInt64?>(nil)
    /// Last time an action tried to bring the takeover tap back up.
    private let tapRetry = Mutex<ContinuousClock.Instant?>(nil)
    static let tapRetryInterval: Duration = .seconds(5)

    /// Delay between typed characters and between drag steps.
    static let stepDelay: Duration = .milliseconds(8)

    /// Wait before the capture that follows each action, so the screen shows its effect. AX
    /// calls return once the target handled them; app launches and window raises animate.
    /// SPEC 11.4 timings are measured in Task 25 (`durationMs` includes this wait and the
    /// capture).
    static let settleDelays: [String: Duration] = [
        "ax_press": .milliseconds(50),
        "ax_set_value": .milliseconds(50),
        "click": .milliseconds(120),
        "type": .milliseconds(120),
        "key": .milliseconds(120),
        "scroll": .milliseconds(120),
        "drag": .milliseconds(120),
        "app_open": .milliseconds(400),
        "window_focus": .milliseconds(400),
    ]
    static let defaultTreeDepth = 12
    static let maxTreeDepth = 50
    static let maxTreeNodes = 2000

    public init(version: String? = nil) {
        self.version =
            version ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String) ?? "dev"
        AccessibilityReader.setGlobalTimeout()
        let cache = content
        Task { @MainActor in
            WorkspaceControl.observeLaunches(cache)
        }
    }

    // MARK: Monitoring

    /// Starts the input tap (user events into `state.observeUserEvent`, for takeover
    /// detection and the idle time) and the lock monitor (`state.setScreenLocked`). Returns
    /// whether the tap started; the lock monitor always runs.
    @discardableResult
    public func startMonitoring(state: HelperState) -> Bool {
        stopMonitoring()
        let (events, eventSink) = AsyncStream.makeStream(
            of: (Int64, Date).self, bufferingPolicy: .bufferingNewest(64))
        let (locks, lockSink) = AsyncStream.makeStream(of: Bool.self)
        let consumer = Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await (userData, at) in events {
                        await state.observeUserEvent(userData: userData, at: at)
                    }
                }
                group.addTask {
                    for await locked in locks { await state.setScreenLocked(locked) }
                }
            }
        }
        // The helper's own events never reach the stream: a burst of them (a drag, typing)
        // cannot push a real user event out of the buffer.
        let tap = InputTap { userData, at in
            if !EventMarker.isOwn(userData) { eventSink.yield((userData, at)) }
        }
        let lock = LockMonitor { locked in lockSink.yield(locked) }
        lock.start()
        let tapStarted = tap.start()
        monitors.withLock {
            $0 = Monitors(
                state: state, tap: tap, lock: lock, consumer: consumer,
                finish: {
                    eventSink.finish()
                    lockSink.finish()
                })
        }
        return tapStarted
    }

    public func stopMonitoring() {
        let old = monitors.withLock { m in
            defer { m = Monitors() }
            return m
        }
        old.tap?.stop()
        old.lock?.stop()
        old.finish?()
        old.consumer?.cancel()
    }

    /// Drops the cached capture content when the turn generation changed.
    func noteTurn(_ generation: UInt64) {
        let changed = seenTurn.withLock { seen in
            defer { seen = generation }
            return seen != generation
        }
        if changed { content.invalidate() }
    }

    /// Whether the takeover tap runs now.
    public var takeoverWatchRunning: Bool { monitors.withLock { $0.tap?.isRunning ?? false } }

    /// Actions need the takeover tap. If it is down (Input Monitoring was granted after
    /// launch), only the tap is started again, at most once every 5 s; the lock monitor and
    /// the event stream keep running. Still down: refused.
    private func requireTakeoverWatch() throws {
        guard let tap = monitors.withLock({ $0.tap }) else {
            throw Permissions.failure(.inputMonitoring)
        }
        if tap.isRunning { return }
        if Permissions.inputMonitoring, Self.claimRetry(tapRetry, now: .now), tap.start() { return }
        throw Permissions.failure(.inputMonitoring)
    }

    /// True (and records `now`) when no retry happened in the last `tapRetryInterval`.
    static func claimRetry(
        _ last: borrowing Mutex<ContinuousClock.Instant?>, now: ContinuousClock.Instant
    ) -> Bool {
        last.withLock { previous in
            if let previous, now - previous < tapRetryInterval { return false }
            previous = now
            return true
        }
    }

    // MARK: ToolBackend

    public func run(tool: String, args: JSONValue) async throws -> ToolOutput {
        try await run(tool: tool, args: args, context: ToolContext(neverCapture: NeverCapture.defaults) { nil })
    }

    public func run(tool: String, args: JSONValue, context: ToolContext) async throws -> ToolOutput {
        try await context.checkInterrupted()
        noteTurn(context.turnGeneration)
        guard HelperTools.all.contains(tool) else {
            throw HelperFailure(.invalidArgs, "unknown tool")
        }
        if LockState.isLocked() { throw HelperFailure.screenLocked }
        try Permissions.require(for: tool)
        if HelperTools.isAction(tool) { try requireTakeoverWatch() }
        switch tool {
        case "screenshot":
            return try await screenshot(args, context: context)
        case "ax_tree":
            return try await axTree(args, context: context)
        case "app_list":
            return ToolOutput(result: await WorkspaceControl.appList(neverCapture: context.neverCapture))
        default:
            let result = try await action(tool, args, context: context)
            return await withCaptureAfter(result, tool: tool, context: context)
        }
    }

    public func status() async -> HelperStatusDTO {
        HelperStatusDTO(
            running: true, accessibility: Permissions.accessibility,
            screenRecording: Permissions.screenRecording, version: version,
            screenLocked: LockState.isLocked(),
            frontmostApp: await frontmost()?.bundleId,
            inputMonitoring: Permissions.inputMonitoring && takeoverWatchRunning)
    }

    /// The target the daemon's policy judges, resolved here and never taken from the model:
    /// the element's app, role (`AXSecureTextField` for a password field) and frame for
    /// `ax_press` / `ax_set_value`, the focused element's role for every action, the
    /// frontmost app and the main display size. Unknown parts stay `nil` (the daemon fails
    /// closed).
    ///
    /// Also: the frontmost app's pid (sent back as `expectPid`), the area the last capture
    /// shows (to place element frames on the card preview), and for `click`, `scroll` and
    /// `drag` the owner of the topmost window under each point (CGWindowList, all layers), so
    /// a click on a background window is judged by that window's app, and `menuBar` when a
    /// point is in the menu bar or the element has a menu role.
    public func inspect(tool: String, args: JSONValue) async -> InspectDTO {
        var dto = InspectDTO()
        let front = await frontmost()
        dto.frontmostApp = front?.bundleId
        dto.frontmostPid = front?.pid
        let main = CGDisplayBounds(CGMainDisplayID())
        dto.screenSize = [Double(main.width), Double(main.height)]
        let geometry = currentGeometry()
        dto.captureFrame = [
            Double(geometry.frame.minX), Double(geometry.frame.minY),
            Double(geometry.frame.width), Double(geometry.frame.height),
        ]
        if let keys = PointOwner.pointKeys[tool] {
            let windows = PointOwner.onScreenWindows()
            var owners: [String?] = []
            var menuBar = false
            for (xKey, yKey) in keys {
                owners.append(
                    await pointOwner(args, xKey, yKey, geometry: geometry, windows: windows,
                        frontmost: front))
                if let point = screenPoint(args, xKey, yKey, geometry: geometry) {
                    menuBar = menuBar || PointOwner.inMenuBar(at: point, windows: windows)
                }
            }
            dto.pointApps = owners
            dto.menuBar = menuBar
        }
        guard Permissions.accessibility, !LockState.isLocked() else { return dto }
        if tool == "ax_press" || tool == "ax_set_value",
            let raw = args["elementId"]?.stringValue, let id = ElementID.parse(raw),
            let app = await WorkspaceControl.app(bundleId: id.bundleId),
            // The helper's own elements are never resolved (the call itself is refused).
            !SelfTarget.isHelper(pid: app.pid)
        {
            let info = try? await AXQueue.quick {
                try AccessibilityReader.elementInfo(
                    pid: app.pid, path: id.path, identifier: id.identifier)
            }
            if let info {
                dto.elementApp = app.bundleId
                dto.elementRole = info.role
                dto.elementFrame = info.frame
                dto.menuBar = info.role.map(PointOwner.menuRoles.contains) ?? false
            }
        }
        if HelperTools.isAction(tool) {
            switch (try? await AXQueue.quick { AccessibilityReader.focusRead() }) ?? .unknown {
            case .none:
                dto.focusKnown = true
            case .role(let role):
                dto.focusKnown = true
                dto.focusedRole = role
            case .unknown:
                break
            }
        }
        return dto
    }

    /// Bundle ID owning the window under a point of the call (`nil`: not a point, or an owner
    /// without a bundle ID). The menu bar (Window Server) belongs to the frontmost app, the
    /// bare desktop to Finder.
    private func pointOwner(
        _ args: JSONValue, _ xKey: String, _ yKey: String, geometry: CaptureGeometry,
        windows: [OwnedWindow], frontmost: AppRef?
    ) async -> String? {
        guard let point = screenPoint(args, xKey, yKey, geometry: geometry) else { return nil }
        switch PointOwner.owner(at: point, windows: windows) {
        case .desktop: return PointOwner.desktopApp
        case .frontmost: return frontmost?.bundleId
        case .pid(let pid): return await WorkspaceControl.app(pid: pid)?.bundleId
        }
    }

    /// A point argument pair in global screen points (`nil`: missing or off the capture).
    private func screenPoint(
        _ args: JSONValue, _ xKey: String, _ yKey: String, geometry: CaptureGeometry
    ) -> CGPoint? {
        guard let x = args[xKey]?.doubleValue, let y = args[yKey]?.doubleValue else { return nil }
        return try? geometry.screenPoint(x: x, y: y)
    }

    /// The active app must still be one the daemon judged; checked before each step.
    private func checkTarget(_ expect: TargetExpectation?) async throws {
        guard let expect else { return }
        guard let app = await frontmost(), expect.allows(pid: app.pid, bundleId: app.bundleId)
        else { throw HelperFailure.targetChanged }
    }

    // MARK: Reads

    private func screenshot(_ args: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let width = try captureWidth(args)
        let target: CaptureTarget
        if let raw = args["windowId"], raw != .null {
            guard let id = raw.intValue, let windowId = CGWindowID(exactly: id) else {
                throw HelperFailure(.invalidArgs, "bad windowId")
            }
            target = .window(windowId)
        } else {
            let index = try optionalInt(args, "display") ?? 0
            target = .display(index: Int(index), app: args["app"]?.stringValue)
        }
        let capture = try await ScreenCapture.capture(
            target, width: width, context: context, cache: content)
        remember(capture, width: width)
        return ToolOutput(
            result: .object(capture.info), screenshotJpegB64: capture.jpeg.base64EncodedString(),
            thumbJpegB64: capture.thumb.base64EncodedString())
    }

    private func axTree(_ args: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let depth = Int(
            min(max(try optionalInt(args, "maxDepth") ?? Int64(Self.defaultTreeDepth), 0),
                Int64(Self.maxTreeDepth)))
        let app: AppRef
        if let name = args["app"]?.stringValue {
            guard let found = await WorkspaceControl.app(bundleId: name) else {
                throw HelperFailure(.notFound, "app not found")
            }
            app = found
        } else {
            guard let front = await frontmost() else {
                throw HelperFailure(.notFound, "no frontmost app")
            }
            app = front
        }
        if SelfTarget.isHelper(pid: app.pid) { throw HelperFailure.helperItself }
        try context.ensureCapturable(bundleId: app.bundleId)
        let maxNodes = Self.maxTreeNodes
        let read = try await AXQueue.run {
            try AccessibilityReader.readTree(
                pid: app.pid, bundleId: app.bundleId, maxDepth: depth, maxNodes: maxNodes)
        }
        let nodes = pruneTree(read.root, bundleId: app.bundleId, maxDepth: depth, maxNodes: maxNodes)
            .filter { $0.role != AccessibilityReader.unreadRole }
        let data = try JSONEncoder().encode(nodes)
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        return ToolOutput(
            result: .object([
                "app": .string(app.bundleId), "nodes": json, "truncated": .bool(read.truncated),
            ]))
    }

    /// The app with the keyboard focus (accessibility, always fresh), else what NSWorkspace
    /// reports.
    private func frontmost() async -> AppRef? {
        if Permissions.accessibility,
            let pid = try? await AXQueue.quick({ AccessibilityReader.focusedApplicationPid() }),
            let app = await WorkspaceControl.app(pid: pid)
        {
            return app
        }
        return await WorkspaceControl.frontmost()
    }

    // MARK: Actions

    private func action(_ tool: String, _ args: JSONValue, context: ToolContext) async throws
        -> JSONValue
    {
        switch tool {
        case "ax_press":
            let (app, id) = try await element(args)
            try await AXQueue.run {
                try AccessibilityReader.press(pid: app.pid, path: id.path, identifier: id.identifier)
            }
            return .emptyObject
        case "ax_set_value":
            guard let value = args["value"]?.stringValue else {
                throw HelperFailure(.invalidArgs, "value required")
            }
            let (app, id) = try await element(args)
            try await AXQueue.run {
                try AccessibilityReader.setValue(
                    pid: app.pid, path: id.path, identifier: id.identifier, value: value)
            }
            return .emptyObject
        case "click":
            let point = try point(args, "x", "y")
            let button = try buttonArg(args)
            let count = try optionalInt(args, "count") ?? 1
            guard count == 1 || count == 2 else { throw HelperFailure(.invalidArgs, "bad count") }
            let expect = try TargetExpectation.parse(args, pointer: true)
            try await checkTarget(expect)
            // Move, then one down/up group per click: a double click checks in between (the
            // first click may have brought a background window's app forward).
            EventSynth.post(EventSynth.mouseMove(to: point))
            let clicks = EventSynth.clickGroups(at: point, button: button, count: Int(count))
            for (i, group) in clicks.enumerated() {
                if i > 0 {
                    try await context.checkInterrupted()
                    try await checkTarget(expect)
                }
                EventSynth.post(group)
            }
            return .emptyObject
        case "type":
            guard let text = args["text"]?.stringValue else {
                throw HelperFailure(.invalidArgs, "text required")
            }
            let expect = try TargetExpectation.parse(args, pointer: false)
            var typed = 0
            for ch in text {
                try await context.checkInterrupted()
                try await checkTarget(expect)
                // Read the session directly: the monitor's 1 s poll is too slow here (the
                // next characters could reach the login window's password field).
                if LockState.isLocked() { throw HelperFailure.screenLocked }
                EventSynth.post(EventSynth.character(ch))
                typed += 1
                try await pause(Self.stepDelay)
            }
            return .object(["typed": .int(Int64(typed))])
        case "key":
            guard let keys = args["keys"]?.stringValue else {
                throw HelperFailure(.invalidArgs, "keys required")
            }
            if keys.split(whereSeparator: \.isWhitespace).count > KeyCombo.maxSteps {
                throw HelperFailure(.invalidArgs, "at most \(KeyCombo.maxSteps) key steps")
            }
            let expect = try TargetExpectation.parse(args, pointer: false)
            await KeyLayout.refresh()
            guard let combos = KeyCombo.parseSequence(keys) else {
                throw HelperFailure(.invalidArgs, "unknown key or not on the current layout")
            }
            // Judged on the keys pressed, after the layout: in every mode, nothing is pressed.
            if combos.contains(where: { KeyCombo.endsSession($0, layout: KeyLayout.table) }) {
                throw HelperFailure(
                    .invalidArgs, "key_refused: this shortcut logs out or locks the Mac")
            }
            for (i, combo) in combos.enumerated() {
                if i > 0 {
                    try await pause(Self.stepDelay)
                    try await context.checkInterrupted()
                    if LockState.isLocked() { throw HelperFailure.screenLocked }
                }
                try await checkTarget(expect)
                EventSynth.post(EventSynth.keyPress(keyCode: combo.keyCode, flags: combo.flags))
            }
            return .object(["pressed": .int(Int64(combos.count))])
        case "scroll":
            let point = try point(args, "x", "y")
            let dx = try number(args, "dx")
            let dy = try number(args, "dy")
            EventSynth.post(EventSynth.scroll(at: point, dx: dx, dy: dy))
            return .emptyObject
        case "drag":
            let from = try point(args, "fromX", "fromY")
            let to = try point(args, "toX", "toY")
            let expect = try TargetExpectation.parse(args, pointer: true)
            try await drag(from: from, to: to, expect: expect, context: context)
            return .emptyObject
        case "app_open":
            let bundleId = args["bundleId"]?.stringValue
            let path = args["path"]?.stringValue
            return try await WorkspaceControl.open(bundleId: bundleId, path: path)
        case "window_focus":
            return try await focusWindow(args)
        default:
            throw HelperFailure(.invalidArgs, "unknown tool")
        }
    }

    /// Button down, dragged steps, button up. An interruption after the button went down
    /// releases it where the pointer is before the refusal is thrown.
    private func drag(
        from: CGPoint, to: CGPoint, expect: TargetExpectation?, context: ToolContext
    ) async throws {
        let groups = EventSynth.dragSteps(from: from, to: to, steps: 12)
        var pressed = false
        do {
            for (i, group) in groups.enumerated() {
                if i > 0 { try await context.checkInterrupted() }
                try await checkTarget(expect)
                EventSynth.post(group)
                pressed = i < groups.count - 1
                try await pause(Self.stepDelay)
            }
        } catch {
            if pressed { EventSynth.post(EventSynth.mouseUp(at: EventSynth.pointerLocation())) }
            throw error
        }
    }

    private func focusWindow(_ args: JSONValue) async throws -> JSONValue {
        if let raw = args["windowId"], raw != .null {
            guard let id = raw.intValue, let windowId = CGWindowID(exactly: id) else {
                throw HelperFailure(.invalidArgs, "bad windowId")
            }
            guard let info = WindowList.window(id: windowId),
                let app = await WorkspaceControl.app(pid: info.pid)
            else { throw HelperFailure(.notFound, "window not found") }
            if SelfTarget.isHelper(pid: info.pid) || OwnWindows.shared.ids.contains(windowId) {
                throw HelperFailure.helperItself
            }
            try await AXQueue.run {
                try AccessibilityReader.focusWindow(pid: info.pid, frame: info.frame, title: info.title)
            }
            return .object(["app": .string(app.bundleId), "windowId": .int(Int64(windowId))])
        }
        guard let name = args["app"]?.stringValue else {
            throw HelperFailure(.invalidArgs, "windowId or app required")
        }
        guard let app = await WorkspaceControl.app(bundleId: name) else {
            throw HelperFailure(.notFound, "app not found")
        }
        if SelfTarget.isHelper(pid: app.pid) { throw HelperFailure.helperItself }
        let title = args["title"]?.stringValue
        try await AXQueue.run {
            try AccessibilityReader.focusWindow(pid: app.pid, frame: nil, title: title)
        }
        return .object(["app": .string(app.bundleId)])
    }

    // MARK: Capture after an action

    private func withCaptureAfter(_ result: JSONValue, tool: String, context: ToolContext) async
        -> ToolOutput
    {
        guard Permissions.screenRecording, !Task.isCancelled else { return ToolOutput(result: result) }
        do {
            try await Task.sleep(for: Self.settleDelays[tool] ?? .milliseconds(120))
        } catch {
            // The daemon hung up: skip the capture.
            return ToolOutput(result: result)
        }
        let previous = last.withLock { $0 }
        let target: CaptureTarget =
            previous?.displayID.map(CaptureTarget.displayID) ?? .display(index: 0, app: nil)
        let width = previous?.width ?? ScreenCapture.defaultWidth
        guard
            let capture = try? await ScreenCapture.capture(
                target, width: width, context: context, cache: content)
        else { return ToolOutput(result: result) }
        remember(capture, width: width)
        var merged = result
        if case .object(var fields) = result, let rects = capture.info["reservedRects"] {
            fields["reservedRects"] = rects
            merged = .object(fields)
        }
        return ToolOutput(
            result: merged, screenshotJpegB64: capture.jpeg.base64EncodedString(),
            thumbJpegB64: capture.thumb.base64EncodedString())
    }

    private func remember(_ capture: Capture, width: CGFloat) {
        last.withLock {
            $0 = LastCapture(geometry: capture.geometry, displayID: capture.displayID, width: width)
        }
    }

    /// Drops the cached ScreenCaptureKit content (tests; `app_open` already causes it
    /// through the launch notification).
    func invalidateCaptureContent() {
        content.invalidate()
    }

    // MARK: Arguments

    /// Screen point of the capture pixel named by `xKey`, `yKey`. Before any capture, the
    /// main display at 1280 px wide (what the daemon assumes). A point on the helper's own
    /// banner is refused (`ReservedArea`): `click`, `scroll` and both ends of `drag` come here.
    private func point(_ args: JSONValue, _ xKey: String, _ yKey: String) throws -> CGPoint {
        let x = try number(args, xKey)
        let y = try number(args, yKey)
        let geometry = currentGeometry()
        let point = try geometry.screenPoint(x: x, y: y)
        if let refusal = ReservedArea.refusal(
            at: point, reserved: ReservedArea.currentFrames(), geometry: geometry)
        {
            throw refusal
        }
        return point
    }

    /// Frame of the last capture, else the main display at 1280 px wide.
    private func currentGeometry() -> CaptureGeometry {
        last.withLock { $0?.geometry }
            ?? CaptureGeometry.display(
                bounds: CGDisplayBounds(CGMainDisplayID()), width: ScreenCapture.defaultWidth)
    }

    private func element(_ args: JSONValue) async throws
        -> (AppRef, (bundleId: String, path: [Int], identifier: String?))
    {
        guard let raw = args["elementId"]?.stringValue else {
            throw HelperFailure(.invalidArgs, "elementId required")
        }
        guard let id = ElementID.parse(raw) else {
            throw HelperFailure(.invalidArgs, "bad elementId")
        }
        guard let app = await WorkspaceControl.app(bundleId: id.bundleId) else {
            throw HelperFailure(.notFound, "app not found")
        }
        if SelfTarget.isHelper(pid: app.pid) { throw HelperFailure.helperItself }
        return (app, id)
    }

    private func buttonArg(_ args: JSONValue) throws -> EventSynth.Button {
        guard let raw = args["button"], raw != .null else { return .left }
        guard let name = raw.stringValue, let button = EventSynth.Button(rawValue: name) else {
            throw HelperFailure(.invalidArgs, "bad button")
        }
        return button
    }

    private func captureWidth(_ args: JSONValue) throws -> CGFloat {
        guard let raw = args["width"], raw != .null else { return ScreenCapture.defaultWidth }
        guard let w = raw.doubleValue, ScreenCapture.widthRange.contains(CGFloat(w)) else {
            throw HelperFailure(.invalidArgs, "bad width")
        }
        return CGFloat(w.rounded())
    }

    private func number(_ args: JSONValue, _ key: String) throws -> Double {
        guard let v = args[key]?.doubleValue, v.isFinite else {
            throw HelperFailure(.invalidArgs, "\(key) required")
        }
        return v
    }

    private func optionalInt(_ args: JSONValue, _ key: String) throws -> Int64? {
        guard let raw = args[key], raw != .null else { return nil }
        guard let v = raw.intValue else { throw HelperFailure(.invalidArgs, "bad \(key)") }
        return v
    }

    private func pause(_ d: Duration) async throws {
        do {
            try await Task.sleep(for: d)
        } catch {
            throw ToolContext.cancelled
        }
    }
}

/// What the daemon judged for `click`, `drag`, `type` and `key`: before each step the active
/// app must be the process `pid` (else, without a pid, the app `app`), or for pointer tools
/// one of `alsoApps` (window owners under the points, judged too: the first click on a
/// background window brings it forward).
struct TargetExpectation: Sendable, Equatable {
    var pid: Int32?
    var app: String?
    var alsoApps: Set<String> = []

    /// `nil` when the daemon sent no expectation (Full access). Malformed values are refused.
    static func parse(_ args: JSONValue, pointer: Bool) throws -> TargetExpectation? {
        var out = TargetExpectation()
        if let raw = args["expectPid"], raw != .null {
            guard let v = raw.intValue, let pid = Int32(exactly: v) else {
                throw HelperFailure(.invalidArgs, "bad expectPid")
            }
            out.pid = pid
        }
        if let raw = args["expectApp"], raw != .null {
            guard let app = raw.stringValue else { throw HelperFailure(.invalidArgs, "bad expectApp") }
            out.app = app
        }
        if pointer, let raw = args["expectApps"], raw != .null {
            guard let list = raw.arrayValue else { throw HelperFailure(.invalidArgs, "bad expectApps") }
            for v in list {
                guard let app = v.stringValue else { throw HelperFailure(.invalidArgs, "bad expectApps") }
                out.alsoApps.insert(app)
            }
        }
        if out.pid == nil, out.app == nil, out.alsoApps.isEmpty { return nil }
        return out
    }

    func allows(pid current: Int32, bundleId: String) -> Bool {
        if let pid {
            if pid == current { return true }
        } else if let app, app == bundleId {
            return true
        }
        return alsoApps.contains(bundleId)
    }
}

/// One on-screen window as CGWindowList lists it (front to back).
struct OwnedWindow: Sendable, Equatable {
    var pid: pid_t
    var ownerName: String?
    var frame: CGRect
    /// `kCGWindowLayer`.
    var layer: Int = 0
}

/// Owner of the window under a point: the topmost on-screen window of any layer.
enum PointOwner {
    enum Owner: Sendable, Equatable {
        case pid(pid_t)
        /// The menu bar, drawn by the Window Server: it acts on the frontmost app.
        case frontmost
        /// No window: the desktop, which is Finder's.
        case desktop
    }

    static let windowServer = "Window Server"
    static let desktopApp = "com.apple.finder"
    /// Point arguments of the tools that act at a point, in argument order.
    static let pointKeys: [String: [(String, String)]] = [
        "click": [("x", "y")],
        "scroll": [("x", "y")],
        "drag": [("fromX", "fromY"), ("toX", "toY")],
    ]

    /// Window layers of the menu bar, its status items and the menus they open.
    static let menuLayers: Set<Int> = [
        Int(CGWindowLevelForKey(.mainMenuWindow)), Int(CGWindowLevelForKey(.statusWindow)),
        Int(CGWindowLevelForKey(.popUpMenuWindow)),
    ]
    /// AX roles of the menu bar and of its menus (the daemon's `MENU_ROLES`).
    static let menuRoles: Set<String> = ["AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"]

    /// The topmost window under the point is the menu bar (drawn by the Window Server), a
    /// status item or an open menu: the Apple menu restarts or logs out, whatever app is
    /// frontmost.
    static func inMenuBar(at point: CGPoint, windows: [OwnedWindow]) -> Bool {
        guard let w = windows.first(where: { $0.frame.contains(point) }) else { return false }
        return w.ownerName == windowServer || menuLayers.contains(w.layer)
    }

    static func owner(at point: CGPoint, windows: [OwnedWindow]) -> Owner {
        guard let w = windows.first(where: { $0.frame.contains(point) }) else { return .desktop }
        if w.ownerName == windowServer { return .frontmost }
        return .pid(w.pid)
    }

    /// Every on-screen window, all layers, front to back (desktop elements left out). Owner
    /// pids and names need no permission.
    static func onScreenWindows() -> [OwnedWindow] {
        guard
            let raw = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return raw.compactMap { d in
            guard let pid = (d[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                let boundsDict = d[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else { return nil }
            return OwnedWindow(
                pid: pid, ownerName: d[kCGWindowOwnerName as String] as? String, frame: frame,
                layer: (d[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0)
        }
    }
}

private struct LastCapture: Sendable {
    var geometry: CaptureGeometry
    var displayID: CGDirectDisplayID?
    var width: CGFloat
}

private struct Monitors {
    var state: HelperState?
    var tap: InputTap?
    var lock: LockMonitor?
    var consumer: Task<Void, Never>?
    var finish: (@Sendable () -> Void)?
}

extension JSONValue {
    /// Any JSON number as a `Double`.
    var doubleValue: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .uint(let u): return Double(u)
        case .double(let d): return d
        default: return nil
        }
    }

    /// A JSON number with no fractional part.
    var intValue: Int64? {
        switch self {
        case .int(let i): return i
        case .uint(let u): return Int64(exactly: u)
        case .double(let d): return d.isFinite ? Int64(exactly: d) : nil
        default: return nil
        }
    }
}
