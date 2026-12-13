import AppKit
import FondationKit
import SwiftUI

// GitActionsControl de T3 dans la carte environnement :
// - bouton principal Commit / Commit & push / Push / Pull / Publish repository / Initialize Git / Sync ref,
//   avec les raisons d'indisponibilité exactes de T3 en bulle,
// - menu "Git action options",
// - dialogue Commit (Include all files, Include/Open in editor par fichier, message "Leave empty to auto-generate",
//   Commit on new branch, garde "Run action on default branch?" : Abort / Continue / Check out feature branch & continue),
// - dialogue Publish (Provider, Repository, Visibility Private/Public, Advanced : Remote, Protocol SSH/HTTPS, Back/Next).

enum T3GitAction: String { case commit, commitPush, push, pull, syncRef, publish, initGit }

struct T3GitState {
    var isRepo: Bool
    var dirty: Bool
    var ahead: UInt32
    var behind: UInt32
    var hasRemote: Bool
    var branch: String

    @MainActor init(store: FondationStoreViewModel) {
        let s = store.gitStatus
        isRepo = s?.isRepo ?? true
        dirty = (s?.dirtyFiles ?? 0) > 0
        ahead = s?.ahead ?? 0
        behind = s?.behind ?? 0
        hasRemote = store.gitRefs.contains { $0.isRemote }
        branch = s?.branch ?? store.selectedThread?.branch ?? "main"
        let env = ProcessInfo.processInfo.environment
        if env["FONDATION_GIT_TEST"] == "norepo" { isRepo = false }
        if env["FONDATION_GIT_TEST"] == "noremote" { hasRemote = false }
        if env["FONDATION_GIT_TEST"] == "diverged" { ahead = 2; behind = 1; dirty = false; hasRemote = true }
        if env["FONDATION_GIT_TEST"] == "behind" { ahead = 0; behind = 3; dirty = false; hasRemote = true }
    }

    var isDefaultBranch: Bool { ["main", "master", "trunk", "develop"].contains(branch) }

    /// Action principale et raison d'indisponibilité (libellés T3).
    var primary: (action: T3GitAction, title: String, disabledReason: String?) {
        if !isRepo { return (.initGit, "Initialize Git", nil) }
        if !hasRemote { return dirty ? (.commit, "Commit", nil) : (.publish, "Publish repository", nil) }
        if ahead > 0 && behind > 0 { return (.syncRef, "Sync ref", "Branch has diverged from upstream. Rebase/merge first.") }
        if dirty { return (.commitPush, "Commit & push", nil) }
        if behind > 0 { return (.pull, "Pull", nil) }
        if ahead > 0 { return (.push, "Push", nil) }
        return (.commit, "Commit", "Branch is up to date. No action needed.")
    }

    var commitReason: String? { dirty ? nil : "Worktree is clean. Make changes before committing." }
    var pushReason: String? {
        if !hasRemote { return "Add an \"origin\" remote before pushing." }
        if behind > 0 { return "Branch is behind upstream. Pull/rebase before pushing." }
        if ahead == 0 { return "No local commits to push." }
        return nil
    }
}

struct EnvGitActionsT3: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var menuOpen = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "git"
    @State private var showCommit = ProcessInfo.processInfo.environment["FONDATION_GIT_DIALOG"] == "commit"
    @State private var commitThenPush = false
    @State private var showPublish = ProcessInfo.processInfo.environment["FONDATION_GIT_DIALOG"] == "publish"
    @State private var error: String?

    private var pid: String? { store.activeProject?.id }

    var body: some View {
        let st = T3GitState(store: store)
        let p = st.primary
        HStack(spacing: 0) {
            EnvCardRow(title: p.title, axLabel: p.title) {
                T3Icon(name: p.action == .initGit ? .gitCommit : .cloudUpload, size: 16, color: T3.fgMuted(scheme))
            } trailing: { EmptyView() } action: { run(p.action, st) }
            .disabled(p.disabledReason != nil)
            .opacity(p.disabledReason != nil ? 0.6 : 1)
            .help(p.disabledReason ?? p.title)
            Button { menuOpen.toggle() } label: {
                T3Icon(name: .chevronDown, size: 16, color: T3.fgMuted(scheme)).frame(width: 32, height: 32).contentShape(Rectangle())
            }
            .buttonStyle(T3RowButtonStyle())
            .accessibilityLabel("Git action options")
            .help("Git action options")
            .t3Popover(isPresented: $menuOpen, id: "gitActionsT3", placement: .belowTrailing) {
                T3MenuList(width: 262) {
                    if !st.isRepo {
                        row("Initialize Git", .gitCommit, nil) { run(.initGit, st) }
                    } else {
                        row("Commit", .gitCommit, st.commitReason) { run(.commit, st) }
                        if st.hasRemote {
                            row("Commit & push", .cloudUpload, st.commitReason) { run(.commitPush, st) }
                            row("Push", .cloudUpload, st.pushReason) { run(.push, st) }
                            row("Pull", .refresh, st.behind == 0 ? "Branch is up to date. No action needed." : nil) { run(.pull, st) }
                        }
                        row("Publish repository...", .cloudUpload, nil) { run(.publish, st) }
                    }
                }
            }
        }
        .sheet(isPresented: $showCommit) {
            CommitDialogT3(store: store, branch: st.branch, isDefaultBranch: st.isDefaultBranch, push: commitThenPush) { showCommit = false }
        }
        .sheet(isPresented: $showPublish) {
            PublishDialogT3(store: store) { showPublish = false }
        }
        .alert("Action failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "An error occurred.") }
    }

    private func row(_ title: String, _ icon: T3IconName, _ reason: String?, _ action: @escaping () -> Void) -> some View {
        T3MenuListRow(title: title, enabled: reason == nil) {
            T3Icon(name: icon, size: 16, color: T3.fgMuted(scheme))
        } action: { menuOpen = false; action() }
        .help(reason ?? "")
        .accessibilityHint(reason ?? "")
    }

    private func run(_ a: T3GitAction, _ st: T3GitState) {
        guard let pid else { return }
        switch a {
        case .commit: commitThenPush = false; showCommit = true
        case .commitPush: commitThenPush = true; showCommit = true
        case .push: Task { await store.gitPush(projectId: pid) }
        case .pull, .syncRef: Task { await store.gitPull(projectId: pid) }
        case .publish: showPublish = true
        case .initGit: Task { if let e = await store.gitInit(projectId: pid) { error = e } }
        }
    }
}

// MARK: Dialogue Commit

struct CommitDialogT3: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let branch: String
    let isDefaultBranch: Bool
    let push: Bool
    let onClose: () -> Void
    @State private var files: [GitChangedFile] = []
    @State private var excluded: Set<String> = []
    @State private var message = ""
    @State private var newBranch: String?
    @State private var askDefault = false
    @State private var busy = false
    @State private var error: String?

    private var included: [String] { files.map(\.path).filter { !excluded.contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(push ? "Commit & push" : "Commit").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
            HStack(spacing: 6) {
                T3Icon(name: .branch, size: 14, color: T3.fgMuted(scheme))
                Text(branch).font(.system(size: 12.5, weight: .medium)).foregroundStyle(T3.textStrong(scheme))
                if isDefaultBranch { Text("Default branch").font(.system(size: 12)).foregroundStyle(T3.stop.opacity(0.85)) }
            }
            HStack {
                Toggle(isOn: Binding(get: { excluded.isEmpty }, set: { excluded = $0 ? [] : Set(files.map(\.path)) })) {
                    Text("Include all files").font(.system(size: 13))
                }
                .toggleStyle(.checkbox)
                .accessibilityLabel("Include all files")
                Spacer()
                Text("\(included.count) of \(files.count)").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(files) { f in
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(get: { !excluded.contains(f.path) }, set: { on in if on { excluded.remove(f.path) } else { excluded.insert(f.path) } }))
                                .toggleStyle(.checkbox).labelsHidden()
                                .accessibilityLabel("Include \(f.path)")
                            Text(f.path).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                            Spacer()
                            Text(f.status.trimmingCharacters(in: .whitespaces)).font(.system(size: 11, design: .monospaced)).foregroundStyle(T3.textMuted(scheme))
                            Button { openInEditor(f.path) } label: {
                                Image(systemName: "arrow.up.forward.square").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
                            }
                            .buttonStyle(.plain)
                            .help("Open \(f.path) in editor")
                            .accessibilityLabel("Open \(f.path) in editor")
                        }
                        .frame(height: 26)
                    }
                }
            }
            .frame(minHeight: 80, maxHeight: 200)
            TextField("Leave empty to auto-generate", text: $message, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(3...6)
                .accessibilityLabel("Commit message")
            if let b = newBranch {
                TextField("Branch name", text: Binding(get: { b }, set: { newBranch = $0 }))
                    .textFieldStyle(.roundedBorder).accessibilityLabel("New branch name")
            }
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(T3.stop) }
            HStack {
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Commit on new branch") {
                    if newBranch == nil { newBranch = "fondation/\(branch)-changes" } else { commit() }
                }
                .disabled(included.isEmpty || busy)
                Button(push ? "Commit & push" : "Commit") {
                    if isDefaultBranch && newBranch == nil { askDefault = true } else { commit() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(included.isEmpty || busy)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { if let pid = store.activeProject?.id { files = await store.gitChangedFiles(projectId: pid) } }
        .confirmationDialog("Run action on default branch?", isPresented: $askDefault) {
            Button("Continue") { commit() }
            Button("Check out feature branch & continue") { newBranch = newBranch ?? "fondation/\(branch)-changes"; commit() }
            Button("Abort", role: .cancel) {}
        } message: {
            Text("\(branch) is the default branch.")
        }
    }

    private func openInEditor(_ path: String) {
        guard let root = store.activeProject?.rootPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: root).appendingPathComponent(path))
    }

    private func commit() {
        guard let pid = store.activeProject?.id else { return }
        busy = true
        Task {
            let e = await store.gitCommitSelected(projectId: pid, files: included, message: message, newBranch: newBranch)
            if e == nil && push { await store.gitPush(projectId: pid) }
            busy = false
            if let e { error = e } else { onClose() }
        }
    }
}

// MARK: Dialogue Publish

struct PublishDialogT3: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let onClose: () -> Void
    @State private var step = 0
    @State private var provider = "github"
    /// FONDATION_PUBLISH_REPO : saisie préremplie pour les preuves (dépôt nu local).
    @State private var repository = ProcessInfo.processInfo.environment["FONDATION_PUBLISH_REPO"] ?? ""
    @State private var isPublic = false
    @State private var advanced = false
    @State private var remote = "origin"
    @State private var proto = "ssh"
    @State private var busy = false
    @State private var error: String?
    @State private var publishedURL: String?

    private var name: String { store.activeProject?.name ?? "repository" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Publish repository").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
            if let url = publishedURL {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 22)).foregroundStyle(T3.done)
                    Text("\(name) is now live on \(url)").font(.system(size: 13)).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                HStack { Spacer(); Button("Done", action: onClose).keyboardShortcut(.defaultAction) }
            } else if step == 0 {
                Text("Pick where to host it, then point us at a repo to push to.").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                Text("Provider").font(.system(size: 12, weight: .medium))
                Picker("Provider", selection: $provider) {
                    Text("GitHub").tag("github")
                    Text("GitLab").tag("gitlab")
                    Text("Other").tag("other")
                }
                .pickerStyle(.segmented).labelsHidden().accessibilityLabel("Provider")
                HStack { Button("Cancel", action: onClose); Spacer(); Button("Next") { step = 1 }.keyboardShortcut(.defaultAction) }
            } else {
                Text("Repository").font(.system(size: 12, weight: .medium))
                TextField(provider == "github" ? "\(name) (or a URL)" : "git@host:owner/\(name).git", text: $repository)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("Repository")
                Text("Visibility").font(.system(size: 12, weight: .medium))
                Picker("Visibility", selection: $isPublic) {
                    Text("Private").tag(false)
                    Text("Public").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().accessibilityLabel("Visibility")
                if isPublic { Text("Anyone on the web").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme)) }
                DisclosureGroup("Advanced", isExpanded: $advanced) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading) {
                            Text("Remote").font(.system(size: 12, weight: .medium))
                            TextField("origin", text: $remote).textFieldStyle(.roundedBorder).accessibilityLabel("Remote")
                        }
                        VStack(alignment: .leading) {
                            Text("Protocol").font(.system(size: 12, weight: .medium))
                            Picker("Protocol", selection: $proto) { Text("SSH").tag("ssh"); Text("HTTPS").tag("https") }
                                .pickerStyle(.segmented).labelsHidden().accessibilityLabel("Protocol")
                        }
                    }
                    .padding(.top, 6)
                }
                .accessibilityLabel("Advanced")
                if let error { Text(error).font(.system(size: 12)).foregroundStyle(T3.stop) }
                HStack {
                    Button("Back") { step = 0 }
                    Spacer()
                    Button("Next") { publish() }.keyboardShortcut(.defaultAction).disabled(busy)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func publish() {
        guard let pid = store.activeProject?.id else { return }
        let looksLikeURL = repository.contains("/") || repository.contains(":")
        busy = true
        Task {
            let e = await store.gitPublish(projectId: pid, repository: looksLikeURL ? repository : "", remote: remote,
                                           provider: provider, name: looksLikeURL ? "" : (repository.isEmpty ? name : repository), isPublic: isPublic)
            busy = false
            if let e { error = e } else { publishedURL = looksLikeURL ? repository : provider.capitalized }
        }
    }
}
