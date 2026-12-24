import SwiftUI

/// Light, line-based syntax colouring for the file viewers (no dependency, no WebView).
///
/// Each line is coloured on its own, so a lazy list can colour only the rows it shows. Block
/// comments that span lines are handled by `blockCommentStarts(_:language:)`, one pass over the
/// file that says which lines start inside a comment.
public enum SourceSyntaxHighlighter {

    public struct Palette: Sendable {
        public var plain: Color
        public var keyword: Color
        public var string: Color
        public var number: Color
        public var comment: Color
        public var type: Color

        public init(plain: Color, keyword: Color, string: Color, number: Color, comment: Color, type: Color) {
            self.plain = plain; self.keyword = keyword; self.string = string
            self.number = number; self.comment = comment; self.type = type
        }

        /// Dark theme colours (close to GitHub Dark).
        public static let dark = Palette(
            plain: Color(red: 0.90, green: 0.92, blue: 0.94),
            keyword: Color(red: 1.00, green: 0.48, blue: 0.45),
            string: Color(red: 0.65, green: 0.84, blue: 1.00),
            number: Color(red: 0.47, green: 0.75, blue: 1.00),
            comment: Color(red: 0.55, green: 0.58, blue: 0.62),
            type: Color(red: 0.82, green: 0.66, blue: 1.00)
        )

        /// Light theme colours (close to GitHub Light).
        public static let light = Palette(
            plain: Color(red: 0.14, green: 0.16, blue: 0.18),
            keyword: Color(red: 0.81, green: 0.13, blue: 0.18),
            string: Color(red: 0.04, green: 0.19, blue: 0.41),
            number: Color(red: 0.02, green: 0.31, blue: 0.68),
            comment: Color(red: 0.43, green: 0.47, blue: 0.51),
            type: Color(red: 0.51, green: 0.31, blue: 0.87)
        )
    }

    /// Comment and keyword rules of a language family.
    public struct Language: Sendable, Equatable {
        public let lineComments: [String]
        public let blockComment: (open: String, close: String)?
        public let keywords: Set<String>
        public let colorsTypes: Bool

        public static func == (a: Language, b: Language) -> Bool {
            a.lineComments == b.lineComments && a.blockComment?.open == b.blockComment?.open
                && a.keywords == b.keywords && a.colorsTypes == b.colorsTypes
        }

        static let none = Language(lineComments: [], blockComment: nil, keywords: [], colorsTypes: false)
    }

    /// Rules for a file path (by extension). `nil` for plain text, which stays uncoloured.
    public static func language(forPath path: String) -> Language? {
        let ext = (path as NSString).pathExtension.lowercased()
        let name = (path as NSString).lastPathComponent.lowercased()
        let cStyle = (open: "/*", close: "*/")
        switch ext {
        case "swift":
            return Language(lineComments: ["//"], blockComment: cStyle, keywords: swiftKeywords, colorsTypes: true)
        case "rs":
            return Language(lineComments: ["//"], blockComment: cStyle, keywords: rustKeywords, colorsTypes: true)
        case "ts", "tsx", "js", "jsx", "mjs", "cjs":
            return Language(lineComments: ["//"], blockComment: cStyle, keywords: jsKeywords, colorsTypes: true)
        case "go":
            return Language(lineComments: ["//"], blockComment: cStyle, keywords: goKeywords, colorsTypes: true)
        case "kt", "kts", "java", "c", "h", "m", "mm", "cpp", "cc", "hpp", "cs", "dart", "scala":
            return Language(lineComments: ["//"], blockComment: cStyle, keywords: cFamilyKeywords, colorsTypes: true)
        case "py":
            return Language(lineComments: ["#"], blockComment: nil, keywords: pythonKeywords, colorsTypes: true)
        case "rb":
            return Language(lineComments: ["#"], blockComment: nil, keywords: rubyKeywords, colorsTypes: true)
        case "sh", "bash", "zsh", "fish":
            return Language(lineComments: ["#"], blockComment: nil, keywords: shellKeywords, colorsTypes: false)
        case "toml", "yml", "yaml", "ini", "conf", "properties":
            return Language(lineComments: ["#"], blockComment: nil, keywords: ["true", "false", "null", "yes", "no"], colorsTypes: false)
        case "json", "jsonc":
            return Language(lineComments: ["//"], blockComment: cStyle, keywords: ["true", "false", "null"], colorsTypes: false)
        case "sql":
            return Language(lineComments: ["--"], blockComment: cStyle, keywords: sqlKeywords, colorsTypes: false)
        case "css", "scss", "less":
            return Language(lineComments: ext == "css" ? [] : ["//"], blockComment: cStyle, keywords: [], colorsTypes: false)
        case "html", "htm", "xml", "svg", "plist", "xhtml":
            return Language(lineComments: [], blockComment: (open: "<!--", close: "-->"), keywords: [], colorsTypes: false)
        default:
            if name == "dockerfile" || name == "makefile" || name.hasPrefix(".env") || name == ".gitignore" {
                return Language(lineComments: ["#"], blockComment: nil, keywords: shellKeywords, colorsTypes: false)
            }
            return nil
        }
    }

    /// For each line, whether it starts inside a block comment.
    public static func blockCommentStarts(_ lines: [Substring], language: Language) -> [Bool] {
        guard let block = language.blockComment else { return Array(repeating: false, count: lines.count) }
        var out = [Bool]()
        out.reserveCapacity(lines.count)
        var inside = false
        for line in lines {
            out.append(inside)
            inside = endsInsideBlock(String(line), startInside: inside, language: language, block: block)
        }
        return out
    }

    private static func endsInsideBlock(_ line: String, startInside: Bool, language: Language,
                                        block: (open: String, close: String)) -> Bool {
        var inside = startInside
        var i = line.startIndex
        var quote: Character?
        while i < line.endIndex {
            if inside {
                if line[i...].hasPrefix(block.close) { inside = false; i = line.index(i, offsetBy: block.close.count); continue }
            } else if let q = quote {
                if line[i] == "\\" { i = line.index(after: i); if i < line.endIndex { i = line.index(after: i) }; continue }
                if line[i] == q { quote = nil }
            } else {
                if language.lineComments.contains(where: { line[i...].hasPrefix($0) }) { return false }
                if line[i...].hasPrefix(block.open) { inside = true; i = line.index(i, offsetBy: block.open.count); continue }
                if line[i] == "\"" || line[i] == "'" || line[i] == "`" { quote = line[i] }
            }
            i = line.index(after: i)
        }
        return inside
    }

    /// Coloured line. `startsInComment` comes from `blockCommentStarts`.
    public static func highlight(_ line: String, language: Language?, startsInComment: Bool = false,
                                 palette: Palette) -> AttributedString {
        var out = AttributedString()
        guard let language, !line.isEmpty else {
            var a = AttributedString(line.isEmpty ? " " : line); a.foregroundColor = palette.plain; return a
        }
        func emit(_ s: Substring, _ c: Color) {
            guard !s.isEmpty else { return }
            var a = AttributedString(String(s)); a.foregroundColor = c; out.append(a)
        }
        var i = line.startIndex
        if startsInComment, let block = language.blockComment {
            if let r = line.range(of: block.close) {
                emit(line[..<r.upperBound], palette.comment); i = r.upperBound
            } else {
                emit(line[...], palette.comment); return out
            }
        }
        var plainStart = i
        func flushPlain(to end: String.Index) { emit(line[plainStart..<end], palette.plain) }
        while i < line.endIndex {
            let rest = line[i...]
            let ch = line[i]
            // Line comment: the rest of the line.
            if language.lineComments.contains(where: { rest.hasPrefix($0) }) {
                flushPlain(to: i); emit(rest, palette.comment); return out
            }
            // Block comment.
            if let block = language.blockComment, rest.hasPrefix(block.open) {
                flushPlain(to: i)
                let afterOpen = line.index(i, offsetBy: block.open.count)
                if let r = line[afterOpen...].range(of: block.close) {
                    emit(line[i..<r.upperBound], palette.comment); i = r.upperBound; plainStart = i; continue
                }
                emit(rest, palette.comment); return out
            }
            // String literal.
            if ch == "\"" || ch == "'" || ch == "`" {
                // A lone apostrophe in Rust lifetimes ('a) or English text is not a string: need a closing quote.
                var j = line.index(after: i)
                var closed = false
                while j < line.endIndex {
                    if line[j] == "\\" { j = line.index(after: j); if j < line.endIndex { j = line.index(after: j) }; continue }
                    if line[j] == ch { closed = true; j = line.index(after: j); break }
                    j = line.index(after: j)
                }
                if closed || ch == "\"" {
                    flushPlain(to: i); emit(line[i..<j], palette.string); i = j; plainStart = i; continue
                }
            }
            // Number.
            if ch.isNumber, i == line.startIndex || !isIdent(line[line.index(before: i)]) {
                var j = line.index(after: i) // ½ is a number but not a digit: always move on
                while j < line.endIndex, line[j].isHexDigit || line[j] == "." || line[j] == "_" || line[j] == "x" {
                    j = line.index(after: j)
                }
                flushPlain(to: i); emit(line[i..<j], palette.number); i = j; plainStart = i; continue
            }
            // Word: keyword or type.
            if isIdentStart(ch), i == line.startIndex || !isIdent(line[line.index(before: i)]) {
                var j = line.index(after: i) // @ and # only start a word: always move on
                while j < line.endIndex, isIdent(line[j]) { j = line.index(after: j) }
                let word = line[i..<j]
                if language.keywords.contains(String(word)) {
                    flushPlain(to: i); emit(word, palette.keyword); plainStart = j
                } else if language.colorsTypes, let f = word.first, f.isUppercase, word.count > 1 {
                    flushPlain(to: i); emit(word, palette.type); plainStart = j
                }
                i = j; continue
            }
            i = line.index(after: i)
        }
        flushPlain(to: line.endIndex)
        return out
    }

    private static func isIdentStart(_ c: Character) -> Bool { c.isLetter || c == "_" || c == "@" || c == "#" }
    private static func isIdent(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    // MARK: Keywords

    static let swiftKeywords: Set<String> = ["actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class", "continue", "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate", "final", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "let", "lazy", "mutating", "nil", "nonisolated", "open", "operator", "override", "private", "protocol", "public", "repeat", "rethrows", "return", "self", "Self", "some", "static", "struct", "subscript", "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "weak", "where", "while", "@State", "@Binding", "@MainActor", "@Observable", "@Environment", "@escaping", "@ViewBuilder", "@Bindable", "@AppStorage", "@FocusState", "@available", "#if", "#else", "#endif", "#available", "#Preview"]
    static let rustKeywords: Set<String> = ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while", "Some", "None", "Ok", "Err"]
    static let jsKeywords: Set<String> = ["as", "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from", "function", "if", "implements", "import", "in", "instanceof", "interface", "let", "new", "null", "of", "private", "protected", "public", "readonly", "return", "static", "super", "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "var", "void", "while", "yield"]
    static let goKeywords: Set<String> = ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "false", "for", "func", "go", "goto", "if", "import", "interface", "map", "nil", "package", "range", "return", "select", "struct", "switch", "true", "type", "var"]
    static let cFamilyKeywords: Set<String> = ["abstract", "auto", "bool", "break", "case", "catch", "char", "class", "const", "continue", "data", "default", "do", "double", "else", "enum", "extends", "false", "final", "float", "for", "fun", "if", "implements", "import", "int", "interface", "is", "long", "namespace", "new", "null", "object", "override", "package", "private", "protected", "public", "return", "short", "static", "struct", "super", "switch", "this", "throw", "true", "try", "typedef", "val", "var", "void", "when", "while", "#include", "#define", "#import"]
    static let pythonKeywords: Set<String> = ["and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return", "self", "True", "try", "while", "with", "yield"]
    static let rubyKeywords: Set<String> = ["begin", "class", "def", "do", "else", "elsif", "end", "ensure", "false", "for", "if", "in", "module", "next", "nil", "require", "rescue", "return", "self", "then", "true", "unless", "until", "when", "while", "yield"]
    static let shellKeywords: Set<String> = ["case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function", "if", "in", "local", "return", "then", "while", "FROM", "RUN", "COPY", "CMD", "ENV", "WORKDIR", "ENTRYPOINT", "ARG", "EXPOSE"]
    static let sqlKeywords: Set<String> = ["SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "INDEX", "PRIMARY", "KEY", "NOT", "NULL", "AND", "OR", "JOIN", "LEFT", "ON", "AS", "ORDER", "BY", "GROUP", "LIMIT", "INTEGER", "TEXT", "BLOB", "select", "from", "where", "insert", "into", "values", "update", "set", "delete", "create", "table", "and", "or", "join", "on", "as", "order", "by", "limit"]
}
