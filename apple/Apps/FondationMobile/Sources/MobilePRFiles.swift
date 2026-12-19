import SwiftUI
import FondationKit

// [ios-pr] Écran « Changes » de T3 iOS : PullRequestFileRouteScreen (PullRequestRouteScreen.tsx),
// PullRequestFiles.tsx (Review files), PullRequestInlineCommentScreen.tsx (brouillons de commentaires).

struct MobilePRDraftComment: Identifiable, Equatable {
    var id = UUID()
    var path: String
    var line: UInt32
    var body: String
    /// `RIGHT` (ajout ou contexte) | `LEFT` (ligne supprimée), comme `reviewPositionLabel` de T3.
    var side = "RIGHT"
    /// Tête du diff sur lequel le commentaire a été écrit (brouillon périmé si la branche bouge).
    var headSha: String?

    /// T3 `reviewPositionLabel` : « Line N » ou « Old line N ».
    var positionLabel: String { side == "LEFT" ? "Old line \(line)" : "Line \(line)" }
}

struct MobilePRFilesScreen: View {
    @Bindable var store: FondationStoreViewModel
    let projectId: String
    let number: UInt64
    let headSha: String?
    /// [ios-screens] T3 PullRequestFile `path` : fichier à montrer à l'ouverture (même s'il est vu ou masqué).
    var initialPath: String? = nil
    /// [w4] État de la PR (open, closed, merged) : fermée, ses commentaires de ligne ne partent plus.
    var prState: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var files: [DiffFile]?
    @State private var error: String?
    @State private var wordWrap = false
    @State private var hideTests = false
    @State private var hideViewed = false
    @State private var viewed: Set<String> = []
    @State private var collapsed: Set<String> = []
    /// Pages de fichiers (T3 `diff.nextCursor`) : page suivante, échec et chargement.
    @State private var nextPage: UInt32?
    @State private var pageError: String?
    @State private var loadingMore = false
    /// Brouillon périmé dont on choisit la nouvelle ligne (T3 `replacingDraftId`).
    @State private var replacing: MobilePRDraftComment?
    @State private var drafts: [MobilePRDraftComment] = []
    @State private var editing: MobilePRDraftComment?
    @State private var showReview = false
    @State private var showFileList = false
    @State private var scrollTarget: String?
    /// Tête de branche du diff chargé, et tête actuelle (diff périmé : « Reload changes »).
    @State private var diffHead: String?
    @State private var currentHead: String?
    private var staleDiff: Bool { diffHead != nil && currentHead != nil && diffHead != currentHead }

    /// [ios-parity2] T3 isTestChangedFile : tests et leur support (mocks, fixtures), par conventions de chemin.
    private static func isTest(_ path: String) -> Bool { ChangedFileKind.isTest(path) }

    private var visible: [DiffFile] {
        (files ?? []).filter { $0.path == initialPath || (!(hideTests && Self.isTest($0.path)) && !(hideViewed && viewed.contains($0.path))) }
    }

    var body: some View {
        let all = files ?? []
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    // T3 pullRequestDiffPages : le fournisseur n'a pas renvoyé le contenu de certains fichiers (patch tronqué).
                    if all.contains(where: { $0.hunks.isEmpty && $0.added + $0.removed > 0 }) {
                        Text("Some file contents are unavailable. Open the pull request on its provider to see the full changes.")
                            .font(.scaled(12)).foregroundStyle(T3M.muted).padding(.horizontal, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if replacing != nil {
                        HStack(spacing: 8) {
                            Text("Select a current line, then choose “Move draft to this line” from its menu.").font(.scaled(12)).foregroundStyle(T3M.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("Cancel") { replacing = nil }.buttonStyle(.bordered)
                        }
                        .padding(.horizontal, 4)
                    }
                    if staleDiff {
                        HStack(spacing: 8) {
                            Text("The branch changed. Reload before adding line comments.").font(.scaled(12)).foregroundStyle(T3M.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("Reload changes") { Task { await load() } }.buttonStyle(.bordered)
                        }
                        .padding(.horizontal, 4)
                    }
                    if let error {
                        empty("Diff unavailable", "Open this pull request on the provider to see its changes. \(error)")
                        Button("Retry") { Task { await load() } }.buttonStyle(.bordered).frame(maxWidth: .infinity)
                    } else if files == nil {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 40).accessibilityLabel("Loading changes")
                    } else if all.isEmpty && nextPage == nil {
                        empty("No file changes", "This pull request doesn't change any files yet.")
                    } else if visible.isEmpty && !all.isEmpty {
                        if hideViewed && all.allSatisfy({ viewed.contains($0.path) || (hideTests && Self.isTest($0.path)) }) && !all.allSatisfy({ Self.isTest($0.path) }) {
                            empty(nextPage != nil ? "No unviewed files loaded yet" : "All files are hidden", "Viewed files are hidden from this review.")
                            Button("Show viewed files") { hideViewed = false }.fAccentProminentButton(glass: false).frame(maxWidth: .infinity)
                        } else {
                            empty(nextPage != nil ? "No non-test files loaded yet" : "Only test files changed", "Test files are hidden from this review.")
                            Button("Show test files") { hideTests = false }.fAccentProminentButton(glass: false).frame(maxWidth: .infinity)
                        }
                    }
                    // [ios-parity2] T3 ChangeBreakdownLine : Code / Tests / Mocks / Generated / Docs, toutes pages chargées.
                    if error == nil, nextPage == nil,
                       let line = ChangedFileKind.breakdownLine(all.map { ($0.path, Int($0.added), Int($0.removed)) }) {
                        Text(line).font(.scaled(12)).monospacedDigit().foregroundStyle(T3M.muted).lineLimit(2)
                            .padding(.horizontal, 4)
                    }
                    ForEach(visible) { f in fileCard(f).id(f.path) }
                    // T3 FilesFooter : « Load more files », ou « Retry loading files » après un échec de page.
                    if files != nil && error == nil && nextPage != nil {
                        Button { Task { await loadMore() } } label: {
                            HStack(spacing: 8) {
                                if loadingMore { ProgressView().controlSize(.small) }
                                Text(pageError != nil ? "Retry loading files" : "Load more files")
                            }
                            .frame(maxWidth: .infinity).frame(height: 36)
                        }
                        .buttonStyle(.bordered).disabled(loadingMore).padding(.vertical, 8)
                    }
                }
                .padding(12)
            }
            .onChange(of: scrollTarget) { _, t in if let t { withAnimation { proxy.scrollTo(t, anchor: .top) }; scrollTarget = nil } }
        }
        .background(T3M.screen)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .modifier(MobileHidesDock())
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text("Changes").font(.scaled(16, weight: .semibold))
                    Text(subtitle(all)).font(.scaled(11)).foregroundStyle(T3M.muted)
                }
            }
            ToolbarItem(placement: .topBarLeading) { Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close") }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showFileList = true } label: { Image(systemName: "list.bullet") }.accessibilityLabel("Review files")
            }
            ToolbarItem(placement: .topBarTrailing) { optionsMenu }
        }
        .safeAreaInset(edge: .bottom) {
            if !drafts.isEmpty {
                Button { showReview = true } label: {
                    Text("Submit review · \(drafts.count)").font(.scaled(15, weight: .semibold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 44).background(T3M.primary, in: Capsule())
                }
                .padding(.horizontal, 16).padding(.vertical, 8).background(.ultraThinMaterial)
            }
        }
        .sheet(item: $editing) { d in
            MobilePRInlineCommentScreen(draft: d, isNew: !drafts.contains { $0.id == d.id },
                                        stale: d.headSha != nil && (currentHead ?? diffHead) != nil && d.headSha != (currentHead ?? diffHead)) { saved in
                if let i = drafts.firstIndex(where: { $0.id == saved.id }) { drafts[i] = saved } else { drafts.append(saved) }
            } onDelete: { drafts.removeAll { $0.id == d.id } }
        }
        .sheet(isPresented: $showReview) {
            MobilePRReviewSheet(store: store, projectId: projectId, number: number, headSha: diffHead ?? headSha, postOnly: false,
                                drafts: $drafts, currentHead: currentHead ?? diffHead ?? headSha,
                                canSubmitComments: prState == nil || prState == "open") { d in
                showReview = false
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    if d.headSha != nil && d.headSha != (currentHead ?? diffHead) {
                        // T3 : brouillon périmé, on rouvre son fichier pour choisir sa nouvelle ligne.
                        replacing = d; scrollTarget = d.path
                    } else { editing = d }
                }
            }
        }
        .sheet(isPresented: $showFileList) {
            MobilePRReviewFilesSheet(files: all, viewed: viewed, hidden: Set(all.map(\.path)).subtracting(visible.map(\.path))) { path in
                scrollTarget = path
            }
            .presentationDetents([.medium, .large])
        }
        .task { await load() }
        .task {
            // La vue d'ensemble se rafraîchit au retour ; ici on relit la tête toutes les 10 s tant que l'écran est visible.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if let d = try? await store.fetchMobilePullRequestDetail(projectId: projectId, number: number) { currentHead = d.headSha }
            }
        }
    }

    private func subtitle(_ all: [DiffFile]) -> String {
        let a = all.reduce(0) { $0 + Int($1.added) }, r = all.reduce(0) { $0 + Int($1.removed) }
        return "#\(number) · \(all.count == 1 ? "1 file" : "\(all.count) files") · +\(a) −\(r)"
    }

    private var optionsMenu: some View {
        Menu {
            Section {
                Button { showReview = true } label: { Label("Submit review", systemImage: "checkmark.bubble") }
                Button { showReview = true } label: { Label("Add comment", systemImage: "bubble.left") }
            }
            Toggle("Word wrap", isOn: $wordWrap)
            Toggle("Hide test files", isOn: $hideTests)
            Toggle("Hide viewed files", isOn: $hideViewed)
        } label: { Image(systemName: "slider.horizontal.3") }
        .accessibilityLabel("Diff options")
    }

    private func empty(_ t: String, _ d: String) -> some View {
        VStack(spacing: 6) {
            Text(t).font(.scaled(17, weight: .semibold)).foregroundStyle(T3M.fg)
            Text(d).font(.scaled(14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 30)
    }

    private func fileCard(_ f: DiffFile) -> some View {
        let isCollapsed = collapsed.contains(f.path) || viewed.contains(f.path)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { if collapsed.contains(f.path) { collapsed.remove(f.path) } else { collapsed.insert(f.path) } } label: {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down").font(.scaled(11, weight: .semibold)).foregroundStyle(T3M.muted)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.path).font(.scaled(12, design: .monospaced)).foregroundStyle(T3M.fg).lineLimit(1).truncationMode(.head)
                    if let old = f.previousPath { // [ios-parity2] T3 PullRequestFiles « Renamed from … »
                        Text("Renamed from \(old)").font(.scaled(11)).foregroundStyle(T3M.muted).lineLimit(1).truncationMode(.head)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                MobilePRDiffStats(additions: f.added, deletions: f.removed)
                Button { if viewed.contains(f.path) { viewed.remove(f.path) } else { viewed.insert(f.path) } } label: {
                    Image(systemName: viewed.contains(f.path) ? "checkmark.square.fill" : "square").foregroundStyle(viewed.contains(f.path) ? T3M.primary : T3M.muted)
                }
                .accessibilityLabel(viewed.contains(f.path) ? "Viewed" : "Mark as viewed")
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            if !isCollapsed {
                Divider().overlay(T3M.borderSubtle)
                if f.hunks.isEmpty { // [ios-parity2] T3 « No text changes available. » (binaire, renommage pur)
                    Text("No text changes available.").font(.scaled(12)).foregroundStyle(T3M.muted)
                        .padding(.horizontal, 12).padding(.vertical, 12)
                }
                ScrollView(wordWrap ? [] : .horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(f.hunks.enumerated()), id: \.offset) { _, h in
                            Text(h.header).font(.scaled(11, design: .monospaced)).foregroundStyle(T3M.muted)
                                .padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading).background(MobilePR.subtle)
                            ForEach(Array(h.lines.enumerated()), id: \.offset) { _, l in lineRow(f, l) }
                        }
                    }
                    .fixedSize(horizontal: !wordWrap, vertical: false)
                }
            }
        }
        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func lineRow(_ f: DiffFile, _ l: DiffLine) -> some View {
        let add = l.kind == "add" || l.kind == "added", del = l.kind == "del" || l.kind == "remove" || l.kind == "removed"
        let draft = drafts.first { $0.path == f.path && ($0.side == "LEFT" ? (del && l.oldLine == $0.line) : (!del && l.newLine == $0.line)) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 6) {
                Text(l.newLine.map(String.init) ?? l.oldLine.map(String.init) ?? "").font(.scaled(10, design: .monospaced)).foregroundStyle(T3M.tertiary).frame(width: 30, alignment: .trailing)
                Text((add ? "+" : del ? "-" : " ") + l.content).font(.scaled(12, design: .monospaced))
                    .foregroundStyle(add ? MobilePR.emerald : del ? T3M.danger : T3M.fg)
                    .lineLimit(wordWrap ? nil : 1)
                    .frame(maxWidth: wordWrap ? .infinity : nil, alignment: .leading)
            }
            .padding(.horizontal, 8).padding(.vertical, 1)
            .background(add ? MobilePR.emerald.opacity(0.08) : del ? T3M.danger.opacity(0.08) : .clear)
            .contentShape(Rectangle())
            .contextMenu {
                if let n = del ? l.oldLine : l.newLine, !staleDiff {
                    Button {
                        let side = del ? "LEFT" : "RIGHT"
                        if let r = replacing, r.path == f.path {
                            // Même brouillon (même id, même texte), placé sur la ligne choisie.
                            var moved = r; moved.line = n; moved.side = side; moved.headSha = diffHead
                            replacing = nil; editing = moved
                        } else {
                            editing = MobilePRDraftComment(path: f.path, line: n, body: "", side: side, headSha: diffHead)
                        }
                    } label: {
                        if let r = replacing, r.path == f.path {
                            Label("Move draft to this line", systemImage: "arrow.right.to.line")
                        } else {
                            Label("Add review comment", systemImage: "plus.bubble")
                        }
                    }
                }
                Button { MobileCopy.copy(l.content) } label: { Label("Copy line", systemImage: "doc.on.doc") }
            }
            if let draft {
                Button { editing = draft } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Review comment").font(.scaled(11, weight: .semibold)).foregroundStyle(T3M.muted)
                        Text(draft.body).font(.scaled(13)).foregroundStyle(T3M.fg)
                        Text("Tap to edit").font(.scaled(11)).foregroundStyle(T3M.tertiary)
                    }
                    .padding(10).frame(maxWidth: 320, alignment: .leading).background(T3M.card, in: RoundedRectangle(cornerRadius: 10))
                }
                .padding(.leading, 40).padding(.vertical, 4)
            }
        }
    }

    private func load() async {
        let head = (try? await store.fetchMobilePullRequestDetail(projectId: projectId, number: number))?.headSha
        do {
            let page = try await store.fetchPullRequestDiffPage(projectId: projectId, number: number, page: nil)
            let first = files == nil
            files = page.files; nextPage = page.nextPage; pageError = nil
            error = nil; diffHead = head; currentHead = head
            if first, let p = initialPath, page.files.contains(where: { $0.path == p }) {
                try? await Task.sleep(for: .milliseconds(300)); scrollTarget = p
            }
        } catch { self.error = mobilePRErrorText(error) }
    }

    /// T3 `diff.loadMore` / `diff.retry` : page suivante ; en cas d'échec, la même page reste à charger.
    private func loadMore() async {
        guard let page = nextPage, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let p = try await store.fetchPullRequestDiffPage(projectId: projectId, number: number, page: page)
            let known = Set((files ?? []).map(\.path))
            files = (files ?? []) + p.files.filter { !known.contains($0.path) }
            nextPage = p.nextPage; pageError = nil
        } catch { pageError = mobilePRErrorText(error) }
    }
}

/// `PullRequestFiles` : liste « Review files » groupée par dossier.
struct MobilePRReviewFilesSheet: View {
    let files: [DiffFile]
    let viewed: Set<String>
    let hidden: Set<String>
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let matches = files.filter { query.isEmpty || $0.path.localizedCaseInsensitiveContains(query) }
        let groups = Dictionary(grouping: matches) { f -> String in
            let parts = f.path.split(separator: "/"); return parts.count > 1 ? parts.dropLast().joined(separator: "/") : "Repository root"
        }
        NavigationStack {
            List {
                if !viewed.isEmpty && matches.allSatisfy({ viewed.contains($0.path) }) {
                    Text("No unviewed files loaded yet.").foregroundStyle(T3M.muted).listRowBackground(T3M.screen)
                }
                ForEach(groups.keys.sorted(), id: \.self) { dir in
                    Section(dir) {
                        ForEach(groups[dir] ?? []) { f in
                            Button { onPick(f.path); dismiss() } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: viewed.contains(f.path) ? "checkmark.circle.fill" : "doc").foregroundStyle(viewed.contains(f.path) ? T3M.primary : T3M.muted)
                                    Text(f.path.split(separator: "/").last.map(String.init) ?? f.path).foregroundStyle(hidden.contains(f.path) ? T3M.muted : T3M.fg)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    MobilePRDiffStats(additions: f.added, deletions: f.removed)
                                }
                            }
                            .accessibilityLabel("View diff for \(f.path), \(f.added) additions, \(f.removed) deletions")
                            .listRowBackground(T3M.groupedCard)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden).background(T3M.screen)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter review files")
            .navigationTitle("Changed files").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close") } }
        }
    }
}

/// `PullRequestInlineCommentScreen` : brouillon de commentaire de ligne.
struct MobilePRInlineCommentScreen: View {
    @State var draft: MobilePRDraftComment
    let isNew: Bool
    /// [w4] Brouillon écrit sur une autre tête de branche (T3 PullRequestInlineCommentScreen stale).
    var stale = false
    let onSave: (MobilePRDraftComment) -> Void
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(draft.path) · \(draft.positionLabel)").font(.scaled(12, design: .monospaced)).foregroundStyle(T3M.muted)
                TextField("Write feedback on this line…", text: $draft.body, axis: .vertical)
                    .lineLimit(4...10).padding(12).background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("Inline review comment")
                Text("Saved comments are private until you submit your review.").font(.scaled(12)).foregroundStyle(T3M.muted)
                if stale {
                    Text("The branch changed. Return to the current diff and select the line again.")
                        .font(.scaled(14)).foregroundStyle(T3M.danger)
                }
                if !isNew {
                    Button("Delete draft", role: .destructive) { confirmDelete = true }
                }
                Spacer()
            }
            .padding(16).background(T3M.screen)
            .navigationTitle(isNew ? "Review comment" : "Edit review comment").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save draft") { onSave(draft); dismiss() }.disabled(draft.body.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .alert("Delete this draft?", isPresented: $confirmDelete) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { onDelete(); dismiss() }
            } message: { Text("Your other review comments will be kept.") }
        }
        .presentationDetents([.medium, .large])
    }
}
