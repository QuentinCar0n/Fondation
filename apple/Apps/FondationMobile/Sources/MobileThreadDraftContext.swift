import FondationKit
import SwiftUI

// T3 iOS NewTaskDraftScreen.tsx (ligne de contexte sous le composer du brouillon) et
// NewTaskContextPickerScreens.tsx (choix de branche) :
// - "Project: <>" (indice "Opens the project picker") ;
// - espace de travail "Current checkout" / "New worktree" (indices "Switches to a new worktree" /
//   "Switches to the current checkout") ;
// - branche "Branch: <>" ou "Base branch: <>" ; feuille "Branch" / "Base branch" avec recherche
//   "Find a branch" (effacement "Clear branch search"), interrupteur "Start from remote" en worktree ;
// - en checkout courant, choisir une branche la checkoute ; échec : alerte "Could not switch branch"
//   (message de l'hôte, sinon "The branch could not be checked out.").

/// Choix du brouillon, lus à l'envoi par MobileShell (create_thread use_worktree / base_branch).
@MainActor @Observable
final class MobileDraftContext {
    static let shared = MobileDraftContext()
    var worktree = false
    var branch: String?
    var startFromRemote = false

    /// A new project for the draft: the branch choice resets (unless « New thread on branch » set it)
    /// and the project's refs load. `loading` follows the load.
    static func load(store: FondationStoreViewModel, project: Project?, loading: (Bool) -> Void) async {
        let ctx = shared
        // [threads-B1] « New thread on branch » a déjà choisi (et checkouté) la branche.
        if MobileThreadB1BranchCheckout.shared.pending == nil, ctx.branch == nil || MobileThreadB1BranchCheckout.shared.keepBranchFor != project?.id { ctx.branch = nil }
        MobileThreadB1BranchCheckout.shared.keepBranchFor = nil
        if let pid = project?.id {
            loading(true)
            if let s = MobileThreadB1Test.value("FONDATION_TEST_BRANCHES_SLOW").flatMap(Double.init) { try? await Task.sleep(for: .seconds(s)) }
            await store.refreshGit(projectId: pid)
            loading(false)
        }
    }

    /// Branche de départ du worktree (`origin/<b>` si "Start from remote").
    var baseBranch: String? {
        guard worktree, let b = branch else { return nil }
        return startFromRemote ? "origin/\(b)" : b
    }
}

struct MobileDraftContextRow: View {
    @Bindable var store: FondationStoreViewModel
    let project: Project?
    let onPickProject: (String?) -> Void
    /// Écran téléphone : projet et machine sont déjà dans le titre (T3 NewTaskDraftScreen).
    var showProjectAndEnvironment = true
    /// iPhone home (minimal, 2026-12-19): no workspace chip; the branch chip carries it (its icon
    /// and label), and the branch sheet switches between current checkout and new worktree.
    var compact = false
    @State private var ctx = MobileDraftContext.shared
    @State private var showBranches = false
    @State private var loadingBranches = false // [threads-B1] T3 showBranchLoading : « Loading branches… »

    private var branchLabel: String {
        ctx.branch ?? store.gitRefs.first { $0.isCurrent && !$0.isRemote }?.name ?? store.gitStatus?.branch ?? "main"
    }

    var body: some View {
        HStack(spacing: 4) {
            if showProjectAndEnvironment {
            Menu {
                Button("No project") { onPickProject(nil) }
                ForEach(store.userProjects) { p in Button(p.name) { onPickProject(p.id) } }
            } label: { chip("folder", project?.name ?? "No project", chevron: true) }
            .accessibilityLabel("Project: \(project?.name ?? "No project")")
            .accessibilityHint("Opens the project picker")
            MobileScreensEnvironmentChip(store: store) // [ios-screens] NewTaskEnvironment
            }
            if project != nil {
                if !compact {
                Button { ctx.worktree.toggle() } label: {
                    chip(ctx.worktree ? "plus.square.on.square" : (showProjectAndEnvironment ? "laptopcomputer" : "folder"), ctx.worktree ? "New worktree" : "Current checkout")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ctx.worktree ? "New worktree" : "Current checkout")
                .accessibilityHint(ctx.worktree ? "Switches to the current checkout" : "Switches to a new worktree")
                }
                // T3 showBranchLoading ; en worktree, T3 newTaskBranchLabel « From <b> » / « From <b> (remote) ».
                let shownBranch = loadingBranches && ctx.branch == nil ? "Loading branches…"
                    : ctx.worktree ? (ctx.startFromRemote ? "From \(branchLabel) (remote)" : "From \(branchLabel)") : branchLabel
                if ctx.worktree && store.gitStatus?.isRepo == false {
                    // [w4] T3 NewTaskDraftScreen : dossier à plusieurs dépôts, chaque worktree part de sa branche par défaut.
                    Text("Each repository starts from its own default branch")
                        .font(.scaled(14)).foregroundStyle(T3M.muted).lineLimit(1)
                        .padding(.horizontal, 8).frame(minHeight: 32)
                } else {
                Button { showBranches = true } label: {
                    chip(compact && ctx.worktree ? "plus.square.on.square" : "arrow.triangle.branch", shownBranch, chevron: true)
                }
                    .buttonStyle(.plain)
                    .accessibilityLabel(ctx.worktree ? "Base branch: \(shownBranch)" : "Branch: \(shownBranch)")
                    .accessibilityValue(compact ? (ctx.worktree ? "New worktree" : "Current checkout") : "")
                }
                // [ios-screens] T3 NewTaskRepositories : dépôts du worktree (projet à plusieurs dépôts).
                if ctx.worktree, let pid = project?.id { MobileScreensRepositoriesChip(store: store, projectId: pid) }
            }
        }
        .task(id: project?.id) {
            await MobileDraftContext.load(store: store, project: project) { loadingBranches = $0 }
        }
        .sheet(isPresented: $showBranches) {
            if let project { MobileDraftBranchSheet(store: store, project: project) }
        }
    }

    private func chip(_ icon: String, _ title: String, chevron: Bool = false) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.scaled(12))
            Text(title).font(.scaled(13, weight: .medium)).lineLimit(1).fixedSize()
            if chevron { Image(systemName: "chevron.right").font(.scaled(9, weight: .semibold)) }
        }
        // fg at 70 % and a height that follows the text: muted nearly failed the contrast audit and
        // the fixed 30 pt height clipped the scaled text (XCUITest audit, E2E G3).
        .foregroundStyle(T3M.fg.opacity(0.7))
        .padding(.horizontal, 8).frame(minHeight: 30)
        .contentShape(Rectangle())
    }
}

/// iPhone new chat (home redesign, 2026-12-19): the context row left the bar. This keeps its loading
/// (branch reset and refs of the chosen project) and hosts the branch sheet the + menu opens.
struct MobileDraftContextLoader: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    /// nil: no git project, nothing to load.
    let project: Project?
    @Binding var showBranches: Bool

    func body(content: Content) -> some View {
        content
            .task(id: project?.id) {
                guard project != nil else { return }
                await MobileDraftContext.load(store: store, project: project) { _ in }
            }
            .sheet(isPresented: $showBranches) {
                if let project { MobileDraftBranchSheet(store: store, project: project) }
            }
    }
}

/// Items of the iPhone composer's + menu for a new chat: the computer (when there are several) and,
/// for a git project, the branch and workspace (current checkout or new worktree).
struct MobileDraftPlusMenuItems: View {
    @Bindable var store: FondationStoreViewModel
    let project: Project?
    @Binding var showBranches: Bool
    @State private var ctx = MobileDraftContext.shared
    private let envs = MobileEnvironmentStore.shared

    private var computer: String {
        (store.isConnected ? store.shell?.environment.name : nil)
            ?? envs.saved.first { $0.url == store.baseURL.absoluteString }?.label ?? "Computer"
    }

    private var branch: String {
        ctx.branch ?? store.gitRefs.first { $0.isCurrent && !$0.isRemote }?.name ?? store.gitStatus?.branch ?? "main"
    }

    var body: some View {
        if envs.saved.count > 1 || !store.peers.isEmpty {
            Button { MobileScreens.push(.environmentPicker) } label: {
                Label { Text("Computer"); Text(store.isConnected ? computer : "\(computer), offline") } icon: { Image(systemName: "desktopcomputer") }
            }
        }
        if project != nil && store.gitStatus?.isRepo != false {
            Button { showBranches = true } label: {
                Label {
                    Text(ctx.worktree ? "Base branch" : "Branch")
                    Text(ctx.worktree ? "\(branch), new worktree" : branch)
                } icon: { Image(systemName: ctx.worktree ? "plus.square.on.square" : "arrow.triangle.branch") }
            }
        }
    }
}

struct MobileDraftBranchSheet: View {
    @Bindable var store: FondationStoreViewModel
    let project: Project
    @Environment(\.dismiss) private var dismiss
    @State private var ctx = MobileDraftContext.shared
    @State private var query = ""
    @State private var switching: String?
    @State private var failure: String?
    @State private var loadingRefs = false

    private var branches: [GitBranchRef] {
        let localOnly = store.gitRefs.filter { !$0.isRemote }
        // [ios-parity2] En worktree, les branches distantes sans copie locale sont proposées (badge remote).
        let localNames = Set(localOnly.map(\.name))
        let remote = ctx.worktree ? store.gitRefs.filter { r in
            r.isRemote && !localNames.contains(String(r.name.split(separator: "/", maxSplits: 1).last ?? Substring(r.name)))
        } : []
        let local = localOnly + remote
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? local : local.filter { $0.name.lowercased().contains(q) }
    }

    private var selected: String? {
        ctx.branch ?? store.gitRefs.first { $0.isCurrent && !$0.isRemote }?.name
    }

    var body: some View {
        NavigationStack {
            List {
                // Workspace choice (it left the iPhone home row): current checkout or a new worktree.
                Section {
                    Toggle("New worktree", isOn: $ctx.worktree)
                        .accessibilityHint(ctx.worktree ? "Switches to the current checkout" : "Switches to a new worktree")
                    if ctx.worktree { Toggle("Start from remote", isOn: $ctx.startFromRemote) }
                } footer: {
                    Text(ctx.worktree ? "The chat starts in a new worktree from the branch you pick." : "The chat runs in the current checkout. Picking a branch checks it out.")
                }
                Section {
                    if branches.isEmpty { // [threads-B1] T3 BranchPickerScreen
                        Text(loadingRefs ? "Loading branches…" : (query.isEmpty ? "No branches available" : "No matching branches")).foregroundStyle(T3M.muted)
                    }
                    ForEach(branches) { b in
                        Button { pick(b.name) } label: {
                            HStack {
                                Image(systemName: "arrow.triangle.branch").foregroundStyle(T3M.muted)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(b.name).foregroundStyle(T3M.fg)
                                    if let badge = badge(b) {
                                        Text(badge).font(.scaled(11, weight: .medium)).textCase(.uppercase).foregroundStyle(T3M.muted)
                                    }
                                }
                                Spacer()
                                if switching == b.name { ProgressView() }
                                else if selected == b.name { Image(systemName: "checkmark").foregroundStyle(T3M.primary) }
                            }
                        }
                        .disabled(switching != nil)
                        .accessibilityAddTraits(selected == b.name ? .isSelected : [])
                    }
                }
            }
            .safeAreaInset(edge: .top) { searchField }
            .navigationTitle(ctx.worktree ? "Base branch" : "Branch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .task { loadingRefs = store.gitRefs.isEmpty; await store.refreshGit(projectId: project.id); loadingRefs = false }
            .alert("Could not switch branch", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failure ?? "") }
        }
        .presentationDetents([.medium, .large])
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(T3M.muted)
            TextField("Find a branch", text: $query)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(T3M.muted) }
                    .accessibilityLabel("Clear branch search")
            }
        }
        .padding(.horizontal, 10).frame(height: 36)
        .background(T3M.chip, in: Capsule())
        .padding(.horizontal, 16).padding(.top, 6)
    }

    /// T3 branchBadgeLabel : branche courante ou par défaut du projet.
    /// [ios-parity2] T3 branchBadgeLabel : current, worktree (extraite ailleurs), remote, default.
    private func badge(_ b: GitBranchRef) -> String? {
        if b.isCurrent { return "current" }
        if let wt = b.worktreePath, wt != project.rootPath { return "worktree" }
        if b.isRemote { return "remote" }
        if b.name == (project.defaultBranch ?? "main") { return "default" }
        return nil
    }

    private func pick(_ name: String) {
        if ctx.worktree {
            // Une branche distante « origin/x » part de x côté distant.
            if let r = store.gitRefs.first(where: { $0.name == name && $0.isRemote }), let slash = r.name.firstIndex(of: "/") {
                ctx.branch = String(r.name[r.name.index(after: slash)...])
                ctx.startFromRemote = true
            } else {
                ctx.branch = name
            }
            dismiss()
            return
        }
        // Checkout courant : la branche choisie est checkoutée dans le projet.
        switching = name
        Task {
            do {
                try await MobileGitRunner.switchBranch(store, projectId: project.id, name: name)
                ctx.branch = name
                await store.refreshGit(projectId: project.id)
                switching = nil
                dismiss()
            } catch {
                switching = nil
                let msg = FondationErrorText.describe(error)
                failure = msg.isEmpty || msg == "The host did not answer." ? "The branch could not be checked out." : msg
            }
        }
    }
}
