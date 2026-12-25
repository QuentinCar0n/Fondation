#if os(macOS)
import AppKit
import Network
import Testing
import WebKit
@testable import FondationKit

/// The picture of the card stands in for the page while the viewer opens, and the card has the picture of the new
/// version when the viewer closes (#30, #31). Both were seen on the film of ART8.
@MainActor @Suite(.serialized) struct ArtifactViewerPictureTests {
    /// Loads a page that is busy for `busy` ms as soon as it is loaded: nothing is painted before. Then waits for its paint.
    private func waitForPaint(busy: Int) async throws -> Duration {
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 100, width: 300, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = ArtifactPageHost(frame: CGRect(x: 0, y: 0, width: 300, height: 300), forms: false)
        window.contentView?.addSubview(host.webView)
        window.orderBack(nil)
        var loaded: ContinuousClock.Instant?
        host.onLoaded = { loaded = .now }
        host.load("<body>1<script>addEventListener('load',()=>setTimeout(()=>{const t=Date.now();while(Date.now()-t<\(busy));},0))</script>",
                  look: .now(.light, textScale: 1))
        for _ in 0..<400 where loaded == nil { try await Task.sleep(for: .milliseconds(10)) }
        let start = try #require(loaded)
        await host.painted()
        return start.duration(to: .now)
    }

    /// The picture left 120 ms after the load. A page that had painted nothing by then was blank for a moment.
    @Test func thePictureWaitsForAPageThatPaintsLate() async throws {
        let waited = try await waitForPaint(busy: 700)
        #expect(waited > .milliseconds(500), "the picture left after \(waited)")
    }

    /// A page that never paints still opens: the wait has an end.
    @Test func aPageThatNeverPaintsStillOpens() async throws {
        let waited = try await waitForPaint(busy: 6_000)
        #expect(waited > .milliseconds(1_300) && waited < .milliseconds(3_000), "waited \(waited)")
    }

    /// A picture that never answers keeps the load open: the page is usable, and the picture of the card hid it for a minute.
    @Test func aPageWithADeadPictureIsNotHiddenForLong() async throws {
        let dead = try NWListener(using: .tcp, on: .any)
        dead.newConnectionHandler = { $0.start(queue: .main) } // takes the request, and says nothing
        dead.start(queue: .main)
        defer { dead.cancel() }
        for _ in 0..<200 where dead.port?.rawValue ?? 0 == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let port = try #require(dead.port?.rawValue)
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 100, width: 300, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = ArtifactPageHost(frame: CGRect(x: 0, y: 0, width: 300, height: 300), forms: false)
        window.contentView?.addSubview(host.webView)
        window.orderBack(nil)
        var shown = 0
        host.onShown = { shown += 1 }
        let start = ContinuousClock.now
        host.load("<body><p>Ready</p><img src=\"http://127.0.0.1:\(port)/never.png\">", look: .now(.light, textScale: 1))
        for _ in 0..<1_200 where shown == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let waited = start.duration(to: .now)
        #expect(shown == 1 && !host.loaded, "the load must still be open, or this proves nothing")
        #expect(waited > .seconds(2.5) && waited < .seconds(6), "waited \(waited)")
        try await Task.sleep(for: .seconds(5)) // the limit of 8 s passes: the page is not shown a second time
        #expect(shown == 1)
    }

    /// The card is not drawn while the viewer covers it: it came back with the page of before, for about 3 seconds.
    @Test func aNewVersionInTheViewerPreparesThePictureOfTheCard() async throws {
        let id = "art_\(UUID().uuidString)"
        let item = try JSONDecoder().decode(TurnItem.self, from: Data("""
        {"id":"i","thread_id":"t","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"html_visual",\
        "html":"<p>new page</p>","artifact":{"id":"\(id)","kind":"chart","state":"ready","version":2,"version_count":2}}}
        """.utf8))
        let before = ArtifactPictureRequest(artifact: id, version: 1, html: "<p>old</p>", size: CGSize(width: 200, height: 120), scale: 1,
                                            look: .now(.light, textScale: 1))
        let model = ArtifactViewerModel(item, store: FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!), cardPicture: before)
        let after = ArtifactPictureRequest(artifact: id, version: 2, html: "<p>new page</p>", size: before.size, scale: 1, look: before.look)
        #expect(ArtifactPictures.shared.ready(after.key) == nil)
        model.versionChanged()
        for _ in 0..<800 where ArtifactPictures.shared.ready(after.key) == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(ArtifactPictures.shared.ready(after.key) != nil)
    }
}
#endif
