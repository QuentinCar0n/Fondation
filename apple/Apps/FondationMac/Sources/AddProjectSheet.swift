import AppKit
import FondationKit
import SwiftUI

// Flux "Add project" : menu Sources (New project, Local folder, Git URL, GitHub repository).
// Création, clone et enregistrement passent par fondationd (/api/sources/*).

enum AddProjectSource: String, CaseIterable, Identifiable {
    case newProject, localFolder, gitURL, github
    var id: String { rawValue }

    var title: String {
        switch self {
        case .newProject: "New project"
        case .localFolder: "Local folder"
        case .gitURL: "Git URL"
        case .github: "GitHub repository"
        }
    }

    var subtitle: String {
        switch self {
        case .newProject: "Start a new Git repository from a name"
        case .localFolder: "Browse a folder on disk"
        case .gitURL: "Clone from a remote URL"
        case .github: "Clone GitHub owner/repo"
        }
    }

    /// Sources offered in the current interface mode. Simple: Choose folder, Clone from GitHub
    /// (docs/ui-simplification/PLAN.md 2.5). Advanced: all four.
    static var shown: [AddProjectSource] { UIMode.isAdvanced ? allCases : [.localFolder, .github] }

    /// Title in the current mode (simple mode uses plain verbs).
    var shownTitle: String {
        guard !UIMode.isAdvanced else { return title }
        switch self {
        case .localFolder: return "Choose folder"
        case .github: return "Clone from GitHub"
        default: return title
        }
    }

    var icon: String {
        switch self {
        case .newProject: "folder.badge.gearshape"
        case .localFolder: "folder.badge.plus"
        case .gitURL: "link"
        case .github: "person.crop.circle.fill"
        }
    }
}

enum AddProjectDefaults {
    /// Dossier parent proposé par défaut : ~/Developer, ~/Projects, ~/Code, sinon le dossier personnel.
    static var parentFolder: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for sub in ["Developer", "Projects", "Code", "dev"] {
            var isDir: ObjCBool = false
            let p = (home as NSString).appendingPathComponent(sub)
            if FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue { return p }
        }
        return home
    }

    /// Settings > Threads > New projects > Add project starts in: the folder the browser opens in
    /// and the parent of new clones. Nil when empty.
    static var baseFolder: String? {
        let s = (UserDefaults.standard.string(forKey: Pref.addProjectBaseDir) ?? "").trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }

    /// First path of the local folder browser: the base folder, else "~/".
    static var browserStart: String { baseFolder.map { $0.hasSuffix("/") ? $0 : $0 + "/" } ?? "~/" }

    /// Settings > Clone into host folders (on by default): a clone goes to base/host/owner under
    /// the base folder, like ghq. Nil without a base folder or when off.
    static func hostParent(cloning url: String) -> String? {
        guard let base = baseFolder, UserDefaults.standard.object(forKey: Pref.cloneIntoHostFolders) as? Bool ?? true,
              let path = hostPath(url) else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        return ((base as NSString).expandingTildeInPath as NSString).appendingPathComponent(parent)
    }

    /// "github.com/owner/name" from `https://host/owner/name(.git)`, `git@host:owner/name(.git)` or `owner/name` (GitHub).
    static func hostPath(_ url: String) -> String? {
        var t = url.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("/") { t.removeLast() }
        if t.hasSuffix(".git") { t.removeLast(4) }
        var hostAndPath: String
        if let r = t.range(of: "://") {
            hostAndPath = String(t[r.upperBound...])
            if let at = hostAndPath.firstIndex(of: "@"), at < (hostAndPath.firstIndex(of: "/") ?? hostAndPath.endIndex) {
                hostAndPath = String(hostAndPath[hostAndPath.index(after: at)...])
            }
        } else if let at = t.firstIndex(of: "@"), let colon = t.firstIndex(of: ":"), at < colon {
            hostAndPath = String(t[t.index(after: at)..<colon]) + "/" + String(t[t.index(after: colon)...])
        } else if !t.contains(":"), t.split(separator: "/").count == 2 {
            hostAndPath = "github.com/" + t
        } else {
            return nil
        }
        let parts = hostAndPath.split(separator: "/").map(String.init)
        guard parts.count >= 3, !parts.contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return parts.joined(separator: "/")
    }

    @MainActor static func pickFolder(startingAt path: String?, prompt: String = "Choose") -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        if let path { panel.directoryURL = URL(fileURLWithPath: path) }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

/// Palette "Add project" : champ en tête, groupe "Sources", lignes icône + titre + sous-titre,
/// barre de raccourcis en pied. Les sources Git / GitHub / New project passent par une étape "où créer".
struct AddProjectSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    /// Source ouverte directement (nil : liste des sources).
    var initialSource: AddProjectSource?
    var onAdded: (AddedProject) -> Void = { _ in }
    var onClose: () -> Void = {}
    /// Palette en mode choix de dossier ("Choose a workspace folder" / "Use folder"), sans ajouter de projet.
    var onUseFolder: ((String) -> Void)? = nil

    @State private var source: AddProjectSource?
    /// Étape "Select where to …" (New project, Git URL, GitHub).
    @State private var choosingDestination = false
    @State private var busy = false
    @State private var error: String?
    @AppStorage("addProject.parent") private var parent = AddProjectDefaults.parentFolder

    @State private var query = ""
    @State private var destination = ""
    @State private var browseDir = ""
    @State private var subfolders: [String] = []
    @State private var repos: [GithubRepo] = []
    @State private var reposLoading = false
    @State private var selectedRepo: String?
    @State private var highlighted: Int?
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            inputBar
                .padding(.horizontal, 9).padding(.top, 6).padding(.bottom, 0)
            content
                .padding(.horizontal, 8)
                .padding(.bottom, 9)
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(FStyle.stop).textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
            footer
        }
        .frame(width: 576)
        .background(PaletteColor.panel(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaletteColor.panelBorder(scheme), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .presentationBackground(.clear)
        .background(Button("", action: close).keyboardShortcut(.cancelAction).opacity(0))
        .onAppear {
            if source == nil, let s = initialSource { open(s) }
            // Comme la palette ⌘K : le composer (NSTextView) garde le premier répondeur, on le libère avant de focaliser.
            DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil); inputFocused = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { inputFocused = true }
        }
    }

    // ── Champ de tête ──

    private var placeholder: String {
        if choosingDestination { return "Destination folder" }
        switch source {
        case nil: return "Search..."
        case .newProject: return "Enter project name"
        case .localFolder: return onUseFolder != nil ? "Choose a workspace folder" : "Enter path (e.g. ~/projects/my-app)"
        case .gitURL: return "Enter Git clone URL"
        case .github: return "Search your GitHub repositories"
        }
    }

    private var actionChip: String? {
        // Create (nouveau dépôt), Create & Clone / Clone selon que la destination existe,
        // Create & Add / Add pour un dossier local, Lookup pour un chemin owner/repo tapé.
        if choosingDestination {
            if source == .newProject { return "Create" }
            return pathExists(destination) ? "Clone" : "Create & Clone"
        }
        switch source {
        case nil: return nil
        case .localFolder:
            if query.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            if onUseFolder != nil { return "Use folder" }
            return pathExists(query) ? "Add" : "Create & Add"
        case .github:
            if selectedRepo != nil { return "Continue" }
            return query.contains("/") ? "Lookup" : nil
        default: return "Continue"
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Button(action: back) {
                Image(systemName: "arrow.left").font(.system(size: 12, weight: .regular))
                    .foregroundStyle(PaletteColor.strong(scheme))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Back")
            .accessibilityLabel("Back")
            TextField(placeholder, text: choosingDestination ? $destination : $query)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(PaletteColor.strong(scheme))
                .focused($inputFocused)
                .onSubmit { Task { await advance() } }
                .onChange(of: query) { _, _ in highlighted = nil }
                // The footer's ↑↓ and Backspace hints (UI audit Mac #10): arrows move through the
                // sources, Backspace in an empty field goes back one step.
                .onKeyPress(.upArrow) { moveHighlight(-1) }
                .onKeyPress(.downArrow) { moveHighlight(1) }
                .onKeyPress(.delete) {
                    guard (choosingDestination ? destination : query).isEmpty, source != nil else { return .ignored }
                    back()
                    return .handled
                }
            if busy {
                ProgressView().controlSize(.small)
            } else if let chip = actionChip {
                Button { Task { await advance() } } label: {
                    HStack(spacing: 0) {
                        Text(chip).font(.system(size: 12, weight: .regular)).foregroundStyle(PaletteColor.strong(scheme))
                            .padding(.horizontal, 8)
                        Text("Enter").font(.system(size: 12, weight: .regular)).foregroundStyle(PaletteColor.muted(scheme))
                            .padding(.horizontal, 6).frame(maxHeight: .infinity)
                            .background(PaletteColor.kbd(scheme))
                    }
                    .frame(height: 22)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(PaletteColor.chipBorder(scheme), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(chip) (Enter)")
                .help("\(chip) (Enter)")
            }
        }
        .padding(.leading, 8).padding(.trailing, 2)
        // ⌘↵ valide le chemin tapé même quand une ligne de dossier est survolée.
        .background(Button("") { Task { await advance() } }.keyboardShortcut(.return, modifiers: .command).opacity(0))
        .frame(height: 36)
    }

    // ── Contenu ──

    @ViewBuilder private var content: some View {
        if choosingDestination {
            destinationList
        } else {
            switch source {
            case nil: sourceList
            case .newProject: hint("Enter a project name and press Enter to continue.")
            case .localFolder: localFolderBody
            case .gitURL: hint("Enter a Git clone URL and press Enter to continue.")
            case .github: githubList
            }
        }
    }

    private func groupLabel(_ s: String) -> some View {
        Text(s).font(.system(size: 12, weight: .regular)).foregroundStyle(PaletteColor.muted(scheme))
            .padding(.horizontal, 8)
            .frame(height: 28, alignment: .center)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func hint(_ s: String) -> some View {
        Text(s).font(.system(size: 14)).foregroundStyle(PaletteColor.muted(scheme))
            .frame(maxWidth: .infinity)
            .padding(.top, 48).padding(.bottom, 32)
    }

    private var filteredSources: [AddProjectSource] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let all = AddProjectSource.shown
        return q.isEmpty ? all
            : all.filter { $0.shownTitle.lowercased().contains(q) || $0.subtitle.lowercased().contains(q) }
    }

    private var sourceList: some View {
        VStack(alignment: .leading, spacing: 0) {
            groupLabel("Sources").padding(.top, 14)
            ForEach(Array(filteredSources.enumerated()), id: \.element.id) { i, s in
                PaletteRow(icon: s.icon, title: s.shownTitle, subtitle: s.subtitle, highlighted: highlighted == i) { open(s) }
            }
            if filteredSources.isEmpty {
                Text("No results").font(.system(size: 14)).foregroundStyle(PaletteColor.muted(scheme))
                    .frame(maxWidth: .infinity).padding(.vertical, 20)
            }
        }
    }

    /// Dossier local : champ chemin avec autocomplétion, groupe "Directories" (dont ".." hors du dossier personnel).
    @ViewBuilder private var localFolderBody: some View {
        let listing = PaletteDirectories.list(query.isEmpty ? AddProjectDefaults.browserStart : query)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let base = (listing.base as NSString).standardizingPath
        let showUp = base != home && base != "/"
        if !pathExists(query) && listing.entries.isEmpty {
            hint("Press Enter to create this folder and add it as a project.")
        } else {
            VStack(alignment: .leading, spacing: 0) {
                groupLabel("Directories").padding(.top, 14)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if showUp {
                            PaletteFolderRow(icon: "arrow.turn.left.up", name: "..") { query = abbreviate((base as NSString).deletingLastPathComponent) + "/" }
                        }
                        ForEach(listing.entries, id: \.self) { f in
                            PaletteFolderRow(icon: "folder", name: f) { query = abbreviate((base as NSString).appendingPathComponent(f)) + "/" }
                        }
                    }
                }
                .frame(maxHeight: 288)
            }
        }
    }

    private func pathExists(_ p: String) -> Bool {
        let e = expand(p)
        guard !e.isEmpty else { return false }
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: e, isDirectory: &d) && d.boolValue
    }

    private var filteredRepos: [GithubRepo] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? repos : repos.filter { $0.nameWithOwner.lowercased().contains(q) || ($0.description?.lowercased().contains(q) ?? false) }
    }

    @ViewBuilder private var githubList: some View {
        if reposLoading {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 40)
        } else if repos.isEmpty || filteredRepos.isEmpty {
            hint("Enter a repository path and press Enter to look it up.")
        } else {
            VStack(alignment: .leading, spacing: 0) {
                groupLabel("Repositories").padding(.top, 14)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filteredRepos) { r in
                            PaletteRow(icon: r.isPrivate ? "lock" : "book.closed", title: r.nameWithOwner, subtitle: r.description ?? r.url,
                                       highlighted: selectedRepo == r.nameWithOwner) {
                                selectedRepo = r.nameWithOwner
                                Task { await advance() }
                            }
                        }
                    }
                }
                .frame(maxHeight: 288)
            }
        }
    }

    private var destinationList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if source != .newProject {
                groupLabel("Repository").padding(.top, 14)
                let url = source == .github ? "https://github.com/\(selectedRepo ?? "")" : query.trimmingCharacters(in: .whitespaces)
                PaletteRow(icon: "link", title: url, subtitle: source == .github ? (selectedRepo ?? "") : url, highlighted: false) {}
                    .allowsHitTesting(false)
            }
            groupLabel(source == .newProject ? "Select where to create" : "Select where to clone").padding(.top, source == .newProject ? 14 : 4)
            ScrollView {
                LazyVStack(spacing: 0) {
                    if browseDir != "/" {
                        PaletteFolderRow(icon: "arrow.turn.left.up", name: "..") { browse((browseDir as NSString).deletingLastPathComponent) }
                    }
                    ForEach(subfolders, id: \.self) { f in
                        PaletteFolderRow(icon: "folder", name: f) { browse((browseDir as NSString).appendingPathComponent(f)) }
                    }
                }
            }
            .frame(height: 196)
        }
    }

    // ── Pied : raccourcis ──

    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                PaletteKbd(symbol: "arrow.up")
                PaletteKbd(symbol: "arrow.down")
                footLabel("Navigate")
            }
            // "Select" sur la liste des sources, l'action du dépôt (Lookup / Continue), rien quand la puce porte déjà Enter.
            if source == nil || (source == .github && !choosingDestination && actionChip != nil) || ((source == .gitURL || source == .newProject) && !choosingDestination && actionChip != nil) {
                HStack(spacing: 4) { PaletteKbd(text: "Enter"); footLabel(source == nil ? "Select" : (actionChip ?? "Continue")) }
            }
            HStack(spacing: 4) { PaletteKbd(text: "Backspace"); footLabel("Back") }
            HStack(spacing: 4) { PaletteKbd(text: "Esc"); footLabel("Close") }
            Spacer()
            if source == .localFolder || choosingDestination {
                // "Open in <Finder>" : sélecteur de dossier natif ouvert sur le chemin tapé.
                Button {
                    let start = expand(choosingDestination ? destination : query)
                    if let p = AddProjectDefaults.pickFolder(startingAt: pathExists(start) ? start : parent, prompt: choosingDestination ? "Choose" : "Add project") {
                        if choosingDestination { destination = abbreviate((p as NSString).appendingPathComponent(leafName ?? "")) } else { query = abbreviate(p) }
                    }
                } label: {
                    Text("Open in Finder").font(.system(size: 12, weight: .medium)).foregroundStyle(PaletteColor.strong(scheme))
                        .padding(.horizontal, 8).frame(height: 24)
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(PaletteColor.chipBorder(scheme), lineWidth: 1))
                }
                .buttonStyle(.plain).accessibilityLabel("Open in Finder")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 41)
        .background(PaletteColor.footer(scheme))
        .overlay(alignment: .top) { Rectangle().fill(PaletteColor.footerBorder(scheme)).frame(height: 1) }
    }

    private func footLabel(_ s: String) -> some View {
        Text(s).font(.system(size: 14, weight: .regular)).foregroundStyle(PaletteColor.muted(scheme))
    }

    // ── Navigation ──

    private func open(_ s: AddProjectSource) {
        source = s
        error = nil
        query = ""
        choosingDestination = false
        if s == .github { Task { await loadRepos() } }
        if s == .localFolder { query = AddProjectDefaults.browserStart }
        inputFocused = true
    }

    private func moveHighlight(_ step: Int) -> KeyPress.Result {
        guard source == nil, !filteredSources.isEmpty else { return .ignored }
        let n = filteredSources.count
        highlighted = ((highlighted ?? (step > 0 ? -1 : n)) + step + n) % n
        return .handled
    }

    private func back() {
        error = nil
        if choosingDestination { choosingDestination = false; return }
        if source != nil && initialSource == nil { source = nil; query = ""; return }
        close()
    }

    private func close() { if !busy { onClose() } }

    private var leafName: String? {
        switch source {
        case .newProject:
            let n = query.trimmingCharacters(in: .whitespaces)
            return n.isEmpty ? nil : n
        case .gitURL: return derivedName(query)
        case .github: return selectedRepo.flatMap(derivedName)
        default: return nil
        }
    }

    private var canAdvance: Bool {
        if busy { return false }
        if source == .github && selectedRepo == nil && query.contains("/") { return true }
        if choosingDestination { return !destination.trimmingCharacters(in: .whitespaces).isEmpty }
        switch source {
        case .localFolder: return !query.trimmingCharacters(in: .whitespaces).isEmpty
        case .newProject, .gitURL, .github: return leafName != nil
        case nil: return false
        }
    }

    private func advance() async {
        if source == nil {
            if let first = filteredSources.first { open(highlighted.flatMap { filteredSources.indices.contains($0) ? filteredSources[$0] : nil } ?? first) }
            return
        }
        guard canAdvance else { return }
        if source == .github && selectedRepo == nil {
            // Lookup : le chemin owner/repo tapé devient le dépôt choisi.
            selectedRepo = query.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        if choosingDestination || source == .localFolder {
            await submit()
            return
        }
        // Settings > Threads > New projects: clones go under the base folder (by host and owner
        // with Clone into host folders), else the last parent folder used here.
        let cloned = source == .github ? selectedRepo : (source == .gitURL ? query : nil)
        if let cloned, let hostParent = AddProjectDefaults.hostParent(cloning: cloned) {
            browse(hostParent)
        } else if let base = AddProjectDefaults.baseFolder {
            browse((base as NSString).expandingTildeInPath)
        } else {
            browse(parent)
        }
        choosingDestination = true
        inputFocused = true
    }

    private func browse(_ dir: String) {
        browseDir = dir
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        subfolders = items.filter { name in
            guard !name.hasPrefix(".") else { return false }
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: (dir as NSString).appendingPathComponent(name), isDirectory: &isDir) && isDir.boolValue
        }
        .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        destination = abbreviate((dir as NSString).appendingPathComponent(leafName ?? ""))
    }

    private func abbreviate(_ p: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }

    private func expand(_ p: String) -> String { (p.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath }

    private func derivedName(_ url: String) -> String? {
        let t = url.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let last = t.split(whereSeparator: { $0 == "/" || $0 == ":" }).last else { return nil }
        let n = last.hasSuffix(".git") ? String(last.dropLast(4)) : String(last)
        return n.isEmpty ? nil : n
    }

    private func loadRepos() async {
        guard repos.isEmpty else { return }
        reposLoading = true
        defer { reposLoading = false }
        do { repos = try await store.fetchGithubRepos(limit: 200) } catch { self.error = error.localizedDescription }
    }

    private func submit() async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        let dest = expand(destination)
        let destParent = (dest as NSString).deletingLastPathComponent
        let destName = (dest as NSString).lastPathComponent
        do {
            let added: AddedProject
            switch source {
            case .newProject:
                added = try await store.createNewProject(parent: destParent, name: destName)
                parent = destParent
            case .localFolder:
                let path = expand(query)
                if let onUseFolder {
                    guard pathExists(path) else { self.error = "Folder not found."; return }
                    onUseFolder(path); onClose(); return
                }
                if !pathExists(path) { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
                added = try await store.addLocalFolder(path: path)
            case .gitURL, .github:
                // Le clone tourne en arrière-plan, suivi par des toasts (CloneToasts) ; la feuille se ferme.
                let url = source == .github ? (selectedRepo ?? "") : query.trimmingCharacters(in: .whitespaces)
                parent = destParent
                CloneToasts.start(store: store, url: url, parent: destParent, name: destName == derivedName(url) ? nil : destName,
                                  onOpen: onAdded)
                onClose()
                return
            case nil:
                return
            }
            onAdded(added)
            onClose()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// ── Éléments de palette (mesurés sur la palette) ──

enum PaletteColor {
    static func panel(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x010101) : FStyle.hex(0xFFFFFF) }
    static func panelBorder(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xFFFFFF, 0.08) : FStyle.border(s) }
    static func strong(_ s: ColorScheme) -> Color { OnbColor.strong(s) }
    static func muted(_ s: ColorScheme) -> Color { OnbColor.muted(s) }
    static func subtitle(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xA1A1A1, 0.7) : FStyle.textDim(s) }
    static func rowHover(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xF5F5F5, 0.09) : FStyle.hex(0x000000, 0.05) }
    static func kbd(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xF5F5F5, 0.08) : FStyle.hex(0x000000, 0.06) }
    static func chipBorder(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xFFFFFF, 0.11) : FStyle.composerBorder(s) }
    static func footer(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xF5F5F5, 0.025) : FStyle.hex(0x000000, 0.02) }
    static func footerBorder(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xF5F5F5, 0.07) : FStyle.divider(s) }
}

struct PaletteRow: View {
    @Environment(\.colorScheme) private var scheme
    let icon: String
    let title: String
    let subtitle: String
    var highlighted = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: icon).font(.system(size: 12.5)).foregroundStyle(PaletteColor.muted(scheme))
                    .frame(width: 16, height: 16).padding(.top, 2)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: 14)).foregroundStyle(PaletteColor.strong(scheme)).lineLimit(1)
                        .frame(height: 20)
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(PaletteColor.subtitle(scheme)).lineLimit(1)
                        .frame(height: 16)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((hover || highlighted) ? PaletteColor.rowHover(scheme) : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct PaletteFolderRow: View {
    @Environment(\.colorScheme) private var scheme
    let icon: String
    let name: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 12.5)).foregroundStyle(PaletteColor.strong(scheme)).frame(width: 16, height: 16)
                Text(name).font(.system(size: 14)).foregroundStyle(PaletteColor.strong(scheme)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(hover ? PaletteColor.rowHover(scheme) : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct PaletteKbd: View {
    @Environment(\.colorScheme) private var scheme
    var text: String?
    var symbol: String?
    init(text: String) { self.text = text }
    init(symbol: String) { self.symbol = symbol }

    var body: some View {
        Group {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).frame(width: 20)
            } else if let text {
                Text(text).font(.system(size: 12, weight: .regular)).padding(.horizontal, 5)
            }
        }
        .foregroundStyle(PaletteColor.strong(scheme))
        .frame(height: 20)
        .background(PaletteColor.kbd(scheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}
