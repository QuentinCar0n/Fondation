import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WebKit

// Still pictures of artifact pages, for the cards of the conversation (#30). A card shows a picture,
// not a live page: a long chat keeps one image per card instead of one web process per card. A
// picture is named by everything that changes it: artifact, version, width, theme, accent,
// appearance and text size.

struct ArtifactPictureRequest: Hashable, Sendable {
    let artifact: String
    let version: Int
    let html: String
    let size: CGSize
    let scale: CGFloat
    let look: ArtifactLook

    /// The small picture of a version, in the strip of the viewer.
    static func thumb(_ artifact: String, _ version: Int, _ html: String, _ look: ArtifactLook) -> Self {
        Self(artifact: artifact, version: version, html: html, size: CGSize(width: 360, height: 280), scale: 1, look: look)
    }

    /// The same picture of another version.
    func of(_ version: Int, _ html: String) -> Self {
        Self(artifact: artifact, version: version, html: html, size: size, scale: scale, look: look)
    }

    /// Name of the picture in the cache.
    var key: String {
        let named = "\(artifact)|\(version)|\(html.utf8.count)|\(Int(size.width))x\(Int(size.height))@\(scale)|\(look.page)|\(look.script)"
        return SHA256.hash(data: Data(named.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor
final class ArtifactPictures {
    static let shared = ArtifactPictures()

    private let memory: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.totalCostLimit = 60 << 20
        return c
    }()
    /// One page is drawn at a time, the last one asked for first: it is the one on screen.
    private var waiting: [(key: String, start: CheckedContinuation<Void, Never>)] = []
    private var busy = false
    private var trimmed = false

    func ready(_ key: String) -> CGImage? { memory.object(forKey: key as NSString) }

    /// The picture, from memory, from disk, or drawn now. Nil when the page could not be drawn, or
    /// when the card left the screen before its turn.
    func picture(_ request: ArtifactPictureRequest) async -> CGImage? {
        let key = request.key
        #if DEBUG
        if refuses(key) { return nil }
        #endif
        if let hit = ready(key) { return hit }
        let file = Self.folder.appendingPathComponent(key + ".png")
        if let saved = await Self.read(file) {
            keep(saved, key)
            return saved
        }
        await turn(key)
        defer { next() }
        if Task.isCancelled { return nil }
        if let hit = ready(key) { return hit }
        await Self.calm()
        guard !Task.isCancelled, let drawn = await ArtifactStill.draw(request) else { return nil }
        keep(drawn, key)
        // An empty picture may be a busy device, not an empty page: the next launch draws it again.
        guard !ArtifactStill.isPlain(drawn) else { return drawn }
        Self.write(drawn, to: file, trim: !trimmed)
        trimmed = true
        return drawn
    }

    /// The picture for a view that asks again when its page arrives. A request that was replaced says
    /// nothing: its empty answer can come after the picture of the one that replaced it.
    func show(_ request: ArtifactPictureRequest, _ keep: (CGImage?) -> Void) async {
        let made = await picture(request)
        guard !Task.isCancelled else { return }
        keep(made)
    }

    #if DEBUG
    private var refused: Set<String> = []

    /// Test hook: FONDATION_TEST_ARTIFACT_PICTURE_FAIL=1 (launch argument on iOS, environment on the Mac).
    /// The first picture of each card does not come, the one after Retry does (scenario ART1).
    private func refuses(_ key: String) -> Bool {
        let name = "FONDATION_TEST_ARTIFACT_PICTURE_FAIL"
        let on = UserDefaults.standard.string(forKey: name) ?? ProcessInfo.processInfo.environment[name]
        return on == "1" && refused.insert(key).inserted
    }
    #endif

    func keep(_ image: CGImage, _ key: String) {
        memory.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    private func turn(_ key: String) async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append((key, $0)) }
    }

    private func next() {
        if let last = waiting.popLast() { last.start.resume() } else { busy = false }
    }

    /// Waits until no scroll is tracking: making a web view must not take a frame from it.
    private static func calm() async {
        await withCheckedContinuation { done in
            RunLoop.main.perform(inModes: [.default]) { done.resume() }
        }
    }

    // MARK: Disk

    nonisolated private static let folder: URL = {
        let dir = AppFile.artifacts.url()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    nonisolated private static let maxBytes = 64 << 20

    nonisolated private static func read(_ file: URL) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.value
    }

    nonisolated private static func write(_ image: CGImage, to file: URL, trim: Bool) {
        Task.detached(priority: .utility) {
            if let out = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(out, image, nil)
                CGImageDestinationFinalize(out)
            }
            if trim { Self.trim() }
        }
    }

    /// The oldest pictures leave first. Any of them can be drawn again.
    nonisolated private static func trim() {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? [])
            .compactMap { url -> (url: URL, date: Date, size: Int)? in
                guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
                return (url, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0)
            }
            .sorted { $0.date > $1.date }
        var total = 0
        for f in files {
            total += f.size
            if total > maxBytes { try? FileManager.default.removeItem(at: f.url) }
        }
    }
}

/// Draws a page out of sight.
@MainActor
enum ArtifactStill {
    /// The top of the page at `request.size`, on the page surface. Nil when it did not load.
    static func draw(_ request: ArtifactPictureRequest) async -> CGImage? {
        guard let page = await open(request.html, look: request.look, size: request.size) else { return nil }
        defer { page.webView.removeFromSuperview() }
        var picture = await still(page, size: request.size, pixelsPerPoint: request.scale, ground: request.look.page)
        // A device that is busy (just started, or building) can load a page long before it paints it.
        for wait in [250, 600, 1_200, 2_400] {
            guard let now = picture, isPlain(now), !Task.isCancelled else { break }
            try? await Task.sleep(for: .milliseconds(wait))
            picture = await still(page, size: request.size, pixelsPerPoint: request.scale, ground: request.look.page)
        }
        return picture
    }

    /// One color everywhere: nothing is painted yet.
    nonisolated static func isPlain(_ image: CGImage) -> Bool {
        let w = 96, h = 64
        var gray = [UInt8](repeating: 0, count: w * h)
        let drawn = gray.withUnsafeMutableBytes { bytes -> Bool in
            guard let c = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .high
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn, let low = gray.min(), let high = gray.max() else { return false }
        return high - low < 3
    }

    /// A loaded page in a hidden place of the window, with the app's look. The caller removes it.
    static func open(_ html: String, look: ArtifactLook, size: CGSize) async -> ArtifactPageHost? {
        let host = ArtifactPageHost(frame: CGRect(origin: .zero, size: size), forms: false)
        guard let web = host.webView, place(web) else { return nil }
        let ok = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            var answered = false
            func answer(_ ok: Bool) {
                guard !answered else { return }
                answered = true
                done.resume(returning: ok)
            }
            host.onLoaded = { answer(true) }
            host.onFailed = { answer(false) }
            host.load(html, look: look)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(12))
                answer(host.committed) // a slow picture inside the page: draw what is there
            }
        }
        guard ok else { web.removeFromSuperview(); return nil }
        await settle(host, animated: html.contains("@keyframes") || html.contains("requestAnimationFrame"))
        return host
    }

    /// A page out of sight may draw no frame: it is laid out all the same, only the wait is useless.
    private static let patience = 350

    /// Fonts, the first layout of the blocks, then the page's own entrance.
    private static func settle(_ host: ArtifactPageHost, animated: Bool) async {
        let web = host.webView!
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var answered = false
            func answer() {
                guard !answered else { return }
                answered = true
                done.resume()
            }
            web.callAsyncJavaScript("""
                await document.fonts.ready;
                await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
                """, arguments: [:], in: nil, in: .defaultClient) { _ in answer() }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(patience))
                answer()
            }
        }
        try? await Task.sleep(for: .milliseconds(animated ? 900 : 60))
    }

    static func still(_ host: ArtifactPageHost, size: CGSize, pixelsPerPoint: CGFloat, ground: UInt32) async -> CGImage? {
        let c = WKSnapshotConfiguration()
        c.rect = CGRect(origin: .zero, size: size)
        c.afterScreenUpdates = true
        guard let image = try? await host.webView.takeSnapshot(configuration: c) else { return nil }
        #if os(iOS)
        let drawn = image.cgImage
        #else
        let drawn = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        guard let drawn else { return nil }
        return flat(drawn, size: size, scale: pixelsPerPoint, ground: ground)
    }

    /// The page has a clear background: its surface is painted under it.
    private static func flat(_ image: CGImage, size: CGSize, scale: CGFloat, ground: UInt32) -> CGImage? {
        let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let parts = [ground >> 16, ground >> 8, ground].map { CGFloat($0 & 0xFF) / 255 }
        if let color = CGColor(colorSpace: srgb, components: parts + [1]) {
            context.setFillColor(color)
            context.fill(rect)
        }
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        return context.makeImage()
    }

    /// Under everything in the app's window: a web view outside a window does not lay out.
    private static func place(_ web: WKWebView) -> Bool {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive })
                ?? scenes.first(where: { $0.activationState == .foregroundInactive }),
              let window = scene.keyWindow ?? scene.windows.first else { return false }
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
        if #available(iOS 26.0, *) {
            // The blur the system puts under the bars would be in the picture.
            web.scrollView.topEdgeEffect.isHidden = true
            web.scrollView.bottomEdgeEffect.isHidden = true
        }
        window.insertSubview(web, at: 0)
        #else
        let window = stage
        web.setAccessibilityHidden(true)
        window.contentView?.addSubview(web)
        #endif
        return true
    }

    #if os(macOS)
    /// A window nobody sees: the app's own windows can be closed while a page is drawn.
    private static let stage: NSWindow = {
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isExcludedFromWindowsMenu = true
        return w
    }()
    #endif
}
