import SwiftUI

// Blocs Markdown spéciaux de T3 (ChatMarkdown) :
// - ```mermaid : diagramme rendu, "Show code" / "Show diagram", "Expand diagram"
//   (dialogue Zoom in / Zoom out / Reset zoom / Close), "Retry" en cas d'échec ;
// - ```markdown : "Show rendered markdown" / "Show markdown source".
// T3 charge mermaid.js ; ici un moteur natif couvre les flowcharts (graph / flowchart).

// MARK: - Modèle et analyse des flowcharts Mermaid

public struct MermaidGraph: Equatable {
    public enum Shape: Equatable { case rect, round, diamond, circle }
    public struct Node: Equatable { public var id: String; public var label: String; public var shape: Shape }
    public struct Edge: Equatable { public var from: String; public var to: String; public var label: String?; public var dashed: Bool; public var arrow: Bool }
    public var horizontal: Bool
    public var nodes: [Node]
    public var edges: [Edge]

    /// Pourquoi `parse` a échoué (T3 "Unable to render diagram: <raison>").
    public static func failureReason(_ source: String) -> String {
        let head = source.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("%%") }
        guard let head else { return "the diagram is empty" }
        let kind = String(head.split(separator: " ").first ?? "")
        if !["graph", "flowchart"].contains(kind.lowercased()) { return "\(kind) diagrams are not supported here" }
        return "no nodes were found"
    }

    /// `nil` si le texte n'est pas un flowchart pris en charge (T3 : "The diagram could not be rendered.").
    public static func parse(_ source: String) -> MermaidGraph? {
        var lines = source.components(separatedBy: .newlines)
            .flatMap { $0.components(separatedBy: ";") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("%%") }
        guard let head = lines.first else { return nil }
        let parts = head.split(separator: " ").map(String.init)
        guard let kind = parts.first?.lowercased(), kind == "graph" || kind == "flowchart" else { return nil }
        let dir = parts.count > 1 ? parts[1].uppercased() : "TD"
        lines.removeFirst()
        var g = MermaidGraph(horizontal: dir == "LR" || dir == "RL", nodes: [], edges: [])
        func ensure(_ tok: String) -> String? {
            let (id, label, shape) = nodeToken(tok)
            guard !id.isEmpty else { return nil }
            if let i = g.nodes.firstIndex(where: { $0.id == id }) {
                if let label { g.nodes[i].label = label; g.nodes[i].shape = shape }
            } else {
                g.nodes.append(Node(id: id, label: label ?? id, shape: shape))
            }
            return id
        }
        let arrows = ["-.->", "==>", "-->", "---", "-.-", "->"]
        for line in lines {
            let low = line.lowercased()
            if low.hasPrefix("subgraph") || low == "end" || low.hasPrefix("classdef") || low.hasPrefix("class ")
                || low.hasPrefix("style ") || low.hasPrefix("linkstyle") || low.hasPrefix("click ") { continue }
            var rest = line
            var prev: String?
            var pending: (label: String?, dashed: Bool, arrow: Bool)?
            while !rest.isEmpty {
                // Repère la prochaine flèche hors des crochets de libellé.
                var hit: (Range<String.Index>, String)?
                var depth = 0
                var i = rest.startIndex
                scan: while i < rest.endIndex {
                    let c = rest[i]
                    if "[({".contains(c) { depth += 1 } else if "])}".contains(c) { depth = max(0, depth - 1) }
                    if depth == 0 {
                        for a in arrows where rest[i...].hasPrefix(a) {
                            hit = (i..<rest.index(i, offsetBy: a.count), a); break scan
                        }
                    }
                    i = rest.index(after: i)
                }
                let tok = String(hit.map { rest[..<$0.0.lowerBound] } ?? rest[...]).trimmingCharacters(in: .whitespaces)
                if let id = ensure(tok) {
                    if let p = prev, let e = pending { g.edges.append(Edge(from: p, to: id, label: e.label, dashed: e.dashed, arrow: e.arrow)) }
                    prev = id
                } else if hit == nil, !tok.isEmpty { return nil }
                guard let (range, a) = hit else { break }
                rest = String(rest[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                var label: String?
                if rest.hasPrefix("|"), let end = rest.dropFirst().firstIndex(of: "|") {
                    label = String(rest[rest.index(after: rest.startIndex)..<end])
                    rest = String(rest[rest.index(after: end)...]).trimmingCharacters(in: .whitespaces)
                }
                pending = (label, a.contains("."), a.hasSuffix(">"))
            }
        }
        return g.nodes.isEmpty ? nil : g
    }

    static func nodeToken(_ raw: String) -> (String, String?, Shape) {
        let t = raw.trimmingCharacters(in: .whitespaces)
        let pairs: [(String, String, Shape)] = [("((", "))", .circle), ("([", "])", .round), ("[", "]", .rect), ("(", ")", .round), ("{", "}", .diamond)]
        for (open, close, shape) in pairs {
            if let r = t.range(of: open), t.hasSuffix(close) {
                let id = String(t[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                var label = String(t[r.upperBound..<t.index(t.endIndex, offsetBy: -close.count)])
                if label.hasPrefix("\""), label.hasSuffix("\""), label.count >= 2 { label = String(label.dropFirst().dropLast()) }
                return (id, label, shape)
            }
        }
        let ok = t.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return (ok ? t : "", nil, .rect)
    }

    /// Mise en couches (plus long chemin) : rang par nœud, ordre dans le rang.
    public func layout() -> [String: (rank: Int, slot: Int)] {
        // Arêtes retour (cycles) repérées par DFS, ignorées pour le classement.
        var back = Set<Int>()
        var state: [String: Int] = [:]  // 1 en cours, 2 fini
        func dfs(_ id: String) {
            state[id] = 1
            for (i, e) in edges.enumerated() where e.from == id {
                if state[e.to] == 1 { back.insert(i) } else if state[e.to] == nil { dfs(e.to) }
            }
            state[id] = 2
        }
        for n in nodes where state[n.id] == nil { dfs(n.id) }
        var rank: [String: Int] = [:]
        for n in nodes { rank[n.id] = 0 }
        for _ in 0..<nodes.count {
            var changed = false
            for (i, e) in edges.enumerated() where e.from != e.to && !back.contains(i) {
                let r = (rank[e.from] ?? 0) + 1
                if r > (rank[e.to] ?? 0) { rank[e.to] = r; changed = true }
            }
            if !changed { break }
        }
        var slots: [Int: Int] = [:]
        var out: [String: (Int, Int)] = [:]
        for n in nodes {
            let r = rank[n.id] ?? 0
            out[n.id] = (r, slots[r, default: 0])
            slots[r, default: 0] += 1
        }
        return out
    }
}

// MARK: - Rendu natif

struct MermaidDiagramView: View {
    @Environment(\.colorScheme) private var scheme
    let graph: MermaidGraph
    var scale: CGFloat = 1

    private let nodeW: CGFloat = 132, nodeH: CGFloat = 40, gapMain: CGFloat = 56, gapCross: CGFloat = 28

    private var placed: [String: CGRect] {
        let lay = graph.layout()
        let maxSlots = Dictionary(grouping: lay.values, by: { $0.rank }).mapValues(\.count)
        let widest = CGFloat(maxSlots.values.max() ?? 1)
        var out: [String: CGRect] = [:]
        for (id, p) in lay {
            let count = CGFloat(maxSlots[p.rank] ?? 1)
            let offset = (widest - count) / 2
            let cross = (CGFloat(p.slot) + offset)
            if graph.horizontal {
                out[id] = CGRect(x: CGFloat(p.rank) * (nodeW + gapMain), y: cross * (nodeH + gapCross), width: nodeW, height: nodeH)
            } else {
                out[id] = CGRect(x: cross * (nodeW + gapCross), y: CGFloat(p.rank) * (nodeH + gapMain), width: nodeW, height: nodeH)
            }
        }
        return out
    }

    var body: some View {
        let rects = placed
        let hasBack = graph.edges.contains { e in
            guard let a = rects[e.from], let b = rects[e.to] else { return false }
            return graph.horizontal ? b.minX < a.minX : b.minY < a.minY
        }
        let w = (rects.values.map(\.maxX).max() ?? 0) + 2 + (hasBack && !graph.horizontal ? 60 : 0)
        let h = (rects.values.map(\.maxY).max() ?? 0) + 2 + (hasBack && graph.horizontal ? 50 : 0)
        let fg = scheme == .dark ? Color(white: 0.86) : Color(white: 0.15)
        let stroke = scheme == .dark ? Color(white: 0.45) : Color(white: 0.55)
        let fill = scheme == .dark ? Color(white: 0.12) : Color(white: 0.97)
        ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in
                for e in graph.edges {
                    guard let a = rects[e.from], let b = rects[e.to] else { continue }
                    // Arête retour (vers un rang antérieur) : courbe sur le côté.
                    let isBack = graph.horizontal ? b.minX < a.minX : b.minY < a.minY
                    var p1 = graph.horizontal ? CGPoint(x: a.maxX, y: a.midY) : CGPoint(x: a.midX, y: a.maxY)
                    var p2 = graph.horizontal ? CGPoint(x: b.minX, y: b.midY) : CGPoint(x: b.midX, y: b.minY)
                    var path = Path()
                    if isBack {
                        p1 = graph.horizontal ? CGPoint(x: a.midX, y: a.maxY) : CGPoint(x: a.maxX, y: a.midY)
                        p2 = graph.horizontal ? CGPoint(x: b.midX, y: b.maxY) : CGPoint(x: b.maxX, y: b.midY)
                        let bulge: CGFloat = 46
                        let c1 = graph.horizontal ? CGPoint(x: p1.x, y: p1.y + bulge) : CGPoint(x: p1.x + bulge, y: p1.y)
                        let c2 = graph.horizontal ? CGPoint(x: p2.x, y: p2.y + bulge) : CGPoint(x: p2.x + bulge, y: p2.y)
                        path.move(to: p1); path.addCurve(to: p2, control1: c1, control2: c2)
                        // La flèche suit la tangente d'arrivée.
                        p1 = c2
                    } else {
                        path.move(to: p1); path.addLine(to: p2)
                    }
                    ctx.stroke(path, with: .color(stroke), style: StrokeStyle(lineWidth: 1.3, dash: e.dashed ? [4, 3] : []))
                    if e.arrow {
                        let ang = atan2(p2.y - p1.y, p2.x - p1.x)
                        var head = Path()
                        head.move(to: p2)
                        head.addLine(to: CGPoint(x: p2.x - 8 * cos(ang - 0.4), y: p2.y - 8 * sin(ang - 0.4)))
                        head.addLine(to: CGPoint(x: p2.x - 8 * cos(ang + 0.4), y: p2.y - 8 * sin(ang + 0.4)))
                        head.closeSubpath()
                        ctx.fill(head, with: .color(stroke))
                    }
                    if let l = e.label, !l.isEmpty {
                        var mid = CGPoint(x: (p1.x + p2.x) / 2, y: (p1.y + p2.y) / 2)
                        if isBack { mid = graph.horizontal ? CGPoint(x: (a.midX + b.midX) / 2, y: max(a.maxY, b.maxY) + 30) : CGPoint(x: max(a.maxX, b.maxX) + 30, y: (a.midY + b.midY) / 2) }
                        ctx.draw(Text(l).font(.system(size: 10.5)).foregroundColor(fg), at: mid)
                    }
                }
            }
            .frame(width: w, height: h)
            ForEach(graph.nodes, id: \.id) { n in
                if let r = rects[n.id] {
                    nodeShape(n.shape)
                        .fill(fill)
                        .overlay(nodeShape(n.shape).stroke(stroke, lineWidth: 1.2))
                        .overlay(Text(n.label).font(.system(size: 11.5)).foregroundStyle(fg)
                            .multilineTextAlignment(.center).lineLimit(2).padding(.horizontal, 6))
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                }
            }
        }
        .frame(width: w, height: h, alignment: .topLeading)
        .scaleEffect(scale, anchor: .center)
        .frame(width: w * scale, height: h * scale)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Mermaid diagram")
    }

    private func nodeShape(_ s: MermaidGraph.Shape) -> AnyShape {
        switch s {
        case .rect: AnyShape(RoundedRectangle(cornerRadius: 4))
        case .round: AnyShape(Capsule())
        case .circle: AnyShape(Ellipse())
        case .diamond: AnyShape(DiamondShape())
        }
    }
}

private struct DiamondShape: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.midX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
            p.addLine(to: CGPoint(x: r.midX, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.midY)); p.closeSubpath()
        }
    }
}

// MARK: - Blocs

/// Bloc ```mermaid de T3 : diagramme par défaut, "Show code" / "Show diagram", "Expand diagram".
struct MermaidCodeBlock: View {
    @Environment(\.colorScheme) private var scheme
    let code: String
    let fontSize: CGFloat
    let textColor: Color
    @State private var showCode = false
    @State private var expanded = false
    @State private var attempt = 0

    var body: some View {
        let graph = attempt >= 0 ? MermaidGraph.parse(code) : nil
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                #if os(iOS)
                Text("Mermaid").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                #else
                Text("mermaid").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                #endif
                Spacer()
                headerButton(showCode ? "Show diagram" : "Show code", showCode ? "point.3.connected.trianglepath.dotted" : "chevron.left.forwardslash.chevron.right") {
                    showCode.toggle()
                }
                headerButton("Copy code", "doc.on.doc") { fondationCopyToPasteboard(code) }
            }
            .padding(.horizontal, 12).padding(.top, 7).padding(.bottom, 2)

            if showCode {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code).font(.system(size: fontSize - 1.5, design: .monospaced)).foregroundStyle(textColor)
                        .fixedSize().padding(.horizontal, 12).padding(.vertical, 8)
                }
                .textSelection(.enabled)
            } else if let graph {
                Button { expanded = true } label: {
                    MermaidDiagramView(graph: graph).padding(12)
                        .frame(maxWidth: .infinity, alignment: .center)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #if os(iOS)
                // MermaidCodeBlock.tsx (app iOS T3).
                .accessibilityLabel("Mermaid diagram")
                .accessibilityHint("Opens the diagram full screen")
                #else
                .accessibilityLabel("Expand diagram")
                #endif
                .help("Expand diagram")
                .sheet(isPresented: $expanded) { DiagramZoomSheet(graph: graph) }
            } else {
                HStack(spacing: 10) {
                    Text("Unable to render diagram: \(MermaidGraph.failureReason(code))").font(.system(size: 12)).foregroundStyle(.secondary)
                    Button("Retry") { attempt += 1 }.controlSize(.small)
                }
                .padding(12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(scheme == .dark ? Color(white: 0.06) : Color(white: 0.96))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func headerButton(_ label: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 11)) }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help(label).accessibilityLabel(label)
    }
}

/// Dialogue plein écran du diagramme : Zoom in / Zoom out / Reset zoom / Close.
struct DiagramZoomSheet: View {
    @Environment(\.dismiss) private var dismiss
    let graph: MermaidGraph
    @State private var scale: CGFloat = 1

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Mermaid diagram").font(.system(size: 13, weight: .semibold))
                Spacer()
                tool("Zoom out", "minus.magnifyingglass") { scale = max(0.25, scale / 1.25) }
                tool("Reset zoom", "arrow.counterclockwise") { scale = 1 }
                tool("Zoom in", "plus.magnifyingglass") { scale = min(6, scale * 1.25) }
                tool("Close", "xmark") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            ScrollView([.horizontal, .vertical]) {
                MermaidDiagramView(graph: graph, scale: scale).padding(24)
            }
        }
        .frame(minWidth: 640, minHeight: 460)
    }

    private func tool(_ label: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 22, height: 22) }
            .buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
}

/// Bloc ```markdown de T3 : source par défaut, "Show rendered markdown" / "Show markdown source".
struct MarkdownFenceBlock: View {
    let language: String
    let code: String
    let fontSize: CGFloat
    let textColor: Color
    @State private var rendered = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if rendered {
                MarkdownBlocksView(source: code, fontSize: fontSize)
                    .padding(12)
                    .padding(.top, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1), lineWidth: 1))
            } else {
                MarkdownCodeBlock(language: language, code: code, fontSize: fontSize, textColor: textColor)
            }
            let label = rendered ? "Show markdown source" : "Show rendered markdown"
            Button { rendered.toggle() } label: {
                Image(systemName: rendered ? "chevron.left.forwardslash.chevron.right" : "eye").font(.system(size: 11))
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help(label).accessibilityLabel(label)
            .padding(.top, 7).padding(.trailing, rendered ? 12 : 60)
        }
    }
}

/// Case à cocher d'une liste de tâches (T3 : input checkbox "Toggle task").
struct MarkdownTaskCheckbox: View {
    let initial: Bool
    let fontSize: CGFloat
    @State private var override: Bool?

    var body: some View {
        let checked = override ?? initial
        Button { override = !checked } label: {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: fontSize - 1))
                .foregroundStyle(checked ? FondationPalette.doneGreen : Color.secondary)
                .frame(width: 14)
                #if os(iOS)
                .padding(15).contentShape(Rectangle()) // 44 pt target, same layout (E2E G3)
                #endif
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .padding(-15)
        #endif
        .accessibilityLabel("Toggle task")
        .accessibilityValue(checked ? "checked" : "unchecked")
    }
}

// MARK: - "Run in terminal" (blocs shell)

private struct MarkdownRunInTerminalKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String) -> Void)? = nil
}

public extension EnvironmentValues {
    /// T3 : bouton "Run in terminal" des blocs de code shell. Nil : bouton masqué (iOS, lecture seule).
    var markdownRunInTerminal: (@MainActor (String) -> Void)? {
        get { self[MarkdownRunInTerminalKey.self] }
        set { self[MarkdownRunInTerminalKey.self] = newValue }
    }
}

enum MarkdownShellLanguage {
    static func isShell(_ lang: String) -> Bool {
        ["sh", "bash", "zsh", "shell", "console", "shellscript", "fish"].contains(lang.lowercased())
    }
}

// MARK: - Plan "Save to workspace"

private struct PlanSaveToWorkspaceKey: EnvironmentKey {
    static let defaultValue: (@MainActor (_ path: String, _ content: String) -> Void)? = nil
}

public extension EnvironmentValues {
    /// T3 Plan actions ▸ "Save to workspace". Nil : entrée masquée.
    var planSaveToWorkspace: (@MainActor (_ path: String, _ content: String) -> Void)? {
        get { self[PlanSaveToWorkspaceKey.self] }
        set { self[PlanSaveToWorkspaceKey.self] = newValue }
    }
}

/// Dialogue T3 "Save to workspace" : champ "Workspace path", Cancel / Save.
struct PlanSaveToWorkspaceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var path: String
    let onSave: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save to workspace").font(.system(size: 15, weight: .semibold))
            TextField("Workspace path", text: $path)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Workspace path")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { onSave(path); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 380)
    }
}
