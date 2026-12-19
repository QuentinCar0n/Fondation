import CoreGraphics
import Foundation
import Testing

@testable import ComputerHelperCore

/// Real accessibility, events and capture against the fixture app. Disabled unless
/// `FONDATION_HELPER_AX_TESTS=1` (see `AXGate`). Serialized: they share the mouse, the
/// keyboard and the frontmost app. Each test gets a backend whose takeover tap runs (actions
/// are refused without it), with no bot turn active.
@Suite(.serialized, .disabled(if: !AXGate.enabled, AXGate.reason))
final class SystemAXTests: Sendable {
    let backend = SystemBackend()
    let state = HelperState()

    init() {
        // Never start the tap outside a gated run, even if a skipped suite were instantiated.
        if AXGate.enabled { backend.startMonitoring(state: state) }
    }

    deinit {
        backend.stopMonitoring()
    }

    @Test func axTreeMasksPasswordField() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        let out = try await backend.run(
            tool: "ax_tree", args: .object(["app": .string(Fixture.bundleId)]),
            context: openContext())
        let json = String(decoding: try JSONEncoder().encode(out.result), as: UTF8.self)
        #expect(!json.contains(Fixture.secret))
        #expect(out.result["truncated"] == .bool(false))
        let nodes = try await fixtureTree(backend)
        let password = nodes.first { ElementID.parse($0.id)?.identifier == "fixture.password" }
        #expect(password?.value == AXTree.redacted)
        #expect(elementId(nodes, identifier: "fixture.button") != nil)
        #expect(elementId(nodes, identifier: "fixture.list") != nil)
    }

    @Test func axPressClicksButton() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        let nodes = try await fixtureTree(backend)
        let button = try #require(elementId(nodes, identifier: "fixture.button"))
        _ = try await backend.run(
            tool: "ax_press", args: .object(["elementId": .string(button)]),
            context: openContext())
        #expect(await fixture.waitFor("pressed"))
    }

    @Test func axSetValueWritesField() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        let nodes = try await fixtureTree(backend)
        let field = try #require(elementId(nodes, identifier: "fixture.text"))
        let out = try await backend.run(
            tool: "ax_set_value",
            args: .object(["elementId": .string(field), "value": .string("abc")]),
            context: openContext())
        #expect(await fixture.waitFor("text=3"))
        let reply = String(decoding: try JSONEncoder().encode(out.result), as: UTF8.self)
        #expect(!reply.contains("abc"))
    }

    @Test func typeEntersText() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        try await focusFixture(backend, fixture, role: "AXTextField")
        let out = try await backend.run(
            tool: "type", args: .object(["text": .string("hello")]), context: openContext())
        #expect(await fixture.waitFor("text=5"))
        #expect(out.result["typed"] == .int(5))
    }

    @Test func keyShortcutReachesApp() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        try await focusFixture(backend, fixture)
        _ = try await backend.run(
            tool: "key", args: .object(["keys": .string("cmd+a")]), context: openContext())
        #expect(await fixture.waitFor("selectAll"))
    }

    /// Proves the capture pixel to screen point mapping (Retina included): click the button
    /// at the pixel where the last screenshot shows it.
    @Test func clickHitsButtonAtCapturedPixel() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        try await focusFixture(backend, fixture)
        let shot = try await backend.run(
            tool: "screenshot", args: .object(["display": .int(0)]), context: openContext())
        let width = try #require(shot.result["width"]?.doubleValue)
        let height = try #require(shot.result["height"]?.doubleValue)
        let nodes = try await fixtureTree(backend)
        let button = try #require(
            nodes.first { ElementID.parse($0.id)?.identifier == "fixture.button" })
        let f = try #require(button.frame)
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let x = (f[0] + f[2] / 2 - bounds.minX) * width / bounds.width
        let y = (f[1] + f[3] / 2 - bounds.minY) * height / bounds.height
        try await requireFixtureFocused(fixture)
        _ = try await backend.run(
            tool: "click", args: .object(["x": .double(x), "y": .double(y)]),
            context: openContext())
        #expect(await fixture.waitFor("pressed"))
    }

    @Test func secureFieldIsDetected() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        let nodes = try await fixtureTree(backend)
        let password = try #require(elementId(nodes, identifier: "fixture.password"))
        let info = await backend.inspect(
            tool: "ax_set_value", args: .object(["elementId": .string(password)]))
        #expect(info.elementRole == AXTree.secureRole)
        #expect(info.elementApp == Fixture.bundleId)
        #expect(info.elementFrame?.count == 4)
        #expect(info.screenSize?.count == 2)
    }

    @Test func neverCaptureAppsAreExcludedFromFilter() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        let list = NeverCapture.defaults + [Fixture.bundleId]
        try await focusFixture(backend, fixture)

        // The production exclusion list holds the fixture.
        let snapshot = try await ScreenCapture.fetchContent()
        let excluded = ScreenCapture.displayExclusions(
            snapshot.content, neverCapture: list, ownPid: getpid())
        #expect(excluded.contains { $0.processID == fixture.pid })
        #expect(!excluded.contains { $0.bundleIdentifier == "com.apple.finder" })

        // The frontmost app is the fixture: `ax_tree` without `app` resolves it and refuses.
        try await requireFixtureFocused(fixture)
        await #expect(throws: HelperFailure.neverCaptured) {
            _ = try await self.backend.run(
                tool: "ax_tree", args: .emptyObject, context: openContext(list))
        }
        // Through the router with `app` named.
        let routerState = HelperState()
        await routerState.setNeverCapture(list)
        let router = RequestRouter(backend: backend, state: routerState, token: { "t" })
        let line = #"{"id":"n1","token":"t","tool":"ax_tree","args":{"app":"\#(Fixture.bundleId)"},"workspace":{"kind":"session"}}"#
        let reply = await router.handle(line: line)
        #expect(reply.contains(#""code":"not_found""#))

        // The image: the fixture's key-colour window is in an unfiltered capture and absent
        // from the filtered one (same production `capture` path).
        let nodes = try await fixtureTree(backend)
        let window = try #require(nodes.first { $0.role == "AXWindow" }?.frame)
        let rect = CGRect(x: window[0], y: window[1], width: window[2], height: window[3])
        let cache = ContentCache()
        try await requireFixtureFocused(fixture)
        let shown = try await ScreenCapture.capture(
            .display(index: 0, app: nil), width: 8192, context: openContext(), cache: cache)
        let hidden = try await ScreenCapture.capture(
            .display(index: 0, app: nil), width: 8192, context: openContext(list), cache: cache)
        #expect(try keyColourShare(shown, in: rect) > 0.05)
        #expect(try keyColourShare(hidden, in: rect) < 0.001)
    }

    @Test func ownEventsCarryMarker() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        let seen = SeenEvents()
        let tap = InputTap { userData, _ in seen.add(userData) }
        #expect(tap.start())
        defer { tap.stop() }
        await state.setBanner(BannerState(botName: "Test", phase: .running))
        try await focusFixture(backend, fixture)
        // A pointer move where the pointer already is, and a bare shift (types nothing).
        EventSynth.post(EventSynth.mouseMove(to: EventSynth.pointerLocation()))
        // Both built before either is posted: a press without its release would leave shift
        // held on the user's Mac.
        let shift = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: true))
        let release = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false))
        shift.type = .flagsChanged
        shift.flags = .maskShift
        release.type = .flagsChanged
        release.flags = []
        EventSynth.post([shift, release])
        #expect(await eventually { seen.all.filter { $0 == EventMarker.value }.count >= 2 })
        // Through the backend's own stream: no takeover.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await !state.takeover.takenOver)
    }

    @Test func realEventTriggersTakeover() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        #expect(backend.takeoverWatchRunning)
        await state.setBanner(BannerState(botName: "Test", phase: .running))
        try await focusFixture(backend, fixture)
        // Posted by another event source, without the marker: a real user event.
        let source = CGEventSource(stateID: .privateState)
        let event = try #require(
            CGEvent(
                mouseEventSource: source, mouseType: .mouseMoved,
                mouseCursorPosition: EventSynth.pointerLocation(), mouseButton: .left))
        #expect(event.getIntegerValueField(.eventSourceUserData) != EventMarker.value)
        try await requireFixtureFocused(fixture)
        event.post(tap: .cghidEventTap)
        #expect(await eventually { await state.takeover.takenOver })
    }
}
