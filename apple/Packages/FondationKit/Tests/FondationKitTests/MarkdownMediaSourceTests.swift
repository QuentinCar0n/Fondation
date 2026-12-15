import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FondationKit

/// Where a Markdown image is read from: on the device, through the daemon, or the web.
struct MarkdownMediaSourceTests {
    private let nothingLocal: (String) -> Bool = { _ in false }
    private let everythingLocal: (String) -> Bool = { _ in true }

    @Test func webAddressesStayAsIs() {
        #expect(MarkdownMediaSource.of("https://example.com/a.png", fileExists: nothingLocal)
            == .web(URL(string: "https://example.com/a.png")!))
        #expect(MarkdownMediaSource.of("HTTP://example.com/a.png", fileExists: nothingLocal) != nil)
        if case .web = MarkdownMediaSource.of("data:image/png;base64,AAAA", fileExists: nothingLocal) {} else {
            Issue.record("data: should be a web source")
        }
    }

    @Test func absolutePathOnThePhoneGoesThroughTheHost() {
        let raw = "/Users/me/project/design/palette.png"
        #expect(MarkdownMediaSource.of(raw, fileExists: nothingLocal) == .host(path: raw))
    }

    @Test func absolutePathOnTheMacIsReadLocally() {
        let raw = "/Users/me/project/design/palette.png"
        #expect(MarkdownMediaSource.of(raw, fileExists: everythingLocal) == .local(URL(fileURLWithPath: raw)))
    }

    @Test func fileURLsAndEncodedSpaces() {
        #expect(MarkdownMediaSource.of("file:///tmp/My%20Shot.png", fileExists: nothingLocal) == .host(path: "/tmp/My Shot.png"))
        #expect(MarkdownMediaSource.of("/tmp/My%20Shot.png", fileExists: nothingLocal) == .host(path: "/tmp/My Shot.png"))
        #expect(MarkdownMediaSource.of("</tmp/My Shot.png>", fileExists: nothingLocal) == .host(path: "/tmp/My Shot.png"))
    }

    @Test func relativeAndHomePathsAreResolvedByTheDaemon() {
        #expect(MarkdownMediaSource.of("design/neutre.png", fileExists: everythingLocal) == .host(path: "design/neutre.png"))
        #expect(MarkdownMediaSource.of("./out/a.jpg", fileExists: everythingLocal) == .host(path: "./out/a.jpg"))
        #expect(MarkdownMediaSource.of("~/Desktop/a.png", fileExists: nothingLocal) == .host(path: "~/Desktop/a.png"))
    }

    @Test func otherSchemesAndEmptyTargetsAreRefused() {
        #expect(MarkdownMediaSource.of("mailto:a@b.c", fileExists: everythingLocal) == nil)
        #expect(MarkdownMediaSource.of("javascript:alert(1)", fileExists: everythingLocal) == nil)
        #expect(MarkdownMediaSource.of("   ", fileExists: everythingLocal) == nil)
        #expect(MarkdownMediaSource.of("#anchor", fileExists: everythingLocal) == nil)
    }

    @Test func hostAddressesCarryPathThreadWidthAndVersion() throws {
        let host = MarkdownMediaHost(baseURL: URL(string: "http://127.0.0.1:50999")!, threadId: "thr 1")
        let url = host.imageURL(path: "/Users/me/a+b c.png", width: 1280, version: "17-42")
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(comps.path == "/api/media")
        let q = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(q["path"] == "/Users/me/a+b c.png")
        #expect(q["w"] == "1280")
        #expect(q["v"] == "17-42")
        #expect(q["thread"] == "thr 1")
        // A literal plus must reach the daemon as %2B, not as a space.
        #expect(url.absoluteString.contains("a%2Bb"))
        #expect(host.metaURL(path: "x.png").path == "/api/media/meta")
    }

    @Test func widthsRoundUpToSharedSteps() {
        #expect(MarkdownImageLoader.bucket(1) == 256)
        #expect(MarkdownImageLoader.bucket(1260) == 1280)
        #expect(MarkdownImageLoader.bucket(840) == 1024)
        #expect(MarkdownImageLoader.bucket(99_999) == 2560)
    }

    @Test func daemonErrorsBecomeReadableMessages() {
        let body = Data(#"{"error":"The image is outside the project folders.","reason":"outside-workspace"}"#.utf8)
        let e = MarkdownMediaError.from(status: 403, body: body)
        #expect(e.reason == "outside-workspace")
        #expect(e.message == "The image is outside the project folders.")
        #expect(MarkdownMediaError.from(status: 404, body: Data()).reason == "not-found")
        #expect(MarkdownMediaError.from(URLError(.timedOut)).reason == "timed-out")
    }

    @Test func localFilesReportSizeAndDecodeDownsampled() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mdmedia-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("wide.png")
        try Self.png(width: 1200, height: 600).write(to: file)

        let meta = try #require(MarkdownImageLoader.localMeta(file))
        #expect(meta.width == 1200 && meta.height == 600)
        #expect(meta.aspectRatio == 2)
        let small = try #require(MarkdownImageLoader.decode(try Data(contentsOf: file), maxPixel: 300))
        #expect(small.width == 300 && small.height == 150)
    }

    @Test func concurrentLoadsShareOneDecode() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mdmedia-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.png")
        try Self.png(width: 64, height: 32).write(to: file)
        let source = MarkdownMediaSource.local(file)
        let loader = MarkdownImageLoader.shared
        async let a = loader.image(source, host: nil, width: 256, meta: nil)
        async let b = loader.image(source, host: nil, width: 256, meta: nil)
        let (x, y) = try await (a, b)
        #expect(x === y)
        #expect(loader.cached(source, host: nil, width: 256) === x)
    }

    /// A plain grey PNG made with ImageIO.
    static func png(width: Int, height: Int) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }
}
