import SwiftUI
import FondationKit

// [ios-pr] Détail d'une PR de T3 iOS : PullRequestRouteScreen.tsx (identité, onglets Overview / Activity,
// menu Actions), PullRequestOverviewLoading.tsx, PullRequestStackCard.tsx, PullRequestStatusRows.tsx,
// PullRequestMergeControls.tsx, PullRequestDescription.tsx, PullRequestReactions.tsx,
// PullRequestActivityFilters.tsx, PullRequestTimeline.tsx, PullRequestControls.tsx (barre d'actions).

extension Notification.Name {
    /// Ouvre un brouillon de thread dans le projet avec un texte (agent PR de T3), sans rien envoyer.
    static let mobilePRStartThread = Notification.Name("fondation.mobile.pr.startThread")
}

enum MobilePRSheet: Identifiable {
    case labels, reviewers, review(String), editTitle, editDescription, editComment(UInt64, String), discussion(MobileReviewThread), files
    /// [ios-screens] T3 PullRequestFile : page Changes ouverte sur un fichier.
    case file(String)
    var id: String {
        switch self {
        case .labels: "labels"
        case .reviewers: "reviewers"
        case .review(let e): "review-\(e)"
        case .editTitle: "title"
        case .editDescription: "description"
        case .editComment(let id, _): "comment-\(id)"
        case .discussion(let t): "discussion-\(t.id)"
        case .files: "files"
        case .file(let p): "file-\(p)"
        }
    }
}

struct MobilePRDetailScreen: View {
    @Bindable var store: FondationStoreViewModel
    let summary: MobilePullRequest
    @State private var detail: MobilePullRequestDetail?
    @State private var error: String?
    /// [w4] Actualisation échouée : le détail affiché est celui gardé (T3 PullRequestStackCard isFresh).
    @State private var detailStale = false
    @State private var tab = ProcessInfo.processInfo.environment["FONDATION_PR_TAB"] ?? "overview"
    @State private var reviewGuide: ReviewGuideController?
    @State private var sheet: MobilePRSheet?
    @State private var alert: MobilePRAlert?
    @State private var confirm: MobilePRConfirm?
    @State private var busy = false
    @State private var threads: [MobileReviewThread] = []
    @State private var meta: MobilePRCommentMeta?
    @State private var activity = MobilePRActivityFilter()
    @State private var descriptionExpanded = false
    @State private var checksExpanded = false
    @State private var reviewersExpanded = false
    @State private var stackExpanded = false
    @State private var mergeMethod = "squash"

    private var state: String { detail?.state ?? summary.state }
    private var isDraft: Bool { detail?.base.isDraft ?? summary.isDraft }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                identity
                Picker("Section", selection: $tab) {
                    Text("Overview").tag("overview")
                    if reviewGuide?.enabled == true { Text("Guide").tag("guide") }
                    Text("Activity").tag("activity")
                }
                .pickerStyle(.segmented)
                if tab == "guide", let g = reviewGuide, g.enabled {
                    MobilePRGuideContent(store: store, guide: g, detail: detail,
                                         onOpenFiles: { sheet = .files },
                                         onFinishReview: state.lowercased() == "open" ? { sheet = .review("comment") } : nil)
                } else if tab == "overview" {
                    if let d = detail { overview(d) } else if let error { errorView(error) } else { loading }
                } else {
                    activityTab
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 100)
        }
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle(store.isConnected ? summary.repository : "\(summary.repository) · Offline")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .modifier(MobileHidesDock())
        .toolbar { ToolbarItem(placement: .topBarTrailing) { actionsMenu } }
        .safeAreaInset(edge: .bottom) { actionToolbar }
        .refreshable { await load() }
        .task { await load(fresh: false) }
        .task {
            // [ios-pr] Guide de revue (T3 useReviewGuide) : lu au démon, rafraîchi pendant l'écriture.
            if reviewGuide == nil { reviewGuide = ReviewGuideController(store: store, projectId: summary.projectId, number: summary.number) }
            await reviewGuide?.refresh()
        }
        .sheet(item: $sheet) { s in sheetView(s) }
        .alert(confirm?.title ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            Button("Cancel", role: .cancel) { confirm = nil }
            if let c = confirm { Button(c.button, role: c.destructive ? .destructive : nil) { let run = c.run; confirm = nil; Task { await run() } } }
        } message: { Text(confirm?.message ?? "") }
        .mobilePRAlert($alert)
    }

    // MARK: Identité (PullRequestIdentity)

    private var identity: some View {
        let status = MobilePR.status(state: state, isDraft: isDraft)
        // gh renvoie author: null pour un compte supprimé ; le daemon le note "unknown" (T3 : « Unknown author »).
        let author = [detail?.base.author, summary.author].compactMap { $0 }.first { !$0.isEmpty && $0 != "unknown" }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                statusMenu(status)
                if summary.visibility == "private" {
                    Label("Private", systemImage: "lock.fill").font(.scaled(12, weight: .medium)).foregroundStyle(T3M.muted)
                }
                MobilePRDiffStats(additions: detail?.base.additions ?? summary.additions, deletions: detail?.base.deletions ?? summary.deletions)
                if let n = detail?.base.changedFiles {
                    Text(n == 1 ? "1 file" : "\(n) files").font(.scaled(11)).foregroundStyle(T3M.muted)
                } else { MobilePRSkeleton(width: 48) }
            }
            Text(detail?.base.title ?? summary.title).font(.scaled(20, weight: .bold)).foregroundStyle(T3M.fg).textSelection(.enabled)
            HStack(spacing: 8) {
                MobilePRAvatar(login: author, size: 20)
                Text(author ?? "Unknown author").font(.scaled(12, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Updated \(MobilePR.relative(detail?.base.updatedAt ?? summary.updatedAt)) ago").font(.scaled(11)).foregroundStyle(T3M.muted).lineLimit(1)
            }
            HStack(alignment: .top, spacing: 6) {
                let base = detail?.base.baseRef ?? summary.baseBranch, head = detail?.base.headRef ?? summary.headBranch
                Button { MobileCopy.copy(base) } label: { Text(base).font(.scaled(11, design: .monospaced)).foregroundStyle(T3M.muted) }
                    .accessibilityLabel("Copy base branch \(base)")
                Image(systemName: "arrow.left").font(.scaled(10)).foregroundStyle(T3M.muted).padding(.top, 2)
                Button { MobileCopy.copy(head) } label: { Text(head).font(.scaled(11, design: .monospaced)).foregroundStyle(T3M.muted) }
                    .accessibilityLabel("Copy head branch \(head)")
            }
        }
    }

    @ViewBuilder
    private func statusMenu(_ status: MobilePR.Status) -> some View {
        let label = HStack(spacing: 6) {
            MobilePRGlyph(status: status, size: 14)
            Text(status.label).font(.scaled(12, weight: .medium)).foregroundStyle(status.tint)
            if detail != nil && !statusActions.isEmpty { Image(systemName: "chevron.down").font(.scaled(8, weight: .bold)).foregroundStyle(T3M.muted) }
        }
        .frame(minHeight: 32)
        if detail != nil && !statusActions.isEmpty {
            Menu {
                Section("Pull request status") {
                    ForEach(statusActions, id: \.self) { a in
                        Button(role: a == "close" ? .destructive : nil) { statusAction(a) } label: { Label(actionLabel(a), systemImage: actionIcon(a)) }
                    }
                }
            } label: { label }
            .accessibilityLabel("Pull request status, \(status.label)")
        } else {
            label.accessibilityElement(children: .combine)
        }
    }

    private var statusActions: [String] {
        switch state {
        case "open": [isDraft ? "ready" : "draft", "close"]
        case "closed": ["reopen"]
        case "merged": ["revert"]
        default: []
        }
    }

    private func actionLabel(_ a: String) -> String {
        switch a {
        case "ready": "Mark ready for review"
        case "draft": "Convert to draft"
        case "close": "Close pull request"
        case "reopen": "Reopen pull request"
        case "revert": "Create revert pull request"
        default: a
        }
    }
    private func actionIcon(_ a: String) -> String {
        switch a { case "ready": "eye"; case "draft": "pencil.circle"; case "close": "xmark.circle"; case "reopen": "arrow.uturn.backward.circle"; default: "arrow.uturn.backward" }
    }

    private func statusAction(_ a: String) {
        switch a {
        case "close":
            confirm = MobilePRConfirm(title: "Close pull request?", message: "Close this pull request without merging?", button: "Close pull request", destructive: true) { await run(.prClose()) }
        case "revert":
            confirm = MobilePRConfirm(title: "Create revert pull request", message: "Open a new pull request that reverses these changes?", button: "Create revert pull request") { await run(.prRevert) }
        case "ready": Task { await run(.prReady) }
        case "draft": Task { await run(.prConvertToDraft) }
        default: Task { await run(.prReopen) }
        }
    }

    // MARK: Vue d'ensemble

    private var loading: some View {
        // PullRequestOverviewLoading
        let conflicting = summary.mergeability == "conflicting", clean = summary.mergeability == "mergeable"
        let review = MobilePR.review(decision: summary.reviewDecision, requested: summary.viewerReviewRequested)
        return VStack(alignment: .leading, spacing: 20) {
            stackCard(nil)
            MobilePRCardGroup {
                MobilePRCardRow(title: summary.checksState == "passing" ? "Checks completed" : summary.checksState == "failing" ? "Checks failing" : summary.checksState == "pending" ? "Checks running" : "Checks",
                                icon: summary.checksState == "passing" ? "checkmark.circle" : summary.checksState == "failing" ? "exclamationmark.circle" : "clock",
                                tint: summary.checksState == "passing" ? MobilePR.emerald : summary.checksState == "failing" ? T3M.danger : T3M.muted, compact: true) { MobilePRSkeleton(width: 64) }
                MobilePRCardRow(title: review?.label ?? "Reviews", icon: review?.icon ?? "bubble.left", tint: review?.tint ?? T3M.muted, compact: true) { MobilePRSkeleton(width: 80) }
                MobilePRCardRow(title: conflicting ? "Conflicts with \(summary.baseBranch)" : clean ? "No conflicts with \(summary.baseBranch)" : "Branch",
                                icon: conflicting ? "exclamationmark.triangle" : clean ? "checkmark.circle" : "arrow.branch",
                                tint: conflicting ? T3M.danger : clean ? MobilePR.emerald : T3M.muted, compact: true)
                Divider().overlay(T3M.borderSubtle)
                RoundedRectangle(cornerRadius: 12).fill(MobilePR.subtleStrong).frame(height: 44).padding(12)
            }
            if !summary.labels.isEmpty { labelWrap(summary.labels, editable: false) }
            VStack(alignment: .leading, spacing: 12) {
                sectionHeading("Description")
                MobilePRSkeleton(height: 16); MobilePRSkeleton(height: 16); MobilePRSkeleton(width: 220, height: 16)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Loading pull request details")
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 8) {
            Text("Couldn't load this pull request").font(.scaled(17, weight: .semibold)).foregroundStyle(T3M.fg)
            Text(message).font(.scaled(13)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
            Button("Try again") { Task { await load() } }.buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 32)
    }

    private func overview(_ d: MobilePullRequestDetail) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            stackCard(d.stack)
            MobilePRCardGroup {
                checksRow(d)
                Divider().overlay(T3M.borderSubtle).padding(.leading, 48)
                reviewersRow(d)
                Divider().overlay(T3M.borderSubtle).padding(.leading, 48)
                branchRow(d)
                Divider().overlay(T3M.borderSubtle)
                MobilePRMergeControls(detail: d, method: $mergeMethod, busy: busy, connected: store.isConnected,
                                      onStatus: { statusAction($0) }, onConfirm: { confirm = $0 }, run: { await run($0, failure: "Couldn't complete the merge action") },
                                      dequeue: { await dequeue() }, retryStack: { await load() },
                                      merge: { method, head in await merge(method, shownHead: head) })
            }
            MobilePRAppAccessNotice(store: store, host: d.host, repository: d.repository)
            if !d.labels.isEmpty || store.isConnected { labelWrap(d.labels, editable: store.isConnected && d.state == "open") }
            MobilePRDescription(markdown: d.base.body, expanded: $descriptionExpanded) {
                MobilePRReactions(counts: meta?.reactions ?? [:]) { reaction in await react(reaction) }
            }
        }
    }

    @ViewBuilder
    private func stackCard(_ stack: MobilePRStack?) -> some View {
        if let stack, let idx = stack.layers.firstIndex(where: { $0.number == summary.number }) {
            let position = idx + 1, total = stack.layers.count
            MobilePRCardGroup {
                MobilePRCardRow(title: "Stack", icon: "square.3.layers.3d", value: "\(position) of \(total)", expanded: stackExpanded,
                                accessibility: detailStale ? "Stack, \(position) of \(total), showing saved stack" : "Stack, \(position) of \(total)") { withAnimation(MobileMotion.snappy) { stackExpanded.toggle() } }
                if stackExpanded {
                    ForEach(Array(stack.layers.enumerated()), id: \.element.number) { i, layer in
                        let selected = layer.number == summary.number
                        let st = MobilePR.status(state: layer.state, isDraft: layer.isDraft)
                        Group {
                            if selected {
                                MobilePRCardRow(title: layer.title ?? layer.headBranch, icon: st.icon == "draft" || st.icon == "closed" ? "arrow.triangle.pull" : st.icon, tint: st.tint,
                                                value: "Current", detail: "#\(layer.number) · \(i + 1) of \(total)")
                            } else {
                                NavigationLink(value: layerSummary(layer)) {
                                    MobilePRCardRow(title: layer.title ?? layer.headBranch, icon: st.icon == "draft" || st.icon == "closed" ? "arrow.triangle.pull" : st.icon, tint: st.tint,
                                                    value: st.label, detail: "#\(layer.number) · \(i + 1) of \(total)")
                                }
                                .buttonStyle(MobileRowPressStyle())
                            }
                        }
                        .background(selected ? MobilePR.selected : .clear)
                    }
                    Text("Base: \(stack.base). Open a layer to review it or merge the stack through that layer.")
                        .font(.scaled(12)).foregroundStyle(T3M.muted).padding(.horizontal, 16).padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if detail == nil, let s = summary.stack {
            MobilePRCardGroup { MobilePRCardRow(title: "Stack", icon: "square.3.layers.3d", value: "\(s.position) of \(s.size)") }
        }
    }

    private func layerSummary(_ layer: MobilePRStackLayer) -> MobilePullRequest {
        let json: [String: Any] = [
            "project_id": summary.projectId, "project_title": summary.projectTitle, "host": summary.host, "repository": summary.repository,
            "number": layer.number, "title": layer.title ?? layer.headBranch, "url": summary.url.replacingOccurrences(of: "/pull/\(summary.number)", with: "/pull/\(layer.number)"),
            "head_branch": layer.headBranch, "base_branch": "", "state": layer.state, "is_draft": layer.isDraft, "mergeability": "unknown",
            "additions": 0, "deletions": 0, "created_at": "", "updated_at": summary.updatedAt, "viewer_review_requested": false, "labels": [],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        return (try? JSONDecoder().decode(MobilePullRequest.self, from: data)) ?? summary
    }

    // PullRequestChecksRow
    @ViewBuilder
    private func checksRow(_ d: MobilePullRequestDetail) -> some View {
        let s = MobilePR.checksSummary(d.checks)
        MobilePRCardRow(title: s.title, icon: s.icon, tint: s.tint, value: s.count, compact: true, expanded: checksExpanded,
                        accessibility: "Checks, \(s.label)") { withAnimation(MobileMotion.snappy) { checksExpanded.toggle() } }
        if checksExpanded {
            VStack(spacing: 0) {
                if d.state == "open" && d.checks.contains(where: { $0.status == "failure" || $0.status == "cancelled" }) {
                    MobilePRCardRow(title: "Fix failing checks", icon: "wrench.and.screwdriver", tint: T3M.primary) { startThread(d, "Fix the failing checks on #\(d.base.number)") }
                }
                if d.workflowApprovalsRequired > 0 {
                    MobilePRCardRow(title: "Approve workflows", icon: "checkmark", detail: "\(d.workflowApprovalsRequired) waiting for approval") {
                        confirm = MobilePRConfirm(title: "Approve workflows", message: "Allow this pull request's workflows to run? Review the workflow changes first.", button: "Approve workflows") {
                            let runIds = Set(d.checks.filter { $0.status == "action-required" }.compactMap { Self.runId($0.url) })
                            if runIds.isEmpty {
                                alert = MobilePRAlert(title: "Couldn't update this pull request", message: "The provider could not complete this action. Try again.")
                            } else {
                                Task { for id in runIds.sorted() { await run(.prApproveWorkflow(runId: id)) } }
                            }
                        }
                    }
                }
                ForEach(d.checks.sorted { (MobilePR.checkPriority[$0.status] ?? 9) < (MobilePR.checkPriority[$1.status] ?? 9) }, id: \.self) { c in
                    let st = MobilePR.check(c.status)
                    MobilePRCardRow(title: c.name, icon: st.icon, tint: st.tint, value: st.label, detail: c.description,
                                    onPress: c.url.flatMap(URL.init(string:)).map { u in { UIApplication.shared.open(u) } })
                }
                if d.checks.isEmpty { Text("No checks reported.").font(.scaled(12)).foregroundStyle(T3M.muted).padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading) }
                MobilePRCardRow(title: "Open checks on provider", icon: "arrow.up.right") {
                    if let u = URL(string: d.base.url + "/checks") { UIApplication.shared.open(u) }
                }
            }
            .padding(.leading, 32)
        }
    }

    // PullRequestReviewersRow
    @ViewBuilder
    private func reviewersRow(_ d: MobilePullRequestDetail) -> some View {
        let reviews = d.base.reviewers.filter { $0.state != "PENDING" && $0.state != "DISMISSED" }
        let requested = d.base.reviewers.filter { $0.state == "PENDING" }
        let approved = reviews.filter { $0.state == "APPROVED" }.count
        let changes = reviews.filter { $0.state == "CHANGES_REQUESTED" }.count
        let (title, icon, tint): (String, String, Color) = changes > 0 ? ("Changes requested", "plusminus", T3M.danger)
            // [ios-parity2] T3 pullRequestStatus : « Approved by <login> » pour une seule approbation.
            : approved > 0 ? (approved == 1 ? reviews.first { $0.state == "APPROVED" }.map { $0.login.isEmpty ? "Approved" : "Approved by \($0.login)" } ?? "Approved" : "Approved",
                              "checkmark", MobilePR.emerald)
            : !requested.isEmpty ? ("Review requested", "eye", T3M.warning) : ("Reviews", "bubble.left", T3M.muted)
        MobilePRCardRow(title: title, icon: icon, tint: tint, value: reviews.isEmpty && requested.isEmpty ? nil : "\(reviews.count + requested.count)",
                        compact: true, expanded: reviewersExpanded) { withAnimation(MobileMotion.snappy) { reviewersExpanded.toggle() } }
        if reviewersExpanded {
            VStack(spacing: 0) {
                ForEach(reviews) { r in
                    let label = r.state == "APPROVED" ? (r.outdated == true ? "Approved before the latest commit" : "Approved")
                        : r.state == "CHANGES_REQUESTED" ? "Changes requested" : "Commented"
                    let who = r.login.isEmpty ? "Unknown reviewer" : r.login
                    HStack(spacing: 12) {
                        Image(systemName: r.state == "APPROVED" ? "checkmark" : r.state == "CHANGES_REQUESTED" ? "plusminus" : "bubble.left").font(.scaled(16))
                            .foregroundStyle(r.state == "APPROVED" ? MobilePR.emerald : r.state == "CHANGES_REQUESTED" ? T3M.danger : T3M.muted).frame(width: 20)
                        MobilePRAvatar(login: r.login, size: 32)
                        Text(who).font(.scaled(14, weight: .medium)).foregroundStyle(T3M.fg).frame(maxWidth: .infinity, alignment: .leading)
                        Text(label).font(.scaled(12)).foregroundStyle(T3M.muted)
                    }
                    .padding(.horizontal, 16).frame(minHeight: 56)
                    .accessibilityElement(children: .ignore).accessibilityLabel("\(who), \(label)")
                }
                ForEach(requested) { r in
                    HStack(spacing: 12) {
                        Image(systemName: "clock").font(.scaled(16)).foregroundStyle(T3M.warning).frame(width: 20)
                        MobilePRAvatar(login: r.login, size: 32)
                        Text(r.login).font(.scaled(14, weight: .medium)).foregroundStyle(T3M.fg).frame(maxWidth: .infinity, alignment: .leading)
                        Text("Review requested").font(.scaled(12)).foregroundStyle(T3M.muted)
                    }
                    .padding(.horizontal, 16).frame(minHeight: 56)
                    .accessibilityElement(children: .ignore).accessibilityLabel("\(r.login), Review requested")
                }
                if d.state == "open" && store.isConnected {
                    MobilePRCardRow(title: "Request review", icon: "person.badge.plus", tint: T3M.primary) { sheet = .reviewers }
                }
                MobilePRCardRow(title: "View reviewers on provider", icon: "arrow.up.right") { if let u = URL(string: d.base.url) { UIApplication.shared.open(u) } }
            }
            .padding(.leading, 32)
        }
    }

    // PullRequestBranchRow
    @ViewBuilder
    private func branchRow(_ d: MobilePullRequestDetail) -> some View {
        let conflicting = d.mergeability == "conflicting", clean = d.mergeability == "mergeable"
        let behind = d.base.mergeStateStatus.uppercased() == "BEHIND"
        let summaryText = busy ? "Updating…" : behind ? "Behind \(d.base.baseRef)" : "Up to date"
        let row = MobilePRCardRow(title: conflicting ? "Conflicts with \(d.base.baseRef)" : clean ? "No conflicts with \(d.base.baseRef)" : "Branch",
                                  icon: conflicting ? "exclamationmark.triangle" : clean ? "checkmark.circle" : "arrow.branch",
                                  tint: conflicting ? T3M.danger : clean ? MobilePR.emerald : T3M.muted,
                                  value: conflicting || (clean && !behind && !busy) ? nil : summaryText, compact: true,
                                  menu: behind || (conflicting && d.state == "open"), accessibility: "Branch, \(summaryText)")
        if behind || (conflicting && d.state == "open") {
            Menu {
                Section("Branch") {
                    if conflicting { Button { startThread(d, "Resolve the merge conflicts on #\(d.base.number)") } label: { Label("Resolve conflicts", systemImage: "arrow.triangle.branch") } }
                    if behind {
                        Button { Task { await run(.prUpdateBranch(rebase: false, expectedHeadSha: d.headSha)) } } label: { Label("Update with merge", systemImage: "arrow.up.circle") }
                        Button { Task { await run(.prUpdateBranch(rebase: true, expectedHeadSha: d.headSha)) } } label: { Label("Update with rebase", systemImage: "arrow.up.circle") }
                    }
                }
            } label: { row }
        } else { row }
    }

    // PullRequestLabels
    private func labelWrap(_ labels: [MobilePRLabel], editable: Bool) -> some View {
        MobilePRFlow(spacing: 8) {
            ForEach(labels, id: \.name) { MobilePRLabelPill(label: $0, large: true).fixedSize() }
            if editable {
                Button { sheet = .labels } label: {
                    Label(labels.isEmpty ? "Add labels" : "Edit", systemImage: "tag").font(.scaled(13, weight: .medium)).foregroundStyle(T3M.fg)
                        .padding(.horizontal, 12).padding(.vertical, 5).background(T3M.groupedCard, in: Capsule())
                }
                .accessibilityLabel("Edit labels")
            }
        }
    }

    private func sectionHeading(_ t: String) -> some View {
        Text(t).font(.scaled(17, weight: .semibold)).foregroundStyle(T3M.fg)
    }

    // MARK: Activité

    private var activityTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            MobilePRActivityFilterBar(filter: $activity, hidden: hiddenCount)
            let rows = activityRows
            if detail == nil && error == nil { ProgressView().frame(maxWidth: .infinity).padding(.vertical, 30) }
            else if rows.isEmpty {
                Text("No activity matches these filters.").font(.scaled(14)).foregroundStyle(T3M.muted).frame(maxWidth: .infinity).padding(.vertical, 30)
            }
            ForEach(rows) { row in activityRow(row) }
            if detail != nil {
                Text("More activity is available on the provider.").font(.scaled(12)).foregroundStyle(T3M.muted).frame(maxWidth: .infinity).padding(.vertical, 8)
            }
        }
    }

    private var allActivity: [MobilePRActivityRow] {
        guard let d = detail else { return [] }
        var out: [MobilePRActivityRow] = []
        for (i, t) in d.base.timeline.enumerated() where t.kind != "opened" {
            let m = meta?.comments.first { $0.author == t.author && $0.createdAt == t.at }
            out.append(MobilePRActivityRow(id: "t\(i)", kind: t.kind, author: t.author.isEmpty ? nil : t.author, at: t.at, text: t.text, detail: t.detail,
                                           commentId: m?.commentId, minimized: m?.minimized ?? false, mine: m?.author == meta?.viewer && m != nil, thread: nil))
        }
        for t in threads {
            let first = t.comments.first
            out.append(MobilePRActivityRow(id: t.id, kind: "thread", author: first?.author, at: first?.createdAt ?? "", text: first?.body ?? "", detail: t.path,
                                           commentId: nil, minimized: t.resolved, mine: false, thread: t))
        }
        return out
    }

    private var activityRows: [MobilePRActivityRow] {
        let rows = allActivity.filter { activity.matches($0) }
        return activity.newest ? rows.sorted { $0.at > $1.at } : rows.sorted { $0.at < $1.at }
    }
    private var hiddenCount: Int { allActivity.filter { activity.kindMatches($0) && !activity.matches($0) }.count }

    @ViewBuilder
    private func activityRow(_ row: MobilePRActivityRow) -> some View {
        if row.kind == "commit" {
            // [ios-parity2] T3 « View commit <sha>, <titre> » : le commit s'ouvre chez le fournisseur.
            Button {
                let base = detail?.base.url ?? summary.url
                if let sha = row.detail, let u = URL(string: base.replacingOccurrences(of: "/pull/\(summary.number)", with: "/commit/\(sha)")) {
                    UIApplication.shared.open(u)
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "smallcircle.filled.circle").font(.scaled(12)).foregroundStyle(T3M.muted)
                    Text(row.text).font(.scaled(14)).foregroundStyle(T3M.fg).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    if let sha = row.detail { Text(sha).font(.scaled(11, design: .monospaced)).foregroundStyle(T3M.muted) }
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(MobileRowPressStyle())
            .accessibilityLabel("View commit \(String((row.detail ?? "").prefix(7))), \(row.text)")
        } else {
            let content = VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    MobilePRAvatar(login: row.author, size: 22)
                    Text(row.author ?? "Unknown author").font(.scaled(13, weight: .semibold)).foregroundStyle(T3M.fg)
                    if row.kind == "review", let s = row.detail { Text(s == "APPROVED" ? "approved" : s == "CHANGES_REQUESTED" ? "requested changes" : s == "COMMENTED" ? "commented" : "reviewed").font(.scaled(12)).foregroundStyle(T3M.muted) }
                    if row.thread != nil { Text("started a discussion").font(.scaled(12)).foregroundStyle(T3M.muted) }
                    if let t = row.thread {
                        Text(t.outdated ? "Outdated" : t.resolved ? "Resolved" : "Unresolved").font(.scaled(11, weight: .medium))
                            .foregroundStyle(t.resolved || t.outdated ? T3M.muted : T3M.warning)
                    }
                    Spacer()
                    Text(MobilePR.relative(row.at)).font(.scaled(11)).foregroundStyle(T3M.tertiary)
                    if row.kind == "comment" { commentMenu(row) }
                }
                if let t = row.thread { Text(t.path + (t.line.map { ":\($0)" } ?? "")).font(.scaled(11, design: .monospaced)).foregroundStyle(T3M.muted) }
                if !row.text.isEmpty { MarkdownView(row.text, fontSize: 14).foregroundStyle(T3M.fg) }
                if let t = row.thread, t.totalComments > 1 { Text("\(t.totalComments - 1) more").font(.scaled(12)).foregroundStyle(T3M.primary) }
            }
            .padding(12)
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 14))
            if let t = row.thread {
                Button { sheet = .discussion(t) } label: { content }.buttonStyle(MobileRowPressStyle())
                    .accessibilityLabel(t.resolved ? "Open resolved discussion in \(t.path)" : "Open unresolved discussion in \(t.path)")
            } else { content }
        }
    }

    private func commentMenu(_ row: MobilePRActivityRow) -> some View {
        Menu {
            if row.mine, let id = row.commentId { Button { sheet = .editComment(id, row.text) } label: { Label("Edit comment", systemImage: "pencil") } }
            if let id = row.commentId {
                Menu { reactionButtons { r in Task { await reactComment(id, r) } } } label: { Label("Add a reaction", systemImage: "face.smiling") }
            }
            Button { MobileCopy.copy(row.text) } label: { Label("Copy text", systemImage: "doc.on.doc") }
        } label: {
            Image(systemName: "ellipsis").font(.scaled(13)).foregroundStyle(T3M.muted).frame(width: 28, height: 24)
        }
        .accessibilityLabel("Comment actions")
    }

    // MARK: Barre d'actions (PullRequestActionToolbar) et menu Actions

    /// Threads du projet sur la branche de tête de la PR (liens PR ↔ thread de T3).
    private var linkedThreads: [ThreadSummary] {
        let head = detail?.base.headRef ?? summary.headBranch
        // Branche de tête, ou lien explicite fil ↔ PR (T3 usePullRequestThreads : thread.pull-request-link).
        let links = MobileThreadLinks.shared.pullRequestByThread
        return (store.shell?.activeThreads ?? []).filter {
            $0.projectId == summary.projectId && $0.isSideChat != true && ($0.branch == head || links[$0.id] == summary.number)
        }
    }

    private var actionToolbar: some View {
        let workLabel = Text("Work on PR").font(.scaled(15, weight: .semibold)).foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(height: 44).background(T3M.primary, in: Capsule())
        let linked = linkedThreads
        return HStack(spacing: 10) {
            if linked.isEmpty {
                Button { if let d = detail { startThread(d, "Work on #\(d.base.number): \(d.base.title)") } } label: { workLabel }
                    .disabled(detail == nil)
            } else {
                // pullRequestAgentThreadActions : « Start a new thread », threads actifs, puis « Settled threads ».
                Menu {
                    Section("Open thread") {
                        Button { if let d = detail { startThread(d, "Work on #\(d.base.number): \(d.base.title)") } } label: { Label("Start a new thread", systemImage: "plus") }
                        ForEach(linked.filter { $0.settledAtMs == nil }) { t in
                            Button { if let d = detail { startThread(d, "Work on #\(d.base.number): \(d.base.title)", threadId: t.id) } } label: {
                                Label { Text(t.title.isEmpty ? "Untitled thread" : t.title); Text("Continue thread") } icon: { Image(systemName: "bubble.left.and.bubble.right") }
                            }
                        }
                        let settled = linked.filter { $0.settledAtMs != nil }
                        if !settled.isEmpty {
                            Menu("Settled threads") {
                                ForEach(settled) { t in
                                    Button { if let d = detail { startThread(d, "Work on #\(d.base.number): \(d.base.title)", threadId: t.id) } } label: {
                                        Label { Text(t.title.isEmpty ? "Untitled thread" : t.title); Text("Settled thread") } icon: { Image(systemName: "bubble.left.and.bubble.right") }
                                    }
                                }
                            }
                        }
                    }
                } label: { workLabel }
                .disabled(detail == nil)
                .accessibilityLabel("Work on PR")
            }
            Menu {
                Section("PR agent actions") {
                    Button { if let d = detail { startThread(d, "Ask about #\(d.base.number)") } } label: { Label("Ask a question", systemImage: "bubble.left.and.text.bubble.right") }
                    Button { if let d = detail { startThread(d, "Explain this pull request: #\(d.base.number)") } } label: { Label("Explain this pull request", systemImage: "book") }
                    Button { if let d = detail { startThread(d, "Address the review feedback on #\(d.base.number)") } } label: { Label("Address feedback", systemImage: "wrench.and.screwdriver") }
                    if detail?.mergeability == "conflicting" {
                        Button { if let d = detail { startThread(d, "Resolve the merge conflicts on #\(d.base.number)") } } label: { Label("Resolve conflicts", systemImage: "arrow.triangle.branch") }
                    }
                    Button { if let d = detail { startThread(d, "Watch pull request #\(d.base.number) and report changes") } } label: { Label("Watch pull request", systemImage: "eye") }
                }
            } label: {
                Image(systemName: "ellipsis.bubble").font(.scaled(17)).foregroundStyle(T3M.fg).frame(width: 44, height: 44).background(T3M.groupedCard, in: Circle())
            }
            .accessibilityLabel("AI helpers")
            Button { sheet = .files } label: {
                Image(systemName: "doc.text.magnifyingglass").font(.scaled(17)).foregroundStyle(T3M.fg).frame(width: 44, height: 44).background(T3M.groupedCard, in: Circle())
            }
            .accessibilityLabel("Changed files")
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private var actionsMenu: some View {
        Menu {
            Section("Pull request") {
                if state == "open" {
                    Button { sheet = .review("comment") } label: { Label("Submit review", systemImage: "checkmark.bubble") }
                    Button { sheet = .review("post") } label: { Label("Add comment", systemImage: "bubble.left") }
                }
                Button { sheet = .editTitle } label: { Label("Edit title", systemImage: "pencil") }.disabled(detail == nil)
                Button { sheet = .editDescription } label: { Label("Edit description", systemImage: "text.alignleft") }.disabled(detail == nil)
                if state == "open", let allow = detail?.maintainerCanModify {
                    // usePullRequestMaintainerEdits : bascule directe, sous-titre, coche quand actif.
                    Toggle(isOn: Binding(get: { allow }, set: { maintainerToggle($0) })) {
                        Label("Allow edits from maintainers", systemImage: "pencil")
                        Text(busy ? "Saving…" : "Maintainers can push to this branch. If your fork has workflows, this can also give access to its secrets.")
                    }
                    .disabled(busy)
                }
            }
            Button { MobileCopy.copy(summary.url) } label: { Label("Copy link", systemImage: "link") }
            if let u = URL(string: summary.url) { ShareLink(item: u) { Label("Share…", systemImage: "square.and.arrow.up") } }
            if state != "open", detail != nil, !store.isConnected {
                Button {} label: { Label(busy ? "Deleting…" : "Reconnect to delete this branch.", systemImage: "trash") }.disabled(true)
            } else if state != "open", let d = detail {
                Button(role: .destructive) {
                    confirm = MobilePRConfirm(title: "Delete branch",
                                              message: "Delete \(d.base.headRef) from \(d.repository)? Local branches and worktrees are not changed.",
                                              button: "Delete branch", destructive: true) { await run(.prDeleteBranch(d.base.headRef)) }
                } label: { Label(busy ? "Deleting…" : "Delete branch", systemImage: "trash") }
            }
        } label: { Image(systemName: "ellipsis").foregroundStyle(T3M.fg) }
        .accessibilityLabel("Actions")
    }

    private func maintainerToggle(_ allow: Bool) {
        Task { await run(.prMaintainerEdits(allow: allow), failure: "Could not save maintainer access") }
    }

    // MARK: Feuilles

    @ViewBuilder
    private func sheetView(_ s: MobilePRSheet) -> some View {
        let pid = summary.projectId, n = summary.number
        switch s {
        case .labels:
            MobilePRLabelsScreen(store: store, projectId: pid, number: n, current: detail?.labels ?? summary.labels, canTriage: detail?.base.viewerCanTriage) { Task { await load() } }
        case .reviewers:
            MobilePRReviewersScreen(store: store, projectId: pid, number: n,
                                    requested: detail?.base.reviewers.filter { $0.state == "PENDING" }.map(\.login) ?? [],
                                    open: state == "open") { Task { await load() } }
        case .review(let mode):
            MobilePRReviewSheet(store: store, projectId: pid, number: n, headSha: detail?.headSha, postOnly: mode == "post") { Task { await load() } }
        case .editTitle:
            MobilePREditScreen(title: "Edit title", initial: detail?.base.title ?? summary.title, singleLine: true, failure: "Couldn't update this pull request",
                               store: store, field: "title", subtitle: "#\(n) · \(summary.repository)") { text in
                try await store.performForgeAction(projectId: pid, number: n, .prEditTitle(text), confirmed: true); await load()
            }
        case .editDescription:
            MobilePREditScreen(title: "Edit description", initial: detail?.base.body ?? "", singleLine: false, failure: "Could not save the description",
                               store: store, field: "body", subtitle: "#\(n) · \(summary.repository)") { text in
                try await store.performForgeAction(projectId: pid, number: n, .prEditBody(text), confirmed: true); await load()
            }
        case .editComment(let id, let body):
            MobilePREditScreen(title: "Edit comment", initial: body, singleLine: false, failure: "Couldn't update this comment.",
                               store: store, field: "comment", canEdit: isMine(id), subtitle: "#\(n) · \(summary.repository)") { text in
                try await store.mobileEditComment(projectId: pid, commentId: id, body: text); await load()
            }
        case .discussion(let t):
            MobilePRDiscussionScreen(store: store, projectId: pid, number: n, thread: t) { Task { await load() } } onViewDiff: { sheet = .file(t.path) }
        case .files:
            NavigationStack { MobilePRFilesScreen(store: store, projectId: pid, number: n, headSha: detail?.headSha, prState: state) }
        case .file(let path):
            NavigationStack { MobilePRFilesScreen(store: store, projectId: pid, number: n, headSha: detail?.headSha, initialPath: path, prState: state) }
        }
    }

    private func isMine(_ commentId: UInt64) -> Bool {
        guard let m = meta, let c = m.comments.first(where: { $0.commentId == commentId }) else { return false }
        return c.author == m.viewer
    }

    // MARK: Données et écritures

    /// [perf] Détail, fils de revue et métadonnées partent en même temps (avant : l'un après
    /// l'autre). `fresh` (après une écriture, tirage) contourne le cache court du daemon.
    private func load(fresh: Bool = true) async {
        let (pid, n) = (summary.projectId, summary.number)
        async let d = store.fetchMobilePullRequestDetail(projectId: pid, number: n, fresh: fresh)
        async let t = try? store.fetchMobileReviewThreads(projectId: pid, number: n)
        async let m = try? store.fetchMobileCommentMeta(projectId: pid, number: n)
        do {
            let value = try await d
            guard !Task.isCancelled else { return }
            detail = value
            error = nil
            detailStale = false
            if let m = detail?.autoMergeMethod { mergeMethod = m }
        } catch {
            if !mobileIsCancellation(error) {
                if detail == nil { self.error = mobilePRErrorText(error) } else { detailStale = true } // [w4] détail gardé, périmé
            }
        }
        let (newThreads, newMeta) = await (t, m)
        guard !Task.isCancelled else { return }
        threads = newThreads ?? threads
        meta = newMeta ?? meta
    }

    /// Workflow run id from a GitHub check URL (".../actions/runs/<id>/...").
    static func runId(_ url: String?) -> UInt64? {
        guard let url, let r = url.range(of: "/actions/runs/") else { return nil }
        return UInt64(url[r.upperBound...].prefix { $0.isNumber })
    }

    private func run(_ action: ForgeAction, failure: String = "Couldn't update this pull request") async {
        busy = true
        defer { busy = false }
        do {
            try await store.performForgeAction(projectId: summary.projectId, number: summary.number, action, confirmed: true)
            await load()
        } catch {
            alert = MobilePRAlert(title: failure, message: mobilePRErrorText(error))
        }
    }

    /// L'alerte fusionne la tête affichée (T3 `expectedHeadSha`). Le daemon refuse (409) une
    /// fusion sans tête ou dont la tête a bougé, et `gh` reçoit `--match-head-commit` : aucune
    /// relecture côté client ne peut donc laisser partir une fusion périmée.
    private func merge(_ method: String, shownHead: String?) async {
        alert = nil
        await run(.prMerge(method: method, expectedHeadSha: shownHead), failure: "Couldn't complete the merge action")
        // Comme T3 (refreshDetail) : après un refus, le détail est relu.
        if alert != nil { await load(); return }
        // A merge that landed says so; one left to a merge queue says that instead.
        MobileToastCenter.shared.success(state == "merged" ? "Pull request merged" : "Merge requested")
    }

    private func dequeue() async {
        busy = true
        defer { busy = false }
        do { try await store.dequeueMobilePullRequest(projectId: summary.projectId, number: summary.number); await load() }
        catch { alert = MobilePRAlert(title: "Couldn't complete the merge action", message: mobilePRErrorText(error)) }
    }

    /// Réaction sur la description : posée sur la PR elle-même (jamais sur le commentaire de quelqu'un
    /// d'autre), puis les vrais compteurs reviennent du daemon.
    private func react(_ reaction: String) async {
        do {
            try await store.mobileReactPullRequest(projectId: summary.projectId, number: summary.number, reaction: reaction)
            if let m = try? await store.fetchMobileCommentMeta(projectId: summary.projectId, number: summary.number) {
                meta = m
            }
        } catch {
            alert = MobilePRAlert(title: "Couldn't save the reaction", message: "Try again in a moment.")
        }
    }

    private func reactComment(_ id: UInt64, _ reaction: String) async {
        do {
            try await store.mobileReact(projectId: summary.projectId, commentId: id, reaction: reaction)
        } catch {
            alert = MobilePRAlert(title: "Couldn't save the reaction", message: "Try again in a moment.")
        }
    }

    private func startThread(_ d: MobilePullRequestDetail, _ prompt: String, threadId: String? = nil) {
        // T3 usePullRequestThreads : démarrer un fil depuis la PR demande l'écriture source control.
        guard MobileThreadB2Scopes.shared.canWriteSourceControl else {
            alert = MobilePRAlert(title: "Couldn't start work", message: "Starting work from this pull request requires source control write access.")
            return
        }
        var info: [String: String] = ["projectId": summary.projectId, "text": "\(prompt)\n\(d.base.url)"]
        if let threadId { info["threadId"] = threadId }
        NotificationCenter.default.post(name: .mobilePRStartThread, object: nil, userInfo: info)
    }
}

struct MobilePRConfirm {
    let title: String
    let message: String
    let button: String
    var destructive = false
    let run: @MainActor () async -> Void
}

@MainActor @ViewBuilder
func reactionButtons(_ pick: @escaping @MainActor (String) -> Void) -> some View {
    ForEach([("thumbs-up", "👍"), ("thumbs-down", "👎"), ("laugh", "😄"), ("hooray", "🎉"), ("confused", "😕"), ("heart", "❤️"), ("rocket", "🚀"), ("eyes", "👀")], id: \.0) { r in
        Button("\(r.1)") { pick(r.0) }.accessibilityLabel(r.0)
    }
}

// MARK: - Fusion (PullRequestMergeControls)

struct MobilePRMergeControls: View {
    let detail: MobilePullRequestDetail
    @Binding var method: String
    let busy: Bool
    let connected: Bool
    let onStatus: (String) -> Void
    let onConfirm: (MobilePRConfirm) -> Void
    let run: (ForgeAction) async -> Void
    let dequeue: () async -> Void
    var retryStack: () async -> Void = {}
    var merge: (String, String?) async -> Void = { _, _ in }

    private static let methods: [(String, String)] = [("squash", "Squash and merge"), ("merge", "Create a merge commit"), ("rebase", "Rebase and merge")]
    private func title(_ m: String) -> String { Self.methods.first { $0.0 == m }?.1 ?? "Merge unavailable" }

    private var stackScope: [MobilePRStackLayer]? {
        guard let s = detail.stack, let i = s.layers.firstIndex(where: { $0.number == detail.base.number }) else { return nil }
        return Array(s.layers[...i])
    }

    private var status: (label: String, icon: String, final: Bool, action: String?)? {
        let d = detail
        if d.state == "closed" { return ("Reopen pull request", "arrow.uturn.backward.circle", true, "reopen") }
        if d.state == "open" && d.base.isDraft { return ("Mark ready for review", "eye", false, "ready") }
        if d.state == "merged" { return ("Merged", "arrow.triangle.merge", true, nil) }
        if let p = d.mergeQueuePosition { return ("Queued (#\(p), waiting)", "clock", false, nil) }
        if d.mergeability == "conflicting" { return ("Resolve conflicts to merge", "exclamationmark.triangle", false, nil) }
        if d.autoMergeEnabled == true { return (d.autoMergeMethod.map { "Auto-merge pending (\($0))" } ?? "Auto-merge pending", "clock", false, nil) }
        return nil
    }

    var body: some View {
        let scope = stackScope
        let label = scope.map { $0.count > 1 ? stackLabel($0.count) : title(method) } ?? title(method)
        let st = status
        let queued = detail.mergeQueuePosition != nil
        let autoOn = detail.autoMergeEnabled == true || queued
        let cancelLabel = queued ? "Remove from queue" : "Disable auto-merge"
        let canMerge = connected && !busy && st == nil && reason == nil
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                Button {
                    if let a = st?.action { onStatus(a) } else { confirmMerge(label, scope) }
                } label: {
                    HStack(spacing: 8) {
                        if busy { ProgressView().tint(.white) } else { Image(systemName: st?.icon ?? "arrow.triangle.merge") }
                        Text(busy ? "Working…" : !connected ? "Reconnect to merge" : (st?.label ?? label)).lineLimit(1)
                    }
                    .font(.scaled(15, weight: .semibold))
                    .frame(maxWidth: .infinity).frame(height: 44)
                }
                .disabled(st?.action == nil && !canMerge)
                .accessibilityLabel(st?.label ?? label)
                if !(st?.final ?? false) {
                    Rectangle().fill(.white.opacity(0.25)).frame(width: 1, height: 24)
                    Menu {
                        Section("Merge options") {
                            if !queued {
                                ForEach(Self.methods, id: \.0) { m in
                                    Button { method = m.0 } label: { if m.0 == method { Label(m.1, systemImage: "checkmark") } else { Text(m.1) } }
                                        .disabled(!canMerge && !autoOn)
                                }
                            }
                            if connected && detail.state == "open" && !detail.base.isDraft {
                                Button { confirmAuto(enable: !autoOn, cancelLabel: cancelLabel) } label: { Label(autoOn ? cancelLabel : "Enable auto-merge", systemImage: "clock") }
                            }
                        }
                    } label: { Image(systemName: "chevron.down").font(.scaled(13, weight: .semibold)).frame(width: 44, height: 44) }
                    .accessibilityLabel("Merge options")
                }
            }
            .foregroundStyle(st == nil || st?.action != nil ? .white : T3M.muted)
            .background(st == nil || st?.action != nil ? T3M.primary : MobilePR.subtleStrong, in: RoundedRectangle(cornerRadius: 12))
            if connected && st == nil, let r = reason { Text(r).font(.scaled(12)).foregroundStyle(T3M.muted).padding(.horizontal, 4).frame(maxWidth: .infinity, alignment: .leading) }
            if detail.stackError != nil {
                Button("Retry stack lookup") { Task { await retryStack() } }.font(.scaled(14, weight: .medium)).frame(maxWidth: .infinity, minHeight: 36)
            }
        }
        .padding(12)
    }

    /// `PullRequestMergeControls.reason` : connexion, puis appartenance à une pile.
    private var reason: String? {
        if !connected { return "Reconnect to merge." }
        if detail.stack == nil && detail.stackError != nil { return "Couldn't check stack membership. Refresh before merging." }
        // T3 pullRequestStack.ts : la couche doit encore figurer dans la pile, avec au moins une couche ouverte.
        if let s = detail.stack {
            guard let i = s.layers.firstIndex(where: { $0.number == detail.base.number }) else {
                return "This pull request is no longer in the stack. Refresh it."
            }
            if !s.layers[...i].contains(where: { $0.state.lowercased() == "open" }) {
                return "There are no open layers to merge through this pull request."
            }
        }
        // T3 pullRequestActions.ts : permission du compte sur le dépôt (viewerPermission).
        if detail.base.viewerCanWrite == false { return "Your account cannot merge this pull request." }
        if !MobileThreadB2Scopes.shared.canWriteSourceControl {
            return "This device isn't allowed to change source control on this environment."
        }
        return nil
    }

    private func stackLabel(_ n: Int) -> String {
        switch method {
        case "merge": "Create a merge commit stack (\(n))"
        case "rebase": "Rebase and merge stack (\(n))"
        default: "Squash and merge stack (\(n))"
        }
    }

    private func confirmMerge(_ label: String, _ scope: [MobilePRStackLayer]?) {
        let n = detail.base.number
        let title: String, message: String
        if let scope, scope.count > 1 {
            title = "Merge \(scope.count) stack layers?"
            message = "Merge \(scope.map { "#\($0.number)" }.joined(separator: " → ")) into \(detail.stack?.base ?? "") using \(method). Layers above #\(n) stay open."
        } else {
            title = "Merge pull request?"
            message = "Merge #\(n) into \(detail.base.baseRef) using \(method)."
        }
        let shownHead = detail.headSha, chosen = method
        onConfirm(MobilePRConfirm(title: title, message: message, button: label) { await merge(chosen, shownHead) })
    }

    private func confirmAuto(enable: Bool, cancelLabel: String) {
        if enable {
            onConfirm(MobilePRConfirm(title: "Enable auto-merge?", message: "Merge #\(detail.base.number) using \(method) when its requirements are met. This may happen immediately.",
                                      button: "Enable auto-merge") { await run(.prAutoMerge(method: method, enable: true)) })
        } else if detail.mergeQueuePosition != nil {
            onConfirm(MobilePRConfirm(title: "Remove from queue?", message: "Stop the provider from automatically merging this pull request.", button: cancelLabel) { await dequeue() })
        } else {
            onConfirm(MobilePRConfirm(title: "Disable auto-merge?", message: "Stop the provider from automatically merging this pull request.", button: cancelLabel) {
                await run(.prAutoMerge(method: method, enable: false))
            })
        }
    }
}

// MARK: - Description et réactions

struct MobilePRDescription<Footer: View>: View {
    let markdown: String
    @Binding var expanded: Bool
    @ViewBuilder var footer: Footer
    var body: some View {
        let long = markdown.count > 600
        let collapsed = long && !expanded
        VStack(alignment: .leading, spacing: 12) {
            Text("Description").font(.scaled(17, weight: .semibold)).foregroundStyle(T3M.fg)
            if markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No description provided.").font(.scaled(14)).foregroundStyle(T3M.muted)
            } else {
                VStack(spacing: 0) {
                    MarkdownView(markdown, fontSize: 15).foregroundStyle(T3M.fg)
                        .frame(maxHeight: collapsed ? 240 : nil, alignment: .top).clipped()
                        .overlay(alignment: .bottom) {
                            // Fondu vers la couleur de l'écran sous un corps replié (description-fade de T3).
                            if collapsed {
                                LinearGradient(stops: [.init(color: T3M.screen.opacity(0), location: 0), .init(color: T3M.screen.opacity(0.94), location: 0.5), .init(color: T3M.screen, location: 0.72)],
                                               startPoint: .top, endPoint: .bottom).frame(height: 80).allowsHitTesting(false)
                            }
                        }
                    if long {
                        Button { withAnimation(MobileMotion.snappy) { expanded.toggle() } } label: {
                            HStack(spacing: 4) {
                                Text(expanded ? "Show less" : "Show more").font(.scaled(12, weight: .medium))
                                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.scaled(10))
                            }
                            .foregroundStyle(T3M.fg).frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .accessibilityLabel(expanded ? "Collapse description" : "Expand description")
                        .padding(.top, collapsed ? -44 : 0)
                    }
                }
            }
            footer
            let attachments = MobilePRAttachment.parse(markdown)
            if !attachments.isEmpty {
                Text("Attachments").font(.scaled(17, weight: .semibold)).foregroundStyle(T3M.fg).padding(.top, 8)
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(attachments) { MobilePRAttachmentTile(attachment: $0, gallery: attachments.filter { $0.kind == "image" }) }
                    }
                }
                .scrollIndicators(.never)
            }
        }
    }
}

struct MobilePRReactions: View {
    let counts: [String: Int]
    let react: (String) async -> Void
    private static let emoji = ["thumbs-up": "👍", "thumbs-down": "👎", "laugh": "😄", "hooray": "🎉", "confused": "😕", "heart": "❤️", "rocket": "🚀", "eyes": "👀"]
    var body: some View {
        HStack(spacing: 8) {
            ForEach(counts.sorted { $0.key < $1.key }, id: \.key) { k, v in
                Text("\(Self.emoji[k] ?? k) \(v)").font(.scaled(13)).padding(.horizontal, 10).padding(.vertical, 4).background(T3M.groupedCard, in: Capsule())
            }
            Menu { reactionButtons { r in Task { await react(r) } } } label: {
                Image(systemName: "face.smiling").font(.scaled(15)).foregroundStyle(T3M.muted).frame(width: 34, height: 28).background(T3M.groupedCard, in: Capsule())
            }
            .accessibilityLabel("Add a reaction")
        }
    }
}

// MARK: - Filtres d'activité (PullRequestActivityFilters)

struct MobilePRActivityRow: Identifiable {
    let id: String
    let kind: String          // comment | review | commit | thread | merged | closed
    let author: String?
    let at: String
    let text: String
    let detail: String?
    let commentId: UInt64?
    let minimized: Bool
    let mine: Bool
    let thread: MobileReviewThread?
}

struct MobilePRActivityFilter: Equatable {
    var kind = "all"          // all | comments | commits
    var bots = true
    var resolved = false
    var newest = false

    func kindMatches(_ r: MobilePRActivityRow) -> Bool {
        switch kind {
        case "comments": return ["comment", "review", "thread"].contains(r.kind)
        case "commits": return r.kind == "commit"
        default: return true
        }
    }
    func matches(_ r: MobilePRActivityRow) -> Bool {
        guard kindMatches(r) else { return false }
        if !bots, let a = r.author, a.hasSuffix("[bot]") || a == "github-actions" || a == "dependabot" { return false }
        if !resolved && r.minimized { return false }
        return true
    }
}

struct MobilePRActivityFilterBar: View {
    @Binding var filter: MobilePRActivityFilter
    let hidden: Int
    private let kinds = [("all", "All activity"), ("comments", "Comments"), ("commits", "Commits")]
    var body: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(kinds, id: \.0) { k in
                    Button { filter.kind = k.0 } label: { if filter.kind == k.0 { Label(k.1, systemImage: "checkmark") } else { Text(k.1) } }
                }
                Section("Show in activity") {
                    Toggle("Bot comments", isOn: $filter.bots)
                    Toggle("Resolved or dismissed", isOn: $filter.resolved)
                }
            } label: {
                HStack(spacing: 5) {
                    Text(kinds.first { $0.0 == filter.kind }?.1 ?? "All activity").font(.scaled(14))
                    Image(systemName: "chevron.down").font(.scaled(10, weight: .semibold))
                }
                .foregroundStyle(T3M.muted).padding(.horizontal, 11).frame(height: 30).background(T3M.groupedCard, in: Capsule())
            }
            .accessibilityLabel("Activity type, \(kinds.first { $0.0 == filter.kind }?.1 ?? "")")
            if hidden > 0 {
                Text(hidden == 1 ? "1 hidden" : "\(hidden) hidden").font(.scaled(12)).foregroundStyle(T3M.tertiary)
            }
            Spacer()
            Menu {
                Button { filter.newest = true } label: { if filter.newest { Label("Newest first", systemImage: "checkmark") } else { Text("Newest first") } }
                Button { filter.newest = false } label: { if !filter.newest { Label("Oldest first", systemImage: "checkmark") } else { Text("Oldest first") } }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.arrow.down").font(.scaled(11))
                    Text(filter.newest ? "Newest" : "Oldest").font(.scaled(14))
                }
                .foregroundStyle(T3M.muted).padding(.horizontal, 11).frame(height: 30).background(T3M.groupedCard, in: Capsule())
            }
            .accessibilityLabel(filter.newest ? "Newest first" : "Oldest first")
        }
    }
}

/// Mise en page en lignes qui reviennent à la ligne (libellés).
struct MobilePRFlow: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 360
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing; row = max(row, size.height)
        }
        return CGSize(width: width, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing; row = max(row, size.height)
        }
    }
}
