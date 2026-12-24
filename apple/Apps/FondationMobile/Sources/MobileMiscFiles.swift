import SwiftUI
import UIKit
import AVFoundation
import AVKit
import PDFKit
import QuickLook
import FondationKit

// [ios-misc] Fichiers du fil sur iOS, copie native mobile features/files (aucune WebView) :
// - ThreadFilesRouteScreen.tsx + thread-file-navigator-pane.tsx + FileTreeBrowser.tsx : navigateur
//   (Search files / Close file search / Clear file search / Refresh files, Loading <dossier>,
//   The workspace is empty., Try a different search., More search results available..., Files
//   unavailable + Try again, This connection cannot read host files.), en-tête d'un fichier (Return to
//   chat, Hide / Show file navigator, menu File actions : word wrap, Select text / Done selecting,
//   Copy path, Copy contents / Copy preview, Open PDF, Open in Safari, Save or share), Partial file.
// - SourceFileSurface.tsx (Select line / Select line range, Plain text), FileMarkdownPreview.tsx
//   (Preview / Source, Open <fichier>), DelimitedFilePreview.tsx (Table / Source, limite 100 x 30),
//   WorkspaceFileImagePreview.tsx (plein écran, actions au toucher prolongé, Saved to Photos,
//   Quoted in draft), AudioFilePreview.tsx (−15s / Play / Pause / +15s), PDF (FilePasswordPrompt.tsx),
//   WorkspaceFileWebPreview.tsx (HTML rendu en texte natif, Back to document), EpubFilePreview.tsx,
//   ZipArchiveView.tsx (MobileMiscZip.swift), WorkspaceFilePreviewError.tsx.
// Le Mac garde FilesExplorerView (FondationKit) : cet écran est une variante iOS.

enum MobileFileKind: Equatable {
    case image, audio, video, pdf, zip, epub, web, delimited(Character), markdown, text

    static func of(_ path: String) -> MobileFileKind {
        switch (path as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "heic", "webp", "bmp", "tiff": return .image
        case "mp3", "m4a", "wav", "aac", "caf", "aiff", "flac": return .audio
        case "mp4", "mov", "m4v": return .video
        case "pdf": return .pdf
        case "zip": return .zip
        case "epub": return .epub
        case "html", "htm", "xhtml": return .web
        case "csv": return .delimited(",")
        case "tsv": return .delimited("\t")
        case "md", "markdown", "mdx": return .markdown
        default: return .text
        }
    }
    var hasPreview: Bool { [.markdown, .web].contains(self) || isDelimited }
    var isDelimited: Bool { if case .delimited = self { return true } else { return false } }
}

/// Langue affichée sous le nom du fichier (SourceFileSurface : "Plain text" à défaut).
enum MobileFileLanguage {
    static func of(_ path: String) -> String {
        let map = ["swift": "Swift", "rs": "Rust", "ts": "TypeScript", "tsx": "TSX", "js": "JavaScript", "jsx": "JSX",
                   "py": "Python", "go": "Go", "json": "JSON", "yml": "YAML", "yaml": "YAML", "toml": "TOML",
                   "md": "Markdown", "html": "HTML", "css": "CSS", "sh": "Shell", "rb": "Ruby", "kt": "Kotlin",
                   "java": "Java", "c": "C", "h": "C", "cpp": "C++", "sql": "SQL", "csv": "CSV", "tsv": "TSV", "xml": "XML"]
        return map[(path as NSString).pathExtension.lowercased()] ?? "Plain text"
    }
}

@MainActor
struct MobileFilesAPI {
    let base: URL
    let projectId: String

    enum ListResult { case ok([FileEntry]), denied, failed }

    func list(_ path: String) async -> ListResult {
        var c = URLComponents(url: base.appendingPathComponent("api/projects/\(projectId)/files"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "path", value: path)]
        guard let (d, r) = try? await DaemonClient.shared.data(from: c.url!) else { return .failed }
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { return .denied }
        guard code == 200, let list = try? JSONDecoder().decode([FileEntry].self, from: d) else { return .failed }
        return .ok(list.sorted { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) })
    }

    func search(_ q: String, limit: Int) async -> [FileEntry]? {
        var c = URLComponents(url: base.appendingPathComponent("api/projects/\(projectId)/files/search"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "q", value: q), URLQueryItem(name: "limit", value: String(limit))]
        guard let (d, r) = try? await DaemonClient.shared.data(from: c.url!), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode([FileEntry].self, from: d)
    }

    func rawURL(_ path: String) -> URL {
        var c = URLComponents(url: base.appendingPathComponent("api/projects/\(projectId)/file/raw"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "path", value: path)]
        return c.url!
    }

    func raw(_ path: String) async -> Data? {
        guard let (d, r) = try? await DaemonClient.shared.data(from: rawURL(path)),
              (r as? HTTPURLResponse)?.statusCode ?? 0 < 300 else { return nil }
        return d
    }

    /// [ios-screens] Comme raw, avec le code HTTP (PdfPreview.tsx : « The server returned HTTP <code>. »).
    func rawWithStatus(_ path: String) async -> (Data?, Int) {
        guard let (d, r) = try? await DaemonClient.shared.data(from: rawURL(path)) else { return (nil, 0) }
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        return code < 300 ? (d, code) : (nil, code)
    }
}

/// Toast court en bas de l'écran ("Quoted in draft", "Saved to Photos").
struct MobileFilesToast: View {
    let text: String
    /// Toast : bouton « Dismiss message » quand le toast peut être fermé à la main.
    var onDismiss: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 8) {
            Text(text).textFont(14, weight: .medium).foregroundStyle(MStyle.fg)
            if let onDismiss {
                Button(action: onDismiss) { Image(systemName: "xmark").glyphFont(11, weight: .semibold).foregroundStyle(MStyle.muted).frame(width: 24, height: 24) }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss message")
            }
        }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .filesGlassCapsule()
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// "0 bytes", KB arrondi au-dessus (min 1), puis MB à une décimale, base 1024.
func mobileFileSize(_ n: Int) -> String {
    if n <= 0 { return "0 bytes" }
    let kb = max(1, Int((Double(n) / 1024).rounded(.up)))
    if kb < 1024 { return "\(kb) KB" }
    return String(format: "%.1f MB", Double(n) / 1024 / 1024)
}

// MARK: - Écran Files

struct MobileThreadFilesScreen: View {
    @Bindable var store: FondationStoreViewModel
    var onQuote: (String) -> Void = { _ in }
    var onReturnToChat: () -> Void = {}

    @State private var navigatorVisible = true
    /// Files opened from the tree, in push order: one tap on a row pushes the viewer, the native
    /// back button and the edge swipe go back to the tree (NavigationStack).
    @State private var openPaths: [String] = []
    @State private var toast: String?

    private var selected: String? { openPaths.last }

    var body: some View {
        Group {
            if let pid = store.activeProject?.id {
                let api = MobileFilesAPI(base: store.baseURL, projectId: pid)
                NavigationStack(path: $openPaths) {
                    MobileFileNavigator(api: api, projectName: MobileThreadB2.filesTitle(store.activeProject?.name), selected: nil, onOpen: open)
                        .navigationDestination(for: String.self) { path in
                            viewer(api: api, path: path).mobileZoomDestination(.file(path)) // [motion] la ligne s'agrandit en visionneuse
                        }
                }
                .tint(MStyle.fg)
            } else {
                MobileFilesMessage(title: "Files unavailable", detail: "This chat does not have an active workspace path.")
            }
        }
        .overlay(alignment: .bottom) { if let toast { MobileFilesToast(text: toast) { withAnimation { self.toast = nil } } } }
        .task {
            if let p = ComposerDebug.value("FONDATION_FILES_OPEN"), !p.isEmpty { openPaths = [p] }
            if let p = MobileWave19FileOpen.shared.take() { openPaths = [p] } // [wave19] View instructions
        }
        .onChange(of: MobileWave19FileOpen.shared.pending) { _, _ in
            if let p = MobileWave19FileOpen.shared.take() { openPaths = [p] }
        }
    }

    @ViewBuilder private func viewer(api: MobileFilesAPI, path: String) -> some View {
        MobileFileViewer(store: store, api: api, path: path, projectRoot: store.activeProject?.rootPath ?? "",
                         navigatorVisible: navigatorVisible,
                         onBack: { if !openPaths.isEmpty { openPaths.removeLast() } }, onReturnToChat: onReturnToChat,
                         onToggleNavigator: { navigatorVisible.toggle() },
                         onQuote: { q in onQuote(q); flash("Quoted in draft") }, onToast: flash,
                         onOpenPath: open)
            .overlay(alignment: .trailing) {
                if navigatorVisible && UIDevice.current.userInterfaceIdiom == .pad {
                    MobileFileNavigator(api: api, projectName: MobileThreadB2.filesTitle(store.activeProject?.name), selected: path,
                                        showsTitleBar: false, onOpen: replace)
                        .frame(width: 300).background(MStyle.screen)
                        .overlay(alignment: .leading) { Rectangle().fill(MStyle.border).frame(width: 1) }
                }
            }
    }

    /// Opens a file from the tree or a link: pushes its viewer (a file already on top is kept).
    private func open(_ path: String) {
        guard openPaths.last != path else { return }
        openPaths.append(path)
    }

    /// iPad side navigator: swaps the file shown instead of stacking viewers.
    private func replace(_ path: String) {
        if openPaths.isEmpty { openPaths = [path] } else { openPaths[openPaths.count - 1] = path }
    }

    private func flash(_ text: String) {
        withAnimation { toast = text }
        Task { try? await Task.sleep(for: .seconds(1.8)); withAnimation { if toast == text { toast = nil } } }
    }
}

struct MobileFilesMessage: View {
    let title: String
    var detail: String = ""
    var action: (String, () -> Void)? = nil
    var body: some View {
        VStack(spacing: 8) {
            Text(title).textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
            if !detail.isEmpty {
                Text(detail).textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
            }
            if let action {
                Button(action.0, action: action.1).filesGlassButton().padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
        .background(MStyle.screen)
        .accessibilityElement(children: .contain)
    }
}

// MARK: Navigateur (FileTreeBrowser)

struct MobileFileNavigator: View {
    let api: MobileFilesAPI
    let projectName: String
    let selected: String?
    /// iPhone: title and buttons live in the navigation bar. iPad side pane: an inline header.
    var showsTitleBar = true
    let onOpen: (String) -> Void

    @State private var children: [String: [FileEntry]] = [:]
    @State private var expanded: Set<String> = []
    @State private var loading: Set<String> = []
    @State private var state: String = "loading"   // loading | ready | denied | failed
    @State private var searching = false
    @State private var query = ""
    @State private var hits: [FileEntry]?
    @State private var more = false
    @FocusState private var searchFocused: Bool
    @Environment(\.mobilePanelHeader) private var panelHeader
    private static let searchLimit = 50
    /// iPhone panel: search and refresh go to the panel's one header line.
    private var inPanelHeader: Bool { panelHeader != nil && showsTitleBar }

    var body: some View {
        VStack(spacing: 0) {
            if !inPanelHeader { header }
            if searching { searchField.padding(.horizontal, 16).padding(.bottom, 8) }
            Group {
                switch state {
                case "denied": MobileFilesMessage(title: "This connection cannot read host files.")
                case "failed": MobileFilesMessage(title: "Files unavailable", action: ("Try again", { Task { await reload() } }))
                case "loading": MobileFilesMessage(title: "Opening files...")
                default: list
                }
            }
        }
        .background(MStyle.screen)
        // iPhone: the panel header already says "Files"; the tree root keeps one inline header and no
        // navigation bar (the file viewer pushed above shows its own bar and back button).
        .toolbar(showsTitleBar ? .hidden : .automatic, for: .navigationBar)
        .onChange(of: searching, initial: true) { _, _ in publishHeader() }
        .onDisappear { panelHeader?.clear(owner: "files") }
        // Le projet peut arriver après le premier rendu (shell encore en chargement) : on recharge alors.
        .task(id: "\(api.base.absoluteString)|\(api.projectId)") { children = [:]; await reload() }
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty else { hits = nil; more = false; return }
            try? await Task.sleep(for: .milliseconds(200))
            let r = await api.search(q, limit: Self.searchLimit + 1) ?? []
            more = r.count > Self.searchLimit
            hits = Array(r.prefix(Self.searchLimit))
        }
    }

    /// Inline header: title and project on one line, search and refresh as two separate glass
    /// buttons in one GlassEffectContainer (spaced, so they never merge into a double capsule).
    private var header: some View {
        HStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Files").textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                if !projectName.isEmpty {
                    Text(projectName).textFont(15).foregroundStyle(MStyle.muted)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            FilesGlassGroup(spacing: 10) {
                FilesGlassIconButton(systemImage: "magnifyingglass", label: "Search files", selected: searching) { toggleSearch() }
                FilesGlassIconButton(systemImage: "arrow.clockwise", label: "Refresh files") { Task { await reload() } }
            }
        }
        .padding(.leading, 16).padding(.trailing, 13).padding(.vertical, 6)
    }

    private func publishHeader() {
        guard inPanelHeader else { return }
        panelHeader?.set([MobilePanelAction(id: "search", systemImage: "magnifyingglass", label: "Search files", selected: searching) { toggleSearch() },
                          MobilePanelAction(id: "refresh", systemImage: "arrow.clockwise", label: "Refresh files") { Task { await reload() } }],
                         subtitle: projectName, owner: "files")
    }
    private func toggleSearch() {
        if searching { query = ""; searching = false } else { searching = true; searchFocused = true }
    }

    /// Floating glass search field.
    private var searchField: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(MStyle.muted)
                TextField("Search files", text: $query).focused($searchFocused)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { if let first = hits?.first(where: { !$0.isDir }) { onOpen(first.path) } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(MStyle.muted) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear file search")
                }
            }
            .padding(.horizontal, 14).frame(minHeight: 44)
            .filesGlassCapsule(interactive: true)
            FilesGlassIconButton(systemImage: "xmark", label: "Close file search") { query = ""; searching = false }
        }
        .textFont(15)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    @ViewBuilder private var list: some View {
        if let hits {
            if hits.isEmpty {
                MobileFilesMessage(title: "No files found", detail: "Try a different search.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(hits) { e in row(e, depth: 0) }
                        if more {
                            Text("More search results available. Refine your search to see them.")
                                .textFont(12).foregroundStyle(MStyle.muted).padding(16)
                        }
                    }
                }
            }
        } else if (children[""] ?? []).isEmpty {
            MobileFilesMessage(title: "The workspace is empty.")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(visible, id: \.0.path) { e, depth in
                        row(e, depth: depth)
                        if e.isDir && loading.contains(e.path) {
                            Text("Loading \(e.name)…").textFont(12).foregroundStyle(MStyle.muted)
                                .padding(.leading, CGFloat(depth + 1) * 16 + 34).padding(.vertical, 6)
                        } else if e.isDir && expanded.contains(e.path) && children[e.path]?.isEmpty == true {
                            // A folder named like a file (README.md, CITATION.cff) can be a real, empty folder.
                            Text("Empty folder").textFont(12).foregroundStyle(MStyle.muted)
                                .padding(.leading, CGFloat(depth + 1) * 16 + 34).padding(.vertical, 6)
                        }
                    }
                }
                .padding(.bottom, 80)
            }
        }
    }

    private var visible: [(FileEntry, Int)] {
        var out: [(FileEntry, Int)] = []
        func walk(_ path: String, _ depth: Int) {
            for e in children[path] ?? [] {
                out.append((e, depth))
                if e.isDir && expanded.contains(e.path) { walk(e.path, depth + 1) }
            }
        }
        walk("", 0)
        return out
    }

    /// One tap anywhere on the row: a folder opens or closes, a file opens in the viewer.
    private func row(_ e: FileEntry, depth: Int) -> some View {
        let isOpen = expanded.contains(e.path)
        return Button {
            if e.isDir { withAnimation(MobileMotion.snappy) { toggle(e) } } else { onOpen(e.path) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .glyphFont(10, weight: .semibold).foregroundStyle(MStyle.muted)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 12)
                    .opacity(e.isDir ? 1 : 0)
                Image(systemName: MobileFileIcon.symbol(for: e, expanded: isOpen))
                    .glyphFont(14).foregroundStyle(MobileFileIcon.tint(for: e))
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(e.name).textFont(15).foregroundStyle(MStyle.fg).textLines(1, large: 3).truncationMode(.middle)
                    if hits != nil, e.path != e.name {
                        Text(e.path).textFont(11).foregroundStyle(MStyle.muted).textLines(1, large: 3).truncationMode(.head)
                    }
                }
                Spacer(minLength: 8)
                if !e.isDir {
                    Text(mobileFileSize(Int(e.sizeBytes))).textFont(12).monospacedDigit().foregroundStyle(MStyle.tertiary)
                    Image(systemName: "chevron.forward").glyphFont(11, weight: .semibold).foregroundStyle(MStyle.chevron)
                }
            }
            .padding(.leading, 12 + CGFloat(depth) * 16).padding(.trailing, 16).frame(minHeight: 36)
            .background(selected == e.path ? MStyle.primary.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .mobileZoomSource(.file(e.path), cornerRadius: 10, background: MStyle.screen) // [motion]
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileFileRowStyle())
        .accessibilityLabel(e.isDir ? "\(e.path) folder" : e.path)
        .accessibilityHint(e.isDir ? (isOpen ? "Collapse folder" : "Expand folder") : "Open file")
    }

    private func toggle(_ e: FileEntry) {
        if expanded.contains(e.path) { expanded.remove(e.path); return }
        expanded.insert(e.path)
        guard children[e.path] == nil else { return }
        loading.insert(e.path)
        Task {
            if MobileListsDebug.flag("FONDATION_FILES_SLOW") { try? await Task.sleep(for: .seconds(3)) }
            if case .ok(let l) = await api.list(e.path) { children[e.path] = l }
            loading.remove(e.path)
        }
    }

    private func reload() async {
        if children.isEmpty { state = "loading" }
        if MobileListsDebug.flag("FONDATION_FILES_DENIED") { state = "denied"; return }
        switch await api.list("") {
        case .ok(let l):
            children = ["": l]
            for p in expanded { if case .ok(let c) = await api.list(p) { children[p] = c } }
            state = "ready"
        case .denied: state = "denied"
        case .failed: state = "failed"
        }
    }
}

// MARK: Lecteur d'un fichier

struct MobileFileViewer: View {
    let store: FondationStoreViewModel
    let api: MobileFilesAPI
    let path: String
    let projectRoot: String
    let navigatorVisible: Bool
    let onBack: () -> Void
    let onReturnToChat: () -> Void
    let onToggleNavigator: () -> Void
    let onQuote: (String) -> Void
    let onToast: (String) -> Void
    let onOpenPath: (String) -> Void

    static let previewMaxBytes = 1024 * 1024

    @State private var data: Data?
    @State private var loadedPath: String? // the file on screen: it stays through a cut
    @State private var failed = false
    /// [ios-screens] Code HTTP de l'échec de lecture d'un PDF (PdfPreview.tsx onHttpError).
    @State private var pdfHTTPStatus = 0
    @State private var notFound = false // [w4]
    @State private var mode = "preview"     // preview | source | table
    @State private var wrap = false
    @State private var selectingText = false
    @State private var shareURL: URL?
    @State private var pdfFull = false
    @State private var webStack: [String] = []

    private var connected: Bool { MobileConnectionPhase.of(store) == .connected }
    private var kind: MobileFileKind { MobileFileKind.of(path) }
    private var name: String { (path as NSString).lastPathComponent }
    private var invalid: Bool { path.hasPrefix("/") || path.split(separator: "/").contains("..") || path.isEmpty }
    private var truncated: Bool { (data?.count ?? 0) > Self.previewMaxBytes && [.text, .markdown].contains(kind) || ((data?.count ?? 0) > Self.previewMaxBytes && kind.isDelimited) }
    private var text: String? {
        guard let data else { return nil }
        let slice = data.count > Self.previewMaxBytes ? data.prefix(Self.previewMaxBytes) : data
        if slice.prefix(1024).contains(0) { return nil }
        return String(decoding: slice, as: UTF8.self)
    }
    private var isTextual: Bool { [.text, .markdown, .web].contains(kind) || kind.isDelimited }

    var body: some View {
        VStack(spacing: 0) {
            header
            if invalid {
                MobileFilesMessage(title: "File unavailable", detail: "This file path is invalid.")
            } else if MobileReconnectRules.replacesPage(connected: connected, loaded: loadedPath == path) {
                // [w4] The connection notice in place of a file that is not loaded yet.
                MobileScreensConnectionNotice(store: store, resource: .preview) { store.retryConnectionNow() }
            } else if failed && kind == .pdf {
                // PdfPreview.tsx 20-34 : titre Could not load PDF, détail HTTP ou message par défaut.
                MobileFilesMessage(title: "Could not load PDF",
                                   detail: pdfHTTPStatus >= 300 ? "The server returned HTTP \(pdfHTTPStatus)." : "The PDF could not be loaded.",
                                   action: ("Try again", { Task { await load() } }))
            } else if failed {
                MobileFilesMessage(title: "Preview unavailable",
                                   detail: notFound ? W4FilePreview.notFound(path: (projectRoot as NSString).appendingPathComponent(path))
                                                    : "This file may be missing, unsupported, or unavailable on this environment.",
                                   action: ("Try again", { Task { await load() } }))
            } else if kind == .zip {
                MobileZipArchiveView(api: api, path: path, onQuote: onQuote, onShare: share)
            } else if kind == .audio {
                MobileAudioFilePreview(url: api.rawURL(path))
            } else if kind == .video {
                VideoPlayer(player: AVPlayer(url: api.rawURL(path))).background(Color.black)
            } else if let data {
                content(data)
            } else {
                MobileFilesMessage(title: kind == .image ? "Preparing image preview..." : kind == .pdf ? "Loading PDF..." : "Loading file...")
            }
        }
        .background(MStyle.screen)
        .modifier(MobileFilesTitleBar(enabled: true, title: name, subtitle: subtitle) { barActions })
        .mobileConnectionStatus(store, visible: loadedPath == path)
        .task(id: "\(path)|\(connected)") {
            guard connected, loadedPath != path else { return }
            await load()
        }
        .sheet(item: Binding(get: { shareURL.map { MobileShareItem(url: $0) } }, set: { if $0 == nil { shareURL = nil } })) { item in
            MobileFilesShareSheet(items: [item.url])
        }
        .fullScreenCover(isPresented: $pdfFull) {
            if let data { MobilePDFFullScreen(data: data, name: name) { pdfFull = false } }
        }
    }

    private func load() async {
        guard !invalid else { return }
        // These previews read the file themselves.
        if [.zip, .audio, .video].contains(kind) { loadedPath = path; return }
        data = nil; failed = false; webStack = []; loadedPath = nil
        defer { if data != nil { loadedPath = path } }
        mode = kind.hasPreview ? (kind.isDelimited ? "table" : "preview") : "source"
        if MobileListsDebug.flag("FONDATION_FILES_SLOW") { try? await Task.sleep(for: .seconds(3)) }
        // [ios-screens] FONDATION_FILES_SLOW_SECONDS=<n> : délai de test plus long (preuve "Loading PDF...").
        if let n = Double(UserDefaults.standard.string(forKey: "FONDATION_FILES_SLOW_SECONDS") ?? ""), n > 0 { try? await Task.sleep(for: .seconds(n)) }
        if kind == .pdf {
            let (d, code) = await api.rawWithStatus(path)
            pdfHTTPStatus = code
            if let d, PDFDocument(data: d) != nil { data = d } else { failed = true }
            return
        }
        // [w4] Un 404 dit le chemin vérifié (« The file was not found at <chemin>. »).
        let (d, code) = await api.rawWithStatus(path)
        notFound = code == 404
        if let d, code < 300 || code == 0 { data = d } else { failed = true }
    }

    // En-tête (FileHeader) : le titre, le retour natif et les actions sont dans la barre de
    // navigation (Liquid Glass sur iOS 26) ; sous elle, le choix du mode et l'avis « Partial file ».
    private var header: some View {
        VStack(spacing: 8) {
            if kind.hasPreview && data != nil {
                Picker("Mode", selection: $mode) {
                    if kind.isDelimited { Text("Table").tag("table") } else { Text("Preview").tag("preview") }
                    Text("Source").tag("source")
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
            }
            if truncated {
                HStack(spacing: 6) {
                    Text("Partial file").textFont(12, weight: .semibold).foregroundStyle(MStyle.warning)
                    Text("Preview limited to the first 1 MB of a truncated file.").textFont(12).foregroundStyle(MStyle.muted)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, (kind.hasPreview && data != nil) || truncated ? 8 : 0)
    }

    /// Navigation bar items: Return to chat, the iPad navigator toggle, File actions.
    @ViewBuilder private var barActions: some View {
        FilesGlassGroup {
            FilesGlassIconButton(systemImage: "bubble.left", label: "Return to chat", action: onReturnToChat)
            if UIDevice.current.userInterfaceIdiom == .pad {
                FilesGlassIconButton(systemImage: "sidebar.right", label: navigatorVisible ? "Hide file navigator" : "Show file navigator",
                                     selected: navigatorVisible, action: onToggleNavigator)
            }
            menu
        }
    }

    private var subtitle: String {
        let dir = (path as NSString).deletingLastPathComponent
        if isTextual && mode == "source" || kind == .text { return [MobileFileLanguage.of(path), dir].filter { !$0.isEmpty }.joined(separator: " · ") }
        return dir.isEmpty ? (data.map { mobileFileSize($0.count) } ?? "") : dir
    }

    private var menu: some View {
        Menu {
            if isTextual && mode == "source" {
                Button(wrap ? "Disable word wrap" : "Enable word wrap", systemImage: "text.alignleft") { wrap.toggle() }
                Button(selectingText ? "Done selecting" : "Select text", systemImage: "character.cursor.ibeam") { selectingText.toggle() }
            }
            Button("Copy path", systemImage: "doc.on.doc") {
                MobileCopy.copy(projectRoot.isEmpty ? path : (projectRoot as NSString).appendingPathComponent(path))
            }
            if let text, isTextual {
                Button(truncated ? "Copy preview" : "Copy contents", systemImage: "doc.on.doc") { MobileCopy.copy(text) }
            }
            if kind == .pdf && data != nil {
                Button("Open PDF", systemImage: "arrow.up.left.and.arrow.down.right") { pdfFull = true }
            }
            if kind == .web {
                Button("Open in Safari", systemImage: "safari") { UIApplication.shared.open(api.rawURL(path)) }
            }
            Button("Save or share", systemImage: "square.and.arrow.up") { share() }
        } label: {
            Image(systemName: "ellipsis").glyphFont(15, weight: .semibold).foregroundStyle(MStyle.fg).frame(width: 22, height: 22)
        }
            .filesGlassButton()
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityLabel("File actions")
    }

    private func share() {
        Task {
            var got = data
            if got == nil { got = await api.raw(path) }
            guard let d = got else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try? d.write(to: url)
            shareURL = url
        }
    }

    @ViewBuilder private func content(_ data: Data) -> some View {
        switch kind {
        case .image:
            MobileWorkspaceImagePreview(data: data, name: name, onQuote: { onQuote("![\(name)](\(path))") }, onToast: onToast)
        case .pdf:
            MobilePDFPreview(data: data)
        case .epub:
            MobileEpubPreview(data: data)
        case .web where mode == "preview":
            MobileWebDocumentPreview(api: api, path: webStack.last ?? path, canGoBack: !webStack.isEmpty,
                                     onLink: { p in webStack.append(p) }, onBack: { webStack.removeLast() })
        case .markdown where mode == "preview":
            if let text { MobileFileMarkdownPreview(text: text, dir: (path as NSString).deletingLastPathComponent, onOpenPath: onOpenPath) }
        case .delimited(let sep) where mode == "table":
            if let text { MobileDelimitedPreview(text: text, separator: sep) }
        default:
            if let text {
                MobileSourceFileSurface(text: text, path: path, wrap: wrap, selectingText: selectingText, onQuote: onQuote)
            } else {
                MobileFilesMessage(title: "No preview for this file", detail: "Save or share it to open it in another app.",
                                   action: ("Save or share", share))
            }
        }
    }
}

struct MobileShareItem: Identifiable { let url: URL; var id: String { url.path } }

struct MobileFilesShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: Source (SourceFileSurface)

struct MobileSourceFileSurface: View {
    let text: String
    let path: String
    let wrap: Bool
    let selectingText: Bool
    let onQuote: (String) -> Void
    @State private var selection: ClosedRange<Int>?
    @State private var anchor: Int?
    @State private var lines: [Substring] = []
    /// Lines that start inside a block comment (SourceSyntaxHighlighter).
    @State private var commentStarts: [Bool] = []
    private var language: SourceSyntaxHighlighter.Language? { SourceSyntaxHighlighter.language(forPath: path) }

    var body: some View {
        VStack(spacing: 0) {
            if selectingText {
                ScrollView(wrap ? Axis.Set.vertical : [.vertical, .horizontal]) {
                    Text(text).textFont(12.5, design: .monospaced).foregroundStyle(MStyle.fg)
                        .textSelection(.enabled).padding(12).frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
                }
            } else {
                ScrollView(wrap ? Axis.Set.vertical : [.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(lines.indices, id: \.self) { i in
                            lineRow(i + 1, String(lines[i]), inComment: i < commentStarts.count && commentStarts[i])
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.bottom, selection == nil ? 0 : 72)
                }
            }
        }
        .task(id: "\(path)|\(text.utf8.count)") {
            let split = text.split(separator: "\n", omittingEmptySubsequences: false)
            lines = split
            commentStarts = language.map { SourceSyntaxHighlighter.blockCommentStarts(split, language: $0) } ?? []
        }
        .overlay(alignment: .bottom) {
            if let selection {
                HStack {
                    Text(selection.count == 1 ? "Line \(selection.lowerBound)" : "Lines \(selection.lowerBound)–\(selection.upperBound)")
                        .textFont(13).foregroundStyle(MStyle.muted)
                    Spacer()
                    Button("Clear") { self.selection = nil; anchor = nil }.textFont(14).filesGlassButton()
                    Button("Add to chat") {
                        let body = lines[(selection.lowerBound - 1)...(selection.upperBound - 1)].joined(separator: "\n")
                        let ref = selection.count == 1 ? "\(path):\(selection.lowerBound)" : "\(path):\(selection.lowerBound)-\(selection.upperBound)"
                        onQuote("`\(ref)`\n```\n\(body)\n```\n")
                        self.selection = nil; anchor = nil
                    }
                    .filesGlassProminentButton().controlSize(.regular)
                }
                .padding(.leading, 18).padding(.trailing, 8).padding(.vertical, 8)
                .filesGlassBar()
                .padding(.horizontal, 12).padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(MobileMotion.snappy, value: selection)
    }

    private func lineRow(_ n: Int, _ line: String, inComment: Bool) -> some View {
        let on = selection?.contains(n) == true
        return HStack(alignment: .top, spacing: 10) {
            Text("\(n)").textFont(12, design: .monospaced).foregroundStyle(on ? MStyle.fg : MStyle.muted)
                .frame(width: 36, alignment: .trailing)
                .onTapGesture { anchor = n; selection = n...n }
                .onLongPressGesture {
                    let a = anchor ?? n
                    selection = min(a, n)...max(a, n)
                }
                .accessibilityLabel("Line \(n)")
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(anchor == nil ? "Select line" : "Select line range")
                .accessibilityAction(named: "Select line") { anchor = n; selection = n...n }
                .accessibilityAction(named: "Select line range") { let a = anchor ?? n; selection = min(a, n)...max(a, n) }
            Text(SourceSyntaxHighlighter.highlight(line, language: language, startsInComment: inComment, palette: .dark))
                .textFont(12.5, design: .monospaced)
                .lineLimit(wrap ? nil : 1).fixedSize(horizontal: !wrap, vertical: false)
            if wrap { Spacer(minLength: 0) }
        }
        .padding(.horizontal, 8).padding(.vertical, 1)
        .background(on ? MStyle.primary.opacity(0.18) : .clear)
    }
}

// MARK: Markdown (FileMarkdownPreview)

struct MobileFileMarkdownPreview: View {
    let text: String
    let dir: String
    let onOpenPath: (String) -> Void
    var body: some View {
        ScrollView {
            Text(attributed).textFont(15).foregroundStyle(MStyle.fg).tint(MStyle.primary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                .environment(\.openURL, OpenURLAction { url in
                    // Un lien relatif ouvre le fichier du projet (Open <fichier>).
                    if url.scheme == nil || url.scheme == "fondation-file" {
                        let raw = url.scheme == nil ? url.relativeString : String(url.absoluteString.dropFirst("fondation-file:".count))
                        let target = raw.removingPercentEncoding ?? raw
                        onOpenPath(((dir as NSString).appendingPathComponent(target) as NSString).standardizingPath)
                        return .handled
                    }
                    return .systemAction
                })
                // [w4] Une image du Markdown est un lien « Open <nom> » vers le fichier.
                .modifier(W4MarkdownImageActions(images: W4MarkdownImages.links(in: text)) { href in
                    if let u = URL(string: href), u.scheme == "http" || u.scheme == "https" { UIApplication.shared.open(u); return }
                    let target = href.removingPercentEncoding ?? href
                    onOpenPath(((dir as NSString).appendingPathComponent(target) as NSString).standardizingPath)
                })
        }
    }
    private var attributed: AttributedString {
        let source = W4MarkdownImages.asLinks(text)
        let s = (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(source)
        return s
    }
}

// MARK: CSV / TSV (DelimitedFilePreview)

struct MobileDelimitedPreview: View {
    let text: String
    let separator: Character
    static let maxRows = 100, maxCols = 30

    private var parsed: (rows: [[String]], limited: Bool) {
        var rows: [[String]] = []
        var limited = false
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
            if i >= Self.maxRows { limited = true; break }
            var cells: [String] = []
            var cur = "", quoted = false
            for ch in line {
                if ch == "\"" { quoted.toggle() } else if ch == separator && !quoted { cells.append(cur); cur = "" } else if ch != "\r" { cur.append(ch) }
            }
            cells.append(cur)
            if cells.count > Self.maxCols { limited = true; cells = Array(cells.prefix(Self.maxCols)) }
            rows.append(cells)
        }
        return (rows, limited)
    }

    var body: some View {
        let p = parsed
        VStack(alignment: .leading, spacing: 0) {
            if p.limited {
                Text("Table limited to the first 100 rows and 30 columns. Source shows the rest.")
                    .textFont(12).foregroundStyle(MStyle.muted).padding(.horizontal, 16).padding(.vertical, 8)
            }
            ScrollView([.horizontal, .vertical]) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(Array(p.rows.enumerated()), id: \.offset) { r, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(cell).textFont(13, weight: r == 0 ? .semibold : .regular).foregroundStyle(MStyle.fg)
                                    .lineLimit(1).padding(.horizontal, 10).padding(.vertical, 6)
                                    .frame(minWidth: 60, alignment: .leading)
                                    .border(MStyle.border, width: 0.5)
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
    }
}

// MARK: Image (WorkspaceFileImagePreview)

struct MobileWorkspaceImagePreview: View {
    let data: Data
    let name: String
    let onQuote: () -> Void
    let onToast: (String) -> Void
    @State private var full = false

    var body: some View {
        if let img = UIImage(data: data) {
            Image(uiImage: img).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity).padding(16)
                .onTapGesture { full = true }
                .contextMenu {
                    Button("Save to Photos", systemImage: "tray.and.arrow.down") {
                        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                        onToast("Saved to Photos")
                    }
                    Button("Copy image", systemImage: "doc.on.doc") { UIPasteboard.general.image = img }
                    Button("Add to chat", systemImage: "text.quote") { onQuote() }
                }
                .accessibilityLabel("Open full-screen preview of \(name)")
                .accessibilityHint("Touch and hold for media actions")
                .accessibilityAddTraits(.isButton)
                .fullScreenCover(isPresented: $full) {
                    ZStack(alignment: .topTrailing) {
                        Color.black.ignoresSafeArea()
                        Image(uiImage: img).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                        Button { full = false } label: { Image(systemName: "xmark.circle.fill").glyphFont(28).foregroundStyle(.white) }
                            .accessibilityLabel("Close").padding(20)
                    }
                }
        } else {
            MobileFilesMessage(title: "Image unavailable", detail: "The image could not be rendered.")
        }
    }
}

// MARK: Audio (AudioFilePreview)

@MainActor @Observable
final class MobileAudioModel {
    let player: AVPlayer
    var playing = false
    var ready = false
    var failed = false
    var current: Double = 0
    var duration: Double = 0
    private var observer: Any?
    private var statusTask: Task<Void, Never>?

    init(url: URL) {
        player = AVPlayer()
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.current = t.seconds
                if let d = self.player.currentItem?.duration.seconds, d.isFinite { self.duration = d }
                self.playing = self.player.rate > 0
            }
        }
        retry(url: url)
    }

    /// Le démon sert le fichier en application/octet-stream sans Range : AVPlayer refuse ce flux.
    /// Copie locale avec l'extension du chemin, puis lecture du fichier.
    static func localCopy(_ url: URL) async -> URL? {
        if MobileListsDebug.flag("FONDATION_FILES_SLOW") { try? await Task.sleep(for: .seconds(3)) }
        guard let (tmp, r) = try? await DaemonClient.shared.download(from: url),
              (r as? HTTPURLResponse)?.statusCode ?? 0 < 300 else { return nil }
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "path" }?.value ?? url.path
        let ext = (path as NSString).pathExtension
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("audio-\(UUID().uuidString)").appendingPathExtension(ext)
        do { try FileManager.default.moveItem(at: tmp, to: dest) } catch { return nil }
        return dest
    }

    func watch() {
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let item = self.player.currentItem else { return }
                switch item.status {
                case .readyToPlay: self.ready = true; self.failed = false; return
                case .failed: self.failed = true; return
                default: try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }
    }

    func retry(url: URL) {
        failed = false; ready = false
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            let local = url.isFileURL ? url : await Self.localCopy(url)
            guard let self, !Task.isCancelled else { return }
            guard let local else { self.failed = true; return }
            self.player.replaceCurrentItem(with: AVPlayerItem(url: local))
            self.watch()
        }
    }
    func toggle() { playing ? player.pause() : player.play(); playing.toggle() }
    func skip(_ s: Double) {
        let t = max(0, min(duration > 0 ? duration : .greatestFiniteMagnitude, current + s))
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600))
    }
}

struct MobileAudioFilePreview: View {
    let url: URL
    @State private var model: MobileAudioModel?

    var body: some View {
        VStack(spacing: 20) {
            if let m = model {
                if m.failed {
                    Text("This audio could not be played. Try again or save it to open in another app.")
                        .textFont(14).foregroundStyle(MStyle.danger).multilineTextAlignment(.center)
                    Button("Try again") { m.retry(url: url) }.buttonStyle(.bordered)
                } else {
                    Image(systemName: "waveform").glyphFont(44).foregroundStyle(MStyle.muted)
                    ProgressView(value: m.duration > 0 ? m.current / m.duration : 0).tint(MStyle.primary)
                    HStack {
                        Text(Self.clock(m.current)); Spacer(); Text(m.duration > 0 ? Self.clock(m.duration) : "--:--")
                    }
                    .textFont(12).monospacedDigit().foregroundStyle(MStyle.muted)
                    HStack(spacing: 36) {
                        Button("−15s") { m.skip(-15) }.accessibilityLabel("Back 15 seconds")
                        Button { m.toggle() } label: {
                            if !m.ready { ProgressView() } else { Image(systemName: m.playing ? "pause.fill" : "play.fill").glyphFont(30) }
                        }
                        .accessibilityLabel(m.ready ? (m.playing ? "Pause" : "Play") : "Loading…")
                        .disabled(!m.ready)
                        Button("+15s") { m.skip(15) }.accessibilityLabel("Forward 15 seconds")
                    }
                    .textFont(15, weight: .medium).foregroundStyle(MStyle.fg)
                }
            }
        }
        .padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
        .heardAlone(model?.player)
        .task(id: url) { model = MobileAudioModel(url: url) }
        .onDisappear { model?.player.pause() }
    }

    static func clock(_ s: Double) -> String {
        guard s.isFinite else { return "--:--" }
        let t = Int(s)
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

// MARK: PDF (+ FilePasswordPrompt)

struct MobilePDFKitView: UIViewRepresentable {
    let document: PDFDocument
    func makeUIView(context: Context) -> PDFView {
        let v = PDFView(); v.autoScales = true; v.backgroundColor = .black; v.document = document; return v
    }
    func updateUIView(_ v: PDFView, context: Context) { if v.document !== document { v.document = document } }
}

struct MobilePDFPreview: View {
    let data: Data
    @State private var doc: PDFDocument?
    @State private var locked = false
    @State private var password = ""
    @State private var wrong = false

    var body: some View {
        Group {
            if let doc, !locked {
                MobilePDFKitView(document: doc)
            } else if locked {
                VStack(spacing: 12) {
                    Image(systemName: "lock.doc").glyphFont(36).foregroundStyle(MStyle.muted)
                    Text(wrong ? "Incorrect password. Try again." : "This file requires a password.")
                        .textFont(14).foregroundStyle(wrong ? MStyle.danger : MStyle.muted)
                    MobileScreensSecretField(placeholder: "File password", text: $password, onSubmit: unlock) // [ios-screens] SecretTextInput
                        .padding(.leading, 10)
                        .background(MStyle.overlay.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                    Button("Unlock", action: unlock).fAccentProminentButton(glass: false).disabled(password.isEmpty)
                }
                .padding(32).frame(maxWidth: 360, maxHeight: .infinity)
            } else {
                MobileFilesMessage(title: "Preview unavailable", detail: "This file may be missing, unsupported, or unavailable on this environment.")
            }
        }
        .task {
            let d = PDFDocument(data: data)
            doc = d
            locked = d?.isLocked ?? false
        }
    }

    private func unlock() {
        if doc?.unlock(withPassword: password) == true { locked = false; wrong = false } else { wrong = true; password = "" }
    }
}

struct MobilePDFFullScreen: View {
    let data: Data
    let name: String
    let onClose: () -> Void
    var body: some View {
        NavigationStack {
            MobilePDFPreview(data: data)
                .navigationTitle(name).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done", action: onClose) } }
        }
    }
}

// MARK: HTML natif (WorkspaceFileWebPreview, sans WebView)

enum MobileHTMLText {
    /// HTML vers texte attribué natif (NSAttributedString, pas de WebView).
    @MainActor static func render(_ data: Data) -> AttributedString? {
        guard let ns = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html,
                                                                    .characterEncoding: String.Encoding.utf8.rawValue],
                                               documentAttributes: nil),
              ns.length > 0 else { return nil }
        let m = NSMutableAttributedString(attributedString: ns)
        m.addAttribute(.foregroundColor, value: UIColor.label, range: NSRange(location: 0, length: m.length))
        return try? AttributedString(m, including: \.uiKit)
    }
}

struct MobileWebDocumentPreview: View {
    let api: MobileFilesAPI
    let path: String
    let canGoBack: Bool
    let onLink: (String) -> Void
    let onBack: () -> Void
    @State private var rendered: AttributedString?
    @State private var state = "loading"

    var body: some View {
        VStack(spacing: 0) {
            if canGoBack {
                Button { onBack() } label: { Label("Back to document", systemImage: "chevron.left") }
                    .textFont(14, weight: .medium).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
            switch state {
            case "ready":
                ScrollView {
                    Text(rendered ?? "").frame(maxWidth: .infinity, alignment: .leading).padding(16).tint(MStyle.primary)
                        .environment(\.openURL, OpenURLAction { url in
                            // Le parseur HTML rend les liens relatifs en applewebdata:// ou file:// : tout ce qui
                            // n'est pas web ou mail reste un fichier du dossier courant.
                            if !["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                                let rel = url.scheme == nil ? url.relativeString : url.lastPathComponent
                                onLink(((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(rel))
                                return .handled
                            }
                            return .systemAction
                        })
                }
            case "failed":
                MobilePlainMessage(title: "Preview failed", detail: "The file could not be rendered.")
            default:
                MobilePlainMessage(title: "Preparing preview...", detail: "")
            }
        }
        .task(id: path) {
            state = "loading"
            if MobileListsDebug.flag("FONDATION_FILES_SLOW") { try? await Task.sleep(for: .seconds(3)) }
            guard let d = await api.raw(path), let r = MobileHTMLText.render(d) else { state = "failed"; return }
            rendered = r; state = "ready"
        }
    }
}

struct MobilePlainMessage: View {
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing: 6) {
            Text(title).textFont(16, weight: .semibold).foregroundStyle(MStyle.fg)
            if !detail.isEmpty { Text(detail).textFont(14).foregroundStyle(MStyle.muted) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
    }
}

// MARK: EPUB (EpubFilePreview) : chapitres XHTML lus dans le ZIP, rendus en texte natif.

struct MobileEpubPreview: View {
    let data: Data
    @State private var chapters: [AttributedString]?
    @State private var failed = false
    var body: some View {
        Group {
            if failed {
                MobilePlainMessage(title: "No preview for this file", detail: "The file could not be rendered.")
            } else if let chapters {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(Array(chapters.enumerated()), id: \.offset) { _, c in Text(c).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                    .padding(16)
                }
            } else {
                MobilePlainMessage(title: "Loading file...", detail: "")
            }
        }
        .task {
            guard let zip = try? MobileZipArchive(data: data) else { failed = true; return }
            // Ordre de lecture : le spine de l'OPF, à défaut l'ordre des fichiers.
            var order: [String] = []
            if let opf = zip.entries.first(where: { $0.path.hasSuffix(".opf") }), let od = try? zip.read(opf) {
                let s = String(decoding: od, as: UTF8.self)
                let base = (opf.path as NSString).deletingLastPathComponent
                var hrefs: [String: String] = [:]
                for m in s.matches(of: /<item[^>]*id="([^"]+)"[^>]*href="([^"]+)"/) { hrefs[String(m.1)] = String(m.2) }
                for m in s.matches(of: /<item[^>]*href="([^"]+)"[^>]*id="([^"]+)"/) { hrefs[String(m.2)] = String(m.1) }
                for m in s.matches(of: /<itemref[^>]*idref="([^"]+)"/) {
                    if let h = hrefs[String(m.1)] { order.append(base.isEmpty ? h : base + "/" + h) }
                }
            }
            if order.isEmpty { order = zip.entries.filter { $0.path.hasSuffix(".xhtml") || $0.path.hasSuffix(".html") }.map(\.path) }
            let out = order.compactMap { p in zip.entries.first { $0.path == p }.flatMap { try? zip.read($0) }.flatMap(MobileHTMLText.render) }
            if out.isEmpty { failed = true } else { chapters = out }
        }
    }
}

// MARK: ZIP (ZipArchiveView)

struct MobileZipArchiveView: View {
    let api: MobileFilesAPI
    let path: String
    let onQuote: (String) -> Void
    let onShare: () -> Void

    enum Phase { case start, downloading(Int, Int, Double), ready(MobileZipArchive, Int), failed(String, String?, Int?, Bool, Bool) }
    @State private var phase: Phase = .start
    @State private var query = ""
    @State private var collapsed: Set<String> = []
    @State private var entry: MobileZipEntry?
    @State private var task: Task<Void, Never>?
    @State private var loadAnyway = false

    private var limit: Int {
        if let mb = ComposerDebug.value("FONDATION_ZIP_LIMIT_MB").flatMap(Int.init) { return mb * 1024 * 1024 }
        return MobileZipArchive.archiveMaxBytes
    }

    var body: some View {
        Group {
            switch phase {
            case .start:
                MobilePlainMessage(title: "Opening ZIP...", detail: "")
            case .downloading(let got, let total, let rate):
                VStack(spacing: 12) {
                    Text(total > 0 ? "\(mobileFileSize(got)) of \(mobileFileSize(total))" : mobileFileSize(got))
                        .textFont(14, weight: .medium).foregroundStyle(MStyle.fg)
                    ProgressView(value: total > 0 ? Double(got) / Double(total) : nil).accessibilityLabel("ZIP download progress")
                    Text(rate > 0 && total > got ? "Downloading the ZIP so its files can be listed. \(Self.left(Double(total - got) / rate)) on this connection."
                         : "Downloading the ZIP so its files can be listed.")
                        .textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    Button("Cancel") { task?.cancel() }.buttonStyle(.bordered)
                }
                .padding(32).frame(maxHeight: .infinity)
            case .failed(let title, let detail, let size, let canLoad, let retry):
                VStack(spacing: 8) {
                    Text(title).textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                    Text(size.map(mobileFileSize) ?? detail ?? "").textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        if canLoad { Button("Load anyway") { loadAnyway = true; start() }.fAccentProminentButton(glass: false) }
                        else if retry { Button("Try again") { start() }.fAccentProminentButton(glass: false) }
                        Button("Save ZIP", action: onShare).buttonStyle(.bordered)
                    }
                    .padding(.top, 6)
                }
                .padding(24).frame(maxHeight: .infinity)
            case .ready(let zip, let size):
                if let entry {
                    MobileZipEntryView(zip: zip, entry: entry, onBack: { self.entry = nil }, onQuote: onQuote)
                } else {
                    tree(zip, size: size)
                }
            }
        }
        .task(id: path) { start() }
        .onDisappear { task?.cancel() }
    }

    /// [w4] Secondes sous la minute, minutes arrondies au-dessus ensuite.
    static func left(_ s: Double) -> String {
        let t = max(1, Int(s.rounded(.up)))
        if t < 60 { return t == 1 ? "About 1 second left" : "About \(t) seconds left" }
        let m = Int((Double(t) / 60).rounded(.up))
        return m == 1 ? "About 1 minute left" : "About \(m) minutes left"
    }

    private func start() {
        task?.cancel()
        phase = .start
        task = Task {
            var req = URLRequest(url: api.rawURL(path))
            req.httpMethod = "HEAD"
            let head = try? await DaemonClient.shared.data(for: req)
            let total = Int((head?.1 as? HTTPURLResponse)?.expectedContentLength ?? -1)
            if total > limit && !loadAnyway {
                phase = .failed("This file is too large to preview.", nil, total, true, false)
                return
            }
            do {
                // Téléchargement par délégué (progression par blocs) : l'itération octet par octet était trop lente.
                let t0 = Date()
                let slow = MobileListsDebug.flag("FONDATION_ZIP_SLOW")
                let buf = try await MobileZipDownload.fetch(api.rawURL(path)) { got, expected in
                    Task { @MainActor in
                        if case .ready = phase { return }
                        phase = .downloading(got, expected, Double(got) / max(0.001, Date().timeIntervalSince(t0)))
                    }
                    if slow { Thread.sleep(forTimeInterval: 0.4) }
                }
                let zip = try MobileZipArchive(data: buf)
                collapsed = Set(MobileZipNode.tree(zip.entries).children.filter { $0.entry == nil }.map(\.path))
                phase = .ready(zip, buf.count)
            } catch is CancellationError {
                phase = .failed("Download cancelled", "The ZIP wasn't downloaded. Try again to list its files.", nil, false, true)
            } catch let e as URLError where e.code == .cancelled {
                phase = .failed("Download cancelled", "The ZIP wasn't downloaded. Try again to list its files.", nil, false, true)
            } catch let e as MobileZipError {
                // [w4] Texte de l'erreur ZIP, puis l'invite à ouvrir le fichier ailleurs.
                phase = .failed("Couldn't browse this ZIP", "\(e.text) Save the ZIP to open it in another app.", nil, false, false)
            } catch {
                phase = .failed("Couldn't download this ZIP", "Check the connection to this environment and try again.", nil, false, true)
            }
        }
    }

    private func tree(_ zip: MobileZipArchive, size: Int) -> some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let entries = q.isEmpty ? zip.entries : zip.entries.filter { $0.path.lowercased().contains(q) }
        let root = MobileZipNode.tree(entries)
        let rows = root.rows(collapsed: q.isEmpty ? collapsed : [])
        return VStack(spacing: 0) {
            HStack {
                Text("\(zip.fileCount) \(zip.fileCount == 1 ? "file" : "files") · \(mobileFileSize(size))")
                    .textFont(12).foregroundStyle(MStyle.muted)
                Spacer()
                Button("Save ZIP", action: onShare).textFont(13, weight: .medium)
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            if !zip.entries.isEmpty {
                HStack {
                    Image(systemName: "line.3.horizontal.decrease").foregroundStyle(MStyle.muted)
                    TextField("Filter files in ZIP", text: $query).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(MStyle.muted) }
                            .accessibilityLabel("Clear filter")
                    }
                }
                .padding(8).background(MStyle.overlay.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 16).padding(.bottom, 6)
            }
            if zip.entries.isEmpty {
                MobilePlainMessage(title: "This ZIP is empty", detail: "It has no files.")
            } else if rows.isEmpty {
                VStack(spacing: 8) {
                    Text("No files match “\(query.trimmingCharacters(in: .whitespaces))”").textFont(16, weight: .semibold).foregroundStyle(MStyle.fg)
                    Text("The filter checks file names and folder paths.").textFont(14).foregroundStyle(MStyle.muted)
                    Button("Clear filter") { query = "" }.buttonStyle(.bordered)
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows, id: \.0.path) { node, depth in
                            Button {
                                if let e = node.entry { entry = e }
                                else if collapsed.contains(node.path) { collapsed.remove(node.path) } else { collapsed.insert(node.path) }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: node.entry != nil ? "" : (collapsed.contains(node.path) && q.isEmpty ? "chevron.right" : "chevron.down"))
                                        .glyphFont(10, weight: .semibold).foregroundStyle(MStyle.muted).frame(width: 14)
                                    Image(systemName: node.entry == nil ? "folder" : "doc").foregroundStyle(node.entry == nil ? MStyle.sky : MStyle.muted)
                                    Text(node.label).textFont(15).foregroundStyle(MStyle.fg).lineLimit(1)
                                    Spacer()
                                    Text(node.entry.map { mobileFileSize($0.sizeBytes) }
                                         ?? (collapsed.contains(node.path) && q.isEmpty ? "\(node.fileCount) \(node.fileCount == 1 ? "file" : "files")" : ""))
                                        .textFont(12).foregroundStyle(MStyle.muted)
                                }
                                .padding(.leading, 8 + CGFloat(depth) * 18).padding(.trailing, 12).frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(node.entry?.path ?? "\(node.path) folder")
                            .accessibilityValue(node.entry == nil ? (collapsed.contains(node.path) ? "collapsed" : "expanded") : "")
                        }
                    }
                    .padding(.horizontal, 8).padding(.bottom, 80)
                }
            }
        }
    }
}

struct MobileZipEntryView: View {
    let zip: MobileZipArchive
    let entry: MobileZipEntry
    let onBack: () -> Void
    let onQuote: (String) -> Void
    @State private var data: Data?
    @State private var error: String?
    @State private var showSource = false
    @State private var shareURL: URL?

    private var tooBig: Bool { entry.sizeBytes > MobileZipArchive.entryMaxBytes }
    private var kind: MobileFileKind { MobileFileKind.of(entry.path) }
    private var text: String? { data.flatMap { $0.prefix(1024).contains(0) ? nil : String(decoding: $0, as: UTF8.self) } }
    private var rendered: Bool { (kind.hasPreview || kind == .image) && !showSource }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: onBack) { Image(systemName: "chevron.left") }.accessibilityLabel("Back")
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name).textFont(15, weight: .semibold).foregroundStyle(MStyle.fg).lineLimit(1)
                    Text(mobileFileSize(entry.sizeBytes)).textFont(12).foregroundStyle(MStyle.muted)
                }
                Spacer()
                Menu {
                    if data != nil && (kind.hasPreview || kind == .image) {
                        Button(rendered ? "Show source" : "Show preview") { showSource.toggle() }
                    }
                    if let text { Button("Add to chat", systemImage: "text.quote") { onQuote("`\(entry.path)`\n```\n\(text)\n```\n") } }
                    if let data {
                        Button("Save file", systemImage: "square.and.arrow.up") {
                            let url = FileManager.default.temporaryDirectory.appendingPathComponent(entry.name)
                            try? data.write(to: url); shareURL = url
                        }
                    }
                } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel("File actions")
            }
            .textFont(16).foregroundStyle(MStyle.fg).padding(.horizontal, 16).padding(.vertical, 10)
            if tooBig {
                MobilePlainMessage(title: "Too big to preview",
                                   detail: "Previews stop at \(mobileFileSize(MobileZipArchive.entryMaxBytes)). Save the file to open it in another app.")
            } else if let error {
                MobilePlainMessage(title: "Couldn't read this file", detail: error)
            } else if let data {
                if kind == .image, !showSource, let img = UIImage(data: data) {
                    Image(uiImage: img).resizable().scaledToFit().padding(16).frame(maxHeight: .infinity)
                } else if kind == .markdown, !showSource, let text {
                    MobileFileMarkdownPreview(text: text, dir: "", onOpenPath: { _ in })
                } else if case .delimited(let s) = kind, !showSource, let text {
                    MobileDelimitedPreview(text: text, separator: s)
                } else if let text {
                    MobileSourceFileSurface(text: text, path: entry.path, wrap: false, selectingText: false, onQuote: onQuote)
                } else {
                    MobilePlainMessage(title: "No preview for this file", detail: "Open it in the file viewer, save it, or add it to chat.")
                }
            } else {
                MobilePlainMessage(title: "Loading file...", detail: "")
            }
        }
        .task(id: entry.path) {
            guard !tooBig else { return }
            do { data = try zip.read(entry) } catch { self.error = "Could not read this file." }
        }
        .sheet(item: Binding(get: { shareURL.map { MobileShareItem(url: $0) } }, set: { if $0 == nil { shareURL = nil } })) { item in
            MobileFilesShareSheet(items: [item.url])
        }
    }
}


/// Téléchargement d'une archive avec progression (URLSessionDownloadDelegate) et annulation de la tâche Swift.
final class MobileZipDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var cont: CheckedContinuation<Data, Error>?
    private let progress: @Sendable (Int, Int) -> Void
    private var task: URLSessionDownloadTask?

    private init(progress: @escaping @Sendable (Int, Int) -> Void) { self.progress = progress }

    static func fetch(_ url: URL, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> Data {
        let d = MobileZipDownload(progress: progress)
        let session = URLSession(configuration: .default, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                d.cont = c
                let t = session.downloadTask(with: DaemonClient.shared.withCredential(URLRequest(url: url)))
                d.task = t
                t.resume()
            }
        } onCancel: { d.task?.cancel() }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite e: Int64) {
        progress(Int(w), Int(e))
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        if code >= 300 { cont?.resume(throwing: URLError(.badServerResponse)); cont = nil; return }
        do { cont?.resume(returning: try Data(contentsOf: location)) } catch { cont?.resume(throwing: error) }
        cont = nil
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { cont?.resume(throwing: error); cont = nil }
    }
}

// MARK: - Liquid Glass (écrans Files)

// Liquid Glass chrome of the Files screens (iOS 26, Apple "Adopting Liquid Glass"): glass is for
// the control layer that floats over content (buttons, the search field, the selection bar,
// toasts), never for the content itself (tree rows, source lines). iOS 18 falls back to the
// app's solid surfaces (MStyle).

extension View {
    /// Glass capsule behind a floating control; solid card before iOS 26.
    @ViewBuilder
    func filesGlassCapsule(interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: Capsule())
        } else {
            self.background(MStyle.groupedCard, in: Capsule()).overlay(Capsule().stroke(MStyle.border))
        }
    }

    /// Glass rounded rectangle behind a floating bar (line selection, path header).
    @ViewBuilder
    func filesGlassBar(cornerRadius: CGFloat = 22) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(MStyle.card, in: shape).overlay(shape.stroke(MStyle.border))
        }
    }

    /// `.buttonStyle(.glass)` on iOS 26, bordered before.
    @ViewBuilder
    func filesGlassButton() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }

    /// The shared accent button (glass prominent on iOS 26, label on `FStyle.onAccent`): the main action of a bar.
    @ViewBuilder
    func filesGlassProminentButton() -> some View {
        fAccentProminentButton()
    }
}

/// Round glass icon button: a 38 pt glass circle (44 pt touch area). Inside a navigation bar the
/// bar already draws the glass (iOS 26), so the button stays plain there: glass on glass gave the
/// clipped double capsule.
struct FilesGlassIconButton: View {
    let systemImage: String
    let label: String
    var selected = false
    let action: () -> Void
    @Environment(\.filesInNavigationBar) private var inBar

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .glyphFont(15, weight: .semibold)
                .foregroundStyle(selected ? MStyle.primary : MStyle.fg)
                .frame(width: inBar ? 32 : 38, height: inBar ? 32 : 38)
                .modifier(FilesGlassCircle(enabled: !inBar, selected: selected))
                .contentShape(Circle())
                .frame(width: inBar ? 36 : 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Interactive glass circle (iOS 26), solid card before.
struct FilesGlassCircle: ViewModifier {
    let enabled: Bool
    var selected = false
    func body(content: Content) -> some View {
        if !enabled {
            content
        } else if #available(iOS 26.0, *) {
            content.glassEffect(selected ? .regular.tint(MStyle.primary.opacity(0.25)).interactive() : .regular.interactive(), in: Circle())
        } else {
            content.background(MStyle.groupedCard, in: Circle()).overlay(Circle().stroke(MStyle.border))
        }
    }
}

private struct FilesInNavigationBarKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Set on toolbar items: Files buttons render without their own glass there.
    var filesInNavigationBar: Bool {
        get { self[FilesInNavigationBarKey.self] }
        set { self[FilesInNavigationBarKey.self] = newValue }
    }
}

/// SF Symbol and tint of a tree row, by file kind.
enum MobileFileIcon {
    static func symbol(for e: FileEntry, expanded: Bool) -> String {
        if e.isDir { return expanded ? "folder.fill" : "folder" }
        let ext = (e.name as NSString).pathExtension.lowercased()
        switch MobileFileKind.of(e.name) {
        case .image: return "photo"
        case .audio: return "waveform"
        case .video: return "film"
        case .pdf: return "doc.richtext"
        case .zip: return "doc.zipper"
        case .epub: return "book"
        case .web: return "globe"
        case .delimited: return "tablecells"
        case .markdown: return "text.document"
        case .text:
            if ["json", "yml", "yaml", "toml", "plist", "lock", "xml"].contains(ext) { return "curlybraces" }
            if SourceSyntaxHighlighter.language(forPath: e.name) != nil { return "chevron.left.forwardslash.chevron.right" }
            return "doc.text"
        }
    }

    static func tint(for e: FileEntry) -> Color {
        if e.isDir { return MStyle.sky }
        switch MobileFileKind.of(e.name) {
        case .image, .video: return MStyle.emerald
        case .markdown, .epub: return MStyle.indigo
        case .pdf: return MStyle.danger
        default: return MStyle.muted
        }
    }
}

/// Title, subtitle and trailing actions in the navigation bar (inline). iOS 26 renders the bar
/// items in Liquid Glass; the subtitle sits under the title like `navigationSubtitle`.
struct MobileFilesTitleBar<Actions: View>: ViewModifier {
    let enabled: Bool
    let title: String
    let subtitle: String
    @ViewBuilder var actions: Actions

    func body(content: Content) -> some View {
        if enabled {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(MStyle.screen, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 1) {
                            Text(title).textFont(16, weight: .semibold).foregroundStyle(MStyle.fg).lineLimit(1).truncationMode(.middle)
                            if !subtitle.isEmpty {
                                Text(subtitle).textFont(11).foregroundStyle(MStyle.muted).lineLimit(1).truncationMode(.head)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    ToolbarItem(placement: .topBarTrailing) { actions.environment(\.filesInNavigationBar, true) }
                }
        } else {
            content
        }
    }
}

/// Tree row press feedback: a light fill while the finger is down.
struct MobileFileRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? MStyle.fg.opacity(0.08) : .clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, 0)
    }
}
