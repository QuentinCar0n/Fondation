import SwiftUI
import FondationKit

// [ios-pr] Feuilles PR de T3 iOS : PullRequestLabelsScreen.tsx, PullRequestReviewersScreen.tsx,
// PullRequestReviewSheet.tsx, PullRequestEditScreen.tsx, PullRequestDiscussionScreen.tsx.

// MARK: - Labels

struct MobilePRLabelsScreen: View {
    @Bindable var store: FondationStoreViewModel
    let projectId: String
    let number: UInt64
    let current: [MobilePRLabel]
    /// viewerCanTriage du dépôt ; nil si inconnu.
    var canTriage: Bool? = nil
    var onDone: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var all: [ForgeLabel]?
    @State private var error: String?
    @State private var selected: Set<String> = []
    @State private var query = ""
    @State private var saveError: String?

    /// T3 PullRequestLabelsScreen : premier obstacle (connexion, portée de l'appareil, accès triage).
    private var labelsBlockedReason: String? {
        if !store.isConnected { return "Reconnect to change labels." }
        if !MobileThreadB2Scopes.shared.canWriteSourceControl { return "This device isn't allowed to change source control on this environment." }
        // [w4] T3 : le fournisseur sans libellés (capabilities.labels) passe avant l'accès triage.
        if unsupported { return "This provider doesn't support changing labels." }
        if canTriage == false { return "Changing labels needs triage access on this repository." }
        return nil
    }
    @State private var unsupported = false

    var body: some View {
        NavigationStack {
            Group {
                if let all {
                    let items = all.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
                    List {
                        if let blocked = labelsBlockedReason {
                            Text(blocked).font(.system(size: 13)).foregroundStyle(T3M.muted).listRowBackground(T3M.screen)
                        }
                        if all.isEmpty {
                            empty("This repository has no labels", "Create labels on the provider to use them here.")
                        } else if items.isEmpty {
                            empty("No matching labels", "Try another name.")
                        }
                        if let saveError { Text(saveError).font(.system(size: 13)).foregroundStyle(T3M.danger).listRowBackground(T3M.screen) }
                        ForEach(items) { l in
                            Button {
                                if selected.contains(l.name) { selected.remove(l.name) } else { selected.insert(l.name) }
                            } label: {
                                HStack(spacing: 10) {
                                    Circle().fill(MobilePR.labelColor(l.color) ?? T3M.muted).frame(width: 10, height: 10)
                                    Text(l.name).foregroundStyle(T3M.fg).frame(maxWidth: .infinity, alignment: .leading)
                                    if selected.contains(l.name) { Image(systemName: "checkmark").foregroundStyle(T3M.primary) }
                                }
                            }
                            .disabled(labelsBlockedReason != nil)
                            .listRowBackground(T3M.screen)
                            .accessibilityAddTraits(selected.contains(l.name) ? .isSelected : [])
                        }
                        if all.count >= 100 {
                            Text("This repository has more labels than are listed here. Apply the rest on the provider.")
                                .font(.system(size: 12)).foregroundStyle(T3M.muted).listRowBackground(T3M.screen)
                        }
                    }
                    .listStyle(.plain)
                    .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search labels")
                } else if let error {
                    VStack(spacing: 10) {
                        empty("Couldn't load labels", error)
                        Button("Retry") { Task { await load() } }.buttonStyle(.bordered)
                    }
                } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(T3M.screen)
            .scrollContentBackground(.hidden)
            .navigationTitle("Labels").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await closeAndSave() } } label: { Image(systemName: "xmark") }.accessibilityLabel("Close labels")
                }
            }
            .task { selected = Set(current.map(\.name)); await load() }
        }
    }

    private func empty(_ t: String, _ d: String) -> some View {
        VStack(spacing: 6) {
            Text(t).font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
            Text(d).font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 36).listRowBackground(T3M.screen).listRowSeparator(.hidden)
    }

    private func load() async {
        do { all = try await store.fetchRepoLabels(projectId: projectId); error = nil; unsupported = false } catch {
            let text = mobilePRErrorText(error)
            // [w4] Fournisseur sans libellés (501, « not supported ») : la liste reste vide, la raison est dite.
            if W4PullRequests.isUnsupported(text) { unsupported = true; all = []; self.error = nil } else { self.error = text }
        }
    }

    /// T3 envoie les changements à la fermeture de la feuille.
    private func closeAndSave() async {
        let before = Set(current.map(\.name))
        let add = selected.subtracting(before).sorted(), remove = before.subtracting(selected).sorted()
        if add.isEmpty && remove.isEmpty || !store.isConnected { dismiss(); return }
        do {
            try await store.performForgeAction(projectId: projectId, number: number, .prEditMeta(addLabels: add, removeLabels: remove, addReviewers: []), confirmed: true)
            onDone(); dismiss()
        } catch {
            saveError = !add.isEmpty ? "Couldn't add \(add.joined(separator: ", "))" : "Couldn't remove \(remove.joined(separator: ", "))"
            saveError! += ". The provider refused the change."
        }
    }
}

// MARK: - Relecteurs

struct MobilePRReviewersScreen: View {
    @Bindable var store: FondationStoreViewModel
    let projectId: String
    let number: UInt64
    let requested: [String]
    var open = true
    var onDone: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String> = []
    @State private var query = ""
    @State private var result: MobileReviewerCandidates?
    @State private var loadError: String?
    @State private var error: String?
    @State private var pending = false
    @State private var saveAlert: MobilePRAlert?
    @State private var searched: [String] = [] // [w4]
    @State private var searchFailure: String? // [w4]

    private var allowed: Bool { store.isConnected && open }

    var body: some View {
        NavigationStack {
            Group {
                if let result, !result.listCandidates { idEntry } else { candidateList }
            }
            .navigationTitle("Request review").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await closeAndSave() } } label: { Image(systemName: "xmark") }.accessibilityLabel("Close request review")
                }
            }
            .task { picked = Set(requested); await load() }
            .mobilePRAlert($saveAlert)
        }
    }

    private var candidateList: some View {
        let q = query.trimmingCharacters(in: .whitespaces)
        var people = result?.candidates ?? []
        // [w4] T3 provider search : comptes trouvés sur l'hôte pour la recherche, ajoutés aux candidats listés.
        for login in searched where !people.contains(where: { $0.login.caseInsensitiveCompare(login) == .orderedSame }) {
            people.append(MobileReviewerCandidate(id: login, login: login, name: nil, kind: "user"))
        }
        // PullRequestReviewersScreen : en erreur de lecture, liste vide et état Couldn't load reviewers + Retry.
        for l in requested where loadError == nil && !people.contains(where: { $0.id == l || $0.login == l }) {
            people.append(MobileReviewerCandidate(id: l, login: l, name: nil, kind: "user"))
        }
        let shown = people.filter { q.isEmpty || $0.login.localizedCaseInsensitiveContains(q) || ($0.name ?? "").localizedCaseInsensitiveContains(q) }
        return List {
            VStack(alignment: .leading, spacing: 12) {
                Text("Tap someone to request a review. Tap a requested reviewer to remove the request. Changes are sent when you close this sheet.")
                    .font(.system(size: 12)).foregroundStyle(T3M.muted)
                if !allowed {
                    Text("Requesting reviews requires write access and an open pull request.").font(.system(size: 12)).foregroundStyle(T3M.muted)
                }
                if let searchFailure {
                    Text("Only listed reviewers are matched: the provider search failed. \(searchFailure)")
                        .font(.system(size: 12)).foregroundStyle(T3M.muted)
                }
            }
            .listRowBackground(T3M.screen)
            if shown.isEmpty {
                if result == nil && loadError == nil {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 32).listRowBackground(T3M.screen)
                } else {
                    VStack(spacing: 10) {
                        Text(loadError != nil ? "Couldn't load reviewers" : q.isEmpty ? "No reviewers available" : "No matching reviewers")
                            .font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                        Text(loadError ?? "Search people and teams with access to this repository.").font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                        if loadError != nil { Button("Retry") { Task { await load() } }.buttonStyle(.bordered) }
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 24).listRowBackground(T3M.screen)
                }
            }
            ForEach(shown) { c in
                let on = picked.contains(c.id)
                Button { if on { picked.remove(c.id) } else { picked.insert(c.id) } } label: {
                    HStack(spacing: 12) {
                        MobilePRAvatar(login: c.login, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.name ?? c.login).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                            Text(c.login + (c.kind == "team" ? " · Team" : "")).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if on {
                            HStack(spacing: 6) {
                                Text("Requested").font(.system(size: 12)).foregroundStyle(T3M.muted)
                                Image(systemName: "checkmark").font(.system(size: 14)).foregroundStyle(T3M.fg)
                            }
                        } else {
                            Image(systemName: "plus").font(.system(size: 16)).foregroundStyle(T3M.muted)
                        }
                    }
                    .frame(minHeight: 48)
                }
                .disabled(!allowed)
                .listRowBackground(T3M.screen)
                .accessibilityLabel(c.kind == "team"
                    ? (on ? "Remove review request from \(c.login) team" : "Request review from \(c.login) team")
                    : (on ? "Remove review request from \(c.login)" : "Request review from \(c.login)"))
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden).background(T3M.screen)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search reviewers")
        .task(id: q) { await searchProvider(q) }
    }

    /// [w4] Recherche sur l'hôte (GET /api/mobile/authors) dès deux caractères ; l'échec garde la liste.
    private func searchProvider(_ q: String) async {
        guard q.count >= 2, result?.listCandidates != false else { searched = []; searchFailure = nil; return }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        do {
            searched = try await store.searchMobilePRAuthors(query: q)
            searchFailure = nil
        } catch {
            searched = []
            searchFailure = mobilePRErrorText(error)
        }
    }

    /// L'hôte accepte un identifiant mais ne liste pas les candidats.
    private var idEntry: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("This provider accepts a reviewer ID but cannot list candidates.").font(.system(size: 14)).foregroundStyle(T3M.muted)
                TextField("Reviewer login or ID", text: $query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, 12).frame(minHeight: 48).background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("Reviewer ID")
                let id = query.trimmingCharacters(in: .whitespaces)
                Button { Task { await update(id, request: true) } } label: {
                    Text("Request review").font(.system(size: 15, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 44)
                }
                .buttonStyle(.borderedProminent).disabled(!allowed || id.isEmpty || pending)
                Button { Task { await update(id, request: false) } } label: {
                    Text("Remove review request").font(.system(size: 15, weight: .medium)).frame(maxWidth: .infinity).frame(height: 44)
                }
                .disabled(!allowed || id.isEmpty || pending)
                if let error { Text(error).foregroundStyle(T3M.danger).textSelection(.enabled) }
            }
            .padding(16)
        }
        .background(T3M.screen)
    }

    private func load() async {
        loadError = nil
        do { result = try await store.fetchMobileReviewerCandidates(projectId: projectId, number: number) }
        catch { loadError = mobilePRErrorText(error) }
    }

    private func update(_ id: String, request: Bool) async {
        pending = true; error = nil
        defer { pending = false }
        do {
            try await store.setMobilePullRequestReviewers(projectId: projectId, number: number, add: request ? [id] : [], remove: request ? [] : [id])
            query = ""; onDone()
        } catch {
            let text = mobilePRErrorText(error)
            self.error = text.isEmpty ? "Couldn't update this review request. Try again." : text
        }
    }

    private func closeAndSave() async {
        let add = picked.subtracting(requested).sorted(), remove = Set(requested).subtracting(picked).sorted()
        if add.isEmpty && remove.isEmpty { dismiss(); return }
        for (ids, requesting) in [(add, true), (remove, false)] where !ids.isEmpty {
            do {
                try await store.setMobilePullRequestReviewers(projectId: projectId, number: number, add: requesting ? ids : [], remove: requesting ? [] : ids)
            } catch {
                let logins = ids.map { $0.split(separator: "/").last.map(String.init) ?? $0 }.joined(separator: ", ")
                let text = mobilePRErrorText(error)
                saveAlert = MobilePRAlert(title: requesting ? "Couldn't request a review from \(logins)" : "Couldn't remove the review request from \(logins)",
                                          message: text.isEmpty ? "The provider refused the change." : text)
                return
            }
        }
        onDone(); dismiss()
    }
}

// MARK: - Revue (PullRequestReviewSheet)

struct MobilePRReviewSheet: View {
    @Bindable var store: FondationStoreViewModel
    let projectId: String
    let number: UInt64
    let headSha: String?
    let postOnly: Bool
    var onDone: () -> Void = {}
    /// Brouillons de commentaires de ligne (écran Changes) : envoyés avec la revue, comme T3.
    var drafts: Binding<[MobilePRDraftComment]>? = nil
    /// Tête actuelle de la PR : un brouillon écrit sur une autre tête est périmé.
    var currentHead: String? = nil
    /// [w4] PR encore ouverte : sinon les commentaires de ligne restent en brouillon (T3 canSubmitComments).
    var canSubmitComments = true
    /// Toucher un brouillon : l'éditer (ou choisir sa nouvelle ligne s'il est périmé).
    var onEditDraft: ((MobilePRDraftComment) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var event = "comment"
    @State private var body_ = ""
    @State private var submitting = false
    @State private var error: String?

    private var pendingDrafts: [MobilePRDraftComment] { postOnly || !canSubmitComments ? [] : (drafts?.wrappedValue ?? []) }
    private var keptDrafts: Bool { !postOnly && !canSubmitComments && !(drafts?.wrappedValue ?? []).isEmpty }
    private func isOutdated(_ d: MobilePRDraftComment) -> Bool { d.headSha != nil && currentHead != nil && d.headSha != currentHead }
    private var stale: Bool { pendingDrafts.contains(where: isOutdated) }
    private var canSubmit: Bool {
        let hasBody = !body_.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if postOnly { return hasBody }
        return !stale && (event == "approve" || hasBody || !pendingDrafts.isEmpty)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !postOnly {
                    Picker("Review", selection: $event) {
                        Text("Comment").tag("comment")
                        Text("Approve").tag("approve")
                        Text("Request changes").tag("request_changes")
                    }
                    .pickerStyle(.segmented)
                    Text(postOnly ? "Comment" : "Summary").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.muted)
                }
                MobilePRCompletionSuggestions(store: store, projectId: projectId, text: $body_)
                TextField(postOnly ? "Write a comment…" : event == "request_changes" ? "Summary required to request changes…" : "Summarize your review…",
                          text: $body_, axis: .vertical)
                    .lineLimit(5...12).padding(12).background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel(postOnly ? "Comment" : "Review summary")
                if !pendingDrafts.isEmpty { pendingList }
                if stale {
                    Text("The branch changed since you wrote a comment. Choose its current line before submitting.")
                        .font(.system(size: 14)).foregroundStyle(T3M.danger)
                }
                if keptDrafts {
                    Text("You can no longer submit line comments on this \(W4PullRequests.term). Your drafts are kept here.")
                        .font(.system(size: 14)).foregroundStyle(T3M.danger)
                }
                if let error { Text(error).font(.system(size: 13)).foregroundStyle(T3M.danger) }
            }
            .padding(16)
            }
            .background(T3M.screen)
            .navigationTitle(postOnly ? "Add comment" : "Submit review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(postOnly ? "Add comment" : "Submit review").font(.system(size: 16, weight: .semibold))
                        if !postOnly, let s = headSha { Text("reviewing \(String(s.prefix(7)))").font(.system(size: 11)).foregroundStyle(T3M.muted) }
                    }
                }
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(submitting ? "Submitting…" : postOnly ? "Post comment" : "Submit") { Task { await submit() } }
                        .disabled(submitting || !canSubmit)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func submit() async {
        // T3 : garde-fou si l'envoi part malgré un formulaire incomplet (raccourci, double appui).
        guard canSubmit else { error = "Add your feedback and check your permissions before submitting."; return }
        submitting = true
        defer { submitting = false }
        do {
            let submitted = pendingDrafts
            let comments = submitted.map { ForgeReviewComment(path: $0.path, line: $0.line, side: $0.side, body: $0.body) }
            let action: ForgeAction = postOnly ? .prComment(body: body_)
                : .prReview(event: event, body: body_, comments: comments, expectedHeadSha: comments.isEmpty ? nil : headSha)
            try await store.performForgeAction(projectId: projectId, number: number, action, confirmed: true)
            // T3 clearSubmittedReview : seuls les brouillons envoyés sont retirés.
            if !submitted.isEmpty { drafts?.wrappedValue.removeAll { d in submitted.contains { $0.id == d.id } } }
            onDone(); dismiss()
        } catch {
            self.error = "The provider could not complete this action. Try again."
        }
    }
}

extension MobilePRReviewSheet {
    /// T3 PullRequestReviewSheet : « N pending line comment(s) » puis une carte par brouillon.
    var pendingList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(pendingDrafts.count == 1 ? "1 pending line comment" : "\(pendingDrafts.count) pending line comments")
                .font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
            ForEach(pendingDrafts) { d in
                Button { dismiss(); onEditDraft?(d) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(d.path) · \(d.positionLabel)").font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.muted)
                        Text(d.body).font(.system(size: 14)).foregroundStyle(T3M.fg).lineLimit(3).multilineTextAlignment(.leading)
                        Text(isOutdated(d) ? "Branch changed · Tap to choose a new line" : "Tap to edit").font(.system(size: 11)).foregroundStyle(T3M.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16).background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 20))
                }
                .buttonStyle(.plain).disabled(submitting)
            }
        }
    }
}

// MARK: - Édition (PullRequestEditScreen)

struct MobilePREditScreen: View {
    let title: String
    let initial: String
    let singleLine: Bool
    let failure: String
    var store: FondationStoreViewModel? = nil
    /// title | body | comment (libellé d'accessibilité et raison de lecture seule).
    var field = "title"
    var canEdit = true
    var subtitle: String? = nil
    let save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var saving = false
    @State private var error: String?

    /// T3 nomme le premier obstacle, pour dire ce qui le lèverait.
    private var readOnlyReason: String? {
        if let store, !store.isConnected { return "Reconnect to save changes." }
        if store != nil && !MobileThreadB2Scopes.shared.canWriteSourceControl {
            return "This device isn't allowed to change source control on this environment."
        }
        if !canEdit { return field == "comment" ? "You can't edit this comment." : "You can't edit this pull request." }
        return nil
    }

    var body: some View {
        let reason = readOnlyReason
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if let reason { Text(reason).font(.system(size: 13)).foregroundStyle(T3M.muted) }
                if singleLine {
                    TextField("Title", text: $text).padding(12).background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
                        .disabled(reason != nil || saving)
                        .accessibilityLabel("Pull request title")
                } else {
                    TextEditor(text: $text).scrollContentBackground(.hidden).padding(8)
                        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(alignment: .topLeading) {
                            if text.isEmpty { Text("Write in Markdown…").foregroundStyle(T3M.muted).padding(16).allowsHitTesting(false) }
                        }
                        .disabled(reason != nil || saving)
                        .accessibilityLabel(field == "comment" ? "Comment" : "Pull request description")
                }
                if let error { Text(error).font(.system(size: 13)).foregroundStyle(T3M.danger) }
                if singleLine { Spacer() }
            }
            .padding(16).background(T3M.screen)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(title).font(.system(size: 16, weight: .semibold))
                        if let subtitle { Text(subtitle).font(.system(size: 11)).foregroundStyle(T3M.muted) }
                    }
                }
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(saving ? "Saving…" : "Save") { Task { await submit() } }
                        .disabled(reason != nil || saving || text == initial || (singleLine && text.trimmingCharacters(in: .whitespaces).isEmpty))
                }
            }
            .onAppear { text = initial }
        }
    }

    private func submit() async {
        saving = true
        defer { saving = false }
        do { try await save(text); dismiss() } catch { self.error = "\(failure) The provider refused the change." }
    }
}

// MARK: - Discussion (fil de revue)

struct MobilePRDiscussionScreen: View {
    @Bindable var store: FondationStoreViewModel
    let projectId: String
    let number: UInt64
    @State var thread: MobileReviewThread
    var onChange: () -> Void = {}
    var onViewDiff: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var reply = ""
    @State private var posting = false
    @State private var notice: String?
    @State private var error: String?
    @State private var loadingMore = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(thread.path + (thread.line.map { ":\($0)" } ?? "")).font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.muted)
                        Spacer()
                        Text(thread.outdated ? "Outdated" : thread.resolved ? "Resolved" : "Unresolved").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(thread.resolved || thread.outdated ? T3M.muted : T3M.warning)
                    }
                    Button("View file diff") { dismiss(); onViewDiff() }.font(.system(size: 14, weight: .medium))
                    ForEach(thread.comments) { c in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                MobilePRAvatar(login: c.author, size: 22)
                                Text(c.author.isEmpty ? "Unknown author" : c.author).font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.fg)
                                Spacer()
                                Text(MobilePR.relative(c.createdAt)).font(.system(size: 11)).foregroundStyle(T3M.tertiary)
                            }
                            MarkdownView(c.body, fontSize: 14).foregroundStyle(T3M.fg)
                        }
                        .padding(12).background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 14))
                    }
                    if loadingMore {
                        Text("Loading…").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    } else if thread.totalComments > UInt64(thread.comments.count) {
                        Button("Load more replies") { Task { await loadMore() } }.font(.system(size: 14, weight: .medium))
                    }
                    if let notice { Text(notice).font(.system(size: 13)).foregroundStyle(MobilePR.emerald) }
                    if let error { Text(error).font(.system(size: 13)).foregroundStyle(T3M.danger) }
                }
                .padding(16)
            }
            .background(T3M.screen)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 8) {
                    TextField("Reply…", text: $reply, axis: .vertical).lineLimit(1...5)
                        .padding(10).background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 18))
                        .accessibilityLabel("Discussion reply")
                    Button(posting ? "Posting…" : "Reply") { Task { await post() } }.disabled(posting || reply.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(12).background(.ultraThinMaterial)
            }
            .navigationTitle("Discussion").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close") }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(thread.resolved ? "Unresolve" : "Resolve") { Task { await act(thread.resolved ? "unresolve" : "resolve") } }
                }
            }
        }
    }

    private func post() async {
        posting = true
        defer { posting = false }
        do {
            try await store.mobileReviewThreadAction(projectId: projectId, thread: thread.id, action: "reply", body: reply)
            reply = ""; notice = "Reply posted."; error = nil; onChange()
        } catch { self.error = "The provider could not complete this action." }
    }

    private func act(_ action: String) async {
        do { try await store.mobileReviewThreadAction(projectId: projectId, thread: thread.id, action: action); onChange(); dismiss() }
        catch { self.error = "The provider could not complete this action." }
    }

    private func loadMore() async {
        loadingMore = true
        defer { loadingMore = false }
        if let all = try? await store.fetchMobileReviewThreads(projectId: projectId, number: number, comments: 100),
           let t = all.first(where: { $0.id == thread.id }) { thread = t }
        else { error = "This discussion is no longer available." }
    }
}
