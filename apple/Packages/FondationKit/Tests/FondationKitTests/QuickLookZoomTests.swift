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

    /// Several pictures (#29): the panel closes into the thumbnail of the one it shows last.
    @Test func eachPictureHasItsOwnThumbnail() {
        let (window, first) = thumbnail()
        let second = NSView(frame: NSRect(x: 120, y: 30, width: 64, height: 64))
        window.contentView?.addSubview(second)
        let zoom = QuickLookZoom()
        zoom.register("a", first)
        zoom.register("b", second)
        for (id, view) in [("b", second), ("a", first)] {
            _ = zoom.previewPanel(nil, sourceFrameOnScreenFor: QuickLookItem(url: nil, title: id, source: id))
            #expect(zoom.sourceFrame(reduceMotion: false) == window.convertToScreen(view.frame))
        }
    }

    /// Quick Look reads the file on its own threads. An item of the main actor stopped the app there.
    @Test func theFileIsReadOnAnyThread() async {
        let file = URL(fileURLWithPath: "/tmp/a.png")
        let item = QuickLookItem(url: nil, source: "a")
        item.url = file
        // By name, as Quick Look does: nothing goes back to the main thread first.
        let (url, title) = await Task.detached { (item.value(forKey: "previewItemURL") as? URL, item.value(forKey: "previewItemTitle") as? String) }.value
        #expect(url == file)
        #expect(title == "a.png")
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
