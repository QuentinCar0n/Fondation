import CoreGraphics
import CoreMedia
import CoreVideo
import VideoToolbox
import XCTest
@testable import FondationKit
@testable import FondationJumpspace

// Bureau à distance (spec 2026-12-16, section 10) : lecture des paquets (format HEVC et H.264,
// image), table des touches, gestes vers commandes, géométrie de la vue.

final class DesktopPacketsTests: XCTestCase {
    private func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    private func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }

    private func formatPacket(codec: UInt8, w: Int, h: Int, sets: [[UInt8]]) -> Data {
        var b: [UInt8] = [1, codec] + be16(w) + be16(h) + [UInt8(sets.count)]
        for s in sets { b += be16(s.count) + s }
        return Data(b)
    }

    private func framePacket(key: Bool, time: UInt64, nals: [[UInt8]]) -> Data {
        var b: [UInt8] = [2, key ? 1 : 0]
        for k in (0..<8).reversed() { b.append(UInt8(time >> (UInt64(k) * 8) & 0xFF)) }
        for n in nals { b += be32(n.count) + n }
        return Data(b)
    }

    func testHEVCFormatCarriesVPSSPSPPS() {
        let d = formatPacket(codec: 2, w: 2880, h: 1800, sets: [[0x40, 0x01], [0x42, 0x01, 0x01], [0x44, 0x01]])
        guard case .format(let f)? = DesktopPackets.parse(d) else { return XCTFail("not a format") }
        XCTAssertEqual(f.codec, .hevc)
        XCTAssertEqual(f.width, 2880)
        XCTAssertEqual(f.height, 1800)
        XCTAssertEqual(f.parameterSets, [Data([0x40, 0x01]), Data([0x42, 0x01, 0x01]), Data([0x44, 0x01])])
    }

    func testH264FormatCarriesSPSPPS() {
        let d = formatPacket(codec: 1, w: 1280, h: 800, sets: [[0x67, 0x42], [0x68, 0xCE]])
        guard case .format(let f)? = DesktopPackets.parse(d) else { return XCTFail("not a format") }
        XCTAssertEqual(f.codec, .h264)
        XCTAssertEqual(f.width, 1280)
        XCTAssertEqual(f.height, 800)
        XCTAssertEqual(f.parameterSets.count, 2)
    }

    func testFormatRefusesMissingSetsUnknownCodecAndTruncation() {
        // HEVC sans PPS.
        XCTAssertNil(DesktopPackets.parse(formatPacket(codec: 2, w: 10, h: 10, sets: [[1], [2]])))
        // Codec inconnu.
        XCTAssertNil(DesktopPackets.parse(formatPacket(codec: 9, w: 10, h: 10, sets: [[1], [2], [3]])))
        // Jeu tronqué.
        var d = formatPacket(codec: 1, w: 10, h: 10, sets: [[1, 2, 3], [4, 5]])
        d.removeLast()
        XCTAssertNil(DesktopPackets.parse(d))
        XCTAssertNil(DesktopPackets.parse(Data()))
        XCTAssertNil(DesktopPackets.parse(Data([7, 1, 2])))
    }

    func testFrameFlagsTimeAndNALUnits() {
        let d = framePacket(key: true, time: 0x0102_0304_0506_0708, nals: [[0x26, 0x01, 0xAF], [0x02, 0x01]])
        guard case .frame(let f)? = DesktopPackets.parse(d) else { return XCTFail("not a frame") }
        XCTAssertTrue(f.keyframe)
        XCTAssertEqual(f.captureTimeUs, 0x0102_0304_0506_0708)
        XCTAssertEqual(DesktopPackets.nalUnits(f.nal), [Data([0x26, 0x01, 0xAF]), Data([0x02, 0x01])])
        // Le bloc garde les préfixes de longueur (AVCC/HVCC), tel que le décodeur l'attend.
        XCTAssertEqual(f.nal.count, 4 + 3 + 4 + 2)

        guard case .frame(let p)? = DesktopPackets.parse(framePacket(key: false, time: 5, nals: [[9]])) else {
            return XCTFail("not a frame")
        }
        XCTAssertFalse(p.keyframe)
        XCTAssertEqual(p.captureTimeUs, 5)
    }

    func testFrameRefusesBadLengths() {
        var d = framePacket(key: true, time: 1, nals: [[1, 2, 3]])
        d.removeLast()
        XCTAssertNil(DesktopPackets.parse(d))
        XCTAssertNil(DesktopPackets.parse(Data([2, 1, 0, 0, 0, 0, 0, 0, 0, 1])))
    }

    func testCursorPacket() {
        XCTAssertEqual(DesktopPackets.parse(Data([4, 0xFF, 0xFF, 0x00, 0x00])), .cursor(CGPoint(x: 1, y: 0)))
        XCTAssertNil(DesktopPackets.parse(Data([4, 0x80, 0x00])))
    }

    func testClipboardPacket() {
        XCTAssertEqual(DesktopPackets.parse(Data([5]) + Data("héllo".utf8)), .clipboard("héllo"))
    }

    func testStatusListsAllowedDevicesAndRequests() throws {
        let json = #"{"enabled":true,"ask_each_time":true,"helper":"connected","displays":[],"sessions":[],"mac_name":"Studio","devices":[{"id":"d1","name":"iPad","platform":"ipados","ask":false,"added_ms":1000,"last_ms":2000}],"requests":[{"id":"s1","session":"s1","name":"iPhone","device_id":"d2","platform":"ios","via":"tunnel","known":false,"can_always":true,"at_ms":5,"deadline_ms":120005,"stale":{"id":"d0","name":"iPhone","added_ms":7}}]}"#
        let s = try JSONDecoder().decode(DesktopStatus.self, from: Data(json.utf8))
        XCTAssertEqual(s.macName, "Studio")
        XCTAssertEqual(s.devices, [DesktopDevice(id: "d1", name: "iPad", platform: "ipados", ask: false, addedMs: 1000, lastMs: 2000)])
        XCTAssertEqual(s.devices[0].symbol, "ipad")
        let r = try XCTUnwrap(s.requests.first)
        XCTAssertEqual(r.id, "s1")
        XCTAssertEqual(r.deviceId, "d2")
        XCTAssertTrue(r.canAlways)
        XCTAssertFalse(r.known)
        XCTAssertEqual(r.stale?.id, "d0")
        XCTAssertEqual(r.symbol, "iphone")
        XCTAssertEqual(r.title, "iPhone wants to control this Mac")
        // An older daemon: no lists, or refused devices without a deadline (not requests any more).
        let old = try JSONDecoder().decode(DesktopStatus.self, from: Data(#"{"enabled":false}"#.utf8))
        XCTAssertEqual(old.devices, [])
        XCTAssertEqual(old.requests, [])
        let older = try JSONDecoder().decode(DesktopStatus.self, from: Data(#"{"enabled":true,"devices":[{"id":"d1","name":"iPad"}],"requests":[{"id":"d2","name":"iPhone","at_ms":5}]}"#.utf8))
        XCTAssertEqual(older.requests, [])
        XCTAssertTrue(older.devices[0].ask, "devices allowed before Always allow keep asking")
    }

    func testDuplicateDeviceNamesAreTold() {
        let a = DesktopDevice(id: "aaaaaaaa", name: "iPhone", addedMs: 1_734_000_000_000)
        let b = DesktopDevice(id: "bbbbbbbb", name: "iPhone", addedMs: 0)
        let c = DesktopDevice(id: "c", name: "iPad")
        let names = DesktopDevice.displayNames([a, b, c])
        XCTAssertTrue(names["aaaaaaaa"]!.hasPrefix("iPhone (added "), names["aaaaaaaa"]!)
        XCTAssertEqual(names["bbbbbbbb"], "iPhone (bbbbbb)")
        XCTAssertEqual(names["c"], "iPad")
    }

    func testWaitingStateCarriesTheMacAndTheDeadline() {
        let text = #"{"type":"state","state":"waiting_consent","mac":"Studio","timeout_ms":120000,"remaining_ms":90000,"known":false}"#
        XCTAssertEqual(DesktopPackets.parseText(text), .state(.waitingConsent, message: nil))
        XCTAssertEqual(DesktopPackets.waitInfo(text), DesktopWaitInfo(mac: "Studio", timeoutMs: 120000, remainingMs: 90000, known: false))
        XCTAssertNil(DesktopPackets.waitInfo(#"{"type":"state","state":"live"}"#))
        // An older daemon: no details, still waiting.
        XCTAssertEqual(DesktopPackets.waitInfo(#"{"type":"state","state":"waiting_consent"}"#), DesktopWaitInfo())
        XCTAssertEqual(DesktopPackets.stateReason(#"{"type":"state","state":"denied","reason":"timeout"}"#), "timeout")
        XCTAssertNil(DesktopPackets.stateReason(#"{"type":"state","state":"denied"}"#))
        XCTAssertEqual(DesktopApprovalWaitCard.clock(102), "1:42")
        XCTAssertEqual(DesktopApprovalWaitCard.clock(0.2), "0:01")
    }

    func testEndReasonsOfferToAskAgain() {
        XCTAssertTrue(DesktopStream.EndReason.denied.asksAgain)
        XCTAssertTrue(DesktopStream.EndReason.noAnswer.asksAgain)
        XCTAssertTrue(DesktopStream.EndReason.noAnswer.canRetry)
        XCTAssertFalse(DesktopStream.EndReason.stopped.asksAgain)
        XCTAssertFalse(DesktopStream.EndReason.notAllowed.message.contains("Settings"))
    }

    func testTextMessages() {
        let hello = #"{"type":"hello","display":2,"displays":[{"id":1,"name":"Built-in","width":1512,"height":982,"main":true},{"id":2,"name":"LG","width":2560,"height":1440,"main":false}]}"#
        guard case let .hello(list, current)? = DesktopPackets.parseText(hello) else { return XCTFail("no hello") }
        XCTAssertEqual(list.map(\.id), [1, 2])
        XCTAssertEqual(list[0].width, 1512)
        XCTAssertEqual(current, 2)
        XCTAssertEqual(DesktopPackets.parseText(#"{"type":"state","state":"waiting_consent"}"#), .state(.waitingConsent, message: nil))
        XCTAssertEqual(DesktopPackets.parseText(#"{"type":"state","state":"permission_missing","message":"x"}"#),
                       .state(.permissionMissing, message: "x"))
        XCTAssertEqual(DesktopPackets.parseText(#"{"type":"pong","t":12.5}"#), .pong(t: 12.5))
        XCTAssertEqual(DesktopPackets.parseText(#"{"type":"state","state":"not_allowed","message":"m"}"#),
                       .state(.notAllowed, message: "m"))
        XCTAssertNil(DesktopPackets.parseText(#"{"type":"state","state":"bogus"}"#))
        XCTAssertNil(DesktopPackets.parseText(#"{"type":"other"}"#))
    }

    func testStreamURLKeepsTheTunnelBaseAndAsksOnlyDeviceDisplayCodec() {
        let u = DesktopStream.streamURL(base: URL(string: "http://127.0.0.1:51234")!, device: "Q's iPad", display: 3, codec: .hevc)!
        XCTAssertEqual(u.scheme, "ws")
        XCTAssertEqual(u.host, "127.0.0.1")
        XCTAssertEqual(u.port, 51234)
        XCTAssertEqual(u.path, "/api/desktop/stream")
        let q = URLComponents(url: u, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(q.first { $0.name == "device" }?.value, "Q's iPad")
        XCTAssertEqual(q.first { $0.name == "display" }?.value, "3")
        XCTAssertEqual(q.first { $0.name == "codec" }?.value, "hevc")
        XCTAssertNil(q.first { $0.name == "fps" })
        XCTAssertEqual(DesktopStream.streamURL(base: URL(string: "https://mac.example")!, device: "x", display: nil, codec: nil)?.scheme, "wss")
    }

    // MARK: Vrais jeux de paramètres (VideoToolbox), jusqu'à la description de format

    func testRealHEVCParameterSetsMakeAFormatDescription() throws {
        try roundTrip(codec: .hevc)
    }

    func testRealH264ParameterSetsMakeAFormatDescription() throws {
        try roundTrip(codec: .h264)
    }

    private func roundTrip(codec: DesktopCodec) throws {
        guard let encoded = Self.encodeOneFrame(codec) else {
            throw XCTSkip("No \(codec) encoder on this machine")
        }
        let (sets, avcc, w, h) = encoded
        XCTAssertEqual(sets.count, codec.parameterSetCount)
        let packet = formatPacket(codec: codec.rawValue, w: w, h: h, sets: sets.map { [UInt8]($0) })
        guard case .format(let f)? = DesktopPackets.parse(packet) else { return XCTFail("format not parsed") }
        let desc = try XCTUnwrap(DesktopVideoPipe.formatDescription(f))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(desc), codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264)
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        XCTAssertEqual(Int(dims.width), w)
        XCTAssertEqual(Int(dims.height), h)
        // L'image encodée passe aussi la lecture du paquet « frame ».
        var frame: [UInt8] = [2, 1, 0, 0, 0, 0, 0, 0, 0, 0]
        frame += [UInt8](avcc)
        guard case .frame(let fr)? = DesktopPackets.parse(Data(frame)) else { return XCTFail("frame not parsed") }
        XCTAssertTrue(fr.keyframe)
        XCTAssertEqual(fr.nal, avcc)
    }

    /// Encode une image grise de 320 x 192 ; rend les jeux de paramètres et l'image (AVCC/HVCC).
    private static func encodeOneFrame(_ codec: DesktopCodec) -> ([Data], Data, Int, Int)? {
        let w = 320, h = 192
        var session: VTCompressionSession?
        let type = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: type,
                                         encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr,
              let session else { return nil }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        for plane in 0..<CVPixelBufferGetPlaneCount(pb) {
            if let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane) {
                memset(base, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, plane) * CVPixelBufferGetHeightOfPlane(pb, plane))
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        final class Box: @unchecked Sendable { var sample: CMSampleBuffer? }
        let box = Box()
        let props = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        let st = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: .zero, duration: .invalid,
                                                 frameProperties: props, infoFlagsOut: nil) { status, _, sample in
            if status == noErr { box.sample = sample }
        }
        guard st == noErr else { return nil }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard let sample = box.sample, let fmt = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var count = 0
        if codec == .hevc {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        }
        var sets: [Data] = []
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            if codec == .hevc {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                   parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            } else {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                   parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            }
            if let ptr { sets.append(Data(bytes: ptr, count: size)) }
        }
        let len = CMBlockBufferGetDataLength(block)
        var data = Data(count: len)
        data.withUnsafeMutableBytes { raw in
            _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: raw.baseAddress!)
        }
        return (sets, data, w, h)
    }
}

final class DesktopKeyMapTests: XCTestCase {
    func testLettersDigitsAndCommonKeys() {
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x04), 0x00) // a
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x06), 0x08) // c
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x19), 0x09) // v
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x1D), 0x06) // z
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x1E), 0x12) // 1
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x22), 0x17) // 5
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x27), 0x1D) // 0
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x28), 0x24) // Return
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x29), 0x35) // Escape
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x2A), 0x33) // Backspace
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x2B), 0x30) // Tab
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x2C), 0x31) // Space
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x4C), 0x75) // Forward delete
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x3A), 0x7A) // F1
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x45), 0x6F) // F12
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x64), 0x0A) // ISO
    }

    func testArrowsAndModifierKeys() {
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x4F), 0x7C)
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x50), 0x7B)
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x51), 0x7D)
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0x52), 0x7E)
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0xE3), 0x37) // Cmd gauche
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0xE7), 0x36) // Cmd droit
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0xE2), 0x3A) // Option
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0xE0), 0x3B) // Ctrl
        XCTAssertEqual(DesktopKeyMap.macKeyCode(hidUsage: 0xE1), 0x38) // Maj
        XCTAssertEqual(DesktopKeyMap.modifier(hidUsage: 0xE7), .cmd)
        XCTAssertEqual(DesktopKeyMap.modifier(hidUsage: 0xE6), .opt)
        XCTAssertNil(DesktopKeyMap.modifier(hidUsage: 0x04))
        XCTAssertNil(DesktopKeyMap.macKeyCode(hidUsage: 0x00))
    }

    func testEveryCodeFitsTheProtocolRange() {
        for (_, code) in DesktopKeyMap.table { XCTAssertLessThanOrEqual(code, 127) }
        // Les 26 lettres donnent 26 codes distincts.
        XCTAssertEqual(Set((0x04...0x1D).compactMap { DesktopKeyMap.macKeyCode(hidUsage: $0) }).count, 26)
    }

    func testModifierFlags() {
        let f = DesktopKeyMap.UIKeyFlag.self
        XCTAssertEqual(DesktopKeyMap.modifiers(uiKeyFlags: f.command | f.shift), [.cmd, .shift])
        XCTAssertEqual(DesktopKeyMap.modifiers(uiKeyFlags: f.alternate | f.control), [.opt, .ctrl])
        XCTAssertEqual(DesktopKeyMap.modifiers(uiKeyFlags: f.alphaShift | f.numericPad), [])
        XCTAssertEqual(DesktopKeyMap.command(hidUsage: 0x06, uiKeyFlags: f.command, down: true),
                       .key(code: 0x08, down: true, mods: [.cmd]))
        XCTAssertNil(DesktopKeyMap.command(hidUsage: 0x01, uiKeyFlags: 0, down: true))
    }

    func testCharactersForStickyShortcuts() {
        XCTAssertEqual(DesktopKeyMap.keyForCharacter("c")?.code, 0x08)
        XCTAssertEqual(DesktopKeyMap.keyForCharacter("c")?.shift, false)
        XCTAssertEqual(DesktopKeyMap.keyForCharacter("C")?.code, 0x08)
        XCTAssertEqual(DesktopKeyMap.keyForCharacter("C")?.shift, true)
        XCTAssertEqual(DesktopKeyMap.keyForCharacter("?")?.code, 0x2C)
        XCTAssertEqual(DesktopKeyMap.keyForCharacter("?")?.shift, true)
        XCTAssertNil(DesktopKeyMap.keyForCharacter("é"))
    }

    func testKeyCommandJSONListsModsInSpecOrder() {
        let c = DesktopCommand.key(code: 8, down: true, mods: [.shift, .cmd])
        XCTAssertEqual(c.jsonString, #"{"code":8,"down":true,"mods":["cmd","shift"],"type":"key"}"#)
        XCTAssertEqual(DesktopCommand.pointerDelta(dx: 2, dy: -1, buttons: [.left]).jsonString,
                       #"{"buttons":["left"],"dx":2,"dy":-1,"type":"pointer_delta"}"#)
        XCTAssertEqual(DesktopCommand.pointer(phase: .move, x: 0.5, y: 0.25, button: .left, clicks: nil).jsonObject["clicks"] as? Int, nil)
        XCTAssertEqual(DesktopCommand.display(id: 3).jsonString, #"{"id":3,"type":"display"}"#)
    }
}

final class DesktopTouchMachineTests: XCTestCase {
    private func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }

    private func sends(_ outs: [DesktopTouchMachine.Output]) -> [DesktopCommand] {
        outs.compactMap { if case .send(let c) = $0 { c } else { nil } }
    }

    /// Machine trackpad déjà recalée sur le centre, écran de 1000 x 500 points.
    private func trackpad() -> DesktopTouchMachine {
        var m = DesktopTouchMachine()
        m.cursorSynced = true
        m.displaySize = CGSize(width: 1000, height: 500)
        return m
    }

    func testFirstContactPlacesTheMacPointerOnTheEstimate() {
        var m = DesktopTouchMachine()
        let out = sends(m.touches([p(10, 10)], at: 0))
        XCTAssertEqual(out, [.pointer(phase: .move, x: 0.5, y: 0.5, button: .left, clicks: nil)])
        XCTAssertTrue(m.cursorSynced)
    }

    func testMacCursorReplacesTheEstimateOnlyAtRest() {
        var m = DesktopTouchMachine()
        XCTAssertTrue(m.remoteCursor(p(0.2, 0.3), at: 10))
        XCTAssertTrue(m.cursorSynced)
        XCTAssertEqual(m.cursor, p(0.2, 0.3))
        // No jump on first contact: the Mac pointer is already where the estimate says.
        XCTAssertEqual(sends(m.touches([p(10, 10)], at: 11)), [])
        // A finger down, or a lift too recent: the local estimate stays.
        XCTAssertFalse(m.remoteCursor(p(0.9, 0.9), at: 11.1))
        _ = m.touches([], at: 11.2)
        XCTAssertFalse(m.remoteCursor(p(0.9, 0.9), at: 11.3))
        _ = m.tick(at: 12)
        XCTAssertTrue(m.remoteCursor(p(0.9, 0.9), at: 12))
        XCTAssertEqual(m.cursor, p(0.9, 0.9))
    }

    func testTapClicksAfterTheDoubleTapWindow() {
        var m = trackpad()
        XCTAssertEqual(sends(m.touches([p(50, 50)], at: 0)), [])
        XCTAssertEqual(sends(m.touches([], at: 0.08)), [])
        XCTAssertEqual(m.deadline!, 0.08 + m.tuning.doubleTapWindow, accuracy: 1e-9)
        XCTAssertEqual(sends(m.tick(at: 0.2)), [])
        XCTAssertEqual(sends(m.tick(at: 0.4)), [
            .pointer(phase: .down, x: 0.5, y: 0.5, button: .left, clicks: 1),
            .pointer(phase: .up, x: 0.5, y: 0.5, button: .left, clicks: 1),
        ])
        XCTAssertNil(m.deadline)
    }

    func testDoubleTapDoubleClicks() {
        var m = trackpad()
        _ = m.touches([p(50, 50)], at: 0)
        _ = m.touches([], at: 0.05)
        _ = m.touches([p(52, 51)], at: 0.15)
        let out = sends(m.touches([], at: 0.2))
        XCTAssertEqual(out, [
            .pointer(phase: .down, x: 0.5, y: 0.5, button: .left, clicks: 1),
            .pointer(phase: .up, x: 0.5, y: 0.5, button: .left, clicks: 1),
            .pointer(phase: .down, x: 0.5, y: 0.5, button: .left, clicks: 2),
            .pointer(phase: .up, x: 0.5, y: 0.5, button: .left, clicks: 2),
        ])
        XCTAssertEqual(sends(m.tick(at: 1)), [])
    }

    func testOneFingerDragMovesWithAcceleration() {
        var m = trackpad()
        _ = m.touches([p(100, 100)], at: 0)
        // Sous le seuil de toucher : rien.
        XCTAssertEqual(sends(m.touches([p(104, 100)], at: 0.05)), [])
        // Lent (20 pt en 0,2 s = 100 pt/s) : gain de base.
        let slow = sends(m.touches([p(124, 100)], at: 0.25))
        guard case let .pointerDelta(dx, dy, buttons)? = slow.first else { return XCTFail("no delta") }
        XCTAssertEqual(dx, 20 * DesktopPointerAcceleration.baseGain, accuracy: 1e-9)
        XCTAssertEqual(dy, 0)
        XCTAssertEqual(buttons, [])
        XCTAssertEqual(m.cursor.x, 0.5 + 32.0 / 1000, accuracy: 1e-9)
        // Rapide (40 pt en 0,02 s) : gain plus fort.
        let fast = sends(m.touches([p(164, 100)], at: 0.27))
        guard case let .pointerDelta(fdx, _, _)? = fast.first else { return XCTFail("no delta") }
        XCTAssertGreaterThan(fdx / 40, DesktopPointerAcceleration.baseGain)
        // Un glisser n'est pas un toucher : pas de clic au relâchement.
        XCTAssertEqual(sends(m.touches([], at: 0.3)), [])
        XCTAssertNil(m.deadline)
    }

    func testTapThenDragHoldsTheLeftButton() {
        var m = trackpad()
        _ = m.touches([p(50, 50)], at: 0)
        _ = m.touches([], at: 0.05)
        _ = m.touches([p(50, 50)], at: 0.15)
        let out = sends(m.touches([p(80, 50)], at: 0.3))
        XCTAssertEqual(out.first, .pointer(phase: .down, x: 0.5, y: 0.5, button: .left, clicks: 1))
        guard case let .pointerDelta(_, _, buttons)? = out.dropFirst().first else { return XCTFail("no delta") }
        XCTAssertEqual(buttons, [.left])
        let up = sends(m.touches([], at: 0.5))
        guard case let .pointer(phase, x, _, button, _)? = up.first else { return XCTFail("no up") }
        XCTAssertEqual(phase, .up)
        XCTAssertEqual(button, .left)
        XCTAssertGreaterThan(x, 0.5)
        XCTAssertEqual(sends(m.tick(at: 2)), [])
    }

    func testTwoFingerTapRightClicks() {
        var m = trackpad()
        _ = m.touches([p(40, 40)], at: 0)
        _ = m.touches([p(40, 40), p(90, 40)], at: 0.02)
        // Le clic droit part au premier doigt levé, rien au dernier.
        XCTAssertEqual(sends(m.touches([p(90, 40)], at: 0.12)).count, 2)
        XCTAssertEqual(sends(m.touches([], at: 0.14)), [])
        // Deux doigts posés ensemble.
        var n = trackpad()
        _ = n.touches([p(40, 40), p(90, 40)], at: 0)
        XCTAssertEqual(sends(n.touches([p(90, 40)], at: 0.1)), [
            .pointer(phase: .down, x: 0.5, y: 0.5, button: .right, clicks: 1),
            .pointer(phase: .up, x: 0.5, y: 0.5, button: .right, clicks: 1),
        ])
        XCTAssertEqual(sends(n.touches([], at: 0.12)), [])
    }

    func testTwoFingerDragScrollsWithPhases() {
        var m = trackpad()
        _ = m.touches([p(100, 100), p(150, 100)], at: 0)
        XCTAssertEqual(sends(m.touches([p(100, 120), p(150, 120)], at: 0.05)),
                       [.scroll(dx: 0, dy: 20 * m.tuning.scrollGain, phase: .began)])
        XCTAssertEqual(sends(m.touches([p(100, 130), p(150, 130)], at: 0.1)),
                       [.scroll(dx: 0, dy: 10 * m.tuning.scrollGain, phase: .changed)])
        XCTAssertEqual(sends(m.touches([], at: 0.15)), [.scroll(dx: 0, dy: 0, phase: .ended)])
    }

    func testPinchZoomsLocallyAndSendsNothing() {
        var m = trackpad()
        _ = m.touches([p(100, 100), p(200, 100)], at: 0)
        let out = m.touches([p(80, 100), p(220, 100)], at: 0.05)
        XCTAssertEqual(sends(out), [])
        guard case let .zoom(scale, anchor)? = out.first else { return XCTFail("no zoom") }
        XCTAssertEqual(scale, 1.4, accuracy: 1e-9)
        XCTAssertEqual(anchor, p(150, 100))
        XCTAssertEqual(sends(m.touches([], at: 0.4)), [])
    }

    func testDirectModeTapClicksAtTheFinger() {
        var m = DesktopTouchMachine(mode: .direct)
        m.normalize = { CGPoint(x: $0.x / 100, y: $0.y / 100) }
        XCTAssertEqual(sends(m.touches([p(25, 75)], at: 0)), [])
        XCTAssertEqual(sends(m.touches([], at: 0.05)), [
            .pointer(phase: .move, x: 0.25, y: 0.75, button: .left, clicks: nil),
            .pointer(phase: .down, x: 0.25, y: 0.75, button: .left, clicks: 1),
            .pointer(phase: .up, x: 0.25, y: 0.75, button: .left, clicks: 1),
        ])
        // Deuxième toucher au même endroit : double clic.
        _ = m.touches([p(26, 75)], at: 0.2)
        let second = sends(m.touches([], at: 0.25))
        XCTAssertEqual(second.last, .pointer(phase: .up, x: 0.26, y: 0.75, button: .left, clicks: 2))
    }

    func testDirectModeDragPressesMovesAndReleases() {
        var m = DesktopTouchMachine(mode: .direct)
        m.normalize = { CGPoint(x: $0.x / 100, y: $0.y / 100) }
        _ = m.touches([p(10, 10)], at: 0)
        let out = sends(m.touches([p(40, 10)], at: 0.1))
        XCTAssertEqual(out, [
            .pointer(phase: .move, x: 0.1, y: 0.1, button: .left, clicks: nil),
            .pointer(phase: .down, x: 0.1, y: 0.1, button: .left, clicks: 1),
            .pointer(phase: .move, x: 0.4, y: 0.1, button: .left, clicks: nil),
        ])
        XCTAssertEqual(sends(m.touches([], at: 0.2)), [.pointer(phase: .up, x: 0.4, y: 0.1, button: .left, clicks: 1)])
    }

    func testDirectModeLongPressPressesOnTick() {
        var m = DesktopTouchMachine(mode: .direct)
        m.normalize = { CGPoint(x: $0.x / 100, y: $0.y / 100) }
        _ = m.touches([p(50, 50)], at: 0)
        XCTAssertEqual(m.deadline!, m.tuning.holdToPress, accuracy: 1e-9)
        XCTAssertEqual(sends(m.tick(at: 0.3)).last, .pointer(phase: .down, x: 0.5, y: 0.5, button: .left, clicks: 1))
        XCTAssertEqual(sends(m.touches([], at: 0.5)), [.pointer(phase: .up, x: 0.5, y: 0.5, button: .left, clicks: 1)])
    }

    func testModeSwitchReleasesAHeldButton() {
        var m = trackpad()
        _ = m.touches([p(50, 50)], at: 0)
        _ = m.touches([], at: 0.05)
        _ = m.touches([p(50, 50)], at: 0.1)
        _ = m.touches([p(90, 50)], at: 0.2)
        let out = sends(m.setMode(.direct))
        guard case let .pointer(phase, _, _, button, _)? = out.first else { return XCTFail("no release") }
        XCTAssertEqual(phase, .up)
        XCTAssertEqual(button, .left)
        XCTAssertEqual(m.mode, .direct)
    }

    func testCursorEstimateStaysInsideTheDisplay() {
        var m = trackpad()
        _ = m.touches([p(0, 0)], at: 0)
        _ = m.touches([p(2000, 0)], at: 1)
        XCTAssertEqual(m.cursor.x, 1)
    }

    func testAccelerationIsMonotonicAndBounded() {
        var last = 0.0
        for s in stride(from: 0.0, through: 5000, by: 50) {
            let g = DesktopPointerAcceleration.gain(speed: s)
            XCTAssertGreaterThanOrEqual(g, last)
            XCTAssertLessThanOrEqual(g, DesktopPointerAcceleration.maxGain)
            last = g
        }
        XCTAssertEqual(DesktopPointerAcceleration.gain(speed: .nan), DesktopPointerAcceleration.baseGain)
    }
}

final class DesktopViewportTests: XCTestCase {
    func testAspectFitAndNormalize() {
        let vp = DesktopViewport(container: CGSize(width: 400, height: 400), video: CGSize(width: 1600, height: 1000))
        XCTAssertEqual(vp.rect, CGRect(x: 0, y: 75, width: 400, height: 250))
        XCTAssertEqual(vp.normalize(CGPoint(x: 200, y: 200)), CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(vp.normalize(CGPoint(x: -10, y: 0)), CGPoint(x: 0, y: 0))
    }

    func testZoomKeepsTheAnchorUnderTheFingers() {
        var vp = DesktopViewport(container: CGSize(width: 400, height: 250), video: CGSize(width: 1600, height: 1000))
        let anchor = CGPoint(x: 300, y: 100)
        let before = vp.normalize(anchor)
        vp.zoom(by: 2, anchor: anchor)
        XCTAssertEqual(vp.zoom, 2)
        let after = vp.normalize(anchor)
        XCTAssertEqual(after.x, before.x, accuracy: 1e-9)
        XCTAssertEqual(after.y, before.y, accuracy: 1e-9)
        vp.zoom(by: 0.1, anchor: anchor)
        XCTAssertEqual(vp.zoom, 1)
        XCTAssertEqual(vp.pan, .zero)
    }

    func testPanIsClampedToTheVideo() {
        var vp = DesktopViewport(container: CGSize(width: 400, height: 250), video: CGSize(width: 1600, height: 1000), zoom: 2)
        vp.pan(dx: 10_000, dy: -10_000)
        XCTAssertEqual(vp.pan, CGSize(width: 200, height: -125))
        XCTAssertEqual(vp.rect.minX, 0)
    }
}
