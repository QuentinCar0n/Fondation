import FondationKit
import SwiftUI

// [ios-screens] Assistant "Add project" (features/projects/AddProjectScreen.tsx, routes AddProject,
// AddProjectNew, AddProjectLocal, AddProjectRepository, AddProjectDestination) :
// - Source : "Add project", état "No computer connected" + "Add computer", lignes "New project",
//   "Folder on your computer", "Git URL", "GitHub repository" (une ligne chacune, une deuxième si refusé).
// - New : "Project name", "Creates <path> on <env>" / "Goes in <root> on <env>", "Create project".
// - Local : "Folder on <computer>" (~/projects/my-app), "Browse folders", "..", "Use folder" en bas.
// - Repository : champ URL ou owner/repo, "Continue" / "Lookup repository".
// - Destination : "Clone destination", navigateur de dossiers, "Clone project".
// API du démon : /api/sources/{new-project,local,clone,github-repos,browse}.

struct MobileBrowseListing: Decodable, Equatable {
    struct Entry: Decodable, Equatable, Identifiable { let name: String; let path: String; var id: String { path } }
    let path: String
    let parent: String?
    let home: String
    let exists: Bool
    let entries: [Entry]
}

private struct MobileAddedProject: Decodable { let project_id: String; let root_path: String; let name: String }

enum MobileAddProjectAPI {
    static func browse(_ base: URL, path: String?) async -> MobileBrowseListing? {
        var c = URLComponents(url: base.appendingPathComponent("api/sources/browse"), resolvingAgainstBaseURL: false)
        if let path { c?.queryItems = [URLQueryItem(name: "path", value: path)] }
        guard let u = c?.url, let (d, r) = try? await DaemonClient.shared.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(MobileBrowseListing.self, from: d)
    }

    /// POST JSON ; renvoie (id du projet, message d'erreur).
    static func post(_ base: URL, _ path: String, _ body: [String: Any]) async -> (String?, String?) {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 620
        guard let (d, r) = try? await DaemonClient.shared.data(for: req) else { return (nil, "Could not reach the computer.") }
        if (r as? HTTPURLResponse)?.statusCode == 200, let p = try? JSONDecoder().decode(MobileAddedProject.self, from: d) { return (p.project_id, nil) }
        return (nil, String(data: d, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "Request failed.")
    }

    /// POST /api/shell/threads/<id>/move ; renvoie le message d'erreur, nil si le fil a bougé.
    static func moveThread(_ base: URL, threadId: String, projectId: String) async -> String? {
        var req = URLRequest(url: base.appendingPathComponent("api/shell/threads/\(threadId)/move"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["project_id": projectId])
        guard let (d, r) = try? await DaemonClient.shared.data(for: req) else { return "Could not reach the computer." }
        if (r as? HTTPURLResponse)?.statusCode == 200 { return nil }
        return String(data: d, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "Request failed."
    }

    /// [ios-thread] Dossier de travail d'un fil (« Change project folder » / « Choose folder »).
    static func setWorkspaceFolder(_ base: URL, threadId: String, mode: String, path: String) async -> String? {
        var req = URLRequest(url: base.appendingPathComponent("api/threads/\(threadId)/workspace-folder"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["mode": mode, "path": path])
        guard let (d, r) = try? await DaemonClient.shared.data(for: req) else { return "Could not reach the computer." }
        if (r as? HTTPURLResponse)?.statusCode == 200 { return nil }
        return String(data: d, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "Could not change the workspace."
    }

    static func ghAvailable(_ base: URL) async -> Bool {
        var c = URLComponents(url: base.appendingPathComponent("api/sources/github-repos"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "limit", value: "1")]
        guard let u = c?.url, let (_, r) = try? await DaemonClient.shared.data(from: u) else { return false }
        return (r as? HTTPURLResponse)?.statusCode == 200
    }

    struct GitHubRepository: Decodable { let nameWithOwner: String; let url: String
        enum CodingKeys: String, CodingKey { case nameWithOwner = "name_with_owner", url } }
    struct LookupError: Error { let text: String }

    /// "Lookup repository" : GET /api/sources/github-repo?repo=owner/repo.
    static func lookupGitHub(_ base: URL, repo: String) async -> Result<GitHubRepository, LookupError> {
        var c = URLComponents(url: base.appendingPathComponent("api/sources/github-repo"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "repo", value: repo)]
        guard let u = c?.url, let (d, r) = try? await DaemonClient.shared.data(from: u) else {
            return .failure(LookupError(text: "Could not reach the computer."))
        }
        if (r as? HTTPURLResponse)?.statusCode == 200, let v = try? JSONDecoder().decode(GitHubRepository.self, from: d) { return .success(v) }
        let text = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .failure(LookupError(text: text.isEmpty ? "Could not look up \(repo)." : text))
    }

    static func cloneName(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix(".git") { s.removeLast(4) }
        return s.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? "repository"
    }
}

/// Ouvre un brouillon dans le projet ajouté (useOpenNewTaskDraft).
@MainActor
enum MobileAddProjectFinish {
    static func open(_ store: FondationStoreViewModel, projectId: String) async {
        await store.refreshShell()
        NotificationCenter.default.post(name: .mobileScreensProjectAdded, object: projectId)
    }
}

extension Notification.Name {
    static let mobileScreensProjectAdded = Notification.Name("fondation.mobile.screens.projectAdded")
}

private struct MobileAddSection<C: View>: View {
    let title: String?
    @ViewBuilder let content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title).textFont(13, weight: .semibold).foregroundStyle(MStyle.muted).padding(.leading, 16)
            }
            VStack(spacing: 0) { content }
                .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 22))
        }
    }
}

private struct MobileAddRow: View {
    let icon: String
    let title: String
    var subtitle: String?
    var trailing: String? = "chevron.right"
    var disabled = false
    var separator = true
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon).glyphFont(17).foregroundStyle(disabled ? MStyle.muted : MStyle.fg).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textFont(16).foregroundStyle(disabled ? MStyle.muted : MStyle.fg)
                if let subtitle, !subtitle.isEmpty { Text(subtitle).textFont(13).foregroundStyle(MStyle.muted).lineLimit(2) }
            }
            Spacer(minLength: 8)
            if let trailing { Image(systemName: trailing).glyphFont(13, weight: .semibold).foregroundStyle(MStyle.chevron) }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) { if separator { Rectangle().fill(MStyle.border).frame(height: 1).padding(.leading, 54) } }
        .accessibilityElement(children: .combine)
    }
}

private struct MobileAddShell<C: View, B: View>: View {
    let title: String
    @ViewBuilder let content: C
    /// Main action of a page with a long list: it stays under the thumb while the list scrolls.
    @ViewBuilder let bottom: B
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) { content }
                .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 40)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) { bottom }
        .background(MStyle.screen.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(MStyle.screen, for: .navigationBar)
        .modifier(MobileHidesDock())
    }
}

extension MobileAddShell where B == EmptyView {
    init(title: String, @ViewBuilder content: () -> C) {
        self.init(title: title, content: content, bottom: { EmptyView() })
    }
}

private extension View {
    /// The bar that holds the main action of `MobileAddShell(bottom:)`.
    func mobileAddBottomBar() -> some View {
        padding(.horizontal, 16).padding(.vertical, 12).background(.bar)
    }
}

private struct MobileAddPrimary: View {
    let label: String
    var disabled = false
    var loading = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if loading { ProgressView().tint(MStyle.onPrimary) }
                Text(label).textFont(17, weight: .semibold)
            }
            .foregroundStyle(MStyle.onPrimary)
            .frame(maxWidth: .infinity).frame(minHeight: 50)
            .background(MStyle.primary.opacity(disabled ? 0.4 : 1), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled || loading)
        .accessibilityLabel(label)
    }
}

/// The error above the pinned button. A long git message scrolls, so that it never covers the page.
private struct MobileAddBarError: View {
    let message: String
    var body: some View {
        ScrollView { MobileAddError(message: message).frame(maxWidth: .infinity, alignment: .leading) }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MobileAddError: View {
    let message: String
    var body: some View {
        Text(message).textFont(14).foregroundStyle(MStyle.danger)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(MStyle.danger.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityAddTraits(.isStaticText)
    }
}

// MARK: - Source

struct MobileScreensAddProject: View {
    @Bindable var store: FondationStoreViewModel
    /// [ios-screens] `handoff` : fil à déplacer dans le projet cloné ("Add project and move", puis "Move").
    var handoffThreadId: String? = nil
    @State private var gh = false
    /// Créer demande orchestration:operate, cloner aussi source-control:write.
    private var canCreateProject: Bool { MobileThreadB2Scopes.shared.canOperateThread }
    private var canCloneProject: Bool { canCreateProject && MobileThreadB2Scopes.shared.canWriteSourceControl }
    @State private var probing = true
    @State private var addEnvironment = false

    private var envName: String { store.shell?.environment.name ?? "" }
    private var connected: Bool { store.shell != nil && MobileConnectionPhase.of(store) == .connected }
    /// `useEnvironmentOptions` : un environnement déconnecté n'est proposé que s'il est demandé
    /// explicitement ; sinon aucun environnement n'est choisi et l'écran dit "No computer connected".
    /// Un cache périmé ne suffit pas à rendre l'environnement disponible.
    private var noEnvironment: Bool {
        store.shell == nil || (handoffThreadId == nil && store.hasAttemptedConnection && !connected)
    }

    var body: some View {
        MobileAddShell(title: "Add project") {
            if noEnvironment {
                FEmptyState(String(localized: "No computer connected"), systemImage: "desktopcomputer",
                            message: "Wake your computer and open Fondation, or add another one.", prominent: true,
                            action: ("Add computer", { addEnvironment = true }))
                    .padding(.top, 56)
            } else {
                if !store.isConnected {
                    MobileAddSection(title: "Computers") {
                        MobileAddRow(icon: "desktopcomputer", title: envName, subtitle: "Disconnected", trailing: "checkmark", disabled: true, separator: false)
                    }
                }
                MobileAddSection(title: nil) {
                    NavigationLink { MobileScreensAddProjectNew(store: store) } label: {
                        MobileAddRow(icon: "plus", title: "New project", disabled: !connected)
                    }
                    .disabled(!connected)
                    NavigationLink { MobileScreensAddProjectLocal(store: store) } label: {
                        MobileAddRow(icon: "folder.badge.plus", title: "Folder on your computer",
                                     subtitle: canCreateProject ? nil : "This connection cannot add projects.",
                                     disabled: !connected || !canCreateProject)
                    }
                    .disabled(!connected || !canCreateProject)
                    NavigationLink { MobileScreensAddProjectRepository(store: store, github: false, handoffThreadId: handoffThreadId) } label: {
                        MobileAddRow(icon: "link", title: "Git URL",
                                     subtitle: canCloneProject ? nil : "This connection cannot clone projects.",
                                     disabled: !connected || !canCloneProject, separator: gh)
                    }
                    .disabled(!connected || !canCloneProject)
                    if gh {
                        NavigationLink { MobileScreensAddProjectRepository(store: store, github: true, handoffThreadId: handoffThreadId) } label: {
                            MobileAddRow(icon: "chevron.left.forwardslash.chevron.right", title: "GitHub repository",
                                         subtitle: canCloneProject ? nil : "This connection cannot clone projects.",
                                         disabled: !connected || !canCloneProject, separator: false)
                        }
                        .disabled(!connected || !canCloneProject)
                    }
                }
                .buttonStyle(.plain)
                if probing { ProgressView().tint(MStyle.muted).frame(maxWidth: .infinity) }
            }
        }
        .sheet(isPresented: $addEnvironment) { MobileAddEnvironmentSheet(store: store) }
        .task {
            gh = await MobileAddProjectAPI.ghAvailable(store.baseURL)
            probing = false
        }
    }
}

// MARK: - New project

struct MobileScreensAddProjectNew: View {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var root: String?
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool
    @State private var gh = false // [w4] gh disponible sur l'hôte
    @State private var publish = false // [w4]
    @State private var publishFailure: (title: String, message: String, projectId: String)?

    private var envName: String { store.shell?.environment.name ?? "your computer" }
    private var preview: String? {
        guard let root else { return nil }
        let n = name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? nil : (root as NSString).appendingPathComponent(n)
    }

    var body: some View {
        MobileAddShell(title: "New project") {
            if let error { MobileAddError(message: error) }
            VStack(alignment: .leading, spacing: 8) {
                TextField("Project name", text: $name)
                    .focused($focused)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, 16).frame(minHeight: 48)
                    .background(MStyle.groupedCard, in: Capsule())
                    .accessibilityLabel("Project name")
                    .onSubmit(create)
                Text(preview.map { "Creates \($0) on \(envName)" } ?? root.map { "Goes in \($0) on \(envName)" } ?? "")
                    .textFont(13).foregroundStyle(MStyle.muted).padding(.leading, 16)
            }
            if gh {
                // [w4] Dépôt privé créé sur l'hôte avec le projet (gh repo create).
                MobileAddSection(title: nil) {
                    Toggle(isOn: $publish) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Create private repository on \(W4AddProject.githubLabel)").textFont(16).foregroundStyle(MStyle.fg)
                            Text(name.trimmingCharacters(in: .whitespaces).isEmpty ? "Your GitHub account" : name.trimmingCharacters(in: .whitespaces))
                                .textFont(13).foregroundStyle(MStyle.muted)
                        }
                    }
                    .tint(MStyle.primary)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
            }
            MobileAddPrimary(label: "Create project", disabled: preview == nil, loading: busy, action: create)
            // AddProjectScreen.tsx:1478 : ligne "Add existing project" sous le bouton, retour aux sources existantes.
            MobileAddSection(title: nil) {
                Button { dismiss() } label: {
                    MobileAddRow(icon: "folder.badge.plus", title: "Add existing project", separator: false)
                }
                .buttonStyle(.plain)
            }
        }
        .alert(publishFailure?.title ?? "", isPresented: Binding(get: { publishFailure != nil }, set: { if !$0 { publishFailure = nil } })) {
            Button("OK", role: .cancel) {
                if let pid = publishFailure?.projectId { Task { await MobileAddProjectFinish.open(store, projectId: pid) } }
                publishFailure = nil
            }
        } message: { Text(publishFailure?.message ?? "") }
        .task {
            gh = await MobileAddProjectAPI.ghAvailable(store.baseURL)
            if let l = await MobileAddProjectAPI.browse(store.baseURL, path: "~/Projects"), l.exists { root = l.path }
            else if let l = await MobileAddProjectAPI.browse(store.baseURL, path: nil) { root = (l.home as NSString).appendingPathComponent("Projects") }
            focused = true
        }
    }

    private func create() {
        guard let root, preview != nil else { return }
        busy = true
        Task {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            let (pid, err) = await MobileAddProjectAPI.post(store.baseURL, "api/sources/new-project", ["parent": root, "name": trimmed])
            if let pid, publish, let failure = await W4AddProject.publish(store.baseURL, projectId: pid, name: trimmed) {
                busy = false
                publishFailure = (title: "Could not create the \(W4AddProject.githubLabel) repository", message: failure, projectId: pid)
                return
            }
            busy = false
            if let pid { await MobileAddProjectFinish.open(store, projectId: pid) } else { error = err }
        }
    }
}

// MARK: - Folder browser (FolderBrowser)

struct MobileFolderBrowser: View { // [bots] also used by the bot settings' folder picker
    let base: URL
    @Binding var path: String
    var cloning = false
    @State private var listing: MobileBrowseListing?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Browse folders").textFont(13, weight: .semibold).foregroundStyle(MStyle.muted).padding(.leading, 16)
            if !MobileThreadB2Scopes.shared.canReadFiles {
                Text("This connection cannot browse host folders.").textFont(14).foregroundStyle(MStyle.danger).padding(.leading, 16)
            }
            if let l = listing, !l.exists {
                Text(cloning ? "This folder does not exist yet. Cloning creates it." : "This folder does not exist.")
                    .textFont(14).foregroundStyle(MStyle.muted).padding(.leading, 16)
            }
            VStack(spacing: 0) {
                if loading && listing == nil { ProgressView().tint(MStyle.muted).padding(20) }
                if let l = listing, l.exists {
                    if let parent = l.parent, parent != l.path {
                        Button { path = parent } label: { MobileAddRow(icon: "arrow.turn.left.up", title: "..", trailing: nil) }
                            .buttonStyle(.plain)
                    }
                    ForEach(l.entries.prefix(200)) { e in
                        Button { path = e.path } label: { MobileAddRow(icon: "folder", title: e.name, separator: e.id != l.entries.prefix(200).last?.id) }
                            .buttonStyle(.plain)
                    }
                }
            }
            .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 22))
        }
        .task(id: path) {
            loading = true
            try? await Task.sleep(for: .milliseconds(150))
            listing = await MobileAddProjectAPI.browse(base, path: path.isEmpty ? nil : path)
            if path.isEmpty, let l = listing { path = l.path }
            loading = false
        }
    }
}

private struct MobilePathField: View {
    @Binding var path: String
    var title = "Folder path"
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).textFont(13, weight: .semibold).foregroundStyle(MStyle.muted).padding(.leading, 16)
            TextField("~/projects/my-app", text: $path)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .textFont(15, design: .monospaced)
                .padding(.horizontal, 16).frame(minHeight: 48)
                .background(MStyle.groupedCard, in: Capsule())
                .accessibilityLabel("Folder path")
        }
    }
}

// MARK: - Local folder

struct MobileScreensAddProjectLocal: View {
    @Bindable var store: FondationStoreViewModel
    /// Dossier de travail d'un fil (mode "directory" ou "project-directory").
    var workspaceThreadId: String? = nil
    var changeProject = false
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var busy = false
    @State private var error: String?
    @State private var projectNotAdded: String?

    private var title: String {
        guard workspaceThreadId != nil else { return "Choose a folder" }
        return changeProject ? "Change project folder" : "Choose a workspace folder"
    }

    var body: some View {
        MobileAddShell(title: title) {
            // Portée orchestration:operate absente (créer un projet ou changer le dossier d'un fil).
            if !MobileThreadB2Scopes.shared.canOperateThread {
                MobileAddError(message: workspaceThreadId != nil ? "This connection cannot change chats." : "This connection cannot add projects.")
            }
            MobilePathField(path: $path, title: "Folder on \(store.environmentLabel)")
            MobileFolderBrowser(base: store.baseURL, path: $path)
        } bottom: {
            VStack(spacing: 12) {
                if let error { MobileAddBarError(message: error) }
                MobileAddPrimary(label: workspaceThreadId != nil ? "Use folder" : "Add project",
                                 disabled: path.trimmingCharacters(in: .whitespaces).isEmpty
                                     || (workspaceThreadId != nil && MobileConnectionPhase.of(store) != .connected),
                                 loading: busy) {
                    busy = true
                    Task {
                        var p = path.trimmingCharacters(in: .whitespaces)
                        if p.hasPrefix("~"), let l = await MobileAddProjectAPI.browse(store.baseURL, path: p) { p = l.path }
                        if let tid = workspaceThreadId {
                            // [ios-thread] moveThreadWorkspace { type: directory | project-directory, path } :
                            // POST /api/threads/{id}/workspace-folder (workspace_folder.rs), rien n'est créé ni lu.
                            let moveErr = await MobileAddProjectAPI.setWorkspaceFolder(store.baseURL, threadId: tid,
                                                                                        mode: changeProject ? "project-directory" : "directory", path: p)
                            busy = false
                            if let moveErr { error = moveErr } else { await store.refreshShell(); dismiss() }
                            return
                        }
                        // « Project not added » : portée relue juste avant l'ajout (elle a pu changer).
                        await MobileThreadB2Scopes.shared.load(store.baseURL, force: true)
                        if !MobileThreadB2Scopes.shared.canOperateThread {
                            busy = false
                            projectNotAdded = "This connection cannot add projects right now. Any existing files remain at \(p)."
                            return
                        }
                        let (pid, err) = await MobileAddProjectAPI.post(store.baseURL, "api/sources/local", ["path": p])
                        if let tid = workspaceThreadId, let pid {
                            // Le fil garde son historique et tourne dans ce dossier.
                            let moveErr = await MobileAddProjectAPI.moveThread(store.baseURL, threadId: tid, projectId: pid)
                            busy = false
                            if let moveErr { error = moveErr } else { await store.refreshShell(); dismiss() }
                            return
                        }
                        busy = false
                        if let pid { await MobileAddProjectFinish.open(store, projectId: pid) } else { error = err }
                    }
                }
                .alert("Project not added", isPresented: Binding(get: { projectNotAdded != nil }, set: { if !$0 { projectNotAdded = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(projectNotAdded ?? "") }
            }
            .mobileAddBottomBar()
        }
        .onAppear {
            // [ios-thread] Preuves robot : FONDATION_FOLDER_PATH préremplit le dossier du mode fil.
            if workspaceThreadId != nil, path.isEmpty,
               let p = UserDefaults.standard.string(forKey: "FONDATION_FOLDER_PATH"), !p.isEmpty { path = p }
        }
    }
}

// MARK: - Repository (Git URL / GitHub)

struct MobileScreensAddProjectRepository: View {
    @Bindable var store: FondationStoreViewModel
    let github: Bool
    var handoffThreadId: String? = nil
    @State private var input = ""
    @State private var error: String?
    @State private var next: MobileCloneTarget?
    @State private var looking: Task<Void, Never>?

    var body: some View {
        MobileAddShell(title: github ? "GitHub" : "Git URL") {
            if let error { MobileAddError(message: error) }
            TextField(github ? "owner/repo" : "https://github.com/org/repo.git", text: $input)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                .padding(.horizontal, 16).frame(minHeight: 48)
                .background(MStyle.groupedCard, in: Capsule())
                .accessibilityLabel(github ? "GitHub repository" : "Git URL")
                .onSubmit(lookup)
                // Modifier le champ annule la recherche en cours.
                .onChange(of: input) { looking?.cancel(); looking = nil }
            MobileAddPrimary(label: github ? "Lookup repository" : "Continue",
                             disabled: looking != nil || input.trimmingCharacters(in: .whitespaces).isEmpty,
                             loading: looking != nil, action: lookup)
        }
        .navigationDestination(item: $next) { t in MobileScreensAddProjectDestination(store: store, target: t, handoffThreadId: handoffThreadId) }
        .onDisappear { looking?.cancel(); looking = nil }
    }

    private func lookup() {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        if github {
            let parts = raw.replacingOccurrences(of: "https://github.com/", with: "").split(separator: "/")
            guard parts.count == 2 else { error = "Enter the repository as owner/repo."; return }
            error = nil
            // Le dépôt est vérifié sur le serveur (gh repo view) avant la destination.
            let nwo = parts.joined(separator: "/")
            let base = store.baseURL
            looking = Task {
                let result = await MobileAddProjectAPI.lookupGitHub(base, repo: nwo)
                guard !Task.isCancelled else { return }
                looking = nil
                switch result {
                case .success(let r):
                    let title = r.nameWithOwner
                    next = MobileCloneTarget(url: r.url.isEmpty ? "https://github.com/\(title).git" : r.url + ".git",
                                             title: title, name: String(title.split(separator: "/").last ?? Substring(title)))
                case .failure(let message):
                    error = message.text
                }
            }
        } else {
            error = nil
            next = MobileCloneTarget(url: raw, title: raw, name: MobileAddProjectAPI.cloneName(raw))
        }
    }
}

struct MobileCloneTarget: Hashable, Identifiable {
    let url: String
    let title: String
    let name: String
    var id: String { url }
}

// MARK: - Destination

struct MobileScreensAddProjectDestination: View {
    @Bindable var store: FondationStoreViewModel
    let target: MobileCloneTarget
    var handoffThreadId: String? = nil
    @State private var parent = ""
    @State private var busy = false
    @State private var error: String?
    /// Projet déjà cloné dont le déplacement a échoué : le bouton devient "Move" (AddProjectScreen.tsx 1820-1826).
    @State private var clonedProject: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        MobileAddShell(title: "Clone destination") {
            VStack(alignment: .leading, spacing: 4) {
                Text(target.title).textFont(16, weight: .semibold).foregroundStyle(MStyle.fg).lineLimit(2)
                if !parent.isEmpty {
                    Text("Clones into \((parent as NSString).appendingPathComponent(target.name))").textFont(13).foregroundStyle(MStyle.muted)
                }
            }
            .padding(.leading, 16)
            MobilePathField(path: $parent)
            MobileFolderBrowser(base: store.baseURL, path: $parent, cloning: true)
        } bottom: {
            VStack(spacing: 12) {
                if let error { MobileAddBarError(message: error) }
                MobileAddPrimary(label: busy ? (clonedProject != nil ? "Moving…" : "Cloning…")
                                 : clonedProject != nil ? "Move" : handoffThreadId != nil ? "Add project and move" : "Clone project",
                                 disabled: parent.isEmpty && clonedProject == nil, loading: busy) {
                    busy = true
                    Task {
                        if let tid = handoffThreadId {
                            let pid: String?
                            if let done = clonedProject { pid = done } else {
                                let (p, err) = await MobileAddProjectAPI.post(store.baseURL, "api/sources/clone", ["url": target.url, "parent": parent, "name": target.name])
                                if p == nil { error = err ?? "Could not start the clone." }
                                pid = p
                            }
                            guard let pid else { busy = false; return }
                            clonedProject = pid
                            if let err = await MobileScreensThreadMove.move(store.baseURL, threadId: tid, projectId: pid) {
                                error = err
                            } else {
                                error = nil
                                await store.refreshShell()
                                MobileScreens.replace(.addProjectMoved(threadId: tid))
                            }
                            busy = false
                            return
                        }
                        // [threads-B1] Le projet est ajouté tout de suite, le dépôt se clone en arrière-plan
                        // (bannière « Cloning <nom> » du brouillon, MobileThreadB1CloneBanner).
                        let (pid, err) = await MobileAddProjectAPI.post(store.baseURL, "api/sources/clone-background", ["url": target.url, "parent": parent, "name": target.name])
                        busy = false
                        if let pid {
                            // suggestAppAccessForRemote, avant de quitter l'écran (l'alerte vit sur l'écran racine).
                            MobileAppAccessSuggestionCenter.shared.pending = await MobileAppAccessSuggestion.check(store.baseURL, remote: target.url)
                            await MobileAddProjectFinish.open(store, projectId: pid)
                        } else { error = err ?? "Could not start the clone." }
                    }
                }
            }
            .mobileAddBottomBar()
        }
    }
}

/// Déplacement d'un fil dans un projet (POST /api/shell/threads/{id}/move, shell.rs).
enum MobileScreensThreadMove {
    static func move(_ base: URL, threadId: String, projectId: String) async -> String? {
        var req = URLRequest(url: base.appendingPathComponent("api/shell/threads/\(threadId)/move"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["project_id": projectId])
        req.timeoutInterval = 20
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), let http = r as? HTTPURLResponse else {
            return "Could not move the chat."
        }
        if (200..<300).contains(http.statusCode) { return nil }
        let text = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Could not move the chat." : text
    }
}
