import FondationKit
import SwiftUI

// Détail d'une issue dans la page /issues (IssueDetailPanel.tsx, IssueCommentComposer.tsx) :
// état Open / Closed, Edit title, labels, activité, commentaire, "Start thread from issue".

struct IssueDetailPage: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @Bindable var store: FondationStoreViewModel
    let item: AggregatedIssue
    var onBack: () -> Void
    /// "Start thread from issue" (nil : bouton masqué).
    var onStartThread: ((AggregatedIssue) -> Void)?
    var onChanged: () -> Void = {}
    /// False when the page header already shows the breadcrumb (ActivityBreadcrumb on the title line).
    var showsBreadcrumb = true

    @State private var detail: IssueFullDetail?
    @State private var loading = false
    @State private var error: String?
    @State private var busy = false
    @State private var banner: (String, Bool)?
    @State private var pending: ForgeConfirmation?
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @State private var comment = ""
    @State private var closeWithComment = false
    @State private var showLabels = false
    @State private var repoLabels: [ForgeLabel]?
    @State private var labelsError: String?
    @State private var labelSelection: Set<String> = []
    @State private var labelSearch = ""
    @State private var editingBody = false
    @State private var bodyDraft = ""
    @State private var showAssignees = false
    @State private var assigneeSelection: Set<String> = []
    @State private var assigneeSearch = ""

    private var number: UInt64 { item.issue.number }
    @State private var linkTick = 0
    @State private var linkedPRs: [AggregatedPullRequest] = []
    /// Commentaires plus anciens déjà lus et reste à lire.
    @State private var olderComments: [ForgeComment] = []
    @State private var olderLeft: UInt64?
    @State private var loadingOlder = false
    /// Personnes assignables du dépôt (nil : pas encore lues).
    @State private var assignable: [ForgePerson]?
    /// Audience du commentaire sur un tracker qui en a.
    @State private var internalNote = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if let b = banner { ForgeBanner(message: b.0, isError: b.1) { banner = nil } }
            Rectangle().fill(AU.hairline(scheme)).frame(height: 1).padding(.horizontal, 24)
            content
        }
        .frame(maxWidth: AU.maxColumn + 48)
        .frame(maxWidth: .infinity)
        .background(FStyle.canvas(scheme))
        .task(id: item.id) { await load() }
        .forgeConfirm($pending)
        .onExitCommand { if editingTitle { editingTitle = false } else { onBack() } }
    }

    // MARK: En-tête

    private var header: some View {
        let title = detail?.title ?? item.issue.title
        let open = detail?.isOpen ?? (item.issue.state.uppercased() == "OPEN")
        return VStack(alignment: .leading, spacing: 10) {
            if showsBreadcrumb { breadcrumbRow } else if busy || loading {
                HStack { Spacer(); ProgressView().controlSize(.small) }
            }
            titleBlock(title: title, open: open)
        }
    }

    private var breadcrumbRow: some View {
            HStack(spacing: 6) {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").glyphFont(10, weight: .semibold)
                        Text("Back to issues")
                    }
                    .textFont(FStyle.small).foregroundStyle(AU.muted(scheme))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("[", modifiers: .command)
                Text("/").textFont(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
                ProjectBadge(name: item.projectName)
                Text(item.projectName).textFont(FStyle.small).foregroundStyle(AU.muted(scheme))
                Spacer()
                if busy || loading { ProgressView().controlSize(.small) }
            }
    }

    private func titleBlock(title: String, open: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if editingTitle {
                HStack(spacing: 8) {
                    TextField("Title", text: $titleDraft)
                        .textFieldStyle(.roundedBorder)
                        .textFont(15)
                        .onSubmit(saveTitle)
                    Button("Save", action: saveTitle)
                        .disabled(titleDraft.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                    Button("Cancel") { editingTitle = false }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title).textFont(20, weight: .semibold).foregroundStyle(AU.fg(scheme))
                        .textSelection(.enabled)
                    Text("#\(number)").textFont(20).foregroundStyle(AU.muted(scheme))
                    Button {
                        titleDraft = title
                        editingTitle = true
                    } label: { Image(systemName: "pencil").glyphFont(11) }
                        .buttonStyle(.plain).foregroundStyle(AU.muted(scheme)).help("Edit title").accessibilityLabel("Edit title")
                }
            }
            HStack(spacing: 6) {
                stateMenu(open: open)
                Text(detail?.author ?? item.issue.author).textFont(FStyle.small).fontWeight(.medium).foregroundStyle(AU.fg(scheme))
                Text("opened \(activityRelative(detail?.createdAt ?? item.issue.updatedAt)) ago").textFont(FStyle.small).foregroundStyle(AU.muted(scheme))
                Spacer(minLength: 8)
                if let onStartThread {
                    ForgeHeaderButton(icon: "plus.bubble", title: "Start chat from issue", active: true) { onStartThread(item) }
                }
                ForgeHeaderButton(icon: "arrow.clockwise", title: "Refresh issue") { Task { await load() } }
                ForgeHeaderButton(icon: "arrow.up.right.square", title: "Open on GitHub") {
                    if let u = URL(string: detail?.url ?? item.issue.url) { openURL(u) }
                }
                ActivityMenu(icon: "ellipsis", title: "More") {
                    Button("Edit title") { titleDraft = title; editingTitle = true }
                    Button("Change labels…") { openLabels() }.disabled(detail?.viewerCanTriage == false)
                    Button("Copy link") { forgeCopy(detail?.url ?? item.issue.url) }
                }
            }
            .disabled(busy)
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 12)
    }

    /// Sélecteur d'état (Issue state select).
    private func stateMenu(open: Bool) -> some View {
        let color = open ? FStyle.done : FStyle.hex(0xA371F7)
        return Menu {
            if open {
                Button("Close as completed…") { confirmClose(reason: "completed") }
                Button("Close as not planned…") { confirmClose(reason: "not planned") }
            } else {
                Button("Reopen…") { confirmReopen() }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: open ? "circle.circle" : "checkmark.circle").glyphFont(10)
                Text(open ? "Open" : "Closed")
                Image(systemName: "chevron.down").glyphFont(7, weight: .bold).opacity(0.7)
            }
            .textFont(11.5, weight: .semibold)
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.14))
            .clipShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("Issue state")
        .accessibilityLabel("Issue state")
    }

    // MARK: Contenu

    @ViewBuilder private var content: some View {
        if let error, detail == nil {
            ActivityEmptyState(icon: "exclamationmark.triangle", title: "Could not load issue", message: error,
                               actionTitle: "Retry", action: { Task { await load() } })
        } else if let d = detail {
            ScrollView {
                HStack(alignment: .top, spacing: 28) {
                    VStack(alignment: .leading, spacing: 20) {
                        ForgeSection(title: "Description") {
                            if editingBody {
                                TextEditor(text: $bodyDraft)
                                    .textFont(13).scrollContentBackground(.hidden).padding(8)
                                    .frame(minHeight: 120, maxHeight: 280)
                                    .background(FStyle.composerBg(scheme))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.composerBorder(scheme), lineWidth: 1))
                                HStack {
                                    Spacer()
                                    Button("Cancel") { editingBody = false }
                                    Button("Save") { run(.issueEditBody(bodyDraft), success: "Description updated") { editingBody = false } }
                                        .disabled(busy)
                                }
                            } else {
                                ForgeMarkdown(text: d.body.isEmpty ? "_No description provided._" : d.body)
                                Button("Edit description") { bodyDraft = d.body; editingBody = true }
                                    .buttonStyle(.link).textFont(12)
                            }
                        }
                        ForgeSection(title: "Activity", trailing: "\(d.comments.count) comment\(d.comments.count == 1 ? "" : "s")") {
                            if d.commentsUnavailable == true {
                                Text("Comments could not be loaded.").textFont(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
                            } else if d.comments.isEmpty {
                                Text("No comments yet.").textFont(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
                            }
                            if (olderLeft ?? d.olderComments ?? 0) > 0 {
                                Button(loadingOlder ? "Loading…" : "Load more") { Task { await loadOlder(d) } }
                                    .buttonStyle(.link).textFont(12).disabled(loadingOlder)
                            }
                            ForEach(olderComments + d.comments) { ForgeCommentCard(comment: $0) }
                            if !d.isOpen { closedEvent(d) }
                        }
                        composer(d)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 20) {
                        ForgeSection(title: "Labels") {
                            if d.labels.isEmpty {
                                Text("None yet").textFont(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
                            } else {
                                ForgeLabelFlow(labels: d.labels)
                            }
                            Button("Change labels…") { openLabels() }
                                .buttonStyle(.link).textFont(12)
                                .disabled(d.viewerCanTriage == false)
                                .popover(isPresented: $showLabels, arrowEdge: .leading) { labelsPicker(d) }
                            if d.viewerCanTriage == false {
                                Text("Changing labels needs triage access on this tracker.").textFont(11).foregroundStyle(FStyle.textDim(scheme))
                            }
                        }
                        ForgeSection(title: "Assignees") {
                            if d.assignees.isEmpty {
                                Text("No one assigned").textFont(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
                            }
                            ForEach(d.assignees, id: \.self) { a in
                                HStack(spacing: 6) {
                                    Image(systemName: "person.crop.circle").foregroundStyle(AU.muted(scheme))
                                    Text(a).textFont(FStyle.small).foregroundStyle(AU.fg(scheme))
                                }
                            }
                            Button("Change assignees") { assigneeSelection = Set(d.assignees); assigneeSearch = ""; showAssignees = true }
                                .buttonStyle(.link).textFont(12)
                                .popover(isPresented: $showAssignees, arrowEdge: .leading) { assigneesPicker(d) }
                        }
                        linkedPullRequestsSection
                        threadLinksSection
                        if let r = d.stateReason, !d.isOpen {
                            ForgeSection(title: "Closed as") {
                                Text(r == "NOT_PLANNED" ? "Not planned" : r.capitalized).textFont(FStyle.small).foregroundStyle(AU.muted(scheme))
                            }
                        }
                    }
                    .frame(width: 240, alignment: .leading)
                }
                .padding(24)
                .frame(maxWidth: 1100, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        } else {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading issue").textFont(FStyle.small).foregroundStyle(AU.muted(scheme))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
        }
    }

    /// "Change assignees" : personnes connues de l'issue + saisie libre (Search people).
    private func assigneesPicker(_ d: IssueFullDetail) -> some View {
        let known = Array(Set(d.assignees + [d.author] + d.comments.map(\.author) + (assignable ?? []).map(\.login))).sorted()
        let q = assigneeSearch.trimmingCharacters(in: .whitespaces)
        let shown = known.filter { q.isEmpty || $0.localizedCaseInsensitiveContains(q) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Change assignees").textFont(12, weight: .semibold)
            TextField("Search people", text: $assigneeSearch).textFieldStyle(.roundedBorder)
                .onSubmit { if !q.isEmpty { assigneeSelection.insert(q) } }
            if shown.isEmpty && !q.isEmpty {
                Button("Assign \(q)") { assigneeSelection.insert(q) }.buttonStyle(.link).textFont(FStyle.small)
            }
            ForEach(shown, id: \.self) { p in
                Toggle(p, isOn: Binding(get: { assigneeSelection.contains(p) },
                                        set: { if $0 { assigneeSelection.insert(p) } else { assigneeSelection.remove(p) } }))
                    .toggleStyle(.checkbox).textFont(FStyle.small)
            }
            // `gh repo view --json assignableUsers` rend une page de 100 au plus.
            if (assignable?.count ?? 0) >= 100 {
                Text("More people exist than are listed here.").textFont(11).foregroundStyle(FStyle.textDim(scheme))
            }
            HStack {
                Spacer()
                Button("Cancel") { showAssignees = false }
                Button("Apply") {
                    let cur = Set(d.assignees)
                    let add = Array(assigneeSelection.subtracting(cur)).sorted(), rem = Array(cur.subtracting(assigneeSelection)).sorted()
                    showAssignees = false
                    guard !add.isEmpty || !rem.isEmpty else { return }
                    run(.issueEditAssignees(add: add, remove: rem), success: "Assignees updated")
                }
            }
        }
        .padding(12).frame(width: 260)
        .task {
            if assignable == nil { assignable = (try? await store.fetchAssignableUsers(projectId: item.projectId)) ?? [] }
        }
    }

    private func composer(_ d: IssueFullDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $comment)
                .textFont(13)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 90, maxHeight: 200)
                .background(FStyle.composerBg(scheme))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.composerBorder(scheme), lineWidth: 1))
                .overlay(alignment: .topLeading) {
                    if comment.isEmpty {
                        Text("Leave a comment").textFont(13).foregroundStyle(FStyle.textDim(scheme))
                            .padding(.horizontal, 13).padding(.vertical, 8).allowsHitTesting(false)
                    }
                }
            HStack {
                if d.commentAudiences?.contains("internal") == true {
                    Menu {
                        Picker("Comment audience", selection: $internalNote) {
                            Text("Internal note").tag(true)
                            Text("Reply to customer").tag(false)
                        }
                        .pickerStyle(.inline)
                    } label: { ControlTitle(internalNote ? "Internal note" : "Reply to customer") }
                    .menuStyle(.borderlessButton).fixedSize().textFont(FStyle.small)
                }
                if d.isOpen {
                    Toggle("Closes this issue", isOn: $closeWithComment).toggleStyle(.checkbox).textFont(FStyle.small)
                }
                Spacer()
                Button("Comment", action: submitComment)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(busy || comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    /// Fin de l'activité d'une issue fermée.
    private func closedEvent(_ d: IssueFullDetail) -> some View {
        HStack(spacing: 6) {
            Image(systemName: d.stateReason == "NOT_PLANNED" ? "nosign" : "checkmark.circle")
                .glyphFont(11).foregroundStyle(FStyle.hex(0xA371F7))
            Text(Self.closedText(d.stateReason)).textFont(FStyle.small).foregroundStyle(AU.muted(scheme))
            if let at = d.closedAt {
                Text("\(activityRelative(at)) ago").textFont(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    /// État lisible : « NOT_PLANNED » devient « Not planned ».
    static func closedText(_ reason: String?) -> String {
        guard let r = reason?.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespaces).lowercased(), !r.isEmpty else { return "closed this" }
        return "closed this as \(r.prefix(1).uppercased() + r.dropFirst())"
    }

    // MARK: Linked pull requests / Thread links

    /// PR du même projet qui citent l'issue (#n dans le titre, ou la branche).
    private var linkedPullRequestsSection: some View {
        ForgeSection(title: "Linked pull requests", trailing: linkedPRs.isEmpty ? nil : "\(linkedPRs.count)") {
            if linkedPRs.isEmpty {
                Text("None yet").textFont(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
            }
            ForEach(linkedPRs, id: \.id) { p in
                Button { if let u = URL(string: p.pr.url) { openURL(u) } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.pull").glyphFont(10).foregroundStyle(FStyle.done)
                        Text("#\(p.pr.number)").textFont(FStyle.small).foregroundStyle(AU.muted(scheme))
                        Text(p.pr.title).textFont(FStyle.small).foregroundStyle(AU.fg(scheme)).lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open pull request #\(p.pr.number) on host")
                .accessibilityLabel("Open pull request #\(p.pr.number) on host")
            }
        }
        .task(id: item.id) {
            let n = number
            if let all = try? await store.fetchAllPullRequests(state: "all", limit: 50) {
                linkedPRs = all.items.filter { $0.projectId == item.projectId && ($0.pr.title.contains("#\(n)") || $0.pr.headRef.hasSuffix("-\(n)") || $0.pr.headRef.hasSuffix("/\(n)")) }
            }
        }
    }

    /// Thread links : Link to thread (menu des threads du projet), Link to this thread, Unlink from thread.
    private var threadLinksSection: some View {
        let threads = (store.shell?.activeThreads ?? []).filter { $0.projectId == item.projectId }
        let linked = threads.filter { linkTick >= 0 && ThreadLinkedIssues.numbers($0.id).contains(number) }
        let current = store.selectedThreadId
        return ForgeSection(title: "Chats", trailing: linked.isEmpty ? nil : "\(linked.count)") {
            if linked.count > 1 {
                Text("Linked from \(linked.count) chats").textFont(11).foregroundStyle(FStyle.textDim(scheme))
            }
            ForEach(linked, id: \.id) { t in
                HStack(spacing: 6) {
                    Image(systemName: "bubble.left").glyphFont(10).foregroundStyle(AU.muted(scheme))
                    Text(t.title.isEmpty ? "Untitled chat" : t.title).textFont(FStyle.small).foregroundStyle(AU.fg(scheme)).lineLimit(1)
                    Spacer()
                    Button { setIssueLinked(t.id, false) } label: { Image(systemName: "link").symbolVariant(.slash).glyphFont(10) }
                        .buttonStyle(.plain).foregroundStyle(AU.muted(scheme))
                        .help("Unlink from chat").accessibilityLabel("Unlink from chat")
                }
            }
            if let current, threads.contains(where: { $0.id == current }), !linked.contains(where: { $0.id == current }) {
                Button("Link to this chat") { setIssueLinked(current, true) }
                    .buttonStyle(.link).textFont(12)
            }
            Menu {
                ForEach(threads.filter { !ThreadLinkedIssues.numbers($0.id).contains(number) }, id: \.id) { t in
                    Button(t.title.isEmpty ? "Untitled chat" : t.title) { setIssueLinked(t.id, true) }
                }
            } label: { ControlTitle("Link to chat") }
            .menuStyle(.borderlessButton).fixedSize().textFont(11)
            .disabled(threads.isEmpty)
            .help("Link issue to a chat").accessibilityLabel("Link issue to a chat")
        }
    }

    private func setIssueLinked(_ threadId: String, _ on: Bool) {
        var nums = ThreadLinkedIssues.numbers(threadId).filter { $0 != number }
        if on { nums.append(number) }
        ThreadLinkedIssues.set(threadId, nums)
        linkTick += 1
    }

    // MARK: Labels

    private func labelsPicker(_ d: IssueFullDetail) -> some View {
        let current = Set(d.labels.map(\.name))
        let all = (repoLabels ?? []) + d.labels.filter { l in !(repoLabels ?? []).contains(where: { $0.name == l.name }) }
        let shown = all.filter { labelSearch.isEmpty || $0.name.localizedCaseInsensitiveContains(labelSearch) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Change labels").textFont(12, weight: .semibold)
            TextField("Search labels", text: $labelSearch).textFieldStyle(.roundedBorder)
            if let labelsError {
                // « The labels could not be read. » puis la cause.
                Text("The labels could not be read.").textFont(FStyle.small).foregroundStyle(FStyle.stop)
                Text(labelsError).textFont(FStyle.small).foregroundStyle(FStyle.stop).lineLimit(3)
            } else if repoLabels == nil {
                ProgressView().controlSize(.small)
            } else if all.isEmpty {
                Text("This tracker has no labels.").textFont(FStyle.small).foregroundStyle(.secondary)
            } else if shown.isEmpty {
                Text("No label matches that.").textFont(FStyle.small).foregroundStyle(.secondary)
            }
            // Le démon lit 200 labels au plus (`gh label list --limit 200`).
            if (repoLabels?.count ?? 0) >= 200 {
                Text("More labels exist than are listed here.").textFont(11).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(shown) { l in
                        Button {
                            if labelSelection.contains(l.name) { labelSelection.remove(l.name) } else { labelSelection.insert(l.name) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: labelSelection.contains(l.name) ? "checkmark.square.fill" : "square")
                                Circle().fill(forgeColor(l.color) ?? FStyle.badgeTint(for: l.name)).frame(width: 9, height: 9)
                                Text(l.name).textFont(FStyle.small)
                                Spacer()
                                if current.contains(l.name) { Text("Applied").textFont(10).foregroundStyle(.secondary) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 2)
                    }
                }
            }
            .frame(maxHeight: 240)
            HStack {
                Spacer()
                Button("Cancel") { showLabels = false }
                Button("Apply") {
                    let add = Array(labelSelection.subtracting(current)).sorted()
                    let remove = Array(current.subtracting(labelSelection)).sorted()
                    showLabels = false
                    guard !add.isEmpty || !remove.isEmpty else { return }
                    run(.issueEditLabels(add: add, remove: remove), success: "Labels updated")
                }
                .keyboardShortcut(.defaultAction)
                .disabled(labelSelection == current)
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private func openLabels() {
        labelSelection = Set(detail?.labels.map(\.name) ?? [])
        labelSearch = ""
        showLabels = true
        if repoLabels == nil {
            Task {
                do {
                    repoLabels = try await store.fetchRepoLabels(projectId: item.projectId)
                    labelsError = nil
                } catch {
                    labelsError = error.localizedDescription
                    repoLabels = []
                }
            }
        }
    }

    // MARK: Actions

    private func saveTitle() {
        let t = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        guard t != detail?.title else { editingTitle = false; return }
        run(.issueEditTitle(t), success: "Title updated") { editingTitle = false }
    }

    private func submitComment() {
        let body = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        if closeWithComment {
            let isInternal = internalNote // the audience the person sees when confirming
            let twoAudiences = detail?.commentAudiences?.contains("internal") == true
            pending = ForgeConfirmation(
                title: "Comment and close #\(number)?",
                message: "Your \(isInternal ? "internal note" : twoAudiences ? "reply to the customer" : "comment") is posted, then the issue is closed as completed.",
                confirmLabel: "Comment and close"
            ) { _ in
                Task {
                    guard await perform(.issueComment(body: body, internal: isInternal)) else { return }
                    comment = ""
                    closeWithComment = false
                    _ = await perform(.issueClose(reason: "completed"))
                    banner = ("Commented and closed #\(number)", false)
                    await load()
                }
            }
        } else {
            run(.issueComment(body: body, internal: internalNote), success: "Comment posted") { comment = "" }
        }
    }

    private func confirmClose(reason: String) {
        pending = ForgeConfirmation(
            title: "Close #\(number) as \(reason)?",
            message: "The issue is closed on GitHub.",
            confirmLabel: "Close issue",
            destructive: true
        ) { _ in run(.issueClose(reason: reason), success: "Closed #\(number)") }
    }

    private func confirmReopen() {
        pending = ForgeConfirmation(
            title: "Reopen #\(number)?", message: "The issue is reopened on GitHub.", confirmLabel: "Reopen"
        ) { _ in run(.issueReopen, success: "Reopened #\(number)") }
    }

    /// Lance l'action ; `false` si elle échoue (message dans la bannière).
    private func perform(_ action: ForgeAction) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            try await store.performForgeAction(projectId: item.projectId, number: number, action, confirmed: true)
            onChanged()
            return true
        } catch {
            banner = (error.localizedDescription, true)
            return false
        }
    }

    private func run(_ action: ForgeAction, success: String, then: (() -> Void)? = nil) {
        Task {
            guard await perform(action) else { return }
            banner = (success, false)
            then?()
            await load()
        }
    }

    /// Page de commentaires plus anciens, ajoutée avant ceux déjà affichés.
    private func loadOlder(_ d: IssueFullDetail) async {
        loadingOlder = true
        defer { loadingOlder = false }
        do {
            let page = try await store.fetchOlderIssueComments(projectId: item.projectId, number: number,
                                                               before: d.comments.count + olderComments.count)
            olderComments = page.comments + olderComments
            olderLeft = page.older
        } catch {
            banner = (error.localizedDescription, true)
        }
    }

    private func load() async {
        olderComments = []
        olderLeft = nil
        loading = true
        defer { loading = false }
        do {
            detail = try await store.fetchIssueDetail(projectId: item.projectId, number: number)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
