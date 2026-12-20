import AppKit
import FondationKit
import SwiftUI

// ── Palette ⌘K (CommandPalette.tsx) : groupes, sous-menus, clavier, pied de touches ──

struct PaletteEntry: Identifiable {
    enum Kind {
        case action(() -> Void)
        /// Sous-menu : titre affiché dans le champ ("Search...") et sections.
        case submenu(() -> [PaletteSection])
    }
    let id: String
    let title: String
    /// Partie en gras après le titre ("New thread in **projet**").
    var bold: String? = nil
    var description: String? = nil
    var icon: FIconName = .zap
    /// SF Symbol drawn in place of `icon` (design review CORE-3 iconography).
    var symbol: String? = nil
    /// Entrée de projet : son icône (FondationKit ProjectIconView) remplace `icon`.
    var project: (id: String, name: String)? = nil
    /// Raccourci (glyphes) aligné à droite.
    var shortcut: String = ""
    /// Badge discret ("Remote", "Current", "Archived", nom de page).
    var badge: String? = nil
    var terms: [String] = []
    /// `keepOpen` : l'action ouvre un autre dialogue, la palette se ferme quand même mais sans animation.
    var keepOpen = false
    let kind: Kind

    /// Actions shown only in the advanced interface (docs/ui-simplification/PLAN.md 2.5): the root
    /// palette drops them in simple mode. Threads, projects and settings stay searchable.
    static let advancedActionIds: Set<String> = ["triage", "issues", "workflows", "mcp", "pinproject"]

    func matches(_ q: String) -> Bool {
        let q = q.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        let hay = ([title, bold ?? "", badge ?? ""] + terms).joined(separator: " ")
        return q.split(separator: " ").allSatisfy { hay.localizedCaseInsensitiveContains($0) }
    }
}

struct PaletteSection: Identifiable {
    var id: String { label }
    let label: String
    var items: [PaletteEntry]
}

struct CommandPaletteView: View {
    @Environment(\.colorScheme) private var scheme
    /// Sections racine, recalculées à chaque frappe (la racine filtre elle-même : Settings n'apparaît qu'avec une requête).
    let root: (String) -> [PaletteSection]
    let onQuery: (String) async -> Void
    let onClose: () -> Void
    /// Ouverture directe dans un sous-menu (⌘⌥A "Theme: Select" ouvre "Change theme").
    var start: (title: String, sections: () -> [PaletteSection])? = nil

    @State private var query = ""
    @State private var stack: [(title: String, sections: () -> [PaletteSection])] = []
    /// Recherche plein texte des messages en cours.
    @State private var searchingMessages = false
    @State private var highlight = 0
    @State private var keys = PaletteKeys()
    @FocusState private var focused: Bool

    private var sections: [PaletteSection] {
        if let top = stack.last {
            return top.sections().compactMap { s in
                let items = s.items.filter { $0.matches(query) }
                return items.isEmpty ? nil : PaletteSection(label: s.label, items: items)
            }
        }
        return (root(query) + webSearchSection).filter { !$0.items.isEmpty }
    }

    /// Dernière entrée "Web search" pour la requête tapée. Ouvre le moteur de recherche par défaut
    /// du Mac (`x-web-search://`, réglage de Safari) dans le navigateur.
    private var webSearchSection: [PaletteSection] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, var c = URLComponents(string: "x-web-search://") else { return [] }
        c.query = q
        guard let url = c.url else { return [] }
        return [PaletteSection(label: "Web", items: [
            PaletteEntry(id: "web-search", title: "Web search", bold: q, icon: .globe, terms: [q],
                         kind: .action { NSWorkspace.shared.open(url) }),
        ])]
    }

    private var flat: [PaletteEntry] { sections.flatMap(\.items) }

    var body: some View {
        let secs = sections
        let all = secs.flatMap(\.items)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if let top = stack.last {
                    Button { pop() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                            Text(top.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        }
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .padding(.horizontal, 6).frame(height: 22)
                        .background(FStyle.fg(scheme).opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain).padding(.leading, 8).help("Back").accessibilityLabel("Back")
                } else {
                    FIcon(name: .search, size: 16, color: FStyle.fgMuted(scheme)).padding(.leading, 9)
                }
                TextField("", text: $query, prompt: Text(placeholder).foregroundColor(FStyle.fgMuted(scheme)))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(FStyle.fg(scheme))
                    .padding(.leading, 7)
                    .focused($focused)
                    .accessibilityLabel("Search commands, projects, and threads")
                    .onChange(of: query) { _, v in paletteDiag("query=\(v) fr=\(String(describing: NSApp.keyWindow?.firstResponder))"); highlight = 0
                        if stack.isEmpty {
                            searchingMessages = !v.trimmingCharacters(in: .whitespaces).isEmpty
                            Task { await onQuery(v); if query == v { searchingMessages = false } }
                        }
                    }
                    .onSubmit { run(at: highlight, in: all) }
                    .onExitCommand { if stack.isEmpty { onClose() } else { pop() } }
            }
            .frame(height: 36)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if all.isEmpty && !searchingMessages {
                            Text("No results").font(.system(size: 14)).foregroundStyle(FStyle.fgMuted(scheme))
                                .frame(maxWidth: .infinity).padding(.vertical, 24)
                        }
                        ForEach(secs) { s in
                            Text(s.label).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme))
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                            ForEach(s.items) { e in
                                let idx = all.firstIndex { $0.id == e.id } ?? 0
                                row(e, highlighted: idx == highlight) { run(at: idx, in: all) }
                                    .id(e.id)
                                    .onHover { if $0 { highlight = idx } }
                            }
                        }
                        if searchingMessages && stack.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.mini)
                                Text("Searching messages…").font(.system(size: 13)).foregroundStyle(FStyle.fgMuted(scheme))
                            }
                            .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                        }
                    }
                    .padding(.leading, 8)
                    .padding(.trailing, 14)
                    .padding(.vertical, 8)
                }
                .scrollIndicators(.never)
                .onChange(of: highlight) { _, i in if all.indices.contains(i) { proxy.scrollTo(all[i].id) } }
            }
            footer
        }
        .frame(width: 574, height: 418)
        .padding(1)
        .background(PaletteColor.panel(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaletteColor.panelBorder(scheme), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onAppear {
            paletteDiag("appear")
            query = ""; stack = start.map { [$0] } ?? []; highlight = 0
            if let sub = ProcessInfo.processInfo.environment["FONDATION_PALETTE_QUERY"] { query = sub }
            // Le composer (NSTextView) garde le premier répondeur : on le libère avant de focaliser le champ.
            DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil); focused = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true }
            keys.onDown = { move(1, count: flat.count) }
            keys.onUp = { move(-1, count: flat.count) }
            keys.onBackspace = { if query.isEmpty && !stack.isEmpty { pop(); return true }; return false }
            keys.install()
        }
        .onDisappear { keys.uninstall() }
    }

    private var placeholder: String { stack.isEmpty ? "Search commands, projects, and threads..." : "Search..." }

    /// Pied : "↑↓ Navigate", "Enter Select", "Backspace Back" (sous-menu), "Esc Close".
    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) { PaletteKbd(symbol: "arrow.up"); PaletteKbd(symbol: "arrow.down"); foot("Navigate") }
            HStack(spacing: 4) { PaletteKbd(text: "Enter"); foot("Select") }
            if !stack.isEmpty { HStack(spacing: 4) { PaletteKbd(text: "Backspace"); foot("Back") } }
            HStack(spacing: 4) { PaletteKbd(text: "Esc"); foot("Close") }
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(height: 41)
        .background(PaletteColor.footer(scheme))
        .overlay(alignment: .top) { Rectangle().fill(PaletteColor.footerBorder(scheme)).frame(height: 1) }
    }

    private func foot(_ s: String) -> some View { Text(s).font(.system(size: 14)).foregroundStyle(PaletteColor.muted(scheme)) }

    private func row(_ e: PaletteEntry, highlighted: Bool, action: @escaping () -> Void) -> some View {
        FMenuItem(highlighted: highlighted, highlight: 0.04, radius: 8, height: e.description == nil ? 32 : 46, action: action) { _ in
            HStack(spacing: 8) {
                if let p = e.project {
                    ProjectIconView(projectId: p.id, name: p.name, size: 16)
                } else if let symbol = e.symbol {
                    Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(FStyle.fgMuted(scheme))
                        .frame(width: 16, height: 16)
                } else {
                    FIcon(name: e.icon, size: 16, color: FStyle.fgMuted(scheme))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Group {
                        if let b = e.bold {
                            (Text(e.title + " ") + Text(b).fontWeight(.semibold))
                        } else {
                            Text(e.title)
                        }
                    }
                    .font(.system(size: 14)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                    if let d = e.description {
                        Text(d).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let b = e.badge {
                    Text(b).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme).opacity(0.7))
                }
                if case .submenu = e.kind {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(FStyle.fgMuted(scheme))
                }
                if !e.shortcut.isEmpty {
                    Text(e.shortcut).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme))
                }
            }
            .padding(.horizontal, 8)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(e.bold.map { e.title + " " + $0 } ?? e.title)
            // Ligne en surbrillance (flèches) exposée aux outils d'accessibilité, comme aria-selected.
            .accessibilityAddTraits(highlighted ? .isSelected : [])
        }
    }

    private func move(_ d: Int, count: Int) {
        guard count > 0 else { return }
        highlight = (highlight + d + count) % count
    }

    private func run(at i: Int, in all: [PaletteEntry]) {
        guard all.indices.contains(i) else { return }
        let e = all[i]
        switch e.kind {
        case .action(let f):
            onClose()
            f()
        case .submenu(let s):
            stack.append((title: e.bold.map { e.title + " " + $0 } ?? e.title, sections: s))
            query = ""; highlight = 0
        }
    }

    private func pop() {
        _ = stack.popLast()
        query = ""; highlight = 0
    }
}

/// Cibles de saut "Settings" de la palette : une entrée par réglage connu de chaque page.
enum PaletteSettingsIndex {
    static var entries: [(title: String, page: SettingsPage)] {
        SettingsPage.allCases.flatMap { p in p.keywords.map { (title: $0, page: p) } }
    }
}

/// Répertoires (mode chemin de la palette "Directories") : entrées du dossier tapé.
enum PaletteDirectories {
    static func list(_ q: String) -> (base: String, entries: [String]) {
        // `expandingTildeInPath` retire le "/" final : "~/" doit lister le dossier personnel, pas /Users.
        let expanded = (q as NSString).expandingTildeInPath
        let isDir = q.hasSuffix("/") || q == "~"
        let base = isDir ? expanded : (expanded as NSString).deletingLastPathComponent
        let prefix = isDir ? "" : (expanded as NSString).lastPathComponent
        let items = (try? FileManager.default.contentsOfDirectory(atPath: base.isEmpty ? "/" : base)) ?? []
        let dirs = items.filter { !$0.hasPrefix(".") && (prefix.isEmpty || $0.lowercased().hasPrefix(prefix.lowercased())) }
            .filter { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: (base as NSString).appendingPathComponent($0), isDirectory: &d) && d.boolValue }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return (base, Array(dirs.prefix(30)))
    }
}

// ── File picker (⌘P) : "Search files…", Open file, Back ──

struct FilePickerView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let projectId: String?
    let canGoBack: Bool
    let onOpen: (String) -> Void
    let onBack: () -> Void
    let onClose: () -> Void
    @State private var query = ""
    @State private var results: [FileEntry] = []
    /// Fichiers montrés sans requête et leur total.
    @State private var firstPage: FirstFilesPage?
    @State private var highlight = 0
    @State private var keys = PaletteKeys()
    @FocusState private var focused: Bool

    var body: some View {
        PaletteFrame(footer: footer) {
            HStack(spacing: 0) {
                FIcon(name: .files, size: 16, color: FStyle.fgMuted(scheme)).padding(.leading, 9)
                TextField("", text: $query, prompt: Text("Search files…").foregroundColor(FStyle.fgMuted(scheme)))
                    .textFieldStyle(.plain).font(.system(size: 14)).foregroundStyle(FStyle.fg(scheme))
                    .padding(.leading, 7).focused($focused)
                    .accessibilityLabel("Search files")
                    .onChange(of: query) { _, q in
                        highlight = 0
                        Task {
                            guard let pid = projectId else { return }
                            if q.trimmingCharacters(in: .whitespaces).isEmpty {
                                results = firstPage?.files ?? []
                                return
                            }
                            let r = await store.searchFiles(projectId: pid, query: q, limit: 60)
                            if q == query { results = r }
                        }
                    }
                    .onSubmit { open(highlight) }
                    .onExitCommand { onClose() }
            }
            .frame(height: 36).padding(.horizontal, 8).padding(.vertical, 6)
        } content: {
            if projectId == nil {
                Text("Open a thread in a project to search its files.").font(.system(size: 14)).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            } else if results.isEmpty {
                Text(query.isEmpty ? "Type to search files" : "No matching files").font(.system(size: 14)).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            if query.isEmpty, let page = firstPage, page.total > page.files.count {
                Text("Showing the first \(page.files.count) files. Search to find the rest.")
                    .font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 6)
            }
            ForEach(Array(results.enumerated()), id: \.element.path) { i, f in
                FMenuItem(highlighted: i == highlight, highlight: 0.04, radius: 8, height: 32, action: { open(i) }) { _ in
                    HStack(spacing: 8) {
                        FIcon(name: .files, size: 16, color: FStyle.fgMuted(scheme))
                        Text((f.path as NSString).lastPathComponent).font(.system(size: 14)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                        Text((f.path as NSString).deletingLastPathComponent).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .accessibilityElement(children: .combine).accessibilityLabel("Open file \(f.path)")
                }
                .onHover { if $0 { highlight = i } }
            }
        }
        .onAppear {
            DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil); focused = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true }
            keys.onDown = { if !results.isEmpty { highlight = (highlight + 1) % results.count } }
            keys.onUp = { if !results.isEmpty { highlight = (highlight - 1 + results.count) % results.count } }
            keys.onBackspace = { if query.isEmpty && canGoBack { onBack(); return true }; return false }
            keys.install()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("File picker")
        .onDisappear { keys.uninstall() }
        .task(id: projectId) {
            guard let pid = projectId else { return }
            firstPage = await store.firstFiles(projectId: pid, limit: 100)
            if query.isEmpty { results = firstPage?.files ?? [] }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) { PaletteKbd(symbol: "arrow.up"); PaletteKbd(symbol: "arrow.down"); PaletteFoot(text: "Navigate") }
            HStack(spacing: 4) { PaletteKbd(text: "Enter"); PaletteFoot(text: "Open file") }
            if canGoBack {
                Button { onBack() } label: { HStack(spacing: 4) { PaletteKbd(text: "Backspace"); PaletteFoot(text: "Back") } }
                    .buttonStyle(.plain).accessibilityLabel("Back")
            }
            HStack(spacing: 4) { PaletteKbd(text: "Esc"); PaletteFoot(text: "Close") }
            Spacer()
        }
    }

    private func open(_ i: Int) {
        guard results.indices.contains(i) else { return }
        onClose(); onOpen(results[i].path)
    }
}

// ── Project content search (⌘⇧F) : requête, Match case / Match whole word / Use regular expression ──

struct ProjectSearchView: View {
    @Environment(\.colorScheme) private var scheme
    let base: URL
    let projectId: String?
    let canGoBack: Bool
    let onOpen: (String, UInt32) -> Void
    let onBack: () -> Void
    let onClose: () -> Void
    @State private var query = ProcessInfo.processInfo.environment["FONDATION_PROJECT_SEARCH"] ?? ""
    @State private var matchCase = false
    @State private var wholeWord = false
    @State private var regex = false
    @State private var results: [ContentSearchMatch] = []
    @State private var error: String?
    @State private var highlight = 0
    @State private var keys = PaletteKeys()
    @FocusState private var focused: Bool

    var body: some View {
        PaletteFrame(footer: footer) {
            HStack(spacing: 4) {
                FIcon(name: .search, size: 16, color: FStyle.fgMuted(scheme)).padding(.leading, 9)
                TextField("", text: $query, prompt: Text("Search project contents").foregroundColor(FStyle.fgMuted(scheme)))
                    .textFieldStyle(.plain).font(.system(size: 14)).foregroundStyle(FStyle.fg(scheme))
                    .padding(.leading, 3).focused($focused)
                    .accessibilityLabel("Search project contents")
                    .onSubmit { open(highlight) }
                    .onExitCommand { onClose() }
                toggle("Aa", "Match case", $matchCase)
                toggle("ab", "Match whole word", $wholeWord, underline: true)
                toggle(".*", "Use regular expression", $regex)
            }
            .frame(height: 36).padding(.horizontal, 8).padding(.vertical, 6)
        } content: {
            if let error {
                Text(error).font(.system(size: 13)).foregroundStyle(FStyle.removed).frame(maxWidth: .infinity).padding(.vertical, 20)
            } else if projectId == nil {
                Text("Open a thread in a project to search it.").font(.system(size: 14)).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            } else if results.isEmpty {
                Text(query.isEmpty ? "Type to search across your project." : "No results").font(.system(size: 14)).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            let grouped = Dictionary(grouping: results, by: \.path)
            ForEach(grouped.keys.sorted(), id: \.self) { path in
                Text(path).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme))
                    .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                ForEach(grouped[path] ?? []) { m in
                    let i = results.firstIndex(of: m) ?? 0
                    FMenuItem(highlighted: i == highlight, highlight: 0.04, radius: 8, height: 28, action: { open(i) }) { _ in
                        HStack(spacing: 8) {
                            Text("\(m.lineNumber)").font(.system(size: 11, design: .monospaced)).foregroundStyle(FStyle.fgMuted(scheme)).frame(width: 34, alignment: .trailing)
                            Text(m.lineText).font(.system(size: 12, design: .monospaced)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .accessibilityElement(children: .combine).accessibilityLabel("Open file \(m.path):\(m.lineNumber)")
                    }
                    .onHover { if $0 { highlight = i } }
                }
            }
        }
        .onAppear {
            DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil); focused = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true }
            keys.onDown = { if !results.isEmpty { highlight = (highlight + 1) % results.count } }
            keys.onUp = { if !results.isEmpty { highlight = (highlight - 1 + results.count) % results.count } }
            keys.onBackspace = { if query.isEmpty && canGoBack { onBack(); return true }; return false }
            keys.install()
        }
        .onDisappear { keys.uninstall() }
        .task(id: "\(query)|\(matchCase)|\(wholeWord)|\(regex)") {
            try? await Task.sleep(for: .milliseconds(180))
            await search()
        }
    }

    private func toggle(_ label: String, _ help: String, _ v: Binding<Bool>, underline: Bool = false) -> some View {
        Button { v.wrappedValue.toggle() } label: {
            Text(label).font(.system(size: 12, weight: .semibold, design: label == ".*" ? .monospaced : .default))
                .underline(underline)
                .foregroundStyle(v.wrappedValue ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                .frame(width: 26, height: 24)
                .background(v.wrappedValue ? FStyle.accent(scheme).opacity(0.3) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
        .accessibilityValue(v.wrappedValue ? "on" : "off")
    }

    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) { PaletteKbd(symbol: "arrow.up"); PaletteKbd(symbol: "arrow.down"); PaletteFoot(text: "Navigate") }
            HStack(spacing: 4) { PaletteKbd(text: "Enter"); PaletteFoot(text: "Open file") }
            if canGoBack {
                Button { onBack() } label: { HStack(spacing: 4) { PaletteKbd(text: "Backspace"); PaletteFoot(text: "Back") } }
                    .buttonStyle(.plain).accessibilityLabel("Back")
            }
            HStack(spacing: 4) { PaletteKbd(text: "Esc"); PaletteFoot(text: "Close") }
            Spacer()
            Text(resultCountLabel).font(.system(size: 12)).foregroundStyle(PaletteColor.muted(scheme))
        }
    }

    /// Recherche plafonnée à `Self.limit` correspondances (le démon coupe là) : "200+ results in 12 files".
    private static let limit = 200
    private var resultCountLabel: String {
        let files = Set(results.map(\.path)).count
        if results.count >= Self.limit { return "\(results.count)+ results in \(files) files" }
        return "\(results.count) results in \(files) files"
    }

    private func search() async {
        guard let pid = projectId, !query.trimmingCharacters(in: .whitespaces).isEmpty else { results = []; error = nil; return }
        var c = URLComponents(url: base.appendingPathComponent("api/shell/projects/\(pid)/content-search"), resolvingAgainstBaseURL: false)!
        c.queryItems = [.init(name: "q", value: query), .init(name: "case", value: matchCase ? "1" : "0"),
                        .init(name: "word", value: wholeWord ? "1" : "0"), .init(name: "regex", value: regex ? "1" : "0"),
                        .init(name: "limit", value: "\(Self.limit)")]
        guard let url = c.url, let (data, resp) = try? await DaemonClient.shared.data(from: url) else { return }
        if (resp as? HTTPURLResponse)?.statusCode == 400 {
            error = String(data: data, encoding: .utf8) ?? "Invalid search"; results = []; return
        }
        error = nil
        results = (try? JSONDecoder().decode([ContentSearchMatch].self, from: data)) ?? []
        highlight = 0
    }

    private func open(_ i: Int) {
        guard results.indices.contains(i) else { return }
        onClose(); onOpen(results[i].path, results[i].lineNumber)
    }
}

struct PaletteFoot: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var body: some View { Text(text).font(.system(size: 14)).foregroundStyle(PaletteColor.muted(scheme)) }
}

/// Cadre commun aux dialogues de type palette (574 x 418, pied de touches).
struct PaletteFrame<Header: View, Content: View, Footer: View>: View {
    @Environment(\.colorScheme) private var scheme
    let footer: Footer
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content
    init(footer: Footer, @ViewBuilder header: @escaping () -> Header, @ViewBuilder content: @escaping () -> Content) {
        self.footer = footer; self.header = header; self.content = content
    }
    var body: some View {
        VStack(spacing: 0) {
            header()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) { content() }
                    .padding(.leading, 8).padding(.trailing, 14).padding(.vertical, 8)
            }
            .scrollIndicators(.never)
            footer
                .padding(.horizontal, 16)
                .frame(height: 41)
                .background(PaletteColor.footer(scheme))
                .overlay(alignment: .top) { Rectangle().fill(PaletteColor.footerBorder(scheme)).frame(height: 1) }
        }
        .frame(width: 574, height: 418)
        .padding(1)
        .background(PaletteColor.panel(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaletteColor.panelBorder(scheme), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}


/// Flèches et retour arrière des dialogues de recherche. Un moniteur local plutôt que `.onKeyPress` sur le TextField :
/// avec `.onKeyPress`, le champ SwiftUI n'insérait plus les caractères tapés.
@MainActor
final class PaletteKeys {
    var onUp: () -> Void = {}
    var onDown: () -> Void = {}
    var onBackspace: () -> Bool = { false }
    private var monitor: Any?
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let e = event
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                paletteDiag("key code=\(e.keyCode) chars=\(e.characters ?? "") win=\(String(describing: e.window?.title)) fr=\(String(describing: e.window?.firstResponder))")
                let mods = e.modifierFlags.intersection([.command, .option, .control])
                guard mods.isEmpty else { return false }
                switch e.keyCode {
                case 125: self.onDown(); return true
                case 126: self.onUp(); return true
                case 51: return self.onBackspace()
                default: return false
                }
            }
            return handled ? nil : event
        }
    }
    func uninstall() { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
}

/// Diagnostic temporaire (FONDATION_DIAG_LOG) : trace d'ouverture et de frappe de la palette.
func paletteDiag(_ m: String) {
    guard let p = ProcessInfo.processInfo.environment["FONDATION_DIAG_LOG"], let h = FileHandle(forWritingAtPath: p) ?? { FileManager.default.createFile(atPath: p, contents: nil); return FileHandle(forWritingAtPath: p) }() else { return }
    h.seekToEndOfFile(); h.write((m + "\n").data(using: .utf8)!); try? h.close()
}
