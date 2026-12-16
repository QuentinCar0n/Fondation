import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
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

    /// Screen point of the image pixel `(x, y)`. Points outside the image are refused.
    func screenPoint(x: Double, y: Double) throws -> CGPoint {
        guard x.isFinite, y.isFinite, imageSize.width > 0, imageSize.height > 0,
            x >= 0, y >= 0, x <= imageSize.width, y <= imageSize.height
        else { throw HelperFailure(.invalidArgs, "point outside the last capture") }
        return CGPoint(
            x: frame.minX + x * frame.width / imageSize.width,
            y: frame.minY + y * frame.height / imageSize.height)
    }
}

/// A running app as seen by ScreenCaptureKit.
struct CaptureApp: Sendable, Equatable {
    var bundleId: String?
    var pid: pid_t
}

/// One capture, encoded.
struct Capture: Sendable {
    var jpeg: Data
    var thumb: Data
    var geometry: CaptureGeometry
    /// What was captured, for the tool result (`display` or `windowId`, `width`, `height`).
    var info: [String: JSONValue]
}

/// What `screenshot` captures.
enum CaptureTarget: Sendable, Equatable {
    /// Display by index (0 is the main display), optionally only one app's windows.
    case display(index: Int, app: String?)
    case window(CGWindowID)
}

/// ScreenCaptureKit captures. A display capture goes through
/// `SCContentFilter(display:excludingApplications:exceptingWindows:)`, which leaves out the
/// never captured apps and the helper itself (its banner window). The image is made at the
/// requested width (1280 by default, never above the source's pixel width), encoded as JPEG
/// quality 0.7, with a 320 px thumbnail.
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

    /// Apps a display capture leaves out right now.
    static func excludedApps(neverCapture: [String]) async throws -> [CaptureApp] {
        let content = try await shareableContent()
        let own = getpid()
        return content.applications
            .filter {
                isExcluded(
                    bundleId: $0.bundleIdentifier, pid: $0.processID, neverCapture: neverCapture,
                    ownPid: own)
            }
            .map { CaptureApp(bundleId: $0.bundleIdentifier.isEmpty ? nil : $0.bundleIdentifier, pid: $0.processID) }
    }

    /// Captures `target`. A window or a named app is checked with
    /// `context.ensureCapturable(bundleId:)` once resolved.
    static func capture(_ target: CaptureTarget, width: CGFloat, context: ToolContext)
        async throws -> Capture
    {
        let content = try await shareableContent()
        let own = getpid()
        let filter: SCContentFilter
        let frame: CGRect
        var info: [String: JSONValue] = [:]
        var isWindow = false
        switch target {
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }),
                let owner = window.owningApplication, !owner.bundleIdentifier.isEmpty,
                owner.processID != own
            else { throw HelperFailure(.notFound, "window not found") }
            try context.ensureCapturable(bundleId: owner.bundleIdentifier)
            filter = SCContentFilter(desktopIndependentWindow: window)
            frame = window.frame
            info["windowId"] = .int(Int64(id))
            isWindow = true
        case .display(let index, let app):
            let ids = orderedDisplays(content.displays.map(\.displayID), main: CGMainDisplayID())
            guard index >= 0, index < ids.count,
                let display = content.displays.first(where: { $0.displayID == ids[index] })
            else { throw HelperFailure(.notFound, "display not found") }
            frame = CGDisplayBounds(display.displayID)
            info["display"] = .int(Int64(index))
            if let app {
                try context.ensureCapturable(bundleId: app)
                let apps = content.applications.filter {
                    $0.processID != own
                        && $0.bundleIdentifier.caseInsensitiveCompare(app) == .orderedSame
                }
                guard let first = apps.first else {
                    throw HelperFailure(.notFound, "app not found")
                }
                try context.ensureCapturable(bundleId: first.bundleIdentifier)
                filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
            } else {
                let excluded = content.applications.filter {
                    isExcluded(
                        bundleId: $0.bundleIdentifier, pid: $0.processID,
                        neverCapture: context.neverCapture, ownPid: own)
                }
                filter = SCContentFilter(
                    display: display, excludingApplications: excluded, exceptingWindows: [])
            }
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
        return Capture(
            jpeg: jpeg, thumb: thumb,
            geometry: CaptureGeometry(frame: frame, imageSize: imageSize), info: info)
    }

    private static func shareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true)
        } catch {
            throw captureFailure()
        }
    }

    private static func captureFailure() -> HelperFailure {
        Permissions.screenRecording
            ? HelperFailure(.helperUnavailable, "screen capture failed")
            : Permissions.failure(.screenRecording)
    }
}
