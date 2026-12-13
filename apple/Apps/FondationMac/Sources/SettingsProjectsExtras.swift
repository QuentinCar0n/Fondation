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

    var body: some View {
        SRow("Project icon", description) {
            HStack(spacing: 8) {
                preview
                SSmallButton("Choose icon") { picking = true }
                    .accessibilityLabel("Choose a project icon")
                    .popover(isPresented: $picking, arrowEdge: .bottom) { picker }
                SSmallButton("Choose file") { chooseFile() }
                    .accessibilityLabel("Choose a project icon file")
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
        if value.hasPrefix("lucide:") { return "\(value.dropFirst(7)) · default" }
        if value.hasPrefix("file:") { return (String(value.dropFirst(5)) as NSString).lastPathComponent }
        return "Automatic"
    }

    @ViewBuilder private var preview: some View {
        if value.hasPrefix("lucide:") {
            LucideIcon(name: String(value.dropFirst(7)), size: 16).foregroundStyle(SettingsColors.strong(scheme)).frame(width: 24, height: 24)
        } else if value.hasPrefix("file:"), let img = NSImage(contentsOfFile: String(value.dropFirst(5))) {
            Image(nsImage: img).resizable().scaledToFit().frame(width: 24, height: 24).clipShape(RoundedRectangle(cornerRadius: 5))
        } else {
            Text(T3.monogram(project.name)).font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.black)
                .frame(width: 24, height: 24).background(T3.badgeTint(for: project.name)).clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose project icon").font(SFont.ui(13, .semibold))
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6), count: 6), spacing: 6) {
                ForEach(ProjectLocalPrefs.iconChoices, id: \.self) { name in
                    Button { set("lucide:\(name)"); picking = false } label: {
                        LucideIcon(name: name, size: 16).frame(width: 32, height: 32)
                            .background(RoundedRectangle(cornerRadius: 6).fill(value == "lucide:\(name)" ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.05)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(name)
                }
            }
            HStack { Spacer(); SSmallButton("Close") { picking = false } }
        }
        .padding(12)
        .accessibilityLabel("Choose project icon")
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .svg, .icns, .ico]
        panel.directoryURL = URL(fileURLWithPath: project.rootPath)
        if panel.runModal() == .OK, let u = panel.url { set("file:\(u.path)") }
    }

    private func set(_ v: String) {
        value = v
        if v.isEmpty { UserDefaults.standard.removeObject(forKey: ProjectLocalPrefs.iconKey(project.id)) }
        else { UserDefaults.standard.set(v, forKey: ProjectLocalPrefs.iconKey(project.id)) }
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
        }
        .onAppear { folders = UserDefaults.standard.stringArray(forKey: ProjectLocalPrefs.foldersKey(project.id)) ?? [] }
        .sheet(isPresented: $adding) { addSheet }
    }

    private var addSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add folder").font(.system(size: 16, weight: .semibold))
            Text("Track a repository or folder anywhere on this project's machine.").font(.system(size: 12.5)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                STextField(placeholder: "Folder path", text: $path, width: 360, mono: true).accessibilityLabel("Folder path")
                SButton("Browse…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK, let u = panel.url { path = u.path }
                }
            }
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
