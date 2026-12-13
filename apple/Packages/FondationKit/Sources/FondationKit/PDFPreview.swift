import SwiftUI
import PDFKit

/// Visionneuse PDF de l'aperçu de fichier, alignée sur PdfViewer de T3 :
/// Previous page / Next page, Zoom out / Zoom in, Fit width, Find in PDF
/// (Next matching page, Close find) et invite de mot de passe (FilePasswordPrompt : Unlock).
public struct PDFPreview: View {
    @Environment(\.colorScheme) private var scheme
    let data: Data

    @State private var document: PDFDocument?
    @State private var locked = false
    @State private var password = ""
    @State private var incorrect = false
    @State private var page = 0
    @State private var pageCount = 0
    @State private var scale: CGFloat = 1
    @State private var fitWidth = true
    @State private var showFind = false
    @State private var findText = ""
    @State private var matches: [PDFSelection] = []
    @State private var matchIndex = 0
    @State private var searching = false
    @FocusState private var findFocused: Bool
    @FocusState private var passwordFocused: Bool

    public init(data: Data) { self.data = data }

    public var body: some View {
        VStack(spacing: 0) {
            if locked {
                passwordPrompt
            } else if let document {
                toolbar
                Rectangle().fill(T3.divider(scheme)).frame(height: 1)
                if showFind { findBar }
                PDFKitView(document: document, page: $page, scale: $scale, fitWidth: $fitWidth,
                           highlight: matches.indices.contains(matchIndex) ? matches[matchIndex] : nil)
            } else {
                Text("Empty content.").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data) { load() }
    }

    private func load() {
        let doc = PDFDocument(data: data)
        document = doc
        locked = doc?.isLocked ?? false
        pageCount = doc?.pageCount ?? 0
        page = 0
        incorrect = false
        password = ""
        if locked { passwordFocused = true }
    }

    // MARK: Mot de passe (T3 FilePasswordPrompt)

    private var passwordPrompt: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock").font(.system(size: 22)).foregroundStyle(T3.textMuted(scheme))
            Text("This file requires a password.").font(.system(size: 13)).foregroundStyle(T3.text(scheme))
            HStack(spacing: 8) {
                SecureField("File password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .focused($passwordFocused)
                    .onSubmit(unlock)
                    .accessibilityLabel("File password")
                Button("Unlock", action: unlock)
                    .disabled(password.isEmpty)
            }
            .frame(maxWidth: 320)
            if incorrect {
                Text("Incorrect password. Try again.").font(.system(size: 12)).foregroundStyle(T3.removed)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func unlock() {
        guard let document, !password.isEmpty else { return }
        if document.unlock(withPassword: password) {
            locked = false
            incorrect = false
            pageCount = document.pageCount
        } else {
            incorrect = true
            password = ""
            passwordFocused = true
        }
    }

    // MARK: Barre d'outils

    private var toolbar: some View {
        HStack(spacing: 2) {
            PanelIconButton(symbol: "chevron.left") { page = max(0, page - 1) }
                .help("Previous page").accessibilityLabel("Previous page")
                .disabled(page <= 0)
            Text("\(pageCount == 0 ? 0 : page + 1) / \(pageCount)")
                .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(T3.textMuted(scheme))
                .frame(minWidth: 52)
                .accessibilityLabel("Page \(page + 1) of \(pageCount)")
            PanelIconButton(symbol: "chevron.right") { page = min(pageCount - 1, page + 1) }
                .help("Next page").accessibilityLabel("Next page")
                .disabled(page >= pageCount - 1)
            Spacer()
            Text(fitWidth ? "Fit" : "\(Int(scale * 100))%")
                .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(T3.textMuted(scheme))
                .frame(minWidth: 40)
            PanelIconButton(symbol: "minus.magnifyingglass") { fitWidth = false; scale = max(0.25, scale / 1.25) }
                .help("Zoom out").accessibilityLabel("Zoom out")
            PanelIconButton(symbol: "plus.magnifyingglass") { fitWidth = false; scale = min(6, scale * 1.25) }
                .help("Zoom in").accessibilityLabel("Zoom in")
            PanelIconButton(symbol: "arrow.left.and.right", active: fitWidth) { fitWidth = true }
                .help("Fit width").accessibilityLabel("Fit width")
            PanelIconButton(symbol: "magnifyingglass", active: showFind) {
                showFind.toggle()
                if showFind { findFocused = true } else { closeFind() }
            }
            .help("Find in PDF").accessibilityLabel("Find in PDF")
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
    }

    // MARK: Recherche (Find in PDF)

    private var findBar: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
            TextField("Find in PDF", text: $findText)
                .textFieldStyle(.plain).font(.system(size: 12.5))
                .focused($findFocused)
                .onSubmit { search() }
                .onChange(of: findText) { _, _ in search() }
                .accessibilityLabel("Find in PDF")
            if searching {
                Text("Searching…").font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme))
            } else if !findText.isEmpty {
                Text(matches.isEmpty ? "0/0" : "\(matchIndex + 1)/\(matches.count)")
                    .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(T3.textMuted(scheme))
                    .accessibilityLabel("\(matches.count) matches")
            }
            PanelIconButton(symbol: "chevron.down") { nextMatch() }
                .help("Next matching page").accessibilityLabel("Next matching page")
                .disabled(matches.isEmpty)
            PanelIconButton(symbol: "xmark") { closeFind() }
                .help("Close find").accessibilityLabel("Close find")
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(T3.pill(scheme).opacity(0.4))
    }

    private func search() {
        guard let document else { return }
        let q = findText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { matches = []; return }
        searching = true
        matches = document.findString(q, withOptions: [.caseInsensitive])
        searching = false
        matchIndex = 0
        jumpToMatch()
    }

    private func nextMatch() {
        guard !matches.isEmpty else { return }
        matchIndex = (matchIndex + 1) % matches.count
        jumpToMatch()
    }

    private func jumpToMatch() {
        guard let document, matches.indices.contains(matchIndex),
              let p = matches[matchIndex].pages.first else { return }
        page = document.index(for: p)
    }

    private func closeFind() {
        showFind = false
        findText = ""
        matches = []
    }
}

// MARK: Pont PDFKit

#if os(macOS)
private struct PDFKitView: NSViewRepresentable {
    let document: PDFDocument
    @Binding var page: Int
    @Binding var scale: CGFloat
    @Binding var fitWidth: Bool
    let highlight: PDFSelection?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> PDFView {
        let v = PDFView()
        v.displayMode = .singlePageContinuous
        v.displaysPageBreaks = true
        v.backgroundColor = .clear
        v.document = document
        v.autoScales = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.pageChanged(_:)),
                                               name: .PDFViewPageChanged, object: v)
        return v
    }

    func updateNSView(_ v: PDFView, context: Context) {
        context.coordinator.parent = self
        apply(v)
    }

    @MainActor final class Coordinator: NSObject {
        var parent: PDFKitView
        init(_ p: PDFKitView) { parent = p }
        @MainActor @objc func pageChanged(_ n: Notification) {
            guard let v = n.object as? PDFView, let p = v.currentPage, let doc = v.document else { return }
            let i = doc.index(for: p)
            if parent.page != i { parent.page = i }
        }
    }
}
#else
private struct PDFKitView: UIViewRepresentable {
    let document: PDFDocument
    @Binding var page: Int
    @Binding var scale: CGFloat
    @Binding var fitWidth: Bool
    let highlight: PDFSelection?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.displayMode = .singlePageContinuous
        v.displaysPageBreaks = true
        v.backgroundColor = .clear
        v.document = document
        v.autoScales = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.pageChanged(_:)),
                                               name: .PDFViewPageChanged, object: v)
        return v
    }

    func updateUIView(_ v: PDFView, context: Context) {
        context.coordinator.parent = self
        apply(v)
    }

    @MainActor final class Coordinator: NSObject {
        var parent: PDFKitView
        init(_ p: PDFKitView) { parent = p }
        @MainActor @objc func pageChanged(_ n: Notification) {
            guard let v = n.object as? PDFView, let p = v.currentPage, let doc = v.document else { return }
            let i = doc.index(for: p)
            if parent.page != i { parent.page = i }
        }
    }
}
#endif

private extension PDFKitView {
    func apply(_ v: PDFView) {
        if v.document !== document { v.document = document }
        if fitWidth {
            v.autoScales = true
        } else {
            v.autoScales = false
            if abs(v.scaleFactor - scale) > 0.001 { v.scaleFactor = scale }
        }
        if let target = document.page(at: page), v.currentPage !== target { v.go(to: target) }
        if let highlight {
            v.setCurrentSelection(highlight, animate: false)
            v.highlightedSelections = [highlight]
        } else {
            v.highlightedSelections = nil
        }
    }
}
