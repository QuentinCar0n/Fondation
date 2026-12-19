import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Synchronization
import os

// Adapted from Jumpspace Host ScreenCapture.swift.
/// Live `SCStream` of one display for the remote desktop (spec 2026-12-16 section 7): cursor
/// drawn into the video, NV12 (`420v`), queue depth 3, minimum frame interval from `fps`, the
/// size given by the caller (the scale is applied there). Only complete frames are delivered;
/// the last one is kept so a keyframe can be encoded again on a still screen.
///
/// `@unchecked Sendable` justification: the stream, handlers and held buffer are only touched
/// under `lock`; ScreenCaptureKit calls the output on `queue`.
final class DesktopCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias FrameHandler = @Sendable (CVPixelBuffer, UInt64) -> Void
    typealias StopHandler = @Sendable (any Error) -> Void

    enum Failure: Error { case noDisplay }

    /// The captured display.
    struct Target: Sendable, Equatable {
        var id: CGDirectDisplayID
        /// Global points (`CGDisplayBounds`), where injected events go.
        var bounds: CGRect
        /// Pixels per point of the display's current mode.
        var pixelScale: Double
    }

    let queue = DispatchQueue(label: "fondation.desktop.capture", qos: .userInteractive)
    private let lock = NSLock()
    private var stream: SCStream?
    private var config: SCStreamConfiguration?
    private var onFrame: FrameHandler?
    private var onStopped: StopHandler?
    private var lastBuffer: CVPixelBuffer?
    private let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "desktop")

    /// A frame at most every 10/(11 fps) s: ScreenCaptureKit drops frames that come a hair
    /// early otherwise (Jumpspace measurement on 120 Hz displays).
    static func minimumFrameInterval(fps: Int) -> CMTime {
        CMTime(value: 10, timescale: CMTimeScale(max(fps, 1) * 11))
    }

    /// The display `id` (the main display when `id` is `nil`) with its bounds and pixel scale;
    /// `nil` when that display is not active. No Screen Recording needed.
    static func target(display id: CGDirectDisplayID?) -> Target? {
        let wanted = id ?? CGMainDisplayID()
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success,
            ids.prefix(Int(count)).contains(wanted)
        else { return nil }
        let bounds = CGDisplayBounds(wanted)
        var scale = 1.0
        if let mode = CGDisplayCopyDisplayMode(wanted), mode.width > 0 {
            scale = Double(mode.pixelWidth) / Double(mode.width)
        }
        return Target(id: wanted, bounds: bounds, pixelScale: scale)
    }

    /// Starts capturing `target` at `width` x `height` pixels. Replaces a running stream.
    func start(
        target: Target, width: Int, height: Int, fps: Int, onFrame: @escaping FrameHandler,
        onStopped: @escaping StopHandler
    ) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == target.id }) else {
            throw Failure.noDisplay
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.scalesToFit = true
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 3
        config.minimumFrameInterval = Self.minimumFrameInterval(fps: fps)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        lock.withLock {
            self.stream = stream
            self.config = config
            self.onFrame = onFrame
            self.onStopped = onStopped
            self.lastBuffer = nil
        }
        do {
            try await stream.startCapture()
        } catch {
            lock.withLock {
                if self.stream === stream {
                    self.stream = nil
                    self.onFrame = nil
                    self.onStopped = nil
                }
            }
            throw error
        }
        log.info(
            "desktop_capture_started width=\(width, privacy: .public) height=\(height, privacy: .public) fps=\(fps, privacy: .public)"
        )
    }

    /// New frame rate on the running stream, no restart.
    func setFrameRate(_ fps: Int) async {
        let pair: (SCStream, SCStreamConfiguration)? = lock.withLock {
            guard let stream, let config else { return nil }
            config.minimumFrameInterval = Self.minimumFrameInterval(fps: fps)
            return (stream, config)
        }
        guard let (stream, config) = pair else { return }
        do {
            try await stream.updateConfiguration(config)
        } catch {
            log.info("desktop_capture_rate_update_failed")
        }
    }

    func stop() async {
        let stream: SCStream? = lock.withLock {
            let s = self.stream
            self.stream = nil
            self.config = nil
            self.onFrame = nil
            self.onStopped = nil
            self.lastBuffer = nil
            return s
        }
        guard let stream else { return }
        try? await stream.stopCapture()
        log.info("desktop_capture_stopped")
    }

    /// Hands the last complete frame to `onFrame` again (on the capture queue), with the
    /// current time: a keyframe asked for on a still screen.
    func repeatLastFrame() {
        queue.async { [self] in
            let (buffer, handler) = lock.withLock { (lastBuffer, onFrame) }
            guard let buffer, let handler else { return }
            handler(buffer, Self.nowUs())
        }
    }

    /// Host uptime in microseconds (`CLOCK_UPTIME_RAW`), the clock of capture times, as in
    /// `simstream.swift`.
    static func nowUs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, let buffer = sample.imageBuffer else { return }
        // Only complete frames carry new pixels; idle ones repeat the last frame.
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]])?.first
        if let raw = info?[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
        // The PTS is on the host time clock (mach absolute time), the same as CLOCK_UPTIME_RAW.
        let pts = sample.presentationTimeStamp
        let captureUs = pts.isValid && pts.seconds > 0 ? UInt64(pts.seconds * 1_000_000) : Self.nowUs()
        let handler: FrameHandler? = lock.withLock {
            guard self.stream === stream else { return nil }
            lastBuffer = buffer
            return onFrame
        }
        handler?(buffer, captureUs)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let handler: StopHandler? = lock.withLock {
            guard self.stream === stream else { return nil }
            let h = onStopped
            self.stream = nil
            self.config = nil
            self.onFrame = nil
            self.onStopped = nil
            self.lastBuffer = nil
            return h
        }
        log.error("desktop_capture_stopped_with_error")
        handler?(error)
    }
}
