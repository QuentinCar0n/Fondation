#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import FondationKit

/// The versions of an artifact in a row that scrolls (#30): the selected one is whole on screen, also after
/// the text grows. At the largest text its picture was half past the edge.
@MainActor @Suite(.serialized) struct ArtifactVersionStripTests {
    @MainActor @Observable final class Look { var textSize: CGFloat = 16 }

    struct Page: View {
        let model: ArtifactViewerModel
        let look: Look
        var body: some View {
            var fonts = AppFonts()
            fonts.textSize = look.textSize
            return ArtifactVersionStrip(model: model, look: .now(.light, textScale: fonts.textScale))
                .environment(\.appFonts, fonts)
        }
    }

    private final class Versions: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        /// `/api/artifacts/art_<n>` has n versions. Their pages are not kept.
        override func startLoading() {
            let url = request.url!
            let count = Int(url.lastPathComponent.replacingOccurrences(of: "art_", with: "")) ?? 0
            let found = url.lastPathComponent.hasPrefix("art_")
            let rows = (1...max(count, 1)).map { #"{"version":\#($0),"title":"T","created_at_ms":1}"# }.joined(separator: ",")
            let body = #"{"id":"art_\#(count)","title":"T","state":"ready","version":\#(count),"versions":[\#(rows)]}"#
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: found ? 200 : 404, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func viewer(versions: Int) async throws -> ArtifactViewerModel {
        let item = try JSONDecoder().decode(TurnItem.self, from: Data("""
        {"id":"i","thread_id":"t","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"html_visual",\
        "html":"","artifact":{"id":"art_\(versions)","kind":"chart","state":"ready","version":\(versions),"version_count":\(versions)}}}
        """.utf8))
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        let web = URLSessionConfiguration.ephemeral
        web.protocolClasses = [Versions.self]
        store.session = URLSession(configuration: web)
        let model = ArtifactViewerModel(item, store: store)
        await model.loadVersions()
        #expect(model.versions.count == versions)
        return model
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    /// What the row shows, and where the picture of `version` is in it.
    private static func place(of version: Int, count: Int, in host: NSView) throws -> (shown: ClosedRange<CGFloat>, picture: ClosedRange<CGFloat>) {
        let scroll = try #require(scrollView(in: host)), shown = scroll.contentView.bounds
        let all = try #require(scroll.documentView).frame.width
        let width = (all - 16 - CGFloat(count - 1) * 4) / CGFloat(count) // 8 pt at each end, 4 pt between two
        let start = 8 + CGFloat(version - 1) * (width + 4)
        return (shown.minX...shown.maxX, start...(start + width))
    }

    /// 3 versions fit at the standard text and scroll at the largest one. 12 always scroll.
    @Test(arguments: [(3, 1), (3, 2), (12, 1), (12, 6), (12, 12)])
    func theSelectedVersionStaysWholeWhenTheTextGrows(count: Int, version: Int) async throws {
        let model = try await viewer(versions: count), look = Look()
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 100, width: 300, height: 260), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: Page(model: model, look: look))
        window.contentView = host
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(400))
        #expect((Self.scrollView(in: host) == nil) == (count == 3))
        model.selected = version == count ? nil : version
        if let scroll = Self.scrollView(in: host) { // the person scrolled to it, then chose it
            let x = try Self.place(of: version, count: count, in: host).picture.lowerBound - 8
            scroll.contentView.scroll(to: NSPoint(x: min(x, scroll.documentView!.frame.width - scroll.contentView.bounds.width), y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        try await Task.sleep(for: .milliseconds(200))
        look.textSize = 24
        try await Task.sleep(for: .milliseconds(600))
        let (shown, picture) = try Self.place(of: version, count: count, in: host)
        #expect(shown.lowerBound <= picture.lowerBound + 1 && picture.upperBound <= shown.upperBound + 1,
                "version \(version) of \(count) is at \(picture), the row shows \(shown)")
    }
}
#endif
