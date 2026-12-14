import SwiftUI

/// Rendu Markdown façon T3 : paragraphes, listes à puces / numérotées, cases à cocher, titres,
/// blocs de code (Copy code, Wrap lines), tableaux (Copy table ▸ Markdown / CSV),
/// liens vers des fichiers cliquables et `code` inline sur fond gris arrondi.
public struct MarkdownView: View {
    @Environment(\.openURL) private var systemOpenURL
    public let source: String
    public var fontSize: CGFloat
    /// Appelé pour un lien qui pointe vers un fichier (chemin relatif, absolu ou `file://`).
    public var onOpenFile: (@MainActor (String) -> Void)?

    public init(_ source: String, fontSize: CGFloat = 14, onOpenFile: (@MainActor (String) -> Void)? = nil) {
        self.source = source
        self.fontSize = fontSize
        self.onOpenFile = onOpenFile
    }

    struct ListItem: Hashable {
        var text: String
        /// `nil` : élément normal ; sinon case à cocher (`- [ ]` / `- [x]`).
        var checked: Bool?
        /// [threads-A] Élément indenté sous un autre (T3 « Nested bullet point »).
        var nested = false
    }

    /// [threads-A] Élément numéroté : numéro dans son niveau, imbrication (T3 « List item {n} »).
    struct NumberedItem: Hashable {
        var text: String
        var n: Int
        var nested = false
    }

    enum Block: Hashable {
        case paragraph(String)
        case bullet([ListItem])
        case numbered([NumberedItem])
        /// [threads-A] Citation `>` (T3 « Blockquote ») ; `nested` pour `>>`.
        case quote(String, nested: Bool)
        /// [threads-A] Bloc `$$…$$` (T3 « Math: {speech} »).
        case math(String)
        case heading(Int, String)
        case code(language: String, text: String)
        case table(header: [String], rows: [[String]])
        /// Directive Codex `::…{artifact_kind=… display_name=… skill_directory=… skill_name=artifact-template-…}`.
        case template(ArtifactTemplate)
        /// Ligne faite d'une seule image `![alt](url)` (T3 `ThreadMarkdownImage`).
        case image(alt: String, url: String)
    }

    static func listItem(_ s: String) -> ListItem {
        let lower = s.lowercased()
        if lower.hasPrefix("[ ] ") || lower == "[ ]" {
            return ListItem(text: String(s.dropFirst(3)).trimmingCharacters(in: .whitespaces), checked: false)
        }
        if lower.hasPrefix("[x] ") || lower == "[x]" {
            return ListItem(text: String(s.dropFirst(3)).trimmingCharacters(in: .whitespaces), checked: true)
        }
        return ListItem(text: s, checked: nil)
    }

    static func tableCells(_ line: String) -> [String] {
        var l = line.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("|") { l.removeFirst() }
        if l.hasSuffix("|") { l.removeLast() }
        return l.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func isTableSeparator(_ line: String) -> Bool {
        let cells = tableCells(line)
        return !cells.isEmpty && cells.allSatisfy { c in
            !c.isEmpty && c.allSatisfy { $0 == "-" || $0 == ":" } && c.contains("-")
        }
    }

    static func parse(_ text: String) -> [Block] {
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
                blocks.append(.table(header: header, rows: rows))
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
                    nestedNumber += 1
                    numbers.append(NumberedItem(text: "• " + String(line.dropFirst(2)), n: nestedNumber, nested: true))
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

    // ── Export des tableaux (menu "Copy table") ──

    static func tableMarkdown(header: [String], rows: [[String]]) -> String {
        var lines = ["| " + header.joined(separator: " | ") + " |"]
        lines.append("| " + header.map { _ in "---" }.joined(separator: " | ") + " |")
        for r in rows { lines.append("| " + r.joined(separator: " | ") + " |") }
        return lines.joined(separator: "\n")
    }

    static func tableCSV(header: [String], rows: [[String]]) -> String {
        func esc(_ s: String) -> String {
            if s.contains(",") || s.contains("\"") || s.contains("\n") {
                return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return s
        }
        return ([header] + rows).map { $0.map(esc).joined(separator: ",") }.joined(separator: "\n")
    }

    static func tableHTML(header: [String], rows: [[String]]) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        let head = "<thead><tr>" + header.map { "<th>\(esc($0))</th>" }.joined() + "</tr></thead>"
        let body = "<tbody>" + rows.map { "<tr>" + $0.map { "<td>\(esc($0))</td>" }.joined() + "</tr>" }.joined() + "</tbody>"
        return "<table>\(head)\(body)</table>"
    }

    /// "Copy for chat apps" : colonnes alignées en texte brut (plus HTML pour les apps qui le lisent).
    static func tableChat(header: [String], rows: [[String]]) -> String {
        let all = [header] + rows
        let n = all.map(\.count).max() ?? 0
        let widths = (0..<n).map { c in all.map { c < $0.count ? $0[c].count : 0 }.max() ?? 0 }
        func line(_ r: [String]) -> String {
            (0..<n).map { c in (c < r.count ? r[c] : "").padding(toLength: widths[c], withPad: " ", startingAt: 0) }
                .joined(separator: "  ").trimmingCharacters(in: .whitespaces)
        }
        return ([line(header), widths.map { String(repeating: "-", count: $0) }.joined(separator: "  ")] + rows.map(line)).joined(separator: "\n")
    }

    /// Chemin de fichier si l'URL désigne un fichier local (lien relatif, absolu ou `file://`).
    static func filePath(for url: URL) -> String? {
        if url.isFileURL { return url.path(percentEncoded: false) }
        guard url.scheme == nil else { return nil }
        let s = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        if s.isEmpty || s.hasPrefix("#") { return nil }
        return s
    }

    // ── Caches : `body` est réévalué à chaque mise à jour du parent (chaque token d'un tour
    // en cours) ; sans cache, chaque message visible était re-parsé et chaque bloc repassait
    // par le parseur Markdown d'AttributedString. Clés = texte complet (NSString compare le
    // contenu, pas de collision de hash possible).

    final class BlocksBox {
        let blocks: [Block]
        init(_ blocks: [Block]) { self.blocks = blocks }
    }

    final class AttributedBox {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    @MainActor static let blocksCache: NSCache<NSString, BlocksBox> = {
        let c = NSCache<NSString, BlocksBox>()
        c.countLimit = 2_000
        return c
    }()

    #if os(macOS)
    @MainActor static let nsInlineCache: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 8_000
        return c
    }()
    #endif

    @MainActor static let inlineCache: NSCache<NSString, AttributedBox> = {
        let c = NSCache<NSString, AttributedBox>()
        c.countLimit = 8_000
        return c
    }()

    /// `parse(source)` mémorisé.
    @MainActor static func blocks(for source: String) -> [Block] {
        let key = source as NSString
        if let hit = blocksCache.object(forKey: key) { return hit.blocks }
        let parsed = parse(source)
        blocksCache.setObject(BlocksBox(parsed), forKey: key)
        return parsed
    }

    /// Gestionnaire de liens stable d'un rendu à l'autre : un `OpenURLAction` neuf à chaque
    /// `body` changeait l'environnement et invalidait tous les `Text` du message.
    @MainActor final class LinkHandler {
        var onOpenFile: (@MainActor (String) -> Void)?
        lazy var action = OpenURLAction { [weak self] url in
            if let path = MarkdownView.filePath(for: url), let open = self?.onOpenFile {
                open(path)
                return .handled
            }
            return .systemAction
        }
    }

    @State private var links = LinkHandler()

    public var body: some View {
        // Toujours la closure la plus récente (mutation d'une référence, pas d'invalidation).
        links.onOpenFile = onOpenFile
        // Le contenu est une vue `Equatable` (texte + taille) : quand le parent se redessine
        // (chrono d'un tour, token streamé ailleurs), SwiftUI ne réévalue plus les messages
        // inchangés.
        return MarkdownBlocksView(source: source, fontSize: fontSize)
            .equatable()
            .environment(\.openURL, links.action)
    }
}

/// Rendu des blocs d'un `MarkdownView`. Égalité = même source et même taille ; le thème
/// (`colorScheme`) passe par l'environnement et redéclenche le rendu tout seul.
struct MarkdownBlocksView: View, Equatable {
    @Environment(\.colorScheme) private var scheme
    let source: String
    let fontSize: CGFloat

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.fontSize == b.fontSize && a.source == b.source
    }

    /// `inlineUncached(s)` mémorisé ; le résultat dépend aussi de la taille et du thème.
    @MainActor func inline(_ s: String) -> AttributedString {
        let key = "\(scheme == .dark ? "d" : "l")\(fontSize)|\(s)" as NSString
        if let hit = MarkdownView.inlineCache.object(forKey: key) { return hit.value }
        let attr = inlineUncached(s)
        MarkdownView.inlineCache.setObject(MarkdownView.AttributedBox(attr), forKey: key)
        return attr
    }

    func inlineUncached(_ s: String) -> AttributedString {
        var attr = (try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        )) ?? AttributedString(s)
        for run in attr.runs {
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    attr[run.range].font = .system(size: fontSize - 1.5, design: .monospaced)
                    attr[run.range].backgroundColor = scheme == .dark
                        ? Color(white: 0.098) : Color(white: 0.94)
                    attr[run.range].foregroundColor = scheme == .dark ? Color(white: 0.86) : Color(white: 0.15)
                }
                if intent.contains(.stronglyEmphasized) {
                    attr[run.range].font = .system(size: fontSize, weight: .semibold)
                }
            }
            if run.link != nil {
                attr[run.range].foregroundColor = FondationPalette.workingBlue
            }
        }
        return attr
    }

    private var textColor: Color { scheme == .dark ? Color(white: 0.886) : Color(white: 0.1) }

    #if os(iOS)
    /// Texte sélectionnable (UITextView) : "Cite" au menu de sélection, menu T3 sur les liens de fichier.
    @MainActor private func selectable(_ s: String, size: CGFloat, weight: UIFont.Weight = .regular, muted: Bool = false) -> some View {
        SelectableMarkdownTextIOS(text: MarkdownInlineAttributedIOS.cached(s, size: size, weight: weight, muted: muted))
    }
    #endif

    #if os(macOS)
    /// Texte sélectionnable (NSTextView) : la sélection est exposée pour "Cite", les liens de fichier
    /// ont le menu contextuel T3. Texte attribué mémorisé (couleurs dynamiques, sans clé de thème).
    @MainActor private func selectable(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular, muted: Bool = false) -> some View {
        let key = "ns\(size)|\(weight.rawValue)|\(muted)|\(s)" as NSString
        let attr: NSAttributedString
        if let hit = MarkdownView.nsInlineCache.object(forKey: key) {
            attr = hit
        } else {
            attr = MarkdownInlineAttributed.make(s, size: size, weight: weight,
                                                 color: muted ? .secondaryLabelColor : nil, strike: muted)
            MarkdownView.nsInlineCache.setObject(attr, forKey: key)
        }
        return SelectableMarkdownText(text: attr)
    }
    #endif

    /// [threads-A] Rotor VoiceOver (T3 : « Headings », « Links », « Images »).
    @Namespace private var rotorNS

    private struct RotorEntry: Identifiable { let id: Int; let label: String }

    @MainActor private func rotorEntries(_ kind: String) -> [RotorEntry] {
        MarkdownView.blocks(for: source).enumerated().compactMap { idx, b in
            switch (kind, b) {
            case ("h", .heading(_, let t)): return RotorEntry(id: idx, label: t)
            case ("i", .image(let alt, let url)): return RotorEntry(id: idx, label: alt.isEmpty ? url : alt)
            case ("l", .paragraph(let t)):
                guard let r = t.range(of: #"\[([^\]]+)\]\(([^)]+)\)"#, options: .regularExpression) else { return nil }
                let m = String(t[r]); let label = m.dropFirst().prefix(while: { $0 != "]" })
                return RotorEntry(id: idx, label: String(label))
            default: return nil
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(MarkdownView.blocks(for: source).enumerated()), id: \.offset) { idx, block in
                Group {
                switch block {
                case .paragraph(let s):
                    selectable(s, size: fontSize)
                case .heading(let level, let s):
                    selectable(s, size: level <= 1 ? fontSize + 4 : (level == 2 ? fontSize + 2 : fontSize), weight: .semibold)
                        .padding(.top, 4)
                case .bullet(let items):
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                if let checked = it.checked {
                                    MarkdownTaskCheckbox(initial: checked, fontSize: fontSize)
                                } else {
                                    // [threads-A] T3 EnrichedMarkdownText : « Bullet point » / « Nested bullet point ».
                                    Text(it.nested ? "◦" : "•").font(.system(size: fontSize, weight: .bold)).foregroundStyle(textColor).frame(width: 8)
                                        .accessibilityLabel(it.nested ? "Nested bullet point" : "Bullet point")
                                }
                                selectable(it.text, size: fontSize, muted: it.checked == true)
                            }
                            .padding(.leading, it.nested ? 28 : 6)
                        }
                    }
                case .numbered(let items):
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                // [threads-A] T3 : « List item {n} » / « Nested list item {n} ».
                                Text(verbatim: "\(it.n).").font(.system(size: fontSize)).foregroundStyle(textColor)
                                    .accessibilityElement()
                                    .accessibilityLabel(Text(verbatim: it.nested ? "Nested list item \(it.n)" : "List item \(it.n)"))
                                selectable(it.text, size: fontSize)
                            }
                            .padding(.leading, it.nested ? 40 : 18)
                        }
                    }
                case .quote(let text, let nested):
                    // [threads-A] T3 : « Blockquote » / « Nested blockquote », barre à gauche.
                    HStack(alignment: .top, spacing: 10) {
                        if nested { RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.18)).frame(width: 3) }
                        RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.25)).frame(width: 3)
                            .accessibilityElement()
                            .accessibilityLabel(nested ? "Nested blockquote" : "Blockquote")
                        selectable(text, size: fontSize, muted: false)
                            .opacity(0.85)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                case .math(let tex):
                    // [threads-A] T3 : formule lue « Math: {speech} » (source TeX).
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(tex).font(.system(size: fontSize, design: .serif)).italic().foregroundStyle(textColor)
                            .padding(.vertical, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Math: \(tex)")
                case .code(let lang, let c):
                    switch lang.lowercased() {
                    case "mermaid":
                        MermaidCodeBlock(code: c, fontSize: fontSize, textColor: textColor)
                    case "markdown", "md":
                        MarkdownFenceBlock(language: lang, code: c, fontSize: fontSize, textColor: textColor)
                    default:
                        MarkdownCodeBlock(language: lang, code: c, fontSize: fontSize, textColor: textColor)
                    }
                case .table(let header, let rows):
                    tableView(header: header, rows: rows)
                case .template(let t):
                    ArtifactTemplateCard(template: t)
                case .image(let alt, let url):
                    MarkdownImageBlock(alt: alt, url: url)
                }
                }
                .accessibilityRotorEntry(id: idx, in: rotorNS)
            }
        }
        .accessibilityRotor("Headings") { ForEach(rotorEntries("h")) { e in AccessibilityRotorEntry(Text(e.label), id: e.id, in: rotorNS) } }
        .accessibilityRotor("Links") { ForEach(rotorEntries("l")) { e in AccessibilityRotorEntry(Text(e.label), id: e.id, in: rotorNS) } }
        .accessibilityRotor("Images") { ForEach(rotorEntries("i")) { e in AccessibilityRotorEntry(Text(e.label), id: e.id, in: rotorNS) } }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.markdownMediaGallery, MarkdownView.blocks(for: source).compactMap {
            if case .image(_, let u) = $0 { return u } else { return nil }
        })
    }

    @ViewBuilder
    private func tableView(header: [String], rows: [[String]]) -> some View {
        // T3 : tableau puis, dessous à droite, bouton icône "Copy table" (menu Copy as Markdown /
        // CSV / HTML / for chat apps / PNG), "Copied" 1,2 s après la copie.
        VStack(alignment: .trailing, spacing: 2) {
            ScrollView(.horizontal, showsIndicators: false) {
                tableGrid(header: header, rows: rows)
            }
            MarkdownTableCopyMenu(header: header, rows: rows, png: { tablePNG(header: header, rows: rows) })
        }
    }

    @MainActor private func tablePNG(header: [String], rows: [[String]]) -> CGImage? {
        let r = ImageRenderer(content: tableGrid(header: header, rows: rows).environment(\.colorScheme, scheme).background(scheme == .dark ? Color.black : Color.white))
        r.scale = 2
        return r.cgImage
    }

    /// [threads-A] T3 : chaque ligne du tableau est lue « Row {n}: {content} ».
    static func tableRowLabels(header: [String], rows: [[String]]) -> [String] {
        ([header] + rows).enumerated().map { "Row \($0.offset + 1): " + $0.element.joined(separator: ", ") }
    }

    private func tableGrid(header: [String], rows: [[String]]) -> some View {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(Array(header.enumerated()), id: \.offset) { _, h in
                            Text(inline(h))
                                .font(.system(size: fontSize - 1, weight: .semibold))
                                .foregroundStyle(textColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                        }
                    }
                    .background(scheme == .dark ? Color(white: 0.1) : Color(white: 0.95))
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        Divider().gridCellUnsizedAxes(.horizontal)
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(inline(cell))
                                    .font(.system(size: fontSize - 1))
                                    .foregroundStyle(textColor)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                            }
                        }
                    }
                }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .accessibilityChildren {
                ForEach(Array(Self.tableRowLabels(header: header, rows: rows).enumerated()), id: \.offset) { _, label in
                    Text(label)
                }
            }
    }
}

/// Menu "Copy table" de T3 (ChatMarkdown) : copie du tableau dans cinq formats.
struct MarkdownTableCopyMenu: View {
    let header: [String]
    let rows: [[String]]
    let png: @MainActor () -> CGImage?
    @State private var copied = false

    var body: some View {
        Menu {
            Button("Copy as Markdown") { done(MarkdownView.tableMarkdown(header: header, rows: rows)) }
            Button("Copy as CSV") { done(MarkdownView.tableCSV(header: header, rows: rows)) }
            Button("Copy as HTML") { done(MarkdownView.tableHTML(header: header, rows: rows), html: MarkdownView.tableHTML(header: header, rows: rows)) }
            Button("Copy for chat apps") { done(MarkdownView.tableChat(header: header, rows: rows), html: MarkdownView.tableHTML(header: header, rows: rows)) }
            Button("Copy as PNG") { if let img = png() { fondationCopyImageToPasteboard(img); flash() } }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 11))
                .frame(width: 22, height: 22)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.secondary)
        .help(copied ? "Copied" : "Copy table")
        .accessibilityLabel(copied ? "Copied" : "Copy table")
    }

    private func done(_ text: String, html: String? = nil) {
        fondationCopyToPasteboard(text, html: html)
        flash()
    }

    private func flash() {
        copied = true
        Task { try? await Task.sleep(for: .milliseconds(1200)); copied = false }
    }
}

/// Bloc de code T3 : langue, "Wrap lines" / "Disable line wrap", "Copy code".
struct MarkdownCodeBlock: View {
    @Environment(\.colorScheme) private var scheme
    let language: String
    let code: String
    let fontSize: CGFloat
    let textColor: Color
    @Environment(\.markdownRunInTerminal) private var runInTerminal
    @State private var wrap = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(language.isEmpty ? "text" : language)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Spacer()
                if let runInTerminal, MarkdownShellLanguage.isShell(language) {
                    Button { runInTerminal(code) } label: {
                        Image(systemName: "terminal").font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Run in terminal")
                    .accessibilityLabel("Run in terminal")
                }
                Button {
                    wrap.toggle()
                } label: {
                    Image(systemName: wrap ? "text.alignleft" : "arrow.turn.down.left")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(wrap ? "Disable line wrap" : "Wrap lines")
                .accessibilityLabel(wrap ? "Disable line wrap" : "Wrap lines")
                Button {
                    fondationCopyToPasteboard(code)
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.2))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(copied ? FondationPalette.doneGreen : Color.secondary)
                .help(copied ? "Copied" : "Copy code")
                .accessibilityLabel("Copy code")
            }
            .padding(.horizontal, 12)
            .padding(.top, 7)
            .padding(.bottom, 2)

            Group {
                if wrap {
                    Text(code)
                        .font(.system(size: fontSize - 1.5, design: .monospaced))
                        .foregroundStyle(textColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                        .padding(.top, 4)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code)
                            .font(.system(size: fontSize - 1.5, design: .monospaced))
                            .foregroundStyle(textColor)
                            .fixedSize()
                            .padding(.horizontal, 12)
                            .padding(.bottom, 12)
                            .padding(.top, 4)
                    }
                }
            }
            .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(scheme == .dark ? Color(white: 0.06) : Color(white: 0.96))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
