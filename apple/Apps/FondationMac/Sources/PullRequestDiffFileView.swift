import AppKit
import FondationKit
import SwiftUI

/// One file of a pull request diff, stacked or split. With Wrap off, each hunk scrolls sideways so
/// long lines stay readable: the lines keep their natural width (at least the visible width, so the
/// added and removed backgrounds span the row), and review threads under a line keep the visible width.
struct PrDiffFileView: View {
    @Environment(\.colorScheme) private var scheme
    let file: DiffFile
    @Binding var collapsed: Bool
    var wrap = false
    var split = false
    var hideWhitespace = false
    var onAddToReview: ((String, DiffLine) -> Void)? = nil
    var onAddToAgent: ((String, String) -> Void)? = nil
    var onFixInThread: ((String, String) -> Void)? = nil
    /// Fils de revue et commentaires en attente sous une ligne (annotations).
    var annotation: ((DiffLine) -> AnyView?)? = nil
    /// Fils de ce fichier dont la ligne n'est pas dans le diff affiché.
    var footer: AnyView? = nil
    /// Width of the file card on screen, the minimum width of a line when Wrap is off.
    @State private var visibleWidth: CGFloat = 0

    init(file: DiffFile, collapsed: Binding<Bool> = .constant(false), wrap: Bool = false, split: Bool = false, hideWhitespace: Bool = false,
         onAddToReview: ((String, DiffLine) -> Void)? = nil, onAddToAgent: ((String, String) -> Void)? = nil, onFixInThread: ((String, String) -> Void)? = nil,
         annotation: ((DiffLine) -> AnyView?)? = nil, footer: AnyView? = nil) {
        self.file = file; self._collapsed = collapsed; self.wrap = wrap; self.split = split; self.hideWhitespace = hideWhitespace
        self.onAddToReview = onAddToReview; self.onAddToAgent = onAddToAgent; self.onFixInThread = onFixInThread
        self.annotation = annotation; self.footer = footer
    }

    private var hunks: [DiffHunk] { hideWhitespace ? prHideWhitespace(file) : file.hunks }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { collapsed.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .semibold))
                    Text(file.path).font(.system(size: 12, weight: .medium, design: .monospaced)).lineLimit(1)
                    Text(file.status).font(.system(size: 10.5)).foregroundStyle(FStyle.textDim(scheme))
                    Spacer()
                    Text("+\(file.added)").foregroundStyle(FStyle.diffAdded)
                    Text("-\(file.removed)").foregroundStyle(FStyle.diffRemoved)
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(AU.fg(scheme))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(FStyle.pill(scheme).opacity(0.6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(collapsed ? "Expand diff \(file.path)" : "Collapse diff \(file.path)")
            if !collapsed {
                ForEach(Array(hunks.enumerated()), id: \.offset) { _, h in
                    let range = prHunkRange(h)
                    HStack(spacing: 6) {
                        Text(h.header).font(.system(size: 11, design: .monospaced)).foregroundStyle(FStyle.working)
                        Spacer(minLength: 4)
                        if let range, let onAddToAgent {
                            // Un bloc se cite comme « fichier L{start} to L{end} » (ou « (before) » côté supprimé).
                            Button { onAddToAgent("\(file.path) \(range)", prHunkText(h)) } label: {
                                Text(range).font(.system(size: 10.5, design: .monospaced))
                            }
                            .buttonStyle(.plain).foregroundStyle(FStyle.textDim(scheme))
                            .help("Add \(range) to chat").accessibilityLabel("Add \(file.path) \(range) to chat")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(FStyle.working.opacity(0.08))
                    if wrap {
                        hunkLines(h)
                    } else {
                        ScrollView(.horizontal) { hunkLines(h) }
                    }
                }
                if file.hunks.isEmpty {
                    // L'hôte compte les lignes mais ne rend pas de patch : fichier trop gros (ou binaire).
                    Text(file.added + file.removed > 0 ? "This file is too large to show in full. Counts include all changes." : "No text diff for this file.")
                        .font(FStyle.small).foregroundStyle(FStyle.textDim(scheme)).padding(10)
                }
                if let footer { footer }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { visibleWidth = $0 }
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(split ? "Split diff \(file.path)" : "Stacked diff \(file.path)")
    }

    /// The lines of a hunk with their review threads. Wrap on: the old layout, lines wrap in the
    /// visible width. Wrap off (inside a horizontal scroll view): a split diff is a grid, so both
    /// columns line up whatever the length of each side.
    @ViewBuilder private func hunkLines(_ h: DiffHunk) -> some View {
        if split && wrap {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(prSplitRows(h.lines)) { r in
                    HStack(spacing: 0) {
                        half(r.left, old: true)
                        Rectangle().fill(FStyle.cardBorder(scheme)).frame(width: 1)
                        half(r.right, old: false)
                    }
                    if let l = r.right ?? r.left, let a = annotation?(l) { a }
                }
            }
        } else if split {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(prSplitRows(h.lines)) { r in
                    GridRow {
                        half(r.left, old: true)
                        Rectangle().fill(FStyle.cardBorder(scheme)).frame(width: 1).gridCellUnsizedAxes(.vertical)
                        half(r.right, old: false)
                    }
                    if let l = r.right ?? r.left, let a = annotation?(l) {
                        GridRow { a.frame(width: visibleWidth, alignment: .leading).gridCellColumns(3) }
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(h.lines.enumerated()), id: \.offset) { _, l in
                    line(l)
                    if let a = annotation?(l) {
                        if wrap { a } else { a.frame(width: visibleWidth, alignment: .leading) }
                    }
                }
            }
        }
    }

    private func style(_ l: DiffLine) -> (Color, String) {
        switch l.kind {
        case "added", "add", "addition": (FStyle.diffAdded.opacity(0.13), "+")
        case "removed", "remove", "deletion", "del": (FStyle.diffRemoved.opacity(0.13), "-")
        default: (.clear, " ")
        }
    }

    @ViewBuilder private func half(_ l: DiffLine?, old: Bool) -> some View {
        if let l {
            let (bg, sign) = style(l)
            HStack(spacing: 0) {
                Text((old ? l.oldLine : l.newLine).map(String.init) ?? "").frame(width: 38, alignment: .trailing)
                Text(" \(sign) ").foregroundStyle(FStyle.textDim(scheme))
                Text(l.content).foregroundStyle(AU.fg(scheme))
                Spacer(minLength: 0)
            }
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(FStyle.textDim(scheme))
            .lineLimit(wrap ? nil : 1)
            .padding(.vertical, 0.5)
            .frame(minWidth: wrap ? nil : max(0, (visibleWidth - 1) / 2), maxWidth: .infinity, alignment: .leading)
            .background(bg)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(l.content)
            .contextMenu { lineMenu(l) }
            .modifier(PrLineReviewAction(file: file.path, line: l, onAddToReview: onAddToReview))
        } else {
            Color.clear.frame(minWidth: wrap ? nil : max(0, (visibleWidth - 1) / 2), maxWidth: .infinity, minHeight: 16)
        }
    }

    @ViewBuilder private func lineMenu(_ l: DiffLine) -> some View {
        let ref = "\(file.path):\(l.newLine ?? l.oldLine ?? 0)"
        if let onAddToReview { Button("Add to review") { onAddToReview(ref, l) } }
        if let onAddToAgent { Button("Add to agent") { onAddToAgent(ref, l.content) } }
        if let onFixInThread { Button("Fix in a thread") { onFixInThread(ref, l.content) } }
        Button("Copy line") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(l.content, forType: .string) }
    }

    private func line(_ l: DiffLine) -> some View {
        let (bg, sign) = style(l)
        return HStack(spacing: 0) {
            Text(l.oldLine.map(String.init) ?? "").frame(width: 38, alignment: .trailing)
            Text(l.newLine.map(String.init) ?? "").frame(width: 38, alignment: .trailing)
            Text(" \(sign) ").foregroundStyle(FStyle.textDim(scheme))
            Text(l.content).foregroundStyle(AU.fg(scheme))
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(FStyle.textDim(scheme))
        .lineLimit(wrap ? nil : 1)
        .padding(.vertical, 0.5)
        .frame(minWidth: wrap ? nil : visibleWidth, maxWidth: .infinity, alignment: .leading)
        .background(bg)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(l.content)
        .contextMenu { lineMenu(l) }
        .modifier(PrLineReviewAction(file: file.path, line: l, onAddToReview: onAddToReview))
    }
}
