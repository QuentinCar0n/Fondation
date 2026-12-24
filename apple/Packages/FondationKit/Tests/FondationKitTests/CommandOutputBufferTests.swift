import XCTest
@testable import FondationKit

/// Live command output kept by the store: bounded, decoded across chunk boundaries, coalesced.
final class CommandOutputBufferTests: XCTestCase {
    private func published(_ buffer: inout CommandOutputBuffer, _ outputs: inout [String: String]) -> Bool {
        buffer.flush(into: &outputs)
    }

    func testChunksAreHeldUntilTheFlushThenPublishedTogether() {
        var buffer = CommandOutputBuffer()
        var outputs: [String: String] = [:]
        XCTAssertFalse(buffer.hasPending)
        buffer.append(Array("one\n".utf8), to: "a")
        buffer.append(Array("two\n".utf8), to: "a")
        buffer.append(Array("other\n".utf8), to: "b")
        XCTAssertTrue(buffer.hasPending)
        XCTAssertTrue(outputs.isEmpty)
        XCTAssertTrue(published(&buffer, &outputs))
        XCTAssertEqual(outputs, ["a": "one\ntwo\n", "b": "other\n"])
        XCTAssertFalse(buffer.hasPending)
        // Nothing new: the observed property is not written again.
        XCTAssertFalse(published(&buffer, &outputs))
        buffer.append(Array("three\n".utf8), to: "a")
        XCTAssertTrue(published(&buffer, &outputs))
        XCTAssertEqual(outputs["a"], "one\ntwo\nthree\n")
    }

    func testFourByteEmojiSplitAtEveryPositionAcrossTwoChunks() {
        let text = "ok 🚀 done\n"
        let bytes = Array(text.utf8)
        let emojiStart = Array("ok ".utf8).count
        for cut in 0...bytes.count {
            var buffer = CommandOutputBuffer()
            var outputs: [String: String] = [:]
            buffer.append(Array(bytes[..<cut]), to: "c")
            // A flush between the two halves must not publish half a character.
            _ = published(&buffer, &outputs)
            XCTAssertFalse((outputs["c"] ?? "").contains("\u{FFFD}"), "cut at \(cut)")
            if cut > emojiStart && cut < emojiStart + 4 {
                XCTAssertEqual(outputs["c"], "ok ", "cut at \(cut)")
            }
            buffer.append(Array(bytes[cut...]), to: "c")
            _ = published(&buffer, &outputs)
            XCTAssertEqual(outputs["c"], text, "cut at \(cut)")
        }
    }

    func testCharactersSurviveOneByteChunks() {
        let text = "é€🚀 naïve 日本語\n"
        var buffer = CommandOutputBuffer()
        var outputs: [String: String] = [:]
        for byte in text.utf8 { buffer.append([byte], to: "c") }
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs["c"], text)
    }

    func testSplitCharactersOfTwoCommandsDoNotMix() {
        let rocket = Array("🚀".utf8)
        var buffer = CommandOutputBuffer()
        var outputs: [String: String] = [:]
        buffer.append(Array(rocket[..<2]), to: "a")
        buffer.append(Array("b".utf8), to: "b")
        buffer.append(Array(rocket[2...]), to: "a")
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs, ["a": "🚀", "b": "b"])
    }

    func testInvalidBytesAreReplacedNeverDropped() {
        var buffer = CommandOutputBuffer()
        var outputs: [String: String] = [:]
        buffer.append([0x61, 0xFF, 0x62, 0x0A], to: "c")
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs["c"], "a\u{FFFD}b\n")
    }

    func testFinishPublishesATruncatedCharacterInsteadOfLosingIt() {
        var buffer = CommandOutputBuffer()
        var outputs: [String: String] = [:]
        buffer.append(Array("end".utf8) + Array("🚀".utf8).prefix(2), to: "c")
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs["c"], "end")
        buffer.finish("c")
        XCTAssertTrue(buffer.hasPending)
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs["c"]?.hasPrefix("end"), true)
        XCTAssertEqual(outputs["c"]?.contains("\u{FFFD}"), true)
        // Nothing left to finish.
        buffer.finish("c")
        XCTAssertFalse(buffer.hasPending)
    }

    func testIncompleteSuffixLength() {
        let rocket = Array("🚀".utf8)
        XCTAssertEqual(CommandOutputBuffer.incompleteSuffixLength([]), 0)
        XCTAssertEqual(CommandOutputBuffer.incompleteSuffixLength(Array("abc".utf8)), 0)
        XCTAssertEqual(CommandOutputBuffer.incompleteSuffixLength(rocket), 0)
        for n in 1...3 {
            XCTAssertEqual(CommandOutputBuffer.incompleteSuffixLength(Array(rocket[..<n])), n)
        }
        XCTAssertEqual(CommandOutputBuffer.incompleteSuffixLength(Array("é".utf8.prefix(1))), 1)
        XCTAssertEqual(CommandOutputBuffer.incompleteSuffixLength(Array("€".utf8.prefix(2))), 2)
        // Continuation bytes with no lead byte are not waited for.
        XCTAssertEqual(CommandOutputBuffer.incompleteSuffixLength([0x80, 0x80, 0x80, 0x80, 0x80]), 0)
    }

    func testOutputLargerThanTheCapKeepsOnlyItsTailFromALineStart() {
        var buffer = CommandOutputBuffer(maxBytes: 1024, maxCommands: 8)
        var outputs: [String: String] = [:]
        var all = ""
        for i in 0..<2000 {
            let line = "line \(i) of a chatty build\n"
            all += line
            buffer.append(Array(line.utf8), to: "c")
            if i % 50 == 0 { _ = published(&buffer, &outputs) }
            XCTAssertLessThanOrEqual((outputs["c"] ?? "").utf8.count, 1024)
        }
        _ = published(&buffer, &outputs)
        let kept = try! XCTUnwrap(outputs["c"])
        XCTAssertLessThanOrEqual(kept.utf8.count, 1024)
        XCTAssertGreaterThan(kept.utf8.count, 1024 - 64)
        XCTAssertTrue(all.hasSuffix(kept))
        XCTAssertTrue(kept.hasPrefix("line "))
        XCTAssertTrue(kept.hasSuffix("line 1999 of a chatty build\n"))
    }

    func testOneChunkLargerThanTheCap() {
        var buffer = CommandOutputBuffer(maxBytes: 100, maxCommands: 8)
        var outputs: [String: String] = ["c": "published before\n"]
        let big = String(repeating: "x", count: 5000) + "\ntail line\n"
        buffer.append(Array("published before\n".utf8), to: "c")
        buffer.append(Array(big.utf8), to: "c")
        _ = published(&buffer, &outputs)
        let kept = try! XCTUnwrap(outputs["c"])
        XCTAssertLessThanOrEqual(kept.utf8.count, 100)
        XCTAssertTrue(big.hasSuffix(kept))
        XCTAssertTrue(kept.hasSuffix("tail line\n"))
    }

    func testTailNeverCutsInsideACharacter() {
        let text = String(repeating: "🚀", count: 100)
        for cap in 1...40 {
            let kept = CommandOutputBuffer.tail(text, maxBytes: cap)
            XCTAssertLessThanOrEqual(kept.utf8.count, cap)
            XCTAssertEqual(kept.utf8.count % 4, 0, "cap \(cap)")
            XCTAssertFalse(kept.contains("\u{FFFD}"))
            XCTAssertEqual(kept, String(repeating: "🚀", count: cap / 4))
        }
        XCTAssertEqual(CommandOutputBuffer.tail("short", maxBytes: 100), "short")
        // Already on a line start: the first kept line is not thrown away.
        XCTAssertEqual(CommandOutputBuffer.tail("aaaa\nbbbb\ncccc\n", maxBytes: 10), "bbbb\ncccc\n")
        // A line break far from the cut is not worth losing most of the tail.
        let long = String(repeating: "y", count: 90) + "\nz"
        XCTAssertEqual(CommandOutputBuffer.tail("0123456789" + long, maxBytes: 92).utf8.count, 92)
    }

    func testMoreCommandsThanTheBoundEvictsTheLeastRecentlyWritten() {
        var buffer = CommandOutputBuffer(maxBytes: 1024, maxCommands: 4)
        var outputs: [String: String] = [:]
        for i in 0..<4 {
            buffer.append(Array("out \(i)\n".utf8), to: "cmd\(i)")
            _ = published(&buffer, &outputs)
        }
        XCTAssertEqual(outputs.count, 4)
        // Writing to cmd0 again makes cmd1 the oldest.
        buffer.append(Array("more\n".utf8), to: "cmd0")
        buffer.append(Array("new\n".utf8), to: "cmd4")
        XCTAssertTrue(published(&buffer, &outputs))
        XCTAssertEqual(Set(outputs.keys), ["cmd0", "cmd2", "cmd3", "cmd4"])
        XCTAssertEqual(outputs["cmd0"], "out 0\nmore\n")

        for i in 5..<500 {
            buffer.append(Array("out \(i)\n".utf8), to: "cmd\(i)")
            if i % 7 == 0 { _ = published(&buffer, &outputs) }
        }
        _ = published(&buffer, &outputs)
        XCTAssertEqual(Set(outputs.keys), ["cmd496", "cmd497", "cmd498", "cmd499"])
    }

    func testAnEvictedCommandStartsAgainFromNothing() {
        var buffer = CommandOutputBuffer(maxBytes: 1024, maxCommands: 1)
        var outputs: [String: String] = [:]
        buffer.append(Array("🚀".utf8.prefix(3)), to: "a")
        buffer.append(Array("b\n".utf8), to: "b")
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs, ["b": "b\n"])
        // The half character of the evicted command is gone with it.
        buffer.append(Array("a\n".utf8), to: "a")
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs, ["a": "a\n"])
    }

    func testAFetchedCopyReplacesWhatWasShownAndIsCappedToo() {
        var buffer = CommandOutputBuffer(maxBytes: 64, maxCommands: 8)
        var outputs: [String: String] = [:]
        buffer.append(Array("live part\n".utf8), to: "c")
        _ = published(&buffer, &outputs)
        buffer.set("full output\n", for: "c")
        XCTAssertTrue(buffer.hasPending)
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs["c"], "full output\n")
        // Chunks after the fetch extend it.
        buffer.append(Array("next\n".utf8), to: "c")
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs["c"], "full output\nnext\n")
        buffer.set(String(repeating: "0123456789\n", count: 100), for: "c")
        _ = published(&buffer, &outputs)
        XCTAssertLessThanOrEqual(outputs["c"]?.utf8.count ?? .max, 64)
        // "Output is no longer available": an empty entry, not a missing one.
        buffer.set("", for: "gone")
        XCTAssertTrue(published(&buffer, &outputs))
        XCTAssertEqual(outputs["gone"], "")
    }

    func testAHoleInTheOutputIsSeen() {
        var buffer = CommandOutputBuffer()
        var outputs: [String: String] = [:]
        XCTAssertTrue(buffer.append(Array("1\n".utf8), to: "c", seq: 2))
        XCTAssertTrue(buffer.append(Array("2\n".utf8), to: "c", seq: 4))
        // Two lines were printed while the connection was cut.
        XCTAssertFalse(buffer.append(Array("5\n".utf8), to: "c", seq: 10))
        // The first chunk seen of a command that already ran for a while.
        XCTAssertFalse(buffer.append(Array("9\n".utf8), to: "late", seq: 20))
        _ = published(&buffer, &outputs)
        // The copy fills the hole; a chunk it already holds is not shown twice.
        buffer.beginFetch("c")
        XCTAssertTrue(buffer.append(Array("6\n".utf8), to: "c", seq: 12))
        XCTAssertTrue(buffer.append(Array("7\n".utf8), to: "c", seq: 14))
        buffer.set("1\n2\n3\n4\n5\n6\n", bytes: 12, for: "c")
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs["c"], "1\n2\n3\n4\n5\n6\n7\n")
        XCTAssertTrue(buffer.append(Array("7\n".utf8), to: "c", seq: 14))
        XCTAssertTrue(buffer.append(Array("8\n".utf8), to: "c", seq: 16))
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs["c"], "1\n2\n3\n4\n5\n6\n7\n8\n")
    }

    func testAnOutputThatLostItsBeginningSaysSo() {
        var buffer = CommandOutputBuffer(maxBytes: 16, maxCommands: 8)
        var outputs: [String: String] = [:]
        buffer.append(Array("short\n".utf8), to: "c")
        _ = published(&buffer, &outputs)
        XCTAssertTrue(buffer.cut.isEmpty)
        buffer.append(Array("0123456789\n0123456789\n".utf8), to: "c")
        _ = published(&buffer, &outputs)
        XCTAssertEqual(buffer.cut, ["c"])
        buffer.set("whole\n", for: "c")
        XCTAssertTrue(buffer.cut.isEmpty)
    }

    func testRemoveAllForgetsPendingOutput() {
        var buffer = CommandOutputBuffer()
        var outputs: [String: String] = [:]
        buffer.append(Array("x".utf8) + Array("🚀".utf8).prefix(1), to: "c")
        buffer.removeAll()
        XCTAssertFalse(buffer.hasPending)
        XCTAssertFalse(published(&buffer, &outputs))
        buffer.append(Array("y".utf8), to: "c")
        _ = published(&buffer, &outputs)
        XCTAssertEqual(outputs, ["c": "y"])
    }

    func testDefaultsAreTheNamedConstants() {
        let buffer = CommandOutputBuffer()
        XCTAssertEqual(buffer.maxBytes, CommandOutputBuffer.maxBytesPerCommand)
        XCTAssertEqual(buffer.maxCommands, CommandOutputBuffer.maxRetainedCommands)
        XCTAssertEqual(CommandOutputBuffer.maxBytesPerCommand, 256 * 1024)
        XCTAssertEqual(CommandOutputBuffer.flushInterval, .milliseconds(100))
    }
}
