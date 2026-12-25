import SwiftUI
import FondationKit

// [ios-pr] Liste des PR iOS : PullRequestsScreen.tsx, PullRequestListFilters.tsx,
// PullRequestListRow.tsx, usePullRequestListActions.ts, PullRequestFilterSearchScreen.tsx.

struct MobilePRFilters: Equatable, Codable {
    var state = "open"                 // open | closed | merged | all
    var involvement = "all"            // all | reviewing | authored
    var labels: [String] = []
    var author: String? = nil          // nil | "me" | login
    var draft: String? = nil           // only | hide
    var review: String? = nil          // approved | changes-requested | review-required | none
    var checks: String? = nil          // passing | failing
    var projectId: String? = nil
    var sort = "updated"               // updated | created | oldest

    var count: Int {
        (state != "open" ? 1 : 0) + (involvement != "all" ? 1 : 0) + (author != nil ? 1 : 0) + labels.count
            + (draft != nil ? 1 : 0) + (review != nil ? 1 : 0) + (checks != nil ? 1 : 0) + (projectId != nil ? 1 : 0)
    }

    static let states: [(String, String)] = [("open", "Open"), ("closed", "Closed"), ("merged", "Merged"), ("all", "All states")]
    static let involvements: [(String, String)] = [("all", "All pull requests"), ("reviewing", "Your review"), ("authored", "By you")]
    static let drafts: [(String, String)] = [("all", "All drafts"), ("only", "Drafts only"), ("hide", "Hide drafts")]
    static let reviews: [(String, String)] = [("all", "All reviews"), ("approved", "Approved"), ("changes-requested", "Changes requested"), ("review-required", "Review required"), ("none", "No reviews")]
    static let checksOptions: [(String, String)] = [("all", "All checks"), ("passing", "Passing"), ("failing", "Failing")]
    static let sorts: [(String, String)] = [("updated", "Recently updated"), ("created", "Newest created"), ("oldest", "Oldest updated")]

    static func title(_ list: [(String, String)], _ id: String) -> String { list.first { $0.0 == id }?.1 ?? id }

    func apply(_ items: [MobilePullRequest], viewer: String?, query: String) -> [MobilePullRequest] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var out = items.filter { pr in
            if involvement == "reviewing" && !pr.viewerReviewRequested { return false }
            if involvement == "authored" && (viewer == nil || pr.author != viewer) { return false }
            if let a = author { if a == "me" { if viewer == nil || pr.author != viewer { return false } } else if pr.author?.lowercased() != a.lowercased() { return false } }
            if !labels.isEmpty && !labels.allSatisfy({ l in pr.labels.contains { $0.name.lowercased() == l.lowercased() } }) { return false }
            if draft == "only" && !pr.isDraft { return false }
            if draft == "hide" && pr.isDraft { return false }
            if let r = review { if r == "none" ? pr.reviewDecision != nil : pr.reviewDecision != r { return false } }
            if let c = checks, pr.checksState != c { return false }
            if let p = projectId, pr.projectId != p { return false }
            if !q.isEmpty && !(pr.title.lowercased().contains(q) || "#\(pr.number)".contains(q) || pr.repository.lowercased().contains(q)) { return false }
            return true
        }
        switch sort {
        case "created": out.sort { $0.createdAt > $1.createdAt }
        case "oldest": out.sort { $0.updatedAt < $1.updatedAt }
        default: out.sort { $0.updatedAt > $1.updatedAt }
        }
        return out
    }
}

/// Vue enregistrée (SavedViewsMenu.tsx), gardée sur l'appareil comme les préférences.
struct MobilePRSavedView: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name: String
    var filters: MobilePRFilters

    private static let key = "mobile.pr.savedViews"
    static func load() -> [MobilePRSavedView] {
        (UserDefaults.standard.data(forKey: key)).flatMap { try? JSONDecoder().decode([MobilePRSavedView].self, from: $0) } ?? []
    }
    static func save(_ views: [MobilePRSavedView]) -> Bool {
        // [ios-screens] réglage de test FONDATION_SAVED_VIEWS_FAIL : l'écriture échoue.
        guard !UserDefaults.standard.bool(forKey: "FONDATION_SAVED_VIEWS_FAIL"), let data = try? JSONEncoder().encode(views) else { return false }
        UserDefaults.standard.set(data, forKey: key)
        return true
    }
}

/// Contenu de l'onglet Pull requests quand la section « Pull requests » est choisie.
struct MobilePRListContent: View {
    @Bindable var store: FondationStoreViewModel
    let query: String
    @State private var filters = MobilePRFilters()
    @State private var savedViews = MobilePRSavedView.load()
    @State private var selectedViewId: String?
    @State private var viewNamePrompt: (rename: MobilePRSavedView?, name: String)?
    @State private var list: MobilePullRequestList?
    @State private var loading = false
    @State private var reveal = MobileRevealGate() // skeleton to rows, in place (MobileSkeletonReveal.swift)
    @State private var error: String?
    @State private var limit = 30
    @State private var loadingMore = false
    @State private var loadMoreError: String?
    @State private var loadedState: String?
    /// Relance la lecture (Retry du pied) sans changer la limite.
    @State private var nonce = 0
    @State private var searchKind: MobilePRSearchKind?
    @State private var busy: String?
    @State private var confirm: (entry: MobilePullRequest, action: String, label: String)?
    @State private var alert: MobilePRAlert?
    @State private var reviewersFor: MobilePullRequest?
    @State private var addingComputer = false

    private var viewer: String? { list?.viewer }
    private var entries: [MobilePullRequest] {
        var seen = Set<String>()
        return filters.apply((list?.items ?? []).filter { seen.insert($0.id).inserted }, viewer: viewer, query: query)
    }
    private var authors: [String] { Array(Set((list?.items ?? []).compactMap(\.author))).sorted() }
    private var labelFacets: [MobilePRLabel] {
        var seen = Set<String>(); var out: [MobilePRLabel] = []
        for l in (list?.items ?? []).flatMap(\.labels) where seen.insert(l.name.lowercased()).inserted { out.append(l) }
        return out.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    var body: some View {
        // Pastilles en première ligne de la liste (pas au-dessus dans un VStack) : sous l'en-tête
        // transparent, la List seule reçoit l'inset de la barre, la liste suit les pastilles sans vide.
        listBody
        .task(id: "\(filters.state)|\(limit)|\(nonce)|\(store.baseURL.absoluteString)|\(store.isConnected)") { await load() }
        .onChange(of: filters.state) { limit = 30; loadingMore = false; loadMoreError = nil }
        .navigationDestination(for: MobilePullRequest.self) { pr in
            MobilePRDetailScreen(store: store, summary: pr).mobileZoomDestination(.pullRequest(pr.id)) // [motion]
        }
        .sheet(item: $searchKind) { kind in
            MobilePRFilterSearchScreen(kind: kind, authors: authors, labels: labelFacets, filters: $filters, store: store)
                .presentationDetents([.large])
        }
        .sheet(item: $reviewersFor) { pr in
            MobilePRReviewersScreen(store: store, projectId: pr.projectId, number: pr.number, requested: [], open: pr.state == "open")
        }
        .sheet(isPresented: $addingComputer) { MobileAddEnvironmentSheet(store: store) }
        .alert(confirm.map { "\($0.label)?" } ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            Button("Cancel", role: .cancel) { confirm = nil }
            if let c = confirm {
                Button(c.label, role: c.action == "close" ? .destructive : nil) { Task { await perform(c.entry, c.action) } }
            }
        } message: {
            if let c = confirm { Text("#\(c.entry.number) · \(c.entry.title)") }
        }
        .mobilePRAlert($alert)
        .alert(viewNamePrompt?.rename == nil ? "Save PR view" : "Rename PR view",
               isPresented: Binding(get: { viewNamePrompt != nil }, set: { if !$0 { viewNamePrompt = nil } })) {
            TextField("Name", text: Binding(get: { viewNamePrompt?.name ?? "" }, set: { viewNamePrompt?.name = $0 }))
            Button("Cancel", role: .cancel) { viewNamePrompt = nil }
            Button("Save") {
                guard let p = viewNamePrompt else { return }
                let name = p.name.trimmingCharacters(in: .whitespaces)
                viewNamePrompt = nil
                guard !name.isEmpty else { return }
                if let r = p.rename { persist { $0.map { $0.id == r.id ? MobilePRSavedView(id: r.id, name: name, filters: $0.filters) : $0 } } }
                else { let v = MobilePRSavedView(name: name, filters: filters); persist { $0 + [v] }; selectedViewId = v.id }
            }
        }
    }

    private var selectedView: MobilePRSavedView? { savedViews.first { $0.id == selectedViewId } }

    private func persist(_ transform: ([MobilePRSavedView]) -> [MobilePRSavedView]) {
        let next = transform(savedViews)
        if MobilePRSavedView.save(next) { savedViews = next }
        else { alert = MobilePRAlert(title: "Could not save PR views", message: "The device could not save your views. Try again.") }
    }

    // MARK: Filtres (PullRequestListFilters)

    private var filterBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip(selectedView?.name ?? "Views", active: selectedView != nil, a11y: selectedView.map { "Saved view, \($0.name)" } ?? "Saved views") {
                    ForEach(savedViews) { v in
                        Button {
                            // [ios-screens] SavedViewsMenu.tsx applyView : échec d'écriture des filtres.
                            if UserDefaults.standard.bool(forKey: "FONDATION_SAVED_VIEWS_FAIL") {
                                alert = MobilePRAlert(title: "Could not apply PR view", message: "The device could not save your filters. Try again.")
                            } else { filters = v.filters; selectedViewId = v.id }
                        } label: {
                            if v.id == selectedViewId { Label(v.name, systemImage: "checkmark") } else { Text(v.name) }
                        }
                    }
                    Divider()
                    Button("Save current view…") {
                        viewNamePrompt = (nil, filters.involvement == "reviewing" ? "Pull requests requesting my review" : "")
                    }
                    if let v = selectedView {
                        if v.filters != filters { Button("Update saved view") { persist { $0.map { $0.id == v.id ? MobilePRSavedView(id: v.id, name: v.name, filters: filters) : $0 } } } }
                        Button("Rename view…") { viewNamePrompt = (v, v.name) }
                        Button("Delete view", role: .destructive) { persist { $0.filter { $0.id != v.id } }; selectedViewId = nil }
                    }
                }
                chip(filters.count > 0 ? "\(filters.count)" : "Filters", icon: "line.3.horizontal.decrease", active: filters.count > 0,
                     a11y: filters.count > 0 ? "Filters, \(filters.count) active" : "More filters", chevron: false) {
                    Menu(filters.draft.map { MobilePRFilters.title(MobilePRFilters.drafts, $0) } ?? "Drafts") {
                        choices(MobilePRFilters.drafts, filters.draft ?? "all") { filters.draft = $0 == "all" ? nil : $0 }
                    }
                    Menu(filters.review.map { MobilePRFilters.title(MobilePRFilters.reviews, $0) } ?? "Reviews") {
                        choices(MobilePRFilters.reviews, filters.review ?? "all") { filters.review = $0 == "all" ? nil : $0 }
                    }
                    Menu(filters.checks.map { $0 == "passing" ? "Passing checks" : "Failing checks" } ?? "Checks") {
                        choices(MobilePRFilters.checksOptions, filters.checks ?? "all") { filters.checks = $0 == "all" ? nil : $0 }
                    }
                    Menu(projectTitle ?? "Project") {
                        choices([("", "All projects")] + projects, filters.projectId ?? "") { filters.projectId = $0.isEmpty ? nil : $0 }
                    }
                    Menu(MobilePRFilters.title(MobilePRFilters.sorts, filters.sort)) {
                        choices(MobilePRFilters.sorts, filters.sort) { filters.sort = $0 }
                    }
                    Button("Reset filters") { filters = MobilePRFilters() }.disabled(filters.count == 0 && filters.sort == "updated")
                }
                // [ios-parity2] Dès que plusieurs environnements existent.
                // Fondation garde une seule connexion : choisir un environnement y bascule l'app.
                let envs = MobileEnvironmentStore.shared.saved
                if envs.count > 1 {
                    let current = envs.first { $0.url == store.baseURL.absoluteString }
                    chip(current?.label ?? "Computer", icon: "desktopcomputer", active: false, a11y: "Choose the computer of the pull requests") {
                        Section("Computer") {
                            choices(envs.map { ($0.url, $0.label) }, current?.url ?? "") { url in
                                if let u = URL(string: url), url != store.baseURL.absoluteString { store.reconnect(to: u) }
                            }
                        }
                    }
                }
                chip(MobilePRFilters.title(MobilePRFilters.states, filters.state), active: filters.state != "open", a11y: "Filter by state") {
                    choices(MobilePRFilters.states, filters.state) { filters.state = $0 }
                }
                chip(MobilePRFilters.title(MobilePRFilters.involvements, filters.involvement), active: filters.involvement != "all", a11y: "Filter by involvement") {
                    choices(MobilePRFilters.involvements, filters.involvement) { filters.involvement = $0 }
                }
                chip(filters.labels.isEmpty ? "Labels" : "Labels \(filters.labels.count)", active: !filters.labels.isEmpty, a11y: "Filter by label") {
                    Button { searchKind = .labels } label: { Label("Search labels…", systemImage: "magnifyingglass") }
                    Toggle("All labels", isOn: Binding(get: { filters.labels.isEmpty }, set: { if $0 { filters.labels = [] } }))
                    ForEach(labelFacets.prefix(60)) { l in
                        Toggle(isOn: Binding(get: { filters.labels.contains { $0.lowercased() == l.name.lowercased() } },
                                             set: { on in if on { filters.labels.append(l.name) } else { filters.labels.removeAll { $0.lowercased() == l.name.lowercased() } } })) {
                            if let c = MobilePR.labelColor(l.color) { Label { Text(l.name) } icon: { Image(systemName: "circle.fill").foregroundStyle(c) } } else { Text(l.name) }
                        }
                    }
                }
                chip(filters.author == "me" ? "By you" : (filters.author ?? "Author"), active: filters.author != nil, a11y: "Filter by author") {
                    Button { searchKind = .authors } label: { Label("Search authors…", systemImage: "magnifyingglass") }
                    choices([("", "All authors"), ("me", "Me")] + authors.prefix(60).map { ($0, $0) }, filters.author ?? "") { filters.author = $0.isEmpty ? nil : $0 }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
        }
        .scrollIndicators(.never)
    }

    private var projects: [(String, String)] {
        var seen = Set<String>()
        return (list?.items ?? []).compactMap { seen.insert($0.projectId).inserted ? ($0.projectId, $0.projectTitle) : nil }
    }
    private var projectTitle: String? { filters.projectId.flatMap { id in projects.first { $0.0 == id }?.1 } }

    @ViewBuilder
    private func choices(_ list: [(String, String)], _ current: String, _ pick: @escaping (String) -> Void) -> some View {
        ForEach(list, id: \.0) { item in
            Button { pick(item.0) } label: {
                if item.0 == current { Label(item.1, systemImage: "checkmark") } else { Text(item.1) }
            }
        }
    }

    private func chip<M: View>(_ title: String, icon: String? = nil, active: Bool, a11y: String, chevron: Bool = true, @ViewBuilder items: () -> M) -> some View {
        Menu { items() } label: {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).glyphFont(12) }
                Text(title).textFont(14)
                if chevron { Image(systemName: "chevron.down").glyphFont(10, weight: .semibold) }
            }
            .foregroundStyle(active ? MStyle.fg : MStyle.muted)
            .padding(.horizontal, 11).frame(minHeight: 30)
            .background(active ? MStyle.primary.opacity(0.22) : MStyle.groupedCard, in: Capsule())
            // A 44 pt touch target around the 30 pt capsule, laid out at 30 pt: the bar keeps its height.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .padding(.vertical, -7)
        }
        .accessibilityLabel(a11y)
    }

    // MARK: Liste

    @ViewBuilder
    private var listBody: some View {
        let items = entries
        // Défilement infini : les 8 dernières lignes demandent la page suivante en apparaissant.
        let prefetchIds = Set(items.suffix(8).map(\.id))
        let sharedNames = Self.sharedRepositoryNames(items)
        List {
            filterBar
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            // [perf] Une ligne repliée pour toutes les erreurs ; projets sans remote ignorés.
            MobileListErrorsSummary(errors: MobileListErrorsSummary.visible((list?.errors ?? []).map { ($0.projectTitle, $0.message) }))
            if items.isEmpty && loading && list == nil {
                MobileForgeSkeletonRows(a11y: "Loading pull requests", gate: reveal)
            } else if items.isEmpty {
                emptyState.listRowBackground(MStyle.screen).listRowSeparator(.hidden)
            }
            ForEach(Array(items.enumerated()), id: \.element.id) { index, pr in
                let source = Self.repositoryName(pr.repository, shared: sharedNames)
                MobileScreensDetailLink(value: pr) { MobilePRListRow(item: pr, source: source, busy: busy == pr.id).mobileZoomSource(.pullRequest(pr.id), background: MStyle.screen) } // [ios-screens] iPad : détail ; [motion] zoom
                    .mobileSkeletonReveal(index: index, gate: reveal) { MobileForgeSkeletonRow(index: index) }
                    .disabled(busy == pr.id)
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 12))
                    .listRowBackground(MStyle.screen)
                    .listRowSeparatorTint(MStyle.borderSubtle)
                    .contextMenu { rowMenu(pr) } preview: { MobilePRListRow(item: pr, source: source, busy: false).frame(width: 360).padding(.horizontal, 12).background(MStyle.screen) }
                    .onAppear { if prefetchIds.contains(pr.id) { loadMore() } }
            }
            footer.listRowBackground(MStyle.screen).listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable { await load(fresh: true) }
    }

    /// Repository names that two owners use in this list (lowercased): their rows keep the owner.
    private static func sharedRepositoryNames(_ items: [MobilePullRequest]) -> Set<String> {
        var seen = Set<String>()
        return Set(Set(items.map { $0.repository.lowercased() }).map { ($0 as NSString).lastPathComponent }
            .filter { !seen.insert($0).inserted })
    }

    /// "fondation" for "owner/fondation"; the full name when another owner has a repository of that name.
    private static func repositoryName(_ full: String, shared: Set<String>) -> String {
        let name = (full as NSString).lastPathComponent
        return shared.contains(name.lowercased()) ? full : name
    }

    @ViewBuilder
    private var footer: some View {
        if list != nil, !entries.isEmpty || loadingMore || loadMoreError != nil || list?.hasMore == true {
            MobileListFooter(phase: loadMoreError != nil ? .failed : (loadingMore || list?.hasMore == true) ? .loading : .end,
                             noun: "pull requests", token: list?.items.count ?? 0, onVisible: loadMore,
                             onRetry: { loadMoreError = nil; loadingMore = true; nonce += 1 })
        }
    }

    /// Page suivante (une seule à la fois) : la limite grandit, `.task(id:)` relit la liste.
    private func loadMore() {
        guard list?.hasMore == true, !loadingMore, loadMoreError == nil, store.isConnected else { return }
        loadingMore = true
        limit += 30
    }

    @ViewBuilder
    private var emptyState: some View {
        if loading && list == nil {
            EmptyView() // [perf] squelette dans la liste
        } else {
            emptyContent.padding(.vertical, 24).frame(maxWidth: .infinity)
        }
    }

    // [ui-mode] Shared empty state (FondationUI).
    @ViewBuilder
    private var emptyContent: some View {
        if let error {
            FEmptyState("Couldn't load pull requests", systemImage: "exclamationmark.triangle", message: error,
                        action: ("Try again", { Task { await load() } }))
        } else if !store.isConnected && MobileEnvironmentStore.shared.saved.isEmpty {
            FEmptyState(String(localized: "No computer connected"), systemImage: "desktopcomputer", prominent: true,
                        action: ("Add computer", { addingComputer = true }))
        } else if !store.isConnected {
            FEmptyState("Computer offline", systemImage: "desktopcomputer",
                        message: "Pull requests load once \(store.presenceMachineName) is back.",
                        action: ("Reconnect", { store.retryConnectionNow() }))
        } else if !query.isEmpty {
            FEmptyState("Nothing matches \u{201C}\(query)\u{201D}", systemImage: "magnifyingglass")
        } else if filters.count > 0 {
            FEmptyState("No matching pull requests", systemImage: "line.3.horizontal.decrease",
                        action: ("Reset filters", { filters = MobilePRFilters() }))
        } else {
            FEmptyState("You're all caught up", systemImage: "checkmark.circle", message: "No open pull requests.")
        }
    }

    // MARK: Actions (usePullRequestListActions)

    @ViewBuilder
    private func rowMenu(_ pr: MobilePullRequest) -> some View {
        // The row shows checks and review as symbols: the menu says them in words.
        Section(["#\(pr.number) · \(pr.repository)", MobilePR.checks(pr.checksState)?.label,
                 MobilePR.review(decision: pr.reviewDecision, requested: pr.viewerReviewRequested)?.label]
            .compactMap { $0 }.joined(separator: " · ")) {
            NavigationLink(value: pr) { Label("Open \(mobilePRTerm(pr))", systemImage: "arrow.up.right") }
            if pr.state == "open" {
                Button { Task { await requestReview(pr) } } label: { Label("Request review", systemImage: "person.badge.plus") }
                Button { confirm = (pr, pr.isDraft ? "ready" : "draft", pr.isDraft ? "Mark ready for review" : "Convert to draft") } label: {
                    Label(pr.isDraft ? "Mark ready for review" : "Convert to draft", systemImage: pr.isDraft ? "eye" : "pencil.circle")
                }
                Button(role: .destructive) { confirm = (pr, "close", "Close \(mobilePRTerm(pr))") } label: { Label("Close \(mobilePRTerm(pr))", systemImage: "xmark.circle") }
            } else if pr.state == "closed" {
                Button { confirm = (pr, "reopen", "Reopen \(mobilePRTerm(pr))") } label: { Label("Reopen \(mobilePRTerm(pr))", systemImage: "arrow.uturn.backward.circle") }
            }
        }
        if let url = URL(string: pr.url) {
            ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") }
        }
        Button { MobileCopy.copy(pr.url) } label: { Label("Copy link", systemImage: "link") }
        if let url = URL(string: pr.url) { Link(destination: url) { Label("Open on GitHub", systemImage: "safari") } }
    }

    private func perform(_ pr: MobilePullRequest, _ action: String) async {
        confirm = nil
        busy = pr.id
        defer { busy = nil }
        let forge: ForgeAction = switch action {
        case "ready": .prReady
        case "draft": .prConvertToDraft
        case "close": .prClose()
        default: .prReopen
        }
        do {
            // [threads-A] La ligne relit le détail avant d'agir, l'action périmée est refusée.
            let detail: PullRequestFullDetail = try await store.fetchPullRequestDetail(projectId: pr.projectId, number: pr.number)
            let open = detail.state.lowercased() == "open"
            let valid = switch action {
            case "ready": open && detail.isDraft
            case "draft": open && !detail.isDraft
            case "close": open
            default: detail.state.lowercased() == "closed"
            }
            guard valid else {
                alert = MobilePRAlert(title: "Couldn't update this \(mobilePRTerm(pr))", message: "This action isn't available for this \(mobilePRTerm(pr)).")
                await load(fresh: true); return
            }
            try await store.performForgeAction(projectId: pr.projectId, number: pr.number, forge, confirmed: true)
            await load(fresh: true)
        } catch {
            alert = MobilePRAlert(title: "Couldn't update this \(mobilePRTerm(pr))", message: mobilePRErrorText(error))
        }
    }

    /// [threads-A] Request review : l'app relit le détail ; fermé ou fusionné, la demande est refusée avec un message.
    private func requestReview(_ pr: MobilePullRequest) async {
        guard busy == nil else { return }
        busy = pr.id
        defer { busy = nil }
        do {
            let detail: PullRequestFullDetail = try await store.fetchPullRequestDetail(projectId: pr.projectId, number: pr.number)
            guard detail.state.lowercased() == "open" else {
                alert = MobilePRAlert(title: "Couldn't update this \(mobilePRTerm(pr))", message: "Review requests aren't available for this \(mobilePRTerm(pr)).")
                return
            }
            reviewersFor = pr
        } catch {
            alert = MobilePRAlert(title: "Couldn't update this \(mobilePRTerm(pr))", message: mobilePRErrorText(error))
        }
    }

    /// [perf] Liste : premier affichage depuis le disque, réponse du cache du daemon, puis une
    /// deuxième passe `fresh` si le daemon a servi une liste périmée. Un changement de filtre
    /// annule la tâche (`.task(id:)`) : une réponse en retard n'écrase jamais la liste courante.
    private func load(fresh: Bool = false) async {
        #if DEBUG
        if let n = MobilePRFixture.count {
            if list != nil { return }
            if !MobilePRFixture.cached { loading = true; try? await Task.sleep(for: .seconds(1.6)) }
            list = MobilePRFixture.list(n); loading = false; error = nil
            return
        }
        #endif
        // Environnement hors ligne : pas de requête, l'état vide dit « Computer offline ».
        guard store.isConnected else {
            // Les résultats gardés ne valent que pour l'état demandé : un autre état n'a rien sur l'appareil.
            if loadedState != filters.state { list = nil }
            error = nil; loadingMore = false; return
        }
        let state = filters.state, want = limit
        let sessionKey = store.activitySessionKey("mobile-prs", state: state)
        // Pages déjà déroulées pendant la session : même nombre de lignes, revalidé à cette limite.
        if loadedState != state || list == nil,
           let s = ActivityListSession.recall(MobilePullRequestList.self, key: sessionKey, beyond: want) {
            list = s.value; loadedState = state; error = nil; loadMoreError = nil
            limit = s.limit
            return
        }
        if loadedState != state || list == nil {
            if let saved = store.cachedMobilePullRequests(state: state, limit: want) {
                list = saved; loadedState = state; error = nil
            } else if loadedState != state {
                list = nil
            }
        }
        loading = true
        defer { if !Task.isCancelled { loading = false; loadingMore = false } }
        do {
            var (next, meta) = try await store.fetchMobilePullRequestsCached(state: state, limit: want, fresh: fresh)
            guard !Task.isCancelled else { return }
            apply(next)
            if next.errors.isEmpty || !next.items.isEmpty { ActivityListSession.remember(next, key: sessionKey, limit: want) }
            if meta?.isStale == true && !fresh {
                (next, _) = try await store.fetchMobilePullRequestsCached(state: state, limit: want, fresh: true)
                guard !Task.isCancelled else { return }
                apply(next)
            }
        } catch {
            guard !mobileIsCancellation(error) else { return }
            // Une page suivante qui échoue garde la liste chargée (pied « Try again »).
            if loadingMore && list != nil { loadMoreError = mobilePRErrorText(error) }
            else if list == nil { self.error = mobilePRErrorText(error) }
            else { self.error = nil; loadMoreError = mobilePRErrorText(error) }
        }
    }

    private func apply(_ next: MobilePullRequestList) {
        // Page suivante refusée par l'hôte : la page chargée reste, le pied propose « Try again ».
        if loadingMore, list != nil, let e = next.errors.first {
            loadMoreError = e.message
            return
        }
        if list != next { list = next }
        loadedState = filters.state
        error = nil
        loadMoreError = nil
    }
}

/// `PullRequestListRow`: the title, one quiet meta line, then the labels when there are some.
struct MobilePRListRow: View, Equatable {
    let item: MobilePullRequest
    /// Repository name on the meta line, without its owner when that is enough. VoiceOver says the full one.
    let source: String
    let busy: Bool

    var body: some View {
        let status = MobilePR.status(state: item.state, isDraft: item.isDraft)
        let conflict = item.state == "open" && !item.isDraft && item.mergeability == "conflicting"
        let review = MobilePR.review(decision: item.reviewDecision, requested: item.viewerReviewRequested)
        let checks = MobilePR.checks(item.checksState)
        HStack(alignment: .top, spacing: 12) {
            MobilePRGlyph(status: status)
                .overlay(alignment: .bottomTrailing) {
                    if conflict {
                        Image(systemName: "exclamationmark.triangle.fill").glyphFont(9).foregroundStyle(MStyle.danger)
                            .background(Circle().fill(MStyle.screen).frame(width: 13, height: 13)).offset(x: 4, y: 4)
                    }
                }
                .modifier(MobileForgeRowGlyphTop())
            VStack(alignment: .leading, spacing: 4) {
                let age = MobilePR.relative(item.updatedAt)
                MobileForgeRowTitle(title: item.title, age: age)
                MobileForgeRowMeta(author: item.author, source: source, number: "#\(item.number)", age: age) {
                    if item.visibility == "private" { Image(systemName: "lock.fill").glyphFont(10).foregroundStyle(MStyle.muted) }
                    if let s = item.stack {
                        HStack(spacing: 3) {
                            Image(systemName: "square.3.layers.3d").glyphFont(11)
                            Text("\(s.position)/\(s.size)").textFont(11).monospacedDigit()
                        }
                        .foregroundStyle(MStyle.muted)
                    }
                    if let checks { Image(systemName: Self.checksSymbol(item.checksState)).glyphFont(13).foregroundStyle(checks.tint) }
                    if let review {
                        Image(systemName: Self.reviewSymbol(item.reviewDecision, requested: item.viewerReviewRequested))
                            .glyphFont(13).foregroundStyle(review.tint)
                    }
                    if item.additions > 0 || item.deletions > 0 { MobilePRDiffStats(additions: item.additions, deletions: item.deletions) }
                }
                if !item.labels.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(item.labels.prefix(2), id: \.name) { MobilePRLabelPill(label: $0) }
                        if item.labels.count > 2 { Text("+\(item.labels.count - 2)").textFont(11).foregroundStyle(MStyle.tertiary) }
                    }
                }
            }
            .padding(.vertical, 10)
        }
        .opacity(busy ? 0.5 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(status: status, conflict: conflict, review: review?.label, checks: checks?.spoken))
        .accessibilityHint("Double tap to open. Touch and hold for quick actions.")
        .accessibilityAddTraits(.isButton)
    }

    /// Checks are a filled circle, a review is a person: side by side, the two never look alike.
    private static func checksSymbol(_ state: String?) -> String {
        switch state {
        case "passing": "checkmark.circle.fill"
        case "failing": "xmark.circle.fill"
        default: "clock.fill"
        }
    }

    private static func reviewSymbol(_ decision: String?, requested: Bool) -> String {
        if requested { return "person.badge.clock.fill" }
        return switch decision {
        case "approved": "person.fill.checkmark"
        case "changes-requested": "person.fill.xmark"
        default: "person.fill.questionmark"
        }
    }

    private func accessibilityText(status: MobilePR.Status, conflict: Bool, review: String?, checks: String?) -> String {
        [
            "Pull request \(item.number)", item.title, status.label, item.repository,
            item.visibility == "private" ? "Private" : nil,
            conflict ? "conflicts with \(item.baseBranch)" : nil,
            "by \(item.author ?? "unknown author")",
            review, checks,
            item.stack.map { "stack \($0.position) of \($0.size)" },
            item.labels.isEmpty ? nil : item.labels.map(\.name).joined(separator: ", "),
            "\(item.additions) additions, \(item.deletions) deletions",
        ].compactMap { $0 }.joined(separator: ", ")
    }
}

/// The title of a pull request or issue row, with the age at the right end: the ages line up down the list.
struct MobileForgeRowTitle: View {
    let title: String
    let age: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).textFont(16, weight: .medium).foregroundStyle(MStyle.fg)
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            // At the accessibility sizes the title takes the whole width, the meta line has the age.
            if !typeSize.isAccessibilitySize && !age.isEmpty {
                Text(age).textFont(12).monospacedDigit().foregroundStyle(MStyle.muted).lineLimit(1).fixedSize()
            }
        }
    }
}

/// Puts the 20 pt status symbol of a row in the middle of the title's first line, at every text size.
struct MobileForgeRowGlyphTop: ViewModifier {
    @TextSize private var title: CGFloat = 16
    func body(content: Content) -> some View { content.padding(.top, 10 + max(0, (title * 1.2 - 20) / 2)) }
}

/// The meta line of a pull request or issue row: who, where and number, then the status.
struct MobileForgeRowMeta<Status: View>: View {
    let author: String?
    let source: String
    let number: String
    let age: String
    @ViewBuilder let status: () -> Status
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if Status.self == EmptyView.self {
                origin
            } else if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    origin
                    FlowRow(spacing: 6) { status() } // wraps: at these sizes the counts alone can fill a line
                }
            } else {
                // One line when everything fits whole, else the status goes under the source.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        origin
                        HStack(spacing: 6) { status() }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        origin
                        HStack(spacing: 6) { status() }.lineLimit(1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
    }

    private var origin: some View {
        HStack(spacing: 4) {
            MobilePRAvatar(login: author).padding(.trailing, 2)
            // A long repository name gives way, the number stays whole.
            Text(source).lineLimit(1).truncationMode(.middle)
            Text(typeSize.isAccessibilitySize && !age.isEmpty ? "\(number) · \(age)" : number)
                .monospacedDigit().lineLimit(1).fixedSize()
        }
        .textFont(12).foregroundStyle(MStyle.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Loading rows with the geometry of the real ones (title, meta line): the list appears without a jump.
struct MobileForgeSkeletonRows: View {
    let a11y: String
    /// Armed while the skeleton shows: the rows that replace it crossfade in place (MobileSkeletonReveal).
    let gate: MobileRevealGate

    var body: some View {
        ForEach(0..<8, id: \.self) { i in
            MobileForgeSkeletonRow(index: i)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 12))
                .listRowBackground(MStyle.screen)
                .listRowSeparatorTint(MStyle.borderSubtle)
                .accessibilityHidden(i > 0)
                .accessibilityLabel(a11y)
                .onAppear { if i == 0 { gate.skeletonShown() } }
        }
    }
}

struct MobileForgeSkeletonRow: View {
    var index = 0
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Circle().fill(MobilePR.subtleStrong).frame(width: 20, height: 20).padding(.top, 10)
            VStack(alignment: .leading, spacing: 4) {
                MobilePRSkeleton(width: index % 2 == 0 ? nil : 220, height: 14).frame(height: 21)
                MobilePRSkeleton(width: 140, height: 10).frame(height: 18)
            }
            .padding(.vertical, 10)
        }
        .redacted(reason: .placeholder)
    }
}

enum MobilePRSearchKind: String, Identifiable { case authors, labels; var id: String { rawValue } }

/// `PullRequestFilterSearchScreen` : recherche d'auteurs / de libellés.
struct MobilePRFilterSearchScreen: View {
    let kind: MobilePRSearchKind
    let authors: [String]
    let labels: [MobilePRLabel]
    @Binding var filters: MobilePRFilters
    var store: FondationStoreViewModel? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var hosted: [String] = []
    @State private var searching = false
    @State private var hostFailed = false

    var body: some View {
        let isAuthors = kind == .authors
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        let names = isAuthors ? Array(Set(authors + hosted)).sorted() : labels.map(\.name)
        let matches = names.filter { q.isEmpty || $0.lowercased().contains(q) }
        NavigationStack {
            List {
                if matches.isEmpty && searching {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 32).listRowBackground(MStyle.screen)
                } else if matches.isEmpty {
                    VStack(spacing: 6) {
                        Text(hostFailed ? "Couldn't search the host" : isAuthors ? "No matching authors" : "No matching labels").textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                        Text(hostFailed ? "The host didn't answer. Try again in a moment." : isAuthors ? "Search people by name or handle on the repositories' hosts." : "Search the labels of the repositories this list covers.")
                            .textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 40).listRowBackground(MStyle.screen)
                }
                ForEach(matches, id: \.self) { name in
                    Button {
                        if isAuthors { filters.author = name; dismiss() }
                        else if let i = filters.labels.firstIndex(where: { $0.lowercased() == name.lowercased() }) { filters.labels.remove(at: i) }
                        else { filters.labels.append(name) }
                    } label: {
                        HStack(spacing: 10) {
                            if isAuthors { MobilePRAvatar(login: name, size: 24) }
                            else if let c = MobilePR.labelColor(labels.first { $0.name == name }?.color) { Circle().fill(c).frame(width: 10, height: 10) }
                            Text(name).foregroundStyle(MStyle.fg).frame(maxWidth: .infinity, alignment: .leading)
                            if (isAuthors && filters.author == name) || (!isAuthors && filters.labels.contains { $0.lowercased() == name.lowercased() }) {
                                Image(systemName: "checkmark").foregroundStyle(MStyle.primary)
                            }
                        }
                    }
                    .listRowBackground(MStyle.screen)
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden).background(MStyle.screen)
            .navigationTitle(isAuthors ? "Filter by author" : "Filter by label")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: isAuthors ? "Search authors" : "Search labels")
            .task(id: text) {
                // Recherche sur l'hôte (débounce 250 ms), comme optionsFamily.
                guard isAuthors, let store else { return }
                let typed = String(text.trimmingCharacters(in: .whitespaces).prefix(100))
                searching = true
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                do { hosted = try await store.searchMobilePRAuthors(query: typed); hostFailed = false }
                catch { if !Task.isCancelled { hosted = []; hostFailed = true } }
                if !Task.isCancelled { searching = false }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel(isAuthors ? "Close author filter" : "Close label filter")
                }
            }
        }
    }
}

/// [threads-A] Terme du fournisseur : GitLab parle de merge request.
func mobilePRTerm(_ pr: MobilePullRequest) -> String {
    pr.host.lowercased().contains("gitlab") ? "merge request" : "pull request"
}

/// Pied des listes iOS à défilement infini (issues, pull requests) : petit indicateur pendant la
/// page suivante, « End of list » à la fin, « Couldn't load more. Retry » après un échec.
/// Visible, il demande la page suivante ; `token` change à chaque page reçue, ce qui relance la
/// demande tant que le pied reste à l'écran (filtre qui masque les nouvelles lignes).
struct MobileListFooter: View {
    enum Phase: Equatable { case loading, end, failed }
    let phase: Phase
    let noun: String
    var token = 0
    var onVisible: () -> Void = {}
    let onRetry: () -> Void

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView().controlSize(.small).accessibilityLabel("Loading more \(noun)")
            case .end:
                Text("End of list").textFont(12).foregroundStyle(MStyle.muted.opacity(0.8))
            case .failed:
                Button(action: onRetry) {
                    HStack(spacing: 4) {
                        Text("Couldn't load more.").foregroundStyle(MStyle.muted)
                        Text("Retry").foregroundStyle(MStyle.fg).underline()
                    }
                    .textFont(13)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Couldn't load more \(noun). Retry")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .task(id: "\(phase)|\(token)") { if phase == .loading { onVisible() } }
    }
}
