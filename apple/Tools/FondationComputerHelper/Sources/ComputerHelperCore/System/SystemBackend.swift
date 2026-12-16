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
/// - every action result carries a display capture taken after it (when Screen Recording is
///   granted), which also becomes the coordinate frame of the next `click`, `scroll`, `drag`.
///
/// Never in a result: typed text, a set value, a password field's value.
public final class SystemBackend: ToolBackend {
    private let version: String
    private let last = Mutex<LastCapture?>(nil)
    private let monitors = Mutex<Monitors>(Monitors())

    /// Delay between typed characters and between drag steps.
    static let stepDelay: Duration = .milliseconds(8)
    /// Wait before the capture that follows an action, so the screen shows its effect.
    static let settleDelay: Duration = .milliseconds(250)
    static let defaultTreeDepth = 12
    static let maxTreeDepth = 50
    static let maxTreeNodes = 2000

    public init(version: String? = nil) {
        self.version =
            version ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String) ?? "dev"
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
        let tap = InputTap { userData, at in eventSink.yield((userData, at)) }
        let lock = LockMonitor { locked in lockSink.yield(locked) }
        lock.start()
        let tapStarted = tap.start()
        monitors.withLock {
            $0 = Monitors(
                tap: tapStarted ? tap : nil, lock: lock, consumer: consumer,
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

    // MARK: ToolBackend

    public func run(tool: String, args: JSONValue) async throws -> ToolOutput {
        try await run(tool: tool, args: args, context: ToolContext(neverCapture: NeverCapture.defaults) { nil })
    }

    public func run(tool: String, args: JSONValue, context: ToolContext) async throws -> ToolOutput {
        try await context.checkInterrupted()
        guard HelperTools.all.contains(tool) else {
            throw HelperFailure(.invalidArgs, "unknown tool")
        }
        if LockState.isLocked() { throw HelperFailure.screenLocked }
        try Permissions.require(for: tool)
        switch tool {
        case "screenshot":
            return try await screenshot(args, context: context)
        case "ax_tree":
            return try await axTree(args, context: context)
        case "app_list":
            return ToolOutput(result: await WorkspaceControl.appList(neverCapture: context.neverCapture))
        default:
            let result = try await action(tool, args, context: context)
            return await withCaptureAfter(result, context: context)
        }
    }

    public func status() async -> HelperStatusDTO {
        HelperStatusDTO(
            running: true, accessibility: Permissions.accessibility,
            screenRecording: Permissions.screenRecording, version: version,
            screenLocked: LockState.isLocked(),
            frontmostApp: await frontmost()?.bundleId)
    }

    /// The target the daemon's policy judges, resolved here and never taken from the model:
    /// the element's app, role (`AXSecureTextField` for a password field) and frame for
    /// `ax_press` / `ax_set_value`, the focused element's role for every action, the
    /// frontmost app and the main display size. Unknown parts stay `nil` (the daemon fails
    /// closed).
    public func inspect(tool: String, args: JSONValue) async -> InspectDTO {
        var dto = InspectDTO()
        dto.frontmostApp = await frontmost()?.bundleId
        let main = CGDisplayBounds(CGMainDisplayID())
        dto.screenSize = [Double(main.width), Double(main.height)]
        guard Permissions.accessibility, !LockState.isLocked() else { return dto }
        if tool == "ax_press" || tool == "ax_set_value",
            let raw = args["elementId"]?.stringValue, let id = ElementID.parse(raw),
            let app = await WorkspaceControl.app(bundleId: id.bundleId)
        {
            let info = try? await AXQueue.run {
                try AccessibilityReader.elementInfo(
                    pid: app.pid, path: id.path, identifier: id.identifier)
            }
            if let info {
                dto.elementApp = app.bundleId
                dto.elementRole = info.role
                dto.elementFrame = info.frame
            }
        }
        if HelperTools.isAction(tool) {
            dto.focusedRole = try? await AXQueue.run { AccessibilityReader.focusedRole() }
        }
        return dto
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
        let capture = try await ScreenCapture.capture(target, width: width, context: context)
        remember(capture, target: target, width: width)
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
        try context.ensureCapturable(bundleId: app.bundleId)
        let maxNodes = Self.maxTreeNodes
        let root = try await AXQueue.run {
            try AccessibilityReader.readTree(
                pid: app.pid, bundleId: app.bundleId, maxDepth: depth, maxNodes: maxNodes)
        }
        let nodes = pruneTree(root, bundleId: app.bundleId, maxDepth: depth, maxNodes: maxNodes)
        let data = try JSONEncoder().encode(nodes)
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        return ToolOutput(result: .object(["app": .string(app.bundleId), "nodes": json]))
    }

    /// The app with the keyboard focus (accessibility, always fresh), else what NSWorkspace
    /// reports.
    private func frontmost() async -> AppRef? {
        if Permissions.accessibility,
            let pid = try? await AXQueue.run({ AccessibilityReader.focusedApplicationPid() }),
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
            // Move, then one down/up group per click: a double click checks in between.
            EventSynth.post(EventSynth.mouseMove(to: point))
            let clicks = EventSynth.clickGroups(at: point, button: button, count: Int(count))
            for (i, group) in clicks.enumerated() {
                if i > 0 { try await context.checkInterrupted() }
                EventSynth.post(group)
            }
            return .emptyObject
        case "type":
            guard let text = args["text"]?.stringValue else {
                throw HelperFailure(.invalidArgs, "text required")
            }
            var typed = 0
            for ch in text {
                try await context.checkInterrupted()
                EventSynth.post(EventSynth.character(ch))
                typed += 1
                try await pause(Self.stepDelay)
            }
            return .object(["typed": .int(Int64(typed))])
        case "key":
            guard let keys = args["keys"]?.stringValue else {
                throw HelperFailure(.invalidArgs, "keys required")
            }
            guard let combos = KeyCombo.parseSequence(keys) else {
                throw HelperFailure(.invalidArgs, "unknown key")
            }
            for (i, combo) in combos.enumerated() {
                if i > 0 {
                    try await pause(Self.stepDelay)
                    try await context.checkInterrupted()
                }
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
            try await drag(from: from, to: to, context: context)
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
    private func drag(from: CGPoint, to: CGPoint, context: ToolContext) async throws {
        let groups = EventSynth.dragSteps(from: from, to: to, steps: 12)
        var pressed = false
        do {
            for (i, group) in groups.enumerated() {
                if i > 0 { try await context.checkInterrupted() }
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
        let title = args["title"]?.stringValue
        try await AXQueue.run {
            try AccessibilityReader.focusWindow(pid: app.pid, frame: nil, title: title)
        }
        return .object(["app": .string(app.bundleId)])
    }

    // MARK: Capture after an action

    private func withCaptureAfter(_ result: JSONValue, context: ToolContext) async -> ToolOutput {
        guard Permissions.screenRecording else { return ToolOutput(result: result) }
        try? await Task.sleep(for: Self.settleDelay)
        let previous = last.withLock { $0 }
        let index: Int
        if case .display(let i, _) = previous?.target { index = i } else { index = 0 }
        let width = previous?.width ?? ScreenCapture.defaultWidth
        let target = CaptureTarget.display(index: index, app: nil)
        guard let capture = try? await ScreenCapture.capture(target, width: width, context: context)
        else { return ToolOutput(result: result) }
        remember(capture, target: target, width: width)
        return ToolOutput(
            result: result, screenshotJpegB64: capture.jpeg.base64EncodedString(),
            thumbJpegB64: capture.thumb.base64EncodedString())
    }

    private func remember(_ capture: Capture, target: CaptureTarget, width: CGFloat) {
        last.withLock {
            $0 = LastCapture(geometry: capture.geometry, target: target, width: width)
        }
    }

    // MARK: Arguments

    /// Screen point of the capture pixel named by `xKey`, `yKey`. Before any capture, the
    /// main display at 1280 px wide (what the daemon assumes).
    private func point(_ args: JSONValue, _ xKey: String, _ yKey: String) throws -> CGPoint {
        let x = try number(args, xKey)
        let y = try number(args, yKey)
        let geometry =
            last.withLock { $0?.geometry }
            ?? CaptureGeometry.display(
                bounds: CGDisplayBounds(CGMainDisplayID()), width: ScreenCapture.defaultWidth)
        return try geometry.screenPoint(x: x, y: y)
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

private struct LastCapture: Sendable {
    var geometry: CaptureGeometry
    var target: CaptureTarget
    var width: CGFloat
}

private struct Monitors {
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
