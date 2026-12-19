import CoreGraphics
import Testing
@testable import FondationKit

/// Landscape on a simulator's portrait video: the panel turns the picture a quarter and maps
/// touches back to the framebuffer's fractions.
@MainActor @Suite struct DeviceScreenTurnTests {
    private let portraitVideo = CGSize(width: 1206, height: 2622)

    @Test func onlyAPortraitPictureOfALandscapeDeviceTurns() {
        #expect(DeviceScreenTurn.needed(orientation: "landscapeLeft", picture: portraitVideo) == .left)
        #expect(DeviceScreenTurn.needed(orientation: "landscapeRight", picture: portraitVideo) == .right)
        #expect(DeviceScreenTurn.needed(orientation: "portrait", picture: portraitVideo) == .none)
        // A JPEG frame simctl already rotated is wider than tall: shown as it is.
        #expect(DeviceScreenTurn.needed(orientation: "landscapeLeft", picture: CGSize(width: 2622, height: 1206)) == .none)
        #expect(DeviceScreenTurn.needed(orientation: "landscapeLeft", picture: nil) == .none)
    }

    @Test func landscapeLeftMapsShownCornersToTheFramebuffer() {
        let t = DeviceScreenTurn.left
        // The device's top went left: the shown top-left corner is the framebuffer's top-right.
        #expect(t.deviceNormalized(0, 0) == (1, 0))
        #expect(t.deviceNormalized(1, 0) == (1, 1))
        #expect(t.deviceNormalized(0, 1) == (0, 0))
        #expect(t.deviceNormalized(1, 1) == (0, 1))
        #expect(t.deviceNormalized(0.5, 0.5) == (0.5, 0.5))
        #expect(t.degrees == -90)
    }

    @Test func landscapeRightIsTheMirrorTurn() {
        let t = DeviceScreenTurn.right
        #expect(t.deviceNormalized(0, 0) == (0, 1))
        #expect(t.deviceNormalized(1, 0) == (0, 0))
        #expect(t.deviceNormalized(1, 1) == (1, 0))
        #expect(t.degrees == 90)
        #expect(DeviceScreenTurn.none.deviceNormalized(0.2, 0.7) == (0.2, 0.7))
    }

    @Test func aTapOnTheTurnedPictureLandsOnTheFramebufferPoint() {
        // Shown landscape picture 800 x 368: a tap a quarter across and near the top.
        let size = CGSize(width: 800, height: 368)
        let p = CGPoint(x: 200, y: 36.8)
        let tap = DeviceTouchScreen.input(start: p, end: p, size: size, durationMs: 80, turn: .left)
        #expect(tap["type"] as? String == "tap")
        #expect(abs((tap["x"] as? Double ?? -1) - 0.9) < 1e-9)
        #expect(abs((tap["y"] as? Double ?? -1) - 0.25) < 1e-9)
    }

    @Test func aSwipeAcrossTheTurnedPictureRunsAlongTheFramebuffer() {
        // Left to right on the shown landscape picture is top to bottom on the framebuffer.
        let size = CGSize(width: 800, height: 368)
        let s = DeviceTouchScreen.input(start: CGPoint(x: 80, y: 184), end: CGPoint(x: 720, y: 184),
                                        size: size, durationMs: 200, turn: .left)
        #expect(s["type"] as? String == "swipe")
        #expect(abs((s["x1"] as? Double ?? -1) - 0.5) < 1e-9)
        #expect(abs((s["y1"] as? Double ?? -1) - 0.1) < 1e-9)
        #expect(abs((s["y2"] as? Double ?? -1) - 0.9) < 1e-9)
    }

    @Test func noHomeGestureFromTheBottomOfATurnedPicture() {
        let size = CGSize(width: 800, height: 368)
        let up = DeviceTouchScreen.input(start: CGPoint(x: 400, y: 366), end: CGPoint(x: 400, y: 200),
                                         size: size, durationMs: 150, turn: .left)
        #expect(up["type"] as? String == "swipe")
    }
}
