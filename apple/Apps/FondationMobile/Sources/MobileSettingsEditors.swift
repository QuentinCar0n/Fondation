import SwiftUI
import FondationKit

// Sous-pages de réglages iOS à éditeur : Thread rows (SettingsThreadRowsRouteScreen.tsx + ThreadRowLayoutLanes.tsx),
// fiche projet (SettingsProjectOverviewRouteScreen.tsx) et éditeur de tâche planifiée
// (SettingsScheduledTasksRouteScreen.tsx, SettingsScheduledTaskEditorScreen).

// MARK: - Thread rows

struct MobileThreadRowsSettings: View {
    /// Read by the chat rows (MobileThreadRowLanes.swift).
    @AppStorage(MobilePref.threadRowLayout.key) private var layoutRaw = ""
    @AppStorage(MobilePref.rowSameHeight.key) private var sameHeight = false
    @AppStorage(MobilePref.providerStyle.key) private var providerStyle = "icon"
    @AppStorage(MobilePref.titleForm.key) private var titleForm = "truncate"
    @State private var seed = 0
    @State private var several = false

    private var layout: ThreadRowLayout { MobileThreadRowShows.layout(layoutRaw) }

    private func edit(_ f: (inout ThreadRowLayout) -> Void) {
        var l = layout
        f(&l)
        layoutRaw = l.encoded
    }

    var body: some View {
        let l = layout
        MSPage(spacing: 21) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    MSHeader("Preview")
                    Spacer()
                    Button { seed &+= 1 } label: {
                        Label("Randomize", systemImage: "arrow.clockwise").font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.primary)
                    }
                    .accessibilityLabel("Randomize")
                }
                Picker("Computers", selection: $several) {
                    Text("One environment").tag(false)
                    Text("Multiple environments").tag(true)
                }
                .pickerStyle(.segmented)
                // Aperçu : lignes posées sur le fond, sans carte.
                VStack(spacing: 0) {
                    ForEach(Array(MSPreviewThread.samples(seed: seed).prefix(3).enumerated()), id: \.offset) { i, t in
                        if i > 0 { MSSeparator().padding(.leading, 14) }
                        MSPreviewRow(thread: t, layout: l, several: several, sameHeight: sameHeight, providerName: providerStyle == "icon-name",
                                     titleLines: titleForm == "truncate" ? 1 : 2)
                    }
                }
            }
            MSThreadRowsEditor(layout: l, edit: edit, sameHeight: $sameHeight, providerStyle: $providerStyle, titleForm: $titleForm)
            MSTextButton(label: "Reset to default", disabled: l == .standard && !sameHeight && providerStyle == "icon" && titleForm == "truncate",
                         fullWidth: true) {
                layoutRaw = ""
                sameHeight = false
                providerStyle = "icon"
                titleForm = "truncate"
            }
            .background(MStyle.groupedCard, in: Capsule())
            W4SwipeActionsSection() // [w4] « Swipe actions », lu par la liste des fils
        }
    }
}

/// Fils d'exemple de l'aperçu (mêmes titres et états que l'aperçu).
struct MSPreviewThread {
    let project: String
    let title: String
    let status: String
    let tint: Color
    let pr: String?
    let branch: String
    let remote: Bool

    static let all: [MSPreviewThread] = [
        .init(project: "FD", title: "Add dynamic workflows to mobile", status: "Working 4m", tint: MStyle.sky, pr: "18642", branch: "fondation/mobile-workflows", remote: false),
        .init(project: "WS", title: "Rename the settings sections", status: "Input", tint: MStyle.indigo, pr: nil, branch: "settings-copy", remote: true),
        .init(project: "FD", title: "Fix the flaky deploy check", status: "Done", tint: MStyle.emerald, pr: "18630", branch: "fix/deploy-check", remote: false),
        .init(project: "WS", title: "Upgrade the editor to the new API", status: "Approval", tint: MStyle.warning, pr: "18660", branch: "editor-api", remote: true),
        .init(project: "WS", title: "Review the onboarding copy", status: "Woke", tint: MStyle.warning, pr: nil, branch: "onboarding", remote: false),
    ]

    static func samples(seed: Int) -> [MSPreviewThread] {
        guard seed != 0 else { return all }
        var rng = SplitMix(seed: UInt64(seed))
        return all.shuffled(using: &rng)
    }

    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
}

/// Ligne d'aperçu dessinée selon la disposition choisie.
private struct MSPreviewRow: View {
    let thread: MSPreviewThread
    let layout: MSRowLayoutModel
    let several: Bool
    let sameHeight: Bool
    let providerName: Bool
    var titleLines = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            line(layout.top, primary: true)
            if !layout.middle.isEmpty || sameHeight { line(layout.middle, primary: false) }
            if !layout.bottom.isEmpty || sameHeight { line(layout.bottom, primary: false) }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(thread.title), \(thread.status.components(separatedBy: " ").first ?? thread.status)")
    }

    @ViewBuilder private func line(_ items: [String], primary: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            ForEach(items, id: \.self) { id in item(id) }
            if !items.contains(where: { $0.hasPrefix("spacer") }) { Spacer(minLength: 0) }
            if !layout.top.contains("time") && primary { status }
        }
        .frame(minHeight: primary ? 22 : 16)
    }

    @ViewBuilder private func item(_ id: String) -> some View {
        switch id {
        case "projectIcon":
            Text(thread.project).font(.scaled(9, weight: .bold)).foregroundStyle(MStyle.sky)
                .frame(width: 20, height: 18).background(MStyle.overlay.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
        case "title": Text(thread.title).font(.scaled(16)).lineLimit(titleLines)
        case "time": Spacer(minLength: 4); status
        case "environment":
            if several { Label(thread.remote ? "Studio Mac" : "This Mac", systemImage: "laptopcomputer").font(.scaled(13)).foregroundStyle(MStyle.muted) }
        case "pullRequest":
            if let pr = thread.pr {
                HStack(spacing: 3) {
                    Image(systemName: thread.status == "Done" ? "arrow.triangle.merge" : "arrow.triangle.pull").font(.scaled(11))
                    Text(pr).font(.scaled(13, design: .monospaced))
                }
                .foregroundStyle(thread.status == "Done" ? MStyle.indigo : thread.status.hasPrefix("Working") ? MStyle.emerald : MStyle.muted)
            }
        case "provider":
            HStack(spacing: 3) {
                Image(systemName: "sparkle").font(.scaled(11))
                if providerName { Text("Claude").font(.scaled(13)) }
            }
            .foregroundStyle(MStyle.muted)
        case "projectName": Text("fondation").font(.scaled(13)).foregroundStyle(MStyle.muted)
        case "branch": Label(thread.branch, systemImage: "arrow.triangle.branch").font(.scaled(13)).foregroundStyle(MStyle.muted).lineLimit(1)
        case "subagents": Label("2", systemImage: "person.2").font(.scaled(13)).foregroundStyle(MStyle.muted)
        case "issues": Label("+2", systemImage: "smallcircle.filled.circle").font(.scaled(13)).foregroundStyle(MStyle.muted)
        default: Spacer(minLength: 4)
        }
    }

    /// Icônes de statut de l'aperçu (Working, Input, Done, Approval, Woke).
    static func statusIcon(_ status: String) -> String {
        if status.hasPrefix("Working") { return "circle.dotted" }
        switch status {
        case "Input": return "text.bubble"
        case "Done": return "checkmark.circle"
        case "Approval": return "exclamationmark.shield"
        case "Woke": return "alarm"
        default: return "circle"
        }
    }

    private var status: some View {
        HStack(spacing: 4) {
            Image(systemName: Self.statusIcon(thread.status)).font(.scaled(12, weight: .semibold))
            Text(thread.status).font(.scaled(13, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(thread.tint).fixedSize()
    }
}

// MARK: - Fiche projet (SettingsProjectOverviewRouteScreen.tsx, ProjectRepositoriesSection.tsx)

/// Dépôt trouvé par GET /api/projects/{id}/repositories.
struct MSProjectRepo: Decodable, Hashable {
    let name: String
    let relativePath: String
    let repositoryPath: String
    enum CodingKeys: String, CodingKey { case name, relativePath = "relative_path", repositoryPath = "repository_path" }
}

struct MobileProjectOverview: View {
    @Bindable var store: FondationStoreViewModel
    let project: Project
    @State private var draft: String?
    @State private var prefs = MSServerPrefs()
    @State private var confirmRemove = false
    @State private var confirmRemoveCheckout = false
    @State private var repos: [MSProjectRepo] = []
    @State private var tracked: [String] = []
    @State private var reposLoaded = false
    @State private var removingFolder: MSProjectRepo?
    @State private var error: (String, String)?
    static let maxFolders = 128

    private var trackedKey: String { "project.\(project.id).folders" }

    var body: some View {
        let host: String = msHostLabel(store)
        let checkouts = 1
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        return alerts(page(host: host, checkouts: checkouts), host: host, checkouts: checkouts)
    }

    private func page(host: String, checkouts: Int) -> some View {
        MSPage(spacing: 21) {
            projectHeader(checkouts)
            nameSection
            organizeSection
            checkoutsSection(host)
            repositoriesSection(host)
            MSSection("Remove this project everywhere", footer: "Files on disk are not touched.") {
                MSActionRow(icon: "trash", label: "Remove project", hint: "Deletes the project entry and its threads. Files on disk are not touched.", danger: true, chevron: false) {
                    // Vérifie l'accès avant toute confirmation. Réglage de test `project-fail` : accès refusé.
                    if MSTest.on("project-fail") { error = ("Failed to remove project", msRemovalDeniedMessage(store)) } else { confirmRemove = true }
                }
            }
        }
    }

    private func projectHeader(_ checkouts: Int) -> some View {
        let checkoutsText: String = checkouts == 1 ? "1 checkout" : "\(checkouts) checkouts"
        return HStack(spacing: 12) {
            Text(project.monogram).font(.scaled(15, weight: .bold)).foregroundStyle(MStyle.sky)
                .frame(width: 44, height: 44).background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.scaled(21, weight: .semibold))
                Text(checkoutsText).font(MSType.footnote).foregroundStyle(MStyle.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var nameBinding: Binding<String> {
        let name: String = draft ?? project.name
        return Binding(get: { name }, set: { draft = $0 })
    }

    private var nameSection: some View {
        MSSection("Project name") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    TextField("Project name", text: nameBinding)
                        .submitLabel(.done).onSubmit(save)
                        .padding(.horizontal, 12).frame(minHeight: 44)
                        .msInnerField()
                        .accessibilityLabel("Project name")
                    if let d = draft, !d.trimmingCharacters(in: .whitespaces).isEmpty, d != project.name {
                        Button("Save", action: save).buttonStyle(.bordered).accessibilityLabel("Save project name")
                    }
                }
            }
            .padding(MSMetrics.innerPad)
        }
    }

    private var pinnedBinding: Binding<Bool> {
        Binding(get: { prefs.values["project.\(project.id).pinned"] ?? false }, set: { organize("pinned", $0) })
    }

    private var organizeSection: some View {
        let archived: Bool = prefs.values["project.\(project.id).archived"] ?? false
        let archiveLabel: String = archived ? "Unarchive project" : "Archive project"
        let archiveText: String = archived ? "Hidden from project pickers. Threads and files are kept." : "Hides the project from project pickers. Threads and files are kept."
        let organizeFooter: String? = store.isConnected ? nil : "Connect every machine with this project to change Pin."
        return MSSection("Organize", footer: organizeFooter) {
            // L'épingle vit sur chaque machine du projet ; hors connexion, elle ne peut pas changer.
            MSSwitch(icon: "pin", label: "Pin", hint: "Pinned projects come first in project pickers.",
                     isOn: pinnedBinding, disabled: !store.isConnected)
            MSActionRow(icon: "archivebox", label: archiveLabel, hint: archiveText, value: archived ? "Archived" : nil,
                        separated: true, chevron: false) { organize("archived", !archived) }
        }
    }

    private func checkoutsSection(_ host: String) -> some View {
        MSSection("Checkouts") {
            VStack(alignment: .leading, spacing: 2) {
                Text(host).font(MSType.body)
                Text(project.rootPath).font(MSType.footnote).foregroundStyle(MStyle.muted).textSelection(.enabled)
            }
            .padding(.horizontal, 16).padding(.vertical, 11).frame(maxWidth: .infinity, alignment: .leading)
            MSActionRow(icon: "minus.circle", label: "Remove checkout", hint: "Deletes the selected machine's checkout entries and their threads. Other machines and files on disk are not touched.",
                        separated: true, danger: true, chevron: false) { confirmRemoveCheckout = true }
                .accessibilityLabel("Remove checkout \(project.rootPath)")
        }
    }

    private var removingFolderShown: Binding<Bool> {
        Binding(get: { removingFolder != nil }, set: { if !$0 { removingFolder = nil } })
    }
    private var errorShown: Binding<Bool> {
        Binding(get: { error != nil }, set: { if !$0 { error = nil } })
    }

    private func alerts<V: View>(_ content: V, host: String, checkouts: Int) -> some View {
        let environments: String = checkouts == 1 ? "1 environment" : "\(checkouts) environments"
        let errorTitle: String = error?.0 ?? ""
        let errorMessage: String = error?.1 ?? ""
        return content
            .alert("Remove project", isPresented: $confirmRemove) {
                Button("Cancel", role: .cancel) {}
                Button("Remove project", role: .destructive) { remove() }
            } message: { Text("Remove “\(project.name)” and its threads from \(environments)? Files on disk are not touched.") }
            .alert("Remove checkout", isPresented: $confirmRemoveCheckout) {
                Button("Cancel", role: .cancel) {}
                Button("Remove checkout", role: .destructive) { remove() }
            } message: { Text("Remove the checkout \(project.rootPath) on \(host) and its threads? Files on disk are not touched.") }
            .alert("Remove folder", isPresented: removingFolderShown, presenting: removingFolder) { f in
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) { Task { await setTracked(tracked.filter { $0 != f.repositoryPath }) } }
            } message: { f in Text("Agents in this project stop working in \(f.name). Files on disk are not touched.") }
            .alert(errorTitle, isPresented: errorShown) { Button("OK", role: .cancel) {} } message: { Text(errorMessage) }
            .task(id: project.id) {
                prefs.loaded = false
                await prefs.load(store, bools: ["project.\(project.id).pinned": false, "project.\(project.id).archived": false])
                await loadRepos()
            }
    }

    @ViewBuilder private func repositoriesSection(_ host: String) -> some View {
        let nested = repos.filter { $0.relativePath != "." }
        MSSection("Repositories · \(host)") {
            ForEach(Array(repos.enumerated()), id: \.element) { i, r in
                let isRoot = r.relativePath == "."
                let isTracked = isRoot || tracked.contains(r.repositoryPath)
                VStack(spacing: 0) {
                    if i > 0 { MSSeparator(icon: true) }
                    MSRowLayout(icon: "folder", label: r.name, detail: isRoot ? project.defaultBranch : r.relativePath) {
                        if !isRoot {
                            if isTracked {
                                Button { removingFolder = r } label: { Image(systemName: "minus.circle").foregroundStyle(MStyle.danger) }
                                    .buttonStyle(.plain).accessibilityLabel("Remove \(r.name) from the project")
                            } else {
                                Button { add(r) } label: { Image(systemName: "plus.circle").foregroundStyle(MStyle.primary) }
                                    .buttonStyle(.plain).accessibilityLabel("Add \(r.name)")
                            }
                        }
                    }
                }
            }
            if repos.isEmpty {
                MSRowLayout(icon: "folder", label: (project.rootPath as NSString).lastPathComponent, detail: project.defaultBranch)
            }
            // FOLDER_STATE_LABELS missing : dossier suivi que le démon ne trouve plus sur le disque.
            ForEach(tracked.filter { p in reposLoaded && !repos.contains { $0.repositoryPath == p } }, id: \.self) { path in
                MSSeparator(icon: true)
                MSRowLayout(icon: "folder.badge.questionmark", label: (path as NSString).lastPathComponent, detail: "Missing") {
                    Button { Task { await setTracked(tracked.filter { $0 != path }) } } label: { Image(systemName: "minus.circle").foregroundStyle(MStyle.danger) }
                        .buttonStyle(.plain).accessibilityLabel("Remove \((path as NSString).lastPathComponent) from the project")
                }
            }
            if nested.isEmpty { EmptyView() }
        }
    }

    private func add(_ r: MSProjectRepo) {
        // Réglage de test `repos-max3` : plafond abaissé à 3 dossiers pour capturer l'alerte.
        let maxFolders = MSTest.on("repos-max3") ? 3 : Self.maxFolders
        guard tracked.count < maxFolders else {
            error = ("Too many folders", "A project can cover up to \(maxFolders) folders.")
            return
        }
        Task { await setTracked(tracked + [r.repositoryPath]) }
    }

    private func setTracked(_ list: [String]) async {
        if !MSTest.on("repos-fail"), await store.putKV(trackedKey, json: (try? JSONEncoder().encode(list)) ?? Data()) {
            tracked = list
        } else {
            error = ("Failed to update repositories", "An error occurred.")
        }
    }

    private func loadRepos() async {
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/projects/\(project.id)/repositories"))
        req.timeoutInterval = 15
        if let (d, _) = try? await DaemonClient.shared.data(for: req), let list = try? JSONDecoder().decode([MSProjectRepo].self, from: d) { repos = list; reposLoaded = true }
        if let d = await store.fetchKV(trackedKey), let list = try? JSONDecoder().decode([String].self, from: d) { tracked = list }
    }

    /// Organize : un refus d'accès (403) donne « Failed to update project / This connection can no longer
    /// change it. », tout autre échec « Failed to update "<projet>" / An error occurred. ». L'état revient en arrière.
    private func organize(_ field: String, _ value: Bool) {
        let key = "project.\(project.id).\(field)"
        let before = prefs.values[key] ?? false
        prefs.values[key] = value
        Task {
            let code = await store.putKVStatus("settings.\(key)", json: (try? JSONEncoder().encode(value)) ?? Data())
            guard !(200..<300).contains(code) else { return }
            prefs.values[key] = before
            error = code == 403 ? ("Failed to update project", "This connection can no longer change it.")
                : ("Failed to update \"\(project.name)\"", "An error occurred.")
        }
    }

    /// 403 = « Failed to remove project / This connection cannot change projects in <env>. »,
    /// autre échec (projet toujours là) = « Failed to remove "<projet>" / An error occurred. ».
    private func remove() {
        let denied = msRemovalDeniedMessage(store)
        Task {
            let code = await store.deleteProject(project.id)
            if code == 403 { error = ("Failed to remove project", denied) ; return }
            if !(200..<300).contains(code) || store.shell?.projects.contains(where: { $0.id == project.id }) == true {
                error = ("Failed to remove \"\(project.name)\"", "An error occurred.")
                return
            }
            MSFilter.shared.projectId = nil
        }
    }

    private func save() {
        guard let d = draft?.trimmingCharacters(in: .whitespaces), !d.isEmpty, d != project.name else { return }
        Task {
            // Réglage de test `project-fail` : le renommage n'est pas envoyé et échoue.
            if !MSTest.on("project-fail") { await store.updateProject(project.id, name: d) }
            if store.shell?.projects.first(where: { $0.id == project.id })?.name == d { draft = nil }
            else { error = ("Failed to update \"\(project.name)\"", "An error occurred.") }
        }
    }
}

// MARK: - Éditeur de tâche planifiée

struct MobileScheduledTaskEditor: View {
    @Bindable var store: FondationStoreViewModel
    let task: ScheduledTask?
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var prompt = ""
    @State private var projectId = ""
    @State private var providerId = ""
    @State private var runIn = "worktree"
    @State private var interval: UInt64 = 86_400
    @State private var loaded = false
    @State private var saving = false
    @State private var confirmDiscard = false
    @State private var incomplete = false

    private static let intervals: [(UInt64, String)] = [(3_600, "Every hour"), (86_400, "Every day"), (604_800, "Every week")]

    private var hasChanges: Bool {
        guard let t = task else { return !title.isEmpty || !prompt.isEmpty }
        return t.title != title || t.prompt != prompt || t.projectId != projectId || t.providerInstanceId != providerId || t.intervalSecs != interval
    }

    var body: some View {
        let projects = store.shell?.projects ?? []
        MSPage(spacing: 21) {
            MSSection {
                MSRowLayout(icon: "laptopcomputer", label: "Runs on", detail: msHostLabel(store))
            }
            MSSection("Task") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Name").font(MSType.footnoteMedium).foregroundStyle(MStyle.muted)
                    TextField("Check for issues", text: $title).accessibilityLabel("Name")
                        .padding(.horizontal, 12).frame(minHeight: 44)
                        .msInnerField()
                    Text("Prompt").font(MSType.footnoteMedium).foregroundStyle(MStyle.muted).padding(.top, 4)
                    TextField("What should the agent do on each run?", text: $prompt, axis: .vertical).lineLimit(4...10)
                        .accessibilityLabel("Prompt")
                        .padding(12)
                        .msInnerField()
                }
                .padding(MSMetrics.innerPad)
            }
            MSSection("Context") {
                Menu {
                    ForEach(store.userProjects) { p in MSMenuCheck(title: p.name, on: projectId == p.id) { projectId = p.id } }
                } label: {
                    MSRowLayout(icon: "folder", label: "Project", detail: projects.first { $0.id == projectId }?.name ?? (projects.isEmpty ? "No projects available" : "Choose project"))
                        .contentShape(Rectangle())
                }
                .buttonStyle(MSPressStyle())
                MSSeparator()
                Menu {
                    ForEach(store.providers) { p in MSMenuCheck(title: p.label, on: providerId == p.instanceId) { providerId = p.instanceId } }
                } label: {
                    MSRowLayout(icon: "cpu", label: "Model", detail: store.providers.first { $0.instanceId == providerId }?.label ?? (store.providers.isEmpty ? "No models available" : "Choose model"))
                        .contentShape(Rectangle())
                }
                .buttonStyle(MSPressStyle())
            }
            MSSection("Workspace") {
                Menu {
                    MSMenuCheck(title: "New worktree", on: runIn == "worktree") { runIn = "worktree" }
                    MSMenuCheck(title: "Project checkout", on: runIn == "checkout") { runIn = "checkout" }
                } label: {
                    MSRowLayout(icon: "square.on.square", label: "Run in", detail: runIn == "worktree" ? "New worktree" : "Project checkout").contentShape(Rectangle())
                }
                .buttonStyle(MSPressStyle())
            }
            MSSection("Schedule") {
                MSChoiceGroup(options: Self.intervals.map { ($0.0, $0.1, nil) }, selection: interval) { interval = $0 }
            }
        }
        .navigationTitle(task == nil ? "New scheduled task" : "Edit scheduled task")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(hasChanges)
        .toolbar {
            if hasChanges {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { confirmDiscard = true } }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save", action: save).disabled(saving || !hasChanges)
            }
        }
        .confirmationDialog("Discard changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        } message: { Text("Your unsaved changes will be lost.") }
        .alert("Incomplete task", isPresented: $incomplete) { Button("OK", role: .cancel) {} } message: {
            Text("Add a name, prompt, project, model, valid schedule, and checkout path if needed.")
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let t = task {
                title = t.title; prompt = t.prompt; projectId = t.projectId; providerId = t.providerInstanceId; interval = t.intervalSecs
            } else {
                projectId = MSFilter.shared.projectId.flatMap { isBotProject($0) ? nil : $0 } ?? store.userProjects.first?.id ?? ""
                providerId = store.settings?.defaultProviderInstanceId ?? store.providers.first?.instanceId ?? ""
            }
        }
    }

    private func save() {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines), text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !text.isEmpty, !projectId.isEmpty, !providerId.isEmpty else { incomplete = true; return }
        saving = true
        Task {
            if var t = task {
                t.title = name; t.prompt = text; t.projectId = projectId; t.providerInstanceId = providerId; t.intervalSecs = interval
                await store.upsertSchedule(t)
            } else {
                await store.addScheduledTask(projectId: projectId, title: name, prompt: text, intervalSecs: interval)
            }
            saving = false
            dismiss()
        }
    }
}

/// Le nom de l'environnement quand il est connu, sinon « this environment ».
/// Fondation : le nom vient de `environment.hostname` ; vide ou absent veut dire inconnu.
@MainActor
func msRemovalDeniedMessage(_ store: FondationStoreViewModel) -> String {
    let name = store.shell?.environment.hostname.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return name.isEmpty
        ? "This connection cannot change projects in this environment."
        : "This connection cannot change projects in \(name)."
}
