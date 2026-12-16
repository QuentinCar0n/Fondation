import CoreGraphics
import Foundation
import Testing

@testable import ComputerHelperCore

/// Pure parts of `System/` that run everywhere: events are built but never posted, no
/// screen is captured, no permission is asked. Kept out of `ComputerHelperSystemTests` so the
/// gated run on a granted Mac stays the 11 tests of the plan.
struct SystemPureTests {
    @Test func builtEventsCarryMarker() throws {
        let point = CGPoint(x: 10, y: 20)
        var events: [CGEvent] = []
        events += EventSynth.mouseMove(to: point)
        events += EventSynth.click(at: point, button: .left, count: 2)
        events += EventSynth.click(at: point, button: .right, count: 1)
        events += EventSynth.keyPress(keyCode: 1, flags: .maskCommand)
        events += EventSynth.character("é")
        events += EventSynth.character("\n")
        events += EventSynth.scroll(at: point, dx: 0, dy: 40)
        events += EventSynth.dragSteps(from: point, to: CGPoint(x: 200, y: 20), steps: 4).flatMap { $0 }
        #expect(events.count > 10)
        for event in events {
            #expect(event.getIntegerValueField(.eventSourceUserData) == EventMarker.value)
        }
    }

    @Test func keyPressCarriesFlagsOnDownAndUp() throws {
        let events = EventSynth.keyPress(keyCode: 0, flags: [.maskCommand, .maskShift])
        #expect(events.count == 2)
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        for event in events {
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == 0)
            #expect(event.flags.contains(.maskCommand) && event.flags.contains(.maskShift))
        }
    }

    @Test func doubleClickCountsClicks() {
        let events = EventSynth.click(at: .zero, button: .left, count: 2)
        let downs = events.filter { $0.type == .leftMouseDown }
        #expect(downs.map { $0.getIntegerValueField(.mouseEventClickState) } == [1, 2])
        let right = EventSynth.click(at: .zero, button: .right, count: 1)
        #expect(right.contains { $0.type == .rightMouseDown })
    }

    @Test func keySequencesAndNames() {
        #expect(KeyCombo.parse("Cmd+A")?.keyCode == 0)
        #expect(KeyCombo.parse("ctrl+option+cmd+.")?.flags == [.maskControl, .maskAlternate, .maskCommand])
        #expect(KeyCombo.parse("escape")?.keyCode == 53)
        #expect(KeyCombo.parse("f5")?.keyCode == 96)
        #expect(KeyCombo.parse("") == nil)
        #expect(KeyCombo.parse("cmd+") == nil)
        #expect(KeyCombo.parse("cmd") == nil)
        #expect(KeyCombo.parseSequence("cmd+a delete")?.count == 2)
        #expect(KeyCombo.parseSequence("cmd+a nokey") == nil)
        #expect(KeyCombo.parseSequence("   ") == nil)
    }

    @Test func captureGeometryMapsPixelsToPoints() throws {
        let g = CaptureGeometry(
            frame: CGRect(x: 100, y: 50, width: 1440, height: 900),
            imageSize: CGSize(width: 1280, height: 800))
        #expect(try g.screenPoint(x: 640, y: 400) == CGPoint(x: 820, y: 500))
        #expect(try g.screenPoint(x: 0, y: 0) == CGPoint(x: 100, y: 50))
        #expect(throws: HelperFailure.self) { try g.screenPoint(x: 1281, y: 10) }
        #expect(throws: HelperFailure.self) { try g.screenPoint(x: -1, y: 10) }
        #expect(throws: HelperFailure.self) { try g.screenPoint(x: .nan, y: 10) }

        let fallback = CaptureGeometry.display(
            bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), width: 1280)
        #expect(fallback.imageSize == CGSize(width: 1280, height: 831))
    }

    @Test func displayOrderPutsMainFirst() {
        #expect(ScreenCapture.orderedDisplays([5, 1, 3], main: 3) == [3, 1, 5])
        #expect(ScreenCapture.orderedDisplays([2, 1], main: 9) == [1, 2])
    }

    @Test func captureExclusionsCoverNeverCaptureAndHelper() {
        let list = NeverCapture.defaults
        #expect(
            ScreenCapture.isExcluded(
                bundleId: "com.1password.1password", pid: 10, neverCapture: list, ownPid: 1))
        #expect(
            ScreenCapture.isExcluded(
                bundleId: "COM.APPLE.KEYCHAINACCESS", pid: 10, neverCapture: list, ownPid: 1))
        // The helper's own windows (the banner) are always left out.
        #expect(ScreenCapture.isExcluded(bundleId: nil, pid: 1, neverCapture: list, ownPid: 1))
        #expect(
            !ScreenCapture.isExcluded(
                bundleId: "com.apple.TextEdit", pid: 10, neverCapture: list, ownPid: 1))
    }

    @Test func jpegAndThumbnail() throws {
        let image = try #require(solidImage(width: 1280, height: 800))
        let data = try #require(ScreenCapture.jpeg(image))
        #expect(data.prefix(2) == Data([0xFF, 0xD8]))
        let thumb = try #require(ScreenCapture.thumbnail(image))
        #expect(thumb.width == 320)
        #expect(thumb.height == 200)
    }

    @Test func effectiveRoleReportsSecureSubrole() {
        #expect(
            AccessibilityReader.effectiveRole(role: "AXTextField", subrole: "AXSecureTextField")
                == "AXSecureTextField")
        #expect(AccessibilityReader.effectiveRole(role: "AXButton", subrole: nil) == "AXButton")
        #expect(
            AccessibilityReader.effectiveRole(role: "AXSecureTextField", subrole: nil)
                == "AXSecureTextField")
        #expect(AccessibilityReader.effectiveRole(role: nil, subrole: nil) == nil)
    }

    @Test func lockStateReadsSessionDictionary() {
        #expect(LockState.isLocked(session: ["CGSSessionScreenIsLocked": true]))
        #expect(LockState.isLocked(session: ["CGSSessionScreenIsLocked": 1]))
        #expect(!LockState.isLocked(session: ["kCGSSessionOnConsoleKey": true]))
        #expect(!LockState.isLocked(session: ["CGSSessionScreenIsLocked": false]))
        // Another user on the console, or no window server session: the screen is not ours.
        #expect(LockState.isLocked(session: ["kCGSSessionOnConsoleKey": false]))
        #expect(LockState.isLocked(session: nil))
    }

    @Test func toolsNeedTheirPermissions() {
        #expect(Permissions.needed(for: "screenshot") == [.screenRecording])
        #expect(Permissions.needed(for: "ax_tree") == [.accessibility])
        #expect(Permissions.needed(for: "type") == [.accessibility])
        #expect(Permissions.needed(for: "app_list").isEmpty)
        #expect(Permissions.needed(for: "app_open").isEmpty)
        #expect(
            Permissions.failure(.accessibility)
                == HelperFailure(.permissionMissing, "accessibility permission missing"))
    }

    private func solidImage(width: Int, height: Int) -> CGImage? {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        ctx?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx?.makeImage()
    }
}
