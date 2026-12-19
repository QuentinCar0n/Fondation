import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox
import os

// Adapted from Jumpspace Host HEVCEncoder.swift.
/// Low latency `VTCompressionSession` for the remote desktop (spec 2026-12-16 section 7):
/// HEVC when a session can be created, H.264 otherwise; real time, no frame reordering,
/// `AverageBitRate` plus a `DataRateLimits` cap, a keyframe at least every 10 s and on request.
///
/// Output: `onFormat` with a kind 1 payload on every keyframe whose parameter sets changed
/// (and on the first one), then `onFrame` with the keyframe flag, the capture time and the NAL
/// units, each with a 4 byte big endian length. Both run on VideoToolbox's callback thread, in
/// encode order.
///
/// `@unchecked Sendable` justification: the session is a VideoToolbox object whose encode,
/// property and invalidate calls are thread safe; the mutable state (forced keyframe, last
/// format, frame count) is behind `state`. `VTSessionSetProperty` is never called with `state`
/// held: it can wait for the output callback, which takes `state` (the deadlock Jumpspace hit).
final class DesktopEncoder: @unchecked Sendable {
    enum Failure: Error { case session(OSStatus) }

    let codec: DesktopCodec
    let width: Int
    let height: Int
    private let session: VTCompressionSession
    private let onFormat: @Sendable (Data) -> Void
    private let onFrame: @Sendable (_ keyframe: Bool, _ captureUs: UInt64, _ nals: Data) -> Void
    private let state = Mutex<State>(State())
    private let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "desktop")

    struct State {
        var forceKey = true
        var lastFormat: Data?
        var encodedFrames: UInt64 = 0
        var invalidated = false
    }

    /// Longest time between keyframes.
    static let maxKeyframeSeconds = 10

    /// Tries `preferred` first, then the other codec. Throws when neither can be created.
    init(
        preferred: DesktopCodec, width: Int, height: Int, fps: Int, bitrate: Int,
        onFormat: @escaping @Sendable (Data) -> Void,
        onFrame: @escaping @Sendable (Bool, UInt64, Data) -> Void
    ) throws {
        let order: [DesktopCodec] = preferred == .hevc ? [.hevc, .h264] : [.h264, .hevc]
        var created: (VTCompressionSession, DesktopCodec)?
        var lastStatus: OSStatus = noErr
        for codec in order {
            // H.264 hardware encoders stop at 4096: scale the size down for it.
            let size = Self.fit(width: width, height: height, codec: codec)
            do {
                created = (try Self.createSession(width: size.0, height: size.1, codec: codec), codec)
                break
            } catch Failure.session(let status) {
                lastStatus = status
            }
        }
        guard let (session, codec) = created else { throw Failure.session(lastStatus) }
        let size = Self.fit(width: width, height: height, codec: codec)
        self.session = session
        self.codec = codec
        self.width = size.0
        self.height = size.1
        self.onFormat = onFormat
        self.onFrame = onFrame
        configure(fps: fps, bitrate: bitrate)
    }

    deinit {
        invalidate()
    }

    private static func fit(width: Int, height: Int, codec: DesktopCodec) -> (Int, Int) {
        let limit = DesktopGeometry.maxDimension(for: codec)
        guard max(width, height) > limit else { return (width, height) }
        let size = DesktopGeometry.captureSize(
            points: CGSize(width: width, height: height), pixelScale: 1, scale: 1,
            maxDimension: limit)
        return (size.width, size.height)
    }

    /// Low latency rate control on the hardware encoder; without the hardware requirement
    /// when creation fails with it.
    private static func createSession(width: Int, height: Int, codec: DesktopCodec) throws
        -> VTCompressionSession
    {
        var status: OSStatus = noErr
        for requireHardware in [true, false] {
            var spec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
            ]
            if requireHardware {
                spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
            }
            var created: VTCompressionSession?
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                compressionSessionOut: &created)
            if status == noErr, let created { return created }
        }
        throw Failure.session(status)
    }

    /// Every property; a rejected one is logged and skipped (the low latency HEVC session
    /// refuses some, `PrioritizeEncodingSpeedOverQuality` among them on some Macs).
    private func configure(fps: Int, bitrate: Int) {
        let profile: CFString =
            codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        set(kVTCompressionPropertyKey_ProfileLevel, profile)
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, Self.maxKeyframeSeconds as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (max(fps, 1) * Self.maxKeyframeSeconds) as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        applyBitrate(bitrate)
        VTCompressionSessionPrepareToEncodeFrames(session)
        log.info(
            "desktop_encoder_configured codec=\(self.codec.name, privacy: .public) width=\(self.width, privacy: .public) height=\(self.height, privacy: .public) fps=\(fps, privacy: .public)"
        )
    }

    /// `[bytes, seconds]` of `DataRateLimits`: 1.5 times the average over one second.
    static func dataRateLimits(bitrate: Int) -> [Double] {
        [Double(bitrate) * 1.5 / 8, 1]
    }

    private func applyBitrate(_ bitrate: Int) {
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        set(kVTCompressionPropertyKey_DataRateLimits, Self.dataRateLimits(bitrate: bitrate) as CFArray)
    }

    /// Live rate change, no new session.
    func setRate(fps: Int, bitrate: Int) {
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (max(fps, 1) * Self.maxKeyframeSeconds) as CFNumber)
        applyBitrate(bitrate)
    }

    @discardableResult
    private func set(_ key: CFString, _ value: CFTypeRef) -> OSStatus {
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr {
            log.info(
                "desktop_encoder_property_rejected key=\(key as String, privacy: .public) status=\(status, privacy: .public)")
        }
        return status
    }

    /// The next encoded frame is a keyframe.
    func forceKeyframe() {
        state.withLock { $0.forceKey = true }
    }

    var encodedFrames: UInt64 { state.withLock { $0.encodedFrames } }

    /// Encodes one captured buffer. `captureUs` is the capture time (host uptime clock,
    /// microseconds), carried to the frame packet.
    func encode(_ buffer: CVPixelBuffer, captureUs: UInt64) {
        let force = state.withLock { s -> Bool? in
            if s.invalidated { return nil }
            defer { s.forceKey = false }
            return s.forceKey
        }
        guard let force else { return }
        let options: CFDictionary? =
            force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let pts = CMTime(value: CMTimeValue(captureUs), timescale: 1_000_000)
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: options, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard let self else { return }
            guard status == noErr, let sample else {
                // A lost frame: the decoder needs a keyframe to resume.
                self.forceKeyframe()
                return
            }
            self.output(sample, captureUs: captureUs)
        }
        if status != noErr {
            forceKeyframe()
            log.error("desktop_encode_failed status=\(status, privacy: .public)")
        }
    }

    private func output(_ sample: CMSampleBuffer, captureUs: UInt64) {
        guard let parts = Self.extract(sample, codec: codec) else {
            forceKeyframe()
            return
        }
        if parts.keyframe, let format = parts.format {
            let changed = state.withLock { s -> Bool in
                defer { s.lastFormat = format }
                return s.lastFormat != format
            }
            if changed { onFormat(format) }
        }
        state.withLock { $0.encodedFrames &+= 1 }
        onFrame(parts.keyframe, captureUs, parts.nals)
    }

    /// Stops the session; later encodes do nothing.
    func invalidate() {
        let first = state.withLock { s -> Bool in
            defer { s.invalidated = true }
            return !s.invalidated
        }
        guard first else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    /// Keyframe flag, the 4 byte length prefixed NAL units and, on keyframes, the kind 1 format
    /// payload built from the format description (VPS, SPS, PPS for HEVC; SPS, PPS for H.264).
    static func extract(_ sample: CMSampleBuffer, codec: DesktopCodec)
        -> (keyframe: Bool, nals: Data, format: Data?)?
    {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var keyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first
        {
            keyframe = !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        }
        let length = CMBlockBufferGetDataLength(block)
        var raw = Data(count: length)
        let copied = raw.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == noErr else { return nil }

        var headerLength: Int32 = 4
        var sets: [Data] = []
        var dims = CMVideoDimensions(width: 0, height: 0)
        if let description = CMSampleBufferGetFormatDescription(sample) {
            dims = CMVideoFormatDescriptionGetDimensions(description)
            var count = 0
            let status = parameterSet(
                description, codec: codec, index: 0, pointer: nil, size: nil, count: &count,
                headerLength: &headerLength)
            if status == noErr, keyframe {
                for index in 0..<count {
                    var pointer: UnsafePointer<UInt8>?
                    var size = 0
                    if parameterSet(
                        description, codec: codec, index: index, pointer: &pointer, size: &size,
                        count: nil, headerLength: nil) == noErr, let pointer
                    {
                        sets.append(Data(bytes: pointer, count: size))
                    }
                }
            }
        }
        guard let nals = DesktopPackets.fourByteLengthPrefixed(raw, headerLength: Int(headerLength))
        else { return nil }
        var format: Data?
        if keyframe, !sets.isEmpty {
            format = DesktopPackets.formatPayload(
                codec: codec, width: Int(dims.width), height: Int(dims.height), parameterSets: sets)
        }
        return (keyframe, nals, format)
    }

    private static func parameterSet(
        _ description: CMFormatDescription, codec: DesktopCodec, index: Int,
        pointer: UnsafeMutablePointer<UnsafePointer<UInt8>?>?, size: UnsafeMutablePointer<Int>?,
        count: UnsafeMutablePointer<Int>?, headerLength: UnsafeMutablePointer<Int32>?
    ) -> OSStatus {
        switch codec {
        case .hevc:
            return CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                description, parameterSetIndex: index, parameterSetPointerOut: pointer,
                parameterSetSizeOut: size, parameterSetCountOut: count,
                nalUnitHeaderLengthOut: headerLength)
        case .h264:
            return CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                description, parameterSetIndex: index, parameterSetPointerOut: pointer,
                parameterSetSizeOut: size, parameterSetCountOut: count,
                nalUnitHeaderLengthOut: headerLength)
        }
    }
}
