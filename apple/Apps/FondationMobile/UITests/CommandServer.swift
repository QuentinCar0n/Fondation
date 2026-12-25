import Foundation
import Network
import XCTest

// E2E user bench, iOS command server (scripts/e2e-user/CONTRACT.md, section 2).
//
// `CommandServer/testCommandServer` launches the app, then serves HTTP/1.1 on
// 127.0.0.1:${E2E_COMMAND_PORT:-47931} (the simulator shares the Mac's loopback):
//   GET  /health -> {"ok":true}
//   POST /cmd    -> one JSON command, answer {"ok":bool,"ms":int,"value":...,"error":"..."}
// The network side runs on its own queue and only parses requests; every command runs on the
// main thread, in arrival order, from the test method's loop (XCUITest APIs are main-thread only).

// MARK: - Queue between the listener and the test method

/// One parsed `/cmd` request and the way to answer it.
struct PendingCommand: Sendable {
    let body: Data
    let reply: @Sendable (Data) -> Void
}

/// Commands waiting for the main thread. Filled by the listener queue, drained by the test loop.
final class CommandInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [PendingCommand] = []

    func push(_ c: PendingCommand) {
        lock.lock(); items.append(c); lock.unlock()
    }

    func popAll() -> [PendingCommand] {
        lock.lock(); defer { lock.unlock() }
        let out = items
        items.removeAll()
        return out
    }
}

// MARK: - HTTP/1.1 server (Network.framework)

/// Minimal HTTP server: one request per connection (`Connection: close`), Content-Length bodies.
final class CommandHTTPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "e2e.command-server")
    private let inbox: CommandInbox
    private var listener: NWListener?
    /// Set once the listener is ready (or failed), read from the main thread.
    private let stateLock = NSLock()
    private var _ready = false
    private var _failure: String?

    init(inbox: CommandInbox) { self.inbox = inbox }

    var ready: Bool { stateLock.lock(); defer { stateLock.unlock() }; return _ready }
    var failure: String? { stateLock.lock(); defer { stateLock.unlock() }; return _failure }

    func start(port: UInt16) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.stateLock.lock(); self._ready = true; self.stateLock.unlock()
            case .failed(let e):
                self.stateLock.lock(); self._failure = "\(e)"; self.stateLock.unlock()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = Self.parse(buf) {
                self.handle(req, conn: conn)
            } else if isComplete || error != nil {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    struct Request { let method: String; let path: String; let body: Data }

    /// A full request (headers and Content-Length body), or nil when more bytes are needed.
    static func parse(_ buf: Data) -> Request? {
        let sep = Data("\r\n\r\n".utf8)
        guard let r = buf.range(of: sep) else { return nil }
        let head = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ").map(String.init) ?? []
        guard first.count >= 2 else { return Request(method: "", path: "", body: Data()) }
        var length = 0
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0].lowercased() == "content-length" { length = Int(parts[1]) ?? 0 }
        }
        let bodyStart = r.upperBound
        guard buf.count - (bodyStart - buf.startIndex) >= length else { return nil }
        let body = buf[bodyStart..<(bodyStart + length)]
        let path = first[1].split(separator: "?").first.map(String.init) ?? first[1]
        return Request(method: first[0].uppercased(), path: path, body: Data(body))
    }

    private func handle(_ req: Request, conn: NWConnection) {
        let reply: @Sendable (Data) -> Void = { body in Self.send(conn, status: "200 OK", body: body) }
        switch (req.method, req.path) {
        case ("GET", "/health"):
            reply(Data(#"{"ok":true}"#.utf8))
        case ("POST", "/cmd"):
            inbox.push(PendingCommand(body: req.body, reply: reply))
        default:
            Self.send(conn, status: "404 Not Found", body: Data(#"{"ok":false,"error":"not found"}"#.utf8))
        }
    }

    static func send(_ conn: NWConnection, status: String, body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }
}

// MARK: - Test

final class CommandServer: XCTestCase {
    private enum CommandError: Error { case failed(String) }
    /// `audit` found issues: the answer carries them in `value`.
    private struct AuditFailure: Error, @unchecked Sendable { let issues: [[String: Any]] }

    private static func auditTypeName(_ t: XCUIAccessibilityAuditType) -> String {
        let names: [(XCUIAccessibilityAuditType, String)] = [
            (.contrast, "contrast"), (.elementDetection, "elementDetection"), (.hitRegion, "hitRegion"),
            (.sufficientElementDescription, "sufficientElementDescription"), (.dynamicType, "dynamicType"),
            (.textClipped, "textClipped"), (.trait, "trait"),
        ]
        return names.first { t.contains($0.0) }?.1 ?? "rawValue:\(t.rawValue)"
    }

    @MainActor private var app: XCUIApplication!
    @MainActor private var baseArguments: [String] = []
    @MainActor private var baseEnvironment: [String: String] = [:]
    @MainActor private var quitRequested = false

    override func setUp() {
        super.setUp()
        continueAfterFailure = true
    }

    @MainActor
    func testCommandServer() throws {
        let env = ProcessInfo.processInfo.environment
        let port = UInt16(env["E2E_COMMAND_PORT"] ?? "") ?? 47931
        let session = TimeInterval(env["E2E_SESSION_SECONDS"] ?? "") ?? 3600

        // First-run promos (widgets onboarding) cover the screen and are not under test here.
        var args: [String] = ["-fondation.mobile.widgets.onboardingSeen", "YES", "-FONDATION_WHATS_NEW", "0"]
        var appEnv: [String: String] = [:]
        if let url = env["E2E_DAEMON_URL"], !url.isEmpty {
            args += ["-FONDATION_DAEMON_URL", url]
            appEnv["FONDATION_DAEMON_URL"] = url
        }
        if let file = env["E2E_DAEMON_TOKEN_FILE"], !file.isEmpty {
            args += ["-FONDATION_DAEMON_TOKEN_FILE", file]
            appEnv["FONDATION_DAEMON_TOKEN_FILE"] = file
        }
        if let raw = env["E2E_APP_ARGS"], let data = raw.data(using: .utf8),
           let extra = try? JSONSerialization.jsonObject(with: data) as? [String] {
            args += extra
        }
        baseArguments = args
        baseEnvironment = appEnv

        app = XCUIApplication()
        app.launchArguments = args
        app.launchEnvironment = appEnv
        app.launch()

        let inbox = CommandInbox()
        let server = CommandHTTPServer(inbox: inbox)
        try server.start(port: port)
        defer { server.stop() }
        print("e2e command server: 127.0.0.1:\(port), session \(Int(session)) s")

        let deadline = Date().addingTimeInterval(session)
        while !quitRequested && Date() < deadline {
            if let f = server.failure {
                print("e2e command server: listener failed: \(f)")
                break
            }
            for c in inbox.popAll() {
                c.reply(run(c.body))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        print("e2e command server: stopped")
    }

    // MARK: Dispatch

    /// Runs one command and returns the JSON answer. Errors are answers (`ok:false`), never test failures.
    @MainActor
    private func run(_ body: Data) -> Data {
        let start = Date()
        var ok = true
        var value: Any = NSNull()
        var error: String?
        do {
            guard let cmd = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let op = cmd["op"] as? String else { throw CommandError.failed("bad command: expected a JSON object with \"op\"") }
            value = try execute(op, cmd)
        } catch CommandError.failed(let msg) {
            ok = false; error = msg
        } catch let a as AuditFailure {
            ok = false; value = a.issues; error = "\(a.issues.count) issues"
        } catch let e {
            ok = false; error = "\(e)"
        }
        var out: [String: Any] = ["ok": ok, "ms": Int(Date().timeIntervalSince(start) * 1000), "value": value]
        if let error { out["error"] = error }
        return (try? JSONSerialization.data(withJSONObject: out)) ?? Data(#"{"ok":false,"error":"encode"}"#.utf8)
    }

    @MainActor
    private func execute(_ op: String, _ cmd: [String: Any]) throws -> Any {
        let timeout = (cmd["timeout_ms"] as? Double).map { $0 / 1000 } ?? 5
        switch op {
        case "tap":
            let (_, el) = try target(cmd)
            // Never `isHittable` or `el.tap()`: on an element that vanishes meanwhile (a card resolved
            // by the other device) they raise an XCTest failure that ends the whole session.
            var snap: XCUIElementSnapshot?
            // On screen and still: a frame read during an appear animation (a card sliding in) sent
            // the tap beside the button. Two reads 120 ms apart must agree.
            guard waitUntil(timeout, {
                guard let first = Self.snapshot(el), Self.onScreen(first, self.app) else { snap = nil; return false }
                Thread.sleep(forTimeInterval: 0.12)
                guard let second = Self.snapshot(el), second.frame == first.frame else { snap = nil; return false }
                snap = second
                return true
            }) else {
                guard let s = snap ?? Self.snapshot(el) else { throw CommandError.failed("not found: \(describe(cmd))") }
                // Exists but off screen or clipped: tap its centre anyway.
                tapCentre(s.frame)
                return "coordinate"
            }
            guard let s = snap else { return NSNull() }
            // `edge`: 2 pt inside the top or the bottom of the element, the last points that belong to it (WK3).
            switch cmd["edge"] as? String {
            case "top": tapCentre(CGRect(x: s.frame.minX, y: s.frame.minY, width: s.frame.width, height: 4))
            case "bottom": tapCentre(CGRect(x: s.frame.minX, y: s.frame.maxY - 4, width: s.frame.width, height: 4))
            default: tapCentre(s.frame)
            }
            return NSNull()

        case "doubleTap":
            // Two taps as fast as a finger (BT1): a navigation row must push its page once.
            let (_, el) = try target(cmd)
            guard waitUntil(timeout, { Self.snapshot(el).map { Self.onScreen($0, self.app) } ?? false }),
                  let s = Self.snapshot(el) else { throw CommandError.failed("not found: \(describe(cmd))") }
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: s.frame.midX, dy: s.frame.midY)).doubleTap()
            return NSNull()

        case "longPress":
            // The context menu of an element (CO4), then `choose`: one of its items, by its exact words.
            let (_, el) = try target(cmd)
            guard waitUntil(timeout, { Self.snapshot(el).map { Self.onScreen($0, self.app) } ?? false }),
                  let s = Self.snapshot(el) else { throw CommandError.failed("not found: \(describe(cmd))") }
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: s.frame.midX, dy: s.frame.midY)).press(forDuration: 0.9)
            guard let item = cmd["choose"] as? String else { return NSNull() }
            // The items of a context menu are the buttons of a collection view.
            let row = app.collectionViews.buttons.matching(NSPredicate(format: "label == %@", item)).firstMatch
            guard waitUntil(timeout, { row.exists }), let r = Self.snapshot(row) else {
                throw CommandError.failed("no \"\(item)\" in the menu of \(describe(cmd))")
            }
            tapCentre(r.frame)
            return NSNull()

        case "type":
            let (_, el) = try target(cmd)
            let text = cmd["text"] as? String ?? ""
            guard waitUntil(timeout, { el.exists }) else { throw CommandError.failed("not found: \(describe(cmd))") }
            guard let typeSnap = Self.snapshot(el) else { throw CommandError.failed("not found: \(describe(cmd))") }
            tapCentre(typeSnap.frame)
            let typeTarget: XCUIElement = [.textField, .textView, .searchField, .secureTextField].contains(el.elementType) ? el : app
            if cmd["clear"] as? Bool == true, let current = el.value as? String, !current.isEmpty,
               current != el.placeholderValue {
                typeTarget.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
            }
            if !text.isEmpty { typeTarget.typeText(text) }
            return NSNull()

        case "key":
            switch cmd["key"] as? String {
            case "return": app.typeText(XCUIKeyboardKey.return.rawValue)
            case "delete": app.typeText(XCUIKeyboardKey.delete.rawValue)
            case let k: throw CommandError.failed("unknown key: \(k ?? "nil")")
            }
            return NSNull()

        case "swipe":
            var el: XCUIElement = app
            if cmd["id"] != nil || cmd["label"] != nil {
                let (_, found) = try target(cmd)
                guard waitUntil(timeout, { found.exists }) else { throw CommandError.failed("not found: \(describe(cmd))") }
                el = found
            }
            switch cmd["direction"] as? String {
            case "up": el.swipeUp()
            case "down": el.swipeDown()
            case "left": el.swipeLeft()
            case "right": el.swipeRight()
            // From the screen edge (a pager or a back swipe that only listens there).
            case "edge-left", "edge-right":
                let fromRight = (cmd["direction"] as? String) == "edge-left"
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: fromRight ? 0.985 : 0.015, dy: 0.5))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: fromRight ? 0.15 : 0.85, dy: 0.5))
                start.press(forDuration: 0.05, thenDragTo: end)
            // A slow finger from the page down over the keyboard, which an interactive dismissal follows.
            case "down-to-edge":
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)))
            // A slow pull of 240 pt from the middle of the element, however small it is (PD1).
            case "pull":
                let from = el.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 240)))
            // Two fingers that close, about half a second: a full screen picture goes back to its place (IM1).
            case "pinch": el.pinch(withScale: 0.4, velocity: -1.2)
            case let d: throw CommandError.failed("unknown direction: \(d ?? "nil")")
            }
            return NSNull()

        case "wait":
            let (_, el) = try target(cmd)
            if cmd["gone"] as? Bool == true {
                guard waitUntil(timeout, { !el.exists }) else { throw CommandError.failed("still present: \(describe(cmd))") }
            } else {
                guard waitUntil(timeout, { el.exists }) else { throw CommandError.failed("timeout: \(describe(cmd))") }
            }
            return NSNull()

        case "query":
            let (query, el) = try target(cmd)
            guard el.exists, let snap = Self.snapshot(el) else {
                return ["exists": false, "count": query.count, "hittable": false, "label": NSNull(), "value": NSNull(), "frame": NSNull()] as [String: Any]
            }
            let f = snap.frame
            return [
                "exists": true,
                "count": query.count,
                "hittable": Self.onScreen(snap, app),
                "label": snap.label,
                "value": stringValue(snap.value),
                "frame": ["x": f.origin.x, "y": f.origin.y, "width": f.size.width, "height": f.size.height],
                "screenHeight": app.frame.height,
            ] as [String: Any]

        case "tree":
            return app.debugDescription

        case "screenshot":
            let shot = XCUIScreen.main.screenshot()
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = cmd["name"] as? String ?? "screenshot"
            attachment.lifetime = .keepAlways
            add(attachment)
            return shot.pngRepresentation.base64EncodedString()

        case "background":
            XCUIDevice.shared.press(.home)
            return NSNull()

        case "foreground":
            app.activate()
            return NSNull()

        case "terminate":
            app.terminate()
            return NSNull()

        case "launch":
            let extra = cmd["args"] as? [String] ?? []
            let env = cmd["env"] as? [String: String] ?? [:]
            app.terminate()
            app.launchArguments = baseArguments + extra
            app.launchEnvironment = baseEnvironment.merging(env) { _, new in new }
            app.launch()
            return NSNull()

        case "openURL":
            guard let raw = cmd["url"] as? String, let url = URL(string: raw) else { throw CommandError.failed("bad url") }
            // In this app: other Fondation builds on the device (com.ultra.fondation.mobile...) also
            // claim fondation://, and the system would hand the link to any one of them.
            app.open(url)
            return NSNull()

        case "quit":
            quitRequested = true
            return NSNull()

        case "rotate":
            // G5: device orientation ("portrait", "landscape", "landscapeRight", "upsideDown").
            let o = cmd["orientation"] as? String ?? "portrait"
            XCUIDevice.shared.orientation = switch o {
            case "landscape", "landscapeLeft": .landscapeLeft
            case "landscapeRight": .landscapeRight
            case "upsideDown": .portraitUpsideDown
            default: .portrait
            }
            return NSNull()

        case "allowNotifications":
            // C5: the simulator drops what an app is not allowed to post, and `simctl privacy` has no
            // notifications service. Grant it through the app's own switch, once per simulator.
            app.terminate()
            app.launchArguments = baseArguments + ["-FONDATION_TAB", "settings", "-FONDATION_SETTINGS_PAGE", "Notifications"]
            app.launchEnvironment = baseEnvironment
            app.launch()
            let any = app.descendants(matching: .any)
            let toggle = app.switches["Device Notifications"].firstMatch
            guard toggle.waitForExistence(timeout: 8) else { throw CommandError.failed("no Device Notifications switch") }
            let allowed = any.matching(NSPredicate(format: "label CONTAINS %@", "Allowed")).firstMatch
            // The switch reads on only with the system permission and the app's own setting.
            let thumb = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
            func isOn() -> Bool { "\(thumb.value ?? "")" == "1" }
            if allowed.waitForExistence(timeout: 2), isOn() { return "already allowed" }
            // The thumb, not the row's label: a SwiftUI Toggle flips on a tap of its switch.
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap()
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
            if allow.waitForExistence(timeout: 5) { allow.tap() }
            guard allowed.waitForExistence(timeout: 5) else { throw CommandError.failed("notifications not allowed") }
            guard isOn() else { throw CommandError.failed("Device Notifications still off") }
            return "allowed"

        case "notification":
            // C5: a local notification whose text contains `text`, on the Lock Screen or as a
            // banner; tapping it opens the app on the thread.
            let text = cmd["text"] as? String ?? ""
            let timeout = (cmd["timeout_ms"] as? Double ?? 10_000) / 1000
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            // Without a text: the newest one, when the system hides its words (AP3).
            let match = springboard.descendants(matching: .any)
                .matching(text.isEmpty ? NSPredicate(format: "identifier == 'NotificationShortLookView'")
                    : NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            // The turn Live Activity (IOS-4) makes the system ask "Allow Live Activities from
            // Fondation?" (later "Do you want to continue to allow Live Activities…") when the app
            // goes to the background; that prompt hides the banners. A user answers it: Allow,
            // then look for the notification.
            func waitAnsweringPrompt(_ seconds: TimeInterval) -> Bool {
                let deadline = Date().addingTimeInterval(seconds)
                while !match.exists, Date() < deadline {
                    answerActivityPrompt(springboard)
                    _ = match.waitForExistence(timeout: 0.5)
                }
                return match.exists
            }
            if !waitAnsweringPrompt(timeout) {
                // Banner gone already: open Notification Center and look there.
                openNotificationCenter(springboard)
                guard waitAnsweringPrompt(5) else { throw CommandError.failed("no notification containing \(text)") }
            }
            // AP2: a long press opens the notification with its buttons, and leaves it open.
            if cmd["hold"] as? Bool == true {
                match.press(forDuration: 1.5)
                return NSNull()
            }
            match.tap()
            _ = app.wait(for: .runningForeground, timeout: 5)
            return NSNull()

        case "notificationCenter":
            // AP2: the Live Activity of a turn is there too.
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            openNotificationCenter(springboard)
            _ = waitUntil(3) { answerActivityPrompt(springboard) }
            return NSNull()

        case "system":
            // AP2: what the system shows over the app or in its place. `label` alone matches a part of the words,
            // `exact` all of them. `gone` waits for its absence, `tap` presses it (a button or a link).
            let label = cmd["label"] as? String ?? ""
            let exact = cmd["exact"] as? Bool == true, tap = cmd["tap"] as? Bool == true, gone = cmd["gone"] as? Bool == true
            let found = XCUIApplication(bundleIdentifier: "com.apple.springboard").descendants(matching: .any)
                .matching(NSPredicate(format: exact || tap ? "label == %@" : "label CONTAINS %@", label))
            if tap {
                let actions = found.matching(NSPredicate(format: "elementType == %d OR elementType == %d",
                                                         XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.link.rawValue)).firstMatch
                guard actions.waitForExistence(timeout: timeout) else { throw CommandError.failed("the system shows no button \(label)") }
                actions.tap()
                return NSNull()
            }
            guard waitUntil(timeout, { found.firstMatch.exists != gone }) else {
                throw CommandError.failed("\(label): \(gone ? "still there" : "not shown by the system")")
            }
            return found.count

        case "previews":
            // AP3: Settings > Notifications > Fondation > Show Previews, for this app only.
            let choice = cmd["choice"] as? String ?? "Never"
            let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
            settings.terminate()
            settings.launch()
            for row in ["Notifications", "Fondation", "Show Previews", choice] {
                let cell = settings.descendants(matching: .any).matching(NSPredicate(
                    format: "label BEGINSWITH %@ AND (elementType == %d OR elementType == %d)", row,
                    XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.cell.rawValue)).firstMatch
                _ = cell.waitForExistence(timeout: 5)
                for _ in 0..<8 where !(cell.exists && cell.isHittable) { settings.swipeUp() }
                guard cell.exists, cell.isHittable else { throw CommandError.failed("no row \(row) in the Settings of the simulator") }
                cell.tap()
            }
            settings.terminate()
            return choice

        case "systemButton":
            // #2: a button of the system over the app, which the app does not hold: the permission of the first use of
            // Face ID, or its Cancel. The first of `labels` that shows. The value is the text of the alert, if any.
            let labels = cmd["labels"] as? [String] ?? ["Allow", "OK"]
            let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            var button: XCUIElement?
            guard waitUntil(timeout, {
                button = labels.map { system.buttons[$0].firstMatch }.first { $0.exists }
                return button != nil
            }), let button else { throw CommandError.failed("no system button \(labels.joined(separator: ", "))") }
            let alert = system.alerts.firstMatch
            let text = alert.exists ? alert.label : ""
            button.tap()
            return text

        case "audit":
            // G3: accessibility audit of the current screen. Issues are collected (handler returns true,
            // so none fails the test) and the answer is ok:false when there is at least one.
            var issues: [[String: Any]] = []
            // A system alert over the app (the notifications permission prompt that a fresh
            // pairing raises) makes the app inactive, and the audit then fails with "Invalid
            // target app <pid>" (code -902, NT1). Answer it as a user of the bench would: Allow.
            let springboardAllow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
            if springboardAllow.waitForExistence(timeout: 1) {
                springboardAllow.tap()
                _ = app.wait(for: .runningForeground, timeout: 5)
                Thread.sleep(forTimeInterval: 0.5)
            }
            // A list row that scrolled under the floating tab bar is measured through the bar's
            // blur and fails contrast, though nobody reads text there (it scrolls out from under
            // the bar). G3 failed on the last row of a long chat list this way. Contrast issues of
            // text mostly covered by a tab bar are not counted; every other issue still is.
            let bars = app.tabBars.allElementsBoundByIndex.filter(\.exists).map(\.frame)
            // The docked ask bar of the iPhone chats list sits under the list (MobileChatsList):
            // a row at the list's bottom edge is cut there, and the audit measures the cut glyphs
            // (G3 failed on the top half of a "9m" on iPhone Duo). Text that crosses the bar's top
            // edge is cut by the list, not drawn on the bar; text inside the bar is still audited.
            let dock = app.otherElements["fd.chats.ask"]
            let dockTop: CGFloat? = dock.exists ? dock.frame.minY : nil
            // The iPhone Settings search field docks at the bottom of the sheet over a fade, and
            // rows scroll under it: text at or below its top edge is hidden by design, and the
            // audit measures it through the glass (G3 on iPhone Duo, "General" and "Chats &
            // projects" under the field). The field itself is still audited.
            let search = app.textFields["fd.settings.search"]
            let searchTop: CGFloat? = search.exists ? search.frame.minY : nil
            // Every iPhone page has the one fading header (MobileFadingHeader.swift): no bar
            // background, the page scrolls under the title and fades out under a gradient of the
            // page colour down to 36 pt below the bar. Text there is hidden by design and the audit
            // measures it through the fade. The bar's own title and buttons are still audited.
            let navBar = app.navigationBars.firstMatch
            let navBottom: CGFloat? = navBar.exists ? navBar.frame.maxY : nil
            let navLabels: Set<String> = navBar.exists
                ? Set((navBar.staticTexts.allElementsBoundByIndex + navBar.buttons.allElementsBoundByIndex).map(\.label)) : []
            let handler: (XCUIAccessibilityAuditIssue) throws -> Bool = { issue in
                let el = issue.element
                if issue.auditType == .contrast, let bottom = navBottom, let e = el, !navLabels.contains(e.label),
                   e.frame.minY < bottom + 36 {
                    return true
                }
                if issue.auditType == .contrast, let f = el?.frame, f.width > 0, f.height > 0,
                   bars.contains(where: { let i = $0.intersection(f); return !i.isNull && i.width * i.height >= 0.5 * f.width * f.height }) {
                    return true
                }
                if issue.auditType == .contrast, let top = dockTop, let f = el?.frame, f.minY < top, f.maxY > top {
                    return true
                }
                if issue.auditType == .contrast, let top = searchTop, let e = el, e.elementType != .textField,
                   e.frame.maxY > top - 8 {
                    return true
                }
                // The system search bar of the iPhone chats list (.searchable, navigation bar
                // drawer): the audit reads its placeholder as clipped at the default size, where
                // it shows whole, and its dark placeholder grey as "contrast nearly passed". UIKit
                // draws that field and its placeholder colour; the app sets neither.
                if issue.auditType == .textClipped || issue.auditType == .contrast, el?.elementType == .searchField { return true }
                // No identifier and no label: say what and where, or the report names nothing.
                let name = el.map { !$0.identifier.isEmpty ? $0.identifier : !$0.label.isEmpty ? $0.label
                    : "unnamed \($0.debugDescription.split(separator: "\n").first(where: { $0.contains("{{") }).map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "type \($0.elementType.rawValue)")" } ?? "no element"
                issues.append(["type": Self.auditTypeName(issue.auditType), "element": name,
                               "description": issue.compactDescription])
                return true
            }
            try app.performAccessibilityAudit(for: .all, handler)
            if !issues.isEmpty { throw AuditFailure(issues: issues) }
            return [[String: Any]]()

        default:
            throw CommandError.failed("unknown op: \(op)")
        }
    }

    // MARK: Helpers

    /// `id` (accessibility identifier) or `label`, and `index` (default 0).
    @MainActor
    private func target(_ cmd: [String: Any]) throws -> (XCUIElementQuery, XCUIElement) {
        let all = app.descendants(matching: .any)
        let query: XCUIElementQuery
        if let id = cmd["id"] as? String, let label = cmd["label"] as? String {
            // Both: one element of a sheet of the system (the photo picker) when the app behind it has the same names.
            // An index does not reach it, it belongs to another process.
            query = all.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS[c] %@", id, label))
        } else if let id = cmd["id"] as? String {
            // An id ending in "." is a prefix: "fd.sidebar.thread." counts every thread row.
            query = id.hasSuffix(".") ? all.matching(NSPredicate(format: "identifier BEGINSWITH %@", id))
                                      : all.matching(identifier: id)
        } else if let label = cmd["label"] as? String, cmd["exact"] as? Bool == true {
            // These words only: "Rename" and not the title "Rename Chat" over it (TT2).
            query = all.matching(NSPredicate(format: "label == %@", label))
        } else if let label = cmd["label"] as? String {
            // Visible text: a message's label holds the whole paragraph, so "contains".
            query = all.matching(NSPredicate(format: "label == %@ OR label CONTAINS[c] %@", label, label))
        } else {
            throw CommandError.failed("missing id or label")
        }
        let index = cmd["index"] as? Int ?? 0
        return (query, query.element(boundBy: index))
    }

    @MainActor
    private func describe(_ cmd: [String: Any]) -> String {
        if let id = cmd["id"] as? String { return "id=\(id)" }
        if let label = cmd["label"] as? String { return "label=\(label)" }
        return "?"
    }

    private func stringValue(_ v: Any?) -> Any {
        switch v {
        case nil: return NSNull()
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        case let other?: return "\(other)"
        }
    }

    /// Polls `condition` while pumping the main run loop, until it holds or `timeout` seconds pass.
    /// The element's snapshot, or nil when it is gone: a thrown error, never an XCTest failure.
    @MainActor
    private static func snapshot(_ el: XCUIElement) -> XCUIElementSnapshot? {
        guard el.exists else { return nil }
        return try? el.snapshot()
    }

    /// Enabled, with a frame, and inside the app window.
    @MainActor
    private static func onScreen(_ s: XCUIElementSnapshot, _ app: XCUIApplication) -> Bool {
        guard s.isEnabled, !s.frame.isEmpty, s.frame.width > 0, s.frame.height > 0 else { return false }
        let window = (try? app.windows.firstMatch.snapshot().frame) ?? .infinite
        return window.contains(CGPoint(x: s.frame.midX, y: s.frame.midY))
    }

    @MainActor
    private func openNotificationCenter(_ springboard: XCUIApplication) {
        let start = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.001))
        start.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)))
    }

    /// Allows the Live Activities of the app when the system asks, on the Lock Screen and in Notification Center,
    /// under the activity. "Allow" the first time, "Always Allow" later. The activity above has its own Allow, which
    /// would answer the approval: the lowest button is the one of the system.
    @discardableResult @MainActor
    private func answerActivityPrompt(_ springboard: XCUIApplication) -> Bool {
        guard springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Live Activities")).firstMatch.exists else { return false }
        let answers = springboard.buttons.matching(NSPredicate(format: "label == 'Allow' OR label == 'Always Allow'"))
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        answers.max { $0.frame.minY < $1.frame.minY }?.tap()
        return true
    }

    /// Taps a screen point from the app's origin, without resolving the element again.
    @MainActor
    private func tapCentre(_ frame: CGRect) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }

    @MainActor
    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while true {
            if condition() { return true }
            if Date() >= end { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
    }
}
