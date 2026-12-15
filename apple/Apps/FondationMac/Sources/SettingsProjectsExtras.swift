import SwiftUI
import AppKit
import FondationKit

// Lignes de la page Settings › Projects reprises de T3 (_chat.settings.projects) :
// Project icon, Archive, Checkouts (règle de regroupement), Repositories (Add folder), Import from t3.json.
// Préférences locales par projet (UserDefaults), comme les autres réglages de projet de Fondation.

enum ProjectLocalPrefs {
    static func iconKey(_ id: String) -> String { "pref.project.icon.\(id)" }
    static func archivedKey(_ id: String) -> String { "pref.project.archived.\(id)" }
    static func groupingKey(_ id: String) -> String { "pref.project.grouping.\(id)" }
    static func foldersKey(_ id: String) -> String { "pref.project.folders.\(id)" }

    static let groupingLabels: [(String, String)] = [
        ("repository", "Group by repository"), ("repository_path", "Group by repository path"), ("separate", "Keep separate"),
    ]
    static func groupingLabel(_ v: String) -> String { groupingLabels.first { $0.0 == v }?.1 ?? v }

    /// Icônes proposées par "Choose icon" (sous-ensemble Lucide présent dans l'app).
    static let iconChoices = ["folder", "terminal", "globe", "smartphone", "server", "flask-conical", "book-open", "shield-check", "file-text", "sparkles", "plug", "palette"]
}

/// Ligne "Project icon" : aperçu, Choose icon, Choose file, reset.
struct ProjectIconRow: View {
    @Environment(\.colorScheme) private var scheme
    let project: Project
    @State private var value: String = ""
    @State private var picking = false
    @State private var choosingIcon = false
    @State private var imageQuery = ""
    @State private var images: [String]?

    var body: some View {
        SRow("Project icon", description) {
            HStack(spacing: 8) {
                preview
                SSmallButton("Choose icon") { choosingIcon = true }
                    .accessibilityLabel("Choose a project icon")
                    .sheet(isPresented: $choosingIcon) {
                        ProjectIconPickerSheet(projectName: project.name, current: ProjectIconChoice(value),
                                               onSave: { set($0.raw) }, onClose: { choosingIcon = false })
                    }
                SSmallButton("Choose file") { picking = true }
                    .accessibilityLabel("Choose a project icon file")
                    .popover(isPresented: $picking, arrowEdge: .bottom) { picker }
            }
        }
        .titleExtra {
            if !value.isEmpty {
                SIconButton(icon: "rotate-ccw", size: 20, iconSize: 12, label: "Reset project icon to default") { set("") }
            }
        }
        .onAppear { value = UserDefaults.standard.string(forKey: ProjectLocalPrefs.iconKey(project.id)) ?? "" }
    }

    private var description: String {
        switch ProjectIconChoice(value) {
        case .lucide(let n, _): return n
        case .emoji: return "Emoji"
        case .monogram: return "Monogram"
        case .file(let p): return (p as NSString).lastPathComponent
        case nil: return "Automatic"
        }
    }

    @ViewBuilder private var preview: some View {
        if let c = ProjectIconChoice(value) {
            ProjectIconGlyph(name: project.name, size: 24, choice: c)
        } else {
            ProjectIconView(projectId: project.id, name: project.name, size: 24)
        }
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Image in this project").font(SFont.ui(13, .semibold))
            TextField("Search image files…", text: $imageQuery)
                .textFieldStyle(.plain).font(SFont.ui(12)).padding(.horizontal, 8).frame(height: 26).sField()
                .accessibilityLabel("Search image files…")
            VStack(alignment: .leading, spacing: 2) {
                let found = (images ?? []).filter { imageQuery.isEmpty || $0.localizedCaseInsensitiveContains(imageQuery) }
                ForEach(found.prefix(8), id: \.self) { rel in
                    Button { set("file:\(project.rootPath)/\(rel)"); picking = false } label: {
                        Text(rel).font(.system(size: 11.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if images == nil { SMuted("Loading…") } else if found.isEmpty { SMuted("No image files found.") }
            }
            .frame(width: 220, alignment: .leading)
            HStack { SSmallButton("Browse…") { picking = false; chooseFile() }; Spacer(); SSmallButton("Close") { picking = false } }
        }
        .padding(12)
        .task {
            let root = project.rootPath
            images = await Task.detached { ProjectImageFiles.find(in: root) }.value
        }
        .accessibilityLabel("Choose a project icon file")
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .svg, .icns, .ico]
        panel.directoryURL = URL(fileURLWithPath: project.rootPath)
        guard panel.runModal() == .OK, let u = panel.url else { return }
        guard NSImage(contentsOf: u) != nil else {
            ToastCenter.shared.show(.error, "Could not open image picker", description: "\(u.lastPathComponent) is not an image Fondation can read.")
            return
        }
        set("file:\(u.path)")
    }

    private func set(_ v: String) {
        value = v
        if v.isEmpty {
            UserDefaults.standard.removeObject(forKey: ProjectLocalPrefs.iconKey(project.id))
            UserDefaults.standard.removeObject(forKey: ProjectIconChoice.byNameKey(project.name))
        } else {
            UserDefaults.standard.set(v, forKey: ProjectLocalPrefs.iconKey(project.id))
            UserDefaults.standard.set(v, forKey: ProjectIconChoice.byNameKey(project.name))
        }
    }
}

/// Ligne "Archive" : cache le projet des sélecteurs, threads et fichiers conservés.
struct ProjectArchiveRow: View {
    let project: Project
    @State private var archived = false

    var body: some View {
        SRow("Archive", archived ? "Hidden from project pickers. Threads and files are kept." : "Hides the project from project pickers. Threads and files are kept.") {
            SButton(archived ? "Unarchive" : "Archive") {
                archived.toggle()
                UserDefaults.standard.set(archived, forKey: ProjectLocalPrefs.archivedKey(project.id))
            }
        }
        .onAppear { archived = UserDefaults.standard.bool(forKey: ProjectLocalPrefs.archivedKey(project.id)) }
    }
}

/// Section "Checkouts" : une ligne par checkout avec sa règle de regroupement.
struct ProjectCheckoutsSection: View {
    let project: Project
    let environmentName: String
    let environmentId: String
    private let globalGrouping = "repository"
    @State private var tick = 0

    var body: some View {
        SSection("Checkouts", subtitle: "Grouping rule decides how each checkout joins project groups in the sidebar. Changing it can move a checkout to a different project.") {
            SRow(environmentName, project.rootPath) {
                SPicker(value: Binding(get: { tick >= 0 ? (UserDefaults.standard.string(forKey: ProjectLocalPrefs.groupingKey(project.id)) ?? "inherit") : "inherit" },
                                       set: { v in
                                           if v == "inherit" { UserDefaults.standard.removeObject(forKey: ProjectLocalPrefs.groupingKey(project.id)) }
                                           else { UserDefaults.standard.set(v, forKey: ProjectLocalPrefs.groupingKey(project.id)) }
                                           tick += 1
                                       }),
                        options: [("inherit", "Default (\(ProjectLocalPrefs.groupingLabel(globalGrouping)))")] + ProjectLocalPrefs.groupingLabels,
                        width: 230, label: "Grouping rule for \(project.rootPath) on \(environmentName) (\(environmentId))")
            }
        }
    }
}

/// Section "Repositories" : dossier racine + dossiers ajoutés (Add folder / Remove).
struct ProjectRepositoriesSection: View {
    @Environment(\.colorScheme) private var scheme
    let project: Project
    let environmentName: String
    @State private var folders: [String] = []
    @State private var adding = false
    @State private var path = ""
    @State private var entries: [String]?
    @State private var suggested: [String] = []
    /// Le parcours des dossiers lit le disque de ce Mac : impossible pour un environnement distant.
    var canBrowse = true

    var body: some View {
        SSection("Repositories", subtitle: "Repositories inside this folder are part of the project as soon as they are there. Add a folder to bring in one from somewhere else.", accessory: {
            SSmallButton("Add folder", icon: "plus") { path = ""; adding = true }
        }) {
            SRow(environmentName, project.rootPath) {
                SButton("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.rootPath)]) }
            }
            ForEach(folders, id: \.self) { f in
                SRow((f as NSString).lastPathComponent, f) {
                    SButton("Remove") { folders.removeAll { $0 == f }; save() }
                }
            }
            ForEach(suggested.filter { !folders.contains($0) }, id: \.self) { f in
                let name = (f as NSString).lastPathComponent
                SRow(name, f) {
                    SIconButton(icon: "plus", label: "Add \(name) to the project") { folders.append(f); save() }
                }
                .titleExtra {
                    Text("In workspace file").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                        .padding(.horizontal, 6).frame(height: 18)
                        .overlay(Capsule().stroke(SettingsColors.divider(scheme)))
                }
            }
        }
        .onAppear {
            folders = UserDefaults.standard.stringArray(forKey: ProjectLocalPrefs.foldersKey(project.id)) ?? []
            suggested = ProjectWorkspaceFile.folders(in: project.rootPath)
        }
        .sheet(isPresented: $adding) { addSheet }
    }

    private var addSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add folder").font(.system(size: 16, weight: .semibold))
            Text("Track a repository or folder anywhere on this project's machine.").font(.system(size: 12.5)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                STextField(placeholder: "/path/to/repository", text: $path, width: 360, mono: true).accessibilityLabel("Folder path")
                SButton("Browse…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK, let u = panel.url { path = u.path }
                }
            }
            browseList
            HStack {
                Spacer()
                SButton("Cancel") { adding = false }
                SButton("Add", prominent: true) {
                    let p = (path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
                    guard p.hasPrefix("/"), !folders.contains(p) else { NSSound.beep(); return }
                    folders.append(p); save(); adding = false
                }
            }
        }
        .padding(20)
    }

    private func save() { UserDefaults.standard.set(folders, forKey: ProjectLocalPrefs.foldersKey(project.id)) }

    /// Dossiers du répertoire tapé (T3 `ProjectRepositoriesSettings` : 8 suggestions puis « N more »).
    @ViewBuilder private var browseList: some View {
        let limit = 8
        let (dir, prefix) = Self.split(path)
        let matches = (entries ?? []).filter { prefix.isEmpty || $0.lowercased().hasPrefix(prefix.lowercased()) }
        VStack(alignment: .leading, spacing: 2) {
            if !canBrowse {
                SMuted("This connection cannot browse folders. Enter an absolute path.")
            } else if entries == nil {
                SMuted("Loading folders…")
            } else {
                ForEach(matches.prefix(limit), id: \.self) { name in
                    Button { path = (dir as NSString).appendingPathComponent(name) + "/" } label: {
                        HStack(spacing: 6) {
                            LucideIcon(name: "folder", size: 13).foregroundStyle(SettingsColors.muted(scheme))
                            Text(name).font(SFont.ui(12.5)).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                let hiddenCount = max(0, matches.count - limit)
                if hiddenCount > 0 { SMuted("\(hiddenCount) more. Keep typing to narrow the list.") }
            }
        }
        .frame(minHeight: 120, alignment: .top)
        .task(id: dir) {
            guard canBrowse else { return }
            entries = nil
            let target = (dir as NSString).expandingTildeInPath
            entries = await Task.detached { Self.directories(in: target) }.value
        }
    }

    static func split(_ raw: String) -> (String, String) {
        let p = raw.isEmpty ? "~/" : raw
        if p.hasSuffix("/") { return (p, "") }
        return ((p as NSString).deletingLastPathComponent, (p as NSString).lastPathComponent)
    }

    nonisolated static func directories(in dir: String) -> [String] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        return items.filter { name in
            var isDir: ObjCBool = false
            return !name.hasPrefix(".") && fm.fileExists(atPath: (dir as NSString).appendingPathComponent(name), isDirectory: &isDir) && isDir.boolValue
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

/// Dossiers listés par un fichier `*.code-workspace` à la racine du projet (T3 « In workspace file »).
enum ProjectWorkspaceFile {
    static func folders(in root: String) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        var out: [String] = []
        for n in names where n.hasSuffix(".code-workspace") {
            guard let data = fm.contents(atPath: (root as NSString).appendingPathComponent(n)),
                  let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any],
                  let list = obj["folders"] as? [[String: Any]] else { continue }
            for f in list {
                guard let rel = f["path"] as? String else { continue }
                let abs = rel.hasPrefix("/") ? rel : ((root as NSString).appendingPathComponent(rel) as NSString).standardizingPath
                if abs != root, !out.contains(abs), fm.fileExists(atPath: abs) { out.append(abs) }
            }
        }
        return out
    }
}

/// Images du projet proposées comme icône (T3 `ProjectFaviconPickerDialog`, « Search image files… »).
enum ProjectImageFiles {
    static func find(in root: String) -> [String] {
        let exts: Set<String> = ["png", "svg", "ico", "icns", "jpg", "jpeg", "webp"]
        let skip: Set<String> = ["node_modules", ".git", "target", "build", "dist", ".build", "DerivedData"]
        guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isDirectoryKey],
                                                     options: [.skipsHiddenFiles]) else { return [] }
        var out: [String] = []
        for case let u as URL in e {
            if skip.contains(u.lastPathComponent) { e.skipDescendants(); continue }
            if e.level > 4 { e.skipDescendants(); continue }
            if exts.contains(u.pathExtension.lowercased()) {
                out.append(String(u.path.dropFirst(root.count + 1)))
                if out.count >= 400 { break }
            }
        }
        return out.sorted { $0.count < $1.count }
    }
}

/// Lit les actions déclarées par le checkout (t3.json ou fondation.json : `actions` [{name, command}] ou `scripts` {nom: commande}).
enum ProjectT3Json {
    static func actions(in root: String) -> [ProjectAction]? {
        for name in ["t3.json", "fondation.json"] {
            let url = URL(fileURLWithPath: root).appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            var out: [ProjectAction] = []
            if let list = obj["actions"] as? [[String: Any]] {
                for a in list {
                    let cmd = (a["command"] as? String) ?? (a["run"] as? String) ?? ""
                    guard !cmd.isEmpty else { continue }
                    out.append(ProjectAction(name: (a["name"] as? String) ?? cmd, command: cmd, shortcut: (a["shortcut"] as? String) ?? ""))
                }
            }
            // Format T3 (t3ProjectFile.ts) : `scripts` est une liste d'objets.
            if let list = obj["scripts"] as? [[String: Any]] {
                for a in list {
                    guard let cmd = a["command"] as? String, !cmd.isEmpty else { continue }
                    out.append(ProjectAction(name: (a["name"] as? String) ?? cmd, command: cmd, shortcut: (a["keybinding"] as? String) ?? "",
                                             runOnSettle: (a["runOnSettle"] as? Bool) == true ? true : nil, previewUrl: a["previewUrl"] as? String))
                }
            }
            if let scripts = obj["scripts"] as? [String: Any] {
                for (k, v) in scripts.sorted(by: { $0.key < $1.key }) {
                    if let cmd = v as? String { out.append(ProjectAction(name: k, command: cmd)) }
                }
            }
            return out
        }
        return nil
    }
}
