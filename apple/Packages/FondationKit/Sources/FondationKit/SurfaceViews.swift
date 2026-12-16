import SwiftUI
import UniformTypeIdentifiers
import WebKit

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// ── 1. Diff (calqué sur le panneau Diff de T3) ──

/// Bouton icône des barres de panneau : cible 28 × 28, glyphe 13, survol et état actif sur la même pastille.
struct PanelIconButton: View {
    @Environment(\.colorScheme) private var scheme
    let symbol: String
    var active = false
    var action: () -> Void = {}
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(active || hovered ? T3.textStrong(scheme) : T3.textMuted(scheme))
                .frame(width: 28, height: 28)
                .background(active ? T3.pill(scheme) : hovered ? T3.textStrong(scheme).opacity(scheme == .dark ? 0.06 : 0.05) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

/// Séparateur vertical fin des barres de panneau.
struct PanelToolbarSeparator: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Rectangle().fill(T3.textMuted(scheme).opacity(0.25)).frame(width: 1, height: 16).padding(.horizontal, 4)
    }
}

struct DropdownLabel: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var strong = true
    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 13, weight: strong ? .medium : .regular))
                .lineLimit(1).truncationMode(.tail)
            Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold))
        }
        .foregroundStyle(strong ? T3.textStrong(scheme) : T3.textMuted(scheme))
    }
}

struct DiffStat: View {
    let added: UInt32
    let removed: UInt32
    var body: some View {
        HStack(spacing: 8) {
            Text("+\(added)").foregroundStyle(T3.added)
            Text("-\(removed)").foregroundStyle(T3.removed)
        }
        .font(.system(size: 11.5, design: .monospaced))
    }
}

public struct DiffInspectorView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    public let onSendComment: (String) -> Void

    @State private var expanded: Set<String> = []
    @State private var split = UserDefaults.standard.string(forKey: "pref.diff.layout") == "split"
    @State private var wrap = UserDefaults.standard.object(forKey: "pref.appearance.wordWrap") as? Bool ?? false
    @State private var commentDraft: [String: String] = [:]
    @State private var hideTests = UserDefaults.standard.bool(forKey: "pref.diff.hideTestFiles")
    /// Ligne en cours de commentaire : "chemin#hunk#ligne#côté".
    @State private var commentTarget: String?
    @State private var lineComment = ""
    @FocusState private var lineCommentFocused: Bool
    /// Commentaires de ligne posés (annotations T3 avec "Delete comment"), par clé de ligne.
    @State private var lineComments: [String: [(text: String, block: String)]] = [:]
    /// Arbre de fichiers du diff (T3 : Show file tree / Hide file tree).
    @State private var showTree = UserDefaults.standard.bool(forKey: "pref.diff.showFileTree")
    @State private var collapsedDirs: Set<String> = []
    /// Dépôt affiché : nil = All repositories.
    @State private var repoFilter: String?

    public init(store: FondationStoreViewModel, onSendComment: @escaping (String) -> Void) {
        self.store = store
        self.onSendComment = onSendComment
    }

    private static let scopes: [(String, String)] = [
        ("changes", "Changes"), ("uncommitted", "Uncommitted"), ("turn", "Latest turn"), ("commits", "Commits"),
    ]

    private var scopeTitle: String { Self.scopes.first { $0.0 == store.diffScope }?.1 ?? "Changes" }
    /// La cible de comparaison n'a de sens que pour Changes et Commits.
    private var targetApplies: Bool { store.diffScope == "changes" || store.diffScope == "commits" }

    private var baseTitle: String {
        if let label = store.diffBaseLabel, !label.isEmpty {
            return store.diffBase == "auto" && targetApplies ? "\(label) (auto)" : label
        }
        return store.diffBase == "auto" ? "Automatic" : store.diffBase
    }

    private var totals: (UInt32, UInt32) {
        (visibleDiffs.reduce(0) { $0 + $1.added }, visibleDiffs.reduce(0) { $0 + $1.removed })
    }

    /// Fichier de test (conventions Swift, Rust, JS/TS, Python, Go).
    public static func isTestFile(_ path: String) -> Bool {
        let lower = path.lowercased()
        let name = (lower as NSString).lastPathComponent
        let dirs = lower.split(separator: "/").dropLast().map(String.init)
        if dirs.contains(where: { ["test", "tests", "__tests__", "__mocks__", "spec", "specs", "e2e", "testdata", "fixtures"].contains($0) || $0.hasSuffix("tests") }) {
            return true
        }
        return name.contains(".test.") || name.contains(".spec.") || name.hasSuffix("_test.go") || name.hasSuffix("_test.rs")
            || name.hasSuffix("_test.py") || name.hasPrefix("test_") || name.hasSuffix("tests.swift") || name.hasSuffix("test.swift")
    }

    private var visibleDiffs: [DiffFile] {
        hideTests ? store.currentDiffs.filter { !Self.isTestFile($0.path) } : store.currentDiffs
    }

    private var hiddenTestCount: Int { hideTests ? store.currentDiffs.count - visibleDiffs.count : 0 }
    private var allExpanded: Bool { !visibleDiffs.isEmpty && visibleDiffs.allSatisfy { expanded.contains($0.path) } }

    private func setAllExpanded(_ on: Bool) {
        if on { expanded.formUnion(visibleDiffs.map(\.path)) } else { expanded = [] }
    }

    private func refresh() {
        if let tid = store.selectedThreadId { Task { await store.refreshDiff(threadId: tid) } }
    }

    public var body: some View {
        VStack(spacing: 0) {
            diffToolbar
            .padding(.horizontal, 12)
            // minWidth 0 : un en-tête trop large ne dicte plus la largeur du panneau (sinon toute la
            // vue s'élargit, se centre et déborde à gauche sous le scroller du fil).
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .frame(height: 40)
            .clipped()
            .onChange(of: store.diffScope) { _, _ in refresh() }
            .onChange(of: store.diffBase) { _, _ in refresh() }
            .onChange(of: store.diffIgnoreWhitespace) { _, _ in refresh() }
            .task(id: store.selectedThreadId) { refresh() }
            .onChange(of: store.currentDiffs.map(\.path)) { _, paths in
                // T3 : fichiers dépliés par défaut (réglage Default diff file state).
                if UserDefaults.standard.string(forKey: "pref.diff.fileState") != "collapsed" { expanded.formUnion(paths) }
            }
            .onAppear {
                if UserDefaults.standard.string(forKey: "pref.diff.fileState") != "collapsed" { expanded = Set(store.currentDiffs.map(\.path)) }
                if UserDefaults.standard.bool(forKey: "pref.diff.hideWhitespace") { store.diffIgnoreWhitespace = true }
            }

            if let hook = store.pendingHookApproval {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Git hook detected: \(hook.hooks.joined(separator: ", "))")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("BLAKE3 \(hook.digest.prefix(16))…")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(T3.textMuted(scheme))
                    HStack {
                        Button("Approve and push") { Task { await store.approvePushHooksAndRetry() } }
                        Button("Cancel") { store.pendingHookApproval = nil }
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(T3.pill(scheme))
            }

            // Merge ou rebase en cours dans le worktree du fil : accès à la résolution des conflits.
            MergeConflictBanner(store: store)

            HStack(spacing: 0) {
            if showTree && !visibleDiffs.isEmpty {
                fileTree
                    .frame(width: 190)
                Rectangle().fill(T3.divider(scheme)).frame(width: 1)
            }
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if hiddenTestCount > 0 {
                        HStack(spacing: 6) {
                            Image(systemName: "eye.slash").font(.system(size: 10.5))
                            Spacer()
                            // T3 : « Show N hidden test file(s) » réaffiche les fichiers de test.
                            Button(hiddenTestCount == 1 ? "Show 1 hidden test file" : "Show \(hiddenTestCount) hidden test files") {
                                hideTests = false
                                UserDefaults.standard.set(false, forKey: "pref.diff.hideTestFiles")
                            }
                            .buttonStyle(.plain).foregroundStyle(T3.text(scheme))
                        }
                        .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                        .padding(.horizontal, 12).frame(height: 28)
                    }
                    if visibleDiffs.isEmpty && hiddenTestCount == 0 && store.diffLoading {
                        // T3 DiffPanelLoadingState, libellé selon la portée.
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(store.diffScope == "turn" ? "Loading checkpoint diff..." : store.diffScope == "commits" ? "Loading commits..." : "Loading diff…")
                        }
                        .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                        .frame(maxWidth: .infinity).padding(.top, 40)
                    } else if visibleDiffs.isEmpty && hiddenTestCount == 0 && store.diffLoadFailed {
                        VStack(spacing: 8) {
                            Text("Could not load the diff.").foregroundStyle(T3.textMuted(scheme))
                            Button("Retry loading diff") { refresh() }.buttonStyle(.borderless) // .link est macOS seulement
                        }
                        .font(.system(size: 13)).frame(maxWidth: .infinity).padding(.top, 40)
                    } else if visibleDiffs.isEmpty && hiddenTestCount == 0 && store.diffScope == "turn"
                                && store.currentPage?.items.contains(where: { $0.kind.type == "checkpoint" }) == false {
                        // T3 : aucun point de contrôle de fin de tour encore.
                        Text("No completed turns yet.")
                            .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                            .frame(maxWidth: .infinity).padding(.top, 40)
                    } else if visibleDiffs.isEmpty && hiddenTestCount == 0 {
                        Text(store.diffScope == "turn" ? "No changes in the latest turn" : "No changes")
                            .font(.system(size: 13))
                            .foregroundStyle(T3.textMuted(scheme))
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                    ForEach(visibleDiffs) { file in
                        fileRow(file).id("diff-file:" + file.path)
                        if expanded.contains(file.path) {
                            hunks(file)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .onChange(of: scrollTarget) { _, target in
                guard let target else { return }
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("diff-file:" + target, anchor: .top) }
                scrollTarget = nil
            }
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
    }

    @State private var scrollTarget: String?

    // MARK: Barre d'outils (pickers, stats, actions ; débordement dans « … » quand le panneau est étroit)

    /// Les variantes vont de la plus complète à la plus compacte ; `ViewThatFits` garde la première qui tient.
    /// Rien ne se tronque ni ne se rogne au bord droit : ce qui ne tient pas passe dans le menu « More diff actions ».
    private var diffToolbar: some View {
        ViewThatFits(in: .horizontal) {
            toolbarRow(repo: true, base: true, stat: true) {
                HStack(spacing: 2) {
                    treeButton; refreshButton; expandButton
                    PanelToolbarSeparator()
                    stackedButton; splitButton
                    PanelToolbarSeparator()
                    wrapButton; whitespaceButton
                    overflowMenu(compact: false)
                }
            }
            toolbarRow(repo: true, base: true, stat: true) {
                HStack(spacing: 2) {
                    treeButton
                    PanelToolbarSeparator()
                    stackedButton; splitButton
                    overflowMenu(compact: true)
                }
            }
            toolbarRow(repo: false, base: true, stat: true) {
                HStack(spacing: 2) {
                    treeButton
                    PanelToolbarSeparator()
                    stackedButton; splitButton
                    overflowMenu(compact: true)
                }
            }
            toolbarRow(repo: false, base: true, stat: true) {
                HStack(spacing: 2) { overflowMenu(compact: true) }
            }
            toolbarRow(repo: false, base: false, stat: false) {
                HStack(spacing: 2) { overflowMenu(compact: true) }
            }
        }
    }

    private func toolbarRow<Actions: View>(repo: Bool, base: Bool, stat: Bool, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 8) {
            if repo && store.activeProject != nil { repositoryMenu }
            scopeMenu
            if base {
                Text("vs").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme)).fixedSize()
                baseMenu
            }
            Spacer(minLength: 8)
            if stat { DiffStat(added: totals.0, removed: totals.1).fixedSize() }
            actions().fixedSize()
        }
    }

    private var scopeMenu: some View {
        Menu {
            ForEach(Self.scopes, id: \.0) { key, title in
                Button { store.diffScope = key } label: {
                    if store.diffScope == key { Label(title, systemImage: "checkmark") } else { Text(title) }
                }
            }
        } label: { DropdownLabel(title: scopeTitle) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .frame(height: 28)
            .help("Diff scope")
            .accessibilityLabel("Diff scope: \(scopeTitle)")
    }

    @ViewBuilder private var baseMenuItems: some View {
        Button { store.diffBase = "auto" } label: {
            if store.diffBase == "auto" { Label("Automatic", systemImage: "checkmark") } else { Text("Automatic") }
        }
        let local = store.gitRefs.filter { !$0.isRemote }
        let remote = store.gitRefs.filter { $0.isRemote }
        if !local.isEmpty {
            Section("Branch") {
                ForEach(local) { r in Button(r.name) { store.diffBase = r.name } }
            }
        }
        if !remote.isEmpty {
            Section("Remote") {
                ForEach(remote) { r in Button(r.name) { store.diffBase = r.name } }
            }
        }
    }

    private var baseMenu: some View {
        Menu { baseMenuItems } label: { DropdownLabel(title: Self.clipped(baseTitle, 24), strong: false) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            // Largeur à la taille du libellé (borné à 24 caractères) : pas de vide ni de troncature
            // arbitraire ; quand la place manque, ViewThatFits passe à une variante plus compacte.
            .fixedSize()
            .frame(height: 28)
            .disabled(!targetApplies)
            .help("Change comparison target")
            .accessibilityLabel("Change comparison target. Currently \(baseTitle)")
    }

    /// Libellé borné pour les pickers : le texte entier reste dans l'infobulle et l'accessibilité.
    static func clipped(_ s: String, _ max: Int) -> String { s.count > max ? String(s.prefix(max - 1)) + "…" : s }

    private var treeButton: some View {
        PanelIconButton(symbol: "sidebar.left", active: showTree) { toggleTree() }
            .help(showTree ? "Hide file tree" : "Show file tree")
            .accessibilityLabel(showTree ? "Hide file tree" : "Show file tree")
    }

    private var refreshButton: some View {
        PanelIconButton(symbol: "arrow.clockwise") { refresh() }
            .help("Refresh diff").accessibilityLabel("Refresh diff")
    }

    private var expandButton: some View {
        PanelIconButton(symbol: allExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical") { setAllExpanded(!allExpanded) }
            .help(allExpanded ? "Collapse all files" : "Expand all files")
            .accessibilityLabel(allExpanded ? "Collapse all files" : "Expand all files")
    }

    private var stackedButton: some View {
        PanelIconButton(symbol: "rectangle.split.1x2", active: !split) { split = false }
            .help("Stacked diff view").accessibilityLabel("Stacked diff view")
    }

    private var splitButton: some View {
        PanelIconButton(symbol: "rectangle.split.2x1", active: split) { split = true }
            .help("Split diff view").accessibilityLabel("Split diff view")
    }

    private var wrapButton: some View {
        PanelIconButton(symbol: "text.word.spacing", active: wrap) { wrap.toggle() }
            .help(wrap ? "Disable diff line wrapping" : "Enable diff line wrapping")
            .accessibilityLabel(wrap ? "Disable diff line wrapping" : "Enable diff line wrapping")
    }

    private var whitespaceButton: some View {
        PanelIconButton(symbol: "paragraphsign", active: store.diffIgnoreWhitespace) { store.diffIgnoreWhitespace.toggle() }
            .help(store.diffIgnoreWhitespace ? "Show whitespace changes" : "Ignore whitespace changes")
            .accessibilityLabel(store.diffIgnoreWhitespace ? "Show whitespace changes" : "Ignore whitespace changes")
    }

    private func toggleTree() {
        showTree.toggle()
        UserDefaults.standard.set(showTree, forKey: "pref.diff.showFileTree")
    }

    /// Menu « … » : options du diff, plus les actions masquées quand la barre est compacte.
    private func overflowMenu(compact: Bool) -> some View {
        Menu {
            if compact {
                if store.activeProject != nil {
                    Picker("Repository", selection: Binding(get: { repoFilter ?? "" }, set: { repoFilter = $0.isEmpty ? nil : $0 })) {
                        Text("All repositories").tag("")
                        Text(projectFolderTitle).tag(projectFolderTitle)
                    }
                }
                if targetApplies { Menu("Compare with: \(baseTitle)") { baseMenuItems } }
                Section {
                    Toggle("Show file tree", isOn: Binding(get: { showTree }, set: { if $0 != showTree { toggleTree() } }))
                    Picker("Layout", selection: $split) {
                        Text("Stacked").tag(false)
                        Text("Split").tag(true)
                    }
                    Toggle("Wrap lines", isOn: $wrap)
                    Toggle("Ignore whitespace", isOn: Binding(get: { store.diffIgnoreWhitespace }, set: { store.diffIgnoreWhitespace = $0 }))
                }
                Button("Refresh diff") { refresh() }
            }
            Toggle("Hide test files", isOn: Binding(get: { hideTests }, set: {
                hideTests = $0
                UserDefaults.standard.set($0, forKey: "pref.diff.hideTestFiles")
            }))
            Button("Expand all files") { setAllExpanded(true) }
            Button("Collapse all files") { setAllExpanded(false) }
            Divider()
            Button("Mark all as viewed") {
                for f in store.currentDiffs where !store.viewedFiles.contains(f.path) {
                    Task { await store.toggleFileViewed(filePath: f.path) }
                }
            }
            Button("Mark all as not viewed") {
                for f in store.currentDiffs where store.viewedFiles.contains(f.path) {
                    Task { await store.toggleFileViewed(filePath: f.path) }
                }
            }
            if let pid = store.activeProject?.id {
                Divider()
                Button("Push branch") { Task { await store.gitPush(projectId: pid) } }
            }
        } label: {
            Image(systemName: compact ? "ellipsis" : "slider.horizontal.3").font(.system(size: 13))
                .foregroundStyle(T3.textMuted(scheme))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(compact ? "More diff actions" : "Diff options")
        .accessibilityLabel(compact ? "More diff actions" : "Diff options")
    }

    // MARK: Dépôt (T3 : "Repository: <name>", All repositories / Project folder)

    private var projectFolderTitle: String { store.activeProject?.name ?? "Project folder" }

    private var repositoryMenu: some View {
        let title = repoFilter ?? "All repositories"
        return Menu {
            Button { repoFilter = nil } label: {
                if repoFilter == nil { Label("All repositories", systemImage: "checkmark") } else { Text("All repositories") }
            }
            Divider()
            Button { repoFilter = projectFolderTitle } label: {
                if repoFilter == projectFolderTitle { Label(projectFolderTitle, systemImage: "checkmark") } else { Text(projectFolderTitle) }
            }
        } label: { DropdownLabel(title: Self.clipped(title, 20), strong: false) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .fixedSize()
            .frame(height: 28)
            .help("Repository: \(title)")
            .accessibilityLabel("Repository: \(title)")
    }

    // MARK: Arbre de fichiers (T3 : Collapse all folders / Expand all folders)

    private struct TreeRow: Identifiable {
        let id: String
        let name: String
        let depth: Int
        let isDir: Bool
        let file: DiffFile?
    }

    private var allDirs: [String] {
        var dirs = Set<String>()
        for f in visibleDiffs {
            let parts = f.path.split(separator: "/").dropLast()
            for i in parts.indices { dirs.insert(parts[...i].joined(separator: "/")) }
        }
        return dirs.sorted()
    }

    private var treeRows: [TreeRow] {
        var rows: [TreeRow] = []
        var emitted = Set<String>()
        for f in visibleDiffs.sorted(by: { $0.path < $1.path }) {
            let parts = f.path.split(separator: "/").map(String.init)
            var hidden = false
            for i in 0..<(parts.count - 1) {
                let dir = parts[...i].joined(separator: "/")
                if !emitted.contains(dir) && !hidden {
                    emitted.insert(dir)
                    rows.append(TreeRow(id: "d:" + dir, name: parts[i], depth: i, isDir: true, file: nil))
                }
                if collapsedDirs.contains(dir) { hidden = true }
            }
            if !hidden { rows.append(TreeRow(id: "f:" + f.path, name: parts.last ?? f.path, depth: parts.count - 1, isDir: false, file: f)) }
        }
        return rows
    }

    private var fileTree: some View {
        let anyOpen = collapsedDirs.count < allDirs.count
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text("Files").font(.system(size: 11.5, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                Text("\(visibleDiffs.count)").font(.system(size: 11)).monospacedDigit().foregroundStyle(T3.textDim(scheme))
                Spacer()
                if !allDirs.isEmpty {
                    PanelIconButton(symbol: anyOpen ? "chevron.down.chevron.up" : "chevron.up.chevron.down") {
                        collapsedDirs = anyOpen ? Set(allDirs) : []
                    }
                    .help(anyOpen ? "Collapse all folders" : "Expand all folders")
                    .accessibilityLabel(anyOpen ? "Collapse all folders" : "Expand all folders")
                }
            }
            .padding(.horizontal, 8).frame(height: 30)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(treeRows) { row in
                        Button {
                            if row.isDir {
                                let dir = String(row.id.dropFirst(2))
                                if collapsedDirs.contains(dir) { collapsedDirs.remove(dir) } else { collapsedDirs.insert(dir) }
                            } else if let f = row.file {
                                expanded.insert(f.path)
                                scrollTarget = f.path
                            }
                        } label: {
                            HStack(spacing: 5) {
                                if row.isDir {
                                    Image(systemName: collapsedDirs.contains(String(row.id.dropFirst(2))) ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 8.5, weight: .semibold)).foregroundStyle(T3.textDim(scheme)).frame(width: 10)
                                    Image(systemName: "folder").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
                                } else if let f = row.file {
                                    Color.clear.frame(width: 10)
                                    statusIcon(f.status).scaleEffect(0.85)
                                }
                                Text(row.name).font(.system(size: 12)).foregroundStyle(T3.text(scheme))
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                            }
                            .padding(.leading, CGFloat(row.depth) * 12 + 6)
                            .frame(height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(row.isDir ? "Folder \(row.name)" : row.name)
                    }
                }
            }
        }
    }

    private func statusIcon(_ status: String) -> some View {
        let (sym, color): (String, Color) = switch status {
        case "added", "untracked", "A", "?": ("plus.square", T3.added)
        case "deleted", "D": ("minus.square", T3.removed)
        case "renamed", "R": ("arrow.right.square", T3.working)
        default: ("circle.square", T3.hex(0xE0A14A))
        }
        return Image(systemName: sym).font(.system(size: 13)).foregroundStyle(color)
    }

    private func fileRow(_ file: DiffFile) -> some View {
        let open = expanded.contains(file.path)
        return HStack(spacing: 4) {
            Button {
                if open { expanded.remove(file.path) } else { expanded.insert(file.path) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(T3.textMuted(scheme))
                        .frame(width: 12)
                    statusIcon(file.status)
                    Text(file.path)
                        .font(.system(size: 13))
                        .foregroundStyle(T3.text(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Collapse diff" : "Expand diff")
            .accessibilityLabel("\(open ? "Collapse diff" : "Expand diff"), \(file.path)")
            Button { fondationCopyToPasteboard(file.path) } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 10)).foregroundStyle(T3.textDim(scheme))
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copy file path")
            if store.viewedFiles.contains(file.path) {
                Image(systemName: "eye").font(.system(size: 10)).foregroundStyle(T3.textDim(scheme))
            }
            DiffStat(added: file.added, removed: file.removed)
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .contextMenu {
            Button(open ? "Collapse file" : "Expand file") {
                if open { expanded.remove(file.path) } else { expanded.insert(file.path) }
            }
            Button("Copy file path") { fondationCopyToPasteboard(file.path) }
            if let abs = store.absolutePath(forProjectFile: file.path) {
                Button("Copy absolute path") { fondationCopyToPasteboard(abs) }
            }
            Divider()
            Button(store.viewedFiles.contains(file.path) ? "Mark as not viewed" : "Mark as viewed") {
                Task { await store.toggleFileViewed(filePath: file.path) }
            }
        }
    }

    /// Ligne d'une vue split : gauche = ancien, droite = nouveau (nil = case vide).
    private struct SplitRow {
        let left: DiffLine?
        let right: DiffLine?
    }

    /// Apparie les blocs supprimés/ajoutés consécutifs, comme les vues split de T3/GitHub.
    private func splitRows(_ lines: [DiffLine]) -> [SplitRow] {
        var out: [SplitRow] = []
        var dels: [DiffLine] = []
        var adds: [DiffLine] = []
        func flush() {
            for i in 0..<max(dels.count, adds.count) {
                out.append(SplitRow(left: i < dels.count ? dels[i] : nil, right: i < adds.count ? adds[i] : nil))
            }
            dels = []
            adds = []
        }
        for l in lines {
            switch l.kind {
            case "del": if !adds.isEmpty { flush() }; dels.append(l)
            case "add": adds.append(l)
            default: flush(); out.append(SplitRow(left: l, right: l))
            }
        }
        flush()
        return out
    }

    private func lineBackground(_ kind: String?) -> Color {
        switch kind {
        case "add": T3.added.opacity(0.12)
        case "del": T3.removed.opacity(0.12)
        default: .clear
        }
    }

    private func codeText(_ s: String) -> some View {
        Text(s.isEmpty ? " " : s)
            .foregroundStyle(T3.text(scheme))
            .lineLimit(wrap ? nil : 1)
            .truncationMode(.tail)
    }

    // MARK: Commentaire de ligne (Add a comment… / Comment / Cancel)

    private func startComment(_ key: String) {
        if commentTarget != key { lineComment = "" }
        commentTarget = key
        lineCommentFocused = true
    }

    private func sendLineComment(file: DiffFile, line: DiffLine) {
        let text = lineComment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let n = line.newLine ?? line.oldLine
        let side = line.kind == "del" ? " (deleted)" : ""
        let loc = n.map { "\(file.path):\($0)" } ?? file.path
        let quoted = line.content.isEmpty ? "" : "\n```\n\(line.content)\n```"
        // T3 : le commentaire reste en annotation sous la ligne et part avec le prochain message.
        let block = "Comment on `\(loc)`\(side):\(quoted)\n\(text)"
        if let key = commentTarget { lineComments[key, default: []].append((text: text, block: block)) }
        NotificationCenter.default.post(name: .fondationAddToChat, object: block)
        lineComment = ""
        commentTarget = nil
    }

    private func deleteLineComment(key: String, index: Int) {
        guard var list = lineComments[key], list.indices.contains(index) else { return }
        let note = list.remove(at: index)
        lineComments[key] = list.isEmpty ? nil : list
        NotificationCenter.default.post(name: .fondationRemoveFromChat, object: note.block)
    }

    /// Annotation T3 d'un commentaire posé : texte et bouton "Delete comment".
    @ViewBuilder
    private func commentAnnotations(_ key: String) -> some View {
        if let list = lineComments[key] {
            ForEach(Array(list.map(\.text).enumerated()), id: \.offset) { i, text in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "text.bubble").font(.system(size: 11)).foregroundStyle(T3.working)
                    Text(text).font(.system(size: 12.5)).foregroundStyle(T3.text(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { deleteLineComment(key: key, index: i) } label: {
                        Image(systemName: "trash").font(.system(size: 10.5)).foregroundStyle(T3.textMuted(scheme))
                            .frame(width: 20, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Delete comment")
                    .accessibilityLabel("Delete comment")
                }
                .padding(8)
                .background(T3.composerBg(scheme), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(T3.border(scheme), lineWidth: 1))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Comment: \(text)")
            }
        }
    }

    private func lineCommentBox(file: DiffFile, line: DiffLine) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Add a comment…", text: $lineComment, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(1...8)
                .focused($lineCommentFocused)
                .onKeyPress(.escape) { commentTarget = nil; return .handled }
#if os(macOS)
                .onExitCommand { commentTarget = nil }
#endif
                .onSubmit { sendLineComment(file: file, line: line) }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { commentTarget = nil; lineComment = "" }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                Button { sendLineComment(file: file, line: line) } label: {
                    Text("Comment").font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(T3.working, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .disabled(lineComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(10)
        .background(T3.composerBg(scheme), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(T3.border(scheme), lineWidth: 1))
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    /// Gouttière cliquable : ouvre la zone de commentaire de la ligne.
    private func commentGutter(_ key: String) -> some View {
        Button { startComment(key) } label: {
            Image(systemName: "plus.bubble").font(.system(size: 9))
                .foregroundStyle(commentTarget == key ? T3.working : T3.textDim(scheme).opacity(0.55))
                .frame(width: 16, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Add a comment")
    }

    private func unifiedLine(_ line: DiffLine, key: String) -> some View {
        HStack(alignment: .top, spacing: 0) {
            commentGutter(key)
            Text(line.oldLine.map(String.init) ?? "")
                .frame(width: 34, alignment: .trailing)
                .foregroundStyle(T3.textDim(scheme))
            Text(line.newLine.map(String.init) ?? "")
                .frame(width: 34, alignment: .trailing)
                .foregroundStyle(T3.textDim(scheme))
            Text(line.kind == "add" ? "+" : (line.kind == "del" ? "-" : " "))
                .frame(width: 18)
                .foregroundStyle(line.kind == "add" ? T3.added : (line.kind == "del" ? T3.removed : T3.textDim(scheme)))
            codeText(line.content)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11.5, design: .monospaced))
        .frame(minHeight: 20)
        .background(lineBackground(line.kind))
        .contextMenu {
            Button("Add a comment…") { startComment(key) }
            Button("Copy line") { fondationCopyToPasteboard(line.content) }
        }
    }

    private func splitHalf(_ line: DiffLine?, old: Bool, key: String) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if line != nil { commentGutter(key) } else { Color.clear.frame(width: 16) }
            Text(line.flatMap { old ? $0.oldLine : $0.newLine }.map(String.init) ?? "")
                .frame(width: 34, alignment: .trailing)
                .foregroundStyle(T3.textDim(scheme))
                .padding(.trailing, 6)
            if let line { codeText(line.content) }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 20, alignment: .topLeading)
        .background(line == nil ? T3.pill(scheme).opacity(0.35) : lineBackground(line?.kind))
        .contextMenu {
            if let line {
                Button("Add a comment…") { startComment(key) }
                Button("Copy line") { fondationCopyToPasteboard(line.content) }
            }
        }
    }

    private func splitLine(_ row: SplitRow, key: String) -> some View {
        HStack(alignment: .top, spacing: 0) {
            splitHalf(row.left, old: true, key: key + "#L")
            Rectangle().fill(T3.divider(scheme)).frame(width: 1)
            splitHalf(row.right, old: false, key: key + "#R")
        }
        .font(.system(size: 11.5, design: .monospaced))
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func hunks(_ file: DiffFile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(file.hunks.enumerated()), id: \.offset) { hi, hunk in
                Text(hunk.header)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(T3.textDim(scheme))
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                    .background(T3.working.opacity(0.08))
                if split {
                    ForEach(Array(splitRows(hunk.lines).enumerated()), id: \.offset) { li, row in
                        let key = "\(file.path)#\(hi)#\(li)"
                        splitLine(row, key: key)
                        commentAnnotations(key + "#L")
                        commentAnnotations(key + "#R")
                        if commentTarget == key + "#L", let l = row.left { lineCommentBox(file: file, line: l) }
                        if commentTarget == key + "#R", let r = row.right { lineCommentBox(file: file, line: r) }
                    }
                } else {
                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { li, line in
                        let key = "\(file.path)#\(hi)#\(li)"
                        unifiedLine(line, key: key)
                        commentAnnotations(key)
                        if commentTarget == key { lineCommentBox(file: file, line: line) }
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("Comment on \(file.path)…", text: Binding(
                    get: { commentDraft[file.path] ?? "" },
                    set: { commentDraft[file.path] = $0 }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .onSubmit {
                    let t = commentDraft[file.path] ?? ""
                    guard !t.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                    commentDraft[file.path] = ""
                    onSendComment("Review on `\(file.path)`: \(t)")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
        }
        .padding(.bottom, 6)
    }
}

// ── 2. Files (arbre dépliable façon T3) ──

/// Notification publiée quand une surface veut ajouter du texte au composer
/// sans callback fourni (objet : `String`). L'app peut l'écouter pour remplir le brouillon.
public extension Notification.Name {
    static let fondationAddToChat = Notification.Name("fondation.surface.addToChat")
    /// Retire du composer un texte ajouté plus tôt (T3 : "Delete comment" d'une annotation de diff).
    static let fondationRemoveFromChat = Notification.Name("fondation.surface.removeFromChat")
}

/// Actions hôte sur un fichier local (Finder, ouvrir avec). macOS uniquement.
enum FileHostActions {
    #if os(macOS)
    static func reveal(_ absolute: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: absolute)])
    }

    /// "Save file" de T3 : panneau d'enregistrement, puis copie du fichier à l'endroit choisi.
    static func save(_ absolute: String) {
        let src = URL(fileURLWithPath: absolute)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = src.lastPathComponent
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: src, to: dest)
    }

    /// "Download" de T3 : copie le fichier dans ~/Downloads (nom unique "x 2.ext"), puis le montre dans le Finder.
    static func download(_ absolute: String) {
        let src = URL(fileURLWithPath: absolute)
        guard let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let base = src.deletingPathExtension().lastPathComponent, ext = src.pathExtension
        var dest = dir.appendingPathComponent(src.lastPathComponent)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        if (try? FileManager.default.copyItem(at: src, to: dest)) != nil {
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        }
    }

    static func defaultApp(for absolute: String) -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: URL(fileURLWithPath: absolute))
    }

    /// Applications capables d'ouvrir le fichier, application par défaut en tête, sans doublons.
    static func apps(for absolute: String) -> [URL] {
        let file = URL(fileURLWithPath: absolute)
        var out: [URL] = []
        if let d = defaultApp(for: absolute) { out.append(d) }
        for a in NSWorkspace.shared.urlsForApplications(toOpen: file) where !out.contains(where: { $0.path == a.path }) {
            out.append(a)
        }
        return Array(out.prefix(12))
    }

    static func appName(_ app: URL) -> String {
        FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    static func open(_ absolute: String, with app: URL? = nil) {
        let file = URL(fileURLWithPath: absolute)
        if let app {
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(file)
        }
    }
    #endif
}

public struct FilesExplorerView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    public let onQuoteToChat: (String) -> Void

    @State private var query = ""
    @State private var children: [String: [FileEntry]] = [:]
    @State private var expandedDirs: Set<String> = []
    @State private var editedText = ""
    @State private var isEditing = false
    @State private var nameHits: [FileEntry] = []
    @State private var searching = false
    @State private var contentSearched = false
    @State private var expandingAll = false
    // Aperçu
    @State private var wrap = UserDefaults.standard.bool(forKey: "pref.files.wrap")
    @State private var renderMarkdown = true
    /// Bascules source / rendu de T3 pour Mermaid, HTML et CSV ; arbre à côté de l'aperçu ("Show/Hide file explorer").
    @State private var renderRich = true
    @State private var explorerBeside = false
    @State private var showFind = false
    @State private var findText = ""
    @State private var findIndex = 0
    @State private var imageData: Data?
    @State private var imageLoading = false
    @State private var imageZoom: CGFloat = 1
    @State private var imageFit = true
    @State private var pinchBase: CGFloat = 1
    @State private var copied = false
    /// Fichier demandé dont la lecture n'a pas encore répondu (T3 "Checking file access...").
    @State private var reading: String?
    @State private var fileToast: String?
    @FocusState private var findFocused: Bool
    @FocusState private var searchFocused: Bool

    public init(store: FondationStoreViewModel, onQuoteToChat: @escaping (String) -> Void) {
        self.store = store
        self.onQuoteToChat = onQuoteToChat
    }

    private struct Row: Identifiable {
        let entry: FileEntry
        let depth: Int
        /// Ligne d'état T3 sous un dossier ouvert : « Loading folder… » ou « This folder is empty. ».
        var note: String? = nil
        var id: String { entry.path + (note.map { "#" + $0 } ?? "") }
    }

    private var rows: [Row] {
        var out: [Row] = []
        func walk(_ path: String, _ depth: Int) {
            for e in children[path] ?? [] {
                out.append(Row(entry: e, depth: depth))
                if e.isDir && expandedDirs.contains(e.path) {
                    if children[e.path] == nil { out.append(Row(entry: e, depth: depth + 1, note: "Loading folder…")) }
                    else if children[e.path]?.isEmpty == true { out.append(Row(entry: e, depth: depth + 1, note: "This folder is empty.")) }
                    walk(e.path, depth + 1)
                }
            }
        }
        walk("", 0)
        return out
    }

    private var pid: String? { store.activeProject?.id }

    private func load(_ path: String) async {
        guard let pid else { return }
        children[path] = await store.listDirectory(projectId: pid, path: path)
    }

    private func refreshAll() async {
        let dirs = expandedDirs
        children = [:]
        await load("")
        for d in dirs.sorted() { await load(d) }
        if let f = store.selectedFileContent, let pid {
            await store.readFile(projectId: pid, path: f.path)
            if Self.isImage(f.path) || Self.isPDF(f.path) || DocumentPreviewKind.of(f.path) != nil { await loadImage(f.path) }
        }
        if !query.isEmpty { await runNameSearch() }
    }

    /// Déplie tous les dossiers (chargement en largeur, plafonné pour les gros dépôts).
    private func expandAll() async {
        expandingAll = true
        defer { expandingAll = false }
        var queue = [""]
        var visited = 0
        while !queue.isEmpty, visited < 400 {
            let p = queue.removeFirst()
            if children[p] == nil { await load(p) }
            for e in children[p] ?? [] where e.isDir {
                expandedDirs.insert(e.path)
                queue.append(e.path)
                visited += 1
            }
        }
    }

    private func runNameSearch() async {
        guard let pid, !query.trimmingCharacters(in: .whitespaces).isEmpty else { nameHits = []; return }
        searching = true
        let q = query
        let hits = await store.searchFiles(projectId: pid, query: q)
        if q == query { nameHits = hits }
        searching = false
    }

    private func openPreview(_ path: String) {
        guard let pid else { return }
        isEditing = false
        closeFind()
        imageZoom = 1
        imageFit = true
        renderMarkdown = true
        reading = path
        Task {
            await store.readFile(projectId: pid, path: path)
            if reading == path { reading = nil }
            guard store.selectedFileContent?.path == path else {
                showFileToast("Could not read file")
                return
            }
            // Binaires sans aperçu dédié : octets bruts pour la vue hexadécimale.
            if Self.isImage(path) || Self.isPDF(path) || DocumentPreviewKind.of(path) != nil || store.selectedFileContent?.isBinary == true {
                await loadImage(path)
            } else { imageData = nil }
        }
    }

    private func showFileToast(_ text: String) {
        withAnimation { fileToast = text }
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            withAnimation { if fileToast == text { fileToast = nil } }
        }
    }

    /// Copie vérifiée : T3 "Failed to copy path" / "Failed to copy mention".
    private func copyChecked(_ text: String, failure: String) {
        if !fondationCopyPathChecked(text) { showFileToast(failure) }
    }

    private func loadImage(_ path: String) async {
        guard let pid else { return }
        imageLoading = true
        imageData = await store.readFileData(projectId: pid, path: path)
        imageLoading = false
    }

    /// Ouvre le dossier dans l'arbre : ferme l'aperçu et déplie chaque parent.
    private func browse(to dir: String) {
        store.selectedFileContent = nil
        isEditing = false
        query = ""
        let parts = dir.split(separator: "/").map(String.init)
        Task {
            var acc = ""
            for p in parts {
                acc = acc.isEmpty ? p : acc + "/" + p
                expandedDirs.insert(acc)
                if children[acc] == nil { await load(acc) }
            }
        }
    }

    private func addToChat(_ text: String) { onQuoteToChat(text) }

    public var body: some View {
        VStack(spacing: 0) {
            searchBar
            Rectangle().fill(T3.divider(scheme)).frame(height: 1)
            if let file = store.selectedFileContent {
                if explorerBeside {
                    HStack(spacing: 0) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) { ForEach(rows) { row in treeRow(row) } }.padding(.vertical, 4)
                        }
                        .frame(width: 180)
                        Rectangle().fill(T3.divider(scheme)).frame(width: 1)
                        filePreview(file).frame(minWidth: 0, maxWidth: .infinity).clipped()
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                } else {
                    filePreview(file)
                }
            } else if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                searchResults
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in treeRow(row) }
                        if rows.isEmpty && children[""] != nil {
                            Text("This folder is empty.").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                                .frame(maxWidth: .infinity).padding(.top, 40)
                        } else if children[""] == nil && pid != nil {
                            // T3 FilePreviewPanel : « Loading files… » tant que la racine n'est pas lue.
                            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading files…") }
                                .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                                .frame(maxWidth: .infinity).padding(.top, 40)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let fileToast {
                Text(fileToast)
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(T3.textStrong(scheme))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(T3.composerBg(scheme), in: Capsule())
                    .overlay(Capsule().stroke(T3.border(scheme), lineWidth: 1))
                    .padding(.bottom, 14)
                    .transition(.opacity)
            } else if reading != nil && store.selectedFileContent?.path != reading {
                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Checking file access...") }
                    .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(T3.composerBg(scheme), in: Capsule())
                    .padding(.bottom, 14)
            }
        }
        .task(id: pid) {
            children = [:]
            expandedDirs = []
            nameHits = []
            await load("")
        }
        .onChange(of: store.selectedFileContent?.path) { _, _ in renderRich = true }
        .task(id: query) {
            contentSearched = false
            store.fileSearchHits = []
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            await runNameSearch()
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
            TextField("Search \(store.activeProject?.name ?? "workspace") files", text: $query)
                .textFieldStyle(.plain)
                .accessibilityLabel("Search \(store.activeProject?.name ?? "workspace") files")
                .font(.system(size: 13))
                .focused($searchFocused)
                .onSubmit {
                    if let first = nameHits.first { openPreview(first.path) }
                }
                .onKeyPress(.escape) { query = ""; searchFocused = false; return .handled }
#if os(macOS)
                .onExitCommand { query = ""; searchFocused = false }
#endif
            if searching || expandingAll { ProgressView().controlSize(.mini) }
            if !query.isEmpty {
                PanelIconButton(symbol: "xmark.circle.fill") { query = "" }.help("Clear search")
            }
            PanelIconButton(symbol: "arrow.clockwise") { Task { await refreshAll() } }
                .help("Refresh workspace files").accessibilityLabel("Refresh workspace files")
            PanelIconButton(symbol: expandedDirs.isEmpty ? "chevron.up.chevron.down" : "chevron.down.chevron.up") {
                if expandedDirs.isEmpty { Task { await expandAll() } } else { expandedDirs = [] }
            }
            .help(expandedDirs.isEmpty ? "Expand all folders" : "Collapse all folders")
            .accessibilityLabel(expandedDirs.isEmpty ? "Expand all folders" : "Collapse all folders")
            .disabled(store.selectedFileContent != nil || !query.isEmpty)
        }
        .padding(.leading, 14).padding(.trailing, 8)
        .frame(height: 40)
    }

    // MARK: Résultats de recherche

    private var searchResults: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(nameHits) { hit in
                    Button { openPreview(hit.path) } label: {
                        HStack(spacing: 6) {
                            let (sym, color) = fileIcon(hit.name)
                            Image(systemName: sym).font(.system(size: 11)).foregroundStyle(color).frame(width: 14)
                            Text(hit.name).font(.system(size: 13)).foregroundStyle(T3.text(scheme)).lineLimit(1)
                            let dir = (hit.path as NSString).deletingLastPathComponent
                            if !dir.isEmpty {
                                Text(dir).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                                    .lineLimit(1).truncationMode(.head)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { rowMenu(hit) }
                }
                if !searching && nameHits.isEmpty {
                    Text("No files match \u{201C}\(query)\u{201D}").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                }
                Button {
                    if let pid { contentSearched = true; Task { await store.searchProjectContents(projectId: pid, query: query) } }
                } label: {
                    Label("Search in file contents", systemImage: "text.magnifyingglass")
                        .font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                        .padding(.horizontal, 16).frame(height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if contentSearched {
                    if store.fileSearchHits.isEmpty {
                        Text("No matches in file contents").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                            .padding(.horizontal, 16).padding(.vertical, 4)
                    }
                    if store.fileSearchHits.count >= 40 {
                        // Le démon plafonne la recherche de contenu à 40 résultats.
                        Text("More matches available. Refine your search.")
                            .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                            .padding(.horizontal, 16).padding(.vertical, 4)
                    }
                    ForEach(store.fileSearchHits) { hit in
                        Button {
                            openPreview(hit.path)
                            findText = query
                            showFind = true
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(hit.path):\(hit.lineNumber)").font(.system(size: 12.5)).foregroundStyle(T3.text(scheme))
                                Text(hit.lineText).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                            }
                            .padding(.horizontal, 16).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: Arbre

    private func fileIcon(_ name: String) -> (String, Color) {
        let lower = name.lowercased()
        if lower.hasSuffix(".md") { return ("arrow.down.doc", T3.added) }
        if lower == ".gitignore" || lower == ".gitattributes" { return ("diamond.fill", T3.hex(0xE0623B)) }
        if lower.hasSuffix(".swift") { return ("swift", T3.hex(0xF05138)) }
        if lower.hasSuffix(".rs") { return ("gearshape", T3.hex(0xDEA584)) }
        if lower.hasSuffix(".json") || lower.hasSuffix(".toml") || lower.hasSuffix(".yml") || lower.hasSuffix(".yaml") { return ("curlybraces", T3.hex(0xCBCB41)) }
        if Self.isImage(lower) || lower.hasSuffix(".svg") { return ("photo", T3.hex(0xA074C4)) }
        return ("doc", T3.textMuted(scheme))
    }

    static func isPDF(_ path: String) -> Bool { path.lowercased().hasSuffix(".pdf") }

    static func isImage(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tif", "tiff", "ico"].contains(ext)
    }

    enum RichKind { case mermaid, html, csv }

    static func richKind(_ path: String) -> RichKind? {
        switch (path as NSString).pathExtension.lowercased() {
        case "mmd", "mermaid": return .mermaid
        case "html", "htm": return .html
        case "csv", "tsv": return .csv
        default: return nil
        }
    }

    /// Libellés exacts de T3 (source / rendu).
    static func richLabels(_ k: RichKind) -> (source: String, rendered: String) {
        switch k {
        case .mermaid: return ("Show Mermaid source", "Show rendered diagram")
        case .html: return ("Show HTML source", "Show rendered page")
        case .csv: return ("Show source", "Show table")
        }
    }

    @ViewBuilder
    private func richPreview(_ kind: RichKind, _ text: String) -> some View {
        switch kind {
        case .mermaid:
            ScrollView { MermaidCodeBlock(code: text, fontSize: 13, textColor: T3.textStrong(scheme)).padding(16) }
        case .html:
            InlineHTMLView(html: text).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .csv:
            let sep: Character = text.contains("\t") && !text.contains(",") ? "\t" : ","
            let rows = text.split(whereSeparator: \.isNewline).prefix(500).map { $0.split(separator: sep, omittingEmptySubsequences: false).map(String.init) }
            ScrollView([.horizontal, .vertical]) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                        GridRow {
                            ForEach(Array(r.enumerated()), id: \.offset) { _, c in
                                Text(c).font(.system(size: 12, weight: i == 0 ? .semibold : .regular))
                                    .foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                                    .padding(.horizontal, 8).frame(minWidth: 60, minHeight: 24, alignment: .leading)
                                    .overlay(Rectangle().stroke(T3.divider(scheme), lineWidth: 0.5))
                            }
                        }
                    }
                }
                .padding(12)
            }
            .accessibilityLabel("Table")
        }
    }

    static func isMarkdown(_ path: String) -> Bool {
        ["md", "markdown", "mdx"].contains((path as NSString).pathExtension.lowercased())
    }

    /// Menu de ligne T3 : Open preview, Copy path, Copy mention, Add to chat, Reveal, Open with.
    @ViewBuilder
    private func rowMenu(_ e: FileEntry) -> some View {
        if !e.isDir {
            Button("Open preview") { openPreview(e.path) }
        }
        Divider()
        Button("Copy path") { copyChecked(store.absolutePath(forProjectFile: e.path) ?? e.path, failure: "Failed to copy path") }
        Button("Copy relative path") { copyChecked(e.path, failure: "Failed to copy path") }
        Button("Copy mention") { copyChecked("@\(e.path)", failure: "Failed to copy mention") }
        Button("Add to chat") { addToChat("@\(e.path) ") }
        hostMenu(e.path, isDir: e.isDir)
    }

    @ViewBuilder
    private func hostMenu(_ path: String, isDir: Bool) -> some View {
        #if os(macOS)
        if let abs = store.absolutePath(forProjectFile: path), FileManager.default.fileExists(atPath: abs) {
            Divider()
            Button("Reveal in Finder") { FileHostActions.reveal(abs) }
            if !isDir {
                Button("Download") { FileHostActions.download(abs) }
                Menu("Open with") {
                    let apps = FileHostActions.apps(for: abs)
                    let def = FileHostActions.defaultApp(for: abs)
                    ForEach(apps, id: \.path) { app in
                        Button {
                            FileHostActions.open(abs, with: app)
                        } label: {
                            Text(FileHostActions.appName(app) + (app.path == def?.path ? " (default)" : ""))
                        }
                    }
                    if apps.isEmpty {
                        Button("Default application") { FileHostActions.open(abs) }
                    }
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private func treeRow(_ row: Row) -> some View {
        if let note = row.note {
            Text(note).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                .padding(.leading, 16 + CGFloat(row.depth) * 16 + 18).frame(height: 24)
        } else {
            entryRow(row)
        }
    }

    private func entryRow(_ row: Row) -> some View {
        let e = row.entry
        let open = expandedDirs.contains(e.path)
        let hidden = e.name.hasPrefix(".")
        let selected = store.selectedFileContent?.path == e.path
        return Button {
            if e.isDir {
                if open { expandedDirs.remove(e.path) } else {
                    expandedDirs.insert(e.path)
                    if children[e.path] == nil { Task { await load(e.path) } }
                }
            } else {
                openPreview(e.path)
            }
        } label: {
            HStack(spacing: 6) {
                if e.isDir {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(T3.textMuted(scheme))
                        .frame(width: 14)
                } else {
                    let (sym, color) = fileIcon(e.name)
                    Image(systemName: sym).font(.system(size: 11)).foregroundStyle(color).frame(width: 14)
                }
                Text(e.name)
                    .font(.system(size: 13))
                    .foregroundStyle(hidden && e.isDir ? T3.textMuted(scheme) : T3.text(scheme))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, 16 + CGFloat(row.depth) * 16)
            .padding(.trailing, 12)
            .frame(height: 24)
            .background(selected ? T3.pill(scheme) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { rowMenu(e) }
    }

    // MARK: Aperçu

    private var findMatches: [Int] {
        guard showFind, !findText.isEmpty, let f = store.selectedFileContent else { return [] }
        return f.content.components(separatedBy: "\n").enumerated()
            .filter { $0.element.localizedCaseInsensitiveContains(findText) }
            .map(\.offset)
    }

    private func closeFind() {
        showFind = false
        findText = ""
        findIndex = 0
    }

    private func breadcrumbs(_ path: String) -> some View {
        let parts = path.split(separator: "/").map(String.init)
        return HStack(spacing: 3) {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
                if i > 0 {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(T3.textDim(scheme))
                }
                if i == parts.count - 1 {
                    Text(part).font(.system(size: 12.5, weight: .medium)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                } else {
                    Button(part) { browse(to: parts[...i].joined(separator: "/")) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundStyle(T3.textMuted(scheme))
                        .lineLimit(1)
                        .help("Browse folder")
                }
            }
        }
        .truncationMode(.middle)
    }

    @ViewBuilder
    private func filePreview(_ file: FileContent) -> some View {
        let isImage = Self.isImage(file.path)
        let isMD = Self.isMarkdown(file.path)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { explorerBeside.toggle() } label: {
                    Image(systemName: "sidebar.left").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(explorerBeside ? T3.textStrong(scheme) : T3.textMuted(scheme))
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(explorerBeside ? "Hide file explorer" : "Show file explorer")
                .accessibilityLabel(explorerBeside ? "Hide file explorer" : "Show file explorer")
                breadcrumbs(file.path)
                Spacer(minLength: 4)
                if isEditing, let pid {
                    Button("Cancel") { isEditing = false }
                        .buttonStyle(.plain).font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                    Button("Save") {
                        Task {
                            await store.saveFile(projectId: pid, path: file.path, content: editedText)
                            await store.readFile(projectId: pid, path: file.path)
                            isEditing = false
                        }
                    }
                    .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium))
                    .keyboardShortcut("s", modifiers: .command)
                } else {
                    if isMD && !file.isBinary {
                        PanelIconButton(symbol: renderMarkdown ? "chevron.left.forwardslash.chevron.right" : "doc.richtext") { renderMarkdown.toggle() }
                            .help(renderMarkdown ? "Show markdown source" : "Show rendered markdown")
                            .accessibilityLabel(renderMarkdown ? "Show markdown source" : "Show rendered markdown")
                    }
                    if let kind = Self.richKind(file.path), !file.isBinary {
                        let labels = Self.richLabels(kind)
                        PanelIconButton(symbol: renderRich ? "chevron.left.forwardslash.chevron.right" : (kind == .csv ? "tablecells" : "eye")) { renderRich.toggle() }
                            .help(renderRich ? labels.source : labels.rendered)
                            .accessibilityLabel(renderRich ? labels.source : labels.rendered)
                    }
                    if !file.isBinary && !(isMD && renderMarkdown) && !(Self.richKind(file.path) != nil && renderRich) {
                        PanelIconButton(symbol: "text.word.spacing", active: wrap) {
                            wrap.toggle()
                            UserDefaults.standard.set(wrap, forKey: "pref.files.wrap")
                        }
                        .help(wrap ? "Disable word wrap" : "Enable word wrap")
                        PanelIconButton(symbol: "magnifyingglass", active: showFind) {
                            if showFind { closeFind() } else { showFind = true; findFocused = true }
                        }
                        .help("Find in file (⌘F)")
                    }
                    #if os(macOS)
                    if let abs = store.absolutePath(forProjectFile: file.path), FileManager.default.fileExists(atPath: abs) {
                        if ["html", "htm"].contains((file.path as NSString).pathExtension.lowercased()) {
                            PanelIconButton(symbol: "safari") {
                                let u = URL(fileURLWithPath: abs)
                                BrowserPendingURL.value = u
                                NotificationCenter.default.post(name: .fondationOpenInPreviewBrowser, object: u)
                            }
                            .help("Open file in preview browser")
                            .accessibilityLabel("Open file in preview browser")
                        }
                        PanelIconButton(symbol: "arrow.down.to.line") { FileHostActions.save(abs) }
                            .help("Save file")
                            .accessibilityLabel("Save file")
                    }
                    #endif
                    if !file.isBinary {
                        PanelIconButton(symbol: copied ? "checkmark" : "doc.on.doc") {
                            fondationCopyToPasteboard(file.content)
                            copied = true
                            Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
                        }
                        .help("Copy contents")
                    }
                    Menu {
                        Button("Add to chat") { addToChat("@\(file.path) ") }
                        Button("Copy path") { copyChecked(store.absolutePath(forProjectFile: file.path) ?? file.path, failure: "Failed to copy path") }
                        Button("Copy mention") { copyChecked("@\(file.path)", failure: "Failed to copy mention") }
                        if !file.isBinary {
                            Button("Copy contents") { fondationCopyToPasteboard(file.content) }
                            Divider()
                            Button("Edit file") { editedText = file.content; isEditing = true }
                        }
                        Button("Refresh") { openPreview(file.path) }
                        hostMenu(file.path, isDir: false)
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                            .frame(width: 26, height: 26).contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help("File actions")
                }
            }
            .padding(.leading, 8).padding(.trailing, 6)
            .frame(height: 36)
            // Raccourci ⌘F caché (fonctionne quand l'aperçu texte est affiché).
            .background {
                Button("") { if !file.isBinary { showFind = true; findFocused = true } }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0).allowsHitTesting(false)
            }
            Rectangle().fill(T3.divider(scheme)).frame(height: 1)
            if showFind && !file.isBinary && !(isMD && renderMarkdown) { findBar }
            if isImage {
                imagePreview(file)
            } else if Self.isPDF(file.path), let data = imageData {
                PDFPreview(data: data)
            } else if DocumentPreviewKind.of(file.path) != nil, let data = imageData {
                DocumentPreview(path: file.path, data: data)
            } else if file.isBinary, let data = imageData {
                BinaryHexPreview(data: data)
            } else if file.isBinary {
                VStack(spacing: 6) {
                    Image(systemName: "doc").font(.system(size: 20)).foregroundStyle(T3.textMuted(scheme))
                    if imageLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("No preview for this file").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    }
                    Text("Binary file (\(ByteCountFormatter.string(fromByteCount: Int64(file.sizeBytes), countStyle: .file)))")
                        .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isEditing {
                TextEditor(text: $editedText).font(.system(size: 12, design: .monospaced)).scrollContentBackground(.hidden)
            } else if renderRich, let kind = Self.richKind(file.path) {
                richPreview(kind, file.content).frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped()
            } else if isMD && renderMarkdown {
                ScrollView {
                    MarkdownView(file.content, fontSize: 14)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            } else {
                sourceView(file)
            }
        }
    }

    private var findBar: some View {
        let matches = findMatches
        return HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
            TextField("Find in file", text: $findText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($findFocused)
                .onSubmit { if !matches.isEmpty { findIndex = (findIndex + 1) % matches.count } }
                .onKeyPress(.escape) { closeFind(); return .handled }
#if os(macOS)
                .onExitCommand { closeFind() }
#endif
                .onChange(of: findText) { _, _ in findIndex = 0 }
            if !findText.isEmpty {
                Text(matches.isEmpty ? "No results" : "\(min(findIndex, matches.count - 1) + 1) of \(matches.count)")
                    .font(.system(size: 11.5)).foregroundStyle(matches.isEmpty ? T3.removed : T3.textMuted(scheme))
            }
            PanelIconButton(symbol: "chevron.up") {
                if !matches.isEmpty { findIndex = (findIndex - 1 + matches.count) % matches.count }
            }
            .help("Previous match").disabled(matches.isEmpty)
            PanelIconButton(symbol: "chevron.down") {
                if !matches.isEmpty { findIndex = (findIndex + 1) % matches.count }
            }
            .help("Next match").disabled(matches.isEmpty)
            PanelIconButton(symbol: "xmark") { closeFind() }.help("Close find")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .overlay(alignment: .bottom) { Rectangle().fill(T3.divider(scheme)).frame(height: 1) }
    }

    /// Surligne les occurrences de la recherche dans une ligne.
    private func highlighted(_ line: String) -> AttributedString {
        var a = AttributedString(line.isEmpty ? " " : line)
        guard showFind, !findText.isEmpty else { return a }
        var search = a.startIndex
        while search < a.endIndex,
              let r = a[search...].range(of: findText, options: .caseInsensitive) {
            a[r].backgroundColor = T3.working.opacity(0.35)
            search = r.upperBound
        }
        return a
    }

    /// Colonnes affichées par ligne (T3 LargeTextViewer) ; Source et Save gardent tout.
    static let maxColumns = 1024

    private func sourceView(_ file: FileContent) -> some View {
        let all = file.content.components(separatedBy: "\n")
        let clipped = all.contains { $0.count > Self.maxColumns }
        let lines = clipped ? all.map { $0.count > Self.maxColumns ? String($0.prefix(Self.maxColumns)) : $0 } : all
        let matches = findMatches
        let current = matches.isEmpty ? nil : matches[min(findIndex, matches.count - 1)]
        let matchSet = Set(matches)
        let gutter = CGFloat(max(3, String(lines.count).count)) * 8 + 10
        return VStack(spacing: 0) {
            if file.sizeBytes == 0 {
                Text("0 bytes").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.top, 8)
            } else if clipped || lines.count >= 1000 {
                HStack(spacing: 8) {
                    if clipped { Text("Showing the first 1,024 columns. Source and Save retain every column.") }
                    Spacer(minLength: 0)
                    if lines.count >= 1000 { Text("\(lines.count.formatted()) rows").monospacedDigit() }
                }
                .font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme))
                .padding(.horizontal, 12).padding(.vertical, 5)
                .overlay(alignment: .bottom) { Rectangle().fill(T3.divider(scheme)).frame(height: 1) }
            }
            sourceLines(lines, current: current, matchSet: matchSet, gutter: gutter)
        }
        .accessibilityLabel("File contents")
    }

    private func sourceLines(_ lines: [String], current: Int?, matchSet: Set<Int>, gutter: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView(wrap ? [.vertical] : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                        HStack(alignment: .top, spacing: 12) {
                            Text("\(i + 1)").foregroundStyle(T3.textDim(scheme)).frame(width: gutter, alignment: .trailing)
                            Text(matchSet.contains(i) ? highlighted(l) : AttributedString(l.isEmpty ? " " : l))
                                .foregroundStyle(T3.text(scheme))
                                .lineLimit(wrap ? nil : 1)
                                .fixedSize(horizontal: !wrap, vertical: true)
                            if wrap { Spacer(minLength: 0) }
                        }
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 19, alignment: .leading)
                        .background(current == i ? T3.working.opacity(0.12) : .clear)
                        .id(i)
                    }
                }
                .textSelection(.enabled)
                .padding(.vertical, 8)
                .padding(.trailing, 12)
            }
            .onChange(of: current) { _, c in
                if let c { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(c, anchor: .center) } }
            }
        }
    }

    // MARK: Images (zoom, ajuster, taille réelle)

    private var platformImage: Image? {
        guard let data = imageData else { return nil }
        #if os(macOS)
        guard let ns = NSImage(data: data) else { return nil }
        return Image(nsImage: ns)
        #else
        guard let ui = UIImage(data: data) else { return nil }
        return Image(uiImage: ui)
        #endif
    }

    private var imagePixelSize: CGSize {
        guard let data = imageData else { return .zero }
        #if os(macOS)
        guard let rep = NSBitmapImageRep(data: data) else { return NSImage(data: data)?.size ?? .zero }
        return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        #else
        guard let ui = UIImage(data: data) else { return .zero }
        return CGSize(width: ui.size.width * ui.scale, height: ui.size.height * ui.scale)
        #endif
    }

    @ViewBuilder
    private func imagePreview(_ file: FileContent) -> some View {
        let px = imagePixelSize
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                if px != .zero {
                    Text("\(Int(px.width))×\(Int(px.height)) · \(ByteCountFormatter.string(fromByteCount: Int64(file.sizeBytes), countStyle: .file))")
                        .font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme))
                }
                Spacer()
                Text(imageFit ? "Fit" : "\(Int(imageZoom * 100))%")
                    .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(T3.textMuted(scheme))
                    .frame(minWidth: 40)
                PanelIconButton(symbol: "minus.magnifyingglass") { zoom(by: 1 / 1.25) }.help("Zoom out")
                PanelIconButton(symbol: "plus.magnifyingglass") { zoom(by: 1.25) }.help("Zoom in")
                PanelIconButton(symbol: "arrow.up.left.and.down.right.magnifyingglass", active: imageFit) { imageFit = true; imageZoom = 1 }
                    .help("Fit image").accessibilityLabel("Fit image")
                PanelIconButton(symbol: "1.magnifyingglass", active: !imageFit && imageZoom == 1) { imageFit = false; imageZoom = 1 }
                    .help("Actual image size").accessibilityLabel("Actual image size")
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            Rectangle().fill(T3.divider(scheme)).frame(height: 1)
            if let img = platformImage {
                GeometryReader { geo in
                    ScrollView([.horizontal, .vertical]) {
                        let fitScale = px.width > 0 && px.height > 0
                            ? min(1, min((geo.size.width - 24) / px.width, (geo.size.height - 24) / px.height)) : 1
                        let scale = imageFit ? fitScale : imageZoom
                        img.resizable().interpolation(scale > 2 ? .none : .high)
                            .frame(width: max(1, px.width * scale), height: max(1, px.height * scale))
                            .background(checkerboard)
                            .accessibilityLabel("Zoom \((file.path as NSString).lastPathComponent)")
                            .padding(12)
                            .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                    }
                    .gesture(
                        MagnifyGesture()
                            .onChanged { v in
                                if imageFit {
                                    let fit = px.width > 0 ? min(1, (geo.size.width - 24) / px.width) : 1
                                    imageFit = false
                                    imageZoom = fit
                                    pinchBase = fit
                                }
                                imageZoom = max(0.05, min(pinchBase * v.magnification, 32))
                            }
                            .onEnded { _ in pinchBase = imageZoom }
                    )
                }
            } else if imageLoading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Octets absents : le fichier n'a pas été lu ; présents mais illisibles : image invalide.
                Text(imageData == nil ? "Unable to load workspace image." : "Unable to load image.")
                    .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var checkerboard: some View {
        Canvas { ctx, size in
            let s: CGFloat = 8
            for y in stride(from: 0, to: size.height, by: s) {
                for x in stride(from: 0, to: size.width, by: s) where (Int(x / s) + Int(y / s)) % 2 == 0 {
                    ctx.fill(Path(CGRect(x: x, y: y, width: s, height: s)), with: .color(.gray.opacity(0.12)))
                }
            }
        }
    }

    private func zoom(by factor: CGFloat) {
        if imageFit {
            imageFit = false
            imageZoom = 1
        }
        imageZoom = max(0.05, min(imageZoom * factor, 32))
        pinchBase = imageZoom
    }
}

// ── 3. Real Interactive PTY Terminal Surface (bound to `fondation-pty` via WS DirtyRow) ──

/// Taille d'un PTY en cellules.
public struct TerminalGrid: Equatable, Sendable {
    public let cols: UInt16
    public let rows: UInt16
}

public struct LiveTerminalView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    @State private var terminals: [String] = []
    @State private var active: String?
    @State private var splitVertical = false
    /// "Jump to latest" (menu du terminal de T3) : incrémenté pour faire défiler en bas.
    @State private var jumpTick = 0
    @State private var didInit = false
    /// Terminal dont tout le contenu est sélectionné (Select all).
    @State private var selectedAll: String?
    /// T3 "Find in terminal" : terminal dont la barre de recherche est ouverte, et texte cherché.
    @State private var findIn: String?
    @State private var findText = ""
    /// Grille envoyée au PTY de chaque terminal (suit la taille de son panneau).
    @State private var grids: [String: TerminalGrid] = [:]
    @FocusState private var focused: String?
    /// Ajoute du texte au composer. nil : publie `Notification.Name.fondationAddToChat`.
    public var onAddToChat: ((String) -> Void)?

    private var baseId: String { "term_\(store.activeProject?.id ?? "default")" }
    private static let maxPerGroup = 4

    public init(store: FondationStoreViewModel, onAddToChat: ((String) -> Void)? = nil) {
        self.store = store
        self.onAddToChat = onAddToChat
    }

    public var body: some View {
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        lifecycle(commands(content))
    }

    @ViewBuilder private var content: some View {
        Group {
            if terminals.isEmpty {
                emptyState
            } else if terminals.count == 1 {
                singlePane
            } else {
                splitPanes
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Text("No terminal sessions for this thread yet.")
                .font(.system(size: 13))
                .foregroundStyle(T3.textMuted(scheme))
            Button { newTerminal() } label: {
                Text("New Terminal (⌘T)").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.textStrong(scheme))
                    .padding(.horizontal, 8).frame(height: 24)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.border(scheme), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("t", modifiers: .command)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var singlePane: some View {
        let border: Color = T3.border(scheme).opacity(0.8)
        return ZStack(alignment: .topTrailing) {
            pane(terminals[0])
            actionCluster
                .background(T3.canvas(scheme), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(border, lineWidth: 1))
                .padding(8)
        }
    }

    private var splitPanes: some View {
        let layout: AnyLayout = splitVertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return HStack(spacing: 6) {
            layout {
                ForEach(terminals, id: \.self) { id in
                    pane(id)
                        .overlay(Rectangle().stroke(paneBorder(id), lineWidth: 1))
                }
            }
            terminalSidebar
        }
        .padding(6)
    }

    private func paneBorder(_ id: String) -> Color {
        active == id ? T3.border(scheme) : T3.border(scheme).opacity(0.7)
    }

    private func commands<V: View>(_ content: V) -> some View {
        content
            .background(T3.canvas(scheme), ignoresSafeAreaEdges: [])
            .background {
                // Previous / Next terminal (⇧⌘[ ⇧⌘]).
                Group {
                    Button("Previous terminal") { cycle(-1) }.keyboardShortcut("[", modifiers: [.command, .shift])
                    Button("Next terminal") { cycle(1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                }
                .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
            // T3 "Terminal: New" (⌘N quand le terminal a le focus), routé par le routeur de raccourcis du shell.
            .onReceive(NotificationCenter.default.publisher(for: .fondationTerminalNew)) { _ in newTerminal() }
            // "Run in terminal" d'un bloc de code d'une réponse : la commande part dans le terminal actif.
            .onReceive(NotificationCenter.default.publisher(for: .fondationTerminalRun)) { note in runFromNote(note) }
            .onReceive(NotificationCenter.default.publisher(for: .fondationTerminalSplit)) { _ in split(vertical: false) }
            .onReceive(NotificationCenter.default.publisher(for: .fondationTerminalSplitVertical)) { _ in split(vertical: true) }
    }

    private func runFromNote(_ note: Notification) {
        guard let cmd = note.object as? String, let id = active, TerminalRunQueue.pending == cmd else { return }
        TerminalRunQueue.pending = nil
        Task { await store.writeTerminal(terminalId: id, input: cmd + "\r") }
    }

    private func split(vertical: Bool) {
        if terminals.count < Self.maxPerGroup { splitVertical = vertical; newTerminal() }
    }

    private func lifecycle<V: View>(_ content: V) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .fondationTerminalClose)) { _ in if let a = active { close(a) } }
            .onReceive(NotificationCenter.default.publisher(for: .fondationTerminalNext)) { _ in cycle(1) }
            .onReceive(NotificationCenter.default.publisher(for: .fondationTerminalPrevious)) { _ in cycle(-1) }
            // Clause T3 `terminalFocus` lue par le routeur de raccourcis du shell.
            .onChange(of: focused) { _, f in TerminalFocus.active = f != nil }
            .onDisappear { TerminalFocus.active = false }
            .task(id: baseId) {
                guard !didInit else { return }
                didInit = true
                newTerminal()
            }
    }

    // Grappe flottante T3 : scinder horizontalement, verticalement, nouveau, fermer.
    private var actionCluster: some View {
        HStack(spacing: 0) {
            clusterButton("rectangle.split.2x1", help: terminals.count < Self.maxPerGroup ? "Split Terminal Horizontally (⌘D)" : "Split Terminal Horizontally (max \(Self.maxPerGroup) per group)", key: "d", enabled: terminals.count < Self.maxPerGroup) { splitVertical = false; newTerminal() }
            Rectangle().fill(T3.border(scheme).opacity(0.8)).frame(width: 1, height: 16)
            clusterButton("rectangle.split.1x2", help: "Split Terminal Vertically (⇧⌘D)", key: "d", modifiers: [.command, .shift], enabled: terminals.count < Self.maxPerGroup) { splitVertical = true; newTerminal() }
            Rectangle().fill(T3.border(scheme).opacity(0.8)).frame(width: 1, height: 16)
            clusterButton("plus", help: "New Terminal (⌘T)", key: "t") { newTerminal() }
            Rectangle().fill(T3.border(scheme).opacity(0.8)).frame(width: 1, height: 16)
            clusterButton("trash", help: "Close Terminal (⌘W)", key: "w", enabled: active != nil) { if let a = active { close(a) } }
        }
    }

    private func clusterButton(_ symbol: String, help: String, key: KeyEquivalent, modifiers: EventModifiers = .command, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12))
                .foregroundStyle(T3.text(scheme).opacity(0.9))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key, modifiers: modifiers)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.64)
        .help(help)
        .accessibilityLabel(help)
    }

    private var terminalSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Spacer()
                actionCluster
            }
            .frame(height: 22)
            Rectangle().fill(T3.border(scheme).opacity(0.7)).frame(height: 1)
            // Libellé de disposition du groupe, comme T3 : Single / Side by side / Stacked.
            HStack(spacing: 6) {
                Image(systemName: terminals.count > 1 ? (splitVertical ? "rectangle.split.1x2" : "rectangle.split.2x1") : "rectangle")
                    .font(.system(size: 10))
                Text(terminals.count > 1 ? (splitVertical ? "Stacked" : "Side by side") : "Single")
                    .font(.system(size: 11)).lineLimit(1)
                Spacer()
            }
            .foregroundStyle(T3.textMuted(scheme))
            .padding(.horizontal, 10).padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(terminals.enumerated()), id: \.element) { i, id in
                    Button { active = id; focused = id } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "apple.terminal").font(.system(size: 10))
                            Text(i == 0 ? "Terminal" : "Terminal \(i + 1)").font(.system(size: 12)).lineLimit(1)
                            Spacer()
                        }
                        .foregroundStyle(active == id ? T3.textStrong(scheme) : T3.textMuted(scheme))
                        .padding(.leading, 6)
                        .frame(height: 24)
                        .background(active == id ? T3.pill(scheme) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Previous terminal") { cycle(-1) }.disabled(terminals.count < 2)
                        Button("Next terminal") { cycle(1) }.disabled(terminals.count < 2)
                        Divider()
                        Button("Close Terminal") { close(id) }
                    }
                }
            }
            .padding(4)
            Spacer()
        }
        .frame(width: 144)
        .background(Color.white.opacity(0.03))
        .overlay(Rectangle().stroke(T3.border(scheme).opacity(0.7), lineWidth: 1))
    }

    private func pane(_ id: String) -> some View {
        let snap = store.terminalSnapshots[id]
        let lines = snap?.lines ?? []
        let needle = findIn == id ? findText.trimmingCharacters(in: .whitespaces).lowercased() : ""
        let matches = needle.isEmpty ? [] : lines.indices.filter { lines[$0].lowercased().contains(needle) }
        return VStack(spacing: 0) {
        if findIn == id {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
                TextField("Find in terminal", text: $findText)
                    .textFieldStyle(.plain).font(.system(size: 12))
                    .accessibilityLabel("Find in terminal")
                    .onKeyPress(.escape) { findIn = nil; findText = ""; return .handled }
#if os(macOS)
                    .onExitCommand { findIn = nil; findText = "" }
#endif
                Text(needle.isEmpty ? "" : (matches.isEmpty ? "No results" : "\(matches.count) matches"))
                    .font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
                Button { findIn = nil; findText = "" } label: { Image(systemName: "xmark").font(.system(size: 10)) }
                    .buttonStyle(.plain).foregroundStyle(T3.textMuted(scheme))
                    .help("Close find").accessibilityLabel("Close find")
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(T3.pill(scheme).opacity(0.6))
        }
        ScrollViewReader { proxy in
            ScrollView([.vertical]) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { row, line in
                        Text(styledLine(line, cursorCol: (focused == id && Int(snap?.cursorRow ?? 0) == row) ? Int(snap?.cursorCol ?? 0) : nil))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(T3.text(scheme))
                            .textSelection(.enabled)
                            .environment(\.openURL, OpenURLAction { Self.openTerminalLink($0) })
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(selectedAll == id ? T3.working.opacity(0.22) : (matches.contains(row) ? Color.yellow.opacity(0.22) : .clear))
                            .id(row)
                    }
                }
                .padding(4)
            }
            // Grille du PTY adaptée à la taille du panneau (fenêtre, séparation, tiroir), comme sur iPhone.
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in fit(id, size: size) }
            .onChange(of: lines.count) { _, n in if findIn != id { proxy.scrollTo(n - 1, anchor: .bottom) } }
            .onChange(of: jumpTick) { _, _ in proxy.scrollTo(max(lines.count - 1, 0), anchor: .bottom) }
            .onChange(of: matches.first) { _, m in if let m { proxy.scrollTo(m, anchor: .center) } }
        }
        }
        .contentShape(Rectangle())
        .focusable()
        .focusEffectDisabled()
        .focused($focused, equals: id)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Terminal input")
        .onTapGesture { active = id; focused = id; selectedAll = nil }
        .onKeyPress(phases: [.down, .repeat]) { press in
            guard let bytes = Self.encode(press) else { return .ignored }
            selectedAll = nil
            Task { await store.writeTerminal(terminalId: id, input: bytes) }
            return .handled
        }
        .contextMenu {
            Button("Copy") { copyAll(lines) }
            Button("Paste") { paste(into: id) }
            Button("Select all") { active = id; selectedAll = id }
            Button("Jump to latest") { jumpTick += 1 }
            Divider()
            Button("Add to chat") { addToChat(lines) }
                .disabled(Self.trimmed(lines).isEmpty)
            Button("Find in terminal") { active = id; findIn = id }
            Divider()
            Button("Clear") { selectedAll = nil; Task { await store.clearTerminal(terminalId: id) } }
            if terminals.count > 1 {
                Divider()
                Button("Previous terminal") { cycle(-1) }
                Button("Next terminal") { cycle(1) }
            }
        }
    }

    private func styledLine(_ line: String, cursorCol: Int?) -> AttributedString {
        guard let col = cursorCol else { return Self.linkified(line.isEmpty ? " " : line) }
        let chars = Array(line)
        let padded = chars + Array(repeating: " ", count: max(0, col + 1 - chars.count))
        var before = AttributedString(String(padded[..<col]))
        var cursor = AttributedString(String(padded[col]))
        cursor.backgroundColor = T3.text(scheme)
        cursor.foregroundColor = T3.canvas(scheme)
        let after = AttributedString(String(padded[(col + 1)...]))
        before.append(cursor)
        before.append(after)
        return before
    }

    /// Liens cliquables dans la sortie du terminal (T3 ouvre les URL au clic).
    static func linkified(_ line: String) -> AttributedString {
        var out = AttributedString(line)
        guard line.contains("://"),
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return out }
        for m in detector.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            guard let url = m.url, let r = Range(m.range, in: line),
                  let lo = AttributedString.Index(r.lowerBound, within: out),
                  let hi = AttributedString.Index(r.upperBound, within: out) else { continue }
            out[lo..<hi].link = url
            out[lo..<hi].underlineStyle = .single
        }
        return out
    }

    /// Traduit une touche en octets PTY (Retour, effacement, flèches, Ctrl+lettre).
    static func encode(_ press: KeyPress) -> String? {
        switch press.key {
        case .return: return "\r"
        case .delete: return "\u{7f}"
        case .tab: return "\t"
        case .escape: return "\u{1b}"
        case .upArrow: return "\u{1b}[A"
        case .downArrow: return "\u{1b}[B"
        case .rightArrow: return "\u{1b}[C"
        case .leftArrow: return "\u{1b}[D"
        default: break
        }
        if press.modifiers.contains(.command) { return nil }
        if press.modifiers.contains(.control), let c = press.characters.lowercased().unicodeScalars.first,
           c.value >= 97, c.value <= 122 {
            return String(UnicodeScalar(UInt8(c.value - 96)))
        }
        return press.characters.isEmpty ? nil : press.characters
    }

    /// Colonnes et lignes qui tiennent dans une surface, police monospace 12 pt et marge de 4 pt.
    static func terminalGrid(for size: CGSize, fontSize: CGFloat = 12) -> TerminalGrid? {
        guard size.width > 40, size.height > 30 else { return nil }
        #if os(macOS)
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        #else
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let lineHeight = ceil(font.lineHeight)
        #endif
        let cw = ("M" as NSString).size(withAttributes: [.font: font]).width
        let cols = Int((size.width - 8) / max(cw, 1))
        let rows = Int((size.height - 8) / max(lineHeight, 1))
        return TerminalGrid(cols: UInt16(min(max(cols, 20), 400)), rows: UInt16(min(max(rows, 4), 200)))
    }

    /// Envoie la grille au PTY quand elle change ; un court délai regroupe les redimensionnements en direct.
    private func fit(_ id: String, size: CGSize) {
        guard let g = Self.terminalGrid(for: size), grids[id] != g else { return }
        grids[id] = g
        Task {
            try? await Task.sleep(for: .milliseconds(160))
            guard grids[id] == g else { return }
            await store.resizeTerminal(terminalId: id, cols: g.cols, rows: g.rows)
        }
    }

    private func newTerminal() {
        let n = terminals.count
        var id = n == 0 ? baseId : "\(baseId)_\(n + 1)"
        while terminals.contains(id) { id += "x" }
        terminals.append(id)
        active = id
        focused = id
        // T3 : le terminal prend le focus à l'ouverture (⌘J) ; la vue n'est focusable qu'une fois affichée.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { if active == id { focused = id } }
        let cwd = store.activeProject?.rootPath ?? FileManager.default.currentDirectoryPath
        Task {
            await store.openTerminal(terminalId: id, cwd: cwd)
            // Preuves : commande tapée à l'ouverture (FONDATION_TERMINAL_INPUT), jamais en usage normal.
            if let cmd = TerminalRunQueue.pending, n == 0 {
                TerminalRunQueue.pending = nil
                try? await Task.sleep(for: .milliseconds(600))
                await store.writeTerminal(terminalId: id, input: cmd + "\r")
            }
            if let input = ProcessInfo.processInfo.environment["FONDATION_TERMINAL_INPUT"], n == 0 {
                try? await Task.sleep(for: .milliseconds(600))
                await store.writeTerminal(terminalId: id, input: input + "\r")
            }
        }
    }

    /// "Open links in" de T3 (Settings > Browser) : navigateur de Fondation ou navigateur par défaut ;
    /// ⌘ enfoncé ouvre toujours dans le navigateur par défaut.
    static func openTerminalLink(_ url: URL) -> OpenURLAction.Result {
        let pref = ProcessInfo.processInfo.environment["FONDATION_LINKS_IN"]
            ?? UserDefaults.standard.string(forKey: "pref.browser.openLinksIn") ?? "system"
        #if os(macOS)
        let cmd = NSEvent.modifierFlags.contains(.command)
        #else
        let cmd = false
        #endif
        guard pref == "app", !cmd, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return .systemAction }
        BrowserPendingURL.value = url
        NotificationCenter.default.post(name: .fondationOpenInPreviewBrowser, object: url)
        return .handled
    }

    private func close(_ id: String) {
        terminals.removeAll { $0 == id }
        if active == id { active = terminals.last; focused = active }
        Task { await store.closeTerminal(terminalId: id) }
    }

    /// Lignes sans les blancs de fin (écran PTY rempli de lignes vides).
    static func trimmed(_ lines: [String]) -> [String] {
        var out = lines.map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
        while out.last?.isEmpty == true { out.removeLast() }
        while out.first?.isEmpty == true { out.removeFirst() }
        return out
    }

    private func copyAll(_ lines: [String]) {
        fondationCopyToPasteboard(Self.trimmed(lines).joined(separator: "\n"))
    }

    private func addToChat(_ lines: [String]) {
        let body = Self.trimmed(lines).joined(separator: "\n")
        guard !body.isEmpty else { return }
        let text = "```\n\(body)\n```\n"
        if let onAddToChat { onAddToChat(text) } else {
            NotificationCenter.default.post(name: .fondationAddToChat, object: text)
        }
    }

    /// Passe au terminal précédent (-1) ou suivant (+1), en boucle.
    private func cycle(_ delta: Int) {
        guard terminals.count > 1 else { return }
        let i = active.flatMap { terminals.firstIndex(of: $0) } ?? 0
        let next = terminals[(i + delta + terminals.count) % terminals.count]
        active = next
        focused = next
        selectedAll = nil
    }

    private func paste(into id: String) {
        #if os(macOS)
        let s = NSPasteboard.general.string(forType: .string)
        #else
        let s = UIPasteboard.general.string
        #endif
        if let s {
            selectedAll = nil
            Task { await store.writeTerminal(terminalId: id, input: s) }
        }
    }
}

// ── 4. Pull Requests & Issues Surface (Live GitHub via `gh`) ──

/// Copie du texte dans le presse-papiers (macOS et iOS).
@MainActor
func fondationCopyToPasteboard(_ text: String, html: String? = nil) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    if let html { NSPasteboard.general.setString("<meta charset=\"utf-8\">" + html, forType: .html) }
    #elseif os(iOS)
    if let html {
        UIPasteboard.general.items = [["public.utf8-plain-text": text, "public.html": "<meta charset=\"utf-8\">" + html]]
    } else {
        UIPasteboard.general.string = text
    }
    #endif
}

func fondationCopyImageToPasteboard(_ image: CGImage) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([NSImage(cgImage: image, size: .zero)])
    #elseif os(iOS)
    UIPasteboard.general.image = UIImage(cgImage: image)
    #endif
}

public struct PullRequestsSurfaceView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @Bindable public var store: FondationStoreViewModel
    public let onStartThreadFromIssue: (IssueSummary) -> Void
    public var linkedOnly: Bool

    @State private var tab = "Summary"
    @State private var copiedCheckout = false
    @State private var showApprove = false
    /// Refus de fusion du daemon (garde de tête : « The pull request changed. Refresh before merging. »).
    @State private var mergeError: String?
    @State private var approveBody = ""
    @State private var showLinkPR = false
    @State private var linkInput = ""
    @State private var linkError: String?
    @State private var manualPRs: [PullRequestSummary] = []
    /// PR surveillées (Watch for changes) : numéro → signature vue (état + date de mise à jour).
    @State private var watched: [String: String] = [:]
    /// PR retirées de la liste du thread (Dismiss from thread).
    @State private var dismissed: Set<UInt64> = []
    @State private var issueTick = 0

    public init(store: FondationStoreViewModel, linkedOnly: Bool = false, onStartThreadFromIssue: @escaping (IssueSummary) -> Void) {
        self.store = store
        self.linkedOnly = linkedOnly
        self.onStartThreadFromIssue = onStartThreadFromIssue
    }

    /// PR liée au thread : celle dont la branche de tête correspond à la branche courante.
    private var linkedPR: PullRequestSummary? {
        let branch = store.selectedThread?.branch ?? store.gitStatus?.branch
        return store.pullRequests.first(where: { $0.headRef == branch }) ?? store.pullRequests.first
    }

    /// Numéros de PR liés à la main, mémorisés par thread.
    private var linkKey: String { "fondation.linkedPRs.\(store.selectedThreadId ?? store.activeProject?.id ?? "none")" }
    private var manualNumbers: [UInt64] {
        (UserDefaults.standard.array(forKey: linkKey) as? [NSNumber])?.map(\.uint64Value) ?? []
    }

    private var allLinked: [PullRequestSummary] {
        let extra = manualPRs.filter { m in !store.pullRequests.contains(where: { $0.number == m.number }) }
        return (extra + store.pullRequests).filter { !dismissed.contains($0.number) }
    }

    // MARK: Watch / Dismiss (stockage local)

    private var watchKey: String { "fondation.watchedPRs.\(store.activeProject?.id ?? "none")" }
    private var dismissKey: String { "fondation.dismissedPRs.\(store.selectedThreadId ?? store.activeProject?.id ?? "none")" }

    private static func signature(_ pr: PullRequestSummary) -> String { "\(pr.state)|\(pr.updatedAt)" }

    private func loadLocalState() {
        watched = UserDefaults.standard.dictionary(forKey: watchKey) as? [String: String] ?? [:]
        dismissed = Set((UserDefaults.standard.array(forKey: dismissKey) as? [NSNumber])?.map(\.uint64Value) ?? [])
    }

    private func isWatched(_ pr: PullRequestSummary) -> Bool { watched["\(pr.number)"] != nil }

    /// La PR surveillée a changé (état ou mise à jour) depuis la dernière fois qu'on l'a vue.
    private func hasUpdate(_ pr: PullRequestSummary) -> Bool {
        guard let seen = watched["\(pr.number)"] else { return false }
        return seen != Self.signature(pr)
    }

    private func setWatched(_ pr: PullRequestSummary, _ on: Bool) {
        if on { watched["\(pr.number)"] = Self.signature(pr) } else { watched["\(pr.number)"] = nil }
        UserDefaults.standard.set(watched, forKey: watchKey)
    }

    private func markSeen(_ pr: PullRequestSummary) {
        guard isWatched(pr) else { return }
        setWatched(pr, true)
    }

    private func dismiss(_ n: UInt64) {
        dismissed.insert(n)
        UserDefaults.standard.set(dismissed.map { NSNumber(value: $0) }, forKey: dismissKey)
    }

    private func restoreDismissed() {
        dismissed = []
        UserDefaults.standard.removeObject(forKey: dismissKey)
    }

    public var body: some View {
        Group {
            if linkedOnly {
                linkedList
            } else if let detail = store.selectedPrDetail {
                prDetail(detail)
            } else if linkedPR != nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 40)
            } else {
                emptyState("No pull request for this branch")
            }
        }
        .task(id: store.activeProject?.id) {
            guard let pid = store.activeProject?.id else { return }
            await store.refreshPullRequestsAndIssues(projectId: pid)
            if !linkedOnly, let pr = linkedPR {
                await store.loadPullRequestDetail(projectId: pid, number: pr.number)
            }
        }
        .task(id: linkKey) { loadLocalState(); await loadManualPRs() }
        .task(id: "\(watchKey)|\(watched.isEmpty)") {
            // Surveillance : rafraîchit la liste toutes les 60 s tant qu'une PR est suivie.
            guard !watched.isEmpty else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let pid = store.activeProject?.id else { return }
                await store.refreshPullRequestsAndIssues(projectId: pid)
                await loadManualPRs()
            }
        }
        .alert("Couldn't complete the merge action", isPresented: Binding(get: { mergeError != nil }, set: { if !$0 { mergeError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(mergeError ?? "")
        }
        .alert("Approve pull request", isPresented: $showApprove) {
            TextField("Review comment (optional)", text: $approveBody)
            Button("Approve") {
                if let pid = store.activeProject?.id, let n = store.selectedPrDetail?.summary.number {
                    let body = approveBody.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { await store.reviewPullRequest(projectId: pid, number: n, event: "approve", body: body) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Submits an approving review on GitHub.")
        }
        .alert("Link pull request", isPresented: $showLinkPR) {
            TextField("Pull request URL or #42", text: $linkInput)
            Button("Link") { Task { await linkPullRequest() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(linkError ?? "Paste a pull request URL or enter 123 / #123.")
        }
    }

    private func loadManualPRs() async {
        guard let pid = store.activeProject?.id else { manualPRs = []; return }
        var out: [PullRequestSummary] = []
        for n in manualNumbers {
            if let d = await store.fetchPullRequestDetail(projectId: pid, number: n) { out.append(d.summary) }
        }
        manualPRs = out
    }

    /// Accepte "123", "#123" ou une URL ".../pull/123".
    static func parsePRNumber(_ raw: String) -> UInt64? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = s.range(of: "/pull/") {
            return UInt64(s[r.upperBound...].prefix { $0.isNumber })
        }
        return UInt64(s.hasPrefix("#") ? String(s.dropFirst()) : s)
    }

    private func linkPullRequest() async {
        guard let n = Self.parsePRNumber(linkInput) else {
            linkError = linkInput.trimmingCharacters(in: .whitespaces).isEmpty ? "Paste a pull request URL or enter 123 / #123." : "Use a pull request URL, 123, or #123."
            showLinkPR = true
            return
        }
        guard let pid = store.activeProject?.id,
              let d = await store.fetchPullRequestDetail(projectId: pid, number: n) else {
            linkError = "Pull request #\(n) was not found in this repository."
            showLinkPR = true
            return
        }
        linkError = nil
        linkInput = ""
        var nums = manualNumbers
        if !nums.contains(n) { nums.append(n) }
        UserDefaults.standard.set(nums.map { NSNumber(value: $0) }, forKey: linkKey)
        if !manualPRs.contains(where: { $0.number == n }) { manualPRs.insert(d.summary, at: 0) }
    }

    private func unlink(_ n: UInt64) {
        UserDefaults.standard.set(manualNumbers.filter { $0 != n }.map { NSNumber(value: $0) }, forKey: linkKey)
        manualPRs.removeAll { $0.number == n }
    }

    private func open(_ url: String) {
        if let u = URL(string: url), !url.isEmpty { openURL(u) }
    }

    private func emptyState(_ s: String) -> some View {
        Text(s).font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
            .frame(maxWidth: .infinity).padding(.top, 40)
    }

    private func stateIcon(_ pr: PullRequestSummary) -> (String, Color) {
        switch pr.state.uppercased() {
        case "MERGED": ("arrow.triangle.merge", T3.hex(0xA074C4))
        case "CLOSED": ("xmark.circle", T3.removed)
        default: (pr.isDraft ? "circle.dashed" : "arrow.triangle.pull", T3.added)
        }
    }

    /// Issues liées au thread (clé partagée avec la carte et le détail d'issue) ; sans lien, les issues du dépôt.
    private var issueKey: String { "fondation.linkedIssues.\(store.selectedThreadId ?? "none")" }
    private var linkedIssueNumbers: [UInt64] {
        _ = issueTick
        return (UserDefaults.standard.array(forKey: issueKey) as? [NSNumber])?.map(\.uint64Value) ?? []
    }
    private var shownIssues: [IssueSummary] {
        let nums = linkedIssueNumbers
        let linked = store.issues.filter { nums.contains($0.number) }
        return linked.isEmpty ? store.issues : linked
    }
    private func unlinkIssue(_ n: UInt64) {
        UserDefaults.standard.set(linkedIssueNumbers.filter { $0 != n }.map { NSNumber(value: $0) }, forKey: issueKey)
        issueTick += 1
    }

    /// Ouvre le détail PR / issue (§10, §11) : l'app écoute "fondation.openActivity".
    public static let openActivityNotification = Notification.Name("fondation.openActivity")
    static func openDetail(_ kind: String, _ number: UInt64) {
        NotificationCenter.default.post(name: openActivityNotification, object: nil, userInfo: ["kind": kind, "number": number])
    }

    private var linkedList: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !allLinked.isEmpty {
                        Text("Pull requests").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 4)
                    }
                    ForEach(allLinked) { pr in
                        let manual = manualPRs.contains(where: { $0.number == pr.number })
                        Button { markSeen(pr); Self.openDetail("pr", pr.number) } label: {
                            HStack(alignment: .top, spacing: 10) {
                                let (sym, color) = stateIcon(pr)
                                Image(systemName: sym).font(.system(size: 13)).foregroundStyle(color).padding(.top, 2)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text("#\(pr.number)").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                                        Text(pr.title).font(.system(size: 13.5)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                                        Spacer(minLength: 4)
                                        if hasUpdate(pr) {
                                            Text("Updated").font(.system(size: 10.5, weight: .medium)).foregroundStyle(T3.working)
                                                .padding(.horizontal, 6).frame(height: 16)
                                                .background(T3.working.opacity(0.14), in: Capsule())
                                        } else if isWatched(pr) {
                                            Image(systemName: "eye").font(.system(size: 10.5)).foregroundStyle(T3.textMuted(scheme))
                                                .help("Watching for changes")
                                        }
                                        if pr.reviewDecision?.uppercased() == "APPROVED" {
                                            Image(systemName: "checkmark.circle").font(.system(size: 11)).foregroundStyle(T3.added)
                                        }
                                        DiffStat(added: pr.additions, removed: pr.deletions)
                                    }
                                    HStack(spacing: 6) {
                                        Text(pr.author).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                                        Text("\(pr.headRef) → \(pr.baseRef)").font(.system(size: 11.5, design: .monospaced)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                                        Spacer()
                                        Text(pr.updatedAt.prefix(10)).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(pr.url)
                        .contextMenu {
                            Button("Open details") { markSeen(pr); Self.openDetail("pr", pr.number) }
                            Button("Open on GitHub") { markSeen(pr); open(pr.url) }
                            Button("Copy link") { fondationCopyToPasteboard(pr.url) }
                            Button("Copy checkout command") { fondationCopyToPasteboard("gh pr checkout \(pr.number)") }
                            Divider()
                            if isWatched(pr) {
                                Button("Stop watching") { setWatched(pr, false) }
                            } else {
                                Button("Watch for changes") { setWatched(pr, true) }
                            }
                            Button("Dismiss from thread") { dismiss(pr.number) }
                            if manual {
                                Button("Unlink from thread") { unlink(pr.number) }
                            }
                        }
                    }
                    if !shownIssues.isEmpty {
                        Text("Issues").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)
                        ForEach(shownIssues) { issue in
                            Button { Self.openDetail("issue", issue.number) } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: issue.state.uppercased() == "OPEN" ? "smallcircle.filled.circle" : "checkmark.circle")
                                        .font(.system(size: 13))
                                        .foregroundStyle(issue.state.uppercased() == "OPEN" ? T3.added : T3.hex(0xA074C4))
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text("#\(issue.number)").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                                            Text(issue.title).font(.system(size: 13.5)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                                            Spacer(minLength: 4)
                                        }
                                        HStack(spacing: 6) {
                                            Text(issue.author).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                                            ForEach(issue.labels.prefix(3), id: \.self) { l in
                                                Text(l).font(.system(size: 11)).foregroundStyle(T3.text(scheme))
                                                    .padding(.horizontal, 6).frame(height: 16)
                                                    .background(T3.pill(scheme), in: Capsule())
                                            }
                                            Spacer()
                                            Text(issue.updatedAt.prefix(10)).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                                        }
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(issue.url)
                            .contextMenu {
                                Button("Open details") { Self.openDetail("issue", issue.number) }
                                Button("Open on GitHub") { open(issue.url) }
                                Button("Copy link") { fondationCopyToPasteboard(issue.url) }
                                if linkedIssueNumbers.contains(issue.number) {
                                    Button("Unlink from thread") { unlinkIssue(issue.number) }
                                }
                                Divider()
                                Button("Start thread from issue") { onStartThreadFromIssue(issue) }
                            }
                        }
                    }
                    if allLinked.isEmpty && shownIssues.isEmpty { emptyState("No linked pull requests") }
                }
                .padding(.top, 6)
            }
            Rectangle().fill(T3.divider(scheme)).frame(height: 1)
            HStack {
                Text("\(allLinked.filter { $0.state.uppercased() == "OPEN" }.count) open · \(allLinked.count) linked")
                    .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                if !dismissed.isEmpty {
                    Button("\(dismissed.count) dismissed · Restore") { restoreDismissed() }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                        .help("Show dismissed pull requests again")
                }
                Spacer()
                Button { linkError = nil; showLinkPR = true } label: {
                    Label("Link pull request", systemImage: "plus").font(.system(size: 12.5)).foregroundStyle(T3.text(scheme))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.activeProject == nil)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
        }
    }

    private func prDetail(_ d: PullRequestDetail) -> some View {
        let pr = d.summary
        let allPass = !d.checks.isEmpty && d.checks.allSatisfy { ($0.conclusion ?? "").uppercased() == "SUCCESS" }
        let reviewers = (d.reviewers ?? []).joined(separator: ", ")
        let labels = (d.labels ?? []).joined(separator: ", ")
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Button { open(pr.url) } label: {
                        HStack(spacing: 4) {
                            Text(repoName(pr.url) + " #\(pr.number)").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                            Image(systemName: "arrow.up.right.square").font(.system(size: 10)).foregroundStyle(T3.textMuted(scheme))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open on GitHub")
                    Spacer()
                    if let pid = store.activeProject?.id {
                        Menu {
                            Button("Approve…") { approveBody = ""; showApprove = true }
                            Button("Squash and merge") { let head = d.headSha; Task { mergeError = await store.mergePullRequest(projectId: pid, number: pr.number, method: "squash", expectedHeadSha: head) } }
                            Divider()
                            Button("Open on GitHub") { open(pr.url) }
                            Button("Refresh") { Task { await store.loadPullRequestDetail(projectId: pid, number: pr.number) } }
                            Divider()
                            Button("Copy link") { fondationCopyToPasteboard(pr.url) }
                            if isWatched(pr) {
                                Button("Stop watching") { setWatched(pr, false) }
                            } else {
                                Button("Watch for changes") { setWatched(pr, true) }
                            }
                        } label: {
                            Image(systemName: "ellipsis").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    }
                }
                .padding(.bottom, 8)
                Text(pr.title).font(.system(size: 16, weight: .semibold)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                HStack(spacing: 6) {
                    Text(pr.author).font(.system(size: 13, weight: .medium)).foregroundStyle(T3.text(scheme))
                    Text("· updated \(pr.updatedAt.prefix(10))").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    Spacer()
                    Button {
                        fondationCopyToPasteboard("gh pr checkout \(pr.number)")
                        copiedCheckout = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copiedCheckout = false }
                    } label: {
                        HStack(spacing: 4) {
                            Text(copiedCheckout ? "Copied" : "gh pr checkout \(pr.number)").font(.system(size: 12, design: .monospaced))
                            Image(systemName: copiedCheckout ? "checkmark" : "doc.on.doc").font(.system(size: 10))
                        }
                        .foregroundStyle(T3.textMuted(scheme))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Copy checkout command")
                }
                .padding(.top, 10)
                HStack(spacing: 6) {
                    Text("\(pr.baseRef) ← \(pr.headRef)").font(.system(size: 12, design: .monospaced)).foregroundStyle(T3.textMuted(scheme))
                    Spacer()
                    DiffStat(added: pr.additions, removed: pr.deletions)
                }
                .padding(.top, 14)
                .padding(.bottom, 14)
                Rectangle().fill(T3.divider(scheme)).frame(height: 1).padding(.horizontal, -16)
                HStack(spacing: 2) {
                    ForEach(["Summary", "Timeline", "Code"], id: \.self) { t in
                        Button { tab = t } label: {
                            Text(t).font(.system(size: 13.5)).foregroundStyle(tab == t ? T3.textStrong(scheme) : T3.textMuted(scheme))
                                .padding(.horizontal, 12).frame(height: 28)
                                .background(tab == t ? T3.pill(scheme) : .clear)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    if allPass {
                        Label("All checks passed", systemImage: "checkmark.circle").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                    }
                }
                .padding(.vertical, 10)
                Rectangle().fill(T3.divider(scheme)).frame(height: 1).padding(.horizontal, -16)

                switch tab {
                case "Timeline":
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(d.comments) { c in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(c.author).font(.system(size: 12.5, weight: .medium)).foregroundStyle(T3.text(scheme))
                                MarkdownView(c.body, fontSize: 13)
                            }
                        }
                        ForEach(d.checks) { c in
                            Button { if let u = c.detailsUrl { open(u) } } label: {
                                HStack {
                                    Image(systemName: (c.conclusion ?? "").uppercased() == "SUCCESS" ? "checkmark.circle" : "clock")
                                        .foregroundStyle((c.conclusion ?? "").uppercased() == "SUCCESS" ? T3.added : T3.textMuted(scheme))
                                    Text(c.name).font(.system(size: 13)).foregroundStyle(T3.text(scheme))
                                    Spacer()
                                    if c.detailsUrl != nil {
                                        Image(systemName: "arrow.up.right.square").font(.system(size: 10)).foregroundStyle(T3.textMuted(scheme))
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(c.detailsUrl == nil)
                        }
                        if d.comments.isEmpty && d.checks.isEmpty {
                            Text("No activity yet").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                        }
                    }
                    .padding(.top, 14)
                case "Code":
                    VStack(alignment: .leading, spacing: 10) {
                        Text("\(pr.additions + pr.deletions) changed lines (+\(pr.additions) -\(pr.deletions))")
                            .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                        Button { open(pr.url + "/files") } label: {
                            Label("View files changed on GitHub", systemImage: "arrow.up.right.square").font(.system(size: 13))
                                .foregroundStyle(T3.text(scheme))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 14)
                default:
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Label("Reviewers", systemImage: "person.2").frame(width: 100, alignment: .leading)
                            Text(reviewers.isEmpty ? (pr.reviewDecision ?? "None") : reviewers)
                        }
                        HStack(spacing: 8) {
                            Label("Labels", systemImage: "tag").frame(width: 100, alignment: .leading)
                            Text(labels.isEmpty ? "None" : labels)
                        }
                        HStack(spacing: 4) {
                            Text("Description")
                            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                        }
                        .padding(.top, 4)
                        MarkdownView(d.body.isEmpty ? "_No description._" : d.body, fontSize: 14)
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(T3.textMuted(scheme))
                    .padding(.top, 14)
                }
            }
            .padding(16)
        }
    }

    private func repoName(_ url: String) -> String {
        let parts = url.split(separator: "/")
        if let i = parts.firstIndex(where: { $0.contains("github.com") }), parts.count > i + 2 {
            return "\(parts[i + 1])/\(parts[i + 2])"
        }
        return store.activeProject?.name ?? ""
    }
}


// ── 5. Native WKWebView Browser Preview Surface ──

/// Référence vers le WKWebView affiché, pour les actions du menu (capture, recherche, PiP).
@MainActor
public extension Notification.Name {
    /// Objet : Bool (true pour couper le son de la page du navigateur).
    static let fondationBrowserMute = Notification.Name("fondation.browser.mute")
    /// Objet : URL. "Open file in preview browser" de T3 : ouvre l'onglet Browser sur cette URL.
    static let fondationOpenInPreviewBrowser = Notification.Name("fondation.browser.open")
    /// Objet : String, commande T3 du navigateur d'aperçu (preview.refresh, preview.focusUrl, preview.zoomIn,
    /// preview.zoomOut, preview.resetZoom, preview.find). Publiée par le routeur de raccourcis (when previewFocus).
    static let fondationPreviewCommand = Notification.Name("fondation.browser.command")
}

/// URL en attente pour un navigateur pas encore affiché (consommée à son apparition).
@MainActor
public enum BrowserPendingURL {
    public static var value: URL?
}

final class BrowserController {
    weak var webView: WKWebView?
}

/// [browser] Web view with Safari's full user agent. WKWebView's default agent has no
/// "Version/x Safari/605.1.15" part, so sites such as Google treat it as an unknown browser and
/// send a fixed-width legacy page (horizontal scrollbar, cut-off content, small bitmaps).
@MainActor
enum BrowserWebViews {
    static let safariSuffix: String = {
        #if os(macOS)
        let v = Bundle(path: "/Applications/Safari.app").flatMap { $0.infoDictionary?["CFBundleShortVersionString"] as? String }
        #else
        let v = UIDevice.current.systemVersion
        #endif
        let major = (v ?? "26.0").split(separator: ".").prefix(2).joined(separator: ".")
        #if os(macOS)
        return "Version/\(major) Safari/605.1.15"
        #else
        return "Version/\(major) Mobile/15E148 Safari/604.1"
        #endif
    }()

    static func make() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.applicationNameForUserAgent = safariSuffix
        return WKWebView(frame: .zero, configuration: config)
    }
}

#if os(macOS)
struct ManagedWebView: NSViewRepresentable {
    let url: URL
    let reloadToken: UUID
    var onTitle: ((String) -> Void)? = nil
    var controller: BrowserController? = nil
    /// Erreur de chargement (page injoignable) ; nil quand une page se charge.
    var onError: ((String?) -> Void)? = nil
    func makeNSView(context: Context) -> WKWebView {
        let wv = BrowserWebViews.make()
        wv.appearance = NSAppearance(named: context.environment.colorScheme == .dark ? .darkAqua : .aqua)
        wv.navigationDelegate = context.coordinator
        context.coordinator.url = url
        context.coordinator.token = reloadToken
        context.coordinator.onError = onError
        controller?.webView = wv
        Self.load(url, in: wv)
        return wv
    }

    /// Fichier local : loadFileURL avec accès au dossier (pages HTML du projet) ; sinon requête normale.
    static func load(_ url: URL, in wv: WKWebView) {
        if url.isFileURL {
            wv.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            wv.load(URLRequest(url: url))
        }
    }
    final class Coordinator: NSObject, WKNavigationDelegate {
        var token: UUID?
        var url: URL?
        var onTitle: ((String) -> Void)?
        var onError: ((String?) -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onError?(nil)
            if let t = webView.title, !t.isEmpty { onTitle?(t) }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let e = error as NSError
            if e.code != NSURLErrorCancelled { onError?(e.localizedDescription + " (\(e.domain) \(e.code))") }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func updateNSView(_ nsView: WKWebView, context: Context) {
        // The page's prefers-color-scheme follows the app theme, not the system appearance
        // (a Light app on a Dark system showed dark pages).
        let dark = context.environment.colorScheme == .dark
        if nsView.appearance?.name != (dark ? .darkAqua : .aqua) {
            nsView.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        }
        context.coordinator.onTitle = onTitle
        context.coordinator.onError = onError
        controller?.webView = nsView
        if context.coordinator.url != url {
            context.coordinator.url = url
            context.coordinator.token = reloadToken
            Self.load(url, in: nsView)
        } else if context.coordinator.token != reloadToken {
            context.coordinator.token = reloadToken
            nsView.reload()
        }
    }
}

/// Fenêtre flottante "picture in picture" : un NSPanel toujours au premier plan avec la même URL.
@MainActor
enum BrowserPiPPanel {
    private static var panel: NSPanel?

    static var isVisible: Bool { panel?.isVisible ?? false }

    static func toggle(url: URL) {
        if let p = panel, p.isVisible { p.close(); return }
        show(url: url)
    }

    static func show(url: URL) {
        let p: NSPanel
        if let existing = panel {
            p = existing
        } else {
            p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 440, height: 300),
                styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.level = .floating
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            if let screen = NSScreen.main?.visibleFrame {
                p.setFrameOrigin(NSPoint(x: screen.maxX - 460, y: screen.minY + 20))
            }
            panel = p
        }
        p.contentView = NSHostingView(rootView: BrowserMiniPlayer(url: url))
        p.title = url.host ?? url.absoluteString
        p.setAccessibilityLabel("Floating browser preview")
        p.orderFrontRegardless()
    }

    static func close() { panel?.close() }

    /// T3 "Pop into separate window" : la fenêtre flottante devient une fenêtre normale.
    static func popOut() {
        guard let p = panel else { return }
        p.level = .normal
        p.isFloatingPanel = false
        p.styleMask.remove(.utilityWindow)
        p.makeKeyAndOrderFront(nil)
        popped = true
    }

    static var popped = false
}

/// Mini lecteur T3 (ThreadPreviewMiniPlayer) : aperçu flottant avec, au survol,
/// Open in right panel, Pop into separate window et Close floating preview.
struct BrowserMiniPlayer: View {
    let url: URL
    @State private var hovering = true
    @State private var popped = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ManagedWebView(url: url, reloadToken: UUID())
            HStack(spacing: 2) {
                pill("sidebar.right", label: "Open preview in right panel", tip: "Open in right panel") {
                    NotificationCenter.default.post(name: .fondationOpenInPreviewBrowser, object: url)
                    BrowserPiPPanel.close()
                }
                pill(popped ? "xmark.rectangle" : "macwindow.on.rectangle",
                     label: popped ? "Close popped-out preview" : "Pop preview into separate window",
                     tip: popped ? "Close separate window" : "Pop into separate window") {
                    if popped { BrowserPiPPanel.close() } else { BrowserPiPPanel.popOut(); popped = true }
                }
                pill("xmark", label: "Close floating preview", tip: "Close") { BrowserPiPPanel.close() }
            }
            .padding(3)
            .background(.regularMaterial, in: Capsule())
            .padding(8)
            .opacity(hovering ? 1 : 0)
        }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Floating browser preview")
    }

    private func pill(_ symbol: String, label: String, tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tip)
        .accessibilityLabel(label)
    }
}
#elseif os(iOS)
struct ManagedWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID
    var onTitle: ((String) -> Void)? = nil
    var controller: BrowserController? = nil
    /// Page injoignable : non relayé sur iOS (paramètre gardé pour la même signature que macOS).
    var onError: ((String?) -> Void)? = nil
    func makeUIView(context: Context) -> WKWebView {
        let wv = BrowserWebViews.make()
        wv.navigationDelegate = context.coordinator
        context.coordinator.url = url
        context.coordinator.token = reloadToken
        controller?.webView = wv
        wv.load(URLRequest(url: url))
        return wv
    }
    final class Coordinator: NSObject, WKNavigationDelegate {
        var token: UUID?
        var url: URL?
        var onTitle: ((String) -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let t = webView.title, !t.isEmpty { onTitle?(t) }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onTitle = onTitle
        controller?.webView = uiView
        if context.coordinator.url != url {
            context.coordinator.url = url
            context.coordinator.token = reloadToken
            uiView.load(URLRequest(url: url))
        } else if context.coordinator.token != reloadToken {
            context.coordinator.token = reloadToken
            uiView.reload()
        }
    }
}
#endif

/// Calque de dessin libre posé sur l'aperçu (mode Annotate).
struct AnnotationStrokes: View {
    let strokes: [[CGPoint]]
    var body: some View {
        Canvas { ctx, _ in
            for s in strokes where s.count > 1 {
                var path = Path()
                path.addLines(s)
                ctx.stroke(path, with: .color(.red), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            }
            for s in strokes where s.count == 1 {
                ctx.fill(Path(ellipseIn: CGRect(x: s[0].x - 2, y: s[0].y - 2, width: 4, height: 4)), with: .color(.red))
            }
        }
        .allowsHitTesting(false)
    }
}

public struct BrowserPreviewView: View {
    @Environment(\.colorScheme) private var scheme
    @State private var urlInput = ""
    @State private var history: [URL] = []
    @State private var index = -1
    @State private var reloadToken = UUID()
    @State private var showDeviceToolbar = false
    @State private var preset = "Responsive"
    @State private var rotated = false
    @State private var customSize = CGSize(width: 390, height: 844)
    @State private var annotate = false
    @State private var strokes: [[CGPoint]] = []
    @State private var viewportSize: CGSize = .zero
    @State private var lockAspect = false
    @State private var controller = BrowserController()
    /// T3 "Take control" / "Release control" : le clavier va à la page ou revient à l'app (Shift+Escape pour sortir).
    @State private var pageHasKeyboard = false
    @State private var showFind = false
    @State private var findText = ""
    @State private var findMissed = false
    @State private var toast: String?
    /// Toast de capture T3 : "Screenshot saved" avec Attach to chat, Copy path, Show in Finder.
    @State private var captureSaved: URL?
    @State private var capturePathCopied = false
    /// T3 "Start recording" / "Stop recording" et toast "Recording saved".
    @State private var recorder = BrowserRecorder()
    @State private var recording = false
    @State private var recordingSaved: URL?
    /// Coin bas-gauche : redimensionner la vue (T3 "Resize browser viewport from bottom-left corner").
    @State private var resizeStart: CGSize?
    @State private var zoom: CGFloat = 1
    @State private var recents: [BrowserRecent] = BrowserRecent.load()
    @State private var localServers: [LocalServer] = []
    @State private var loadError: String?
    @State private var showErrorDetails = false
    @FocusState private var urlFocused: Bool
    @FocusState private var findFocused: Bool
    private var onTitle: ((String) -> Void)?

    private static let presets: [(String, CGFloat, CGFloat)] = [
        ("Responsive", 0, 0), ("iPhone 16", 393, 852), ("iPhone 16 Pro Max", 440, 956),
        ("iPad mini", 744, 1133), ("iPad Pro 13", 1032, 1376),
    ]
    private static let customPreset = "Custom"

    private var current: URL? { history.indices.contains(index) ? history[index] : nil }

    public init(initialURL: URL? = nil, showDeviceToolbar: Bool = false, onTitle: ((String) -> Void)? = nil) {
        self.onTitle = onTitle
        _showDeviceToolbar = State(initialValue: showDeviceToolbar)
        if let u = initialURL {
            _history = State(initialValue: [u])
            _index = State(initialValue: 0)
            _urlInput = State(initialValue: u.absoluteString)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            addressBar
            Rectangle().fill(T3.border(scheme).opacity(0.6)).frame(height: 1)
            if showFind { findBar }
            if showDeviceToolbar { deviceToolbar }
            if let url = current {
                GeometryReader { geo in
                    let size = viewport(in: geo.size)
                    ManagedWebView(url: url, reloadToken: reloadToken, onTitle: { t in
                        recents = BrowserRecent.record(url: url, title: t)
                        onTitle?(t)
                    }, controller: controller, onError: { loadError = $0 })
                        .frame(width: size.width, height: size.height)
                        .overlay(alignment: .bottomLeading) { if showDeviceToolbar { resizeHandle } }
                        .overlay { if annotate { annotationLayer } }
                        .overlay { if let loadError { unreachableView(url: url, error: loadError) } }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onAppear { viewportSize = geo.size; applyZoom() }
                        .onChange(of: geo.size) { _, v in viewportSize = v }
                }
            } else {
                emptyState
            }
        }
        .overlay(alignment: .bottom) {
            if let captureSaved {
                captureToast(captureSaved)
            } else if let recordingSaved {
                recordingToast(recordingSaved)
            } else if let toast {
                Text(toast)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(T3.textStrong(scheme))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(T3.composerBg(scheme), in: Capsule())
                    .overlay(Capsule().stroke(T3.border(scheme), lineWidth: 1))
                    .padding(.bottom, 14)
                    .transition(.opacity)
            }
        }
        .background(T3.canvas(scheme), ignoresSafeAreaEdges: [])
        .background {
            // Raccourcis T3 : ⌘= ⌘- ⌘0 (zoom), ⌘L (URL), ⌘R (rafraîchir). Sur Mac ils passent par le routeur
            // de raccourcis (clause when previewFocus) et `fondationPreviewCommand` ; boutons cachés sur iOS.
            #if os(iOS)
            Group {
                Button("Zoom in") { setZoom(zoom + 0.1) }.keyboardShortcut("=", modifiers: .command)
                Button("Zoom in") { setZoom(zoom + 0.1) }.keyboardShortcut("+", modifiers: .command)
                Button("Zoom out") { setZoom(zoom - 0.1) }.keyboardShortcut("-", modifiers: .command)
                Button("Reset zoom") { setZoom(1) }.keyboardShortcut("0", modifiers: .command)
                Button("Focus URL") { urlFocused = true }.keyboardShortcut("l", modifiers: .command)
                Button("Refresh") { if current != nil { reloadToken = UUID() } }.keyboardShortcut("r", modifiers: .command)
                Button("Find on page") { runPreviewCommand("preview.find") }.keyboardShortcut("f", modifiers: .command)
            }
            .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .fondationPreviewCommand)) { n in
            if let cmd = n.object as? String { runPreviewCommand(cmd) }
        }
        .onChange(of: index) { _, _ in applyZoom() }
        // "Mute tab" / "Unmute tab" du menu d'onglet de T3 : coupe le son des médias de la page.
        .onReceive(NotificationCenter.default.publisher(for: .fondationOpenInPreviewBrowser)) { n in
            guard let u = n.object as? URL else { return }
            BrowserPendingURL.value = nil
            urlInput = u.absoluteString
            navigate()
        }
        .onAppear {
            if let u = BrowserPendingURL.value {
                BrowserPendingURL.value = nil
                urlInput = u.absoluteString
                navigate()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fondationBrowserMute)) { n in
            let muted = (n.object as? Bool) ?? false
            controller.webView?.evaluateJavaScript(
                "document.querySelectorAll('audio,video').forEach(function(m){m.muted=\(muted)});window.__fondationMuted=\(muted);",
                completionHandler: nil)
        }
    }

    // MARK: Zoom

    private func runPreviewCommand(_ cmd: String) {
        switch cmd {
        case "preview.refresh": if current != nil { reloadToken = UUID() }
        case "preview.focusUrl": urlFocused = true
        case "preview.zoomIn": setZoom(zoom + 0.1)
        case "preview.zoomOut": setZoom(zoom - 0.1)
        case "preview.resetZoom": setZoom(1)
        case "preview.find": openFind()
        default: break
        }
    }

    private func setZoom(_ z: CGFloat) {
        zoom = max(0.3, min((z * 10).rounded() / 10, 3))
        applyZoom()
    }

    private func applyZoom() {
        controller.webView?.pageZoom = zoom
    }

    // MARK: Barre d'adresse et menu

    private var addressBar: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                barButton("arrow.left", help: "Back", enabled: index > 0) { go(index - 1) }
                barButton("arrow.right", help: "Forward", enabled: index < history.count - 1) { go(index + 1) }
                barButton("arrow.clockwise", help: "Refresh (⌘R)", enabled: current != nil) { reloadToken = UUID() }
            }
            HStack(spacing: 4) {
                TextField("Search or enter URL", text: $urlInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(urlFocused ? T3.textStrong(scheme) : T3.text(scheme).opacity(0.85))
                    .focused($urlFocused)
                    .accessibilityLabel("Search or enter URL")
                    .onSubmit { navigate() }
                    .onKeyPress(.escape) { urlInput = current?.absoluteString ?? ""; urlFocused = false; return .handled }
#if os(macOS)
                    .onExitCommand { urlInput = current?.absoluteString ?? ""; urlFocused = false }
#endif
                if current != nil {
                    barButton("arrow.up.right.square", help: "Open in system browser") { openExternally() }
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(urlFocused ? T3.pill(scheme).opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 7))
            if zoom != 1 {
                Button { setZoom(1) } label: {
                    Text("\(Int((zoom * 100).rounded()))%").font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(T3.textMuted(scheme))
                        .padding(.horizontal, 5).frame(height: 20)
                        .background(T3.pill(scheme), in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .help("Reset zoom (⌘0)")
            }
            #if os(macOS)
            barButton(pageHasKeyboard ? "keyboard.chevron.compact.down" : "keyboard",
                      help: pageHasKeyboard ? "Release control" : "Take control", enabled: current != nil) {
                setPageKeyboard(!pageHasKeyboard)
            }
            .background {
                Button("") { setPageKeyboard(false) }
                    .keyboardShortcut(.escape, modifiers: .shift)
                    .opacity(0).allowsHitTesting(false)
            }
            barButton("pip", help: "Float preview over chat", enabled: current != nil) {
                if let u = current { BrowserPiPPanel.toggle(url: u) }
            }
            #endif
            Menu {
                Button(annotate ? "Cancel annotation" : "Annotate elements, regions, and drawings") {
                    annotate.toggle()
                    if !annotate { strokes = [] }
                }
                .disabled(current == nil)
                Button("Screenshot") { Task { await screenshot() } }
                    .disabled(current == nil)
                Divider()
                Button(recording ? "Stop recording" : "Start recording") { Task { await toggleRecording() } }
                    .disabled(current == nil && !recording)
                Divider()
                Button("Find on page") { openFind() }
                Button("Hard reload") { Task { await hardReload() } }
                Section("Zoom") {
                    Button("Zoom in") { setZoom(zoom + 0.1) }
                    Button("Zoom out") { setZoom(zoom - 0.1) }
                    Button("Reset zoom (\(Int((zoom * 100).rounded()))%)") { setZoom(1) }
                        .disabled(zoom == 1)
                }
                Divider()
                Button(showDeviceToolbar ? "Hide device toolbar" : "Show device toolbar") { showDeviceToolbar.toggle() }
                Divider()
                Button("Clear cookies") { Task { await clearData(cookies: true) } }
                Button("Clear cache") { Task { await clearData(cookies: false) } }
            } label: {
                Image(systemName: "ellipsis").rotationEffect(.degrees(90))
                    .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Preview menu")
            .accessibilityLabel("Preview menu")
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
    }

    private func barButton(_ symbol: String, help: String, enabled: Bool = true, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13))
                .foregroundStyle(active ? T3.working : T3.textMuted(scheme))
                .frame(width: 24, height: 24)
                .background(active ? T3.pill(scheme) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: Recherche dans la page

    private var findBar: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
            TextField("Find on page", text: $findText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($findFocused)
                .accessibilityLabel("Find in page")
                .onSubmit { Task { await find(backwards: false) } }
                .onKeyPress(.escape) { closeFind(); return .handled }
                #if os(macOS)
                // Sur Mac, Échap dans le champ passe par cancelOperation (onKeyPress ne le reçoit pas).
                .onExitCommand { closeFind() }
                #endif
                .onChange(of: findText) { _, _ in findMissed = false }
            if findMissed {
                Text("Not found").font(.system(size: 11.5)).foregroundStyle(T3.removed)
            }
            barButton("chevron.up", help: "Previous match", enabled: !findText.isEmpty) { Task { await find(backwards: true) } }
            barButton("chevron.down", help: "Next match", enabled: !findText.isEmpty) { Task { await find(backwards: false) } }
            barButton("xmark", help: "Close find bar") { closeFind() }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .overlay(alignment: .bottom) { Rectangle().fill(T3.border(scheme).opacity(0.7)).frame(height: 1) }
    }

    private func closeFind() {
        showFind = false
        findText = ""
        findMissed = false
    }

    /// T3 : la recherche a besoin d'une page chargée ("Find on page isn't available for this page").
    private func openFind() {
        guard current != nil, controller.webView != nil, loadError == nil else {
            showToast("Find on page isn't available for this page")
            return
        }
        showFind = true
        findFocused = true
    }

    private func find(backwards: Bool) async {
        guard let wv = controller.webView, !findText.isEmpty else { return }
        let cfg = WKFindConfiguration()
        cfg.backwards = backwards
        cfg.wraps = true
        cfg.caseSensitive = false
        let result = try? await wv.find(findText, configuration: cfg)
        findMissed = !(result?.matchFound ?? false)
    }

    // MARK: Annotation

    private var annotationLayer: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.001)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            if v.translation == .zero || strokes.isEmpty { strokes.append([v.location]) }
                            else { strokes[strokes.count - 1].append(v.location) }
                        }
                )
            AnnotationStrokes(strokes: strokes)
            HStack(spacing: 2) {
                Text("Draw on the preview").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme)).padding(.horizontal, 6)
                barButton("arrow.uturn.backward", help: "Undo stroke", enabled: strokes.contains { !$0.isEmpty }) {
                    while strokes.last?.isEmpty == true { strokes.removeLast() }
                    if !strokes.isEmpty { strokes.removeLast() }
                }
                barButton("trash", help: "Clear drawing", enabled: !strokes.isEmpty) { strokes = [] }
                barButton("camera", help: "Copy annotated screenshot") { Task { await screenshot() } }
                barButton("checkmark", help: "Done") { annotate = false; strokes = [] }
            }
            .padding(4)
            .background(T3.composerBg(scheme), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(T3.border(scheme), lineWidth: 1))
            .padding(.top, 8)
        }
    }

    // MARK: Capture, cookies, cache

    private func showToast(_ text: String) {
        withAnimation { toast = text }
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            withAnimation { if toast == text { toast = nil } }
        }
    }

    /// Dossier des captures : Téléchargements (Mac) ou Documents (iOS). FONDATION_CAPTURE_DIR le remplace (tests).
    static var captureDirectory: URL? {
        if let o = ProcessInfo.processInfo.environment["FONDATION_CAPTURE_DIR"], !o.isEmpty {
            return URL(fileURLWithPath: o, isDirectory: true)
        }
        #if os(macOS)
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        #else
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        #endif
    }

    private func showCaptureToast(_ url: URL) {
        capturePathCopied = false
        withAnimation { captureSaved = url }
        Task {
            try? await Task.sleep(for: .seconds(8))
            withAnimation { if captureSaved == url { captureSaved = nil } }
        }
    }

    private func captureToast(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(T3.added)
                Text("Screenshot saved").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                Spacer(minLength: 8)
                Button { withAnimation { captureSaved = nil } } label: {
                    Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(T3.textMuted(scheme))
                }
                .buttonStyle(.plain).accessibilityLabel("Dismiss")
            }
            Text(url.lastPathComponent).font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 6) {
                Button("Attach to chat") {
                    NotificationCenter.default.post(name: .fondationAddToChat, object: url.path)
                    withAnimation { captureSaved = nil }
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                Button(capturePathCopied ? "Copied!" : "Copy path") {
                    if fondationCopyPathChecked(url.path) { capturePathCopied = true } else { showToast("Unable to copy screenshot path") }
                }
                .controlSize(.small).disabled(capturePathCopied)
                #if os(macOS)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .controlSize(.small)
                #endif
            }
        }
        .padding(12)
        .frame(width: 300)
        .background(T3.composerBg(scheme), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(T3.border(scheme), lineWidth: 1))
        .padding(.bottom, 14)
        .transition(.opacity)
    }

    private func screenshot() async {
        guard let wv = controller.webView else { return }
        guard let shot = try? await wv.takeSnapshot(configuration: nil) else {
            showToast("Screenshot failed")
            return
        }
        let size = wv.bounds.size
        let drawn = strokes.filter { !$0.isEmpty }
        let stamp: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            return f.string(from: Date())
        }()
        let filename = "Fondation Preview \(stamp).png"
        #if os(macOS)
        var image = shot
        if annotate && !drawn.isEmpty {
            let r = ImageRenderer(content: ZStack {
                Image(nsImage: shot).resizable().frame(width: size.width, height: size.height)
                AnnotationStrokes(strokes: drawn)
            }.frame(width: size.width, height: size.height))
            r.scale = NSScreen.main?.backingScaleFactor ?? 2
            if let composed = r.nsImage { image = composed }
        }
        guard let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            showToast("Screenshot failed")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(png, forType: .png)
        let dir = Self.captureDirectory
        if let dir, (try? png.write(to: dir.appendingPathComponent(filename))) != nil {
            showCaptureToast(dir.appendingPathComponent(filename))
        } else {
            showToast("Screenshot copied to clipboard")
        }
        #else
        var image = shot
        if annotate && !drawn.isEmpty {
            let r = ImageRenderer(content: ZStack {
                Image(uiImage: shot).resizable().frame(width: size.width, height: size.height)
                AnnotationStrokes(strokes: drawn)
            }.frame(width: size.width, height: size.height))
            r.scale = wv.traitCollection.displayScale
            if let composed = r.uiImage { image = composed }
        }
        UIPasteboard.general.image = image
        if let png = image.pngData(),
           let dir = Self.captureDirectory,
           (try? png.write(to: dir.appendingPathComponent(filename))) != nil {
            showCaptureToast(dir.appendingPathComponent(filename))
        } else {
            showToast("Screenshot copied to clipboard")
        }
        #endif
    }

    // MARK: Enregistrement

    private func toggleRecording() async {
        if recording {
            recording = false
            if let url = await recorder.stop() {
                withAnimation { recordingSaved = url }
            } else {
                showToast("Unable to save recording")
            }
            return
        }
        guard let dir = Self.captureDirectory else { showToast("Unable to start recording"); return }
        do {
            try recorder.start(webView: controller.webView, to: dir.appendingPathComponent(BrowserRecorder.filename()))
            recording = true
        } catch {
            showToast("Unable to start recording")
        }
    }

    private func recordingToast(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(T3.added)
                Text("Recording saved").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                Spacer(minLength: 8)
                Button { withAnimation { recordingSaved = nil } } label: {
                    Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(T3.textMuted(scheme))
                }
                .buttonStyle(.plain).accessibilityLabel("Dismiss")
            }
            Text(url.lastPathComponent).font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 6) {
                Button("Attach to chat") {
                    NotificationCenter.default.post(name: .fondationAddToChat, object: url.path)
                    withAnimation { recordingSaved = nil }
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                Button("Copy path") {
                    if fondationCopyPathChecked(url.path) { showToast("Copied!") } else { showToast("Unable to copy recording path") }
                }
                .controlSize(.small)
                #if os(macOS)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .controlSize(.small)
                #endif
            }
        }
        .padding(12)
        .frame(width: 300)
        .background(T3.composerBg(scheme), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(T3.border(scheme), lineWidth: 1))
        .padding(.bottom, 14)
        .transition(.opacity)
    }

    /// Poignée du coin bas-gauche : glisser change largeur et hauteur (passe en taille Custom).
    private var resizeHandle: some View {
        Image(systemName: "arrow.down.left.and.arrow.up.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(T3.textMuted(scheme))
            .frame(width: 18, height: 18)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
            .padding(4)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { v in
                    let base = resizeStart ?? effectiveSize
                    if resizeStart == nil { resizeStart = base }
                    // Vers la gauche élargit (coin gauche, vue centrée), vers le bas allonge.
                    customSize = CGSize(width: max(50, min(base.width - v.translation.width * 2, 4000)).rounded(),
                                        height: max(50, min(base.height + v.translation.height, 4000)).rounded())
                    preset = Self.customPreset
                    rotated = false
                }
                .onEnded { _ in resizeStart = nil })
            .help("Resize browser viewport from bottom-left corner")
            .accessibilityLabel("Resize browser viewport from bottom-left corner")
    }

    private func clearData(cookies: Bool) async {
        let types: Set<String> = cookies
            ? [WKWebsiteDataTypeCookies]
            : [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache]
        await WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast)
        reloadToken = UUID()
        showToast(cookies ? "Cookies cleared" : "Cache cleared")
    }

    /// Recharge en ignorant le cache HTTP.
    private func hardReload() async {
        if let wv = controller.webView {
            wv.reloadFromOrigin()
        } else {
            reloadToken = UUID()
        }
    }

    // MARK: Barre d'appareil (W/H éditables, verrouillage du ratio, rotation)

    /// Taille affichée dans les champs W et H.
    private var effectiveSize: CGSize {
        if preset == Self.customPreset { return customSize }
        guard let p = Self.presets.first(where: { $0.0 == preset }), p.1 > 0 else { return viewportSize }
        return rotated ? CGSize(width: p.2, height: p.1) : CGSize(width: p.1, height: p.2)
    }

    private func setDimension(width: Int? = nil, height: Int? = nil) {
        let cur = effectiveSize
        var w = CGFloat(width ?? Int(cur.width))
        var h = CGFloat(height ?? Int(cur.height))
        if lockAspect, cur.width > 0, cur.height > 0 {
            if width != nil { h = (w * cur.height / cur.width).rounded() }
            if height != nil { w = (h * cur.width / cur.height).rounded() }
        }
        customSize = CGSize(width: max(50, min(w, 4000)), height: max(50, min(h, 4000)))
        preset = Self.customPreset
        rotated = false
    }

    private var deviceToolbar: some View {
        let size = effectiveSize
        let responsive = preset == "Responsive"
        return HStack(spacing: 4) {
            Menu {
                ForEach(Self.presets, id: \.0) { item in
                    Button(item.1 == 0 ? item.0 : "\(item.0)  \(Int(item.1))×\(Int(item.2))") { preset = item.0; rotated = false }
                }
            } label: {
                HStack {
                    Text(preset).font(.system(size: 12.5)).foregroundStyle(T3.text(scheme))
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(T3.textMuted(scheme))
                }
                .padding(.horizontal, 8).frame(width: 144, height: 26)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            dimensionField(Int(size.width), help: "Width") { setDimension(width: $0) }
            Text("×").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
            dimensionField(Int(size.height), help: "Height") { setDimension(height: $0) }
            barButton("link", help: lockAspect ? "Unlock aspect ratio" : "Lock aspect ratio", active: lockAspect) {
                lockAspect.toggle()
                // En mode Responsive, figer la taille courante pour que le ratio verrouillé s'applique.
                if lockAspect && responsive && viewportSize.width > 0 {
                    customSize = CGSize(width: viewportSize.width.rounded(), height: viewportSize.height.rounded())
                    preset = Self.customPreset
                }
            }
            barButton("rotate.right", help: "Rotate", enabled: !responsive) {
                if preset == Self.customPreset {
                    customSize = CGSize(width: customSize.height, height: customSize.width)
                } else {
                    rotated.toggle()
                }
            }
            Spacer()
            barButton("xmark", help: "Close device toolbar") { showDeviceToolbar = false }
        }
        .padding(.horizontal, 6)
        .frame(height: 38)
        .overlay(alignment: .bottom) { Rectangle().fill(T3.border(scheme).opacity(0.7)).frame(height: 1) }
    }

    private func dimensionField(_ v: Int, help: String, onCommit: @escaping (Int) -> Void) -> some View {
        DimensionField(value: v, onCommit: onCommit)
            .font(.system(size: 12.5))
            .foregroundStyle(T3.textStrong(scheme))
            .padding(.horizontal, 8)
            .frame(width: 56, height: 26, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.border(scheme), lineWidth: 1))
            .help(help)
    }

    /// Page injoignable (T3 : "This site can’t be reached", Reload, Open in browser, Details).
    private func unreachableView(url: URL, error: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 20)).foregroundStyle(T3.textMuted(scheme))
            Text("This site can’t be reached").font(.system(size: 18, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
            Text("\(url.host ?? url.absoluteString) did not answer.").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
            VStack(alignment: .leading, spacing: 3) {
                Text("Try:").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                Text("•  Checking the connection").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                Text("•  Checking the proxy and the firewall").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
            }
            if showErrorDetails {
                Text(error).font(.system(size: 12, design: .monospaced)).foregroundStyle(T3.textMuted(scheme)).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Button("Reload") { loadError = nil; reloadToken = UUID() }.buttonStyle(.borderedProminent)
                Button("Open in browser") { openExternally() }
                Button("Details") { showErrorDetails.toggle() }
            }
            .controlSize(.regular)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3.canvas(scheme))
    }

    private var localServersSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Image(systemName: "server.rack").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                Text("Local servers").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
            }
            .padding(.horizontal, 8).padding(.bottom, 4)
            ForEach(localServers) { srv in
                Button { urlInput = srv.url; navigate() } label: {
                    HStack(spacing: 8) {
                        Circle().fill(T3.added).frame(width: 6, height: 6).frame(width: 16)
                        Text(srv.name).font(.system(size: 13)).foregroundStyle(T3.text(scheme)).lineLimit(1)
                        Text("localhost:" + String(srv.port)).font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme))
                        Spacer(minLength: 0)
                        Text("Listening").font(.system(size: 11)).foregroundStyle(T3.textDim(scheme))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(srv.label)
            }
            Text("Select a live local server to open it in this browser tab.")
                .font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme)).padding(.horizontal, 8).padding(.top, 4)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        Group {
        if recents.isEmpty && localServers.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "globe").font(.system(size: 18)).foregroundStyle(T3.textMuted(scheme))
                Text("No preview yet").font(.system(size: 14, weight: .medium)).foregroundStyle(T3.textStrong(scheme))
                Text("Type a URL above, or run a dev script. Local servers this thread starts will show up here automatically.")
                    .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if !recents.isEmpty {
                    HStack {
                        Text("Recently used").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                        Spacer()
                        Button("Clear") { BrowserRecent.clear(); recents = [] }
                            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                            .help("Clear history")
                    }
                    .padding(.horizontal, 8).padding(.bottom, 4)
                    }
                    ForEach(recents) { r in recentRow(r) }
                    if !localServers.isEmpty {
                        localServersSection.padding(.top, recents.isEmpty ? 0 : 20)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 16)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
        }
        }
        .task { localServers = await LocalServerScanner.scan() }
    }

    private func recentRow(_ r: BrowserRecent) -> some View {
        HStack(spacing: 8) {
            Button {
                urlInput = r.url
                navigate()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: r.isLocal ? "server.rack" : "globe").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.title.isEmpty ? r.displayHost : r.title).font(.system(size: 13)).foregroundStyle(T3.text(scheme)).lineLimit(1)
                        Text(r.url).font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { recents = BrowserRecent.remove(r.url) } label: {
                Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(T3.textDim(scheme))
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove from history")
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .contextMenu {
            Button("Open") { urlInput = r.url; navigate() }
            Button("Copy link") { fondationCopyToPasteboard(r.url) }
            Divider()
            Button("Remove from history") { recents = BrowserRecent.remove(r.url) }
        }
    }

    private func viewport(in size: CGSize) -> CGSize {
        guard showDeviceToolbar, preset != "Responsive" else { return size }
        let s = effectiveSize
        return CGSize(width: min(s.width, size.width), height: min(s.height, size.height))
    }

    private func go(_ i: Int) {
        guard history.indices.contains(i) else { return }
        index = i
        urlInput = history[i].absoluteString
    }

    private func navigate() {
        var s = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        if !s.contains("://") {
            if s.contains(".") || s.hasPrefix("localhost") || s.first?.isNumber == true {
                s = (s.hasPrefix("localhost") || s.first?.isNumber == true ? "http://" : "https://") + s
            } else {
                s = BrowserSearch.url(for: s)
            }
        }
        guard let u = URL(string: s) else { return }
        recents = BrowserRecent.record(url: u, title: nil)
        history = Array(history.prefix(index + 1)) + [u]
        index = history.count - 1
        urlInput = u.absoluteString
        urlFocused = false
    }

    #if os(macOS)
    /// Donne le clavier à la page (premier répondant) ou le rend à l'app.
    private func setPageKeyboard(_ on: Bool) {
        guard let wv = controller.webView, let win = wv.window else { pageHasKeyboard = false; return }
        if on { win.makeFirstResponder(wv) } else { win.makeFirstResponder(nil) }
        pageHasKeyboard = on && win.firstResponder === wv || (on && (win.firstResponder as? NSView)?.isDescendant(of: wv) == true)
    }
    #endif

    private func openExternally() {
        #if os(macOS)
        if let u = current { NSWorkspace.shared.open(u) }
        #else
        if let u = current { UIApplication.shared.open(u) }
        #endif
    }
}

/// Historique local du navigateur intégré ("Recently used"), le plus récent en tête.
struct BrowserRecent: Codable, Identifiable, Equatable {
    var url: String
    var title: String
    var id: String { url }

    private static let key = "fondation.browser.recent"
    private static let limit = 12

    var displayHost: String { URL(string: url)?.host ?? url }
    var isLocal: Bool {
        let h = URL(string: url)?.host ?? ""
        return h == "localhost" || h == "127.0.0.1" || h == "0.0.0.0" || h.hasSuffix(".local")
    }

    static func load() -> [BrowserRecent] {
        guard let d = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([BrowserRecent].self, from: d)) ?? []
    }

    private static func save(_ list: [BrowserRecent]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: key)
    }

    /// Ajoute ou remonte l'URL ; un titre nil conserve le titre connu.
    @discardableResult
    static func record(url: URL, title: String?) -> [BrowserRecent] {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return load() }
        var list = load()
        let s = url.absoluteString
        let known = list.first { $0.url == s }?.title ?? ""
        list.removeAll { $0.url == s }
        list.insert(BrowserRecent(url: s, title: title ?? known), at: 0)
        list = Array(list.prefix(limit))
        save(list)
        return list
    }

    static func remove(_ url: String) -> [BrowserRecent] {
        let list = load().filter { $0.url != url }
        save(list)
        return list
    }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

/// Champ numérique de la barre d'appareil : édite un brouillon, valide sur Retour ou perte de focus.
private struct DimensionField: View {
    let value: Int
    let onCommit: (Int) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $draft)
            .textFieldStyle(.plain)
            .focused($focused)
            .onAppear { draft = "\(value)" }
            .onChange(of: value) { _, v in if !focused { draft = "\(v)" } }
            .onSubmit { commit() }
            .onChange(of: focused) { _, f in if !f { commit() } }
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
    }

    private func commit() {
        if let n = Int(draft.trimmingCharacters(in: .whitespaces)), n > 0, n != value {
            onCommit(n)
        } else {
            draft = "\(value)"
        }
    }
}

// ── 6. Device (calqué sur DevicePanel de T3 : liste, vue ouverte + rail, feuille Tools) ──

/// Capture de parité : FONDATION_DEVICE_OPEN=<udid|first>, FONDATION_DEVICE_TOOLS=1,
/// FONDATION_DEVICE_MENU=more|textsize, FONDATION_DEVICE_LOG=1.
private enum DeviceDebug {
    static let env = ProcessInfo.processInfo.environment
    static var open: String? { env["FONDATION_DEVICE_OPEN"] }
    static var tools: Bool { env["FONDATION_DEVICE_TOOLS"] == "1" }
    static var log: Bool { env["FONDATION_DEVICE_LOG"] == "1" }
    static var menu: DeviceRailMenu? { env["FONDATION_DEVICE_MENU"].flatMap(DeviceRailMenu.init(rawValue:)) }
}

private enum DeviceRailMenu: String { case more, textsize }

/// Petit bouton bordé T3 (`variant="outline"`), tailles `sm` (28) et `xs` (24).
struct DevOutlineButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    let title: String
    var icon: String? = nil
    var small = false
    var ghost = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: small ? 10 : 11.5, weight: .medium)) }
                Text(title).font(.system(size: small ? 12 : 13.5, weight: .medium))
            }
            .foregroundStyle(T3.textStrong(scheme))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, small ? 8 : 10)
            .frame(height: small ? 24 : 28)
            .background(RoundedRectangle(cornerRadius: 6).fill(ghost ? Color.clear : T3.cardBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(ghost ? Color.clear : T3.cardBorder(scheme), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.5)
    }
}

private struct DevFrameImage: View {
    let data: Data?
    var body: some View {
        #if os(macOS)
        if let d = data, let img = NSImage(data: d) {
            Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        } else {
            Color(white: 0.08)
        }
        #else
        if let d = data, let img = UIImage(data: d) {
            Image(uiImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        } else {
            Color(white: 0.08)
        }
        #endif
    }
}

public struct DeviceSurfaceView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    public var onClose: (() -> Void)?
    @State private var error: String?
    @State private var busy: Set<String> = []
    @State private var starting: [String] = []
    @State private var warningDismissed: String?
    @State private var showDetails = false
    @State private var retrying = false
    @State private var didApplyDebug = false
    @State private var toolchain: DeviceToolchainStatus?
    @State private var installing = false
    /// Assistant T3 "Set up devices" : affiché tant qu'il n'a pas été terminé (FONDATION_DEVICE_SETUP=1 le force).
    @State private var showSetup = !UserDefaults.standard.bool(forKey: "pref.devices.setupDone")
        || ProcessInfo.processInfo.environment["FONDATION_DEVICE_SETUP"] == "1"

    public init(store: FondationStoreViewModel, onClose: (() -> Void)? = nil) {
        self.store = store
        self.onClose = onClose
    }

    private var running: [DeviceInfo] { store.devices.filter { $0.state == "Booted" } }
    private var openDevice: DeviceInfo? { store.openDeviceId.flatMap { id in store.devices.first { $0.id == id } } }

    public var body: some View {
        VStack(spacing: 0) {
            banners
            if showSetup && store.openDeviceId == nil {
                DeviceSetupView(store: store) { showSetup = false }
            } else if let dev = openDevice, dev.state == "Booted" {
                DeviceOpenView(store: store, device: dev, onClose: {
                    store.openDeviceId = nil
                    onClose?()
                }, onPowerOff: {
                    Task { await stop([dev]) }
                })
                .id(dev.id)
            } else if let id = store.openDeviceId {
                openingStage(id)
            } else {
                list
            }
        }
        .task {
            await store.refreshDevices()
            applyDebug()
            toolchain = await store.deviceToolchain()
            // Suit le dernier `device_open` d'un agent (T3 montre l'appareil dans le panneau).
            var seen = await store.deviceFocus()?.at ?? 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if let f = await store.deviceFocus(), f.at > seen {
                    seen = f.at
                    await store.refreshDevices()
                    showSetup = false
                    store.openDeviceId = f.deviceId
                }
            }
        }
    }

    // ── Bandeaux (avertissement de découverte, erreur, démarrage en cours) ──

    @ViewBuilder private var banners: some View {
        if let t = toolchain, !t.input {
            HStack(spacing: 8) {
                Image(systemName: "hand.tap").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
                Text(t.agentDevice.reason ?? "Device input needs agent-device.")
                    .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme)).lineLimit(2)
                Spacer(minLength: 8)
                Button(installing ? "Installing device tools…" : "Install") {
                    installing = true
                    Task {
                        if let e = await store.installDeviceToolchain() { error = e }
                        toolchain = await store.deviceToolchain()
                        installing = false
                    }
                }
                .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.text(scheme))
                .disabled(installing)
                .help("Install agent-device \(t.agentDevice.version ?? "") with npm, as T3 Code does")
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .overlay(alignment: .bottom) { Rectangle().fill(T3.border(scheme)).frame(height: 1) }
        }
        if let w = store.deviceDiscoveryWarning, w != warningDismissed {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(FondationPalette.amber)
                    .padding(.top, 1)
                Text("Device discovery on This machine reported a warning.")
                    .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                Spacer(minLength: 8)
                Button(retrying ? "Retrying…" : "Retry") {
                    retrying = true
                    Task { await store.refreshDevices(); retrying = false }
                }
                .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.text(scheme))
                .disabled(retrying)
                .help("Retry device discovery on This machine")
                Button("Details") { showDetails.toggle() }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.text(scheme))
                    .help("Details for This machine")
                Button { warningDismissed = w; showDetails = false } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                }
                .buttonStyle(.plain).help("Dismiss device warning for This machine")
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .overlay(alignment: .bottom) { Rectangle().fill(T3.border(scheme)).frame(height: 1) }
            if showDetails {
                ScrollView {
                    Text(w).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(T3.textMuted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 128)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(T3.cardBg(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(T3.cardBorder(scheme), lineWidth: 1))
                .padding(8)
            }
        }
        if !starting.isEmpty {
            Text("Starting \(starting.joined(separator: ", "))… This can take a minute.")
                .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .overlay(alignment: .bottom) { Rectangle().fill(T3.border(scheme)).frame(height: 1) }
        }
        if let e = error {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle").font(.system(size: 11)).padding(.top, 1)
                Text(e).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                Button { error = nil } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .medium)) }
                    .buttonStyle(.plain).help("Dismiss device error")
            }
            .foregroundStyle(T3.removed)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(T3.removed.opacity(0.05))
            .overlay(alignment: .bottom) { Rectangle().fill(T3.border(scheme)).frame(height: 1) }
        }
    }

    // ── Liste "iOS Simulators" ──

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if store.devices.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "iphone").font(.system(size: 20)).opacity(0.6)
                        Text("No simulators or emulators were found on this environment.")
                            .font(.system(size: 13)).multilineTextAlignment(.center)
                    }
                    .foregroundStyle(T3.textMuted(scheme))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)
                } else {
                    if !running.isEmpty {
                        DeviceWallView(store: store, devices: running) { store.openDeviceId = $0.id }
                            .padding(.top, 24)
                    }
                    HStack {
                        Label("iOS Simulators", systemImage: "iphone")
                            .font(.system(size: 14))
                            .foregroundStyle(T3.text(scheme))
                        Spacer()
                        // T3 "Device host": the machine whose simulators are listed.
                        Label("This machine", systemImage: "desktopcomputer")
                            .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                            .help("Device host")
                            .accessibilityLabel("Device host")
                            .accessibilityValue("This machine")
                    }
                    .padding(.top, running.isEmpty ? 33 : 8)
                    VStack(spacing: 0) {
                        ForEach(Array(store.devices.enumerated()), id: \.element.id) { i, dev in
                            if i > 0 { Rectangle().fill(T3.divider(scheme)).frame(height: 1) }
                            row(dev)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(T3.divider(scheme), lineWidth: 1))
                }
                HStack(spacing: 8) {
                    DevOutlineButton(title: "Refresh devices") { Task { await store.refreshDevices() } }
                    DevOutlineButton(title: "Set up devices", ghost: true) { showSetup = true }
                    if !running.isEmpty {
                        DevOutlineButton(title: "Stop all devices") { Task { await stop(running) } }
                            .disabled(running.allSatisfy { busy.contains($0.id) })
                    }
                }
                .frame(maxWidth: .infinity, alignment: store.devices.isEmpty ? .center : .leading)
            }
            .padding(.horizontal, 26)
        }
    }

    private func row(_ dev: DeviceInfo) -> some View {
        let booted = dev.state == "Booted"
        let isBusy = busy.contains(dev.id)
        return HStack(spacing: 12) {
            Image(systemName: "iphone").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                .frame(width: 30, height: 30)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.cardBorder(scheme), lineWidth: 1))
            VStack(alignment: .leading, spacing: 2) {
                Text(dev.name).font(.system(size: 14)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                Text("This machine · \(dev.runtime) · \(booted ? "Running" : "Stopped")")
                    .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
            }
            Spacer()
            if booted {
                Button { Task { await stop([dev]) } } label: {
                    Group {
                        if isBusy { ProgressView().controlSize(.mini) } else { Image(systemName: "square").font(.system(size: 11)) }
                    }
                    .foregroundStyle(T3.text(scheme))
                    .frame(width: 28, height: 28)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.cardBorder(scheme), lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .help("Stop")
                .accessibilityLabel("Stop \(dev.name)")
            }
            DevOutlineButton(title: booted ? "Open" : "Start", icon: booted ? "arrow.up.right" : "play") {
                if booted { store.openDeviceId = dev.id } else { Task { await start(dev) } }
            }
            .disabled(isBusy)
            .accessibilityLabel("\(booted ? "Open" : "Start") \(dev.name)")
        }
        .padding(.horizontal, 14)
        .frame(height: 60)
    }

    private func openingStage(_ id: String) -> some View {
        let dev = store.devices.first { $0.id == id }
        return VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(dev?.name ?? "Devices").font(.system(size: 14, weight: .medium)).foregroundStyle(T3.textStrong(scheme))
            if let dev { Text("This machine · \(dev.runtime)").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme)) }
            Text(dev == nil ? "Finding devices…" : (dev?.state == "Booted" ? "Opening device…" : "Starting device…"))
                .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
            DevOutlineButton(title: "Back to devices", small: true, ghost: true) { store.openDeviceId = nil }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // ── Actions ──

    private func start(_ dev: DeviceInfo) async {
        busy.insert(dev.id); starting.append(dev.name)
        store.openDeviceId = dev.id
        let err = await store.bootDevice(dev.id)
        busy.remove(dev.id); starting.removeAll { $0 == dev.name }
        if let err { error = err; store.openDeviceId = nil }
    }

    private func stop(_ devs: [DeviceInfo]) async {
        for d in devs { busy.insert(d.id) }
        for d in devs {
            if let err = await store.shutdownDevice(d.id) { error = err }
            busy.remove(d.id)
        }
    }

    private func applyDebug() {
        guard !didApplyDebug else { return }
        didApplyDebug = true
        guard let o = DeviceDebug.open else { return }
        store.openDeviceId = o == "first" ? (running.first ?? store.devices.first)?.id : o
    }
}

// ── 6a. Appareil ouvert : écran + rail de contrôles (+ feuille Tools) ──

private struct DeviceOpenView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let device: DeviceInfo
    let onClose: () -> Void
    let onPowerOff: () -> Void
    /// Dernière frame JPEG, décodée hors du thread principal (repli quand la vidéo ne tourne pas).
    @State private var frame: DevicePlatformImage?
    /// Flux H.264 du simulateur (iOS) : remplace les frames JPEG dès qu'il est en direct.
    @State private var video: DeviceVideoStream?
    @State private var toolsOpen = DeviceDebug.tools
    @State private var menu: DeviceRailMenu? = DeviceDebug.menu
    @State private var screenshotPending = false
    @State private var actionError: String?
    @State private var savedTo: URL?
    @State private var inputReady = false
    @State private var rotated = false
    /// First frame request answered: "Connecting video…" before, "Waiting for device video…" after.
    @State private var videoAnswered = false

    private var settings: DeviceSettings? { store.deviceDetails[device.id]?.settings }

    var body: some View {
        VStack(spacing: 0) {
            if DeviceWall.live(store.devices).count > 1 {
                DeviceJumpBar(store: store, current: device) { store.openDeviceId = nil }
            }
            screenAndRail
        }
    }

    private var screenAndRail: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 700
            HStack(spacing: 0) {
                ZStack(alignment: .trailing) {
                    stream
                    if menu != nil {
                        Color.black.opacity(0.001).onTapGesture { menu = nil }
                    }
                    rail.padding(.trailing, 8)
                    if toolsOpen && !wide {
                        tools.frame(width: min(288, geo.size.width)).shadow(color: .black.opacity(0.4), radius: 12)
                            .zIndex(3)
                    }
                }
                if toolsOpen && wide { tools.frame(width: 288) }
            }
        }
        .task(id: device.id) {
            await store.refreshDeviceDetail(device.id)
            await store.refreshDeviceEvents(device.id)
            inputReady = await store.deviceToolchain()?.input ?? false
            await streamScreen()
        }
    }

    private var videoLive: Bool { video?.state == .live }
    private var hasPicture: Bool { frame != nil || videoLive }

    /// Vidéo d'abord (simulateurs iOS) ; tant qu'elle n'est pas en direct, les frames JPEG
    /// long-pollées donnent une image, puis s'arrêtent dès que la vidéo tourne.
    private func streamScreen() async {
        let live: DeviceVideoStream? = device.platform == "android" ? nil : store.deviceVideoStream(device.id)
        video?.stop()
        video = live
        live?.start()
        defer { live?.stop() }
        var tag: String?
        while !Task.isCancelled {
            if live?.state == .live {
                videoAnswered = true
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }
            let wait = live?.state == .connecting ? 400 : 1500
            switch await store.fetchDeviceFrame(device.id, since: tag, waitMs: wait) {
            case .frame(let d, let t):
                let decoded = await Task.detached(priority: .userInitiated) { DeviceFrameDecoder.decode(d) }.value
                if let decoded {
                    var tx = Transaction(); tx.disablesAnimations = true
                    withTransaction(tx) { frame = decoded }
                    tag = t
                }
                videoAnswered = true
            case .unchanged: videoAnswered = true
            case .failed: videoAnswered = true; try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }

    private func input(_ body: [String: Any]) {
        Task {
            if let e = await store.deviceInput(device.id, body) { actionError = e } else { actionError = nil }
        }
    }

    // Écran ("Flat view") : capture simctl rafraîchie en continu.
    private var stream: some View {
        VStack(spacing: 0) {
            if let e = actionError {
                Text(e).font(.system(size: 12)).foregroundStyle(T3.removed)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .onTapGesture { actionError = nil }
            }
            if let url = savedTo {
                Text("Saved \(url.lastPathComponent)").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
            }
            ZStack {
                if hasPicture {
                    VStack(spacing: 10) {
                        DeviceTouchScreen(image: frame, live: video, cornerRadius: 22) { body in
                            if inputReady { input(body) } else { actionError = "Device input needs agent-device. Install it from the Devices list." }
                        }
                        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                        if inputReady { DeviceTypeBar { input($0) }.frame(maxWidth: 320) }
                    }
                } else {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(videoAnswered ? "Waiting for device video…" : "Connecting video…").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, 16)
            .padding(.leading, 16)
            .padding(.trailing, 72)
        }
        .accessibilityLabel("\(device.name), This machine · \(device.runtime)")
    }

    // ── Rail (aside "Device controls", pilule à droite) ──

    private var rail: some View {
        VStack(spacing: 4) {
            railButton("house", label: "Home", description: inputReady ? nil : "Home needs agent-device for device input.", disabled: !inputReady) {
                input(["type": "key", "key": "home"])
            }
            railButton("arrow.counterclockwise", label: "Rotate device", description: inputReady ? nil : "Rotation needs agent-device for device input.", disabled: !inputReady) {
                rotated.toggle()
                input(["type": "key", "key": rotated ? "rotateLeft" : "portrait"])
            }
            railSeparator
            let dark = settings?.appearance == "dark"
            railButton(dark ? "sun.max" : "moon", label: dark ? "Switch device to light mode" : "Switch device to dark mode",
                       disabled: settings?.appearance == nil) {
                act(["type": "setAppearance", "value": dark ? "light" : "dark"])
            }
            railButton("textformat", label: "Device text size", disabled: settings?.textSize == nil, pressed: menu == .textsize) {
                menu = menu == .textsize ? nil : .textsize
            }
            .overlay(alignment: .topTrailing) {
                if menu == .textsize { textSizeMenu.fixedSize().offset(x: -44) }
            }
            railButton("wrench.adjustable", label: "Device tools", pressed: toolsOpen) { toolsOpen.toggle() }
            railButton("camera", label: screenshotPending ? "Capturing screenshot" : "Save screenshot",
                       disabled: !hasPicture || screenshotPending) { saveScreenshot() }
            railButton("ellipsis", label: "More device actions", pressed: menu == .more) {
                menu = menu == .more ? nil : .more
            }
            .overlay(alignment: .bottomTrailing) {
                if menu == .more { moreMenu.fixedSize().offset(x: -44) }
            }
            railSeparator
            railButton("cube", label: "3D view", description: "3D requires the H.264 stream", disabled: true) {}
            railButton("rectangle", label: "Flat view", disabled: !hasPicture, pressed: true) {}
        }
        .padding(8)
        .background(Capsule().fill(T3.canvas(scheme).opacity(0.8)))
        .overlay(Capsule().stroke(T3.border(scheme).opacity(0.5), lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
        .zIndex(2)
    }

    private var railSeparator: some View {
        Rectangle().fill(T3.border(scheme).opacity(0.7)).frame(width: 20, height: 1).padding(.vertical, 4)
    }

    private func railButton(_ icon: String, label: String, description: String? = nil, disabled: Bool = false,
                            pressed: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(T3.text(scheme))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(pressed ? T3.pill(scheme) : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .help(disabled ? (description ?? label) : label)
        .accessibilityLabel(label)
    }

    // ── Menus du rail (rendus dans la fenêtre, à gauche du rail comme `side="left"`) ──

    private func menuPanel<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 8).fill(T3.cardBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(T3.cardBorder(scheme), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }

    private func menuItem(_ title: String, icon: String? = nil, checked: Bool = false, destructive: Bool = false,
                          action: @escaping () -> Void) -> some View {
        Button {
            menu = nil
            action()
        } label: {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon).font(.system(size: 12)).frame(width: 16) }
                Text(title).font(.system(size: 13))
                Spacer(minLength: 16)
                if checked { Image(systemName: "checkmark").font(.system(size: 10.5, weight: .semibold)) }
            }
            .foregroundStyle(destructive ? T3.removed : T3.text(scheme))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(DevMenuRowStyle())
    }

    private var textSizeMenu: some View {
        menuPanel {
            ForEach([("small", "Small"), ("default", "Default"), ("large", "Large"), ("extra-large", "Extra large")], id: \.0) { v, t in
                menuItem(t, checked: settings?.textSize == v) { act(["type": "setTextSize", "value": v]) }
            }
        }
        .frame(minWidth: 160)
    }

    private var moreMenu: some View {
        menuPanel {
            menuItem("Float device over chat", icon: "pip") {
                store.floatingDeviceId = device.id
                store.openDeviceId = nil
            }
            menuItem("Close device panel", icon: "xmark") { onClose() }
            Rectangle().fill(T3.border(scheme)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, -4)
            menuItem("Power off device", icon: "power", destructive: true) { onPowerOff() }
        }
    }

    // ── Feuille Tools ──

    private var tools: some View {
        DeviceToolsSheet(store: store, device: device, onClose: { toolsOpen = false }, act: { a in
            await actAsync(a)
        })
        .background(T3.canvas(scheme))
        .overlay(alignment: .leading) { Rectangle().fill(T3.border(scheme)).frame(width: 1) }
    }

    private func act(_ a: [String: Any]) {
        Task { _ = await actAsync(a) }
    }

    private func actAsync(_ a: [String: Any]) async -> Bool {
        let err = await store.deviceAction(device.id, a)
        actionError = err
        return err == nil
    }

    private func saveScreenshot() {
        screenshotPending = true
        Task {
            let shot = await store.captureDeviceScreenshot(device.id, name: device.name)
            if let url = shot.url {
                savedTo = url
                actionError = nil
            } else if let status = shot.status {
                actionError = "Screenshot capture failed (\(status)). Try again."
            } else {
                actionError = "Screenshot capture failed. Try again."
            }
            screenshotPending = false
        }
    }
}

private extension View {
    func devMenuStyle() -> some View {
        self.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }
}

private struct DevMenuRowStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 5).fill(configuration.isPressed ? T3.pill(scheme) : Color.clear))
    }
}

// ── 6b. Feuille "Tools" (App, Simulator, Accessibility, Location, Permissions, Push, Event log) ──

private struct DeviceToolsSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let device: DeviceInfo
    let onClose: () -> Void
    let act: @MainActor ([String: Any]) async -> Bool
    @State private var pending = false
    @State private var url = ""
    @State private var bundle = ""
    @State private var lat = ""
    @State private var lon = ""
    @State private var permApp = ""
    @State private var permission = "camera"
    @State private var alert = ""
    @State private var logOpen = DeviceDebug.log

    private var detail: DeviceDetail? { store.deviceDetails[device.id] }
    private var settings: DeviceSettings? { detail?.settings }
    private var foreground: String? { detail?.foregroundApp }

    private static let textSizes = [("small", "Small"), ("default", "Default"), ("large", "Large"), ("extra-large", "Extra large")]
    private static let permissions = [("camera", "Camera"), ("microphone", "Microphone"), ("photos", "Photos"), ("contacts", "Contacts"),
                                      ("calendar", "Calendar"), ("reminders", "Reminders"), ("location", "Location"),
                                      ("notifications", "Notifications"), ("motion", "Motion"), ("media-library", "Media library"),
                                      ("faceid", "Face ID")]
    private static let presets: [(String, Double, Double)] = [("San Francisco", 37.7749, -122.4194), ("New York", 40.7128, -74.006),
                                                               ("London", 51.5074, -0.1278), ("Stockholm", 59.3293, 18.0686),
                                                               ("Tokyo", 35.6762, 139.6503)]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Tools").font(.system(size: 13, weight: .medium)).foregroundStyle(T3.textStrong(scheme))
                if pending { ProgressView().controlSize(.mini) }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Close tools")
            }
            .padding(.horizontal, 12).frame(height: 36)
            .overlay(alignment: .bottom) { divider }
            ScrollView {
                VStack(spacing: 0) {
                    if detail == nil {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.mini)
                            Text("Reading device settings…").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }
                    appSection
                    simulatorSection
                    section("Accessibility") { toggleRow("Overlay element frames", nil) { _ in } }
                    locationSection
                    permissionsSection
                    pushSection
                    eventLog
                }
            }
        }
        .task(id: device.id) {
            while !Task.isCancelled {
                await store.refreshDeviceEvents(device.id)
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var divider: some View { Rectangle().fill(T3.border(scheme)).frame(height: 1) }

    private func run(_ a: [String: Any]) async -> Bool {
        pending = true
        let ok = await act(a)
        pending = false
        return ok
    }

    // ── Briques (section `ct`, ligne `lt`, interrupteur `ut`, sélecteur `dt`, formulaire `ft`) ──

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .overlay(alignment: .bottom) { divider }
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 12) {
            Text(label).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme)).fixedSize()
            Spacer(minLength: 0)
            content()
        }
        .frame(minHeight: 28)
    }

    private func toggleRow(_ label: String, _ value: Bool?, _ onChange: @escaping (Bool) -> Void) -> some View {
        row(label) {
            Toggle(label, isOn: Binding(get: { value ?? false }, set: { onChange($0) }))
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                .disabled(value == nil || pending)
        }
    }

    private func select(_ options: [(String, String)], value: String?, placeholder: String = "Unknown", width: CGFloat = 160,
                        disabled: Bool = false, onChange: @escaping (String) -> Void) -> some View {
        let label = options.first { $0.0 == value }?.1
        return Menu {
            ForEach(options, id: \.0) { v, t in
                Button { if v != value { onChange(v) } } label: {
                    if v == value { Label(t, systemImage: "checkmark") } else { Text(t) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(label ?? placeholder).font(.system(size: 12))
                    .foregroundStyle(label == nil ? T3.textMuted(scheme) : T3.text(scheme)).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8.5, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
            }
            .padding(.horizontal, 8).frame(width: width, height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(T3.cardBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.cardBorder(scheme), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .devMenuStyle()
        .fixedSize()
        .disabled(disabled || pending)
        .opacity(disabled ? 0.5 : 1)
    }

    private func segmented(_ options: [(String, String)], value: String?, disabled: Bool, onChange: @escaping (String) -> Void) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.element.0) { i, opt in
                if i > 0 { Rectangle().fill(T3.cardBorder(scheme)).frame(width: 1) }
                Button { if opt.0 != value { onChange(opt.0) } } label: {
                    Text(opt.1).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(opt.0 == value ? T3.textStrong(scheme) : T3.textMuted(scheme))
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(opt.0 == value ? T3.pill(scheme) : Color.clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .fixedSize()
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.cardBorder(scheme), lineWidth: 1))
        .disabled(disabled || pending)
        .opacity(disabled ? 0.5 : 1)
    }

    private func field(_ placeholder: String, text: Binding<String>, disabled: Bool = false) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(T3.text(scheme))
            .padding(.horizontal, 8).frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(T3.cardBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.cardBorder(scheme), lineWidth: 1))
            .disabled(disabled)
            .opacity(disabled ? 0.5 : 1)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            #endif
    }

    private func form(_ placeholder: String, text: Binding<String>, action: String, disabled: Bool = false,
                      submit: @escaping (String) async -> Bool) -> some View {
        let go = {
            let v = text.wrappedValue.trimmingCharacters(in: .whitespaces)
            guard !v.isEmpty else { return }
            Task { if await submit(v) { text.wrappedValue = "" } }
        }
        return HStack(spacing: 6) {
            field(placeholder, text: text, disabled: disabled).onSubmit(go)
            DevOutlineButton(title: action, small: true, action: go)
                .disabled(disabled || pending || text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    // ── Sections ──

    private var appSection: some View {
        section("App") {
            row("Foreground") {
                Text(foreground ?? "-").font(.system(size: 12, design: .monospaced)).foregroundStyle(T3.text(scheme))
                    .lineLimit(1).truncationMode(.middle)
            }
            if let fg = foreground {
                HStack(spacing: 6) {
                    DevOutlineButton(title: "Terminate", small: true) { Task { _ = await run(["type": "terminateApp", "appId": fg]) } }
                    DevOutlineButton(title: "Relaunch", small: true) {
                        Task { _ = await run(["type": "launchApp", "appId": fg, "relaunch": true]) }
                    }
                }
                .disabled(pending)
            }
            form("https://… or myapp://", text: $url, action: "Open") { await run(["type": "openUrl", "url": $0]) }
            form("Bundle ID to launch", text: $bundle, action: "Launch") { await run(["type": "launchApp", "appId": $0]) }
        }
    }

    private var simulatorSection: some View {
        section("Simulator") {
            row("Appearance") {
                segmented([("light", "Light"), ("dark", "Dark")], value: settings?.appearance, disabled: settings?.appearance == nil) { v in
                    Task { _ = await run(["type": "setAppearance", "value": v]) }
                }
            }
            row("Text size") {
                select(Self.textSizes, value: settings?.textSize, disabled: settings?.textSize == nil) { v in
                    Task { _ = await run(["type": "setTextSize", "value": v]) }
                }
            }
            row("Liquid Glass") {
                segmented([("clear", "Clear"), ("tinted", "Tinted")], value: nil, disabled: true) { _ in }
            }
            row("Color filter") {
                select([("none", "None"), ("grayscale", "Grayscale"), ("red-green", "Red / green (protanopia)"),
                        ("green-red", "Green / red (deuteranopia)"), ("blue-yellow", "Blue / yellow (tritanopia)")],
                       value: nil, disabled: true) { _ in }
            }
            toggleRow("Reduce Motion", settings?.reduceMotion) { v in
                Task { _ = await run(["type": "setToggle", "setting": "reduceMotion", "value": v]) }
            }
            toggleRow("Increase Contrast", settings?.increaseContrast) { v in
                Task { _ = await run(["type": "setToggle", "setting": "increaseContrast", "value": v]) }
            }
            toggleRow("Reduce Transparency", nil) { _ in }
            toggleRow("Show Borders", nil) { _ in }
            toggleRow("VoiceOver", nil) { _ in }
        }
    }

    private var locationSection: some View {
        let la = Double(lat.trimmingCharacters(in: .whitespaces))
        let lo = Double(lon.trimmingCharacters(in: .whitespaces))
        let valid = la.map { abs($0) <= 90 } == true && lo.map { abs($0) <= 180 } == true
        return section("Location") {
            HStack(spacing: 6) {
                field("Latitude", text: $lat)
                field("Longitude", text: $lon)
            }
            HStack(spacing: 6) {
                select(Self.presets.enumerated().map { (String($0.offset), $0.element.0) }, value: nil, placeholder: "Preset…", width: 128) { v in
                    guard let i = Int(v) else { return }
                    let p = Self.presets[i]
                    lat = String(p.1); lon = String(p.2)
                    Task { _ = await run(["type": "setLocation", "latitude": p.1, "longitude": p.2]) }
                }
                DevOutlineButton(title: "Set", small: true) {
                    guard let la, let lo else { return }
                    Task { _ = await run(["type": "setLocation", "latitude": la, "longitude": lo]) }
                }
                .disabled(!valid || pending)
                DevOutlineButton(title: "Clear", small: true, ghost: true) {
                    lat = ""; lon = ""
                    Task { _ = await run(["type": "clearLocation"]) }
                }
                .disabled(pending)
            }
        }
    }

    private var permissionsSection: some View {
        let app = permApp.trimmingCharacters(in: .whitespaces).isEmpty ? (foreground ?? "") : permApp.trimmingCharacters(in: .whitespaces)
        let decide = { (d: String) in
            Task { _ = await run(["type": "setPermission", "appId": app, "permission": permission, "decision": d]) }
        }
        return section("Permissions") {
            field(foreground ?? "App ID", text: $permApp)
            HStack(spacing: 6) {
                select(Self.permissions, value: permission, width: 104) { permission = $0 }
                DevOutlineButton(title: "Grant", small: true) { decide("grant") }.disabled(app.isEmpty || pending)
                DevOutlineButton(title: "Revoke", small: true) { decide("revoke") }.disabled(app.isEmpty || pending)
                DevOutlineButton(title: "Reset", small: true, ghost: true) { decide("reset") }.disabled(app.isEmpty || pending)
            }
        }
    }

    private var pushSection: some View {
        section("Push notification") {
            form("Alert text", text: $alert, action: "Send", disabled: foreground == nil) { text in
                guard let fg = foreground else { return false }
                return await run(["type": "sendPush", "appId": fg, "payload": text])
            }
            if foreground == nil {
                Text("Open an app first.").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
            }
        }
    }

    private var eventLog: some View {
        VStack(spacing: 0) {
            Button { logOpen.toggle() } label: {
                HStack(spacing: 6) {
                    Text("Event log").font(.system(size: 12, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
                        .rotationEffect(.degrees(logOpen ? 180 : 0))
                }
                .foregroundStyle(T3.textMuted(scheme))
                .padding(.horizontal, 12).padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay(alignment: .bottom) { divider }
            if logOpen {
                let events = store.deviceEvents[device.id] ?? []
                VStack(alignment: .leading, spacing: 2) {
                    if events.isEmpty {
                        Text("No events yet.").foregroundStyle(T3.textMuted(scheme))
                    } else {
                        ForEach(events.reversed()) { e in
                            HStack(spacing: 8) {
                                Text(Self.clock(e.tsMs)).foregroundStyle(T3.textMuted(scheme))
                                Text(e.summary).foregroundStyle(e.ok ? T3.text(scheme) : T3.removed).lineLimit(1)
                            }
                        }
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
    }

    private static func clock(_ ms: UInt64) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
}

// ── 6c. Mini-fenêtre flottante de l'appareil ("Float device over chat", coin bas droit du chat) ──

public struct FloatingDeviceView: View {
    @Bindable public var store: FondationStoreViewModel
    public let deviceId: String
    @State private var frame: Data?

    public init(store: FondationStoreViewModel, deviceId: String) {
        self.store = store
        self.deviceId = deviceId
    }

    public var body: some View {
        ZStack(alignment: .topTrailing) {
            DevFrameImage(data: frame)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture(count: 2) { returnToPanel() }

            Button { store.floatingDeviceId = nil } label: {
                Circle().stroke(Color.black.opacity(0.55), lineWidth: 1.2)
                    .background(Circle().fill(Color.white.opacity(0.85)))
                    .frame(width: 12, height: 12)
            }
            .buttonStyle(.plain)
            .padding(5)
            .help("Close device preview")
        }
        .frame(width: 220, height: 320)
        .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
        .contextMenu {
            Button("Return device to the panel") { returnToPanel() }
            Button("Close device preview") { store.floatingDeviceId = nil }
        }
        .task(id: deviceId) {
            while !Task.isCancelled {
                if let d = await store.fetchDeviceScreenshot(deviceId) { frame = d }
                try? await Task.sleep(for: .milliseconds(900))
            }
        }
    }

    /// Renvoie l'appareil dans le panneau Device (vue ouverte avec le rail).
    private func returnToPanel() {
        store.openDeviceId = deviceId
        store.floatingDeviceId = nil
    }
}

// ── 7. Independent Side Chat Surface ──

public struct SideChatView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    public var onClose: () -> Void
    public var onAddToChat: ((String) -> Void)?
    /// "Open in main view" de T3 : ouvre le side chat comme fil principal.
    public var onOpenInMainView: ((ThreadSummary) -> Void)?
    @State private var sidePrompt = ""
    @State private var confirmDelete = false
    @State private var attachments: [AssetRef] = []
    @State private var pickingFile = false
    @State private var uploading = false

    public init(store: FondationStoreViewModel, onClose: @escaping () -> Void = {}, onAddToChat: ((String) -> Void)? = nil,
                onOpenInMainView: ((ThreadSummary) -> Void)? = nil) {
        self.store = store
        self.onClose = onClose
        self.onAddToChat = onAddToChat
        self.onOpenInMainView = onOpenInMainView
    }

    private var sideThread: ThreadSummary? { store.sideChatPage?.thread }
    private var hasMessages: Bool { !(store.sideChatPage?.items.isEmpty ?? true) }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(sideThread?.title ?? "Side chat")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3.textStrong(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    if let t = sideThread { onAddToChat?("@side-chat:\(t.id) ") }
                } label: {
                    Text("Add to chat").font(.system(size: 12, weight: .medium))
                        .foregroundStyle(T3.text(scheme))
                        .padding(.horizontal, 8).frame(height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasMessages || onAddToChat == nil)
                .opacity(hasMessages && onAddToChat != nil ? 1 : 0.5)
                .help(hasMessages ? "Adds this side chat to the main thread's next message." : "Available after the first message.")
                if let open = onOpenInMainView {
                    headerIcon("arrow.up.left.and.arrow.down.right", help: "Open in main view") {
                        if let t = sideThread { open(t) }
                    }
                    .disabled(sideThread == nil)
                }
                headerIcon("trash", help: "Delete side chat") { confirmDelete = true }
                    .disabled(sideThread == nil)
                headerIcon("xmark", help: "Close side chat", action: onClose)
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .frame(height: 36)
            Rectangle().fill(T3.border(scheme)).frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let parent = store.selectedThread {
                        HStack(spacing: 8) {
                            Rectangle().fill(T3.divider(scheme)).frame(height: 1)
                            Label("Context from \(parent.title)", systemImage: "bubble.left.and.bubble.right")
                                .font(.system(size: 12))
                                .foregroundStyle(T3.textMuted(scheme))
                                .lineLimit(1)
                                .fixedSize()
                            Rectangle().fill(T3.divider(scheme)).frame(height: 1)
                        }
                    }
                    ForEach(store.sideChatPage?.items ?? []) { item in
                        TurnItemRow(
                            item: item,
                            liveCommandOutput: item.kind.commandId.flatMap { store.commandOutputs[$0] },
                            callbacks: sideCallbacks
                        )
                    }
                }
                .padding(16)
            }

            composer
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
        }
        .background(T3.canvas(scheme), ignoresSafeAreaEdges: [])
        .task(id: store.selectedThreadId) {
            // Au relancement (ou en changeant de thread), recharge le side chat rattaché au thread courant.
            if let parent = store.selectedThreadId { await store.restoreSideChat(parentThreadId: parent) }
        }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await upload(urls) }
        }
        .confirmationDialog("Delete side chat \"\(sideThread?.title ?? "")\"?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                if let t = sideThread {
                    Task {
                        await store.deleteThread(t.id)
                        store.sideChatThreadId = nil
                        store.sideChatPage = nil
                    }
                }
            }
        } message: {
            Text("This permanently clears its conversation history.")
        }
    }

    private func headerIcon(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12))
                .foregroundStyle(T3.textMuted(scheme))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Ask anything. @ files, $ skills, / commands", text: $sidePrompt, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(T3.textStrong(scheme))
                .lineLimit(1...6)
                .onSubmit { send() }
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(attachments, id: \.hashBlake3) { a in
                            HStack(spacing: 4) {
                                Image(systemName: "doc").font(.system(size: 10))
                                Text(a.filename).font(.system(size: 11.5)).lineLimit(1)
                                Button { attachments.removeAll { $0.hashBlake3 == a.hashBlake3 } } label: {
                                    Image(systemName: "xmark").font(.system(size: 8.5, weight: .semibold))
                                }
                                .buttonStyle(.plain)
                                .help("Remove attachment")
                            }
                            .foregroundStyle(T3.text(scheme))
                            .padding(.horizontal, 7).frame(height: 22)
                            .background(T3.pill(scheme), in: Capsule())
                        }
                    }
                }
            }
            HStack {
                Button { pickingFile = true } label: {
                    Image(systemName: "paperclip").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Attach files")
                if uploading { ProgressView().controlSize(.mini) }
                Spacer()
                Button { send() } label: {
                    Image(systemName: "arrow.up").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3.textStrong(scheme))
                        .frame(width: 28, height: 28)
                        .background(T3.pill(scheme), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(sidePrompt.trimmingCharacters(in: .whitespaces).isEmpty && attachments.isEmpty)
            }
        }
        .padding(12)
        .background(T3.composerBg(scheme), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(T3.composerBorder(scheme), lineWidth: 1))
    }

    /// Callbacks des items du side chat, adressés au thread du side chat (pas au thread principal).
    private var sideCallbacks: TurnItemCallbacks {
        let tid = store.sideChatThreadId
        return TurnItemCallbacks(
            onApprove: { reqId, mode, fb in Task { await store.respondApproval(threadId: tid, requestId: reqId, mode: mode, feedback: fb) } },
            onAnswerQuestion: { reqId, ans in Task { await store.respondUserInput(threadId: tid, requestId: reqId, answer: ans) } },
            onSubmitSecret: { reqId, secret, keychain in Task { await store.respondSecret(threadId: tid, requestId: reqId, secretValue: secret, saveToKeychain: keychain) } },
            onApprovePlan: { itemId, approved, fb in Task { await store.approvePlan(threadId: tid, itemId: itemId, approved: approved, feedback: fb) } },
            onFetchCommandOutput: { cid in Task { await store.fetchCommandOutput(commandId: cid) } },
            onRequestAction: { act in Task { await store.respond(to: act, threadId: tid) } }
        )
    }

    private func upload(_ urls: [URL]) async {
        uploading = true
        defer { uploading = false }
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            if let ref = await store.uploadAttachment(filename: url.lastPathComponent, mime: mime, data: data) {
                attachments.append(ref)
            }
        }
    }

    private func send() {
        let msg = sidePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments
        guard !msg.isEmpty || !files.isEmpty else { return }
        sidePrompt = ""
        attachments = []
        Task {
            var tid = store.sideChatThreadId
            if tid == nil, let pid = store.activeProject?.id {
                tid = await store.createThread(
                    projectId: pid,
                    title: String((msg.isEmpty ? files.first?.filename ?? "Side chat" : msg).prefix(48)),
                    provider: store.settings?.defaultProviderInstanceId ?? "replay",
                    isSideChat: true,
                    parentThreadId: store.selectedThreadId
                )
            }
            if let tid {
                await store.sendTurn(text: msg, threadId: tid, attachments: files)
            }
        }
    }
}


/// Moteur de la barre d'adresse (réglage Browser > Search engine, clés partagées avec l'app Mac).
public enum BrowserSearch {
    public static let engineKey = "pref.browser.searchEngine"
    public static let customKey = "pref.browser.searchURL"

    /// Un modèle personnalisé valide : URL http(s) contenant `%s`.
    public static func isValidTemplate(_ t: String) -> Bool {
        let v = t.trimmingCharacters(in: .whitespaces)
        return (v.hasPrefix("http://") || v.hasPrefix("https://")) && v.contains("%s") && URL(string: v.replacingOccurrences(of: "%s", with: "q")) != nil
    }

    public static func url(for query: String, defaults: UserDefaults = .standard) -> String {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        switch defaults.string(forKey: engineKey) ?? "duckduckgo" {
        case "google": return "https://www.google.com/search?q=" + q
        case "bing": return "https://www.bing.com/search?q=" + q
        case "kagi": return "https://kagi.com/search?q=" + q
        case "custom":
            let t = defaults.string(forKey: customKey) ?? ""
            // T3 : tant que le modèle est invalide, les recherches passent par DuckDuckGo.
            return isValidTemplate(t) ? t.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%s", with: q) : "https://duckduckgo.com/?q=" + q
        default: return "https://duckduckgo.com/?q=" + q
        }
    }
}
