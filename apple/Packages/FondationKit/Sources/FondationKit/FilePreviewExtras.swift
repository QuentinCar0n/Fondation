import SwiftUI
import CoreText

// Extra file previews of the Files panel, aligned on filePreview: Jupyter notebooks
// (NotebookPreview), fonts (FontViewer) and a hex view for other binary files (BinaryViewer).

// MARK: - Notebook (.ipynb)

/// One notebook cell: source and the saved outputs (never executed).
public struct NotebookCell: Hashable, Sendable {
    public enum Output: Hashable, Sendable { case text(String), html(String), image(Data) }
    public let kind: String
    public let source: String
    public let outputs: [Output]
}

/// Cells of an `.ipynb` file (nbformat 4); nil when the JSON is not a notebook.
public func parseNotebook(_ data: Data) -> [NotebookCell]? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let cells = root["cells"] as? [[String: Any]] else { return nil }
    func text(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let a = v as? [String] { return a.joined() }
        return ""
    }
    return cells.map { c in
        var outs: [NotebookCell.Output] = []
        for o in c["outputs"] as? [[String: Any]] ?? [] {
            if let d = o["data"] as? [String: Any] {
                if let png = d["image/png"], let bytes = Data(base64Encoded: text(png).replacingOccurrences(of: "\n", with: "")) {
                    outs.append(.image(bytes))
                } else if let h = d["text/html"] {
                    outs.append(.html(text(h)))
                } else if let t = d["text/plain"] {
                    outs.append(.text(text(t)))
                }
            } else if o["text"] != nil {
                outs.append(.text(text(o["text"])))
            } else if let name = o["ename"] as? String {
                outs.append(.text("\(name): \(o["evalue"] as? String ?? "")"))
            }
        }
        return NotebookCell(kind: c["cell_type"] as? String ?? "code", source: text(c["source"]), outputs: outs)
    }
}

struct NotebookPreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data
    @State private var cells: [NotebookCell]?
    @State private var shown = 40
    private static let page = 40

    var body: some View {
        Group {
            if let cells {
                if cells.isEmpty {
                    DocMessage(text: "This notebook is empty.")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            Text("Saved outputs only. Code is never executed.")
                                .font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
                            ForEach(Array(cells.prefix(shown).enumerated()), id: \.offset) { i, c in cell(c, number: i + 1) }
                            if cells.count > shown {
                                Button("Show more cells (\(cells.count - shown) remaining)") { shown += Self.page }
                                    .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium)).foregroundStyle(FStyle.text(scheme))
                            }
                        }
                        .padding(16)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data) { cells = parseNotebook(data) ?? [] }
    }

    @ViewBuilder private func cell(_ c: NotebookCell, number: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if c.kind == "markdown" {
                MarkdownView(c.source, fontSize: 13.5).textSelection(.enabled)
            } else {
                Text(c.source.isEmpty ? " " : c.source)
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(FStyle.text(scheme))
                    .textSelection(.enabled)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(FStyle.pill(scheme).opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            }
            ForEach(Array(c.outputs.enumerated()), id: \.offset) { _, o in
                switch o {
                case .text(let t):
                    Text(t).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(FStyle.textMuted(scheme))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("Cell \(number) output")
                case .html(let h):
                    // Saved HTML stays inert: shown as text, not run.
                    Text(h).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(FStyle.textMuted(scheme))
                        .lineLimit(12).textSelection(.enabled)
                        .accessibilityLabel("Cell \(number) HTML output")
                case .image(let d):
                    if let img = platformImage(d) {
                        img.resizable().scaledToFit().frame(maxWidth: 520, alignment: .leading)
                            .accessibilityLabel("Cell \(number) output")
                    }
                }
            }
        }
    }
}

func platformImage(_ d: Data) -> Image? {
    #if os(macOS)
    NSImage(data: d).map { Image(nsImage: $0) }
    #else
    UIImage(data: d).map { Image(uiImage: $0) }
    #endif
}

// MARK: - Font (.ttf, .otf)

struct FontFilePreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data
    @State private var font: CTFont?
    @State private var loaded = false

    var body: some View {
        Group {
            if let font {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(CTFontCopyFullName(font) as String).font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                        ForEach([40, 28, 18, 13], id: \.self) { size in
                            Text("The quick brown fox jumps over the lazy dog 0123456789")
                                .font(Font(CTFontCreateCopyWithAttributes(font, CGFloat(size), nil, nil)))
                                .foregroundStyle(FStyle.text(scheme))
                        }
                        Text("ABCDEFGHIJKLMNOPQRSTUVWXYZ\nabcdefghijklmnopqrstuvwxyz\n!@#$%^&*()[]{}<>?/")
                            .font(Font(CTFontCreateCopyWithAttributes(font, 20, nil, nil)))
                            .foregroundStyle(FStyle.text(scheme))
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Font preview")
            } else if loaded {
                DocMessage(text: "No preview for this file")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data) {
            if let desc = CTFontManagerCreateFontDescriptorFromData(data as CFData) {
                font = CTFontCreateWithFontDescriptor(desc, 24, nil)
            }
            loaded = true
        }
    }
}

// MARK: - Binary (hex)

/// Hex dump rows: offset, 16 bytes, ASCII.
public func hexRows(_ data: Data, from row: Int, count: Int) -> [String] {
    let bytes = [UInt8](data)
    var out: [String] = []
    var r = row
    while out.count < count, r * 16 < bytes.count {
        let chunk = bytes[(r * 16)..<min(bytes.count, r * 16 + 16)]
        let hex = chunk.map { String(format: "%02x", $0) }.joined(separator: " ")
        let ascii = String(chunk.map { (0x20...0x7e).contains($0) ? Character(UnicodeScalar($0)) : "." })
        out.append(String(format: "%08x  ", r * 16) + hex.padding(toLength: 47, withPad: " ", startingAt: 0) + "  " + ascii)
        r += 1
    }
    return out
}

struct BinaryHexPreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data
    @State private var rows = 256
    private static let page = 256

    var body: some View {
        let total = (data.count + 15) / 16
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                if data.isEmpty {
                    Text("0 bytes").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                }
                ForEach(Array(hexRows(data, from: 0, count: rows).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(size: 12, design: .monospaced)).foregroundStyle(FStyle.text(scheme))
                        .frame(height: 18, alignment: .leading)
                }
                if total > rows {
                    Button("Next rows") { rows += Self.page }
                        .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium)).foregroundStyle(FStyle.text(scheme))
                        .padding(.top, 8)
                }
            }
            .textSelection(.enabled)
            .padding(12)
        }
        .accessibilityLabel("File contents")
    }
}
