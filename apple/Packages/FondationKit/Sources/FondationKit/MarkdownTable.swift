import SwiftUI

/// Alignement d'une colonne de tableau Markdown, lu sur la ligne de séparation
/// (`:---` gauche, `:---:` centre, `---:` droite, `---` sans consigne).
enum MarkdownTableAlign: Hashable, Sendable {
    case none, leading, center, trailing

    static func parse(_ cell: String) -> MarkdownTableAlign {
        let c = cell.trimmingCharacters(in: .whitespaces)
        switch (c.hasPrefix(":"), c.hasSuffix(":")) {
        case (true, true): return .center
        case (false, true): return .trailing
        case (true, false): return .leading
        default: return .none
        }
    }

    var marker: String {
        switch self {
        case .none: return "---"
        case .leading: return ":---"
        case .center: return ":---:"
        case .trailing: return "---:"
        }
    }
}

/// Analyse des colonnes : alignement effectif, colonne numérique, colonne qui peut se replier.
enum MarkdownTableColumns {
    /// Cellule faite d'un seul `code` inline (chemins, commandes) : ne se replie pas.
    static func isCode(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2, t.hasPrefix("`"), t.hasSuffix("`") else { return false }
        return !t.dropFirst().dropLast().contains("`")
    }

    /// Nombre lisible : signe, devise, séparateurs de milliers, décimales, unité courte.
    static func isNumeric(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "*", with: "")
        guard !t.isEmpty else { return false }
        return t.range(of: #"^[+\-−~≈]?[$€£¥]?\d[\d,\u{00A0} ]*(\.\d+)?\s*(%|‰|x|×|ms|µs|ns|s|min|h|k|K|M|B|G|T|KB|MB|GB|TB|fps|pt|px)?$"#,
                       options: .regularExpression) != nil
    }

    static func numeric(rows: [[String]], column c: Int) -> Bool {
        let cells = rows.compactMap { c < $0.count ? $0[c] : nil }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return !cells.isEmpty && cells.allSatisfy(isNumeric)
    }

    /// Colonne de texte libre : seule sorte de colonne autorisée à se replier sur plusieurs lignes.
    static func compressible(rows: [[String]], column c: Int) -> Bool {
        let cells = rows.compactMap { c < $0.count ? $0[c] : nil }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if cells.isEmpty { return true }
        return !cells.allSatisfy { isCode($0) || isNumeric($0) }
    }

    /// Alignement affiché : celui du Markdown s'il est donné, sinon droite pour une colonne numérique.
    static func effective(_ aligns: [MarkdownTableAlign], rows: [[String]], column c: Int) -> MarkdownTableAlign {
        let a = c < aligns.count ? aligns[c] : .none
        if a != .none { return a }
        return numeric(rows: rows, column: c) ? .trailing : .leading
    }
}

/// Mise en page d'un tableau : largeur de colonne mesurée sur le contenu, repli des seules colonnes
/// de texte (les plus larges d'abord), alignement sur la première ligne de base de chaque rangée,
/// fond d'en-tête et séparateurs posés comme des sous-vues.
///
/// Proposition de largeur indéfinie (taille idéale, `ScrollView`) : chaque colonne à sa largeur
/// minimale, ce qui permet à `ViewThatFits` de choisir entre la version ajustée et le défilement.
struct MarkdownTableLayout: Layout {
    enum Role: Equatable {
        case cell(row: Int, column: Int)
        case headerFill
        /// Séparateur sous la rangée `row` (0 = en-tête).
        case divider(row: Int)
    }

    struct RoleKey: LayoutValueKey {
        static let defaultValue: Role = .headerFill
    }

    let columns: Int
    let rows: Int
    let compressible: [Bool]
    let aligns: [MarkdownTableAlign]
    var padH: CGFloat = 10
    var padV: CGFloat = 8
    /// Largeur sous laquelle une colonne de texte ne se replie plus (le tableau défile alors).
    var minTextColumn: CGFloat = 140
    /// Version qui défile : largeur de confort d'une colonne de texte (au lieu de son minimum).
    var scrolling = false
    var comfortableTextColumn: CGFloat = 260
    /// Largeur au-delà de laquelle même une colonne de code ou de nombres se replie.
    var maxRigidColumn: CGFloat = 280
    /// Retrait des séparateurs de rangées (l'en-tête garde un trait pleine largeur).
    var dividerInset: CGFloat = 10

    struct Cache {
        var natural: [CGFloat]
        var minimum: [CGFloat]
        var comfortable: [CGFloat]
    }

    func makeCache(subviews: Subviews) -> Cache {
        var natural = Array(repeating: 2 * padH, count: columns)
        for sv in subviews {
            guard case let .cell(_, c) = sv[RoleKey.self], c < columns else { continue }
            let w = ceil(sv.sizeThatFits(.unspecified).width) + 2 * padH
            natural[c] = max(natural[c], w)
        }
        let minimum = natural.enumerated().map { c, w in
            min(w, compressible[c] ? minTextColumn : maxRigidColumn)
        }
        let comfortable = natural.enumerated().map { c, w in
            min(w, compressible[c] ? max(minTextColumn, comfortableTextColumn) : maxRigidColumn)
        }
        return Cache(natural: natural, minimum: minimum, comfortable: comfortable)
    }

    /// Largeurs de colonnes pour une largeur disponible : naturelles si elles tiennent, sinon les
    /// colonnes les plus larges descendent à un même niveau (jamais sous leur minimum).
    func widths(_ available: CGFloat?, _ cache: Cache) -> [CGFloat] {
        guard let avail = available, avail.isFinite else { return scrolling ? cache.comfortable : cache.minimum }
        if scrolling { return cache.comfortable }
        let nat = cache.natural, mins = cache.minimum
        if nat.reduce(0, +) <= avail { return nat }
        if mins.reduce(0, +) >= avail { return mins }
        func total(_ level: CGFloat) -> CGFloat {
            zip(nat, mins).reduce(0) { $0 + max($1.1, min($1.0, level)) }
        }
        var lo: CGFloat = 0, hi = nat.max() ?? 0
        for _ in 0..<40 {
            let mid = (lo + hi) / 2
            if total(mid) > avail { hi = mid } else { lo = mid }
        }
        return zip(nat, mins).map { floor(max($0.1, min($0.0, lo))) }
    }

    private struct Measure {
        var widths: [CGFloat]
        var rowTops: [CGFloat]
        var rowHeights: [CGFloat]
        /// Décalage vertical de chaque cellule (index de sous-vue) dans sa rangée.
        var offsets: [Int: CGFloat]
        var sizes: [Int: CGSize]
        var total: CGSize
    }

    private func measure(_ proposal: ProposedViewSize, _ subviews: Subviews, _ cache: Cache) -> Measure {
        let widths = widths(proposal.width, cache)
        var sizes: [Int: CGSize] = [:]
        var baselines: [Int: CGFloat] = [:]
        var rowOf: [Int: Int] = [:]
        var rowBaseline = Array(repeating: CGFloat(0), count: rows)
        for (i, sv) in subviews.enumerated() {
            guard case let .cell(r, c) = sv[RoleKey.self], r < rows, c < columns else { continue }
            let p = ProposedViewSize(width: max(0, widths[c] - 2 * padH), height: nil)
            let d = sv.dimensions(in: p)
            sizes[i] = CGSize(width: d.width, height: d.height)
            baselines[i] = d[VerticalAlignment.firstTextBaseline]
            rowOf[i] = r
            rowBaseline[r] = max(rowBaseline[r], d[VerticalAlignment.firstTextBaseline])
        }
        var offsets: [Int: CGFloat] = [:]
        var content = Array(repeating: CGFloat(0), count: rows)
        for (i, r) in rowOf {
            let off = rowBaseline[r] - (baselines[i] ?? 0)
            offsets[i] = off
            content[r] = max(content[r], off + (sizes[i]?.height ?? 0))
        }
        var tops: [CGFloat] = [], heights: [CGFloat] = [], y: CGFloat = 0
        for r in 0..<rows {
            let h = ceil(content[r] + 2 * padV)
            tops.append(y); heights.append(h); y += h
        }
        return Measure(widths: widths, rowTops: tops, rowHeights: heights, offsets: offsets, sizes: sizes,
                       total: CGSize(width: widths.reduce(0, +), height: y))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        measure(proposal, subviews, cache).total
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let m = measure(ProposedViewSize(width: bounds.width, height: nil), subviews, cache)
        var xs: [CGFloat] = [], x = bounds.minX
        for w in m.widths { xs.append(x); x += w }
        let hairline: CGFloat = 1
        for (i, sv) in subviews.enumerated() {
            switch sv[RoleKey.self] {
            case .headerFill:
                let h = m.rowHeights.first ?? 0
                sv.place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                         proposal: ProposedViewSize(width: m.total.width, height: h))
            case let .divider(r):
                guard r < rows - 1 else {
                    sv.place(at: .zero, proposal: .zero)
                    continue
                }
                let inset = r == 0 ? 0 : dividerInset
                let y = bounds.minY + m.rowTops[r] + m.rowHeights[r] - hairline / 2
                sv.place(at: CGPoint(x: bounds.minX + inset, y: y), anchor: .leading,
                         proposal: ProposedViewSize(width: max(0, m.total.width - 2 * inset), height: hairline))
            case let .cell(r, c):
                guard r < rows, c < columns, let size = m.sizes[i] else {
                    sv.place(at: .zero, proposal: .zero)
                    continue
                }
                let inner = max(0, m.widths[c] - 2 * padH)
                let left = xs[c] + padH
                let cx: CGFloat
                switch c < aligns.count ? aligns[c] : .leading {
                case .trailing: cx = left + inner - size.width
                case .center: cx = left + (inner - size.width) / 2
                default: cx = left
                }
                let cy = bounds.minY + m.rowTops[r] + padV + (m.offsets[i] ?? 0)
                sv.place(at: CGPoint(x: cx, y: cy), anchor: .topLeading,
                         proposal: ProposedViewSize(width: inner, height: nil))
            }
        }
    }
}

/// Tableau Markdown d'une réponse : conteneur arrondi au trait fin, en-tête discret, colonnes à la
/// largeur du contenu, défilement horizontal quand le minimum des colonnes dépasse la largeur.
/// Copie (Markdown, TSV, CSV, HTML, chat, PNG) au survol sur Mac, au menu contextuel sur iOS.
struct MarkdownTableBlock: View {
    @Environment(\.colorScheme) private var scheme
    let header: [String]
    let rows: [[String]]
    let aligns: [MarkdownTableAlign]
    let fontSize: CGFloat
    let inline: (String) -> AttributedString
    let textColor: Color
    /// Rendu fixe pour `ImageRenderer` (qui ne dessine pas le contenu d'un `ScrollView`).
    var snapshot = false
    @State private var hovering = false

    private var radius: CGFloat {
        #if os(iOS)
        return 12
        #else
        return 8
        #endif
    }

    private var cellSize: CGFloat { fontSize - 1 }
    private var columns: Int { header.count }
    private var effectiveAligns: [MarkdownTableAlign] {
        (0..<columns).map { MarkdownTableColumns.effective(aligns, rows: rows, column: $0) }
    }
    private var numericColumns: [Bool] {
        (0..<columns).map { MarkdownTableColumns.numeric(rows: rows, column: $0) }
    }

    private var headerFill: Color {
        #if os(iOS)
        return .clear // iPhone/iPad calm table: muted header text alone, no band
        #else
        return scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.03)
        #endif
    }

    private var borderWidth: CGFloat {
        #if os(iOS)
        return 0.5
        #else
        return 1
        #endif
    }

    private func textAlignment(_ a: MarkdownTableAlign) -> TextAlignment {
        switch a {
        case .trailing: return .trailing
        case .center: return .center
        default: return .leading
        }
    }

    /// Le tableau seul, sans conteneur (aussi utilisé pour "Copy as PNG").
    var grid: some View { grid(scrolling: false) }

    func grid(scrolling: Bool) -> some View {
        let aligns = effectiveAligns
        let numeric = numericColumns
        return MarkdownTableLayout(
            columns: columns,
            rows: rows.count + 1,
            compressible: (0..<columns).map { MarkdownTableColumns.compressible(rows: rows, column: $0) },
            aligns: aligns,
            scrolling: scrolling
        ) {
            Rectangle().fill(headerFill)
                .layoutValue(key: MarkdownTableLayout.RoleKey.self, value: .headerFill)
            ForEach(Array(header.enumerated()), id: \.offset) { c, h in
                Text(inline(h))
                    .font(.system(size: cellSize, weight: .medium))
                    .foregroundStyle(FStyle.fgMuted(scheme))
                    .lineSpacing(cellSize * 0.3)
                    .multilineTextAlignment(textAlignment(aligns[c]))
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutValue(key: MarkdownTableLayout.RoleKey.self, value: .cell(row: 0, column: c))
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                ForEach(Array(row.prefix(columns).enumerated()), id: \.offset) { c, cell in
                    Text(inline(cell))
                        .font(.system(size: cellSize))
                        .tabularDigits(numeric[c])
                        .foregroundStyle(textColor)
                        // Même interligne que les paragraphes (`ReadingMetrics.lineSpacing`).
                        .lineSpacing(cellSize * ReadingMetrics.lineSpacing)
                        .multilineTextAlignment(textAlignment(aligns[c]))
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutValue(key: MarkdownTableLayout.RoleKey.self, value: .cell(row: r + 1, column: c))
                }
            }
            ForEach(0..<(rows.count), id: \.self) { r in
                Rectangle().fill(r == 0 ? FStyle.hairline(scheme) : FStyle.divider(scheme))
                    .layoutValue(key: MarkdownTableLayout.RoleKey.self, value: .divider(row: r))
            }
        }
    }

    private var container: RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }

    var body: some View {
        framed
            #if os(macOS)
            .overlay(alignment: .topTrailing) {
                if hovering && !snapshot {
                    MarkdownTableCopyMenu(header: header, rows: rows, aligns: aligns, png: pngImage)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(FStyle.hairline(scheme), lineWidth: 0.5))
                        .padding(5)
                        .transition(.opacity)
                }
            }
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
            #else
            .contextMenu { MarkdownTableCopyItems(header: header, rows: rows, aligns: aligns, png: pngImage) }
            #endif
            .accessibilityElement(children: .contain)
            .accessibilityChildren {
                // Stacked rows that keep their full text: one line each, laid out in the table's
                // width, read as clipped text (XCUITest audit, E2E G3).
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(MarkdownBlocksView.tableRowLabels(header: header, rows: rows).enumerated()), id: \.offset) { _, label in
                        Text(label).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
    }

    @ViewBuilder private var framed: some View {
        if snapshot {
            // ImageRenderer : version ajustée si elle tient, sinon début du tableau coupé au bord.
            ViewThatFits(in: .horizontal) {
                styled(grid)
                styled(grid(scrolling: true).fixedSize().frame(maxWidth: .infinity, alignment: .leading).clipped())
            }
        } else {
            ViewThatFits(in: .horizontal) {
                styled(grid)
                styled(
                    ScrollView(.horizontal, showsIndicators: true) { grid(scrolling: true).fixedSize() }
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                )
            }
        }
    }

    private func styled(_ v: some View) -> some View {
        v.clipShape(container)
            .overlay(container.strokeBorder(FStyle.hairline(scheme), lineWidth: borderWidth))
    }

    @MainActor private func pngImage() -> CGImage? {
        let r = ImageRenderer(content: styled(grid)
            .padding(1)
            .environment(\.colorScheme, scheme)
            .background(scheme == .dark ? Color.black : Color.white))
        r.proposedSize = ProposedViewSize(width: 1600, height: nil)
        r.scale = 2
        return r.cgImage
    }
}

private extension View {
    @ViewBuilder func tabularDigits(_ on: Bool) -> some View {
        if on { self.monospacedDigit() } else { self }
    }
}

/// Entrées du menu de copie d'un tableau (menu du bouton sur Mac, menu contextuel sur iOS).
struct MarkdownTableCopyItems: View {
    let header: [String]
    let rows: [[String]]
    var aligns: [MarkdownTableAlign] = []
    let png: @MainActor () -> CGImage?
    var copied: (() -> Void)? = nil

    var body: some View {
        Button("Copy as Markdown") { done(MarkdownView.tableMarkdown(header: header, rows: rows, aligns: aligns)) }
        Button("Copy as TSV") { done(MarkdownView.tableTSV(header: header, rows: rows)) }
        Button("Copy as CSV") { done(MarkdownView.tableCSV(header: header, rows: rows)) }
        Button("Copy as HTML") { done(MarkdownView.tableHTML(header: header, rows: rows), html: MarkdownView.tableHTML(header: header, rows: rows)) }
        Button("Copy for chat apps") { done(MarkdownView.tableChat(header: header, rows: rows), html: MarkdownView.tableHTML(header: header, rows: rows)) }
        Button("Copy as PNG") { if let img = png() { fondationCopyImageToPasteboard(img); copied?() } }
    }

    private func done(_ text: String, html: String? = nil) {
        fondationCopyToPasteboard(text, html: html)
        copied?()
    }
}
