import Foundation
import ImageIO
import SwiftUI

/// Where the pixels of a Markdown image (`![alt](target)`) come from.
///
/// An agent cites an image it wrote on the host by its absolute path, a `~` path, a `file://`
/// address or a path relative to the thread folder. The Mac app can read such a file when it
/// runs on the host; the iPhone cannot, so the daemon serves it (`GET /api/media`).
public enum MarkdownMediaSource: Hashable, Sendable {
    /// http(s) or `data:` address, loaded as is.
    case web(URL)
    /// A file readable on this device.
    case local(URL)
    /// A file on the host, read through the daemon. `path` is the cited path, unchanged
    /// (the daemon resolves `~` and relative paths against the thread folder).
    case host(path: String)
    /// A picture an agent sent with a `media` item (#29), kept on disk by `MediaFileCache`.
    case media(MediaFileRef)

    /// Classifies a Markdown image target. `fileExists` says whether an absolute path is
    /// readable here (true on the Mac that runs the daemon, false on the phone).
    public static func of(_ raw: String, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> MarkdownMediaSource? {
        var target = raw.trimmingCharacters(in: .whitespaces)
        if target.hasPrefix("<"), target.hasSuffix(">") { target = String(target.dropFirst().dropLast()) }
        guard !target.isEmpty else { return nil }
        let lower = target.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:") {
            return URL(string: target).map(MarkdownMediaSource.web)
        }
        var path: String
        if lower.hasPrefix("file://") {
            guard let u = URL(string: target) ?? URL(string: target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "") else { return nil }
            path = u.path
        } else if let colon = target.firstIndex(of: ":"), !target[..<colon].contains("/"),
                  target[..<colon].count > 1 {
            // Another scheme (mailto:, javascript:, app links): not an image file.
            return nil
        } else {
            path = target.removingPercentEncoding ?? target
        }
        if path.hasPrefix("/") {
            let local = URL(fileURLWithPath: path)
            return fileExists(local.path) ? .local(local) : .host(path: path)
        }
        if path.hasPrefix("~/") {
            let expanded = NSString(string: path).expandingTildeInPath
            if expanded.hasPrefix("/"), fileExists(expanded) { return .local(URL(fileURLWithPath: expanded)) }
            return .host(path: path)
        }
        // Relative: only the daemon knows the thread folder.
        guard !path.hasPrefix("#") else { return nil }
        return .host(path: path)
    }

    var fileName: String {
        switch self {
        // The path of a `data:` address is the image itself.
        case .web(let u): u.scheme?.lowercased() == "data" || u.lastPathComponent.isEmpty ? "image" : u.lastPathComponent
        case .local(let u): u.lastPathComponent
        case .host(let p): (p as NSString).lastPathComponent
        case .media(let ref): ref.filename
        }
    }

    var isHost: Bool { if case .host = self { true } else { false } }
    var isMedia: Bool { if case .media = self { true } else { false } }
}

/// The daemon that serves host images, and the thread whose folder relative paths are read in.
public struct MarkdownMediaHost: Hashable, Sendable {
    public var baseURL: URL
    public var threadId: String?

    public init(baseURL: URL, threadId: String?) {
        self.baseURL = baseURL
        self.threadId = threadId
    }

    private func url(_ route: String, _ items: [URLQueryItem]) -> URL {
        var c = URLComponents(url: baseURL.appendingPathComponent(route), resolvingAgainstBaseURL: false)!
        var q = items
        if let threadId { q.append(URLQueryItem(name: "thread", value: threadId)) }
        c.queryItems = q
        // `+` stays literal in a query; the daemon reads it as a plus, not a space.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    public func metaURL(path: String) -> URL { url("api/media/meta", [URLQueryItem(name: "path", value: path)]) }

    /// The image, at most `width` pixels wide (nil: the original). `version` makes the address
    /// immutable, so the disk cache answers without asking the host again.
    public func imageURL(path: String, width: Int?, version: String?) -> URL {
        var items = [URLQueryItem(name: "path", value: path)]
        if let width { items.append(URLQueryItem(name: "w", value: String(width))) }
        if let version { items.append(URLQueryItem(name: "v", value: version)) }
        return url("api/media", items)
    }

    public var openURL: URL { baseURL.appendingPathComponent("api/media/open") }
}

/// What the daemon (or the local file header) says about an image before its pixels arrive.
public struct MarkdownMediaMeta: Codable, Hashable, Sendable {
    public var name: String
    public var width: Int
    public var height: Int
    public var bytes: Int64
    public var version: String?

    public var aspectRatio: CGFloat? {
        width > 0 && height > 0 ? CGFloat(width) / CGFloat(height) : nil
    }
}

/// Why an image did not load, in words the tile can show.
public struct MarkdownMediaError: Error, Hashable, Sendable {
    public var reason: String
    public var message: String

    static let offline = MarkdownMediaError(reason: "offline", message: "The host did not answer.")
    static let timedOut = MarkdownMediaError(reason: "timed-out", message: "The image took too long to arrive.")
    static let undecodable = MarkdownMediaError(reason: "undecodable", message: "This image format cannot be shown.")
    static let noHost = MarkdownMediaError(reason: "no-host", message: "The image is on the host and no host is connected.")

    static func from(status: Int, body: Data) -> MarkdownMediaError {
        struct Body: Decodable { let error: String?; let reason: String? }
        if let b = try? JSONDecoder().decode(Body.self, from: body), let msg = b.error {
            return MarkdownMediaError(reason: b.reason ?? "http-\(status)", message: msg)
        }
        switch status {
        case 403: return MarkdownMediaError(reason: "forbidden", message: "This connection cannot read host files.")
        case 404: return MarkdownMediaError(reason: "not-found", message: "The image file is not on the host.")
        default: return MarkdownMediaError(reason: "http-\(status)", message: "The host could not send the image.")
        }
    }

    static func from(_ error: Error) -> MarkdownMediaError {
        if let e = error as? MarkdownMediaError { return e }
        if let e = error as? MediaFileError { return MarkdownMediaError(reason: e.isFinal ? "gone" : "media", message: e.message) }
        if let u = error as? URLError {
            return u.code == .timedOut ? .timedOut : .offline
        }
        return .offline
    }
}

/// A decoded image, shared between views (a CGImage is immutable).
public final class MarkdownDecodedImage: @unchecked Sendable {
    public let cgImage: CGImage
    public let data: Data?
    init(cgImage: CGImage, data: Data?) {
        self.cgImage = cgImage
        self.data = data
    }

    public var pixelSize: CGSize { CGSize(width: cgImage.width, height: cgImage.height) }
}

/// Download progress of big images, read by the placeholders (0...1, by request key).
@MainActor @Observable
public final class MarkdownMediaProgress {
    public static let shared = MarkdownMediaProgress()
    public private(set) var fraction: [String: Double] = [:]
    func set(_ key: String, _ value: Double?) { fraction[key] = value }
}

/// Loads Markdown images: memory cache of decoded images, disk cache of downloaded bytes
/// (keyed by path, version and width, so a rewritten file is fetched again), one download per
/// image however many views ask, cancelled once no view waits for it any more.
public actor MarkdownImageLoader {
    public static let shared = MarkdownImageLoader()

    /// Widths asked of the daemon, rounded up so nearby screen sizes share one copy
    /// (same steps as the daemon's own buckets).
    static let widthSteps = [256, 384, 512, 640, 828, 1024, 1280, 1600, 2048, 2560]

    private let session: URLSession
    private let diskCache: URLCache
    private var metas: [String: (meta: MarkdownMediaMeta, at: Date)] = [:]
    private var inflight: [String: (task: Task<MarkdownDecodedImage, Error>, waiters: Int)] = [:]

    init() {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("fondation-markdown-media", isDirectory: true)
        diskCache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 256 << 20, directory: dir)
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = diskCache
        cfg.requestCachePolicy = .useProtocolCachePolicy
        // Idle time between two packets; a slow relay still delivers within this.
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 180
        cfg.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: cfg)
        decodedRef.value.totalCostLimit = 96 << 20
    }

    public static func bucket(_ px: Int) -> Int {
        widthSteps.first { $0 >= px } ?? widthSteps.last!
    }

    static func metaKey(_ source: MarkdownMediaSource, host: MarkdownMediaHost?) -> String {
        // The same bytes, whatever the address of the host is now.
        if case .media(let ref) = source { return "media|\(ref.hash)" }
        return "\(host?.baseURL.absoluteString ?? "-")|\(host?.threadId ?? "-")|\(source)"
    }

    static func imageKey(_ source: MarkdownMediaSource, host: MarkdownMediaHost?, width: Int?) -> String {
        "\(metaKey(source, host: host))|\(width.map(String.init) ?? "full")"
    }

    /// Readers share a download only from the same address: the old one of a host answers late or never.
    static func flightKey(_ source: MarkdownMediaSource, host: MarkdownMediaHost?, width: Int?) -> String {
        let key = imageKey(source, host: host, width: width)
        if case .media(let ref) = source { return "\(ref.baseURL.absoluteString)|\(key)" }
        return key
    }

    /// The decoded image if it is already in memory (no work, no wait).
    public nonisolated func cached(_ source: MarkdownMediaSource, host: MarkdownMediaHost?, width: Int?) -> MarkdownDecodedImage? {
        // NSCache is thread safe.
        decodedRef.value.object(forKey: Self.imageKey(source, host: host, width: width) as NSString)
    }

    /// The largest copy in memory, to show while the full image loads.
    public nonisolated func largestCached(_ source: MarkdownMediaSource, host: MarkdownMediaHost?) -> MarkdownDecodedImage? {
        Self.widthSteps.reversed().lazy.compactMap { self.cached(source, host: host, width: $0) }.first
    }

    private nonisolated let decodedRef = UncheckedBox(NSCache<NSString, MarkdownDecodedImage>())

    /// Pixel sizes already learned (meta or decoded image), by source: a row rebuilt while scrolling
    /// reserves the image's real height at once instead of a 4:3 box that then grows or shrinks.
    private nonisolated let sizesRef = UncheckedBox(NSCache<NSString, MarkdownKnownSize>())

    public nonisolated func knownPixelSize(_ source: MarkdownMediaSource, host: MarkdownMediaHost?) -> CGSize? {
        sizesRef.value.object(forKey: Self.metaKey(source, host: host) as NSString)?.size
    }

    public nonisolated func rememberPixelSize(_ size: CGSize, _ source: MarkdownMediaSource, host: MarkdownMediaHost?) {
        guard size.width > 0, size.height > 0 else { return }
        sizesRef.value.setObject(MarkdownKnownSize(size), forKey: Self.metaKey(source, host: host) as NSString)
    }

    /// Forgets what failed or may be stale for `source`, before a retry.
    public func forget(_ source: MarkdownMediaSource, host: MarkdownMediaHost?) {
        metas[Self.metaKey(source, host: host)] = nil
    }

    // ── Meta ──

    /// Size and version. nil for web images (their size is known once loaded).
    public func meta(_ source: MarkdownMediaSource, host: MarkdownMediaHost?) async throws -> MarkdownMediaMeta? {
        let key = Self.metaKey(source, host: host)
        if let m = metas[key], Date().timeIntervalSince(m.at) < 300 { return m.meta }
        let meta: MarkdownMediaMeta?
        switch source {
        case .web:
            return nil
        case .local(let url):
            meta = await Task.detached(priority: .userInitiated) { Self.localMeta(url) }.value
        case .media(let ref):
            // The item gives the size in pixels; the name of the bytes is their version.
            meta = MarkdownMediaMeta(name: ref.filename, width: 0, height: 0, bytes: ref.size, version: ref.hash)
        case .host(let path):
            guard let host else { throw MarkdownMediaError.noHost }
            var req = URLRequest(url: host.metaURL(path: path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let data: Data, resp: URLResponse
            do { (data, resp) = try await DaemonClient.shared.data(for: req, via: session) } catch let e as URLError where e.code == .cancelled {
                throw CancellationError()
            } catch { throw MarkdownMediaError.from(error) }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw MarkdownMediaError.from(status: status, body: data) }
            meta = try? JSONDecoder().decode(MarkdownMediaMeta.self, from: data)
        }
        if let meta { metas[key] = (meta, Date()) }
        return meta
    }

    static func localMeta(_ url: URL) -> MarkdownMediaMeta? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        let swap = (5...8).contains(orientation)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return MarkdownMediaMeta(name: url.lastPathComponent, width: swap ? h : w, height: swap ? w : h,
                                 bytes: size, version: "\(Int64(mtime * 1000))-\(size)")
    }

    // ── Pixels ──

    /// The image, decoded at most `width` pixels wide (nil: full size). Concurrent callers for
    /// the same image share one download; it is cancelled when every caller has gone.
    public func image(_ source: MarkdownMediaSource, host: MarkdownMediaHost?, width: Int?, meta: MarkdownMediaMeta?) async throws -> MarkdownDecodedImage {
        let key = Self.imageKey(source, host: host, width: width)
        if let hit = decodedRef.value.object(forKey: key as NSString) { return hit }
        let flight = Self.flightKey(source, host: host, width: width)
        let task: Task<MarkdownDecodedImage, Error>
        if let running = inflight[flight] {
            inflight[flight]?.waiters = running.waiters + 1
            task = running.task
        } else {
            let session = session
            let big = (meta?.bytes ?? 0) > 1_500_000 || source.isMedia
            task = Task { try await Self.fetch(source, host: host, width: width, meta: meta, key: key, reportProgress: big, session: session) }
            inflight[flight] = (task, 1)
        }
        do {
            let img = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { await self.leave(flight) }
            }
            inflight[flight] = nil
            decodedRef.value.setObject(img, forKey: key as NSString, cost: img.cgImage.bytesPerRow * img.cgImage.height)
            return img
        } catch {
            if Task.isCancelled { throw CancellationError() }
            inflight[flight] = nil
            throw MarkdownMediaError.from(error)
        }
    }

    private func leave(_ flight: String) {
        guard var entry = inflight[flight] else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            entry.task.cancel()
            inflight[flight] = nil
        } else {
            inflight[flight] = entry
        }
    }

    private static func fetch(_ source: MarkdownMediaSource, host: MarkdownMediaHost?, width: Int?, meta: MarkdownMediaMeta?,
                              key: String, reportProgress: Bool, session: URLSession) async throws -> MarkdownDecodedImage {
        let data: Data
        switch source {
        case .local(let url):
            data = try await Task.detached(priority: .userInitiated) {
                do { return try Data(contentsOf: url, options: .mappedIfSafe) } catch {
                    throw MarkdownMediaError(reason: "not-found", message: "The image file cannot be read.")
                }
            }.value
        case .web(let url):
            if url.scheme == "data" {
                guard let d = try? Data(contentsOf: url) else { throw MarkdownMediaError.undecodable }
                data = d
            } else {
                data = try await download(URLRequest(url: url, timeoutInterval: 25), key: key, reportProgress: reportProgress, session: session)
            }
        case .host(let path):
            guard let host else { throw MarkdownMediaError.noHost }
            let req = URLRequest(url: host.imageURL(path: path, width: width, version: meta?.version), timeoutInterval: 25)
            data = try await download(req, key: key, reportProgress: reportProgress, session: session)
        case .media(let ref):
            do {
                let file = try await MediaFileCache.shared.file(ref) { f in
                    if reportProgress { Task { @MainActor in MarkdownMediaProgress.shared.set(key, f) } }
                }
                if reportProgress { await MarkdownMediaProgress.shared.set(key, nil) }
                data = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: file, options: .mappedIfSafe) }.value
            } catch {
                if reportProgress { await MarkdownMediaProgress.shared.set(key, nil) }
                throw error
            }
        }
        try Task.checkCancellation()
        var maxPixel: Int? = width.map { w in
            guard let meta, meta.width > 0 else { return w * 2 }
            return Int((Double(w) * max(1, Double(meta.height) / Double(meta.width))).rounded(.up))
        }
        // An agent can send up to 64 MB: the whole picture, at a size a phone can hold in memory.
        if maxPixel == nil, case .media = source { maxPixel = mediaFullPixels }
        guard let cg = decode(data, maxPixel: maxPixel) else { throw MarkdownMediaError.undecodable }
        return MarkdownDecodedImage(cgImage: cg, data: width == nil ? data : nil)
    }

    #if os(iOS)
    static let mediaFullPixels = 4_096
    #else
    static let mediaFullPixels = 8_192
    #endif

    /// Bytes of `req`, from the disk cache when the address is versioned, reporting progress.
    private static func download(_ req: URLRequest, key: String, reportProgress: Bool, session: URLSession) async throws -> Data {
        if let cached = session.configuration.urlCache?.cachedResponse(for: req),
           (cached.response as? HTTPURLResponse)?.statusCode == 200,
           req.url?.query?.contains("v=") == true {
            return cached.data
        }
        let bytes: URLSession.AsyncBytes, resp: URLResponse
        do { (bytes, resp) = try await DaemonClient.shared.bytes(for: req, via: session) } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch { throw MarkdownMediaError.from(error) }
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        var data = Data()
        let expected = resp.expectedContentLength
        if expected > 0 { data.reserveCapacity(Int(expected)) }
        var lastReport = Date.distantPast
        do {
            var chunk = [UInt8]()
            chunk.reserveCapacity(64 << 10)
            for try await b in bytes {
                chunk.append(b)
                if chunk.count >= 64 << 10 {
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                    if reportProgress, expected > 0, Date().timeIntervalSince(lastReport) > 0.1 {
                        lastReport = Date()
                        let f = min(1, Double(data.count) / Double(expected))
                        await MarkdownMediaProgress.shared.set(key, f)
                    }
                }
            }
            data.append(contentsOf: chunk)
        } catch {
            if reportProgress { await MarkdownMediaProgress.shared.set(key, nil) }
            if Task.isCancelled { throw CancellationError() }
            throw MarkdownMediaError.from(error)
        }
        if reportProgress { await MarkdownMediaProgress.shared.set(key, nil) }
        guard status == 200, let http else { throw MarkdownMediaError.from(status: status, body: data) }
        if let cache = session.configuration.urlCache {
            cache.storeCachedResponse(CachedURLResponse(response: http, data: data), for: req)
        }
        return data
    }

    /// Decodes `data`, downsampled so its longest side is at most `maxPixel` (EXIF rotation applied).
    static func decode(_ data: Data, maxPixel: Int?) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let maxPixel { opts[kCGImageSourceThumbnailMaxPixelSize] = maxPixel }
        else if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
            opts[kCGImageSourceThumbnailMaxPixelSize] = max(w, h)
        }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Opens the file on the host (Finder's default app), for an image the phone cannot show.
    public static func openOnHost(_ path: String, host: MarkdownMediaHost) async -> Bool {
        var req = URLRequest(url: host.openURL, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: String] = ["path": path]
        if let t = host.threadId { body["thread"] = t }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (_, resp) = try? await DaemonClient.shared.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }
}

/// A reference that crosses isolation domains; only for thread-safe types (NSCache).
final class MarkdownKnownSize: NSObject, @unchecked Sendable {
    let size: CGSize
    init(_ size: CGSize) { self.size = size }
}

final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
