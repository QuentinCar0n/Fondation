// fondation-simstream: live H.264 stream and direct touch input for one iOS Simulator.
//
// The daemon compiles this file with `xcrun swiftc` on first use (Xcode is already required to
// run simulators) and runs one process per watched device: `fondation-simstream <udid>`.
//
// Video: the simulator's framebuffer IOSurface (CoreSimulator, private, no Screen Recording
// permission). The screen's frame callback says when the simulator drew a new frame; that frame is
// encoded at once (at most at the target rate, the last one of a burst always sent) with a
// hardware VTCompressionSession in low-latency real-time mode (no B-frames, keyframes on demand).
// The callback blocks must match CoreSimulator's signatures exactly: ROCKit marshals their
// arguments from the block's own type, and a block taking an argument the server does not pass
// crashes SimRenderServer (and with it the simulator's display) on every frame.
// Input: touches go straight to the simulator's HID port (SimulatorKit's legacy HID client), the
// path Simulator.app uses, so a tap lands in a few milliseconds and needs no XCTest runner.
//
// stdout, one message per packet: [u8 kind][u32 big-endian length][payload]
//   kind 1 format: u16 width, u16 height, u8 count, then count x (u16 length, parameter set)
//   kind 2 frame:  u8 flags (1 = keyframe), u64 capture time (microseconds, host uptime), AVCC NALs
//   kind 3 log:    UTF-8 text (status, errors)
// stdin, one command per line:
//   key                       next frame is a keyframe
//   rate <fps> <bitrate>      target frame rate and average bitrate (bits per second)
//   scale <0.25..1>           encoded size relative to the framebuffer
//   down|move|up <x> <y>      touch phase, x and y as fractions of the screen
//   tap <x> <y> <holdMs>      down, hold, up
//   swipe <x1> <y1> <x2> <y2> <ms>
//   button home|lock|siri|side
//   quit

import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import IOSurface
import ObjectiveC
import VideoToolbox

// MARK: - Output

let outQueue = DispatchQueue(label: "out")

func emit(_ kind: UInt8, _ payload: Data) {
    var head = Data([kind])
    var len = UInt32(payload.count).bigEndian
    head.append(Data(bytes: &len, count: 4))
    outQueue.async {
        FileHandle.standardOutput.write(head + payload)
    }
}

func log(_ s: String) { emit(3, Data(s.utf8)) }

func fail(_ s: String) -> Never {
    log(s)
    outQueue.sync {}
    exit(2)
}

func be16(_ v: Int) -> Data { Data([UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]) }

func be64(_ v: UInt64) -> Data {
    var b = v.bigEndian
    return Data(bytes: &b, count: 8)
}

// MARK: - CoreSimulator

guard CommandLine.arguments.count >= 2, let udid = NSUUID(uuidString: CommandLine.arguments[1]) else {
    fail("usage: fondation-simstream <udid>")
}

func developerDir() -> String {
    if let d = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !d.isEmpty { return d }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    p.arguments = ["-p"]
    let pipe = Pipe()
    p.standardOutput = pipe
    try? p.run()
    p.waitUntilExit()
    let s = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return s.isEmpty ? "/Applications/Xcode.app/Contents/Developer" : s
}

let devDir = developerDir()
guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil else {
    fail("CoreSimulator is unavailable")
}
let simKitPath = URL(fileURLWithPath: devDir).deletingLastPathComponent()
    .appendingPathComponent("SharedFrameworks/SimulatorKit.framework/SimulatorKit").path
let simKit = dlopen(simKitPath, RTLD_NOW)

func sel(_ s: String) -> Selector { NSSelectorFromString(s) }

func call(_ o: NSObject, _ s: String) -> NSObject? {
    guard o.responds(to: sel(s)) else { return nil }
    return o.perform(sel(s))?.takeUnretainedValue() as? NSObject
}

func findDevice() -> NSObject {
    typealias CtxFn = @convention(c) (AnyClass, Selector, NSString, UnsafeMutablePointer<NSError?>?) -> AnyObject?
    typealias SetFn = @convention(c) (NSObject, Selector, UnsafeMutablePointer<NSError?>?) -> AnyObject?
    guard let ctxCls: AnyClass = NSClassFromString("SimServiceContext"),
          let m = class_getClassMethod(ctxCls, sel("sharedServiceContextForDeveloperDir:error:")) else {
        fail("SimServiceContext is unavailable")
    }
    let ctxFn = unsafeBitCast(method_getImplementation(m), to: CtxFn.self)
    guard let ctx = ctxFn(ctxCls, sel("sharedServiceContextForDeveloperDir:error:"), devDir as NSString, nil) as? NSObject else {
        fail("No CoreSimulator service context")
    }
    let s = sel("defaultDeviceSetWithError:")
    let setFn = unsafeBitCast(ctx.method(for: s), to: SetFn.self)
    guard let set = setFn(ctx, s, nil) as? NSObject,
          let byUDID = set.value(forKey: "devicesByUDID") as? NSDictionary,
          let dev = byUDID[udid] as? NSObject else {
        fail("Simulator not found")
    }
    return dev
}

let device = findDevice()

/// Screens come from the screen adapter port (Xcode 26+): each one serves its framebuffer
/// IOSurface once a client registered for its callbacks. A foldable has several screens; the one
/// whose surface changed last is streamed.
final class Screen {
    let proxy: NSObject
    let uuid = NSUUID()
    /// Unregister selector matching the registration made (sent on quit).
    var unregister: String?
    var surface: IOSurfaceRef?
    var seed: UInt32 = 0
    var changedUs: UInt64 = 0
    init(_ proxy: NSObject) { self.proxy = proxy }
}

let surfaceLock = NSLock()
var screens: [Screen] = []
/// The simulator reports its frames (Xcode 26+ screens): no seed polling needed.
var frameEvents = false
let callbackQueue = DispatchQueue(label: "screen", qos: .userInteractive)

func surfaceOf(_ o: AnyObject?) -> IOSurfaceRef? {
    guard let o else { return nil }
    return unsafeBitCast(o, to: IOSurfaceRef.self)
}

func register(_ proxy: NSObject) {
    let screen = Screen(proxy)
    let s = sel("registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:")
    // Signatures from the protocol's extended type encoding: frame `v@?` (no argument),
    // surfaces `v@?@"IOSurface"@"IOSurface"`, properties `v@?@"<SimScreenProperties>"`.
    let frame: @convention(block) () -> Void = {
        surfaceLock.lock(); screen.changedUs = nowUs(); surfaceLock.unlock()
        encodeQueue.async { frameArrived() }
    }
    let surfaces: @convention(block) (AnyObject?, AnyObject?) -> Void = { a, _ in
        surfaceLock.lock(); if let v = surfaceOf(a) { screen.surface = v; screen.changedUs = nowUs() }; surfaceLock.unlock()
        encodeQueue.async { frameArrived() }
    }
    let props: @convention(block) (AnyObject?) -> Void = { _ in }
    if proxy.responds(to: s) {
        typealias RegFn = @convention(c) (NSObject, Selector, NSUUID, DispatchQueue, AnyObject, AnyObject, AnyObject) -> Void
        unsafeBitCast(proxy.method(for: s), to: RegFn.self)(proxy, s, screen.uuid, callbackQueue,
                                                            frame as AnyObject, surfaces as AnyObject, props as AnyObject)
        screen.unregister = "unregisterScreenCallbacksWithUUID:"
        frameEvents = true
    } else {
        let s1 = sel("registerCallbackWithUUID:ioSurfacesChangeCallback:")
        typealias Reg2 = @convention(c) (NSObject, Selector, NSUUID, AnyObject) -> Void
        if proxy.responds(to: s1) {
            unsafeBitCast(proxy.method(for: s1), to: Reg2.self)(proxy, s1, screen.uuid, surfaces as AnyObject)
            screen.unregister = "unregisterIOSurfacesChangeCallbackWithUUID:"
        }
    }
    let first = surfaceOf(proxy.perform(sel("framebufferSurface"))?.takeUnretainedValue())
    surfaceLock.lock()
    if screen.surface == nil { screen.surface = first }
    screens.append(screen)
    surfaceLock.unlock()
}

/// Callbacks dropped before exit, so the simulator never calls into a dead process.
func unregisterScreens() {
    surfaceLock.lock()
    let all = screens
    surfaceLock.unlock()
    for sc in all {
        guard let u = sc.unregister, sc.proxy.responds(to: sel(u)) else { continue }
        _ = sc.proxy.perform(sel(u), with: sc.uuid)
    }
}

/// A screen without a surface yet (still booting) asks again.
func refreshMissingSurfaces() {
    surfaceLock.lock()
    let missing = screens.filter { $0.surface == nil }
    surfaceLock.unlock()
    for sc in missing {
        guard let v = surfaceOf(sc.proxy.perform(sel("framebufferSurface"))?.takeUnretainedValue()) else { continue }
        surfaceLock.lock(); if sc.surface == nil { sc.surface = v; sc.changedUs = nowUs() }; surfaceLock.unlock()
    }
}

func connectScreens() {
    guard let io = call(device, "io"), let ports = call(io, "ioPorts") as? [NSObject] else { return }
    let e = sel("enumerateScreensWithCompletionQueue:completionHandler:")
    for p in ports {
        guard let d = call(p, "descriptor") else { continue }
        if d.responds(to: e) {
            typealias EnumFn = @convention(c) (NSObject, Selector, DispatchQueue, AnyObject) -> Void
            let done: @convention(block) (AnyObject?, AnyObject?) -> Void = { list, _ in
                for s in (list as? [NSObject]) ?? [] { register(s) }
            }
            unsafeBitCast(d.method(for: e), to: EnumFn.self)(d, e, DispatchQueue(label: "enum"), done as AnyObject)
            return
        }
    }
    // Older Xcode: the display ports carry the framebuffer directly.
    for p in ports {
        if let d = call(p, "descriptor"), d.responds(to: sel("framebufferSurface")) { register(d); return }
    }
}

/// The screen to stream: the one that changed last, else the largest.
func activeSurface(now: UInt64) -> IOSurfaceRef? {
    surfaceLock.lock()
    defer { surfaceLock.unlock() }
    for sc in screens where !frameEvents {
        guard let s = sc.surface else { continue }
        let seed = IOSurfaceGetSeed(s)
        if seed != sc.seed { sc.seed = seed; sc.changedUs = now }
    }
    let live = screens.filter { $0.surface != nil }
    let best = live.max { a, b in
        if a.changedUs != b.changedUs { return a.changedUs < b.changedUs }
        return IOSurfaceGetWidth(a.surface!) * IOSurfaceGetHeight(a.surface!) < IOSurfaceGetWidth(b.surface!) * IOSurfaceGetHeight(b.surface!)
    }
    return best?.surface
}

// MARK: - Encoder

final class Encoder {
    var session: VTCompressionSession?
    var size: (Int, Int) = (0, 0)
    var fps = 60
    var bitrate = 6_000_000
    var scale = 1.0
    var forceKey = true
    var lastFormat: Data?
    /// Pixel buffer wrapping the framebuffer surface, made once per surface.
    var cached: (id: IOSurfaceID, buffer: CVPixelBuffer)?

    func configure(width: Int, height: Int) {
        if let s = session { VTCompressionSessionInvalidate(s) }
        session = nil
        // Even dimensions: H.264 chroma subsampling.
        let w = max(2, Int(Double(width) * scale) & ~1)
        let h = max(2, Int(Double(height) * scale) & ~1)
        // Low-latency rate control (the video-call mode): one frame in, one frame out, no lookahead.
        // Older encoders refuse it: plain hardware real-time mode then.
        let lowLatency: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]
        let plain: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
        var s: VTCompressionSession?
        var st: OSStatus = -1
        var low = false
        for spec in [lowLatency, plain] {
            st = VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h),
                                            codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
                                            imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            if st == noErr, s != nil { low = spec.count == 2; break }
        }
        guard st == noErr, let s else { log("encoder create failed \(st)"); return }
        log("encoder \(w)x\(h) lowLatency=\(low)")
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: low ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 600,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 20,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
        ]
        for (k, v) in props { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
        size = (width, height)
        forceKey = true
    }

    func setRate(fps: Int, bitrate: Int) {
        self.fps = min(max(fps, 1), 60)
        self.bitrate = min(max(bitrate, 200_000), 40_000_000)
        guard let s = session else { return }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: self.bitrate as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: self.fps as CFNumber)
    }

    func encode(_ surface: IOSurfaceRef, at us: UInt64) {
        let w = IOSurfaceGetWidth(surface), h = IOSurfaceGetHeight(surface)
        if session == nil || size != (w, h) { configure(width: w, height: h) }
        guard let s = session else { return }
        let sid = IOSurfaceGetID(surface)
        let buffer: CVPixelBuffer
        if let c = cached, c.id == sid {
            buffer = c.buffer
        } else {
            var pb: Unmanaged<CVPixelBuffer>?
            guard CVPixelBufferCreateWithIOSurface(nil, surface, nil, &pb) == kCVReturnSuccess,
                  let b = pb?.takeRetainedValue() else { return }
            cached = (sid, b)
            buffer = b
        }
        let key = forceKey
        forceKey = false
        let opts = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let pts = CMTime(value: CMTimeValue(us), timescale: 1_000_000)
        VTCompressionSessionEncodeFrame(s, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: opts, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.output(sample, us: us)
        }
    }

    private func output(_ sample: CMSampleBuffer, us: UInt64) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let key = !notSync
        if key, let fmt = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: nil)
            let dims = CMVideoFormatDescriptionGetDimensions(fmt)
            var payload = be16(Int(dims.width)) + be16(Int(dims.height)) + Data([UInt8(count)])
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var len = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                   parameterSetSizeOut: &len, parameterSetCountOut: nil,
                                                                   nalUnitHeaderLengthOut: nil)
                if let ptr { payload += be16(len) + Data(bytes: ptr, count: len) }
            }
            if payload != lastFormat {
                lastFormat = payload
            }
            emit(1, payload)
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let length = CMBlockBufferGetDataLength(block)
        var body = Data(count: length)
        body.withUnsafeMutableBytes { raw in
            _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        emit(2, Data([key ? 1 : 0]) + be64(us) + body)
    }
}

let encoder = Encoder()
let encodeQueue = DispatchQueue(label: "encode", qos: .userInteractive)

func nowUs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }

// MARK: - Capture loop

// Event driven: each simulator frame is encoded as soon as it lands, at most at the target rate;
// a frame that comes too soon after the previous one is sent when its slot opens (the last frame
// of an animation is never lost). A still screen sends nothing, except a frame every 2 s so a late
// viewer sees it. Without frame events (older Xcode), the surface seed is polled at the rate.

var lastSentUs: UInt64 = 0
var lastSeed: UInt32 = 0
var lastSurfaceId: IOSurfaceID = 0
var connected = false
var trailing = false

func encodeNow(_ now: UInt64) {
    guard let surface = activeSurface(now: now) else { return }
    lastSeed = IOSurfaceGetSeed(surface)
    lastSurfaceId = IOSurfaceGetID(surface)
    lastSentUs = now
    encoder.encode(surface, at: now)
}

/// A new frame: encode now, or once the rate allows it.
func frameArrived() {
    guard !trailing else { return }
    let now = nowUs()
    let gap = UInt64(1_000_000 / max(encoder.fps, 1))
    // 2 ms of slack: a 60 Hz simulator frame is never pushed to the next slot by jitter.
    if now + 2_000 >= lastSentUs + gap {
        encodeNow(now)
    } else {
        trailing = true
        encodeQueue.asyncAfter(deadline: .now() + .microseconds(Int(lastSentUs + gap - now))) {
            trailing = false
            encodeNow(nowUs())
        }
    }
}

func tick() {
    let now = nowUs()
    if !connected { connected = true; connectScreens() }
    if ticks % 30 == 0 { refreshMissingSurfaces() }
    ticks &+= 1
    if frameEvents {
        if encoder.forceKey || now - lastSentUs > 2_000_000 { encodeNow(now) }
        return
    }
    guard let surface = activeSurface(now: now) else { return }
    let dirty = IOSurfaceGetSeed(surface) != lastSeed || IOSurfaceGetID(surface) != lastSurfaceId
    guard dirty || encoder.forceKey || now - lastSentUs > 2_000_000 else { return }
    encodeNow(now)
}

var ticks = 0
var timer = DispatchSource.makeTimerSource(queue: encodeQueue)

func schedule() {
    timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / encoder.fps), leeway: .milliseconds(2))
}

timer.setEventHandler { tick() }
schedule()
timer.resume()

// MARK: - Touch input (SimulatorKit HID client)

typealias MouseMsgFn = @convention(c) (UnsafePointer<CGPoint>, UnsafePointer<CGPoint>?, UInt32, Int, CGSize, UInt32) -> UnsafeMutableRawPointer?
typealias ButtonMsgFn = @convention(c) (UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
typealias SendFn = @convention(c) (NSObject, Selector, UnsafeMutableRawPointer, Bool, DispatchQueue?, (@convention(block) (NSError?) -> Void)?) -> Void

let mouseMsg: MouseMsgFn? = simKit.flatMap { dlsym($0, "IndigoHIDMessageForMouseNSEvent") }.map { unsafeBitCast($0, to: MouseMsgFn.self) }
let buttonMsg: ButtonMsgFn? = simKit.flatMap { dlsym($0, "IndigoHIDMessageForButton") }.map { unsafeBitCast($0, to: ButtonMsgFn.self) }

let hid: NSObject? = {
    guard let cls = NSClassFromString("_TtC12SimulatorKit24SimDeviceLegacyHIDClient") as? NSObject.Type else { return nil }
    typealias InitFn = @convention(c) (AnyObject, Selector, NSObject, UnsafeMutablePointer<NSError?>?) -> NSObject?
    let s = sel("initWithDevice:error:")
    guard let m = class_getInstanceMethod(cls, s) else { return nil }
    let alloc = cls.perform(sel("alloc"))!.takeRetainedValue()
    return unsafeBitCast(method_getImplementation(m), to: InitFn.self)(alloc, s, device, nil)
}()

let hidQueue = DispatchQueue(label: "hid", qos: .userInteractive)

func send(_ msg: UnsafeMutableRawPointer?) {
    guard let msg, let hid else { return }
    let s = sel("sendWithMessage:freeWhenDone:completionQueue:completion:")
    let f = unsafeBitCast(hid.method(for: s), to: SendFn.self)
    f(hid, s, msg, true, nil, nil)
}

// NSEventType: left mouse down 1, up 2, dragged 6. Target 0x32: the touch screen.
func touch(_ type: Int, _ x: Double, _ y: Double) {
    guard let mouseMsg else { return }
    var p = CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    send(mouseMsg(&p, nil, 0x32, type, CGSize(width: 1, height: 1), 0))
}

func button(_ name: String) {
    guard let buttonMsg else { return }
    let source: UInt32
    switch name {
    case "home": source = 0x0
    case "lock": source = 0x1
    case "side": source = 0xBB8
    case "siri": source = 0x400002
    default: return
    }
    send(buttonMsg(source, 1, 0x33))
    usleep(60_000)
    send(buttonMsg(source, 2, 0x33))
}

func handle(_ line: String) {
    let a = line.split(separator: " ").map(String.init)
    guard let cmd = a.first else { return }
    let n = a.dropFirst().map { Double($0) ?? 0 }
    switch cmd {
    case "key": encodeQueue.async { encoder.forceKey = true; encodeNow(nowUs()) }
    case "rate" where n.count >= 2:
        encodeQueue.async {
            let before = encoder.fps
            encoder.setRate(fps: Int(n[0]), bitrate: Int(n[1]))
            if encoder.fps != before { schedule() }
        }
    case "scale" where n.count >= 1:
        encodeQueue.async {
            let v = min(max(n[0], 0.25), 1)
            if v != encoder.scale { encoder.scale = v; encoder.session = nil }
        }
    case "down" where n.count >= 2: hidQueue.async { touch(1, n[0], n[1]) }
    case "move" where n.count >= 2: hidQueue.async { touch(6, n[0], n[1]) }
    case "up" where n.count >= 2: hidQueue.async { touch(2, n[0], n[1]) }
    case "tap" where n.count >= 2:
        hidQueue.async {
            touch(1, n[0], n[1])
            usleep(useconds_t(max(n.count >= 3 ? n[2] : 0, 30) * 1000))
            touch(2, n[0], n[1])
        }
    case "swipe" where n.count >= 5:
        hidQueue.async {
            let steps = max(Int(n[4] / 16), 4)
            touch(1, n[0], n[1])
            for i in 1...steps {
                usleep(useconds_t(n[4] * 1000 / Double(steps)))
                let t = Double(i) / Double(steps)
                touch(6, n[0] + (n[2] - n[0]) * t, n[1] + (n[3] - n[1]) * t)
            }
            touch(2, n[2], n[3])
        }
    case "button" where a.count >= 2: hidQueue.async { button(a[1]) }
    case "quit": unregisterScreens(); outQueue.sync {}; exit(0)
    default: log("unknown command \(line)")
    }
}

log("ready hid=\(hid != nil && mouseMsg != nil)")

Thread.detachNewThread {
    while let line = readLine() {
        handle(line.trimmingCharacters(in: .whitespaces))
    }
    unregisterScreens()
    outQueue.sync {}
    exit(0)
}

dispatchMain()
