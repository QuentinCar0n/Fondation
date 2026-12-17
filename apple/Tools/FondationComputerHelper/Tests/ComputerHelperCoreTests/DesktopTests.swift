import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import Synchronization
import Testing

@testable import ComputerHelperCore

// Remote desktop, pure parts (spec 2026-12-16 section 10): frame packing, command decoding,
// coordinate mapping, key flags, input planning, session state, and the socket server with a
// fake daemon. Nothing is captured or posted.

struct DesktopPacketTests {
    @Test func frameHeaderIsKindThenBigEndianLength() {
        let packet = DesktopPackets.frame(.event, Data([0xAA, 0xBB, 0xCC]))
        #expect([UInt8](packet) == [6, 0, 0, 0, 3, 0xAA, 0xBB, 0xCC])
        let big = DesktopPackets.frame(.frame, Data(count: 0x0102_03))
        #expect([UInt8](big.prefix(5)) == [2, 0x00, 0x01, 0x02, 0x03])
        #expect(DesktopPacketKind.format.rawValue == 1)
        #expect(DesktopPacketKind.log.rawValue == 3)
        #expect(DesktopPacketKind.clipboard.rawValue == 5)
        #expect(DesktopPacketKind.cursor.rawValue == 4)
    }

    @Test func cursorPayloadIsNormalizedOverTheCapturedDisplay() {
        let display = CGRect(x: 1440, y: 0, width: 1000, height: 500)
        #expect(
            DesktopPackets.cursorPayload(location: CGPoint(x: 1440, y: 0), display: display)
                == Data([0, 0, 0, 0]))
        #expect(
            DesktopPackets.cursorPayload(location: CGPoint(x: 1940, y: 375), display: display)
                == Data([0x80, 0x00, 0xBF, 0xFF]))
        // On another display: nothing sent.
        #expect(DesktopPackets.cursorPayload(location: CGPoint(x: 100, y: 100), display: display) == nil)
    }

    @Test func hevcFormatPayloadLayout() throws {
        let vps = Data([0x40, 0x01])
        let sps = Data([0x42, 0x01, 0x01])
        let pps = Data([0x44])
        let payload = try #require(
            DesktopPackets.formatPayload(
                codec: .hevc, width: 2940, height: 1912, parameterSets: [vps, sps, pps]))
        #expect(
            [UInt8](payload) == [
                2,  // codec HEVC
                0x0B, 0x7C,  // 2940
                0x07, 0x78,  // 1912
                3,
                0, 2, 0x40, 0x01,
                0, 3, 0x42, 0x01, 0x01,
                0, 1, 0x44,
            ])
    }

    @Test func h264FormatPayloadLayout() throws {
        let payload = try #require(
            DesktopPackets.formatPayload(
                codec: .h264, width: 1280, height: 720, parameterSets: [Data([0x67, 1]), Data([0x68])]))
        #expect([UInt8](payload) == [1, 0x05, 0x00, 0x02, 0xD0, 2, 0, 2, 0x67, 1, 0, 1, 0x68])
    }

    @Test func formatPayloadRefusesOverflow() {
        #expect(DesktopPackets.formatPayload(codec: .hevc, width: 70_000, height: 10, parameterSets: []) == nil)
        #expect(
            DesktopPackets.formatPayload(
                codec: .hevc, width: 10, height: 10, parameterSets: [Data(count: 70_000)]) == nil)
        #expect(
            DesktopPackets.formatPayload(
                codec: .hevc, width: 10, height: 10,
                parameterSets: Array(repeating: Data([1]), count: 256)) == nil)
    }

    @Test func framePayloadLayout() {
        let nals = Data([0, 0, 0, 2, 0x26, 0x01])
        let payload = DesktopPackets.framePayload(keyframe: true, captureUs: 0x0102_0304_0506_0708, nals: nals)
        #expect([UInt8](payload) == [1, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 2, 0x26, 0x01])
        let inter = DesktopPackets.framePayload(keyframe: false, captureUs: 5, nals: Data())
        #expect([UInt8](inter) == [0, 0, 0, 0, 0, 0, 0, 0, 5])
    }

    @Test func nalLengthsBecomeFourBytes() throws {
        // Two NALs with 2 byte lengths.
        let two = Data([0, 2, 0xAA, 0xBB, 0, 1, 0xCC])
        let out = try #require(DesktopPackets.fourByteLengthPrefixed(two, headerLength: 2))
        #expect([UInt8](out) == [0, 0, 0, 2, 0xAA, 0xBB, 0, 0, 0, 1, 0xCC])
        let one = try #require(DesktopPackets.fourByteLengthPrefixed(Data([1, 0xEE]), headerLength: 1))
        #expect([UInt8](one) == [0, 0, 0, 1, 0xEE])
        // Four byte input passes through unchanged.
        let four = Data([0, 0, 0, 1, 0x40])
        #expect(DesktopPackets.fourByteLengthPrefixed(four, headerLength: 4) == four)
        // A length past the end, or a bad header length, is refused.
        #expect(DesktopPackets.fourByteLengthPrefixed(Data([0, 0, 0, 9, 1]), headerLength: 4) == nil)
        #expect(DesktopPackets.fourByteLengthPrefixed(Data([0, 0, 1]), headerLength: 4) == nil)
        #expect(DesktopPackets.fourByteLengthPrefixed(four, headerLength: 3) == nil)
    }

    @Test func readerSplitsFramesAcrossChunks() {
        let a = DesktopPackets.frame(.log, Data("hi".utf8))
        let b = DesktopPackets.frame(.clipboard, Data("text".utf8))
        let all = a + b
        var reader = DesktopPacketReader()
        var got: [(kind: UInt8, payload: Data)] = []
        for byte in all { got += reader.push(Data([byte])) }
        #expect(got.count == 2)
        #expect(got[0].kind == 3 && got[0].payload == Data("hi".utf8))
        #expect(got[1].kind == 5 && got[1].payload == Data("text".utf8))
    }

    @Test func codecNames() {
        #expect(DesktopCodec(name: "hevc") == .hevc)
        #expect(DesktopCodec(name: "H264") == .h264)
        #expect(DesktopCodec(name: "vp9") == nil)
        #expect(DesktopCodec.hevc.rawValue == 2 && DesktopCodec.h264.rawValue == 1)
    }
}

struct DesktopCommandTests {
    @Test func helloAndAuth() {
        let line = #"{"type":"hello","version":1,"token":"abc"}"#
        #expect(DesktopCommand.decode(line) == .hello(version: 1, token: "abc"))
        #expect(DesktopAuth.accepts(DesktopCommand.decode(line), expectedToken: "abc"))
        #expect(!DesktopAuth.accepts(DesktopCommand.decode(line), expectedToken: "abd"))
        #expect(!DesktopAuth.accepts(DesktopCommand.decode(line), expectedToken: nil))
        let v2 = #"{"type":"hello","version":2,"token":"abc"}"#
        #expect(!DesktopAuth.accepts(DesktopCommand.decode(v2), expectedToken: "abc"))
        #expect(!DesktopAuth.accepts(DesktopCommand.decode(#"{"type":"stop"}"#), expectedToken: "abc"))
    }

    @Test func startDefaultsAndClamps() {
        #expect(
            DesktopCommand.decode(#"{"type":"start","display":null}"#)
                == .start(display: nil, settings: DesktopStreamSettings(), codec: .hevc))
        let line = #"{"type":"start","display":69733378,"fps":500,"bitrate":12,"scale":0.1,"codec":"h264"}"#
        guard case .start(let display, let settings, let codec) = DesktopCommand.decode(line) else {
            Issue.record("not a start")
            return
        }
        #expect(display == 69_733_378)
        #expect(settings.fps == 120)
        #expect(settings.bitrate == 100_000)
        #expect(settings.scale == 0.25)
        #expect(codec == .h264)
        #expect(DesktopCommand.decode(#"{"type":"start","display":-1}"#) == nil)
    }

    @Test func rateKeepsMissingFields() {
        #expect(
            DesktopCommand.decode(#"{"type":"rate","fps":30}"#) == .rate(fps: 30, bitrate: nil, scale: nil))
        #expect(
            DesktopCommand.decode(#"{"type":"rate","fps":30,"bitrate":4000000,"scale":0.6}"#)
                == .rate(fps: 30, bitrate: 4_000_000, scale: 0.6))
    }

    @Test func controlCommands() {
        #expect(DesktopCommand.decode(#"{"type":"keyframe"}"#) == .keyframe)
        #expect(DesktopCommand.decode(#"{"type":"stop"}"#) == .stop)
        #expect(
            DesktopCommand.decode(#"{"type":"consent","session":"s1","device":"iPad","timeout_ms":30000}"#)
                == .consent(session: "s1", device: "iPad", timeoutMs: 30_000, canAlways: false))
        #expect(
            DesktopCommand.decode(#"{"type":"consent","session":"s1","device":"iPad","can_always":true}"#)
                == .consent(session: "s1", device: "iPad", timeoutMs: 120_000, canAlways: true))
        #expect(
            DesktopCommand.decode(#"{"type":"consent","session":"s1","device":"iPad","timeout_ms":999999}"#)
                == .consent(session: "s1", device: "iPad", timeoutMs: 300_000, canAlways: false))
        #expect(DesktopCommand.decode(#"{"type":"consent_cancel","session":"s1"}"#) == .consentCancel(session: "s1"))
        #expect(DesktopCommand.decode(#"{"type":"consent_cancel"}"#) == nil)
        #expect(
            DesktopCommand.decode(#"{"type":"sessions","active":[{"session":"a","device":"iPhone"},{"session":"b"}]}"#)
                == .sessions([
                    DesktopSessionInfo(session: "a", device: "iPhone"), DesktopSessionInfo(session: "b", device: ""),
                ]))
        #expect(DesktopCommand.decode(#"{"type":"sessions","active":[]}"#) == .sessions([]))
        #expect(DesktopCommand.decode(#"{"type":"clipboard","text":"hello"}"#) == .clipboard("hello"))
    }

    @Test func pointerCommands() {
        #expect(
            DesktopCommand.decode(#"{"type":"pointer","phase":"down","x":0.5,"y":1.5,"button":"right","clicks":2}"#)
                == .pointer(phase: .down, x: 0.5, y: 1, button: .right, clicks: 2))
        #expect(
            DesktopCommand.decode(#"{"type":"pointer","phase":"move","x":0,"y":0}"#)
                == .pointer(phase: .move, x: 0, y: 0, button: .left, clicks: nil))
        #expect(
            DesktopCommand.decode(#"{"type":"pointer","phase":"up","x":0.2,"y":0.3,"clicks":9}"#)
                == .pointer(phase: .up, x: 0.2, y: 0.3, button: .left, clicks: 3))
        #expect(DesktopCommand.decode(#"{"type":"pointer","phase":"hover","x":0,"y":0}"#) == nil)
        #expect(DesktopCommand.decode(#"{"type":"pointer","phase":"move","x":"a","y":0}"#) == nil)
        #expect(
            DesktopCommand.decode(#"{"type":"pointer_delta","dx":3.5,"dy":-2,"buttons":["left","bogus"]}"#)
                == .pointerDelta(dx: 3.5, dy: -2, buttons: [.left]))
        #expect(
            DesktopCommand.decode(#"{"type":"pointer_delta","dx":1e9,"dy":0,"buttons":[]}"#)
                == .pointerDelta(dx: 10_000, dy: 0, buttons: []))
        #expect(
            DesktopCommand.decode(#"{"type":"scroll","dx":0,"dy":-40,"phase":"changed"}"#)
                == .scroll(dx: 0, dy: -40, phase: .changed))
        #expect(
            DesktopCommand.decode(#"{"type":"scroll","dx":1,"dy":2}"#) == .scroll(dx: 1, dy: 2, phase: .none))
        #expect(DesktopCommand.decode(#"{"type":"scroll","dx":1,"dy":2,"phase":"x"}"#) == nil)
    }

    @Test func keyboardCommands() {
        #expect(
            DesktopCommand.decode(#"{"type":"key","code":0,"down":true,"mods":["cmd","shift","cmd","hyper"]}"#)
                == .key(code: 0, down: true, mods: [.cmd, .shift]))
        #expect(
            DesktopCommand.decode(#"{"type":"key","code":127,"down":false}"#) == .key(code: 127, down: false, mods: []))
        #expect(DesktopCommand.decode(#"{"type":"key","code":128,"down":true}"#) == nil)
        #expect(DesktopCommand.decode(#"{"type":"key","code":-1,"down":true}"#) == nil)
        #expect(DesktopCommand.decode(#"{"type":"key","code":3}"#) == nil)
        #expect(DesktopCommand.decode(#"{"type":"text","text":"héllo 👋"}"#) == .text("héllo 👋"))
        #expect(DesktopCommand.decode(#"{"type":"text","text":""}"#) == nil)
        #expect(
            DesktopCommand.decode(#"{"type":"gesture","kind":"magnify","value":0.1,"phase":"began"}"#)
                == .gesture(kind: "magnify", value: 0.1, phase: .began))
    }

    @Test func unknownAndMalformed() {
        #expect(DesktopCommand.decode(#"{"type":"teleport"}"#) == .unknown(type: "teleport"))
        #expect(DesktopCommand.decode("not json") == nil)
        #expect(DesktopCommand.decode(#"{"kind":"stop"}"#) == nil)
        #expect(DesktopCommand.decode(#"["stop"]"#) == nil)
        #expect(DesktopCommand.decode(#"{"type":"key","code":1,"down":true}"#)?.isInput == true)
        #expect(DesktopCommand.decode(#"{"type":"clipboard","text":"x"}"#)?.isInput == false)
    }
}

struct DesktopGeometryTests {
    @Test func absolutePointMapsOntoTheDisplay() {
        let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
        #expect(DesktopGeometry.absolutePoint(x: 0, y: 0, in: main) == CGPoint(x: 0, y: 0))
        #expect(DesktopGeometry.absolutePoint(x: 0.5, y: 0.5, in: main) == CGPoint(x: 756, y: 491))
        // The far edge stays on the display.
        #expect(DesktopGeometry.absolutePoint(x: 1, y: 1, in: main) == CGPoint(x: 1511, y: 981))
        // A display left of and above the main one.
        let left = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        #expect(DesktopGeometry.absolutePoint(x: 0.25, y: 0.5, in: left) == CGPoint(x: -1440, y: 340))
        #expect(DesktopGeometry.absolutePoint(x: -3, y: .nan, in: left) == CGPoint(x: -1920, y: -200))
    }

    @Test func clampKeepsRelativeMovesOnTheDisplay() {
        let d = CGRect(x: 100, y: 0, width: 800, height: 600)
        #expect(DesktopGeometry.clamp(CGPoint(x: 50, y: -5), to: d) == CGPoint(x: 100, y: 0))
        #expect(DesktopGeometry.clamp(CGPoint(x: 5000, y: 700), to: d) == CGPoint(x: 899, y: 599))
    }

    @Test func captureSizeIsEvenScaledAndCapped() {
        let s = DesktopGeometry.captureSize(
            points: CGSize(width: 1512, height: 982), pixelScale: 2, scale: 1, maxDimension: 8192)
        #expect(s.width == 3024 && s.height == 1964)
        let half = DesktopGeometry.captureSize(
            points: CGSize(width: 1512, height: 982), pixelScale: 2, scale: 0.5, maxDimension: 8192)
        #expect(half.width == 1512 && half.height == 982)
        let odd = DesktopGeometry.captureSize(
            points: CGSize(width: 1001, height: 601), pixelScale: 1, scale: 1, maxDimension: 8192)
        #expect(odd.width == 1000 && odd.height == 600)
        let capped = DesktopGeometry.captureSize(
            points: CGSize(width: 3008, height: 1692), pixelScale: 2, scale: 1, maxDimension: 4096)
        #expect(capped.width == 4096 && capped.height % 2 == 0 && capped.height <= 2304)
        #expect(DesktopGeometry.maxDimension(for: .h264) == 4096)
        #expect(DesktopGeometry.maxDimension(for: .hevc) == 8192)
    }
}

/// A planner on a fake clock and cursor.
final class PlannerFixture {
    var time: TimeInterval = 100
    var cursor = CGPoint(x: 10, y: 10)
    lazy var planner = DesktopInputPlanner(
        cursor: { [unowned self] in self.cursor }, now: { [unowned self] in self.time },
        doubleClickInterval: 0.5)
    let display = CGRect(x: 0, y: 0, width: 1000, height: 500)

    func events(_ line: String) -> [DesktopSyntheticEvent] {
        guard let command = DesktopCommand.decode(line) else { return [] }
        return planner.events(for: command, display: display)
    }
}

struct DesktopKeyTests {
    @Test func modsMapToFlags() {
        #expect(DesktopKeys.flags([]) == [])
        #expect(DesktopKeys.flags([.cmd]) == .maskCommand)
        #expect(DesktopKeys.flags([.opt, .ctrl]) == [.maskAlternate, .maskControl])
        #expect(DesktopKeys.flags([.shift, .fn]) == [.maskShift, .maskSecondaryFn])
        #expect(DesktopKeys.flags(DesktopModifier.allCases) == [
            .maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn,
        ])
    }

    @Test func heldModifierKeysAddTheirFlags() {
        let f = PlannerFixture()
        // Left command down, then "c" with no mods: cmd is still held.
        #expect(f.events(#"{"type":"key","code":55,"down":true}"#) == [.key(code: 55, down: true, flags: .maskCommand)])
        #expect(f.events(#"{"type":"key","code":8,"down":true}"#) == [.key(code: 8, down: true, flags: .maskCommand)])
        #expect(
            f.events(#"{"type":"key","code":8,"down":true,"mods":["shift"]}"#)
                == [.key(code: 8, down: true, flags: [.maskCommand, .maskShift])])
        #expect(f.events(#"{"type":"key","code":55,"down":false}"#) == [.key(code: 55, down: false, flags: [])])
        #expect(f.events(#"{"type":"key","code":8,"down":false}"#) == [.key(code: 8, down: false, flags: [])])
    }

    @Test func textBecomesUnicodeChunksAndControlKeys() {
        let events = DesktopKeys.textEvents("ab\ncd\u{7}")
        #expect(
            events == [
                .unicode(units: Array("ab".utf16), down: true), .unicode(units: Array("ab".utf16), down: false),
                .key(code: 0x24, down: true, flags: []), .key(code: 0x24, down: false, flags: []),
                .unicode(units: Array("cd".utf16), down: true), .unicode(units: Array("cd".utf16), down: false),
            ])
        // 25 characters: one chunk of 20 units, then 5.
        let long = DesktopKeys.textEvents(String(repeating: "x", count: 25))
        guard case .unicode(let first, true) = long[0], case .unicode(let second, true) = long[2] else {
            Issue.record("not unicode")
            return
        }
        #expect(first.count == 20 && second.count == 5)
        // An emoji (2 UTF-16 units) is never split across chunks.
        let emoji = DesktopKeys.textEvents(String(repeating: "x", count: 19) + "👋")
        guard case .unicode(let a, true) = emoji[0], case .unicode(let b, true) = emoji[2] else {
            Issue.record("not unicode")
            return
        }
        #expect(a.count == 19 && b == Array("👋".utf16))
    }

    @Test func scrollPhaseValues() {
        #expect(DesktopKeys.scrollPhaseValue(.began) == 1)
        #expect(DesktopKeys.scrollPhaseValue(.changed) == 2)
        #expect(DesktopKeys.scrollPhaseValue(.ended) == 4)
        #expect(DesktopKeys.scrollPhaseValue(.none) == 0)
    }

    @Test func remoteMarkerIsNotTheBotMarker() {
        #expect(DesktopInputMarker.value != EventMarker.value)
        #expect(!EventMarker.isOwn(DesktopInputMarker.value))
        #expect(DesktopInputMarker.isRemote(0x4644_534B))
    }
}

struct DesktopPlannerTests {
    @Test func absoluteClickMovesThenPressesAndReleases() {
        let f = PlannerFixture()
        let down = f.events(#"{"type":"pointer","phase":"down","x":0.5,"y":0.5}"#)
        #expect(
            down == [
                .mouse(type: .mouseMoved, at: CGPoint(x: 500, y: 250), button: .left, clickState: 0, delta: .zero, flags: []),
                .mouse(type: .leftMouseDown, at: CGPoint(x: 500, y: 250), button: .left, clickState: 1, delta: .zero, flags: []),
            ])
        let up = f.events(#"{"type":"pointer","phase":"up","x":0.5,"y":0.5}"#)
        #expect(up == [.mouse(type: .leftMouseUp, at: CGPoint(x: 500, y: 250), button: .left, clickState: 1, delta: .zero, flags: [])])
    }

    @Test func moveWhileHeldDrags() {
        let f = PlannerFixture()
        _ = f.events(#"{"type":"pointer","phase":"down","x":0.1,"y":0.1,"button":"right"}"#)
        let drag = f.events(#"{"type":"pointer","phase":"move","x":0.2,"y":0.2}"#)
        #expect(drag == [.mouse(type: .rightMouseDragged, at: CGPoint(x: 200, y: 100), button: .right, clickState: 0, delta: .zero, flags: [])])
        _ = f.events(#"{"type":"pointer","phase":"up","x":0.2,"y":0.2,"button":"right"}"#)
        let move = f.events(#"{"type":"pointer","phase":"move","x":0.3,"y":0.2}"#)
        #expect(move == [.mouse(type: .mouseMoved, at: CGPoint(x: 300, y: 100), button: .left, clickState: 0, delta: .zero, flags: [])])
    }

    @Test func clickCountFollowsTimeAndPlace() {
        let f = PlannerFixture()
        func downCount() -> Int64? {
            let events = f.events(#"{"type":"pointer","phase":"down","x":0.5,"y":0.5}"#)
            _ = f.events(#"{"type":"pointer","phase":"up","x":0.5,"y":0.5}"#)
            if case .mouse(_, _, _, let count, _, _) = events.last { return count }
            return nil
        }
        #expect(downCount() == 1)
        f.time += 0.2
        #expect(downCount() == 2)
        f.time += 0.2
        #expect(downCount() == 3)
        f.time += 0.2
        #expect(downCount() == 3)
        f.time += 2
        #expect(downCount() == 1)
        // A given count wins.
        let given = f.events(#"{"type":"pointer","phase":"down","x":0.5,"y":0.5,"clicks":2}"#)
        if case .mouse(_, _, _, let count, _, _) = given.last { #expect(count == 2) }
    }

    @Test func pointerDeltaMovesFromTheCursorAndClamps() {
        let f = PlannerFixture()
        f.cursor = CGPoint(x: 990, y: 20)
        let events = f.events(#"{"type":"pointer_delta","dx":50,"dy":-5,"buttons":[]}"#)
        #expect(events == [.mouse(type: .mouseMoved, at: CGPoint(x: 999, y: 15), button: .left, clickState: 0, delta: CGPoint(x: 50, y: -5), flags: [])])
        // The next delta starts from where the planner put the pointer, not the stale cursor.
        let next = f.events(#"{"type":"pointer_delta","dx":-9,"dy":0,"buttons":[]}"#)
        #expect(next == [.mouse(type: .mouseMoved, at: CGPoint(x: 990, y: 15), button: .left, clickState: 0, delta: CGPoint(x: -9, y: 0), flags: [])])
        // After a pause, the real cursor again.
        f.time += 5
        f.cursor = CGPoint(x: 100, y: 100)
        let later = f.events(#"{"type":"pointer_delta","dx":1,"dy":1,"buttons":[]}"#)
        #expect(later == [.mouse(type: .mouseMoved, at: CGPoint(x: 101, y: 101), button: .left, clickState: 0, delta: CGPoint(x: 1, y: 1), flags: [])])
    }

    @Test func pointerDeltaButtonsPressReleaseAndDrag() {
        let f = PlannerFixture()
        f.cursor = CGPoint(x: 100, y: 100)
        let press = f.events(#"{"type":"pointer_delta","dx":0,"dy":0,"buttons":["left"]}"#)
        #expect(press == [.mouse(type: .leftMouseDown, at: CGPoint(x: 100, y: 100), button: .left, clickState: 1, delta: .zero, flags: [])])
        let drag = f.events(#"{"type":"pointer_delta","dx":10,"dy":0,"buttons":["left"]}"#)
        #expect(drag == [.mouse(type: .leftMouseDragged, at: CGPoint(x: 110, y: 100), button: .left, clickState: 0, delta: CGPoint(x: 10, y: 0), flags: [])])
        let release = f.events(#"{"type":"pointer_delta","dx":0,"dy":0,"buttons":[]}"#)
        #expect(release == [.mouse(type: .leftMouseUp, at: CGPoint(x: 110, y: 100), button: .left, clickState: 1, delta: .zero, flags: [])])
        #expect(f.planner.heldButtons.isEmpty)
        let middle = f.events(#"{"type":"pointer_delta","dx":0,"dy":0,"buttons":["middle"]}"#)
        #expect(middle == [.mouse(type: .otherMouseDown, at: CGPoint(x: 110, y: 100), button: .center, clickState: 1, delta: .zero, flags: [])])
    }

    @Test func scrollPassesPixelsAndPhase() {
        let f = PlannerFixture()
        #expect(f.events(#"{"type":"scroll","dx":-3.4,"dy":12.6,"phase":"began"}"#) == [.scrollPixels(dx: -3, dy: 13, phase: .began)])
        #expect(f.events(#"{"type":"gesture","kind":"magnify","value":0.2,"phase":"began"}"#).isEmpty)
    }

    @Test func releaseAllLiftsButtonsAndModifiers() {
        let f = PlannerFixture()
        _ = f.events(#"{"type":"key","code":56,"down":true}"#)
        _ = f.events(#"{"type":"pointer","phase":"down","x":0,"y":0}"#)
        let released = f.planner.releaseAll()
        #expect(
            released == [
                .mouse(type: .leftMouseUp, at: CGPoint(x: 0, y: 0), button: .left, clickState: 1, delta: .zero, flags: .maskShift),
                .key(code: 56, down: false, flags: []),
            ])
        #expect(f.planner.releaseAll().isEmpty)
    }
}

struct DesktopSessionModelTests {
    @Test func indicatorListsDevices() {
        let hidden = DesktopIndicatorModel(sessions: [])
        #expect(!hidden.visible)
        let one = DesktopIndicatorModel(sessions: [DesktopSessionInfo(session: "a", device: "iPad")])
        #expect(one.visible && one.title == "Remote control: 1 device" && one.devices == ["iPad"])
        let many = DesktopIndicatorModel(sessions: [
            DesktopSessionInfo(session: "a", device: "iPhone"), DesktopSessionInfo(session: "b", device: " "),
            DesktopSessionInfo(session: "c", device: "iPhone"),
        ])
        #expect(many.title == "Remote control: 3 devices")
        #expect(many.devices == ["iPhone (2)", "Unknown device"])
        #expect(DesktopIndicatorModel.consentMessage(device: "Quentin's iPad") == "Quentin's iPad wants to control this Mac")
        #expect(DesktopIndicatorModel.consentMessage(device: "") == "A device wants to control this Mac")
    }

    @Test func consentResolvesOnce() {
        let book = DesktopConsentBook()
        #expect(book.begin("s1"))
        #expect(!book.begin("s1"))
        #expect(book.begin("s2"))
        #expect(book.resolve("s1"))
        #expect(!book.resolve("s1"))
        #expect(book.drain() == ["s2"])
        #expect(!book.resolve("s2"))
        #expect(book.count == 0)
    }

    @Test func streamStateReportsChangesOnly() {
        var state = DesktopStreamState()
        #expect(state.update(capturing: false) == nil)
        #expect(state.update(capturing: true, display: 7) == .state(capturing: true, locked: false, display: 7))
        #expect(state.update(display: 7) == nil)
        #expect(state.update(locked: true) == .state(capturing: true, locked: true, display: 7))
    }
}

struct DesktopEventTests {
    func object(_ event: DesktopEvent) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: event.json()) as? [String: Any])
    }

    @Test func helloEvent() throws {
        let event = DesktopEvent.hello(
            permissions: DesktopPermissions(screenRecording: true, accessibility: false),
            displays: [DesktopDisplay(id: 1, name: "Built-in", width: 1512, height: 982, main: true)])
        let o = try object(event)
        #expect(o["type"] as? String == "hello")
        #expect(o["version"] as? Int == 1)
        let perms = try #require(o["permissions"] as? [String: Bool])
        #expect(perms == ["screenRecording": true, "accessibility": false])
        let displays = try #require(o["displays"] as? [[String: Any]])
        #expect(displays.count == 1)
        #expect(displays[0]["id"] as? Int == 1)
        #expect(displays[0]["name"] as? String == "Built-in")
        #expect(displays[0]["width"] as? Int == 1512)
        #expect(displays[0]["main"] as? Bool == true)
        let packet = event.packet()
        #expect(packet.first == 6)
        #expect(packet.count == 5 + event.json().count)
    }

    @Test func otherEvents() throws {
        let consent = try object(.consent(session: "s", answer: .allowOnce))
        #expect(consent["type"] as? String == "consent" && consent["session"] as? String == "s")
        #expect(consent["granted"] as? Bool == true)
        #expect(consent["always"] as? Bool == false)
        let always = try object(.consent(session: "s", answer: .always))
        #expect(always["granted"] as? Bool == true && always["always"] as? Bool == true)
        let timeout = try object(.consent(session: "s", answer: .timeout))
        #expect(timeout["granted"] as? Bool == false && timeout["timeout"] as? Bool == true)
        let deny = try object(.consent(session: "s", answer: .deny))
        #expect(deny["granted"] as? Bool == false && deny["timeout"] as? Bool == false)
        let state = try object(.state(capturing: true, locked: false, display: 42))
        #expect(state["type"] as? String == "state" && state["display"] as? Int == 42)
        #expect(state["capturing"] as? Bool == true && state["locked"] as? Bool == false)
        let error = try object(.error(code: .permissionMissing, message: "m"))
        #expect(error["type"] as? String == "error" && error["code"] as? String == "permission_missing")
        #expect(try object(.error(code: .encoderFailed, message: "")).values.contains { $0 as? String == "encoder_failed" })
        #expect(try object(.error(code: .captureFailed, message: "")).values.contains { $0 as? String == "capture_failed" })
        #expect(String(decoding: DesktopEvent.stopRequested.json(), as: UTF8.self) == #"{"type":"stop_requested"}"#)
    }
}

/// A fake daemon on a temporary `desktop.sock`.
@Suite(.serialized)
struct DesktopServerTests {
    final class Recorder: Sendable {
        let connected = Mutex<[UInt64]>([])
        let received = Mutex<[DesktopCommand]>([])
        let disconnected = Mutex<[UInt64]>([])

        var handlers: DesktopServer.Handlers {
            DesktopServer.Handlers(
                connected: { c in self.connected.withLock { $0.append(c.id) } },
                received: { cmd, _ in self.received.withLock { $0.append(cmd) } },
                disconnected: { c in self.disconnected.withLock { $0.append(c.id) } })
        }
    }

    func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func writeLine(_ fd: Int32, _ line: String) {
        let bytes = Array((line + "\n").utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// True when the server closed `fd` (read returns 0) within a second.
    func closedByServer(_ fd: Int32) -> Bool {
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var byte: UInt8 = 0
        return read(fd, &byte, 1) == 0
    }

    func readPackets(_ fd: Int32, count: Int) -> [(kind: UInt8, payload: Data)] {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var reader = DesktopPacketReader()
        var out: [(kind: UInt8, payload: Data)] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        while out.count < count {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            out += reader.push(Data(chunk[..<n]))
        }
        return out
    }

    func makeServer(
        token: String? = testToken, peerAllowed: @escaping @Sendable (ConnectionPeer?) -> Bool = { _ in true }
    ) throws -> (DesktopServer, Recorder, String) {
        let dir = shortSocketDir()
        let path = (dir as NSString).appendingPathComponent("desktop.sock")
        let recorder = Recorder()
        let server = try DesktopServer(
            path: path, expectedToken: { token }, peerAllowed: peerAllowed, helloTimeoutSeconds: 1,
            handlers: recorder.handlers)
        server.start()
        return (server, recorder, dir)
    }

    let hello = #"{"type":"hello","version":1,"token":"\#(testToken)"}"#

    @Test func socketIsOwnerOnlyAndRemovedOnStop() throws {
        let (server, _, dir) = try makeServer()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(mode(server.path) == 0o600)
        #expect(mode(dir) == 0o700)
        // A live server is not taken over.
        #expect(throws: UnixLineServerError.alreadyRunning) {
            try DesktopServer(path: server.path, expectedToken: { nil }, handlers: Recorder().handlers)
        }
        server.stop()
        Thread.sleep(forTimeInterval: 0.2)
        #expect(!FileManager.default.fileExists(atPath: server.path))
    }

    @Test func wrongTokenIsClosed() async throws {
        let (server, recorder, dir) = try makeServer()
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }
        let fd = try UnixSocket.connect(server.path)
        defer { close(fd) }
        writeLine(fd, #"{"type":"hello","version":1,"token":"nope"}"#)
        #expect(try await offPool { self.closedByServer(fd) })
        #expect(recorder.connected.withLock { $0 }.isEmpty)
    }

    @Test func missingTokenFileRefusesEverything() async throws {
        let (server, recorder, dir) = try makeServer(token: nil)
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }
        let fd = try UnixSocket.connect(server.path)
        defer { close(fd) }
        writeLine(fd, #"{"type":"hello","version":1,"token":""}"#)
        #expect(try await offPool { self.closedByServer(fd) })
        #expect(recorder.connected.withLock { $0 }.isEmpty)
    }

    @Test func refusedPeerIsClosed() async throws {
        let (server, recorder, dir) = try makeServer(peerAllowed: { _ in false })
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }
        let fd = try UnixSocket.connect(server.path)
        defer { close(fd) }
        writeLine(fd, hello)
        #expect(try await offPool { self.closedByServer(fd) })
        #expect(recorder.connected.withLock { $0 }.isEmpty)
    }

    @Test func peerCheckSeesThisProcess() async throws {
        let seen = Mutex<pid_t?>(nil)
        let (server, recorder, dir) = try makeServer(peerAllowed: { peer in
            seen.withLock { $0 = peer?.pid }
            return true
        })
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }
        let fd = try UnixSocket.connect(server.path)
        defer { close(fd) }
        writeLine(fd, hello)
        await waitFor { !recorder.connected.withLock { $0 }.isEmpty }
        #expect(seen.withLock { $0 } == getpid())
    }

    @Test func helloThenCommandsAndPackets() async throws {
        let (server, recorder, dir) = try makeServer()
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }
        let fd = try UnixSocket.connect(server.path)
        defer { close(fd) }
        writeLine(fd, hello)
        writeLine(fd, #"{"type":"keyframe"}"#)
        writeLine(fd, "garbage")
        writeLine(fd, #"{"type":"hello","version":1,"token":"again"}"#)
        writeLine(fd, #"{"type":"key","code":0,"down":true}"#)
        await waitFor { recorder.received.withLock { $0.count } >= 2 }
        #expect(recorder.connected.withLock { $0.count } == 1)
        #expect(recorder.received.withLock { $0 } == [.keyframe, .key(code: 0, down: true, mods: [])])

        let connection = try #require(server.connection)
        connection.send(DesktopEvent.stopRequested.packet())
        connection.send(DesktopPackets.frame(.clipboard, Data("mac".utf8)))
        let packets = try await offPool { self.readPackets(fd, count: 2) }
        #expect(packets.count == 2)
        #expect(packets.first?.kind == 6)
        #expect(packets.last?.kind == 5 && packets.last?.payload == Data("mac".utf8))

        close(fd)
        await waitFor { !recorder.disconnected.withLock { $0 }.isEmpty }
        #expect(recorder.disconnected.withLock { $0 } == recorder.connected.withLock { $0 })
        #expect(server.connection == nil)
    }

    @Test func newConnectionReplacesTheOld() async throws {
        let (server, recorder, dir) = try makeServer()
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }
        let first = try UnixSocket.connect(server.path)
        defer { close(first) }
        writeLine(first, hello)
        await waitFor { recorder.connected.withLock { $0.count } == 1 }
        let second = try UnixSocket.connect(server.path)
        defer { close(second) }
        writeLine(second, hello)
        await waitFor { recorder.connected.withLock { $0.count } == 2 }
        #expect(try await offPool { self.closedByServer(first) })
        await waitFor { recorder.disconnected.withLock { $0.count } == 1 }
        let ids = recorder.connected.withLock { $0 }
        #expect(recorder.disconnected.withLock { $0 } == [ids[0]])
        #expect(server.connection?.id == ids[1])
        writeLine(second, #"{"type":"stop"}"#)
        await waitFor { recorder.received.withLock { $0.count } == 1 }
        #expect(recorder.received.withLock { $0 } == [.stop])
    }

    @Test func silentConnectionTimesOut() async throws {
        let (server, recorder, dir) = try makeServer()
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }
        let fd = try UnixSocket.connect(server.path)
        defer { close(fd) }
        let closed = try await offPool { () -> Bool in
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var byte: UInt8 = 0
            return read(fd, &byte, 1) == 0
        }
        #expect(closed)
        #expect(recorder.connected.withLock { $0 }.isEmpty)
    }

    @Test func framesAreDroppedUntilAKeyframeWhenBehind() throws {
        // A connection to nowhere fast enough: a socket pair whose other end is never read.
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[1]) }
        var small: Int32 = 2048
        _ = setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        var one: Int32 = 1
        _ = setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var sendTimeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(fds[0], SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
        let connection = DesktopConnection(fd: fds[0], id: 1)
        let big = Data(count: 64 * 1024)
        for _ in 0..<(DesktopConnection.maxQueuedFrames + 4) {
            connection.send(big, frame: true, keyframe: false)
        }
        #expect(connection.needsKeyframe)
        connection.send(big, frame: true, keyframe: true)
        #expect(!connection.needsKeyframe)
        connection.close()
        connection.finish()
    }
}

/// VideoToolbox needs no permission: a synthetic NV12 frame goes through the real encoder and
/// the packets it produces are checked against the wire layout.
@Suite(.serialized)
struct DesktopEncoderTests {
    final class Output: Sendable {
        let formats = Mutex<[Data]>([])
        let frames = Mutex<[(Bool, UInt64, Data)]>([])
    }

    func buffer(width: Int, height: Int, luma: UInt8) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &made)
        let buffer = try #require(status == kCVReturnSuccess ? made : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            memset(base, Int32(plane == 0 ? luma : 128), bytes)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    /// Every NAL of `nals` has a 4 byte length that stays inside the data.
    func wellFormed(_ nals: Data) -> Bool {
        let b = [UInt8](nals)
        var offset = 0
        while offset < b.count {
            guard offset + 4 <= b.count else { return false }
            let length = Int(b[offset]) << 24 | Int(b[offset + 1]) << 16 | Int(b[offset + 2]) << 8 | Int(b[offset + 3])
            offset += 4 + length
        }
        return offset == b.count && !b.isEmpty
    }

    func run(_ codec: DesktopCodec) async throws -> (DesktopEncoder, Output) {
        let out = Output()
        let encoder = try DesktopEncoder(
            preferred: codec, width: 320, height: 192, fps: 30, bitrate: 1_000_000,
            onFormat: { f in out.formats.withLock { $0.append(f) } },
            onFrame: { k, t, n in out.frames.withLock { $0.append((k, t, n)) } })
        for i in 0..<4 {
            if i == 2 { encoder.forceKeyframe() }
            encoder.encode(try buffer(width: 320, height: 192, luma: UInt8(16 + i * 40)), captureUs: UInt64(1_000 + i))
        }
        encoder.invalidate()
        return (encoder, out)
    }

    @Test func encodesFormatAndFrames() async throws {
        for wanted in [DesktopCodec.hevc, .h264] {
            let (encoder, out) = try await run(wanted)
            #expect(encoder.codec == wanted)
            let frames = out.frames.withLock { $0 }
            let formats = out.formats.withLock { $0 }
            #expect(frames.count == 4)
            #expect(frames.first?.0 == true)
            #expect(frames.map(\.1) == [1_000, 1_001, 1_002, 1_003])
            #expect(frames.allSatisfy { wellFormed($0.2) })
            // Two keyframes (first and forced) with the same parameter sets: one format packet.
            #expect(frames.filter(\.0).count == 2)
            #expect(formats.count == 1)
            let format = try #require(formats.first)
            #expect(format.first == encoder.codec.rawValue)
            #expect(Int(format[1]) << 8 | Int(format[2]) == 320)
            #expect(Int(format[3]) << 8 | Int(format[4]) == 192)
            #expect(Int(format[5]) == (encoder.codec == .hevc ? 3 : 2))
        }
    }
}
