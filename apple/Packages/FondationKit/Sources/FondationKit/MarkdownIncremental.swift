import Foundation

/// Line-by-line Markdown block parser behind `MarkdownView.parse`. Fed one line at a time, so a growing
/// text (a streaming reply) can stop at a line where nothing is open (`isClean`) and resume from there
/// (`MarkdownIncrementalParse`).
struct MarkdownBlockParser {
    typealias Block = MarkdownView.Block

    private(set) var blocks: [Block] = []
    private var para: [String] = []
    private var bullets: [MarkdownView.ListItem] = []
    private var numbers: [MarkdownView.NumberedItem] = []
    private var topNumber = 0, nestedNumber = 0
    private var quote: [String] = [], quoteNested = false
    private var math: [String]? = nil
    /// Closing delimiter of the open math block: `$$` or `\]`.
    private var mathClose = "$$"
    private var code: [String]? = nil
    private var codeLang = ""
    private var table: [String] = []

    /// Nothing open (paragraph, list, quote, table, code fence, math block): the lines that follow parse
    /// exactly as they would in a fresh parser. `quoteNested` and `codeLang` are only read once set again.
    var isClean: Bool {
        para.isEmpty && bullets.isEmpty && numbers.isEmpty && quote.isEmpty && table.isEmpty
            && math == nil && code == nil && topNumber == 0 && nestedNumber == 0
    }

    private mutating func flushPara() {
        if !para.isEmpty { blocks.append(.paragraph(para.joined(separator: " "))); para = [] }
    }

    private mutating func flushLists() {
        if !bullets.isEmpty { blocks.append(.bullet(bullets)); bullets = [] }
        if !numbers.isEmpty { blocks.append(.numbered(numbers)); numbers = [] }
        topNumber = 0; nestedNumber = 0
        if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: " "), nested: quoteNested)); quote = [] }
    }

    private mutating func flushTable() {
        guard !table.isEmpty else { return }
        if table.count >= 2, MarkdownView.isTableSeparator(table[1]) {
            let header = MarkdownView.tableCells(table[0])
            let rows = table.dropFirst(2).map { r -> [String] in
                var cells = MarkdownView.tableCells(r)
                if cells.count < header.count { cells += Array(repeating: "", count: header.count - cells.count) }
                return Array(cells.prefix(header.count))
            }
            let seps = MarkdownView.tableCells(table[1])
            let aligns = header.indices.map { $0 < seps.count ? MarkdownTableAlign.parse(seps[$0]) : .none }
            blocks.append(.table(header: header, rows: rows, aligns: aligns))
        } else {
            blocks.append(.paragraph(table.joined(separator: " ")))
        }
        table = []
    }

    /// One line of the source, without its `\n`.
    mutating func feed(_ raw: String) {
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
            return
        }
        if code != nil { code!.append(raw); return }
        // [threads-A] Bloc mathématique `$$ … $$` ou `\[ … \]` (une ligne ou plusieurs).
        if math != nil {
            if line.hasSuffix(mathClose) {
                let last = String(line.dropLast(2)).trimmingCharacters(in: .whitespaces)
                if !last.isEmpty { math!.append(last) }
                blocks.append(.math(math!.joined(separator: " "))); math = nil
            } else { math!.append(line) }
            return
        }
        if line.hasPrefix("$$") || line.hasPrefix("\\[") {
            flushPara(); flushLists(); flushTable()
            mathClose = line.hasPrefix("$$") ? "$$" : "\\]"
            let rest = String(line.dropFirst(2))
            if rest.hasSuffix(mathClose), rest.count >= 2 {
                blocks.append(.math(String(rest.dropLast(2)).trimmingCharacters(in: .whitespaces)))
            } else {
                math = rest.trimmingCharacters(in: .whitespaces).isEmpty ? [] : [rest.trimmingCharacters(in: .whitespaces)]
            }
            return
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
            return
        }
        if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: " "), nested: quoteNested)); quote = [] }
        if line.hasPrefix("|") {
            flushPara(); flushLists()
            table.append(line)
            return
        }
        flushTable()
        if line.isEmpty { flushPara(); flushLists(); return }
        if line.hasPrefix("!["), let img = MarkdownImageBlock.parse(line) {
            flushPara(); flushLists()
            blocks.append(.image(alt: img.alt, url: img.url))
            return
        }
        if line.hasPrefix("::"), let t = ArtifactTemplate.parseDirective(line) {
            flushPara(); flushLists()
            blocks.append(.template(t))
            return
        }
        if line.hasPrefix("#") {
            flushPara(); flushLists()
            let level = line.prefix(while: { $0 == "#" }).count
            blocks.append(.heading(level, String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces)))
            return
        }
        let indent = raw.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        if line.hasPrefix("- ") || line.hasPrefix("* ") {
            flushPara()
            if !numbers.isEmpty && indent < 2 { flushLists() }
            if !numbers.isEmpty {
                // Puce sous un élément numéroté : élément numéroté imbriqué de même texte.
                numbers.append(MarkdownView.NumberedItem(text: String(line.dropFirst(2)), n: 0, nested: true, bullet: true))
                return
            }
            var item = MarkdownView.listItem(String(line.dropFirst(2)))
            item.nested = indent >= 2 && !bullets.isEmpty
            bullets.append(item)
            return
        }
        if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
           line[line.index(after: dot)...].hasPrefix(" ") {
            flushPara()
            if !bullets.isEmpty { flushLists() }
            let text = String(line[line.index(dot, offsetBy: 2)...])
            if indent >= 2 && !numbers.isEmpty {
                nestedNumber += 1
                numbers.append(MarkdownView.NumberedItem(text: text, n: nestedNumber, nested: true))
            } else {
                topNumber += 1; nestedNumber = 0
                numbers.append(MarkdownView.NumberedItem(text: text, n: topNumber))
            }
            return
        }
        if !bullets.isEmpty || !numbers.isEmpty, raw.hasPrefix("  ") {
            // continuation d'un élément de liste
            if !bullets.isEmpty { bullets[bullets.count - 1].text += " " + line }
            else { numbers[numbers.count - 1].text += " " + line }
            return
        }
        flushLists()
        para.append(line)
    }

    /// Closes what is still open and returns every block.
    mutating func finish() -> [Block] {
        if let c = code { blocks.append(.code(language: codeLang, text: c.joined(separator: "\n"))); code = nil }
        if let m = math { blocks.append(.math(m.joined(separator: " "))); math = nil }
        flushTable()
        flushPara(); flushLists()
        return blocks
    }
}

/// Blocks of a text that only grows (a streaming reply). Blocks that end before the last line where the
/// parser had nothing open are frozen: each new snapshot parses only the lines after them, and the result
/// is the same as `MarkdownView.parse` of the whole text (`MarkdownIncrementalTests`).
final class MarkdownIncrementalParse {
    typealias Block = MarkdownView.Block

    private(set) var source = ""
    private(set) var blocks: [Block] = []
    /// Blocks of `source`'s first `frozenBytes` UTF-8 bytes, which end at a line start.
    private var frozen: [Block] = []
    private(set) var frozenBytes = 0
    /// Lines parsed by the last `update` (tests, perf).
    private(set) var lastParsedLines = 0
    /// Leading blocks of `blocks` that are complete: the parser emitted them before the last line of the
    /// text (which can still grow), so a longer text keeps them as they are. The ones after can still change.
    private(set) var stableCount = 0
    private var parsed = false

    /// Whether `text` begins with the frozen part of the text parsed last.
    func extends(_ text: String) -> Bool {
        guard frozenBytes > 0 else { return false }
        let t = text.utf8, s = source.utf8
        guard t.count >= frozenBytes else { return false }
        return t.prefix(frozenBytes).elementsEqual(s.prefix(frozenBytes))
    }

    /// Blocks of `text`, parsing again only what follows the frozen blocks when `text` extends them.
    @discardableResult
    func update(_ text: String) -> [Block] {
        if parsed, text == source { return blocks }
        parsed = true
        if !extends(text) { frozen = []; frozenBytes = 0 }
        let utf8 = text.utf8
        let tail = utf8[utf8.index(utf8.startIndex, offsetBy: frozenBytes)...]
        var parser = MarkdownBlockParser()
        var clean: (bytes: Int, blocks: Int)?
        var lineStart = tail.startIndex
        var offset = 0
        var lines = 0
        var emitted = 0
        while true {
            let end = tail[lineStart...].firstIndex(of: UInt8(ascii: "\n")) ?? tail.endIndex
            // A line start after a complete line: the state there no longer changes as the text grows.
            if lines > 0, parser.isClean { clean = (offset, parser.blocks.count) }
            let line = String(Substring(utf8[lineStart..<end]))
            // The last line can still grow: what it emits (a heading, a flushed paragraph) is not complete.
            if end == tail.endIndex { emitted = parser.blocks.count }
            parser.feed(line)
            lines += 1
            guard end < tail.endIndex else { break }
            offset += line.utf8.count + 1
            lineStart = utf8.index(after: end)
        }
        let tailBlocks = parser.finish()
        stableCount = frozen.count + emitted
        blocks = frozen + tailBlocks
        if let clean, clean.bytes > 0 {
            frozen += tailBlocks[..<clean.blocks]
            frozenBytes += clean.bytes
        }
        source = text
        lastParsedLines = lines
        return blocks
    }
}

/// Incremental parses of the replies streaming now, found by the text they grow from.
@MainActor
final class MarkdownStreamingParses {
    static let shared = MarkdownStreamingParses()
    /// Replies streaming at once that keep a parse here (`TimelineLiveStream.maxEntries`).
    static let capacity = 16

    private var parses: [MarkdownIncrementalParse] = []

    var isEmpty: Bool { parses.isEmpty }

    /// Blocks of `text` from the parse it extends, or a new parse. `finished`: the reply is done, its parse
    /// is dropped (the caller caches the blocks).
    func blocks(for text: String, finished: Bool) -> [MarkdownView.Block] {
        let i = parses.lastIndex { $0.source == text } ?? parses.lastIndex { $0.extends(text) }
        if finished {
            guard let i else { return MarkdownView.parse(text) }
            let p = parses.remove(at: i)
            return p.update(text)
        }
        let p: MarkdownIncrementalParse
        if let i {
            p = parses.remove(at: i)
        } else {
            p = MarkdownIncrementalParse()
        }
        parses.append(p)
        if parses.count > Self.capacity { parses.removeFirst(parses.count - Self.capacity) }
        return p.update(text)
    }

    func removeAll() { parses.removeAll() }

    /// Whether a parse of a streamed reply can finish `text` cheaply (the reply streamed here).
    func covers(_ text: String) -> Bool {
        parses.contains { $0.source == text || $0.extends(text) }
    }

    /// Complete leading blocks of streaming `text` (`MarkdownIncrementalParse.stableCount`), 0 when unknown.
    func stableCount(for text: String) -> Int {
        parses.last { $0.source == text }?.stableCount ?? 0
    }
}
