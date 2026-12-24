#if os(macOS)
import AppKit
import Testing
@testable import FondationKit

/// Quick Look grows out of the clicked thumbnail (issue #25).
@MainActor @Suite struct QuickLookZoomTests {
    private func thumbnail() -> (NSWindow, NSView) {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 300, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = NSView(frame: NSRect(x: 20, y: 30, width: 64, height: 64))
        window.contentView?.addSubview(view)
        return (window, view)
    }

    @Test func theSourceIsTheThumbnailOnScreen() {
        let (window, view) = thumbnail()
        let zoom = QuickLookZoom()
        zoom.register("a", view)
        zoom.aim(at: "a")
        #expect(zoom.sourceFrame(reduceMotion: false) == window.convertToScreen(NSRect(x: 20, y: 30, width: 64, height: 64)))
    }

    @Test func reduceMotionAndAMissingThumbnailFade() {
        let (window, view) = thumbnail()
        let zoom = QuickLookZoom()
        zoom.register("a", view)
        zoom.aim(at: "a")
        #expect(zoom.sourceFrame(reduceMotion: true) == .zero)
        zoom.aim(at: "gone")
        #expect(zoom.sourceFrame(reduceMotion: false) == .zero)
        _ = window
    }
}
#endif
