#if os(macOS)
import AppKit
import SwiftUI
import Testing
import WebKit
@testable import FondationKit

/// Compare opens two new pages, and closing it a third one (#31). None of them is an empty place: on the film of
/// ART2 both panes were empty, one of them for 4 seconds.
@MainActor @Suite(.serialized) struct ArtifactCompareCoverTests {
    /// `/api/artifacts/<id>` has two versions, `/versions/<n>` a page.
    private final class Versions: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let url = request.url!
            let rows = #"{"version":1,"title":"T","created_at_ms":1},{"version":2,"title":"T","created_at_ms":2}"#
            let id = url.pathComponents.first { $0.hasPrefix("art_") } ?? ""
            let body = #"{"id":"\#(id)","title":"T","state":"ready","version":2,"created_at_ms":1,"html":"\#(ArtifactCompareCoverTests.page("one"))","versions":[\#(rows)]}"#
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private let look = ArtifactLook.now(.light, textScale: Double(AppFonts().textScale))
    /// A band at the top of a white page, which is busy for half a second when it is loaded: it is painted after that.
    nonisolated private static func page(_ text: String) -> String {
        "<body style='margin:0;background:#fff'><div style='height:20px;background:#f0f'></div><p>\(text)</p>"
            + "<script>addEventListener('load',()=>setTimeout(()=>{const t=Date.now();while(Date.now()-t<500);},0))</script>"
    }

    /// A viewer at version 2 of 2, open in a window as wide as `width`, with its page on screen and its versions open.
    /// `card`: the width of the page of the card whose picture it opens with; the page is then not waited for.
    private func open(width: CGFloat, card: CGFloat? = nil) async throws -> (model: ArtifactViewerModel, window: NSWindow) {
        let item = try JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": "i", "thread_id": "t", "run_id": "r", "ordinal": 1, "created_at_ms": 1, "updated_at_ms": 1,
            "kind": ["type": "html_visual", "html": Self.page("two"),
                     "artifact": ["id": "art_\(UUID().uuidString)", "kind": "chart", "state": "ready", "version": 2, "version_count": 2]] as [String: Any],
        ] as [String: Any]))
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        let web = URLSessionConfiguration.ephemeral
        web.protocolClasses = [Versions.self]
        store.session = URLSession(configuration: web)
        let drawn = card.map { ArtifactPictureRequest(artifact: "art_card", version: 2, html: "", size: CGSize(width: $0, height: $0 * 0.62), scale: 1, look: look) }
        let picture = card == nil ? nil : NSImage(size: NSSize(width: 4, height: 3), flipped: false) { _ in true }.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let model = ArtifactViewerModel(item, store: store, opening: picture, cardPicture: drawn)
        await model.loadVersions()
        await model.loadPage(1)
        try #require(model.versions.count == 2 && model.html(1) != nil)
        // As in ArtifactViewerPresenter: the page passes under the bar of the window.
        let hosting = NSHostingController(rootView: ArtifactViewer(model: model).preferredColorScheme(.light))
        hosting.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: width, height: 700))
        window.setFrameOrigin(NSPoint(x: -3000, y: 100))
        window.orderBack(nil)
        if card != nil { return (model, window) }
        model.browsing = true
        try await until { model.page?.isShown == true }
        return (model, window)
    }

    private func until(_ seconds: Double = 12, at line: SourceLocation = #_sourceLocation, _ done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !done(), .now < end { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done(), sourceLocation: line)
    }

    private static func all<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view, !view.isHidden else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { all(type, in: $0) }
    }

    private func signs(_ window: NSWindow) -> Int { Self.all(NSProgressIndicator.self, in: window.contentView).count }

    @Test func compareAndTheWayBackShowASignUntilTheirPagesArePainted() async throws {
        let (model, window) = try await open(width: 700) // too wide for the small pictures
        defer { window.close() }
        #expect(signs(window) == 0)
        model.page = nil // no picture of the page that was on screen
        await model.compare(look)
        try await until(1) { signs(window) == 2 }
        // The page of before has left: a quick way back would find it again, still painted.
        try await until { signs(window) == 0 && Self.all(WKWebView.self, in: window.contentView).count == 2 }
        model.page = nil
        await model.compare(look)
        try await until(1) { signs(window) == 1 }
        try await until { signs(window) == 0 }
    }

    @Test func thePageThatWasOnScreenStandsInForItself() async throws {
        let (model, window) = try await open(width: 420)
        defer { window.close() }
        // On a busy Mac the picture can need more than the 0.2 s that a tap waits: then it is asked again.
        for _ in 0..<40 {
            try await until { model.page?.isShown == true }
            await model.compare(look)
            #expect(model.comparing)
            if model.still(2, look, width: 420) != nil { break }
            await model.compare(look)
        }
        let still = try #require(model.still(2, look, width: 420)), picture = still.image
        #expect(still.size.width == 420 && still.fitted(420) == still.size)
        // It starts at the top of the page, below the bar of the window: the first line is the band of the page.
        let rep = NSBitmapImageRep(cgImage: picture), scale = CGFloat(picture.width) / 420
        let first = try #require(rep.colorAt(x: picture.width / 2, y: Int(4 * scale))?.usingColorSpace(.sRGB))
        let after = try #require(rep.colorAt(x: picture.width / 2, y: Int(26 * scale))?.usingColorSpace(.sRGB))
        #expect(first.redComponent > 0.8 && first.greenComponent < 0.4 && first.blueComponent > 0.8, "first line \(first)")
        #expect(after.greenComponent > 0.9, "after the band \(after)")
        // Another look is another picture.
        #expect(model.still(2, .now(.dark, textScale: 1), width: 700) == nil)
        await model.compare(look)
        try await until(1) { model.still(2, look, width: 420) != nil }
    }

    /// The small picture of the strip is for a phone: a wide pane would show it twice as large as the page.
    @Test func theSmallPictureStandsInOnlyWhereItIsNotEnlargedMuch() async throws {
        let (model, window) = try await open(width: 420)
        defer { window.close() }
        let small = ArtifactPictureRequest.thumb(model.card.id, 1, try #require(model.html(1)), look)
        _ = await ArtifactPictures.shared.picture(small)
        #expect(model.still(1, look, width: 402) != nil)
        #expect(model.still(1, look, width: 700) == nil)
    }

    @Test func aScrolledPageLeavesNoPicture() async throws {
        let host = ArtifactPageHost(frame: CGRect(x: 0, y: 0, width: 300, height: 300), forms: false)
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 100, width: 300, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(host.webView)
        window.orderBack(nil)
        #expect(await host.still() == nil, "nothing is loaded")
        host.load("<body style=\"height:3000px\">1", look: look)
        try await until { host.isShown }
        var picture: ArtifactStandIn?
        for _ in 0..<40 where picture == nil { picture = await host.still() }
        #expect(picture != nil)
        _ = try await host.webView.evaluateJavaScript("window.scrollTo(0,500)")
        #expect(await host.still() == nil)
    }

    // MARK: The live page takes the place of its picture

    /// Three marks at the heights where a chart has its title, a bar and its axis. The page keeps them at any width.
    nonisolated private static let marks = [30, 120, 250]
    nonisolated private static let chart = "<body style='margin:0;background:#fff;position:relative'>"
        + marks.map { "<div style='position:absolute;left:0;right:0;top:\($0)px;height:4px;background:#000'></div>" }.joined()

    /// Where the dark marks begin, in points from the top.
    private func tops(_ image: CGImage, height: CGFloat) throws -> [CGFloat] {
        let rep = NSBitmapImageRep(cgImage: image), point = CGFloat(image.height) / height
        var found: [CGFloat] = [], dark = false
        for y in 0..<image.height {
            let now = try #require(rep.colorAt(x: image.width / 2, y: y)?.usingColorSpace(.sRGB)).redComponent < 0.5
            if now, !dark { found.append(CGFloat(y) / point) }
            dark = now
        }
        return found
    }

    /// On an iPhone the card draws its page 434 pt wide, the strip 360 pt, and the viewer shows it 402 pt wide. On the
    /// film of ART2 the axis of the chart moved by 20 pt when the live page came.
    @Test(arguments: [CGFloat(434), 360])
    func nothingMovesUpOrDownWhenTheLivePageArrives(drawn: CGFloat) async throws {
        func draw(_ width: CGFloat) async throws -> CGImage {
            let request = ArtifactPictureRequest(artifact: "art_\(UUID().uuidString)", version: 1, html: Self.chart,
                                                 size: CGSize(width: width, height: 270), scale: 2, look: look)
            return try #require(await ArtifactPictures.shared.picture(request))
        }
        let live = try tops(try await draw(402), height: 270)
        try #require(live.count == Self.marks.count)
        let picture = ArtifactStandIn(image: try await draw(drawn), size: CGSize(width: drawn, height: 270))
        let shown = ImageRenderer(content: ArtifactStandInView(picture: picture, width: 402))
        shown.scale = 2
        let image = try #require(shown.cgImage)
        #expect(image.width == 804)
        let stood = try tops(image, height: CGFloat(image.height) / 2)
        try #require(stood.count == live.count)
        for (a, b) in zip(stood, live) { #expect(abs(a - b) <= 1, "a mark at \(a) pt goes to \(b) pt") }
    }

    /// A wide window is another page: its picture is enlarged as a whole, not pulled in one direction.
    @Test func aPictureFarFromItsOwnWidthKeepsItsShape() throws {
        let image = try #require(NSImage(size: NSSize(width: 4, height: 3), flipped: false) { _ in true }.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let picture = ArtifactStandIn(image: image, size: CGSize(width: 400, height: 300))
        #expect(picture.fitted(800) == CGSize(width: 800, height: 600))
        #expect(picture.fitted(200) == CGSize(width: 200, height: 150))
        #expect(picture.fitted(380) == CGSize(width: 380, height: 300))
    }

    /// A narrow column, then the window of the viewer: its page is laid out in another way, so nothing of the card is shown
    /// enlarged. Near its own width the picture stands in as before.
    @Test func theWindowOpensWithASignWhenTheCardIsMuchNarrower() async throws {
        let far = try await open(width: 760, card: 320)
        defer { far.window.close() }
        try await until(1) { signs(far.window) == 1 }
        #expect(far.model.opening != nil && far.model.page?.isShown != true, "the sign came after the page")
        try await until { far.model.page?.isShown == true && signs(far.window) == 0 }
        #expect(far.model.opening == nil)

        let near = try await open(width: 760, card: 800)
        defer { near.window.close() }
        try await until(2) { near.model.page != nil }
        #expect(near.model.opening != nil && signs(near.window) == 0)
        #expect(near.model.still(2, look, width: 760) != nil)
        #expect(near.model.still(2, look, width: 1800) == nil, "nor in Compare")
        try await until { near.model.page?.isShown == true }
    }

    /// The viewer opens with the picture of the card, and knows how wide its page was.
    @Test func theViewerOpensWithTheSizeOfThePageOfTheCard() throws {
        let item = try JSONDecoder().decode(TurnItem.self, from: Data("""
        {"id":"i","thread_id":"t","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"html_visual",\
        "html":"<p>page</p>","artifact":{"id":"art_size","kind":"chart","state":"ready","version":1,"version_count":1}}}
        """.utf8))
        let card = ArtifactPictureRequest(artifact: "art_size", version: 1, html: "<p>page</p>", size: CGSize(width: 434, height: 269), scale: 3, look: look)
        let image = try #require(NSImage(size: NSSize(width: 4, height: 3), flipped: false) { _ in true }.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let model = ArtifactViewerModel(item, store: FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!), opening: image, cardPicture: card)
        #expect(model.openingPicture?.size == card.size)
        #expect(model.still(1, look, width: 402)?.size == card.size)
        model.opening = nil
        #expect(model.openingPicture == nil)
    }
}
#endif
