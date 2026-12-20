import AVFoundation
import SwiftUI

/// Aperçus de fichiers Office, EPUB, archive et SQLite, fixe :
/// Previous / Next sheet, page ou slide, Fit to width ; EPUB : Previous / Next chapter, Read aloud,
/// tailles de lecture ; archive : Archive contents, Parent folder, entrées ouvrables (texte UTF-8, images) ;
/// SQLite : Table, lignes par page, Previous / Next page, lecture seule.
public struct DocumentPreview: View {
    @Environment(\.colorScheme) private var scheme
    let path: String
    let data: Data

    public init(path: String, data: Data) { self.path = path; self.data = data }

    public var body: some View {
        Group {
            switch DocumentPreviewKind.of(path) {
            case .spreadsheet: SpreadsheetPreview(data: data)
            case .word: WordPreview(data: data)
            case .slides: SlidesPreview(data: data)
            case .epub: EpubPreview(data: data)
            case .archive, .tar: ArchivePreview(data: data, tar: DocumentPreviewKind.of(path) == .tar)
            case .sqlite: SQLitePreview(data: data)
            case .notebook: NotebookPreview(data: data)
            case .font: FontFilePreview(data: data)
            case nil: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Barre commune : précédent / compteur / suivant, plus des boutons à droite.
struct DocPager<Trailing: View>: View {
    @Environment(\.colorScheme) private var scheme
    let previous: String
    let next: String
    let counter: String
    @Binding var index: Int
    let count: Int
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 2) {
            PanelIconButton(symbol: "chevron.left") { index = max(0, index - 1) }
                .help(previous).accessibilityLabel(previous).disabled(index <= 0)
            Text(counter).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(FStyle.textMuted(scheme))
                .lineLimit(1).frame(minWidth: 52)
            PanelIconButton(symbol: "chevron.right") { index = min(count - 1, index + 1) }
                .help(next).accessibilityLabel(next).disabled(index >= count - 1)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
    }
}

struct DocMessage: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var body: some View {
        Text(text).font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme)).multilineTextAlignment(.center)
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Classeur

struct SpreadsheetPreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data
    @State private var sheets: [SpreadsheetSheet]?
    @State private var index = 0
    @State private var failed = false

    var body: some View {
        VStack(spacing: 0) {
            if let sheets, !sheets.isEmpty {
                let s = sheets[min(index, sheets.count - 1)]
                DocPager(previous: "Previous sheet", next: "Next sheet", counter: "\(index + 1) / \(sheets.count) \(sheets.count == 1 ? "sheet" : "sheets")",
                         index: $index, count: sheets.count) {
                    Picker("Sheet", selection: $index) {
                        ForEach(Array(sheets.enumerated()), id: \.offset) { i, sh in Text(sh.name).tag(i) }
                    }
                    .labelsHidden().fixedSize().controlSize(.small).accessibilityLabel("Sheet")
                }
                Rectangle().fill(FStyle.divider(scheme)).frame(height: 1)
                Text("Cell values only. Charts, images, and formatting are not shown. Limited to 500 rows and 50 columns.")
                    .font(.system(size: 11)).foregroundStyle(FStyle.textMuted(scheme)).padding(.horizontal, 10).padding(.vertical, 4)
                if s.rows.isEmpty {
                    DocMessage(text: "This sheet is empty.")
                } else {
                    grid(s)
                    if s.truncatedColumns {
                        Text("This sheet has values beyond the previewed columns.").font(.system(size: 11))
                            .foregroundStyle(FStyle.textMuted(scheme)).padding(6)
                    }
                }
            } else if failed || sheets != nil {
                DocMessage(text: "This workbook has no sheets or too many sheets to preview.")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data) {
            guard let zip = try? ZipArchive(data: data) else { failed = true; return }
            sheets = parseSpreadsheet(zip); index = 0
        }
    }

    private func grid(_ s: SpreadsheetSheet) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    Text("").frame(width: 36)
                    ForEach(0..<(s.rows.first?.count ?? 0), id: \.self) { c in
                        Text(columnName(c)).font(.system(size: 10.5, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                            .frame(width: 110, alignment: .center).padding(.vertical, 3)
                    }
                }
                ForEach(Array(s.rows.enumerated()), id: \.offset) { r, row in
                    GridRow {
                        Text("\(r + 1)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(FStyle.textMuted(scheme)).frame(width: 36)
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(cell).font(.system(size: 12)).foregroundStyle(FStyle.text(scheme)).lineLimit(1)
                                .frame(width: 110, alignment: .leading).padding(.horizontal, 4).padding(.vertical, 3)
                                .overlay(Rectangle().stroke(FStyle.divider(scheme), lineWidth: 0.5))
                        }
                    }
                }
            }
            .padding(8)
            .textSelection(.enabled)
        }
        .accessibilityLabel("Sheet \(s.name)")
    }

    private func columnName(_ i: Int) -> String {
        var n = i + 1, s = ""
        while n > 0 { let r = (n - 1) % 26; s = String(UnicodeScalar(65 + r)!) + s; n = (n - 1) / 26 }
        return s
    }
}

// MARK: - Word

struct WordPreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data
    @State private var pages: [[WordParagraph]]?
    @State private var failed = false
    @State private var index = 0
    @State private var fitWidth = true

    var body: some View {
        VStack(spacing: 0) {
            if let pages {
                DocPager(previous: "Previous page", next: "Next page", counter: "\(index + 1) / \(pages.count) \(pages.count == 1 ? "page" : "pages")",
                         index: $index, count: pages.count) {
                    PanelIconButton(symbol: "arrow.left.and.right", active: fitWidth) { fitWidth.toggle() }
                        .help("Fit to width").accessibilityLabel("Fit to width")
                }
                Rectangle().fill(FStyle.divider(scheme)).frame(height: 1)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(pages[min(index, pages.count - 1)].enumerated()), id: \.offset) { _, p in
                            Text(p.text).font(.system(size: p.heading ? 17 : 13.5, weight: p.heading ? .semibold : .regular))
                                .foregroundStyle(FStyle.text(scheme)).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(28)
                    .frame(maxWidth: fitWidth ? .infinity : 640, alignment: .leading)
                    .background(FStyle.pill(scheme).opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                    .padding(12)
                    .frame(maxWidth: .infinity)
                }
            } else if failed {
                DocMessage(text: "This Word document has no readable body.")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data) {
            guard let zip = try? ZipArchive(data: data), let p = parseWord(zip) else { failed = true; return }
            pages = p; index = 0
        }
    }
}

// MARK: - Présentation

struct SlidesPreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data
    @State private var slides: [Slide]?
    @State private var index = 0
    @State private var fitWidth = true

    var body: some View {
        VStack(spacing: 0) {
            if let slides, !slides.isEmpty {
                let s = slides[min(index, slides.count - 1)]
                DocPager(previous: "Previous slide", next: "Next slide", counter: "\(index + 1) / \(slides.count) \(slides.count == 1 ? "slide" : "slides")",
                         index: $index, count: slides.count) {
                    PanelIconButton(symbol: "arrow.left.and.right", active: fitWidth) { fitWidth.toggle() }
                        .help("Fit to width").accessibilityLabel("Fit to width")
                }
                Rectangle().fill(FStyle.divider(scheme)).frame(height: 1)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if s.hidden {
                            Label("Hidden slide", systemImage: "eye.slash")
                                .font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
                        }
                        if !s.title.isEmpty { Text(s.title).font(.system(size: 20, weight: .semibold)).foregroundStyle(FStyle.text(scheme)) }
                        ForEach(Array(s.lines.enumerated()), id: \.offset) { _, l in
                            Text(l).font(.system(size: 14)).foregroundStyle(FStyle.text(scheme))
                        }
                    }
                    .padding(28)
                    .frame(maxWidth: fitWidth ? .infinity : 640, minHeight: 240, alignment: .topLeading)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .background(FStyle.pill(scheme).opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                    .padding(12)
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Slide \(index + 1)")
                }
            } else if slides != nil {
                DocMessage(text: "Could not render this Office document.")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data) {
            guard let zip = try? ZipArchive(data: data) else { slides = []; return }
            slides = parseSlides(zip); index = 0
        }
    }
}

// MARK: - EPUB

@MainActor
final class Narrator: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var speaking = false
    private let synth = AVSpeechSynthesizer()
    override init() { super.init(); synth.delegate = self }
    func toggle(_ text: String) {
        if speaking { synth.stopSpeaking(at: .immediate); speaking = false; return }
        synth.speak(AVSpeechUtterance(string: text))
        speaking = true
    }
    func stop() { synth.stopSpeaking(at: .immediate); speaking = false }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in self.speaking = false }
    }
}

struct EpubPreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data
    @State private var chapters: [EpubChapter]?
    @State private var error: String?
    @State private var index = 0
    @State private var size: CGFloat = 15
    @StateObject private var narrator = Narrator()

    var body: some View {
        VStack(spacing: 0) {
            if let chapters {
                let c = chapters[min(index, chapters.count - 1)]
                DocPager(previous: "Previous chapter", next: "Next chapter", counter: "\(index + 1) / \(chapters.count)",
                         index: $index, count: chapters.count) {
                    Picker("Chapter", selection: $index) {
                        ForEach(Array(chapters.enumerated()), id: \.offset) { i, ch in Text(ch.title.isEmpty ? "Chapter \(i + 1)" : ch.title).tag(i) }
                    }
                    .labelsHidden().frame(maxWidth: 180).controlSize(.small).accessibilityLabel("Chapter")
                    PanelIconButton(symbol: narrator.speaking ? "stop.fill" : "speaker.wave.2") {
                        narrator.toggle(c.blocks.map(\.text).joined(separator: "\n"))
                    }
                    .help(narrator.speaking ? "Stop reading" : "Read aloud").accessibilityLabel(narrator.speaking ? "Stop reading" : "Read aloud")
                    PanelIconButton(symbol: "textformat.size.smaller") { size = max(11, size - 1) }
                        .help("Decrease reading size").accessibilityLabel("Decrease reading size")
                    PanelIconButton(symbol: "textformat.size.larger") { size = min(28, size + 1) }
                        .help("Increase reading size").accessibilityLabel("Increase reading size")
                    PanelIconButton(symbol: "arrow.counterclockwise") { size = 15 }
                        .help("Reset reading size").accessibilityLabel("Reset reading size")
                }
                Rectangle().fill(FStyle.divider(scheme)).frame(height: 1)
                ScrollView {
                    VStack(alignment: .leading, spacing: size * 0.7) {
                        ForEach(Array(c.blocks.enumerated()), id: \.offset) { _, b in
                            Text(b.text).font(.system(size: b.heading ? size * 1.35 : size, weight: b.heading ? .semibold : .regular, design: .serif))
                                .foregroundStyle(FStyle.text(scheme)).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(24).frame(maxWidth: 680).frame(maxWidth: .infinity)
                }
            } else if let error {
                DocMessage(text: error)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: index) { _, _ in narrator.stop() }
        .onDisappear { narrator.stop() }
        .task(id: data) {
            do {
                chapters = try parseEpub(try ZipArchive(data: data)); index = 0
            } catch EpubError.noChapters {
                error = "This EPUB has no readable chapters or image pages."
            } catch {
                self.error = "This EPUB has no readable package."
            }
        }
    }
}

// MARK: - Archive

struct ArchivePreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data
    let tar: Bool
    @State private var entries: [ArchiveEntry]?
    @State private var zip: ZipArchive?
    @State private var tarArchive: TarArchive?
    @State private var error: String?
    @State private var folder = ""
    @State private var opened: ArchiveEntry?
    @State private var openedText: String?
    @State private var openedImage: Data?
    @State private var openError: String?

    var body: some View {
        VStack(spacing: 0) {
            if let entries {
                header(entries)
                Rectangle().fill(FStyle.divider(scheme)).frame(height: 1)
                if let opened { entryView(opened) } else { list(entries) }
            } else if let error {
                DocMessage(text: error)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data) { load() }
    }

    private func load() {
        do {
            if tar { let t = try TarArchive(data: data); tarArchive = t; entries = t.entries } else { let z = try ZipArchive(data: data); zip = z; entries = z.entries }
            if entries?.isEmpty ?? true { error = ArchiveError.notAnArchive.message; entries = nil }
        } catch let e as ArchiveError {
            error = e.message
        } catch {
            self.error = ArchiveError.notAnArchive.message
        }
    }

    private func header(_ all: [ArchiveEntry]) -> some View {
        HStack(spacing: 6) {
            if !folder.isEmpty || opened != nil {
                PanelIconButton(symbol: "arrow.up") {
                    if opened != nil { opened = nil; openedText = nil; openedImage = nil; openError = nil } else {
                        let parts = folder.split(separator: "/").dropLast()
                        folder = parts.isEmpty ? "" : parts.joined(separator: "/") + "/"
                    }
                }
                .help("Parent folder").accessibilityLabel("Parent folder")
            }
            Text(opened?.path ?? (folder.isEmpty ? "Archive contents" : folder))
                .font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.text(scheme)).lineLimit(1).truncationMode(.middle)
            Spacer()
            let files = all.filter { !$0.isDirectory }.count
            Text("\(files.formatted()) \(files == 1 ? "entry" : "entries")").font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
        }
        .padding(.horizontal, 10).frame(height: 30)
    }

    /// Enfants directs du dossier courant ; les dossiers implicites sont déduits des chemins.
    private func children(_ all: [ArchiveEntry]) -> [(name: String, entry: ArchiveEntry?, isDir: Bool)] {
        var dirs = Set<String>(), files: [(String, ArchiveEntry)] = []
        for e in all where e.path.hasPrefix(folder) && e.path != folder {
            let rest = String(e.path.dropFirst(folder.count))
            if let slash = rest.firstIndex(of: "/") { dirs.insert(String(rest[..<slash])) } else if !e.isDirectory { files.append((rest, e)) }
        }
        return dirs.sorted().map { ($0, nil, true) } + files.sorted { $0.0 < $1.0 }.map { ($0.0, $0.1, false) }
    }

    private func list(_ all: [ArchiveEntry]) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                HStack {
                    Text("Name").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Size").frame(width: 80, alignment: .trailing)
                    Text("Modified").frame(width: 130, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme)).padding(.horizontal, 10).padding(.vertical, 4)
                ForEach(children(all), id: \.name) { c in
                    Button {
                        if c.isDir { folder += c.name + "/" } else if let e = c.entry { open(e) }
                    } label: {
                        HStack {
                            Image(systemName: c.isDir ? "folder" : "doc").font(.system(size: 11)).foregroundStyle(FStyle.textMuted(scheme))
                            Text(c.name).foregroundStyle(FStyle.text(scheme)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            Text(c.entry.map { ByteCountFormatter.string(fromByteCount: Int64($0.size), countStyle: .file) } ?? "")
                                .frame(width: 80, alignment: .trailing)
                            Text(c.entry?.modified.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "")
                                .frame(width: 130, alignment: .trailing)
                        }
                        .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                        .padding(.horizontal, 10).padding(.vertical, 4).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(c.name)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Archive entries")
    }

    private func open(_ e: ArchiveEntry) {
        opened = e; openedText = nil; openedImage = nil; openError = nil
        do {
            let d = try (tarArchive.map { try $0.read(e) } ?? zip.map { try $0.read(e) } ?? Data())
            let ext = (e.path as NSString).pathExtension.lowercased()
            if ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff"].contains(ext) {
                openedImage = d
            } else if let s = String(data: d, encoding: .utf8), !s.contains("\u{0}") {
                openedText = s
            } else {
                openError = "Only UTF-8 text and images can be opened inside an archive."
            }
        } catch let err as ArchiveError {
            openError = err.message
        } catch {
            openError = ArchiveError.damaged.message
        }
    }

    @ViewBuilder private func entryView(_ e: ArchiveEntry) -> some View {
        if let openedText {
            ScrollView([.vertical, .horizontal]) {
                Text(openedText).font(.system(size: 12, design: .monospaced)).foregroundStyle(FStyle.text(scheme))
                    .textSelection(.enabled).padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let openedImage, let img = platformImage(openedImage) {
            ScrollView { img.resizable().scaledToFit().padding(10) }
        } else {
            DocMessage(text: openError ?? "Could not preview this file.")
        }
    }

    private func platformImage(_ d: Data) -> Image? {
        #if os(macOS)
        NSImage(data: d).map { Image(nsImage: $0) }
        #else
        UIImage(data: d).map { Image(uiImage: $0) }
        #endif
    }
}

// MARK: - SQLite

struct SQLitePreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data
    @State private var db: SQLitePreviewDB?
    @State private var tables: [String] = []
    @State private var failed = false
    @State private var table = ""
    @State private var offset = 0
    @State private var total = 0
    @State private var columns: [String] = []
    @State private var rows: [[String]] = []

    var body: some View {
        VStack(spacing: 0) {
            if failed {
                DocMessage(text: "This database has no readable tables.")
            } else if db != nil {
                HStack(spacing: 6) {
                    Picker("Table", selection: $table) {
                        ForEach(tables.prefix(SQLiteLimits.tables), id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().fixedSize().controlSize(.small).accessibilityLabel("Table")
                    Text("\(total.formatted()) \(total == 1 ? "row" : "rows")").font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
                    Spacer()
                    PanelIconButton(symbol: "chevron.left") { offset = max(0, offset - SQLiteLimits.pageRows); reload() }
                        .help("Previous page").accessibilityLabel("Previous page").disabled(offset == 0)
                    Text(total == 0 ? "0" : "\(offset + 1)–\(min(total, offset + SQLiteLimits.pageRows))")
                        .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(FStyle.textMuted(scheme))
                    PanelIconButton(symbol: "chevron.right") { offset += SQLiteLimits.pageRows; reload() }
                        .help("Next page").accessibilityLabel("Next page").disabled(offset + SQLiteLimits.pageRows >= total)
                }
                .padding(.horizontal, 10).frame(height: 30)
                Rectangle().fill(FStyle.divider(scheme)).frame(height: 1)
                Text("Read-only. Up to 50 columns and 1,024 characters per cell. Blob contents are omitted.")
                    .font(.system(size: 11)).foregroundStyle(FStyle.textMuted(scheme)).padding(.horizontal, 10).padding(.vertical, 4)
                if tables.count > SQLiteLimits.tables {
                    Text("Database previews are limited to 100 tables.").font(.system(size: 11)).foregroundStyle(FStyle.textMuted(scheme))
                }
                if rows.isEmpty {
                    DocMessage(text: "This table is empty.")
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                            GridRow {
                                ForEach(Array(columns.enumerated()), id: \.offset) { _, c in
                                    Text(c).font(.system(size: 11, weight: .semibold)).foregroundStyle(FStyle.text(scheme))
                                        .frame(width: 130, alignment: .leading).padding(4)
                                }
                            }
                            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                                GridRow {
                                    ForEach(Array(r.enumerated()), id: \.offset) { _, v in
                                        Text(v).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                                            .foregroundStyle(v == "NULL" || v == "BLOB" ? FStyle.textMuted(scheme) : FStyle.text(scheme))
                                            .frame(width: 130, alignment: .leading).padding(4)
                                            .overlay(Rectangle().stroke(FStyle.divider(scheme), lineWidth: 0.5))
                                    }
                                }
                            }
                        }
                        .textSelection(.enabled).padding(8)
                    }
                    .accessibilityLabel("Table \(table)")
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data) {
            failed = false; db = nil
            guard let d = SQLitePreviewDB(data: data) else { failed = true; return }
            let t = d.tables()
            guard !t.isEmpty else { failed = true; return }
            db = d; tables = t; table = t[0]; offset = 0; reload()
        }
        .onChange(of: table) { _, _ in offset = 0; reload() }
    }

    private func reload() {
        guard let db, !table.isEmpty else { return }
        total = db.count(table)
        let p = db.page(table, offset: offset)
        columns = p.columns; rows = p.rows
    }
}
