import Foundation
import SQLite3

// Modèles des aperçus Office, EPUB et SQLite (T3 filePreview), construits depuis les octets du fichier.

public enum DocumentPreviewKind: String, Sendable {
    case spreadsheet, word, slides, epub, archive, tar, sqlite, notebook, font

    public static func of(_ path: String) -> DocumentPreviewKind? {
        let lower = path.lowercased()
        if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") || lower.hasSuffix(".tar") { return .tar }
        switch (path as NSString).pathExtension.lowercased() {
        case "xlsx", "xlsm": return .spreadsheet
        case "docx", "docm": return .word
        case "pptx", "pptm": return .slides
        case "epub": return .epub
        case "zip", "jar", "whl", "apk", "ipa", "xpi", "nupkg", "aar": return .archive
        case "sqlite", "sqlite3", "db", "db3": return .sqlite
        case "ipynb": return .notebook
        case "ttf", "otf", "ttc": return .font
        default: return nil
        }
    }
}

// MARK: - Classeur (xlsx)

public struct SpreadsheetSheet: Sendable {
    public let name: String
    /// Lignes de cellules, 500 lignes et 50 colonnes au plus (T3).
    public let rows: [[String]]
    public let truncatedColumns: Bool
}

public enum SpreadsheetLimits { public static let rows = 500, columns = 50 }

func columnIndex(_ ref: String) -> Int {
    var n = 0
    for ch in ref.uppercased() {
        guard let a = ch.asciiValue, a >= 65, a <= 90 else { break }
        n = n * 26 + Int(a - 64)
    }
    return max(0, n - 1)
}

public func parseSpreadsheet(_ zip: ZipArchive) -> [SpreadsheetSheet] {
    var shared: [String] = []
    if let d = zip.read("xl/sharedStrings.xml") {
        var cur = "", inT = false, inSI = false
        let w = XMLWalk()
        w.onStart = { n, _ in let l = localName(n); if l == "si" { inSI = true; cur = "" } else if l == "t" { inT = true } }
        w.onText = { t in if inSI && inT { cur += t } }
        w.onEnd = { n in let l = localName(n); if l == "t" { inT = false } else if l == "si" { shared.append(cur); inSI = false } }
        w.run(d)
    }
    let rels = ooxmlRels(zip, for: "xl/workbook.xml")
    var sheets: [(String, String)] = []
    if let d = zip.read("xl/workbook.xml") {
        let w = XMLWalk()
        w.onStart = { n, a in
            if localName(n) == "sheet", let name = a["name"] {
                let rid = a["r:id"] ?? a.first { $0.key.hasSuffix(":id") }?.value ?? ""
                if let target = rels[rid] { sheets.append((name, target)) }
            }
        }
        w.run(d)
    }
    return sheets.map { name, part in
        var grid: [Int: [Int: String]] = [:]
        var truncated = false
        if let d = zip.read(part) {
            var ref = "", type = "", value = "", inV = false, inIS = false
            var rowIndex = 0
            let w = XMLWalk()
            w.onStart = { n, a in
                switch localName(n) {
                case "row": rowIndex = (Int(a["r"] ?? "") ?? (rowIndex + 1))
                case "c": ref = a["r"] ?? ""; type = a["t"] ?? ""; value = ""
                case "v": inV = true
                case "is": inIS = true
                case "t": if inIS { inV = true }
                default: break
                }
            }
            w.onText = { t in if inV { value += t } }
            w.onEnd = { n in
                switch localName(n) {
                case "v", "t": inV = false
                case "is": inIS = false
                case "c":
                    let col = columnIndex(ref)
                    let r = max(1, Int(ref.drop { $0.isLetter }) ?? rowIndex) - 1
                    guard r < SpreadsheetLimits.rows else { return }
                    guard col < SpreadsheetLimits.columns else { truncated = true; return }
                    var text = value
                    if type == "s", let i = Int(value), shared.indices.contains(i) { text = shared[i] }
                    if type == "b" { text = value == "1" ? "TRUE" : "FALSE" }
                    if !text.isEmpty { grid[r, default: [:]][col] = text }
                default: break
                }
            }
            w.run(d)
        }
        let maxRow = grid.keys.max().map { $0 + 1 } ?? 0
        let maxCol = grid.values.flatMap(\.keys).max().map { $0 + 1 } ?? 0
        let rows = (0..<maxRow).map { r in (0..<maxCol).map { c in grid[r]?[c] ?? "" } }
        return SpreadsheetSheet(name: name, rows: rows, truncatedColumns: truncated)
    }
}

// MARK: - Document Word (docx)

public struct WordParagraph: Hashable, Sendable {
    public let text: String
    public let heading: Bool
}

/// Pages du document, coupées aux sauts de page explicites ou rendus.
public func parseWord(_ zip: ZipArchive) -> [[WordParagraph]]? {
    guard let d = zip.read("word/document.xml") else { return nil }
    var pages: [[WordParagraph]] = [[]]
    var cur = "", heading = false, inT = false, inBody = false
    let w = XMLWalk()
    w.onStart = { n, a in
        switch localName(n) {
        case "body": inBody = true
        case "p": cur = ""; heading = false
        case "pStyle": if let v = a["w:val"] ?? a["val"], v.lowercased().hasPrefix("heading") || v.lowercased() == "title" { heading = true }
        case "t": inT = true
        case "tab": cur += "\t"
        case "br":
            if (a["w:type"] ?? a["type"]) == "page" { pages.append([]) } else { cur += "\n" }
        case "lastRenderedPageBreak": if !(pages.last?.isEmpty ?? true) { pages.append([]) }
        default: break
        }
    }
    w.onText = { t in if inT { cur += t } }
    w.onEnd = { n in
        switch localName(n) {
        case "t": inT = false
        case "p": if inBody { pages[pages.count - 1].append(WordParagraph(text: cur, heading: heading)) }
        default: break
        }
    }
    w.run(d)
    let kept = pages.filter { !$0.isEmpty }
    return kept.isEmpty ? nil : kept
}

// MARK: - Présentation (pptx)

public struct Slide: Hashable, Sendable {
    public let title: String
    public let lines: [String]
    /// `<p:sld show="0">`: hidden in the slide show (T3 "Hidden slide").
    public var hidden = false
}

public func parseSlides(_ zip: ZipArchive) -> [Slide] {
    let rels = ooxmlRels(zip, for: "ppt/presentation.xml")
    var order: [String] = []
    if let d = zip.read("ppt/presentation.xml") {
        let w = XMLWalk()
        w.onStart = { n, a in
            if localName(n) == "sldId", let rid = a["r:id"] ?? a.first(where: { $0.key.hasSuffix(":id") })?.value, let t = rels[rid] { order.append(t) }
        }
        w.run(d)
    }
    if order.isEmpty {
        order = zip.entries.map(\.path).filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { (Int($0.filter(\.isNumber)) ?? 0) < (Int($1.filter(\.isNumber)) ?? 0) }
    }
    return order.compactMap { part in
        guard let d = zip.read(part) else { return nil }
        var paras: [String] = [], cur = "", inT = false, isTitle = false, title = "", hidden = false
        let w = XMLWalk()
        w.onStart = { n, a in
            switch localName(n) {
            case "sld": hidden = a["show"] == "0" || a["show"] == "false"
            case "ph": if ["title", "ctrTitle"].contains(a["type"] ?? "") { isTitle = true }
            case "sp": isTitle = false
            case "p": cur = ""
            case "t": inT = true
            default: break
            }
        }
        w.onText = { t in if inT { cur += t } }
        w.onEnd = { n in
            switch localName(n) {
            case "t": inT = false
            case "p":
                let line = cur.trimmingCharacters(in: .whitespaces)
                if line.isEmpty { return }
                if isTitle && title.isEmpty { title = line } else { paras.append(line) }
            default: break
            }
        }
        w.run(d)
        return Slide(title: title, lines: paras, hidden: hidden)
    }
}

// MARK: - EPUB

public struct EpubChapter: Hashable, Sendable {
    public let title: String
    public let blocks: [WordParagraph]
}

public enum EpubError: Error { case noPackage, noChapters }

public func parseEpub(_ zip: ZipArchive) throws -> [EpubChapter] {
    guard let container = zip.read("META-INF/container.xml") else { throw EpubError.noPackage }
    var opfPath = ""
    let cw = XMLWalk()
    cw.onStart = { n, a in if localName(n) == "rootfile", opfPath.isEmpty { opfPath = a["full-path"] ?? "" } }
    cw.run(container)
    guard !opfPath.isEmpty, let opf = zip.read(opfPath) else { throw EpubError.noPackage }
    let base = (opfPath as NSString).deletingLastPathComponent
    var manifest: [String: (String, String)] = [:]
    var spine: [String] = []
    let ow = XMLWalk()
    ow.onStart = { n, a in
        switch localName(n) {
        case "item": if let id = a["id"], let href = a["href"] { manifest[id] = (zipResolve(base, href.removingPercentEncoding ?? href), a["media-type"] ?? "") }
        case "itemref": if let id = a["idref"] { spine.append(id) }
        default: break
        }
    }
    ow.run(opf)
    guard !spine.isEmpty, spine.count <= 2000 else { throw EpubError.noChapters }
    let chapters: [EpubChapter] = spine.compactMap { id in
        guard let (path, type) = manifest[id], type.contains("html"), let d = zip.read(path) else { return nil }
        var blocks: [WordParagraph] = [], cur = "", heading = false, title = "", skip = 0
        let blockTags: Set<String> = ["p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "tr"]
        func flush() {
            let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty {
                blocks.append(WordParagraph(text: t, heading: heading))
                if heading && title.isEmpty { title = t }
            }
            cur = ""; heading = false
        }
        let w = XMLWalk()
        w.onStart = { n, _ in
            let l = localName(n).lowercased()
            if l == "head" || l == "script" || l == "style" { skip += 1 }
            if blockTags.contains(l) { flush(); heading = l.hasPrefix("h") && l.count == 2 }
            if l == "br" { cur += "\n" }
        }
        w.onText = { t in if skip == 0 { cur += t } }
        w.onEnd = { n in
            let l = localName(n).lowercased()
            if l == "head" || l == "script" || l == "style" { skip = max(0, skip - 1) }
            if blockTags.contains(l) { flush() }
        }
        w.run(d)
        flush()
        return blocks.isEmpty ? nil : EpubChapter(title: title, blocks: blocks)
    }
    guard !chapters.isEmpty else { throw EpubError.noChapters }
    return chapters
}

// MARK: - SQLite

public enum SQLiteLimits { public static let tables = 100, columns = 50, cellChars = 1024, pageRows = 100 }

/// Base SQLite ouverte en lecture seule depuis une copie temporaire.
public final class SQLitePreviewDB {
    private var db: OpaquePointer?
    private let file: URL

    public init?(data: Data) {
        guard data.count >= 16, String(decoding: data.prefix(15), as: UTF8.self) == "SQLite format 3" else { return nil }
        file = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-preview-\(UUID().uuidString).sqlite")
        do { try data.write(to: file) } catch { return nil }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
    }

    deinit {
        sqlite3_close(db)
        try? FileManager.default.removeItem(at: file)
    }

    private func query(_ sql: String) -> (columns: [String], rows: [[String]]) {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return ([], []) }
        defer { sqlite3_finalize(st) }
        let n = min(Int(sqlite3_column_count(st)), SQLiteLimits.columns)
        let cols = (0..<n).map { String(cString: sqlite3_column_name(st, Int32($0))) }
        var rows: [[String]] = []
        while sqlite3_step(st) == SQLITE_ROW {
            rows.append((0..<n).map { i in
                switch sqlite3_column_type(st, Int32(i)) {
                case SQLITE_NULL: return "NULL"
                case SQLITE_BLOB: return "BLOB"
                default:
                    let s = sqlite3_column_text(st, Int32(i)).map { String(cString: $0) } ?? ""
                    return s.count > SQLiteLimits.cellChars ? String(s.prefix(SQLiteLimits.cellChars)) + "…" : s
                }
            })
        }
        return (cols, rows)
    }

    public func tables() -> [String] {
        query("SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name LIMIT \(SQLiteLimits.tables + 1)")
            .rows.map { $0.first ?? "" }
    }

    private func quoted(_ t: String) -> String { "\"" + t.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    public func count(_ table: String) -> Int { Int(query("SELECT count(*) FROM \(quoted(table))").rows.first?.first ?? "") ?? 0 }

    public func page(_ table: String, offset: Int) -> (columns: [String], rows: [[String]]) {
        query("SELECT * FROM \(quoted(table)) LIMIT \(SQLiteLimits.pageRows) OFFSET \(offset)")
    }
}
