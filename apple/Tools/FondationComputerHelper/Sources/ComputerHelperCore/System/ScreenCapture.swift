import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import Synchronization
import UniformTypeIdentifiers

/// `size` scaled to `toWidth` pixels wide, height rounded, aspect kept. Points or pixels of
/// the same area give the same result. An empty size or width gives `.zero`.
public func scaledSize(_ size: CGSize, toWidth width: CGFloat) -> CGSize {
    guard size.width > 0, size.height > 0, width > 0, width.isFinite else { return .zero }
    let w = width.rounded()
    let h = max(1, (size.height * w / size.width).rounded())
    return CGSize(width: w, height: h)
}

/// Where the last returned capture sits on screen: tool coordinates (`click`, `scroll`,
/// `drag`) are pixels of that image and become global screen points here.
struct CaptureGeometry: Sendable, Equatable {
    /// Captured area in global screen points (origin top left of the main display).
    var frame: CGRect
    /// Size of the returned image in pixels.
    var imageSize: CGSize

    /// A display capture at `width`, used before any capture was returned.
    static func display(bounds: CGRect, width: CGFloat) -> CaptureGeometry {
        CaptureGeometry(frame: bounds, imageSize: scaledSize(bounds.size, toWidth: width))
    }

    /// Screen point of the image pixel `(x, y)`. Points outside the image are refused. The
    /// right and bottom edges stay on this display (`frame.maxX` is the first point of the
    /// display on the right).
    func screenPoint(x: Double, y: Double) throws -> CGPoint {
        guard x.isFinite, y.isFinite, imageSize.width > 0, imageSize.height > 0,
            x >= 0, y >= 0, x <= imageSize.width, y <= imageSize.height
        else { throw HelperFailure(.invalidArgs, "point outside the last capture") }
        return CGPoint(
            x: min(frame.minX + x * frame.width / imageSize.width, frame.maxX - 0.5),
            y: min(frame.minY + y * frame.height / imageSize.height, frame.maxY - 0.5))
    }

    /// Image pixel of the screen point `p` (the inverse of `screenPoint`, unclamped).
    func imagePoint(_ p: CGPoint) -> CGPoint {
        CGPoint(
            x: (p.x - frame.minX) * imageSize.width / frame.width,
            y: (p.y - frame.minY) * imageSize.height / frame.height)
    }
}

/// One capture, encoded.
struct Capture: Sendable {
    var jpeg: Data
    var thumb: Data
    var geometry: CaptureGeometry
    /// Display shown (for a window, the one holding its centre): the capture after the next
    /// action goes there.
    var displayID: CGDirectDisplayID?
    /// What was captured, for the tool result (`display` or `windowId`, `width`, `height`).
    var info: [String: JSONValue]
}

/// What `screenshot` captures.
enum CaptureTarget: Sendable, Equatable {
    /// Display by index (0 is the main display), optionally only one app's windows.
    case display(index: Int, app: String?)
    /// Display by ID (the capture after an action); the main display if it is gone.
    case displayID(CGDirectDisplayID)
    case window(CGWindowID)
}

/// One `SCShareableContent` snapshot, so it can be cached across calls.
///
/// `@unchecked Sendable` justification: `SCShareableContent` and the `SCDisplay`, `SCWindow`
/// and `SCRunningApplication` objects it holds are immutable snapshots (every property is
/// `readonly` and the framework never changes them after delivery). The snapshot is stored
/// once and only read afterwards. ScreenCaptureKit does not annotate them `Sendable`.
struct ContentSnapshot: @unchecked Sendable {
    let content: SCShareableContent
}

/// `SCShareableContent` kept between captures (a fetch costs tens of ms). The display filter
/// excludes whole apps, so new windows of known apps need no refetch. The cache is dropped
/// when an app launches or quits (`SystemBackend` observes NSWorkspace), and refetched once
/// when a window, app or display is missing or an unknown app shows a window.
final class ContentCache: Sendable {
    private let cached = Mutex<ContentSnapshot?>(nil)

    func invalidate() {
        cached.withLock { $0 = nil }
    }

    func get(refresh: Bool = false) async throws -> ContentSnapshot {
        if !refresh, let snapshot = cached.withLock({ $0 }) { return snapshot }
        let snapshot = try await ScreenCapture.fetchContent()
        cached.withLock { $0 = snapshot }
        return snapshot
    }
}

/// ScreenCaptureKit captures. A display capture goes through
/// `SCContentFilter(display:excludingApplications:exceptingWindows:)` with
/// `displayExclusions`: the never captured apps and the helper itself (its banner window).
/// The image is made at the requested width (1280 by default, never above the source's
/// pixel width), encoded as JPEG quality 0.7, with a 320 px thumbnail.
enum ScreenCapture {
    static let defaultWidth: CGFloat = 1280
    static let thumbWidth: CGFloat = 320
    static let jpegQuality = 0.7
    static let widthRange: ClosedRange<CGFloat> = 16...8192

    /// Display IDs in tool order: the main display first, then the others by ID.
    static func orderedDisplays(_ ids: [CGDirectDisplayID], main: CGDirectDisplayID)
        -> [CGDirectDisplayID]
    {
        let rest = ids.filter { $0 != main }.sorted()
        return ids.contains(main) ? [main] + rest : rest
    }

    /// The helper's own windows and the never captured apps are left out of every display
    /// capture.
    static func isExcluded(bundleId: String?, pid: pid_t, neverCapture: [String], ownPid: pid_t)
        -> Bool
    {
        if pid == ownPid { return true }
        guard let bundleId, !bundleId.isEmpty else { return false }
        return NeverCapture.contains(bundleId, in: neverCapture)
    }

    /// The one exclusion list of display captures, used by `capture` and by the gated test.
    static func displayExclusions(
        _ content: SCShareableContent, neverCapture: [String], ownPid: pid_t
    ) -> [SCRunningApplication] {
        content.applications.filter {
            isExcluded(
                bundleId: $0.bundleIdentifier, pid: $0.processID, neverCapture: neverCapture,
                ownPid: ownPid)
        }
    }

    static func jpeg(_ image: CGImage, quality: Double = jpegQuality) -> Data? {
        let data = NSMutableData()
        guard
            let dest = CGImageDestinationCreateWithData(
                data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(dest, image, options)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func thumbnail(_ image: CGImage, width: CGFloat = thumbWidth) -> CGImage? {
        let size = scaledSize(CGSize(width: image.width, height: image.height), toWidth: width)
        guard size.width >= 1, size.height >= 1 else { return nil }
        guard
            let ctx = CGContext(
                data: nil, width: Int(size.width), height: Int(size.height),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(origin: .zero, size: size))
        return ctx.makeImage()
    }

    /// All apps and windows, off-screen ones included: an app whose first window appears
    /// after the fetch is then still known and excluded.
    static func fetchContent() async throws -> ContentSnapshot {
        do {
            return ContentSnapshot(
                content: try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: false))
        } catch {
            throw captureFailure()
        }
    }

    /// Captures `target` with the cached content. A window or a named app is checked with
    /// `context.ensureCapturable(bundleId:)` once resolved. A missing window, app or display
    /// refetches the content once. A filtered display capture is taken again once, with
    /// fresh content, when an app the content did not know shows a window (it could be a
    /// never captured app that just launched).
    static func capture(
        _ target: CaptureTarget, width: CGFloat, context: ToolContext, cache: ContentCache
    ) async throws -> Capture {
        var refreshed = false
        while true {
            let snapshot = try await cache.get(refresh: refreshed)
            do {
                let shot = try await capture(
                    target, width: width, context: context, content: snapshot.content)
                if !refreshed, shot.filtered, unknownAppsOnScreen(snapshot.content) {
                    refreshed = true
                    continue
                }
                return shot.capture
            } catch let failure as HelperFailure
                where failure.code == .notFound && failure != .neverCaptured && !refreshed
            {
                refreshed = true
            }
        }
    }

    /// True when a normal on-screen window belongs to a process the content does not list.
    private static func unknownAppsOnScreen(_ content: SCShareableContent) -> Bool {
        let known = Set(content.applications.map(\.processID))
        let own = getpid()
        return WindowList.windows().contains {
            $0.layer == 0 && $0.pid != own && !known.contains($0.pid)
        }
    }

    /// The filter of a display target, with its frame and display ID.
    private static func displayFilter(
        id: CGDirectDisplayID?, index: Int?, app: String?, context: ToolContext,
        content: SCShareableContent, info: inout [String: JSONValue]
    ) throws -> (filter: SCContentFilter, frame: CGRect, id: CGDirectDisplayID, filtered: Bool) {
        let own = getpid()
        let ids = orderedDisplays(content.displays.map(\.displayID), main: CGMainDisplayID())
        var wanted: CGDirectDisplayID?
        if let id, ids.contains(id) {
            wanted = id
        } else if let index {
            if index >= 0, index < ids.count { wanted = ids[index] }
        } else {
            wanted = ids.first
        }
        guard let wanted, let display = content.displays.first(where: { $0.displayID == wanted })
        else { throw HelperFailure(.notFound, "display not found") }
        if let position = ids.firstIndex(of: wanted) { info["display"] = .int(Int64(position)) }
        let frame = CGDisplayBounds(wanted)
        guard let app else {
            let excluded = displayExclusions(
                content, neverCapture: context.neverCapture, ownPid: own)
            let filter = SCContentFilter(
                display: display, excludingApplications: excluded, exceptingWindows: [])
            return (filter, frame, wanted, true)
        }
        try context.ensureCapturable(bundleId: app)
        let apps = content.applications.filter {
            $0.processID != own && $0.bundleIdentifier.caseInsensitiveCompare(app) == .orderedSame
        }
        guard let first = apps.first else { throw HelperFailure(.notFound, "app not found") }
        try context.ensureCapturable(bundleId: first.bundleIdentifier)
        let filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        return (filter, frame, wanted, false)
    }

    private static func capture(
        _ target: CaptureTarget, width: CGFloat, context: ToolContext,
        content: SCShareableContent
    ) async throws -> (capture: Capture, filtered: Bool) {
        let own = getpid()
        var info: [String: JSONValue] = [:]
        let filter: SCContentFilter
        let frame: CGRect
        let displayID: CGDirectDisplayID?
        var filtered = false
        var isWindow = false
        switch target {
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }),
                let owner = window.owningApplication, !owner.bundleIdentifier.isEmpty,
                owner.processID != own
            else { throw HelperFailure(.notFound, "window not found") }
            try context.ensureCapturable(bundleId: owner.bundleIdentifier)
            filter = SCContentFilter(desktopIndependentWindow: window)
            // `kCGWindowBounds` is documented in global top-left points; `SCWindow.frame`
            // is only the fallback.
            frame = WindowList.window(id: id)?.frame ?? window.frame
            displayID = displayContaining(CGPoint(x: frame.midX, y: frame.midY))
            info["windowId"] = .int(Int64(id))
            isWindow = true
        case .display(let index, let app):
            let d = try displayFilter(
                id: nil, index: index, app: app, context: context, content: content, info: &info)
            (filter, frame, displayID, filtered) = (d.filter, d.frame, d.id, d.filtered)
        case .displayID(let id):
            let d = try displayFilter(
                id: id, index: nil, app: nil, context: context, content: content, info: &info)
            (filter, frame, displayID, filtered) = (d.filter, d.frame, d.id, d.filtered)
        }

        let scale = max(1, CGFloat(filter.pointPixelScale))
        let size = scaledSize(frame.size, toWidth: min(width, frame.width * scale))
        guard size.width >= 1, size.height >= 1 else {
            throw HelperFailure(.notFound, "nothing to capture")
        }
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.showsCursor = true
        config.scalesToFit = true
        if isWindow { config.ignoreShadowsSingleWindow = true }

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: config)
        } catch {
            throw captureFailure()
        }
        guard let jpeg = jpeg(image), let small = thumbnail(image), let thumb = self.jpeg(small)
        else { throw HelperFailure(.helperUnavailable, "capture could not be encoded") }
        let imageSize = CGSize(width: image.width, height: image.height)
        info["width"] = .int(Int64(image.width))
        info["height"] = .int(Int64(image.height))
        let capture = Capture(
            jpeg: jpeg, thumb: thumb,
            geometry: CaptureGeometry(frame: frame, imageSize: imageSize),
            displayID: displayID, info: info)
        return (capture, filtered)
    }

    /// The display holding `point` (global points), if any.
    static func displayContaining(_ point: CGPoint) -> CGDirectDisplayID? {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &id, &count) == .success, count > 0 else {
            return nil
        }
        return id
    }

    private static func captureFailure() -> HelperFailure {
        Permissions.screenRecording
            ? HelperFailure(.helperUnavailable, "screen capture failed")
            : Permissions.failure(.screenRecording)
    }
}
