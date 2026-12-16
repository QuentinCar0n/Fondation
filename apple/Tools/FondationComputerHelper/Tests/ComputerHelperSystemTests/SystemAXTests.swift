import CoreGraphics
import Foundation
import Testing

@testable import ComputerHelperCore

/// Real accessibility, events and capture against the fixture app. Disabled unless
/// `FONDATION_HELPER_AX_TESTS=1` (see `AXGate`). Serialized: they share the mouse, the
/// keyboard and the frontmost app.
@Suite(.serialized, .disabled(if: !AXGate.enabled, AXGate.reason))
struct SystemAXTests {
    let backend = SystemBackend()

    @Test func axTreeMasksPasswordField() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        let out = try await backend.run(
            tool: "ax_tree", args: .object(["app": .string(Fixture.bundleId)]),
            context: openContext())
        let json = String(decoding: try JSONEncoder().encode(out.result), as: UTF8.self)
        #expect(!json.contains(Fixture.secret))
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
        try await focusFixture(backend)
        let out = try await backend.run(
            tool: "type", args: .object(["text": .string("hello")]), context: openContext())
        #expect(await fixture.waitFor("text=5"))
        #expect(out.result["typed"] == .int(5))
    }

    @Test func keyShortcutReachesApp() async throws {
        let fixture = try await Fixture.launch()
        defer { fixture.stop() }
        try await focusFixture(backend)
        _ = try await backend.run(
            tool: "key", args: .object(["keys": .string("cmd+a")]), context: openContext())
        #expect(await fixture.waitFor("selectAll"))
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
        let excluded = try await ScreenCapture.excludedApps(neverCapture: list)
        #expect(excluded.contains { $0.pid == fixture.pid })
        #expect(!excluded.contains { $0.bundleId == "com.apple.finder" })

        // The frontmost app is the fixture: `ax_tree` without `app` resolves it and refuses.
        try await focusFixture(backend)
        await #expect(throws: HelperFailure.neverCaptured) {
            _ = try await backend.run(
                tool: "ax_tree", args: .emptyObject, context: openContext(list))
        }
        // Through the router with `app` named.
        let state = HelperState()
        await state.setNeverCapture(list)
        let router = RequestRouter(backend: backend, state: state, token: { "t" })
        let line = #"{"id":"n1","token":"t","tool":"ax_tree","args":{"app":"\#(Fixture.bundleId)"},"workspace":{"kind":"session"}}"#
        let reply = await router.handle(line: line)
        #expect(reply.contains(#""code":"not_found""#))
        // A display capture still works and leaves the fixture out.
        let shot = try await backend.run(
            tool: "screenshot", args: .object(["width": .int(640)]), context: openContext(list))
        #expect(shot.screenshotJpegB64 != nil)
        #expect(shot.thumbJpegB64 != nil)
    }

    @Test func ownEventsCarryMarker() async throws {
        let seen = SeenEvents()
        let tap = InputTap { userData, _ in seen.add(userData) }
        #expect(tap.start())
        defer { tap.stop() }
        let state = HelperState()
        await state.setBanner(BannerState(botName: "Test", phase: .running))
        let here = CGEvent(source: nil)?.location ?? .zero
        EventSynth.post(EventSynth.mouseMove(to: here))
        #expect(await eventually { seen.all.contains(EventMarker.value) })
        for value in seen.all {
            await state.observeUserEvent(userData: value, at: Date())
        }
        #expect(await !state.takeover.takenOver)
    }

    @Test func realEventTriggersTakeover() async throws {
        let state = HelperState()
        await state.setBanner(BannerState(botName: "Test", phase: .running))
        let monitoring = backend.startMonitoring(state: state)
        defer { backend.stopMonitoring() }
        #expect(monitoring)
        // Posted by another event source, without the marker: a real user event.
        let source = CGEventSource(stateID: .privateState)
        let here = CGEvent(source: nil)?.location ?? .zero
        let event = try #require(
            CGEvent(
                mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: here,
                mouseButton: .left))
        #expect(event.getIntegerValueField(.eventSourceUserData) != EventMarker.value)
        event.post(tap: .cghidEventTap)
        #expect(await eventually { await state.takeover.takenOver })
    }
}
