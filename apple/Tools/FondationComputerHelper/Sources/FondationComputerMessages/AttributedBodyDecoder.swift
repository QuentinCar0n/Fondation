import Foundation

/// Reads the plain text out of `message.attributedBody` (a typedstream archive of an
/// `NSAttributedString`, written by Messages).
///
/// The bytes come from a third party (anyone can send an iMessage), so they are never handed
/// to `NSUnarchiver` or `NSKeyedUnarchiver`, which would instantiate classes chosen by those
/// bytes (plan decision 5). This is a plain byte reader:
///
/// 1. find the class name `NSString` (or `NSMutableString`);
/// 2. then the byte `0x2B` (`+`, the typedstream tag of the C string that follows);
/// 3. then the length: one byte below `0x80`, or `0x81` + UInt16 little endian, or `0x82` +
///    UInt32 little endian;
/// 4. then that many bytes, which must be valid UTF-8.
///
/// Every index is checked against the buffer before it is read: truncated input, huge
/// lengths or a length tag at the very end give `nil`, never a trap.
public enum AttributedBodyDecoder {
    /// Distance searched after the class name for the `0x2B` tag. Messages writes it within a
    /// handful of bytes (`01 94 84 01 2B`).
    static let tagWindow = 16
    /// At most this many class name occurrences are tried (a broken first one may be followed
    /// by a good one).
    static let maxCandidates = 8

    private static let classNames: [[UInt8]] = [Array("NSString".utf8), Array("NSMutableString".utf8)]

    public static func text(from data: Data) -> String? {
        let bytes = [UInt8](data)
        var candidates: [Int] = []
        for name in classNames {
            candidates.append(contentsOf: occurrences(of: name, in: bytes).map { $0 + name.count })
        }
        candidates.sort()
        for start in candidates.prefix(maxCandidates) {
            if let text = decodeString(bytes, after: start) {
                return text
            }
        }
        return nil
    }

    /// Decodes the string whose class name ends at `start`.
    static func decodeString(_ bytes: [UInt8], after start: Int) -> String? {
        guard start >= 0, start < bytes.count else { return nil }
        let windowEnd = min(bytes.count, start + tagWindow)
        guard let tag = bytes[start..<windowEnd].firstIndex(of: 0x2B) else { return nil }
        var i = tag + 1
        guard i < bytes.count else { return nil }
        let length: Int
        switch bytes[i] {
        case 0x81:
            guard i + 2 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8
            i += 3
        case 0x82:
            guard i + 4 < bytes.count else { return nil }
            length =
                Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3]) << 16
                | Int(bytes[i + 4]) << 24
            i += 5
        case let b where b < 0x80:
            length = Int(b)
            i += 1
        default:
            return nil
        }
        // `length` is at most UInt32.max, so `i + length` cannot overflow an Int on 64 bits;
        // compare by subtraction all the same.
        guard length > 0, length <= bytes.count - i else { return nil }
        return String(validating: bytes[i..<(i + length)], as: UTF8.self)
    }

    /// Start offsets of `needle` in `haystack`.
    static func occurrences(of needle: [UInt8], in haystack: [UInt8]) -> [Int] {
        guard !needle.isEmpty, haystack.count >= needle.count else { return [] }
        var found: [Int] = []
        let last = haystack.count - needle.count
        var i = 0
        while i <= last {
            if haystack[i] == needle[0] {
                var match = true
                for j in 1..<needle.count where haystack[i + j] != needle[j] {
                    match = false
                    break
                }
                if match { found.append(i) }
            }
            i += 1
        }
        return found
    }
}
