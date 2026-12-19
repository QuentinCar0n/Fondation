import Foundation
import Testing

@testable import FondationComputerMessages

/// Fixtures made by `NSArchiver` (typedstream, the format Messages writes). Only the tests
/// archive; the decoder never unarchives.
func blob(_ s: String, mutable: Bool = false) -> Data {
    let value: NSAttributedString =
        mutable ? NSMutableAttributedString(string: s) : NSAttributedString(string: s)
    return NSArchiver.archivedData(withRootObject: value)
}

/// Small deterministic generator, so a failing fuzz case can be replayed.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct AttributedBodyDecoderTests {
    @Test func shortAscii() {
        #expect(AttributedBodyDecoder.text(from: blob("Open TextEdit")) == "Open TextEdit")
    }

    @Test func accentsAndEmoji() {
        #expect(AttributedBodyDecoder.text(from: blob("Crée la note 😀")) == "Crée la note 😀")
    }

    @Test func twoByteLength() {
        let s = String(repeating: "a", count: 300)
        #expect(AttributedBodyDecoder.text(from: blob(s)) == s)
    }

    @Test func fourByteLength() {
        let s = String(repeating: "b", count: 70_000)
        #expect(AttributedBodyDecoder.text(from: blob(s)) == s)
    }

    @Test func mutableString() {
        #expect(AttributedBodyDecoder.text(from: blob("x", mutable: true)) == "x")
    }

    /// The text itself may spell a class name: the first occurrence (the real class) wins.
    @Test func classNameInsideTextIsHarmless() {
        let s = "NSString + NSMutableString"
        #expect(AttributedBodyDecoder.text(from: blob(s)) == s)
    }

    @Test func garbageAndTruncated() {
        #expect(AttributedBodyDecoder.text(from: Data([0, 1, 2])) == nil)
        #expect(AttributedBodyDecoder.text(from: Data()) == nil)
        #expect(AttributedBodyDecoder.text(from: blob("hello world").prefix(30)) == nil)
    }

    /// Every prefix of real blobs (one, two and four byte lengths): never a trap, and a
    /// prefix that stops inside the text never decodes to a wrong string.
    @Test func everyPrefixIsSafe() {
        for s in ["hello world", String(repeating: "é", count: 200), String(repeating: "z", count: 70_000)] {
            let full = [UInt8](blob(s))
            // Long blobs: a stride keeps the test fast while crossing every field.
            let step = full.count > 4096 ? 97 : 1
            for n in stride(from: 0, to: full.count, by: step) {
                let out = AttributedBodyDecoder.text(from: Data(full[0..<n]))
                #expect(out == nil || out == s)
            }
        }
    }

    /// Length tags pointing past the end, at the very end, and the largest lengths.
    @Test func hostileLengths() {
        let head = Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2B]
        let cases: [[UInt8]] = [
            head,
            head + [0x81],
            head + [0x81, 0xFF],
            head + [0x81, 0xFF, 0xFF],
            head + [0x81, 0xFF, 0xFF, 0x41],
            head + [0x82],
            head + [0x82, 0xFF, 0xFF, 0xFF],
            head + [0x82, 0xFF, 0xFF, 0xFF, 0xFF],
            head + [0x82, 0xFF, 0xFF, 0xFF, 0xFF, 0x41, 0x42],
            head + [0x82, 0x00, 0x00, 0x00, 0x80, 0x41],
            head + [0x7F, 0x41],
            head + [0x83, 0x41],
            head + [0xFF, 0x41],
            head + [0x00],
            head + [0x02, 0xC3],
            head + [0x02, 0xFF, 0xFE],
            Array("NSMutableString".utf8) + [0x2B, 0x81],
            Array("NSString".utf8),
            [0x2B, 0x05] + Array("NSString".utf8),
        ]
        for bytes in cases {
            #expect(AttributedBodyDecoder.text(from: Data(bytes)) == nil, "\(bytes)")
        }
        // A sane two byte length still works right at the end of the buffer.
        #expect(AttributedBodyDecoder.text(from: Data(head + [0x81, 0x01, 0x00, 0x41])) == "A")
        #expect(AttributedBodyDecoder.text(from: Data(head + [0x82, 0x01, 0, 0, 0, 0x42])) == "B")
    }

    /// Random buffers and random mutations of real blobs: the decoder only returns.
    @Test func fuzzNeverTraps() {
        var rng = SplitMix64(state: 0xF0DA_7104)
        let seeds = [blob("Open TextEdit"), blob(String(repeating: "a", count: 300)), blob("😀 ok")]
            .map { [UInt8]($0) }
        for _ in 0..<20_000 {
            var bytes: [UInt8]
            if Bool.random(using: &rng) {
                let count = Int.random(in: 0..<96, using: &rng)
                bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &rng) }
                // Plant a class name and a tag now and then so the length paths are reached.
                if Bool.random(using: &rng) {
                    let at = Int.random(in: 0...bytes.count, using: &rng)
                    let tag: [UInt8] = [[0x81], [0x82], [0x7F], []].randomElement(using: &rng)!
                    bytes.insert(contentsOf: Array("NSString".utf8) + [0x2B] + tag, at: at)
                }
            } else {
                bytes = seeds.randomElement(using: &rng)!
                for _ in 0..<Int.random(in: 1...4, using: &rng) {
                    switch Int.random(in: 0..<3, using: &rng) {
                    case 0:
                        bytes = Array(bytes.prefix(Int.random(in: 0...bytes.count, using: &rng)))
                    case 1 where !bytes.isEmpty:
                        bytes[Int.random(in: 0..<bytes.count, using: &rng)] = [0x81, 0x82, 0xFF, 0x2B]
                            .randomElement(using: &rng)!
                    default:
                        if !bytes.isEmpty {
                            bytes[Int.random(in: 0..<bytes.count, using: &rng)] = UInt8.random(
                                in: 0...255, using: &rng)
                        }
                    }
                }
            }
            if let text = AttributedBodyDecoder.text(from: Data(bytes)) {
                #expect(!text.isEmpty)
            }
        }
    }

    /// A slice of a bigger `Data` (non zero start index) decodes like a fresh buffer.
    @Test func dataSliceIsHandled() {
        let padded = Data([9, 9, 9]) + blob("slice")
        #expect(AttributedBodyDecoder.text(from: padded.dropFirst(3)) == "slice")
    }
}
