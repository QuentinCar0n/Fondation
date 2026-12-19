import CoreGraphics
import Foundation

// Remote desktop, helper to daemon (spec 2026-12-16 section 5.1): binary frames
// `[u8 kind][u32 big endian length][payload]` on `desktop.sock`. The layout extends the H.264
// packets of `crates/fondation-remote/src/simstream.swift` with a codec byte in the format.

/// Kind byte of a helper to daemon frame.
public enum DesktopPacketKind: UInt8, Sendable, Equatable {
    case format = 1
    case frame = 2
    case log = 3
    case cursor = 4
    case clipboard = 5
    case event = 6
}

/// Codec of the video stream, as the `codec` byte of the format packet and the `codec` field of
/// `start` (`hevc` or `h264`).
public enum DesktopCodec: UInt8, Sendable, Equatable {
    case h264 = 1
    case hevc = 2

    public init?(name: String) {
        switch name.lowercased() {
        case "hevc", "h265": self = .hevc
        case "h264", "avc": self = .h264
        default: return nil
        }
    }

    public var name: String { self == .hevc ? "hevc" : "h264" }
}

/// Builders of the binary packets. Pure, so the layout is unit tested.
public enum DesktopPackets {
    /// Cursor payload (kind 4): x and y as u16 big endian, 0 to 65535 for 0 to 1 over `display`
    /// (global coordinates, top left origin, as `CGDisplayBounds`). `nil` when the cursor is on
    /// another display: the viewer keeps its last position.
    public static func cursorPayload(location p: CGPoint, display: CGRect) -> Data? {
        guard display.width > 0, display.height > 0, display.contains(p) else { return nil }
        func q(_ v: Double) -> UInt16 { UInt16(min(max(v, 0), 1) * 65535 + 0.5) }
        let x = q((p.x - display.minX) / display.width), y = q((p.y - display.minY) / display.height)
        return Data([UInt8(x >> 8), UInt8(x & 0xFF), UInt8(y >> 8), UInt8(y & 0xFF)])
    }

    /// Bit 0 of the frame flags.
    public static let keyframeFlag: UInt8 = 1
    /// The 5 byte header: kind and big endian payload length.
    public static let headerSize = 5

    /// `[kind][u32 BE len][payload]`.
    public static func frame(_ kind: DesktopPacketKind, _ payload: Data) -> Data {
        var out = Data(capacity: headerSize + payload.count)
        out.append(kind.rawValue)
        appendBE32(&out, UInt32(truncatingIfNeeded: payload.count))
        out.append(payload)
        return out
    }

    /// Kind 1 payload: u8 codec, u16 width, u16 height, u8 count, then count x (u16 length,
    /// parameter set). HEVC gives VPS, SPS, PPS; H.264 gives SPS, PPS. `nil` when a value does
    /// not fit its field (more than 255 sets, a set above 65535 bytes, a size above 65535).
    public static func formatPayload(
        codec: DesktopCodec, width: Int, height: Int, parameterSets: [Data]
    ) -> Data? {
        guard (0...0xFFFF).contains(width), (0...0xFFFF).contains(height),
            parameterSets.count <= 0xFF,
            parameterSets.allSatisfy({ $0.count <= 0xFFFF })
        else { return nil }
        var out = Data()
        out.append(codec.rawValue)
        appendBE16(&out, UInt16(width))
        appendBE16(&out, UInt16(height))
        out.append(UInt8(parameterSets.count))
        for set in parameterSets {
            appendBE16(&out, UInt16(set.count))
            out.append(set)
        }
        return out
    }

    /// Kind 2 payload: u8 flags (bit 0 keyframe), u64 BE capture time in microseconds, then
    /// the NAL units each prefixed by a 4 byte big endian length (`nals` already is).
    public static func framePayload(keyframe: Bool, captureUs: UInt64, nals: Data) -> Data {
        var out = Data(capacity: 9 + nals.count)
        out.append(keyframe ? keyframeFlag : 0)
        appendBE64(&out, captureUs)
        out.append(nals)
        return out
    }

    /// NAL units with `headerLength` byte big endian length prefixes (1, 2 or 4, as the format
    /// description's `nalUnitHeaderLength` says) rewritten with 4 byte prefixes. VideoToolbox
    /// gives 4 already, in which case the input is returned after a bounds check. `nil` when a
    /// length runs past the end of the data or `headerLength` is not 1, 2 or 4.
    public static func fourByteLengthPrefixed(_ data: Data, headerLength: Int) -> Data? {
        guard [1, 2, 4].contains(headerLength) else { return nil }
        let bytes = [UInt8](data)
        var out = Data(capacity: data.count + (headerLength == 4 ? 0 : 64))
        var offset = 0
        while offset < bytes.count {
            guard offset + headerLength <= bytes.count else { return nil }
            var length = 0
            for i in 0..<headerLength { length = length << 8 | Int(bytes[offset + i]) }
            offset += headerLength
            guard length <= bytes.count - offset else { return nil }
            if headerLength != 4 {
                appendBE32(&out, UInt32(length))
                out.append(contentsOf: bytes[offset..<offset + length])
            }
            offset += length
        }
        return headerLength == 4 ? data : out
    }

    static func appendBE16(_ out: inout Data, _ v: UInt16) {
        out.append(UInt8(v >> 8))
        out.append(UInt8(v & 0xFF))
    }

    static func appendBE32(_ out: inout Data, _ v: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { out.append(UInt8((v >> UInt32(shift)) & 0xFF)) }
    }

    static func appendBE64(_ out: inout Data, _ v: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((v >> UInt64(shift)) & 0xFF)) }
    }
}

/// Splits a byte stream into `(kind, payload)` frames. Used by the tests (a fake daemon) and
/// usable by any reader of `desktop.sock`.
public struct DesktopPacketReader: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    /// Appends `bytes` and returns every complete frame, in order, with its raw kind byte.
    public mutating func push(_ bytes: Data) -> [(kind: UInt8, payload: Data)] {
        buffer.append(contentsOf: bytes)
        var out: [(kind: UInt8, payload: Data)] = []
        var offset = 0
        while buffer.count - offset >= DesktopPackets.headerSize {
            let length =
                Int(buffer[offset + 1]) << 24 | Int(buffer[offset + 2]) << 16
                | Int(buffer[offset + 3]) << 8 | Int(buffer[offset + 4])
            guard buffer.count - offset - DesktopPackets.headerSize >= length else { break }
            let start = offset + DesktopPackets.headerSize
            out.append((buffer[offset], Data(buffer[start..<start + length])))
            offset = start + length
        }
        if offset > 0 { buffer.removeFirst(offset) }
        return out
    }
}
