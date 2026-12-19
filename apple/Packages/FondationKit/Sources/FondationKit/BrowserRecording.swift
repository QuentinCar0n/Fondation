import Foundation
import AVFoundation
import CoreVideo
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Recording of the local preview browser (T3 PreviewPanel "Start recording" / "Stop recording",
/// toast "Recording saved"). Frames come from `WKWebView.takeSnapshot` at a steady rate and go to an
/// H.264 `.mov` through `AVAssetWriter`, so it needs no screen-recording permission and works the
/// same on Mac and iPhone.
@MainActor
public final class BrowserRecorder {
    public enum Failure: Error { case noPage, writer(String) }

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var timer: Timer?
    private var started: Date?
    private var size: CGSize = .zero
    private weak var webView: WKWebView?
    private var busy = false
    public private(set) var output: URL?
    public var isRecording: Bool { writer != nil }

    public init() {}

    /// Starts writing to `url`. Throws when there is no page or the writer cannot start.
    public func start(webView: WKWebView?, to url: URL, fps: Double = 8) throws {
        guard let webView, webView.bounds.width > 1, webView.bounds.height > 1 else { throw Failure.noPage }
        // Even pixel sizes: H.264 refuses odd dimensions.
        let w = (Int(webView.bounds.width) / 2) * 2
        let h = (Int(webView.bounds.height) / 2) * 2
        try? FileManager.default.removeItem(at: url)
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mov) } catch { throw Failure.writer(error.localizedDescription) }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
        ])
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        guard writer.canAdd(input) else { throw Failure.writer("cannot add video input") }
        writer.add(input)
        guard writer.startWriting() else { throw Failure.writer(writer.error?.localizedDescription ?? "cannot start") }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.webView = webView
        self.size = CGSize(width: w, height: h)
        self.output = url
        self.started = Date()
        let t = Timer(timeInterval: 1 / fps, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.captureFrame() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        Task { await captureFrame() }
    }

    /// Stops and returns the finished file, or nil when nothing was written.
    public func stop() async -> URL? {
        timer?.invalidate()
        timer = nil
        guard let writer, let input else { return nil }
        input.markAsFinished()
        await writer.finishWriting()
        let ok = writer.status == .completed
        let url = output
        self.writer = nil
        self.input = nil
        self.adaptor = nil
        return ok ? url : nil
    }

    private func captureFrame() async {
        guard !busy, let webView, let adaptor, let input, let started, input.isReadyForMoreMediaData else { return }
        busy = true
        defer { busy = false }
        guard let shot = try? await webView.takeSnapshot(configuration: nil), let cg = Self.cgImage(shot) else { return }
        guard let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height),
                               bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) {
            ctx.draw(cg, in: CGRect(origin: .zero, size: size))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let t = CMTime(seconds: Date().timeIntervalSince(started), preferredTimescale: 600)
        adaptor.append(buffer, withPresentationTime: t)
    }

    #if os(macOS)
    private static func cgImage(_ i: NSImage) -> CGImage? { i.cgImage(forProposedRect: nil, context: nil, hints: nil) }
    #else
    private static func cgImage(_ i: UIImage) -> CGImage? { i.cgImage }
    #endif

    /// File name like the screenshot one: "Fondation Recording 2026-12-14 at 10.02.11.mov".
    public static func filename(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "Fondation Recording \(f.string(from: date)).mov"
    }
}

/// Copies a path and reads it back, so a failed copy can be reported
/// ("Unable to copy screenshot path", "Unable to copy recording path").
@MainActor
public func fondationCopyPathChecked(_ path: String) -> Bool {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    guard NSPasteboard.general.setString(path, forType: .string) else { return false }
    return NSPasteboard.general.string(forType: .string) == path
    #else
    UIPasteboard.general.string = path
    return UIPasteboard.general.string == path
    #endif
}
