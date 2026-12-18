import FondationKit
import SwiftUI
import UIKit

// Contrôles Git du fil, T3 iOS :
// - ThreadGitControls.tsx : menu "Git controls" de l'en-tête (branche + état, action rapide, Review changes, More).
// - git/GitOverviewSheet.tsx : feuille ouverte par More (Commit / Push / Create PR, Pull latest, Review changes,
//   Branches & worktrees, Worktree), titre = branche, sous-titre = état, bouton "Refresh repository status".
// - git/GitBranchesSheet.tsx : New branch, New worktree, Existing branches.
// - git/GitCommitSheet.tsx : message, fichiers cochés, Commit changes / Commit on a new branch.
// - git/GitConfirmSheet.tsx : confirmation d'une action sur la branche par défaut.
// - GitActionProgressOverlay.tsx : pastille "Source control" pendant une action.
// Règles d'action : packages/client-runtime/src/state/gitActions.ts (resolveQuickAction, buildMenuItems).

/// État Git lu par les contrôles (statut du projet du fil, branche du fil s'il a son worktree).
struct MobileGitState: Equatable {
    var isRepo = true
    var branch: String?
    var changed = 0
    var ahead = 0
    var behind = 0
    var hasUpstream = false
    var hasRemote = false
    var openPR: PullRequestSummary?
    var known = false

    init() {}

    init(_ s: GitStatusInfo?, threadBranch: String?, worktree: Bool, prs: [PullRequestSummary]) {
        guard let s else { branch = threadBranch; return }
        known = true
        isRepo = s.isRepo
        // [ios-threads] Fil local : la branche vient du dépôt (null = HEAD détachée, T3 "Detached HEAD") ; la branche
        // enregistrée à la création du fil n'est qu'un repli pour un statut sans dépôt.
        branch = worktree ? (threadBranch ?? s.branch) : (s.isRepo ? s.branch : threadBranch)
        changed = s.dirtyFiles
        ahead = Int(s.ahead)
        behind = Int(s.behind)
        hasUpstream = s.hasUpstream ?? (s.ahead > 0 || s.behind > 0)
        hasRemote = s.hasRemote ?? hasUpstream
        openPR = prs.first { $0.state.lowercased() == "open" && $0.headRef == branch }
    }

    /// T3 `isDefaultRef` : la branche par défaut du dépôt.
    var isDefault: Bool { ["main", "master", "trunk", "develop"].contains(branch ?? "") }
}

enum MobileGitAction: String {
    case commit, push, commitPush = "commit_push", commitPushPR = "commit_push_pr", createPR = "create_pr"

    var includesCommit: Bool { self == .commit || self == .commitPush || self == .commitPushPR }
    var confirmable: Bool { self != .commit }
}

enum MobileGitLogic {
    enum Kind: Equatable { case hint, pull, openPR, run(MobileGitAction) }

    struct Quick: Equatable {
        var label: String
        var disabled: Bool
        var kind: Kind
        var hint: String?

        var icon: String {
            switch kind {
            case .pull: "arrow.down.circle"
            case .openPR: "arrow.up.right.circle"
            case .run(.commit): "checkmark.circle"
            case .run(.push), .run(.commitPush): "arrow.up.circle"
            default: "arrow.up.right.circle"
            }
        }
    }

    /// gitActions.ts `resolveQuickAction` (terme PR).
    static func quick(_ s: MobileGitState, busy: Bool) -> Quick {
        if !s.isRepo {
            return Quick(label: "Git unavailable", disabled: true, kind: .hint, hint: "This workspace is not a git repository.")
        }
        if busy { return Quick(label: "Commit", disabled: true, kind: .hint, hint: "Git action in progress.") }
        if !s.known { return Quick(label: "Commit", disabled: true, kind: .hint, hint: "Git status is unavailable.") }
        guard s.branch != nil else {
            return Quick(label: "Commit", disabled: true, kind: .hint, hint: "Create and checkout a branch before pushing or opening a PR.")
        }
        let hasPR = s.openPR != nil, ahead = s.ahead > 0, behind = s.behind > 0
        if s.changed > 0 {
            if behind || (!s.hasUpstream && !s.hasRemote) { return Quick(label: "Commit", disabled: false, kind: .run(.commit)) }
            if hasPR || s.isDefault { return Quick(label: "Commit & push", disabled: false, kind: .run(.commitPush)) }
            return Quick(label: "Commit, push & PR", disabled: false, kind: .run(.commitPushPR))
        }
        if !s.hasUpstream {
            if !s.hasRemote {
                if hasPR && !ahead { return Quick(label: "View PR", disabled: false, kind: .openPR) }
                return Quick(label: "Push", disabled: true, kind: .hint, hint: "Add an \"origin\" remote before pushing or creating a PR.")
            }
            if !ahead {
                if hasPR { return Quick(label: "View PR", disabled: false, kind: .openPR) }
                return Quick(label: "Push", disabled: true, kind: .hint, hint: "No local commits to push.")
            }
            if hasPR || s.isDefault { return Quick(label: "Push", disabled: false, kind: .run(.push)) }
            return Quick(label: "Push & create PR", disabled: false, kind: .run(.createPR))
        }
        if ahead && behind {
            return Quick(label: "Sync branch", disabled: true, kind: .hint, hint: "Branch has diverged from upstream. Rebase/merge first.")
        }
        if behind { return Quick(label: "Pull", disabled: false, kind: .pull) }
        if ahead {
            if hasPR || s.isDefault { return Quick(label: "Push", disabled: false, kind: .run(.push)) }
            return Quick(label: "Push & create PR", disabled: false, kind: .run(.createPR))
        }
        if hasPR { return Quick(label: "View PR", disabled: false, kind: .openPR) }
        return Quick(label: "Commit", disabled: true, kind: .hint, hint: "Branch is up to date. No action needed.")
    }

    struct Item: Identifiable, Equatable {
        let id: String
        let label: String
        let icon: String
        let disabled: Bool
        let detail: String?
    }

    /// gitActions.ts `buildMenuItems` + GitOverviewSheet `rowStatusDetail` / `getGitActionDisabledReason`.
    static func items(_ s: MobileGitState, busy: Bool) -> [Item] {
        guard s.isRepo, s.known else { return [] }
        let hasBranch = s.branch != nil, hasPR = s.openPR != nil
        let canPushNoUpstream = s.hasRemote && !s.hasUpstream
        let canCommit = !busy && s.changed > 0
        let canPush = !busy && hasBranch && s.changed == 0 && s.behind == 0 && s.ahead > 0 && (s.hasUpstream || canPushNoUpstream)
        let canCreate = !busy && hasBranch && !hasPR && s.ahead > 0 && s.behind == 0 && (s.hasUpstream || canPushNoUpstream)
        func reason(_ ok: Bool, _ why: String) -> String? { ok ? nil : (busy ? "Git action in progress." : why) }
        let commitDetail = canCommit ? (s.changed == 1 ? "1 file changed" : "\(s.changed) files changed")
            : reason(false, "Worktree is clean. Make changes before committing.")
        let pushDetail = canPush ? (s.ahead == 1 ? "1 commit ahead" : "\(s.ahead) commits ahead")
            : reason(false, s.changed > 0 ? "Commit or stash local changes before pushing."
                     : s.behind > 0 ? "Branch is behind upstream. Pull/rebase before pushing."
                     : !s.hasUpstream && !s.hasRemote ? "Add an \"origin\" remote before pushing."
                     : "No local commits to push.")
        var out = [
            Item(id: "commit", label: "Commit", icon: "checkmark.circle", disabled: !canCommit, detail: commitDetail),
            Item(id: "push", label: "Push", icon: "arrow.up.circle", disabled: !canPush, detail: pushDetail),
        ]
        if let pr = s.openPR {
            out.append(Item(id: "pr", label: "View PR", icon: "arrow.up.right.circle", disabled: busy, detail: "PR #\(pr.number) open"))
        } else {
            out.append(Item(id: "pr", label: "Create PR", icon: "arrow.up.right.circle", disabled: !canCreate,
                            detail: canCreate ? nil : reason(false, s.ahead == 0 ? "No local commits to include in a PR."
                                                               : s.behind > 0 ? "Branch is behind upstream. Pull/rebase before creating a PR."
                                                               : "Add an \"origin\" remote before creating a PR.")))
        }
        return out
    }

    /// ThreadGitControls.logic.ts `compactMenuStatus`.
    static func compactStatus(_ s: MobileGitState) -> String {
        guard s.known else { return "Checking status" }
        guard s.isRepo else { return "Not a repo" }
        var parts: [String] = []
        if s.changed > 0 { parts.append("\(s.changed) changed") } else if s.ahead == 0 && s.behind == 0 { parts.append("Clean") }
        if s.ahead > 0 { parts.append("\(s.ahead) ahead") }
        if s.behind > 0 { parts.append("\(s.behind) behind") }
        return parts.joined(separator: " · ")
    }

    /// gitSheetComponents.tsx `statusSummary`.
    static func summary(_ s: MobileGitState) -> String {
        guard s.known else { return "Loading branch status…" }
        guard s.isRepo else { return "Not a git repository" }
        var parts: [String] = []
        if s.changed > 0 { parts.append(s.changed == 1 ? "1 file changed" : "\(s.changed) files changed") }
        else if s.ahead == 0 && s.behind == 0 { parts.append("Clean") }
        if s.ahead > 0 { parts.append("\(s.ahead) ahead") }
        if s.behind > 0 { parts.append("\(s.behind) behind") }
        if let pr = s.openPR { parts.append("PR #\(pr.number) open") }
        return parts.joined(separator: " · ")
    }

    /// `compactMenuBranchLabel` : coupe au milieu à 18 caractères.
    static func compactBranch(_ b: String) -> String {
        guard b.count > 18 else { return b }
        let head = Int((Double(17) / 2).rounded(.up)), tail = 17 / 2
        return String(b.prefix(head)) + "…" + String(b.suffix(tail))
    }

    /// GitConfirmSheet : textes de `resolveDefaultBranchActionDialogCopy`.
    static func confirmCopy(_ a: MobileGitAction, branch: String) -> (title: String, description: String, cont: String) {
        let tail = "You can continue on this branch or create a feature branch and run the same action there."
        switch a {
        case .commitPush:
            return ("Commit & push to default branch?", "This action will commit and push changes on \"\(branch)\". \(tail)", "Commit & push to \(branch)")
        case .push:
            return ("Push to default branch?", "This action will push local commits on \"\(branch)\". \(tail)", "Push to \(branch)")
        case .commitPushPR:
            return ("Commit, push & create PR from default branch?", "This action will commit, push, and create a PR on \"\(branch)\". \(tail)", "Commit, push & create PR")
        default:
            return ("Push & create PR from default branch?", "This action will push local commits and create a PR on \"\(branch)\". \(tail)", "Push & create PR")
        }
    }

    /// Nom de branche libre pour "Feature branch & continue" / "Commit on a new branch".
    static func featureBranch(existing: [String]) -> String {
        var n = 1
        while existing.contains("feature/update-\(n)") { n += 1 }
        return "feature/update-\(n)"
    }
}

enum MobileGitSheet: String, Identifiable {
    case overview, branches, commit, confirm
    var id: String { rawValue }
}

/// Feuille ouverte et action en cours, partagées par le menu de l'en-tête et les feuilles.
@MainActor @Observable
final class MobileGitRouter {
    static let shared = MobileGitRouter()
    var sheet: MobileGitSheet?
    var confirm: MobileGitAction?
    /// Libellé de l'action en cours (T3 `gitOperationLabel`).
    var busy: String? { didSet { if busy != nil && oldValue == nil { busySince = Date() } } }
    /// [ios-parity2] Début de l'action (T3 use-vcs-action-state « Running for Ns »).
    var busySince = Date()
    /// [ios-parity2] Confirmation brève après une action réussie (T3 reportGitActionResult success).
    var success: String?
    /// [w4] PR créée par l'action : bouton « View » de la confirmation.
    var successURL: URL?
    var failure: String?
    /// [threads-A] Raison d'un pull de brouillon refusé (alerte « Could not pull »).
    var pullFailure: String?
}

// MARK: - Actions

@MainActor
enum MobileGitRunner {
    /// `projectId` set: project git route scoped to the selected thread (its worktree, if any).
    private static func send(_ store: FondationStoreViewModel, _ method: String, _ path: String, projectId: String? = nil, _ body: [String: Any]?) async -> (Int, Data) {
        let url = projectId.map { store.gitURL(path, projectId: $0) } ?? store.baseURL.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return (0, Data()) }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private static func ok(_ r: (Int, Data)) throws {
        guard (200..<300).contains(r.0) else {
            let text = String(data: r.1, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "The host did not answer."
            throw NSError(domain: "git", code: r.0, userInfo: [NSLocalizedDescriptionKey: text])
        }
    }

    struct ChangedFile: Decodable, Identifiable, Equatable {
        let path: String
        let status: String
        var id: String { path }
    }

    static func changedFiles(_ store: FondationStoreViewModel, projectId: String) async -> [ChangedFile]? {
        let r = await send(store, "GET", "api/projects/\(projectId)/git/changed-files", projectId: projectId, nil)
        guard (200..<300).contains(r.0) else { return nil }
        return try? JSONDecoder().decode([ChangedFile].self, from: r.1)
    }

    static func commit(_ store: FondationStoreViewModel, projectId: String, files: [String], message: String, newBranch: String?) async throws {
        var body: [String: Any] = ["files": files, "message": message]
        if let newBranch { body["new_branch"] = newBranch }
        try ok(await send(store, "POST", "api/projects/\(projectId)/git/commit-selected", projectId: projectId, body))
    }

    static func push(_ store: FondationStoreViewModel, projectId: String) async throws {
        let r = await send(store, "POST", "api/projects/\(projectId)/git/push", projectId: projectId, [:])
        if r.0 == 428 { await store.gitPush(projectId: projectId); return }
        try ok(r)
    }

    static func createPR(_ store: FondationStoreViewModel, projectId: String, title: String) async throws {
        try ok(await send(store, "POST", "api/projects/\(projectId)/prs", projectId: projectId, ["title": title, "body": ""]))
    }

    static func createBranch(_ store: FondationStoreViewModel, projectId: String, name: String) async throws {
        try ok(await send(store, "POST", "api/projects/\(projectId)/git/branch", projectId: projectId, ["name": name]))
    }

    static func switchBranch(_ store: FondationStoreViewModel, projectId: String, name: String) async throws {
        try ok(await send(store, "POST", "api/projects/\(projectId)/git/switch", projectId: projectId, ["name": name]))
    }

    static func pull(_ store: FondationStoreViewModel, projectId: String) async throws {
        try ok(await send(store, "POST", "api/projects/\(projectId)/git/pull", projectId: projectId, [:]))
    }

    static func createWorktree(_ store: FondationStoreViewModel, threadId: String, base: String, branch: String) async throws {
        try ok(await send(store, "POST", "api/threads/\(threadId)/worktree", ["base_branch": base, "branch": branch]))
    }

    /// Lance une action (T3 `onRunSelectedThreadGitAction`), pastille "Source control" pendant l'exécution.
    static func run(_ store: FondationStoreViewModel, label: String, _ work: @escaping @MainActor () async throws -> Void) {
        let router = MobileGitRouter.shared
        guard router.busy == nil, let pid = store.selectedThread?.projectId else { return }
        router.busy = label
        Task { @MainActor in
            do { try await work() } catch { router.failure = error.localizedDescription }
            router.busy = nil
            await store.refreshGit(projectId: pid)
            await store.refreshPullRequestsAndIssues(projectId: pid)
        }
    }

    /// [threads-A] Pull d'un brouillon (aucun fil enregistré) : dossier du projet, échec dans `pullFailure`.
    static func runDraftPull(_ store: FondationStoreViewModel, projectId: String) {
        let router = MobileGitRouter.shared
        guard router.busy == nil else { return }
        router.busy = "Pulling…"
        Task { @MainActor in
            do { try await pull(store, projectId: projectId) } catch { router.pullFailure = error.localizedDescription }
            router.busy = nil
            await store.refreshGit(projectId: projectId)
        }
    }

    /// Action complète : commit (tous les fichiers, message auto), push, PR selon `action`.
    static func perform(_ store: FondationStoreViewModel, _ action: MobileGitAction, featureBranch: Bool = false) {
        guard let pid = store.selectedThread?.projectId else { return }
        let label = action.includesCommit ? "Committing…" : action == .push ? "Pushing…" : "Creating PR…"
        run(store, label: label) {
            if featureBranch && !action.includesCommit {
                try await createBranch(store, projectId: pid, name: MobileGitLogic.featureBranch(existing: store.gitRefs.map(\.name)))
            }
            if action.includesCommit {
                let files = await changedFiles(store, projectId: pid)?.map(\.path) ?? []
                try await commit(store, projectId: pid, files: files, message: "",
                                 newBranch: featureBranch ? MobileGitLogic.featureBranch(existing: store.gitRefs.map(\.name)) : nil)
            }
            if action == .commit { return }
            try await push(store, projectId: pid)
            if action == .commitPushPR || action == .createPR {
                try await createPR(store, projectId: pid, title: store.gitCommits.first?.message ?? store.selectedThread?.title ?? "Update")
                // [w4] T3 GitActionProgressOverlay : la PR créée se voit d'un appui (« View »).
                await store.refreshPullRequestsAndIssues(projectId: pid)
                let branch = store.gitStatus?.branch ?? store.selectedThread?.branch
                if let pr = store.pullRequests.first(where: { $0.state.lowercased() == "open" && $0.headRef == branch }),
                   let url = URL(string: pr.url) {
                    MobileGitRouter.shared.successURL = url
                    MobileGitRouter.shared.success = "Pull request #\(pr.number) created"
                }
            }
        }
    }

    /// Action rapide ou ligne de feuille : confirmation T3 sur la branche par défaut, sinon exécution.
    static func request(_ store: FondationStoreViewModel, _ action: MobileGitAction, state: MobileGitState) {
        let router = MobileGitRouter.shared
        if action.confirmable && state.isDefault && state.branch != nil {
            router.confirm = action
            router.sheet = .confirm
            return
        }
        router.sheet = nil
        perform(store, action)
    }

    static func openPR(_ s: MobileGitState) {
        guard let pr = s.openPR else {
            MobileThreadPRLinks.alert("No open PR", "This branch does not have an open pull request.")
            return
        }
        guard let url = URL(string: pr.url) else {
            MobileThreadPRLinks.alert("Unable to open PR", "The pull request could not be opened.")
            return
        }
        UIApplication.shared.open(url) { ok in
            if !ok { MobileThreadPRLinks.alert("Unable to open PR", "The pull request could not be opened.") }
        }
    }
}

extension FondationStoreViewModel {
    /// État Git du fil affiché (statut du projet, branche du fil s'il a son worktree).
    var mobileGitState: MobileGitState {
        let t = selectedThread ?? currentPage?.thread
        return MobileGitState(gitStatus, threadBranch: t?.branch, worktree: t?.worktreePath != nil, prs: pullRequests)
    }
}

// MARK: - Menu de l'en-tête

/// Contenu du menu "Git controls" (ThreadGitControls.tsx `useThreadGitMenuDefinition`).
struct MobileThreadGitMenuItems: View {
    var store: FondationStoreViewModel
    let onReview: () -> Void
    /// [ios-threads] Brouillon (ThreadGitControls.tsx `hasThread === false`).
    var isDraft: Bool = false
    /// [threads-A] Projet du brouillon : DraftThreadHeader.tsx `onPull` tire son dossier.
    var draftProjectId: String? = nil
    /// Simple mode (PLAN 2.3): the Git menu of the thread is advanced; "Review changes" stays.
    @UIModeSetting private var uiMode

    var body: some View {
        if uiMode == .advanced { gitItems }
        reviewItem
        if uiMode == .advanced { moreItems }
    }

    @ViewBuilder private var gitItems: some View {
        let s = store.mobileGitState
        // [threads-B2] T3 ThreadGitControls.tsx 123-130 : sans source-control:write, pull et actions grisés.
        let q = MobileThreadB2Git.scoped(MobileGitLogic.quick(s, busy: MobileGitRouter.shared.busy != nil))
        let shape = store.mobileRepositoryShape // [ios-thread] multi-dépôts (MobileThreadMergeBack.swift)
        if shape.repositoriesOnly {
            // T3 : un fil worktree d'un tel dossier garde sa branche, ses dépôts sont dessus.
            if let b = store.selectedThread?.branch {
                Button {} label: {
                    Label(MobileGitLogic.compactBranch(b), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    Text("Repository worktrees")
                }
            }
        } else {
        // [ios-threads] Ligne d'état (branche ou "Detached HEAD") : UIMenu cache les éléments désactivés à
        // l'accessibilité, alors que T3 les lit ; ligne active sans action pour qu'elle soit lue.
        Button {} label: {
            Label(MobileGitLogic.compactBranch(s.branch ?? "Detached HEAD"), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
            Text(MobileGitLogic.compactStatus(s))
        }
        Button {
            switch q.kind {
            case .pull:
                if isDraft, let pid = draftProjectId {
                    // [threads-A] T3 DraftThreadHeader: a failed pull says "Could not pull" with the reason.
                    MobileGitRunner.runDraftPull(store, projectId: pid)
                } else if let pid = store.selectedThread?.projectId {
                    MobileGitRunner.run(store, label: "Pulling…") { try await MobileGitRunner.pull(store, projectId: pid) }
                }
            case .openPR: MobileThreadB2Git.openExistingPR(store) // [threads-B2] état relu à l'appui, terme MR/CR
            case .run(let a):
                // [threads-B2] T3 runActionWithPrompt : brouillon sur la branche par défaut -> « Choose a feature branch ».
                if isDraft && a.confirmable && s.isDefault && s.branch != nil {
                    MobileThreadPRLinks.alert("Choose a feature branch", "Switch branches before publishing changes from this draft.")
                } else {
                    MobileGitRunner.request(store, a, state: s)
                }
            case .hint: break
            }
        } label: {
            Label(q.label, systemImage: q.icon)
            if q.disabled { Text(q.hint ?? "This action is unavailable.") }
        }
        .disabled(q.disabled)
        }
    }

    private var reviewItem: some View {
        let s = store.mobileGitState
        let shape = store.mobileRepositoryShape
        return Button(action: onReview) {
            Label("Review changes", systemImage: "text.bubble")
            Text(isDraft ? "Available after the first message"
                 : s.isRepo && !shape.repositoriesOnly ? "Turn diffs and worktree changes" : "Turn diffs")
        }
        .disabled(!(s.isRepo || shape.repositoriesOnly) || isDraft)
        .accessibilityIdentifier("fd.diff.open") // E2E contract
    }

    @ViewBuilder private var moreItems: some View {
        let shape = store.mobileRepositoryShape
        MobileThreadMergeBackMenuItem(store: store)
        MobileScreensLinkedPRsMenuItem(store: store) // [ios-screens] ThreadPullRequestsSheet
        Button { MobileGitRouter.shared.sheet = .overview } label: {
            Label("More", systemImage: "ellipsis")
            Text(isDraft ? "Available after the first message" : shape.repositoriesOnly ? "Repositories"
                 : shape.tracksRepositories ? "Commit, branches, repositories" : "Commit, files, branches")
        }
        .disabled(isDraft)
    }
}

// MARK: - Feuilles

/// Feuilles Git et pastille de progression, posées sur l'écran du fil.
struct MobileThreadGitSheets: ViewModifier {
    var store: FondationStoreViewModel
    let onReview: () -> Void
    @State private var router = MobileGitRouter.shared

    func body(content: Content) -> some View {
        content
            .modifier(MobileThreadMergeBackHost(store: store)) // [ios-thread] Merge back to source
            .task(id: store.selectedThread?.id) {
                guard let pid = store.selectedThread?.projectId else { return }
                await store.refreshGit(projectId: pid)
                await store.refreshPullRequestsAndIssues(projectId: pid)
                if let tid = store.selectedThread?.id { await MobileScreensThreadPRCache.shared.load(store: store, threadId: tid) } // [ios-screens]
            }
            .sheet(item: $router.sheet) { sheet in
                Group {
                    switch sheet {
                    case .overview: MobileGitOverviewSheet(store: store, onReview: onReview)
                    case .branches: MobileGitBranchesSheet(store: store)
                    case .commit: MobileGitCommitSheet(store: store)
                    case .confirm: MobileGitConfirmSheet(store: store)
                    }
                }
                .presentationDetents(sheet == .confirm ? [.medium] : [.large])
                .presentationDragIndicator(.visible)
            }
            .overlay(alignment: .top) {
                if let label = router.busy {
                    // GitActionProgressOverlay.tsx : pastille "Source control" + libellé de l'action.
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(label).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
                        TimelineView(.periodic(from: router.busySince, by: 1)) { ctx in
                            let elapsed = Int(ctx.date.timeIntervalSince(router.busySince))
                            if elapsed >= 2 {
                                Text("Running for \(elapsed)s").font(.system(size: 12)).monospacedDigit().foregroundStyle(T3M.muted)
                            }
                        }
                    }
                    .padding(.horizontal, 14).frame(height: 36)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Source control, \(label)")
                    .transition(.opacity)
                } else if let done = router.success {
                    HStack(spacing: 10) {
                        Label(done, systemImage: "checkmark.circle.fill")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
                        if let url = router.successURL {
                            Button("View") { UIApplication.shared.open(url); router.success = nil; router.successURL = nil }
                                .font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.primary)
                                .accessibilityLabel("View")
                        }
                    }
                        .padding(.horizontal, 14).frame(height: 36)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 8)
                        .transition(.opacity)
                        .task(id: done) {
                            try? await Task.sleep(for: .seconds(router.successURL == nil ? 2.5 : 6))
                            if router.success == done { router.success = nil; router.successURL = nil }
                        }
                }
            }
            .alert("Git action failed", isPresented: Binding(get: { router.failure != nil }, set: { if !$0 { router.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(router.failure ?? "") }
            .alert("Could not pull", isPresented: Binding(get: { router.pullFailure != nil }, set: { if !$0 { router.pullFailure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(router.pullFailure ?? "") }
    }
}

private struct MobileGitRow: View {
    let icon: String
    let label: String
    var detail: String?
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 17)).foregroundStyle(disabled ? T3M.muted : T3M.fg).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.system(size: 16)).foregroundStyle(disabled ? T3M.muted : T3M.fg)
                    if let detail { Text(detail).font(.system(size: 13)).foregroundStyle(T3M.muted) }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityElement(children: .combine)
    }
}

struct MobileGitOverviewSheet: View {
    var store: FondationStoreViewModel
    let onReview: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var refreshing = false

    var body: some View {
        let s = store.mobileGitState
        let busy = MobileGitRouter.shared.busy != nil
        let thread = store.selectedThread ?? store.currentPage?.thread
        NavigationStack {
            List {
                let items = MobileGitLogic.items(s, busy: busy)
                if !items.isEmpty || s.behind > 0 {
                    Section {
                        ForEach(items) { it in
                            MobileGitRow(icon: it.icon, label: it.label, detail: it.detail, disabled: it.disabled) { press(it, s) }
                        }
                        if s.behind > 0 {
                            MobileGitRow(icon: "arrow.down.circle", label: "Pull latest",
                                         detail: s.behind == 1 ? "1 commit behind upstream" : "\(s.behind) commits behind upstream",
                                         disabled: busy || !s.isRepo) {
                                guard let pid = thread?.projectId else { return }
                                MobileGitRouter.shared.sheet = nil
                                let branch = s.branch
                                MobileGitRunner.run(store, label: "Pulling…") {
                                    try await MobileGitRunner.pull(store, projectId: pid)
                                    if let branch { MobileGitRouter.shared.success = "Pulled latest on \(branch)" }
                                }
                            }
                        }
                    }
                }
                Section {
                    // [ios-parity2] T3 : un projet qui suit des dépôts n'a que les diffs de tours.
                    let trackedCount = thread.flatMap { MobileThreadARepositoryPins.shared.tracked[$0.projectId] }?.filter { $0.relativePath != "." }.count ?? 0
                    MobileGitRow(icon: "text.bubble", label: "Review changes",
                                 detail: trackedCount > 0 ? "Inspect turn diffs" : "Inspect changes, uncommitted edits, and turn diffs",
                                 disabled: busy || !(s.isRepo || trackedCount > 0)) {
                        MobileGitRouter.shared.sheet = nil
                        onReview()
                    }
                    // [ios-parity2] T3 canChangeThreadBranch : un fil au travail ne change pas de branche.
                    MobileGitRow(icon: "point.topleft.down.to.point.bottomright.curvepath", label: "Branches & worktrees",
                                 detail: thread?.runState.isWorking == true ? "View branches and worktrees" : "Switch branch, create branch, or move to a worktree",
                                 disabled: busy || !s.isRepo) {
                        MobileGitRouter.shared.sheet = .branches
                    }
                }
                // [ios-threads] T3 GitOverviewSheet : "Linked pull requests" + "Link pull request".
                if let tid = thread?.id, s.isRepo {
                    MobileThreadALinkedPRSection(store: store, threadId: tid, onClose: { MobileGitRouter.shared.sheet = nil })
                }
                // [threads-A] T3 ThreadRepositoryRows + "Remove from this thread" (MobileThreadARepositoryPins.swift).
                if let tid = thread?.id, let pid = thread?.projectId {
                    // [threads-B2] section T3 complète (dossier de tâche, Show N more, No other repositories…).
                    MobileThreadB2RepositoryRows(store: store, threadId: tid, projectId: pid, threadFolderIsRepo: s.isRepo)
                }
                if let wt = thread?.worktreePath {
                    Section("Worktree") {
                        Text(wt).font(.system(size: 13)).foregroundStyle(T3M.muted).textSelection(.enabled)
                    }
                }
            }
            .listStyle(.insetGrouped)
            // [threads-A] tracked repositories for the "Repositories" section (MobileThreadARepositoryPins.swift).
            .task(id: thread?.projectId) {
                if let pid = thread?.projectId { await MobileThreadARepositoryPins.shared.loadTracked(store: store, projectId: pid) }
            }
            .refreshable { await refresh() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(s.branch ?? "Detached HEAD").font(.system(size: 16, weight: .semibold)).lineLimit(1)
                        Text(MobileGitLogic.summary(s)).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(busy || refreshing)
                        .accessibilityLabel("Refresh repository status")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
    }

    private func refresh() async {
        guard let pid = store.selectedThread?.projectId else { return }
        refreshing = true
        await store.refreshGit(projectId: pid)
        await store.refreshPullRequestsAndIssues(projectId: pid)
        refreshing = false
    }

    private func press(_ it: MobileGitLogic.Item, _ s: MobileGitState) {
        switch it.id {
        case "commit": MobileGitRouter.shared.sheet = .commit
        case "push": MobileGitRunner.request(store, .push, state: s)
        default:
            if s.openPR != nil { MobileGitRunner.openPR(s) } else { MobileGitRunner.request(store, .createPR, state: s) }
        }
    }
}

struct MobileGitBranchesSheet: View {
    var store: FondationStoreViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var newBranch = ""
    @State private var base: String?
    @State private var worktreeBranch = ""
    @State private var loaded = false
    /// [ios-threads] Pages de branches (T3 GitBranchesSheet `branchPages`, "Load more").
    @State private var shownBranches = 50

    var body: some View {
        let s = store.mobileGitState
        let busy = MobileGitRouter.shared.busy != nil
        let thread = store.selectedThread ?? store.currentPage?.thread
        let allLocals = store.gitRefs.filter { !$0.isRemote }
        let locals = Array(allLocals.prefix(shownBranches))
        let worktreeByBranch = Dictionary(store.worktrees.compactMap { w in w.branch.map { ($0, w.path) } }, uniquingKeysWith: { a, _ in a })
        NavigationStack {
            Form {
                Section("New branch") {
                    TextField("feature/mobile-polish", text: $newBranch)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("New branch name")
                    Button {
                        let name = newBranch.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "-")
                        guard !name.isEmpty, let pid = thread?.projectId else { return }
                        MobileGitRouter.shared.sheet = nil
                        MobileGitRunner.run(store, label: "Creating branch…") { try await MobileGitRunner.createBranch(store, projectId: pid, name: name) }
                    } label: { Label("Create & checkout", systemImage: "plus") }
                        .disabled(busy || newBranch.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Section("New worktree") {
                    LabeledContent("Base branch") {
                        TextField("main", text: Binding(get: { base ?? s.branch ?? "main" }, set: { base = $0 }))
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityLabel("Worktree base branch")
                    }
                    LabeledContent("New branch") {
                        TextField("feature/mobile-thread", text: $worktreeBranch)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityLabel("Worktree branch name")
                    }
                    Button {
                        let b = (base ?? s.branch ?? "main").trimmingCharacters(in: .whitespaces)
                        let n = worktreeBranch.trimmingCharacters(in: .whitespaces)
                        guard !b.isEmpty, !n.isEmpty, let tid = thread?.id else { return }
                        MobileGitRouter.shared.sheet = nil
                        MobileGitRunner.run(store, label: "Creating worktree…") {
                            try await MobileGitRunner.createWorktree(store, threadId: tid, base: b, branch: n)
                            await store.refreshShell()
                        }
                    } label: { Label("Create worktree", systemImage: "square.split.2x1") }
                        .disabled(busy || (base ?? s.branch ?? "main").trimmingCharacters(in: .whitespaces).isEmpty
                                  || worktreeBranch.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Section {
                    ForEach(locals) { ref in
                        let wt = worktreeByBranch[ref.name]
                        let here = ref.isCurrent || (wt != nil && wt == thread?.worktreePath)
                        let elsewhere = wt != nil && !here
                        Button {
                            guard !ref.isCurrent, let pid = thread?.projectId else { return }
                            MobileGitRouter.shared.sheet = nil
                            MobileGitRunner.run(store, label: "Switching branch…") { try await MobileGitRunner.switchBranch(store, projectId: pid, name: ref.name) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ref.name).foregroundStyle(T3M.fg)
                                    Text(wt != nil ? (here ? "Checked out in this thread" : "Checked out in another worktree")
                                         : ["main", "master"].contains(ref.name) ? "Default branch" : "Local branch")
                                        .font(.system(size: 13)).foregroundStyle(T3M.muted)
                                }
                                Spacer()
                                if ref.isCurrent { Image(systemName: "checkmark").foregroundStyle(T3M.primary) }
                            }
                        }
                        .disabled(busy || elsewhere)
                        .accessibilityAddTraits(ref.isCurrent ? .isSelected : [])
                    }
                } header: { Text("Existing branches") } footer: {
                    if !loaded && locals.isEmpty { Text("Loading branches...") }
                    else if locals.isEmpty { Text("No local branches found.") }
                }
                if allLocals.count > locals.count {
                    Section {
                        Button { shownBranches += 50 } label: { Label("Load more", systemImage: "arrow.down.circle") }
                            .accessibilityLabel("Load more")
                    }
                }
            }
            .navigationTitle("Branches & worktrees")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
            .task {
                if let pid = thread?.projectId { await store.refreshGit(projectId: pid) }
                loaded = true
            }
        }
    }
}

struct MobileGitCommitSheet: View {
    var store: FondationStoreViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var files: [MobileGitRunner.ChangedFile]?
    @State private var stats: [String: (Int, Int)] = [:]
    @State private var excluded: Set<String> = []
    @State private var loadError: String?

    var body: some View {
        let s = store.mobileGitState
        let busy = MobileGitRouter.shared.busy != nil
        let all = files ?? []
        let selected = all.filter { !excluded.contains($0.path) }
        let ins = selected.reduce(0) { $0 + (stats[$1.path]?.0 ?? 0) }
        let del = selected.reduce(0) { $0 + (stats[$1.path]?.1 ?? 0) }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if s.isDefault {
                        Text("You’re on the default branch. You can create a new branch when committing.")
                            .font(.system(size: 14)).foregroundStyle(T3M.warning)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Commit message").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
                        TextField("Describe your changes…", text: $message, axis: .vertical)
                            .lineLimit(4...8)
                            .padding(.horizontal, 16).padding(.vertical, 12)
                            .background(T3M.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .accessibilityLabel("Commit message")
                        Text("Leave empty to generate a message automatically.").font(.system(size: 12)).foregroundStyle(T3M.muted)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Changed files").font(.system(size: 16, weight: .bold)).foregroundStyle(T3M.fg)
                                if !all.isEmpty {
                                    Text("\(selected.count) of \(all.count) selected · +\(ins) −\(del)").font(.system(size: 12)).foregroundStyle(T3M.muted)
                                }
                            }
                            Spacer()
                            if !all.isEmpty {
                                Button(selected.count == all.count ? "Deselect all" : "Select all") {
                                    excluded = selected.count == all.count ? Set(all.map(\.path)) : []
                                }
                                .font(.system(size: 15, weight: .medium))
                            }
                        }
                        .padding(.bottom, 8)
                        if files == nil && loadError == nil {
                            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 16)
                        } else if let loadError {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(loadError).font(.system(size: 14)).foregroundStyle(T3M.danger)
                                Button("Try again") { Task { await load() } }.buttonStyle(.bordered)
                            }
                            .padding(.vertical, 12)
                        } else if all.isEmpty {
                            Text("No changed files to commit.").font(.system(size: 14)).foregroundStyle(T3M.muted).padding(.vertical, 16)
                        } else {
                            ForEach(all) { f in fileRow(f) }
                        }
                    }
                    VStack(spacing: 8) {
                        Button { submit(newBranch: false) } label: {
                            Label("Commit changes", systemImage: "checkmark").frame(maxWidth: .infinity).frame(height: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selected.isEmpty || busy)
                        Button { submit(newBranch: true) } label: {
                            Label("Commit on a new branch", systemImage: "arrow.branch").frame(maxWidth: .infinity).frame(height: 44)
                        }
                        .disabled(selected.isEmpty || busy)
                    }
                }
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Commit changes").font(.system(size: 16, weight: .semibold))
                        Text(s.known ? (s.branch ?? "(detached HEAD)") : "").font(.system(size: 12)).foregroundStyle(T3M.muted)
                    }
                    .accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }.accessibilityLabel("Cancel commit")
                }
            }
            .task { await load() }
        }
    }

    private func fileRow(_ f: MobileGitRunner.ChangedFile) -> some View {
        let included = !excluded.contains(f.path)
        let name = (f.path as NSString).lastPathComponent
        let dir = (f.path as NSString).deletingLastPathComponent
        let st = stats[f.path] ?? (0, 0)
        return Button {
            if included { excluded.insert(f.path) } else { excluded.remove(f.path) }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    if included {
                        Circle().fill(T3M.primary)
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    } else {
                        Circle().stroke(T3M.muted, lineWidth: 1)
                    }
                }
                .frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1).truncationMode(.middle)
                    if !dir.isEmpty { Text(dir).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 0)
                Text("+\(st.0)").font(.system(size: 12)).foregroundStyle(FondationPalette.doneGreen)
                Text("−\(st.1)").font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
            }
            .frame(minHeight: 64)
            .overlay(alignment: .top) { Rectangle().fill(T3M.border).frame(height: 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(f.path)
        .accessibilityValue(included ? "checked" : "unchecked")
        .accessibilityAddTraits(included ? .isSelected : [])
    }

    private func load() async {
        loadError = nil
        guard let t = store.selectedThread ?? store.currentPage?.thread else { return }
        guard let list = await MobileGitRunner.changedFiles(store, projectId: t.projectId) else {
            loadError = "Could not load changed files."
            files = nil
            return
        }
        files = list
        var comps = URLComponents(url: store.baseURL.appendingPathComponent("api/threads/\(t.id)/diff"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "scope", value: "uncommitted")]
        if let url = comps?.url, let (d, _) = try? await URLSession.shared.data(from: url),
           let diffs = try? JSONDecoder().decode([DiffFile].self, from: d) {
            stats = Dictionary(diffs.map { ($0.path, (Int($0.added), Int($0.removed))) }, uniquingKeysWith: { a, _ in a })
        }
    }

    private func submit(newBranch: Bool) {
        guard let pid = store.selectedThread?.projectId, let all = files else { return }
        let paths = all.map(\.path).filter { !excluded.contains($0) }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = newBranch ? MobileGitLogic.featureBranch(existing: store.gitRefs.map(\.name)) : nil
        MobileGitRouter.shared.sheet = nil
        MobileGitRunner.run(store, label: "Committing…") {
            try await MobileGitRunner.commit(store, projectId: pid, files: paths, message: text, newBranch: branch)
        }
    }
}

struct MobileGitConfirmSheet: View {
    var store: FondationStoreViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let s = store.mobileGitState
        let action = MobileGitRouter.shared.confirm ?? .push
        let copy = MobileGitLogic.confirmCopy(action, branch: s.branch ?? "main")
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Confirm").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.muted).textCase(.uppercase)
                    Text(copy.title).font(.system(size: 20, weight: .bold)).foregroundStyle(T3M.fg)
                    Text(copy.description).font(.system(size: 15)).foregroundStyle(T3M.muted)
                }
                VStack(spacing: 12) {
                    Button {
                        MobileGitRouter.shared.sheet = nil
                        MobileGitRunner.perform(store, action)
                    } label: { Label(copy.cont, systemImage: "arrow.right.circle").frame(maxWidth: .infinity).frame(height: 44) }
                        .buttonStyle(.bordered)
                    Button {
                        MobileGitRouter.shared.sheet = nil
                        MobileGitRunner.perform(store, action, featureBranch: true)
                    } label: { Label("Feature branch & continue", systemImage: "arrow.branch").frame(maxWidth: .infinity).frame(height: 44) }
                        .buttonStyle(.borderedProminent)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle("Confirm action")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
    }
}
