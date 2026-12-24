import SwiftUI

/// Rendu Markdown : paragraphes, listes à puces / numérotées, cases à cocher, titres,
/// blocs de code (Copy code, Wrap lines), tableaux (Copy table ▸ Markdown / CSV),
/// liens vers des fichiers cliquables et `code` inline sur fond gris arrondi.
public struct MarkdownView: View {
    @Environment(\.openURL) private var systemOpenURL
    /// Font design, monospace font, code size and math (iOS Settings > Appearance).
    @Environment(\.markdownTextStyle) private var style
    public let source: String
    public var fontSize: CGFloat
    /// Appelé pour un lien qui pointe vers un fichier (chemin relatif, absolu ou `file://`).
    public var onOpenFile: (@MainActor (String) -> Void)?

    public init(_ source: String, fontSize: CGFloat = 14, onOpenFile: (@MainActor (String) -> Void)? = nil) {
        self.source = source
        self.fontSize = fontSize
        self.onOpenFile = onOpenFile
        followsTextSize = false
    }

    /// `textSize` is the size at the default text size, and follows the person's. `fontSize` above is
    /// the size on screen (the timeline computes its own, with the reply size of Settings).
    public init(_ source: String, textSize: CGFloat, onOpenFile: (@MainActor (String) -> Void)? = nil) {
        self.source = source
        fontSize = textSize
        self.onOpenFile = onOpenFile
        followsTextSize = true
    }

    private let followsTextSize: Bool
    private var points = TextPoints()

    struct ListItem: Hashable {
        var text: String
        /// `nil` : élément normal ; sinon case à cocher (`- [ ]` / `- [x]`).
        var checked: Bool?
        /// [threads-A] Élément indenté sous un autre.
        var nested = false
    }

    /// [threads-A] Élément numéroté : numéro dans son niveau, imbrication.
    struct NumberedItem: Hashable {
        var text: String
        var n: Int
        var nested = false
        /// Puce `-` sous un élément numéroté : affichée avec une puce, sans numéro.
        var bullet = false
    }

    enum Block: Hashable {
        case paragraph(String)
        case bullet([ListItem])
        case numbered([NumberedItem])
        /// [threads-A] Citation `>` ; `nested` pour `>>`.
        case quote(String, nested: Bool)
        /// [threads-A] Bloc `$$…$$`.
        case math(String)
        case heading(Int, String)
        case code(language: String, text: String)
        /// `aligns` : consigne de la ligne de séparation (`:---`, `:---:`, `---:`), une par colonne.
        case table(header: [String], rows: [[String]], aligns: [MarkdownTableAlign])
        /// Directive Codex `::…{artifact_kind=… display_name=… skill_directory=… skill_name=artifact-template-…}`.
        case template(ArtifactTemplate)
        /// Ligne faite d'une seule image `![alt](url)`.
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

    nonisolated static func parse(_ text: String) -> [Block] {
        var parser = MarkdownBlockParser()
        for raw in text.components(separatedBy: "\n") { parser.feed(raw) }
        return parser.finish()
    }

    // ── Export des tableaux (menu "Copy table") ──

    static func tableMarkdown(header: [String], rows: [[String]], aligns: [MarkdownTableAlign] = []) -> String {
        var lines = ["| " + header.joined(separator: " | ") + " |"]
        lines.append("| " + header.indices.map { $0 < aligns.count ? aligns[$0].marker : "---" }.joined(separator: " | ") + " |")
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

    /// TSV : colle proprement dans un tableur (tabulations et retours internes remplacés par des espaces).
    static func tableTSV(header: [String], rows: [[String]]) -> String {
        func clean(_ s: String) -> String {
            s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        }
        return ([header] + rows).map { $0.map(clean).joined(separator: "\t") }.joined(separator: "\n")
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
    /// Liens qu'un message peut ouvrir : web (http, https), mailto, fichiers (chemin ou `file://`)
    /// et routes internes sans effet de bord (`fondation://thread/<id>`, skills, modèles).
    /// Jamais `fondation://auth`, `fondation://pair`, `fondation://share`, ni un autre schéma :
    /// le texte vient d'un agent, un lien ne doit pas pouvoir connecter un compte ni lancer une app.
    public nonisolated static func isAllowedLink(_ url: URL) -> Bool {
        if filePath(for: url) != nil { return true }
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host?.isEmpty == false
        case "mailto": return true
        case "fondation": return MarkdownThreadLinks.threadId(of: url) != nil
        case MarkdownSkillReferences.scheme, MarkdownModelReferences.scheme: return true
        default: return false
        }
    }

    nonisolated static func filePath(for url: URL) -> String? {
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
        let streaming = TimelineLiveStream.shared.isStreamingText(source)
        let parsed: [Block]
        if ChatPerfFlags.streamBaseline {
            parsed = parse(source)
        } else if streaming {
            // Perf: a streaming reply parses only the lines after its last finished block
            // (`MarkdownIncrementalParse`), and the same snapshot read again (rotor, gallery) is not parsed again.
            parsed = MarkdownStreamingParses.shared.blocks(for: source, finished: false)
        } else if !MarkdownStreamingParses.shared.isEmpty {
            // The final text of a reply that streamed: finish its parse.
            parsed = MarkdownStreamingParses.shared.blocks(for: source, finished: true)
        } else {
            parsed = parse(source)
        }
        // A reply still streaming is a new text at every flush: caching each snapshot evicted the
        // finished messages. Only text that stays is kept.
        if !streaming {
            blocksCache.setObject(BlocksBox(parsed), forKey: key)
        }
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
            // Mac: a pull request link opens the app's pull request page (PullRequestLinks).
            if PullRequestLinks.openInApp(url) { return .handled }
            return MarkdownView.isAllowedLink(url) ? .systemAction : .discarded
        }
    }

    @State private var links = LinkHandler()

    public var body: some View {
        // Toujours la closure la plus récente (mutation d'une référence, pas d'invalidation).
        links.onOpenFile = onOpenFile
        let fontSize = followsTextSize ? points(fontSize) : fontSize
        // Le contenu est une vue `Equatable` (texte + taille) : quand le parent se redessine
        // (chrono d'un tour, token streamé ailleurs), SwiftUI ne réévalue plus les messages
        // inchangés.
        return Group {
            // A message of several hundred KB parsed and laid out on the main actor froze the app:
            // it shows as plain text first, formatted on demand (parsed off the main actor).
            if MarkdownLargeText.showsPlain(source) {
                MarkdownLargeTextView(source: source, fontSize: fontSize)
            } else {
                MarkdownBlocksView(source: source, fontSize: fontSize, style: style)
                    .equatable()
            }
        }
        .environment(\.openURL, links.action)
    }
}

/// Rendu des blocs d'un `MarkdownView`. Égalité = même source et même taille ; le thème
/// (`colorScheme`) passe par l'environnement et redéclenche le rendu tout seul.
struct MarkdownBlocksView: View, Equatable {
    @Environment(\.colorScheme) private var scheme
    let source: String
    let fontSize: CGFloat
    var style = MarkdownTextStyle.standard

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.fontSize == b.fontSize && a.style == b.style && a.source == b.source
    }

    /// [threads-A] Rotor VoiceOver.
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

    /// Blocks are shown in groups of this many (`MarkdownBlockGroup`).
    static let groupSize = 8

    var body: some View {
        let blocks = MarkdownView.blocks(for: source)
        return VStack(alignment: .leading, spacing: 14) {
            if ChatPerfFlags.streamBaseline {
                ForEach(Array(blocks.enumerated()), id: \.offset) { idx, block in
                    MarkdownBlockView(block: block, fontSize: fontSize, style: style)
                        .accessibilityRotorEntry(id: idx, in: rotorNS)
                }
            } else {
                // Perf: blocks go in fixed groups of `groupSize` (block i always in group i / groupSize, so no
                // view moves or is rebuilt as the reply grows), each an equatable view. A streamed chunk changes
                // only the last group, and in it only the growing block: the per-chunk diff, layout and display
                // list no longer grow with the reply. A full group of complete blocks keeps its size
                // (`MarkdownBlockSizes`); in the last group, complete blocks keep theirs. Spacing is the same as
                // a flat list (14 between any two blocks).
                let stable = TimelineLiveStream.shared.isStreamingText(source)
                    ? MarkdownStreamingParses.shared.stableCount(for: source) : blocks.count
                ForEach(Array(stride(from: 0, to: blocks.count, by: Self.groupSize)), id: \.self) { first in
                    let end = min(first + Self.groupSize, blocks.count)
                    let group = blocks[first..<end]
                    let complete = end - first == Self.groupSize && end <= stable
                    MarkdownBlockFirewall(sizeKey: complete ? MarkdownBlockSizes.key(group, fontSize: fontSize, style: style) : nil) {
                        MarkdownBlockGroup(blocks: Array(group), first: first, stable: max(0, min(stable, end) - first),
                                           fontSize: fontSize, rotor: rotorNS, style: style)
                            .equatable()
                    }
                }
            }
        }
        .accessibilityRotor("Headings") { ForEach(rotorEntries("h")) { e in AccessibilityRotorEntry(Text(e.label), id: e.id, in: rotorNS) } }
        .accessibilityRotor("Links") { ForEach(rotorEntries("l")) { e in AccessibilityRotorEntry(Text(e.label), id: e.id, in: rotorNS) } }
        .accessibilityRotor("Images") { ForEach(rotorEntries("i")) { e in AccessibilityRotorEntry(Text(e.label), id: e.id, in: rotorNS) } }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.markdownMediaGallery, MarkdownMediaGallery(message: rotorNS, entries: blocks.compactMap {
            if case .image(let alt, let url) = $0 { .init(alt: alt, url: url) } else { nil }
        }))
    }

    /// [threads-A] Chaque ligne du tableau est lue « Row {n}: {content} ».
    static func tableRowLabels(header: [String], rows: [[String]]) -> [String] {
        ([header] + rows).enumerated().map { "Row \($0.offset + 1): " + $0.element.joined(separator: ", ") }
    }
}

/// Layout boundary around one Markdown block: same size and place as the block, but its horizontal
/// explicit alignment is nil. Without it, every layout pass of a growing reply (each streamed chunk) asked
/// every block, down to each list item and text view, for its `.leading` guide (about 15 % of the main
/// thread on iOS, design/perf/chat-perf-2026-12-15.md). No block sets a horizontal guide, so the result is
/// the same; vertical guides (first text baseline) still come from the block.
///
/// `sizeKey`: a complete block of a reply that is still streaming. Its size at a width is measured once and
/// reused, so each chunk measures only the block that grows, not every block above it.
struct MarkdownBlockFirewall: Layout {
    var sizeKey: MarkdownBlockSizes.Key? = nil

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        guard let key = sizeKey, let w = proposal.width, w.isFinite, w > 0 else { return child.sizeThatFits(proposal) }
        if let size = MarkdownBlockSizes.size(key, width: w), proposal.height.map({ $0 >= size.height - 0.5 }) ?? true {
            return size
        }
        let size = child.sizeThatFits(ProposedViewSize(width: w, height: nil))
        MarkdownBlockSizes.store(key, width: w, size: size)
        return proposal.height.map { $0 >= size.height - 0.5 } ?? true ? size : child.sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? {
        nil
    }
}

/// Complete Markdown blocks shown together (`MarkdownBlocksView`): rendered again only when they change, which
/// they do not once grouped.
struct MarkdownBlockGroup: View, Equatable {
    let blocks: [MarkdownView.Block]
    /// Index of the first block in the message (accessibility rotor).
    let first: Int
    /// Leading blocks that are complete (their size is kept).
    let stable: Int
    let fontSize: CGFloat
    let rotor: Namespace.ID
    var style = MarkdownTextStyle.standard

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.first == b.first && a.stable == b.stable && a.fontSize == b.fontSize && a.rotor == b.rotor && a.style == b.style
            && a.blocks == b.blocks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { i, block in
                MarkdownBlockFirewall(sizeKey: i < stable ? MarkdownBlockSizes.key(blocks[i...i], fontSize: fontSize, style: style) : nil) {
                    MarkdownBlockView(block: block, fontSize: fontSize, style: style).equatable()
                }
                .accessibilityRotorEntry(id: first + i, in: rotor)
            }
        }
    }
}

/// Sizes of complete blocks and groups of blocks, by blocks, font size and width (`MarkdownBlockFirewall`).
/// Only blocks whose size depends on nothing but their text: a group with a code block (wrap toggle), an
/// image (loading) or a template is always measured.
enum MarkdownBlockSizes {
    struct Key: Hashable {
        let blocks: [MarkdownView.Block]
        let fontSize: CGFloat
        let style: MarkdownTextStyle
    }

    private struct Entry: Hashable {
        let key: Key
        let width: Int
    }

    /// Layout runs on the main thread.
    nonisolated(unsafe) private static var sizes: [Entry: CGSize] = [:]
    static let capacity = 512

    static func key(_ blocks: ArraySlice<MarkdownView.Block>, fontSize: CGFloat, style: MarkdownTextStyle = .standard) -> Key? {
        for block in blocks {
            switch block {
            case .paragraph, .heading, .bullet, .numbered, .quote, .math, .table: continue
            case .code, .template, .image: return nil
            }
        }
        return Key(blocks: Array(blocks), fontSize: fontSize, style: style)
    }

    static func size(_ key: Key, width: CGFloat) -> CGSize? {
        sizes[Entry(key: key, width: Int((width * 2).rounded()))]
    }

    static func store(_ key: Key, width: CGFloat, size: CGSize) {
        if sizes.count >= capacity { sizes.removeAll(keepingCapacity: true) }
        sizes[Entry(key: key, width: Int((width * 2).rounded()))] = size
    }
}

/// One block of a `MarkdownView`. Equal blocks are not rendered again: while a reply streams, only its
/// last (growing) block changes, the blocks above it keep their views and sizes.
struct MarkdownBlockView: View, Equatable {
    @Environment(\.colorScheme) private var scheme
    let block: MarkdownView.Block
    let fontSize: CGFloat
    var style = MarkdownTextStyle.standard

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.fontSize == b.fontSize && a.style == b.style && a.block == b.block
    }

    /// `inlineUncached(s)` mémorisé ; le résultat dépend aussi de la taille et du thème.
    @MainActor func inline(_ s: String) -> AttributedString {
        let key = "\(scheme == .dark ? "d" : "l")\(fontSize)|\(style.cacheKey)|\(s)" as NSString
        if let hit = MarkdownView.inlineCache.object(forKey: key) { return hit.value }
        let attr = inlineUncached(s)
        MarkdownView.inlineCache.setObject(MarkdownView.AttributedBox(attr), forKey: key)
        return attr
    }

    func inlineUncached(_ s: String) -> AttributedString {
        var attr = (try? AttributedString(
            markdown: style.inline(s),
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        )) ?? AttributedString(s)
        for run in attr.runs {
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    attr[run.range].font = style.monoFont(size: fontSize - 1.5)
                    attr[run.range].backgroundColor = scheme == .dark
                        ? Color(white: 0.16) : Color(white: 0.925)
                    attr[run.range].foregroundColor = scheme == .dark ? Color(white: 0.86) : Color(white: 0.15)
                }
                if intent.contains(.stronglyEmphasized) {
                    attr[run.range].font = style.font(size: fontSize, weight: .semibold)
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
    /// Texte sélectionnable (UITextView) : "Cite" au menu de sélection, menu sur les liens de fichier.
    @MainActor private func selectable(_ s: String, size: CGFloat, weight: UIFont.Weight = .regular, muted: Bool = false) -> some View {
        SelectableMarkdownTextIOS(text: MarkdownInlineAttributedIOS.cached(style.inline(s), size: size, weight: weight, muted: muted,
                                                                           style: style))
    }
    #endif

    #if os(macOS)
    /// Texte sélectionnable (NSTextView) : la sélection est exposée pour "Cite", les liens de fichier
    /// ont le menu contextuel. Texte attribué mémorisé (couleurs dynamiques, sans clé de thème).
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
        // NSTextView n'a pas de ligne de base pour SwiftUI : sans ce guide, une puce, un numéro ou une
        // case à cocher alignés en `.firstTextBaseline` remontaient au-dessus de la première ligne.
        let font = (attr.length > 0 ? attr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil)
            ?? NSFont.systemFont(ofSize: size, weight: weight)
        let baseline = NSLayoutManager().defaultBaselineOffset(for: font)
        return SelectableMarkdownText(text: attr)
            .alignmentGuide(.firstTextBaseline) { _ in baseline }
    }
    #endif

    /// Écart entre deux éléments de liste. Sur Mac, la vue texte (NSTextView) n'ajoute pas l'interligne
    /// sous sa dernière ligne : 6 pt redonnent le pas des lignes d'un paragraphe (environ 24 pt).
    #if os(macOS)
    private static let listItemSpacing: CGFloat = 6
    #else
    private static let listItemSpacing: CGFloat = 4
    #endif

    var body: some View {
        Group {
        switch block {
        case .paragraph(let s):
            selectable(s, size: fontSize)
        case .heading(let level, let s):
            selectable(s, size: level <= 1 ? fontSize + 4 : (level == 2 ? fontSize + 2 : fontSize), weight: .semibold)
                .padding(.top, 4)
        case .bullet(let items):
            VStack(alignment: .leading, spacing: Self.listItemSpacing) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if let checked = it.checked {
                            MarkdownTaskCheckbox(initial: checked, fontSize: fontSize)
                        } else {
                            // [threads-A] « Bullet point » / « Nested bullet point ».
                            Text(it.nested ? "◦" : "•").font(.system(size: fontSize, weight: .bold)).foregroundStyle(textColor).frame(width: 8)
                                .accessibilityLabel(it.nested ? "Nested bullet point" : "Bullet point")
                        }
                        selectable(it.text, size: fontSize, muted: it.checked == true)
                    }
                    .padding(.leading, it.nested ? 28 : 6)
                }
            }
        case .numbered(let items):
            VStack(alignment: .leading, spacing: Self.listItemSpacing) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if it.bullet {
                            Text("◦").font(.system(size: fontSize, weight: .bold)).foregroundStyle(textColor).frame(width: 8)
                                .accessibilityLabel("Nested bullet point")
                        } else {
                            // [threads-A] « List item {n} » / « Nested list item {n} ».
                            Text(verbatim: "\(it.n).").font(.system(size: fontSize)).foregroundStyle(textColor)
                                .monospacedDigit()
                                .accessibilityElement()
                                .accessibilityLabel(Text(verbatim: it.nested ? "Nested list item \(it.n)" : "List item \(it.n)"))
                        }
                        selectable(it.text, size: fontSize)
                    }
                    .padding(.leading, it.nested ? 40 : 18)
                }
            }
        case .quote(let text, let nested):
            // [threads-A] « Blockquote » / « Nested blockquote », barre à gauche.
            HStack(alignment: .top, spacing: 10) {
                if nested { RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.18)).frame(width: 3) }
                RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.25)).frame(width: 3)
                    .accessibilityHidden(true)
                selectable(text, size: fontSize, muted: false)
                    .opacity(0.85)
            }
            // The whole quote carries the name: a 3 pt bar of its own was too small a target (E2E G3).
            .accessibilityElement(children: .contain)
            .accessibilityLabel(nested ? "Nested blockquote" : "Blockquote")
            .fixedSize(horizontal: false, vertical: true)
        case .math(let tex):
            // [threads-A] Formule lue « Math: {speech} » (source TeX).
            ScrollView(.horizontal, showsIndicators: false) {
                Text(style.renderMath ? MathText.render(tex) : tex).font(.system(size: fontSize, design: .serif)).italic()
                    .foregroundStyle(textColor)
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
                MarkdownCodeBlock(language: lang, code: c, fontSize: fontSize, textColor: textColor, style: style)
            }
        case .table(let header, let rows, let aligns):
            tableView(header: header, rows: rows, aligns: aligns)
        case .template(let t):
            ArtifactTemplateCard(template: t)
        case .image(let alt, let url):
            MarkdownImageBlock(alt: alt, url: url)
        }
        }
    }

    @ViewBuilder
    private func tableView(header: [String], rows: [[String]], aligns: [MarkdownTableAlign]) -> some View {
        // Copie : bouton au survol dans le coin du tableau (Mac), menu contextuel (iOS).
        MarkdownTableBlock(header: header, rows: rows, aligns: aligns, fontSize: fontSize,
                           inline: { inline($0) }, textColor: textColor)
    }
}

/// Menu "Copy table" (ChatMarkdown) : copie du tableau dans cinq formats.
struct MarkdownTableCopyMenu: View {
    let header: [String]
    let rows: [[String]]
    var aligns: [MarkdownTableAlign] = []
    let png: @MainActor () -> CGImage?
    @State private var copied = false

    var body: some View {
        Menu {
            MarkdownTableCopyItems(header: header, rows: rows, aligns: aligns, png: png, copied: flash)
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc").glyphFont(11)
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

    private func flash() {
        copied = true
        Task { try? await Task.sleep(for: .milliseconds(1200)); copied = false }
    }
}

/// Bloc de code : langue, "Wrap lines" / "Disable line wrap", "Copy code".
struct MarkdownCodeBlock: View {
    @Environment(\.colorScheme) private var scheme
    let language: String
    let code: String
    let fontSize: CGFloat
    let textColor: Color
    var style = MarkdownTextStyle.standard
    @Environment(\.markdownRunInTerminal) private var runInTerminal
    /// Starts from Word break / Word wrap (`SharedPrefs.wordWrap`), then follows the header button.
    @State private var wrap = SharedPrefs.wrapsLines()
    @State private var copied = false

    /// [chat-ui] iPhone : code à 82 % du corps (13 pt pour 16 pt), plus de colonnes visibles avant défilement.
    /// iOS Settings > Appearance > Code font size replaces it (`MarkdownTextStyle.codeSize`).
    private var codeSize: CGFloat {
        if let fixed = style.codeSize { return fixed }
        #if os(iOS)
        return (fontSize * 0.82).rounded()
        #else
        return fontSize - 1.5
        #endif
    }
    private var radius: CGFloat {
        #if os(iOS)
        return 12
        #else
        return 8
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(language.isEmpty ? "text" : language)
                    .textFont(10.5, design: .monospaced)
                    #if os(iOS)
                    .foregroundStyle(.secondary) // tertiary failed the contrast audit at 10.5 pt (E2E G3)
                    #else
                    .foregroundStyle(.tertiary)
                    #endif
                Spacer()
                if let runInTerminal, MarkdownShellLanguage.isShell(language) {
                    Button { runInTerminal(code) } label: {
                        Image(systemName: "terminal").glyphFont(11)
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
                        .glyphFont(11)
                        .codeHeaderHitArea()
                }
                .buttonStyle(.plain)
                .codeHeaderHitAreaLayout()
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
                        .glyphFont(11)
                        .codeHeaderHitArea()
                }
                .buttonStyle(.plain)
                .codeHeaderHitAreaLayout()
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
                        .font(style.monoFont(size: codeSize))
                        .foregroundStyle(textColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                        .padding(.top, 4)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code)
                            .font(style.monoFont(size: codeSize))
                            .foregroundStyle(textColor)
                            .fixedSize()
                            .padding(.horizontal, 12)
                            .padding(.bottom, 12)
                            .padding(.top, 4)
                    }
                }
            }
            // Settings > Appearance > Font (rounded, serif) is for the text, not for code.
            .fontDesign(style.monoName == nil ? .monospaced : nil)
            .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(scheme == .dark ? Color(white: 0.06) : Color(white: 0.96))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(Color.primary.opacity(0.1), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// iOS: the small code header buttons get a 44 pt hit area (XCUITest audit, E2E G3) without
/// changing the header's layout: the label is padded, the button takes the padding back.
private extension View {
    @ViewBuilder func codeHeaderHitArea() -> some View {
        #if os(iOS)
        self.padding(16).contentShape(Rectangle())
        #else
        self
        #endif
    }

    @ViewBuilder func codeHeaderHitAreaLayout() -> some View {
        #if os(iOS)
        self.padding(-16)
        #else
        self
        #endif
    }
}
