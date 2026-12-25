import FondationKit
import PhotosUI
import SwiftUI

// [ios-screens] Écran ThreadReview (features/review/ReviewSheet.tsx) : titre = section (Changes,
// Uncommitted, Latest turn, sinon "Review changes"), sous-titre +A · -R · N comments, "Back to chat",
// bascule "Show changed files" / "Hide changed files", menu "Select diff" (sections + "Hide test files"),
// diff natif ligne par ligne, sélection (appui = ligne, second appui = plage, "Select range end"),
// barre Quote / Comment ("Quote selection in composer", "Comment on selection", "Clear line selection"),
// feuille "Add Comment" (ReviewCommentComposerSheet.tsx) et toast "Quoted in draft".

enum MobileReviewSection: String, CaseIterable, Identifiable {
    case changes, uncommitted, turn, commits
    var id: String { rawValue }
    var title: String {
        switch self { case .changes: "Changes"; case .uncommitted: "Uncommitted"; case .turn: "Latest turn"; case .commits: "Commits" }
    }
}

struct MobileReviewRow: Identifiable, Hashable {
    let id: Int
    let file: String
    let line: DiffLine?
    let header: String?
    var number: UInt32? { line?.newLine ?? line?.oldLine }
}

enum MobileReviewModel {
    /// [ios-screens] élément de contexte "review-comment" ; `text` part tel quel au fournisseur.
    static func contextRecord(_ rs: [MobileReviewRow], text: String) -> ComposerContextRecord {
        var r = ComposerContextRecord(kind: "review-comment")
        r.path = rs.first?.file
        r.text = rs.compactMap { $0.line.map { ($0.kind == "add" ? "+" : $0.kind == "del" ? "-" : " ") + $0.content } }.joined(separator: "\n")
        let quote = MobileReviewCommentSheet.quoteBlock(rs)
        let comment = text.replacingOccurrences(of: quote, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        r.comment = comment.isEmpty ? nil : comment
        r.prompt = text
        return r
    }
    /// reviewFileVisibility.ts : fichiers de test (dossiers test/tests/__tests__/spec, suffixes .test/.spec, _test).
    static func isTestFile(_ path: String) -> Bool {
        let p = path.lowercased()
        let parts = p.split(separator: "/")
        if parts.contains(where: { ["test", "tests", "__tests__", "spec", "specs", "__mocks__"].contains(String($0)) }) { return true }
        let name = (p as NSString).lastPathComponent
        return name.contains(".test.") || name.contains(".spec.") || name.contains("_test.") || name.hasSuffix("tests.swift") || name.hasSuffix("test.swift")
    }

    /// [ios-screens] FONDATION_REVIEW_MAX_ROWS (réglage de test) abaisse la limite pour prouver "Partial diff".
    static var maxRows: Int { let v = UserDefaults.standard.integer(forKey: "FONDATION_REVIEW_MAX_ROWS"); return v > 0 ? v : 4000 }
}

struct MobileScreensReviewScreen: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    @Environment(\.dismiss) private var dismiss
    @AppStorage("fondation.mobile.review.hideTests") var hideTests = false
    /// The options the workspace panel's own diff had: this screen is the only one on the iPhone.
    @State var base = "auto"
    @State var baseLabel: String?
    @State var collapsed: Set<String> = []
    @State var split = SharedPrefs.diffIsSplit()
    @State var wrap = SharedPrefs.wrapsLines()
    @State var ignoreWhitespace = SharedPrefs.diffHidesWhitespace()
    @State private var section: MobileReviewSection = .changes
    @State var files: [DiffFile] = []
    @State private var loading = true
    @State private var error: String?
    /// What the diff on screen was asked with, nil before the first answer.
    @State private var loadedRequest: String?
    @State private var showFiles = false
    @State private var anchor: Int?
    @State private var pendingStart: Int?
    @State private var skipTap = false
    @State private var range: ClosedRange<Int>?
    @State private var commentRows: [MobileReviewRow]?
    @State private var commentCount = 0
    @State private var toast = false
    @State private var jumpTo: String?
    /// [ios-screens] ReviewSheet "Repository" : dépôts du dossier du thread (route /api/threads/{id}/repositories),
    /// nil = "All repositories". Section affichée seulement quand le dossier a plusieurs dépôts.
    @State private var repositories: [MobileReviewRepository] = []
    @State private var repo: String?

    private var visibleFiles: [DiffFile] { hideTests ? files.filter { !MobileReviewModel.isTestFile($0.path) } : files }
    private var hiddenCount: Int { files.count - visibleFiles.count }

    private var rows: [MobileReviewRow] {
        var out: [MobileReviewRow] = []
        for f in visibleFiles {
            out.append(.init(id: out.count, file: f.path, line: nil, header: f.path))
            if collapsed.contains(f.path) { continue }
            for h in f.hunks {
                out.append(.init(id: out.count, file: f.path, line: nil, header: h.header))
                for l in h.lines { out.append(.init(id: out.count, file: f.path, line: l, header: nil)) }
                if out.count > MobileReviewModel.maxRows { return out }
            }
        }
        return out
    }

    private var truncated: Bool {
        visibleFiles.reduce(0) { $0 + 1 + $1.hunks.reduce(0) { $0 + 1 + $1.lines.count } } > MobileReviewModel.maxRows
    }

    private var added: UInt32 { visibleFiles.reduce(0) { $0 + $1.added } }
    private var removed: UInt32 { visibleFiles.reduce(0) { $0 + $1.removed } }

    private var subtitle: String {
        guard !files.isEmpty else { return "" }
        var parts = ["+\(added)", "-\(removed)"]
        if commentCount > 0 { parts.append(commentCount == 1 ? "1 comment" : "\(commentCount) comments") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if MobileReconnectRules.replacesPage(connected: MobileConnectionPhase.of(store) == .connected, loaded: loadedRequest != nil) {
                // EnvironmentConnectionNotice tant que l'environnement n'est pas prêt.
                MobileScreensConnectionNotice(store: store, resource: .review) { store.retryConnectionNow() }
            } else {
                content
            }
            selectionBar
            if toast {
                Text("Quoted in draft")
                    .textFont(14, weight: .medium).foregroundStyle(MStyle.fg).lineLimit(1)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(MStyle.groupedCard, in: Capsule())
                    .padding(.bottom, 12)
                    .transition(.opacity)
                    .accessibilityLabel("Quoted in draft")
            }
        }
        .background(MStyle.screen.ignoresSafeArea())
        // E2E contract (scripts/e2e-user/CONTRACT.md): the diff screen.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.diff.view")
        .navigationBarTitleDisplayMode(.inline)
        // System back button (Liquid Glass, interactive swipe back).
        .toolbarBackground(MStyle.screen, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(files.isEmpty && loading ? "Review changes" : section.title)
                        .textFont(16, weight: .bold).foregroundStyle(MStyle.fg)
                    if !subtitle.isEmpty { Text(subtitle).textFont(12).foregroundStyle(MStyle.muted) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showFiles.toggle() } label: {
                    Image(systemName: "sidebar.right").foregroundStyle(showFiles ? MStyle.primary : MStyle.fg)
                }
                .accessibilityLabel(showFiles ? "Hide changed files" : "Show changed files")
                Menu {
                    Section {
                        ForEach(MobileReviewSection.allCases) { s in
                            Button { section = s } label: {
                                if s == section { Label(s.title, systemImage: "checkmark") } else { Text(s.title) }
                            }
                        }
                    }
                    if repositories.count > 1 {
                        Section("Repository") {
                            Button { repo = nil } label: {
                                if repo == nil { Label("All repositories", systemImage: "checkmark") } else { Text("All repositories") }
                            }
                            ForEach(repositories) { r in
                                Button { repo = r.relativePath } label: {
                                    if repo == r.relativePath {
                                        Label { Text(r.name); Text(r.relativePath) } icon: { Image(systemName: "checkmark") }
                                    } else {
                                        Text(r.name); Text(r.relativePath)
                                    }
                                }
                            }
                        }
                    }
                    if section == .changes || section == .commits { compareMenu }
                    layoutMenu
                    filesMenu
                    Section {
                        Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        if let pid = store.activeProject?.id {
                            Button { Task { await store.gitPush(projectId: pid) } } label: { Label("Push branch", systemImage: "arrow.up") }
                        }
                    }
                } label: { Image(systemName: "arrow.left.arrow.right").foregroundStyle(MStyle.fg) }
                    .accessibilityLabel("Select diff")
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                MobileReviewHookApproval(store: store)
                MergeConflictBanner(store: store) // a merge or a rebase stopped on conflicts
            }
        }
        .mobileConnectionStatus(store, visible: loadedRequest != nil)
        .sheet(isPresented: $showFiles) {
            MobileReviewChangedFiles(files: visibleFiles) { path in showFiles = false; collapsed.remove(path); jumpTo = path }
                .presentationDetents([.medium, .large])
        }
        .sheet(item: Binding(get: { commentRows.map { MobileReviewCommentTarget(rows: $0) } }, set: { commentRows = $0?.rows })) { t in
            MobileReviewCommentSheet(rows: t.rows) { text in
                commentRows = nil
                commentCount += 1
                NotificationCenter.default.post(name: .fondationAddComposerContext, object: MobileReviewModel.contextRecord(t.rows, text: text))
                clearSelection()
            }
        }
        .task(id: "\(request)|\(MobileConnectionPhase.of(store) == .connected)") {
            // The diff being read stays as it is during a cut; it is read again once the Mac is back.
            if MobileConnectionPhase.of(store) != .connected, loadedRequest == request { return }
            await load()
        }
        .task { await loadRepositories() }
        .task { await store.refreshViewedFiles(threadId: threadId) }
        .task {
            // The branches to compare with.
            if let pid = store.activeProject?.id { await store.refreshProjectContext(projectId: pid) }
        }
    }

    @ViewBuilder
    private var content: some View {
        let rows = rows
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let error {
                        band {
                            Text("Review unavailable").textFont(14, weight: .bold).foregroundStyle(MStyle.fg)
                            Text(error).textFont(12).foregroundStyle(MStyle.muted)
                        }
                    }
                    // [w4] Les points de contrôle ne couvrent que le dépôt
                    // racine, les autres dépôts du fil n'ont pas de diff de tour (fondationd api_thread_diff).
                    if section == .turn, repo == nil, !repositories.isEmpty {
                        band {
                            Text("This turn's changes in \(repositories.map(\.name).joined(separator: ", ")) cannot be listed.")
                                .textFont(12).foregroundStyle(MStyle.muted)
                        }
                    }
                    if truncated {
                        band(warning: true) {
                            Text("PARTIAL DIFF").textFont(12, weight: .bold).foregroundStyle(MStyle.warning)
                                .accessibilityLabel("Partial diff")
                            Text("This diff is too large to show in full. Showing the first \(MobileReviewModel.maxRows) lines.")
                                .textFont(12).foregroundStyle(MStyle.warning)
                        }
                    }
                    if visibleFiles.isEmpty && hiddenCount > 0 {
                        VStack(spacing: 10) {
                            Text("Only test files changed").textFont(17, weight: .bold).foregroundStyle(MStyle.fg)
                            Text("Test files are hidden from this review.").textFont(14).foregroundStyle(MStyle.muted)
                            Button("Show test files") { hideTests = false }.buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity).padding(.top, 120)
                    } else if loading && files.isEmpty {
                        VStack(spacing: 10) {
                            ProgressView().tint(MStyle.muted)
                            Text("Loading diff…").textFont(14).foregroundStyle(MStyle.muted)
                        }
                        .frame(maxWidth: .infinity).padding(.top, 160)
                    } else if files.isEmpty && error == nil {
                        Text("No changes").textFont(17, weight: .bold).foregroundStyle(MStyle.fg)
                        .padding(.horizontal, 40).frame(maxWidth: .infinity).padding(.top, 160)
                    } else {
                        if split {
                            ForEach(MobileReviewPair.pairs(rows)) { p in
                                if let l = p.left, l.line == nil { rowView(l).id(l.header == l.file ? "file:\(l.file)" : "row:\(l.id)") }
                                else {
                                    HStack(alignment: .top, spacing: 1) { half(p.left); half(p.right) }
                                }
                            }
                        } else {
                            ForEach(rows) { r in rowView(r).id(r.header == r.file ? "file:\(r.file)" : "row:\(r.id)") }
                        }
                        Color.clear.frame(height: 140)
                    }
                }
            }
            .refreshable { await load() }
            .onChange(of: jumpTo) { _, p in
                guard let p else { return }
                withAnimation { proxy.scrollTo("file:\(p)", anchor: .top) }
                jumpTo = nil
            }
        }
    }

    @ViewBuilder
    func rowView(_ r: MobileReviewRow) -> some View {
        if let h = r.header {
            if h == r.file {
                let f = files.first { $0.path == r.file }
                let closed = collapsed.contains(r.file)
                HStack(spacing: 8) {
                    Image(systemName: closed ? "chevron.right" : "chevron.down").glyphFont(11, weight: .semibold)
                        .foregroundStyle(MStyle.muted).frame(width: 12).accessibilityHidden(true)
                    Text(r.file).textFont(13, weight: .semibold, design: .monospaced).foregroundStyle(MStyle.fg).lineLimit(1).truncationMode(.head)
                    Spacer()
                    if store.viewedFiles.contains(r.file) {
                        Image(systemName: "eye").glyphFont(11).foregroundStyle(MStyle.muted).accessibilityLabel("Viewed")
                    }
                    if let f {
                        Text("+\(f.added)").textFont(12, design: .monospaced).foregroundStyle(MStyle.emerald)
                        Text("-\(f.removed)").textFont(12, design: .monospaced).foregroundStyle(MStyle.danger)
                    }
                }
                .padding(.horizontal, 14).frame(minHeight: 40)
                .background(MStyle.card)
                .overlay(alignment: .bottom) { Rectangle().fill(MStyle.border).frame(height: 1) }
                .contentShape(Rectangle())
                .onTapGesture { if closed { collapsed.remove(r.file) } else { collapsed.insert(r.file) } }
                .contextMenu {
                    Button(store.viewedFiles.contains(r.file) ? "Mark as not viewed" : "Mark as viewed", systemImage: "eye") {
                        Task { await store.toggleFileViewed(filePath: r.file) }
                    }
                    Button("Copy file path", systemImage: "doc.on.doc") { UIPasteboard.general.string = r.file }
                }
                .accessibilityAction(named: closed ? "Expand diff" : "Collapse diff") {
                    if closed { collapsed.remove(r.file) } else { collapsed.insert(r.file) }
                }
                // E2E contract: one element per diff file, value = path.
                .accessibilityElement(children: .contain)
                .e2eMarker("fd.diff.file", value: r.file)
            } else {
                Text(h).textFont(11, design: .monospaced).foregroundStyle(MStyle.sky)
                    .padding(.horizontal, 14).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(MStyle.sky.opacity(0.06))
            }
        } else if let l = r.line {
            let selected = range?.contains(r.id) ?? (anchor == r.id)
            Button { press(r) } label: {
                HStack(alignment: .top, spacing: 6) {
                    Text(r.number.map(String.init) ?? "").textFont(11, design: .monospaced).foregroundStyle(MStyle.muted)
                        .frame(width: 34, alignment: .trailing)
                    Text(l.kind == "add" ? "+" : l.kind == "del" ? "-" : " ").textFont(12, design: .monospaced)
                        .foregroundStyle(l.kind == "add" ? MStyle.emerald : l.kind == "del" ? MStyle.danger : MStyle.muted)
                    Text(l.content.isEmpty ? " " : l.content).textFont(12, design: .monospaced).foregroundStyle(MStyle.fg)
                        .lineLimit(wrap ? nil : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 1).padding(.trailing, 10)
                .background(selected ? MStyle.primary.opacity(0.22) : l.kind == "add" ? MStyle.emerald.opacity(0.08) : l.kind == "del" ? MStyle.danger.opacity(0.08) : .clear)
            }
            .buttonStyle(.plain)
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in startRange(r) })
            .accessibilityLabel("\(r.file) line \(r.number.map(String.init) ?? ""): \(l.content)")
            .accessibilityAddTraits(selected || pendingStart == r.id ? .isSelected : [])
            .accessibilityAction(named: "Select range start") { startRange(r) }
        }
    }

    private func band<C: View>(warning: Bool = false, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) { c() }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(warning ? MStyle.warning.opacity(0.10) : MStyle.card)
    }

    // MARK: Sélection (useReviewCommentSelectionController.ts)

    /// Appui long : début de plage en attente ("Select range end"), comme gesture "longPress".
    private func startRange(_ r: MobileReviewRow) {
        skipTap = true
        pendingStart = r.id; anchor = nil; range = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { skipTap = false }
    }

    private func press(_ r: MobileReviewRow) {
        if skipTap { skipTap = false; return }
        if let p = pendingStart {
            pendingStart = nil
            if let fp = rows.first(where: { $0.id == p }), fp.file == r.file {
                range = min(p, r.id)...max(p, r.id); anchor = nil; return
            }
        }
        if let a = anchor, range == nil || range == a...a, let fa = rows.first(where: { $0.id == a }), fa.file == r.file, a != r.id {
            range = min(a, r.id)...max(a, r.id)
            anchor = nil
        } else {
            anchor = r.id
            range = r.id...r.id
        }
    }

    private func clearSelection() { anchor = nil; range = nil; pendingStart = nil }

    private var selectedRows: [MobileReviewRow] {
        guard let range else { return [] }
        return rows.filter { range.contains($0.id) && $0.line != nil }
    }

    private var rangeLabel: String {
        let rs = selectedRows
        guard let first = rs.first else { return "" }
        let nums = rs.compactMap(\.number)
        let name = (first.file as NSString).lastPathComponent
        if rs.count == 1 { return "\(name):\(first.number.map(String.init) ?? "")" }
        return "\(name):\(nums.first.map(String.init) ?? "")-\(nums.last.map(String.init) ?? "")"
    }

    @ViewBuilder
    private var selectionBar: some View {
        let rs = selectedRows
        if pendingStart != nil && rs.isEmpty {
            HStack {
                Text("Select range end").textFont(13, weight: .semibold).foregroundStyle(MStyle.fg)
                Spacer()
                Button { clearSelection() } label: { Image(systemName: "xmark").glyphFont(13, weight: .semibold) }
                    .accessibilityLabel("Clear line selection")
            }
            .padding(14).background(MStyle.card)
        } else if !rs.isEmpty {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Text(rangeLabel).textFont(12, weight: .bold, design: .monospaced).foregroundStyle(MStyle.fg).lineLimit(1)
                    Text(rs.count == 1 ? "Tap another line to select a range" : "\(rs.count) lines")
                        .textFont(12).foregroundStyle(MStyle.muted).lineLimit(1)
                    Spacer()
                    Button { clearSelection() } label: {
                        Image(systemName: "xmark").glyphFont(12).foregroundStyle(MStyle.muted)
                            .frame(width: 28, height: 28).background(MStyle.groupedCard, in: Circle())
                    }
                    .accessibilityLabel("Clear line selection")
                }
                .padding(.leading, 4)
                HStack(spacing: 8) {
                    Button { quote(rs) } label: {
                        Label("Quote", systemImage: "quote.bubble").textFont(14, weight: .bold).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(minHeight: 44).background(MStyle.primary, in: Capsule())
                    }
                    .accessibilityLabel("Quote selection in composer")
                    Button { commentRows = rs } label: {
                        Label("Comment", systemImage: "text.bubble").textFont(14, weight: .bold).foregroundStyle(MStyle.fg)
                            .frame(maxWidth: .infinity).frame(minHeight: 44)
                            .background(MStyle.groupedCard, in: Capsule())
                            .overlay(Capsule().stroke(MStyle.border, lineWidth: 1))
                    }
                    .accessibilityLabel("Comment on selection")
                }
                .buttonStyle(.plain)
            }
            .padding(12)
            .background(MStyle.card, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(MStyle.border, lineWidth: 1))
            .padding(.horizontal, 16).padding(.bottom, 14)
        }
    }

    private func quote(_ rs: [MobileReviewRow]) {
        NotificationCenter.default.post(name: .fondationAddComposerContext, object: MobileReviewModel.contextRecord(rs, text: MobileReviewCommentSheet.quoteBlock(rs)))
        clearSelection()
        withAnimation { toast = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation { toast = false } }
    }

    /// The diff asked for now.
    private var request: String { "\(section.rawValue)|\(base)|\(ignoreWhitespace)|\(repo ?? "*")" }

    private func load() async {
        let asked = request
        loading = true
        defer { loading = false }
        if asked != loadedRequest { loadedRequest = nil }
        var comps = URLComponents(url: store.baseURL.appendingPathComponent("api/threads/\(threadId)/diff"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "scope", value: section.rawValue == "changes" ? "changes" : section.rawValue), URLQueryItem(name: "base", value: base),
                             URLQueryItem(name: "ignore_ws", value: ignoreWhitespace ? "true" : "false")]
        if let repo { comps?.queryItems?.append(URLQueryItem(name: "repo", value: repo)) }
        guard let url = comps?.url else { return }
        do {
            let (d, r) = try await DaemonClient.shared.data(from: url)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { error = String(data: d, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(code)"; files = []; return }
            let first = files.isEmpty
            let fresh = try JSONDecoder().decode([DiffFile].self, from: d)
            // The same diff again (back from a cut): the lines selected stay selected.
            if fresh != files || loadedRequest == nil { files = fresh; clearSelection() }
            loadedRequest = asked
            if first, !SharedPrefs.diffFilesExpanded() { collapsed = Set(files.map(\.path)) }
            baseLabel = (r as? HTTPURLResponse)?.value(forHTTPHeaderField: "x-fondation-diff-base")
            error = nil
        } catch {
            // The chip under the header already says that the Mac does not answer.
            guard !Task.isCancelled, loadedRequest == nil || MobileConnectionPhase.of(store) == .connected else { return }
            self.error = error.localizedDescription
        }
    }
}

extension MobileScreensReviewScreen {
    fileprivate func loadRepositories() async {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/repositories")
        guard let (d, r) = try? await DaemonClient.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode([MobileReviewRepository].self, from: d) else { return }
        repositories = list.filter { $0.relativePath != "." }
    }
}

struct MobileReviewRepository: Decodable, Identifiable, Equatable {
    let name: String
    let relativePath: String
    var id: String { relativePath }
    enum CodingKeys: String, CodingKey { case name, relativePath = "relative_path" }
}

private struct MobileReviewCommentTarget: Identifiable { let rows: [MobileReviewRow]; var id: Int { rows.first?.id ?? 0 } }

/// Panneau "Changed files" (ReviewFileNavigator) : titre, "N files", lignes fichier avec +/-.
struct MobileReviewChangedFiles: View {
    let files: [DiffFile]
    let onSelect: (String) -> Void
    var body: some View {
        NavigationStack {
            List(files) { f in
                Button { onSelect(f.path) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text((f.path as NSString).lastPathComponent).textFont(15, weight: .medium).foregroundStyle(MStyle.fg)
                            let dir = (f.path as NSString).deletingLastPathComponent
                            if !dir.isEmpty { Text(dir).textFont(12).foregroundStyle(MStyle.muted).lineLimit(1) }
                        }
                        Spacer()
                        Text("+\(f.added)").textFont(12, design: .monospaced).foregroundStyle(MStyle.emerald)
                        Text("-\(f.removed)").textFont(12, design: .monospaced).foregroundStyle(MStyle.danger)
                    }
                }
                .listRowBackground(MStyle.card)
            }
            .scrollContentBackground(.hidden)
            .background(MStyle.screen)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Changed files").textFont(16, weight: .bold).foregroundStyle(MStyle.fg)
                        Text(files.count == 1 ? "1 file" : "\(files.count) files").textFont(12).foregroundStyle(MStyle.muted)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// ReviewCommentComposerSheet.tsx : "Add Comment", libellé Line N / Lines a-b, "Leave a comment...", Add image.
struct MobileReviewCommentSheet: View {
    let rows: [MobileReviewRow]
    let onSubmit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var photo: [PhotosPickerItem] = []
    @State private var imageCount = 0
    @State private var pasteError: String?
    @State private var pastedImages = 0
    @FocusState private var focused: Bool

    static func quoteBlock(_ rs: [MobileReviewRow]) -> String {
        guard let first = rs.first else { return "" }
        let nums = rs.compactMap(\.number)
        let where_ = rs.count == 1 ? "L\(first.number.map(String.init) ?? "")" : "L\(nums.first.map(String.init) ?? "")-L\(nums.last.map(String.init) ?? "")"
        let body = rs.compactMap { r in r.line.map { ($0.kind == "add" ? "+" : $0.kind == "del" ? "-" : " ") + $0.content } }.joined(separator: "\n")
        return "```diff \(first.file):\(where_)\n\(body)\n```"
    }

    private var selectionLabel: String {
        let nums = rows.compactMap(\.number)
        if rows.count == 1 { return nums.first.map { "Line \($0)" } ?? "File comment" }
        if let a = nums.first, let b = nums.last, a < b { return "Lines \(a)-\(b)" }
        return "\(rows.count) lines selected"
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if rows.isEmpty {
                    Text("No selection").textFont(16, weight: .bold).foregroundStyle(MStyle.fg)
                    Text("Select a diff line or range first.").textFont(14).foregroundStyle(MStyle.muted)
                } else {
                    HStack {
                        Text(selectionLabel).textFont(13, weight: .semibold, design: .monospaced).foregroundStyle(MStyle.fg)
                        Text((rows[0].file as NSString).lastPathComponent).textFont(13).foregroundStyle(MStyle.muted)
                    }
                    ScrollView {
                        Text(rows.compactMap { $0.line?.content }.joined(separator: "\n"))
                            .textFont(12, design: .monospaced).foregroundStyle(MStyle.fg)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    }
                    .frame(maxHeight: 140)
                    .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: 10))
                    // Champ natif qui accepte le collage d'images.
                    MobilePasteTextField(text: $text, placeholder: "Leave a comment...") { result in
                        pastedImages += result.images.count
                        if let e = result.error { pasteError = e }
                    }
                    .frame(minHeight: 72, maxHeight: 180)
                    .padding(12)
                    .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: 12))
                    if imageCount + pastedImages > 0 {
                        let n = imageCount + pastedImages
                        Text(n == 1 ? "1 image" : "\(n) images").textFont(12).foregroundStyle(MStyle.muted)
                    }
                }
                Spacer()
            }
            .padding(20)
            .background(MStyle.screen.ignoresSafeArea())
            .navigationTitle("Add Comment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    PhotosPicker(selection: $photo, maxSelectionCount: 4, matching: .images) {
                        Image(systemName: "photo")
                    }
                    .accessibilityLabel("Add image")
                    Button {
                        onSubmit(Self.quoteBlock(rows) + "\n" + text.trimmingCharacters(in: .whitespacesAndNewlines))
                    } label: { Image(systemName: "arrow.up.circle.fill").glyphFont(22) }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || rows.isEmpty)
                        .accessibilityLabel("Add Comment")
                }
            }
            .alert("Could not paste image", isPresented: Binding(get: { pasteError != nil }, set: { if !$0 { pasteError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(pasteError ?? "") }
            .onChange(of: photo) { _, items in imageCount = items.count }
            .onAppear {
                #if DEBUG
                MobilePasteFixture.installIfRequested()
                #endif
            }
        }
        .presentationDetents([.medium, .large])
    }
}
