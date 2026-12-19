import Foundation
import Testing
@testable import FondationKit

/// Incremental Markdown of a streaming reply (`MarkdownIncrementalParse`): at every snapshot, for many ways
/// to cut real replies into chunks, the blocks equal a full parse of the same text, and the full parse equals
/// the parser as it was before it was split into lines (`referenceParseForTests`).
@MainActor
struct MarkdownIncrementalTests {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Replies like the agents write: headings, nested lists, fences with blank lines, tables, math, quotes.
    static let samples: [String] = [
        """
        Here is the plan. First **read** the `store`, then fix it.

        1. Measure the stream.
           - with the probe
           - and `sample`
        2. Parse only the tail.
          continued line of item two
        3. Done.

        ```rust
        fn main() {

            let x = vec![1, 2, 3];
        }
        ```
        | Col | Left | Right |
        |:--|:-:|--:|
        | a | b | c |
        | d | e |
        After the table, a paragraph
        that wraps.

        $$
        E = mc^2
        \\int_0^1 x dx
        $$
        $$a^2 + b^2 = c^2$$

        > Quoted line
        > > nested quote
        > back

        - [ ] todo
        - [x] done
          - nested bullet
        * star bullet
        ![diagram](https://example.com/d.png)
        ### Heading three
        ::not-a-template
        | not | a table
        last line without newline
        """,
        "Line one\r\nLine two\r\n\r\n- a\r\n- b\r\n```\r\ncode\r\n```\r\n",
        "```swift\nlet open = true\n// fence never closed",
        "Résumé 🚀 ünïcödé\n\n| 表 | 列 |\n|---|---|\n| 一 | 二 |\n\n> 引用 ✅\n\n```mermaid\ngraph TD; A-->B\n```\n",
        "",
        "\n\n\n",
    ]

    static func realReplies() throws -> [String] {
        let reply = try String(contentsOf: repo.appendingPathComponent("scripts/perf/stream_reply.md"), encoding: .utf8)
        return [reply] + samples
    }

    /// Prefixes of `text`, each `step(i)` UTF-8 bytes longer than the last, cut at a character boundary.
    static func snapshots(_ text: String, step: (Int) -> Int) -> [String] {
        let bounds = Array(text.indices) + [text.endIndex]
        let offsets = bounds.map { text.utf8.distance(from: text.startIndex, to: $0) }
        var out: [String] = []
        var bytes = 0, k = 0, i = 0
        let total = text.utf8.count
        while bytes < total {
            bytes = min(total, bytes + max(1, step(i)))
            i += 1
            while k + 1 < offsets.count, offsets[k + 1] <= bytes { k += 1 }
            out.append(String(text[..<bounds[k]]))
        }
        if out.last != text { out.append(text) }
        return out
    }

    @Test func fullParseIsUnchanged() throws {
        for text in try Self.realReplies() {
            #expect(MarkdownView.parse(text) == MarkdownView.referenceParseForTests(text))
        }
    }

    @Test func incrementalEqualsFullParseForManyChunkSplits() throws {
        var seeded = SplitMix(seed: 0x5EED)
        for text in try Self.realReplies() {
            let fine: [(Int) -> Int] = text.utf8.count < 3_000 ? [{ _ in 1 }] : []
            let steps: [(Int) -> Int] = fine + [{ _ in 3 }, { _ in 7 }, { _ in 16 }, { _ in 61 }, { _ in 257 },
                                         { i in [1, 40, 2, 90, 5][i % 5] }]
            var splits = steps.map { Self.snapshots(text, step: $0) }
            for _ in 0..<20 { splits.append(Self.snapshots(text, step: { _ in Int(seeded.next() % 48) + 1 })) }
            let final = MarkdownView.parse(text)
            for snaps in splits {
                let inc = MarkdownIncrementalParse()
                for s in snaps {
                    let blocks = inc.update(s)
                    guard blocks == MarkdownView.parse(s) else {
                        Issue.record("incremental differs at \(s.utf8.count) bytes of a \(text.utf8.count)-byte reply")
                        return
                    }
                    // Blocks said complete are the final ones (their cached size stays right).
                    guard inc.stableCount <= blocks.count, Array(blocks.prefix(inc.stableCount)) == Array(final.prefix(inc.stableCount)) else {
                        Issue.record("a block said complete changed later, at \(s.utf8.count) bytes")
                        return
                    }
                }
                #expect(inc.update(text) == MarkdownView.referenceParseForTests(text))
            }
        }
    }

    @Test func onlyTheTailIsParsedAgain() throws {
        let reply = try Self.realReplies()[0]
        let lines = reply.components(separatedBy: "\n").count
        let inc = MarkdownIncrementalParse()
        var maxLate = 0
        for (n, s) in Self.snapshots(reply, step: { _ in 24 }).enumerated() {
            inc.update(s)
            if n > 40 { maxLate = max(maxLate, inc.lastParsedLines) }
        }
        #expect(lines > 150)
        #expect(maxLate < 40, "parsed \(maxLate) of \(lines) lines per chunk")
        #expect(inc.frozenBytes > reply.utf8.count / 2)
    }

    @Test func aRewrittenTextStartsOver() {
        let inc = MarkdownIncrementalParse()
        inc.update("# Title\n\nfirst para\n\nsecond")
        #expect(inc.frozenBytes > 0)
        let other = "Completely different\n\n- list"
        #expect(inc.update(other) == MarkdownView.parse(other))
    }

    @Test func streamingParsesAreFoundByTheirText() {
        let parses = MarkdownStreamingParses()
        let a = "# A\n\npara one\n\npara two"
        _ = parses.blocks(for: a, finished: false)
        _ = parses.blocks(for: a + " grows", finished: false)
        let b = "Other reply\n\n- item"
        _ = parses.blocks(for: b, finished: false)
        let final = a + " grows and ends.\n"
        #expect(parses.blocks(for: final, finished: true) == MarkdownView.parse(final))
        #expect(!parses.isEmpty, "the other reply keeps its parse")
        #expect(parses.blocks(for: b + "\n- two", finished: true) == MarkdownView.parse(b + "\n- two"))
        #expect(parses.isEmpty)
    }
}

/// Deterministic random numbers for chunk sizes.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

extension MarkdownView {
    /// `parse` as it was before `MarkdownBlockParser` (2026-12-15), kept to prove the split changed nothing.
    static func referenceParseForTests(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var para: [String] = []
        var bullets: [ListItem] = []
        var numbers: [NumberedItem] = []
        var topNumber = 0, nestedNumber = 0
        var quote: [String] = [], quoteNested = false
        var math: [String]? = nil
        var code: [String]? = nil
        var codeLang = ""
        var table: [String] = []

        func flushPara() {
            if !para.isEmpty { blocks.append(.paragraph(para.joined(separator: " "))); para = [] }
        }
        func flushLists() {
            if !bullets.isEmpty { blocks.append(.bullet(bullets)); bullets = [] }
            if !numbers.isEmpty { blocks.append(.numbered(numbers)); numbers = [] }
            topNumber = 0; nestedNumber = 0
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: " "), nested: quoteNested)); quote = [] }
        }
        func flushTable() {
            guard !table.isEmpty else { return }
            if table.count >= 2, isTableSeparator(table[1]) {
                let header = tableCells(table[0])
                let rows = table.dropFirst(2).map { r -> [String] in
                    var cells = tableCells(r)
                    if cells.count < header.count { cells += Array(repeating: "", count: header.count - cells.count) }
                    return Array(cells.prefix(header.count))
                }
                let seps = tableCells(table[1])
                let aligns = header.indices.map { $0 < seps.count ? MarkdownTableAlign.parse(seps[$0]) : .none }
                blocks.append(.table(header: header, rows: rows, aligns: aligns))
            } else {
                blocks.append(.paragraph(table.joined(separator: " ")))
            }
            table = []
        }

        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let c = code {
                    blocks.append(.code(language: codeLang, text: c.joined(separator: "\n")))
                    code = nil
                } else {
                    flushPara(); flushLists(); flushTable()
                    codeLang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    code = []
                }
                continue
            }
            if code != nil { code!.append(raw); continue }
            // [threads-A] Bloc mathématique `$$ … $$` (une ligne ou plusieurs).
            if math != nil {
                if line.hasSuffix("$$") {
                    let last = String(line.dropLast(2)).trimmingCharacters(in: .whitespaces)
                    if !last.isEmpty { math!.append(last) }
                    blocks.append(.math(math!.joined(separator: " "))); math = nil
                } else { math!.append(line) }
                continue
            }
            if line.hasPrefix("$$") {
                flushPara(); flushLists(); flushTable()
                let rest = String(line.dropFirst(2))
                if rest.hasSuffix("$$"), rest.count >= 2 {
                    blocks.append(.math(String(rest.dropLast(2)).trimmingCharacters(in: .whitespaces)))
                } else {
                    math = rest.trimmingCharacters(in: .whitespaces).isEmpty ? [] : [rest.trimmingCharacters(in: .whitespaces)]
                }
                continue
            }
            // [threads-A] Citation : `> texte`, `>> texte` ou `> > texte` = citation imbriquée.
            if line.hasPrefix(">") {
                flushPara(); flushTable()
                if !bullets.isEmpty || !numbers.isEmpty { let q = quote; quote = []; flushLists(); quote = q }
                var body = Substring(line.dropFirst())
                var nested = false
                let afterSpace = body.drop(while: { $0 == " " })
                if afterSpace.hasPrefix(">") { nested = true; body = afterSpace.dropFirst() }
                let text = body.trimmingCharacters(in: .whitespaces)
                if !quote.isEmpty && nested != quoteNested {
                    blocks.append(.quote(quote.joined(separator: " "), nested: quoteNested)); quote = []
                }
                quoteNested = nested
                if !text.isEmpty { quote.append(text) }
                continue
            }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: " "), nested: quoteNested)); quote = [] }
            if line.hasPrefix("|") {
                flushPara(); flushLists()
                table.append(line)
                continue
            }
            flushTable()
            if line.isEmpty { flushPara(); flushLists(); continue }
            if line.hasPrefix("!["), let img = MarkdownImageBlock.parse(line) {
                flushPara(); flushLists()
                blocks.append(.image(alt: img.alt, url: img.url))
                continue
            }
            if line.hasPrefix("::"), let t = ArtifactTemplate.parseDirective(line) {
                flushPara(); flushLists()
                blocks.append(.template(t))
                continue
            }
            if line.hasPrefix("#") {
                flushPara(); flushLists()
                let level = line.prefix(while: { $0 == "#" }).count
                blocks.append(.heading(level, String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces)))
                continue
            }
            let indent = raw.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            if line.hasPrefix("- ") || line.hasPrefix("* ") {
                flushPara()
                if !numbers.isEmpty && indent < 2 { flushLists() }
                if !numbers.isEmpty {
                    // Puce sous un élément numéroté : élément numéroté imbriqué de même texte.
                    numbers.append(NumberedItem(text: String(line.dropFirst(2)), n: 0, nested: true, bullet: true))
                    continue
                }
                var item = listItem(String(line.dropFirst(2)))
                item.nested = indent >= 2 && !bullets.isEmpty
                bullets.append(item)
                continue
            }
            if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
               line[line.index(after: dot)...].hasPrefix(" ") {
                flushPara()
                if !bullets.isEmpty { flushLists() }
                let text = String(line[line.index(dot, offsetBy: 2)...])
                if indent >= 2 && !numbers.isEmpty {
                    nestedNumber += 1
                    numbers.append(NumberedItem(text: text, n: nestedNumber, nested: true))
                } else {
                    topNumber += 1; nestedNumber = 0
                    numbers.append(NumberedItem(text: text, n: topNumber))
                }
                continue
            }
            if !bullets.isEmpty || !numbers.isEmpty, raw.hasPrefix("  ") {
                // continuation d'un élément de liste
                if !bullets.isEmpty { bullets[bullets.count - 1].text += " " + line }
                else { numbers[numbers.count - 1].text += " " + line }
                continue
            }
            flushLists()
            para.append(line)
        }
        if let c = code { blocks.append(.code(language: codeLang, text: c.joined(separator: "\n"))) }
        if let m = math { blocks.append(.math(m.joined(separator: " "))) }
        flushTable()
        flushPara(); flushLists()
        return blocks
    }
}
