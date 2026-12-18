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

enum T3GitAction: String { case commit, commitPush, commitPushPR, createPR, push, pull, syncRef, publish, initGit }

struct T3GitState {
    var isRepo: Bool
    var dirty: Bool
    var ahead: UInt32
    var behind: UInt32
    var hasRemote: Bool
    var branch: String
    /// HEAD détachée : pas de branche courante (T3 `hasBranch == false`).
    var detached: Bool
    /// Branche enregistrée sur le thread (nil : thread sans branche).
    var threadBranch: String?
    /// Dossier du worktree du thread (nil : checkout principal du projet).
    var worktreePath: String?

    @MainActor init(store: FondationStoreViewModel) {
        let s = store.gitStatus
        isRepo = s?.isRepo ?? true
        dirty = (s?.dirtyFiles ?? 0) > 0
        ahead = s?.ahead ?? 0
        behind = s?.behind ?? 0
        hasRemote = store.gitRefs.contains { $0.isRemote }
        branch = s?.branch ?? store.selectedThread?.branch ?? "main"
        detached = s != nil && s?.isRepo == true && (s?.branch ?? "").isEmpty
        threadBranch = store.selectedThread?.branch
        worktreePath = store.selectedThread?.worktreePath
        let env = ProcessInfo.processInfo.environment
        if env["FONDATION_GIT_TEST"] == "norepo" { isRepo = false }
        if env["FONDATION_GIT_TEST"] == "noremote" { hasRemote = false }
        if env["FONDATION_GIT_TEST"] == "diverged" { ahead = 2; behind = 1; dirty = false; hasRemote = true }
        if env["FONDATION_GIT_TEST"] == "behind" { ahead = 0; behind = 3; dirty = false; hasRemote = true }
        if env["FONDATION_GIT_TEST"] == "detached" { detached = true; hasRemote = true }
    }

    var isDefaultBranch: Bool { ["main", "master", "trunk", "develop"].contains(branch) }

    /// T3 : le thread a été ouvert sur une branche, le checkout en a une autre maintenant.
    var checkedOutOnAnotherBranch: Bool {
        guard isRepo, !detached, let t = threadBranch, !t.isEmpty, !branch.isEmpty else { return false }
        return t != branch
    }

    /// "Create PR" : branche poussable, ni HEAD détachée ni branche par défaut.
    var createPRReason: String? {
        if detached { return "Create and checkout a ref before pushing or opening a pull request." }
        if !hasRemote { return "Add an \"origin\" remote before pushing." }
        if isDefaultBranch { return "\(branch) is the default branch. Create a feature ref to open a pull request." }
        return nil
    }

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
        if detached { return "Create and checkout a ref before pushing or opening a pull request." }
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
    /// Commit, push puis création de la PR (T3 "Commit, push & create PR").
    @State private var commitThenPR = false
    @State private var showCreatePR = false
    @State private var prSheet: W4PullRequestPickerSheet.Mode?
    @State private var confirmRemoveCheckout = false
    @State private var error: String?
    /// Résultat T3 d'un pull : « Updated {ref} from upstream » / « {ref} is already synchronized. »
    @State private var notice: String?

    private var pid: String? { store.activeProject?.id }

    // The Git menu of the thread is advanced (PLAN 2.3).
    var body: some View { gitActions.advancedOnly() }

    @ViewBuilder private var gitActions: some View {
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
                        if st.hasRemote {
                            row("Commit, push & create PR", .gitPullRequest, st.commitReason ?? st.createPRReason) { run(.commitPushPR, st) }
                            row("Create PR", .gitPullRequest, st.createPRReason) { run(.createPR, st) }
                            row("Checkout pull request", .gitPullRequest, nil) { prSheet = .checkout }
                            row("Link pull request to thread", .link, store.selectedThreadId == nil ? "Open a thread first." : nil) { prSheet = .link }
                        }
                        if st.worktreePath != nil {
                            row("Remove checkout", .x, nil) { confirmRemoveCheckout = true }
                        }
                        if st.checkedOutOnAnotherBranch {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(T3.hex(0xD97706))
                                Text("You're currently checked out on another branch.")
                                    .font(.system(size: 11.5)).foregroundStyle(T3.hex(0xD97706))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .accessibilityElement(children: .combine)
                        }
                        if st.detached {
                            Text("Detached HEAD: create and check out a branch to enable push and pull request actions.")
                                .font(.system(size: 11.5)).foregroundStyle(T3.stop)
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showCommit) {
            CommitDialogT3(store: store, branch: st.branch, isDefaultBranch: st.isDefaultBranch, push: commitThenPush || commitThenPR,
                           createPR: commitThenPR) { showCommit = false }
        }
        .sheet(isPresented: $showCreatePR) {
            if let pid { W4CreatePullRequestSheet(store: store, projectId: pid, branch: st.branch) { showCreatePR = false } }
        }
        .sheet(isPresented: Binding(get: { prSheet != nil }, set: { if !$0 { prSheet = nil } })) {
            if let pid, let mode = prSheet {
                W4PullRequestPickerSheet(store: store, mode: mode, projectId: pid, threadId: store.selectedThreadId) { prSheet = nil }
            }
        }
        .confirmationDialog(removeCheckoutTitle(st), isPresented: $confirmRemoveCheckout, titleVisibility: .visible) {
            Button("Remove checkout", role: .destructive) { removeCheckout(st) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The threads are deleted from Fondation. Files on disk are kept.")
        }
        .sheet(isPresented: $showPublish) {
            PublishDialogT3(store: store) { showPublish = false }
        }
        .overlay(alignment: .bottomLeading) {
            if let notice {
                Text(notice).font(.system(size: 11.5)).foregroundStyle(T3.fgMuted(scheme))
                    .padding(.horizontal, 10).offset(y: 16)
                    .task { try? await Task.sleep(for: .seconds(4)); self.notice = nil }
            }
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
        case .commit: commitThenPush = false; commitThenPR = false; showCommit = true
        case .commitPush: commitThenPush = true; commitThenPR = false; showCommit = true
        case .commitPushPR: commitThenPush = true; commitThenPR = true; showCommit = true
        case .createPR: showCreatePR = true
        case .push: Task { await store.gitPush(projectId: pid) }
        case .pull, .syncRef:
            Task {
                switch await store.gitPullSummary(projectId: pid) {
                case .success(let s): notice = s.description
                case .failure(let e): error = e.message
                }
            }
        case .publish: showPublish = true
        case .initGit:
            let name = store.activeProject?.name ?? "repository"
            Task {
                if let e = await store.gitInit(projectId: pid) { error = e } else {
                    // `git init` seul : le dépôt existe, sans premier commit (T3 « Created {name} without a first commit »).
                    notice = "Created \(name) without a first commit"
                }
            }
        }
    }

    /// Threads ouverts dans le même worktree que le thread courant.
    private func checkoutThreads(_ st: T3GitState) -> [ThreadSummary] {
        guard let path = st.worktreePath else { return [] }
        return (store.shell?.activeThreads ?? []).filter { $0.worktreePath == path }
    }

    private func removeCheckoutTitle(_ st: T3GitState) -> String {
        let label = st.threadBranch.flatMap { $0.isEmpty ? nil : $0 } ?? (st.worktreePath as NSString?)?.lastPathComponent ?? st.branch
        let count = checkoutThreads(st).count
        return "Remove checkout \"\(label)\" and delete its \(count) thread\(count == 1 ? "" : "s")?"
    }

    private func removeCheckout(_ st: T3GitState) {
        let ids = checkoutThreads(st).map(\.id)
        Task {
            for id in ids { await store.deleteThread(id) }
            notice = "Removed checkout"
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
    /// Après le push, crée la PR de la branche (T3 "Commit, push & create PR").
    var createPR = false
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
            Text(actionTitle).font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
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
                Button(actionTitle) {
                    if isDefaultBranch && newBranch == nil { askDefault = true } else { commit() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(included.isEmpty || busy)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { if let pid = store.activeProject?.id { files = await store.gitChangedFiles(projectId: pid) } }
        .confirmationDialog(createPR ? "Commit, push & create PR from default ref?" : push ? "Commit & push to default ref?" : "Run action on default branch?", isPresented: $askDefault) {
            Button(createPR ? "Continue on \(branch)" : push ? "Commit & push to \(branch)" : "Continue") { commit() }
            Button("Check out feature branch & continue") { newBranch = newBranch ?? "fondation/\(branch)-changes"; commit() }
            Button("Abort", role: .cancel) {}
        } message: {
            // T3 GitActionsControl.logic : texte du garde-fou selon l'action.
            Text(createPR ? "This action will commit, push, and create a pull request on \"\(branch)\". You can continue on this ref or create a feature ref and run the same action there."
                 : push ? "This action will commit and push changes on \"\(branch)\". You can continue on this ref or create a feature ref and run the same action there."
                 : "\(branch) is the default branch.")
        }
    }

    private var actionTitle: String { createPR ? "Commit, push & create PR" : push ? "Commit & push" : "Commit" }

    private func openInEditor(_ path: String) {
        guard let root = store.activeProject?.rootPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: root).appendingPathComponent(path))
    }

    private func commit() {
        guard let pid = store.activeProject?.id else { return }
        busy = true
        Task {
            var e = await store.gitCommitSelected(projectId: pid, files: included, message: message, newBranch: newBranch)
            if e == nil && push, let pushError = await store.gitPush(projectId: pid) {
                e = "Committed, but not pushed: \(pushError)"
            }
            if e == nil && createPR {
                let firstLine = message.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
                let title = firstLine.isEmpty ? (newBranch ?? branch) : firstLine
                switch await w4CreatePullRequest(base: store.baseURL, projectId: pid, threadId: store.gitScopeThreadId(projectId: pid), title: title, body: message, baseRef: nil, draft: false) {
                case .success(let url): if let u = URL(string: url), !url.isEmpty { NSWorkspace.shared.open(u) }
                case .failure(let f): e = "Committed and pushed. The pull request was not created: \(f.message)"
                }
            }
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
                                           provider: provider, name: looksLikeURL ? "" : (repository.isEmpty ? name : repository), isPublic: isPublic,
                                           gitProtocol: proto)
            busy = false
            if let e { error = e } else { publishedURL = looksLikeURL ? repository : provider.capitalized }
        }
    }
}
