// Left out of Vitals Lite (APPSTORE): SMC and IOHIDEventSystemClient are private APIs (guideline 2.5.1).
#if !APPSTORE

import Foundation
import IOKit
import VitalsCore

/// Mirror of the C `SMCKeyData_t` used by the AppleSMC user client (80 bytes).
/// keyInfo is flattened with explicit padding because Swift packs a following field into a
/// nested struct's tail padding, which C does not.
struct SMCKeyData {
    struct KeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
        var pad: (UInt8, UInt8, UInt8) = (0, 0, 0)
    }
    typealias Bytes32 = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                         UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                         UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                         UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)

    var key: UInt32 = 0
    /// major, minor, build, reserved, release (UInt16).
    var vers: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
    /// version, length, cpuPLimit, gpuPLimit, memPLimit.
    var pLimitData: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
    var keyInfo = KeyInfo()
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: Bytes32 = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                          0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

/// Read-only client for the AppleSMC user client (private, undocumented interface).
public final class SMC {
    // Only touched on the engine queue (or a single test thread).
    static let handleYPCEvent: UInt32 = 2
    static let cmdReadKey: UInt8 = 5
    static let cmdKeyFromIndex: UInt8 = 8
    static let cmdKeyInfo: UInt8 = 9

    public struct KeyInfo: Sendable, Equatable {
        public var type: String
        public var size: UInt32
    }

    private var connection: io_connect_t = 0
    private var infoCache: [UInt32: KeyInfo] = [:]

    public init() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw SamplerError.unsupported }
        defer { IOObjectRelease(service) }
        let kr = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard kr == KERN_SUCCESS else {
            throw SamplerError.readFailed("IOServiceOpen AppleSMC: \(kr)")
        }
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    public func keyCount() throws -> Int {
        Int(try double("#KEY"))
    }

    public func key(at index: Int) throws -> String {
        var input = SMCKeyData()
        input.data8 = Self.cmdKeyFromIndex
        input.data32 = UInt32(index)
        return Self.string(try call(&input).key)
    }

    public func info(_ key: String) throws -> KeyInfo {
        let code = Self.fourCC(key)
        if let cached = infoCache[code] { return cached }
        var input = SMCKeyData()
        input.key = code
        input.data8 = Self.cmdKeyInfo
        let out = try call(&input)
        let info = KeyInfo(type: Self.string(out.keyInfo.dataType), size: out.keyInfo.dataSize)
        infoCache[code] = info
        return info
    }

    public func read(_ key: String) throws -> (type: String, bytes: [UInt8]) {
        let info = try info(key)
        var input = SMCKeyData()
        input.key = Self.fourCC(key)
        input.keyInfo.dataSize = info.size
        input.data8 = Self.cmdReadKey
        var out = try call(&input)
        let count = Int(min(info.size, 32))
        let bytes = withUnsafeBytes(of: &out.bytes) { Array($0.prefix(count)) }
        return (info.type, bytes)
    }

    public func double(_ key: String) throws -> Double {
        let (type, bytes) = try read(key)
        guard let v = Self.decode(type: type, bytes: bytes) else {
            throw SamplerError.readFailed("SMC \(key): undecodable type \(type)")
        }
        return v
    }

    private func call(_ input: inout SMCKeyData) throws -> SMCKeyData {
        var output = SMCKeyData()
        var outSize = MemoryLayout<SMCKeyData>.stride
        let kr = IOConnectCallStructMethod(connection, Self.handleYPCEvent, &input,
                                           MemoryLayout<SMCKeyData>.stride, &output, &outSize)
        guard kr == KERN_SUCCESS else { throw SamplerError.readFailed("SMC call: \(kr)") }
        guard output.result == 0 else {
            throw SamplerError.readFailed("SMC \(Self.string(input.key)): result \(output.result)")
        }
        return output
    }

    // MARK: Pure helpers

    static func fourCC(_ s: String) -> UInt32 {
        s.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    static func string(_ code: UInt32) -> String {
        let chars = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
        return String(decoding: chars, as: UTF8.self)
    }

    /// Decodes the SMC numeric types Vitals uses; nil for anything else or short data.
    static func decode(type: String, bytes b: [UInt8]) -> Double? {
        func be(_ n: Int) -> UInt64? {
            guard b.count >= n else { return nil }
            return b.prefix(n).reduce(0) { $0 << 8 | UInt64($1) }
        }
        switch type {
        case "flt ":
            guard b.count >= 4 else { return nil }
            let raw = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            return Double(Float(bitPattern: raw))
        case "sp78":
            guard let v = be(2) else { return nil }
            return Double(Int16(bitPattern: UInt16(v))) / 256
        case "fpe2":
            guard let v = be(2) else { return nil }
            return Double(v) / 4
        case "ui8 ": return be(1).map { Double($0) }
        case "ui16": return be(2).map { Double($0) }
        case "ui32": return be(4).map { Double($0) }
        default: return nil
        }
    }
}

#endif // !APPSTORE
