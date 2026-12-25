import SwiftUI
import UIKit
import FondationKit

// [ios-misc] Issues iOS : IssuesScreen.tsx (puces de filtre, états vides, Load more),
// IssueListRow.tsx (icône d'état, avatar, "<projet> #n", titre 2 lignes, étiquettes, commentaires),
// IssueRouteScreen.tsx (barre "#n" + projet, menu "Issue actions", état, auteur, étiquettes,
// assignés, Description, Linked pull requests, Linked threads, Activity, composer),
// IssueEditScreen.tsx, IssueLabelsScreen.tsx / IssueAssigneesScreen.tsx (IssueCandidatesSheet.tsx),
// IssueFilterSearchScreen.tsx. Données : /api/activity/issues et le détail `gh` du démon.

// MARK: - Modèle de filtres

struct MobileIssueFilters: Equatable, Codable {
    var state = "open"            // open | closed | all
    var involvement = "all"       // all | assigned | authored | mentioned
    var projectId: String? = nil
    var labels: [String] = []
    var assignee: String? = nil
    var sort = "updated"          // updated | created

    static let states: [(String, String)] = [("open", "Open"), ("closed", "Closed"), ("all", "All states")]
    static let involvements: [(String, String)] = [("all", "Everyone"), ("assigned", "Assigned to you"), ("authored", "Opened by you"), ("mentioned", "Mentioning you")]
    static let sorts: [(String, String)] = [("updated", "Recently updated"), ("created", "Newest")]
    static func title(_ l: [(String, String)], _ id: String) -> String { l.first { $0.0 == id }?.1 ?? id }

    var customized: Bool { self != MobileIssueFilters() }
}

/// [ios-screens] SavedViewsMenu.tsx (list issues) : vues enregistrées sur l'appareil.
/// Réglage de test FONDATION_SAVED_VIEWS_FAIL : l'écriture échoue (alertes « Could not save issue views »,
/// « Could not apply issue view »).
struct MobileIssueSavedView: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name: String
    var filters: MobileIssueFilters

    private static let key = "mobile.issue.savedViews"
    private static let filtersKey = "mobile.issue.filters"
    static var failing: Bool { UserDefaults.standard.bool(forKey: "FONDATION_SAVED_VIEWS_FAIL") }
    static func load() -> [MobileIssueSavedView] {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([MobileIssueSavedView].self, from: $0) } ?? []
    }
    static func save(_ views: [MobileIssueSavedView]) -> Bool {
        guard !failing, let data = try? JSONEncoder().encode(views) else { return false }
        UserDefaults.standard.set(data, forKey: key)
        return true
    }
    /// Filtres actifs gardés sur l'appareil.
    static func saveFilters(_ f: MobileIssueFilters) -> Bool {
        guard !failing, let data = try? JSONEncoder().encode(f) else { return false }
        UserDefaults.standard.set(data, forKey: filtersKey)
        return true
    }
}

enum MobileIssueStatus {
    /// issuePresentation.tsx : ouverte verte "git.issue", terminée violette "checkmark.circle", autre fermeture grise.
    static func icon(_ state: String, reason: String? = nil) -> (String, Color, String) {
        if state.lowercased() == "open" { return ("smallcircle.filled.circle", MStyle.emerald, "Open") }
        if let r = reason?.lowercased(), r != "completed", !r.isEmpty { return ("slash.circle", MStyle.muted, "Closed") }
        return ("checkmark.circle", FStyle.hex(0xA684FF), "Closed")
    }
}

enum MobileIssueTime {
    static func date(_ iso: String) -> Date? {
        let f = ISO8601DateFormatter()
        if let d = f.date(from: iso) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: iso)
    }
    static func relative(_ iso: String) -> String {
        guard let d = date(iso) else { return "" }
        return FStyle.relative(Int64(d.timeIntervalSince1970 * 1000))
    }
}

struct MobileIssueAvatar: View {
    let login: String?
    var size: CGFloat = 16
    var body: some View {
        let l = login ?? "?"
        Text(String(l.prefix(1)).uppercased())
            .glyphFont(size * 0.55, weight: .bold).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(FStyle.hex(0x3B3B3B)))
            .accessibilityHidden(true)
    }
}

struct MobileIssueLabelPill: View {
    let name: String
    var color: String = ""
    var body: some View {
        let c = UInt32(color, radix: 16).map { FStyle.hex($0) }
        // [ui-mode] FPill chrome (FondationUI), the label color stays as a dot.
        HStack(spacing: 6) {
            if let c { Circle().fill(c).frame(width: 6, height: 6) }
            Text(name).textFont(12).lineLimit(1)
        }
        .fPillChrome(tone: .neutral)
    }
}

// MARK: - Liste (contenu de l'onglet partagé PRs / Issues)

struct MobileIssuesListContent: View {
    @Bindable var store: FondationStoreViewModel
    let query: String
    @State private var filters = MobileIssueFilters()
    @State private var reveal = MobileRevealGate() // skeleton to rows, in place (MobileSkeletonReveal.swift)
    @State private var savedViews = MobileIssueSavedView.load()
    @State private var selectedViewId: String?
    @State private var viewNamePrompt: (rename: MobileIssueSavedView?, name: String)?
    @State private var viewAlert: MobilePRAlert?
    @State private var items: [AggregatedIssue] = []
    @State private var viewer: String?
    @State private var errors: [ActivitySourceError] = []
    @State private var loadError: String?
    @State private var loading = true
    @State private var limit = 50
    @State private var hasMore = false
    @State private var filterSearch: String?   // "labels" | "assignee"
    @State private var addingComputer = false
    @State private var trackerReadable = true
    @State private var loadingMore = false
    @State private var moreFailure: String?
    @State private var loadedState: String?
    /// Lecture de la page suivante ; annulée par un changement d'état.
    @State private var moreTask: Task<Void, Never>?

    private var projects: [Project] { store.shell?.projects ?? [] }

    private var shown: [AggregatedIssue] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var seen = Set<String>()
        var out = items.filter { i in
            guard seen.insert(i.id).inserted else { return false }
            if let p = filters.projectId, i.projectId != p { return false }
            // Le serveur peut ignorer --state : filtre aussi côté client.
            if filters.state != "all" && i.issue.state.lowercased() != filters.state { return false }
            if !filters.labels.isEmpty && !filters.labels.allSatisfy({ l in i.issue.labels.contains { $0.lowercased() == l.lowercased() } }) { return false }
            if let a = filters.assignee, !i.assignees.contains(where: { $0.lowercased() == a.lowercased() }) { return false }
            switch filters.involvement {
            case "assigned": if viewer == nil || !i.assignees.contains(viewer!) { return false }
            case "authored": if viewer == nil || i.issue.author != viewer { return false }
            case "mentioned": if !i.mentionsViewer { return false }
            default: break
            }
            if !q.isEmpty && !(i.issue.title.lowercased().contains(q) || "#\(i.issue.number)".contains(q)) { return false }
            return true
        }
        out.sort { a, b in
            filters.sort == "created" ? a.issue.number > b.issue.number : a.issue.updatedAt > b.issue.updatedAt
        }
        return out
    }

    private var selectedView: MobileIssueSavedView? { savedViews.first { $0.id == selectedViewId } }

    private func apply(_ v: MobileIssueSavedView) {
        guard MobileIssueSavedView.saveFilters(v.filters) else {
            viewAlert = MobilePRAlert(title: "Could not apply issue view", message: "The device could not save your filters. Try again.")
            return
        }
        filters = v.filters
        selectedViewId = v.id
    }

    @discardableResult
    private func persist(_ transform: ([MobileIssueSavedView]) -> [MobileIssueSavedView]) -> Bool {
        let next = transform(savedViews)
        guard MobileIssueSavedView.save(next) else {
            viewAlert = MobilePRAlert(title: "Could not save issue views", message: "The device could not save your views. Try again.")
            return false
        }
        savedViews = next
        return true
    }

    var body: some View {
        issuesBody
            .mobilePRAlert($viewAlert)
            .alert(viewNamePrompt?.rename == nil ? "Save issue view" : "Rename issue view",
                   isPresented: Binding(get: { viewNamePrompt != nil }, set: { if !$0 { viewNamePrompt = nil } })) {
                TextField("Name", text: Binding(get: { viewNamePrompt?.name ?? "" }, set: { viewNamePrompt?.name = $0 }))
                Button("Cancel", role: .cancel) { viewNamePrompt = nil }
                Button("Save") {
                    guard let p = viewNamePrompt else { return }
                    let name = p.name.trimmingCharacters(in: .whitespaces)
                    viewNamePrompt = nil
                    // Nom vide, trop long ou déjà pris (casse ignorée).
                    let taken = savedViews.contains { $0.id != p.rename?.id && $0.name.lowercased() == name.lowercased() }
                    let problem: String? = name.isEmpty ? "Enter a name for this view."
                        : name.count > 80 ? "Use 80 characters or fewer."
                        : taken ? "A view with this name already exists." : nil
                    if let problem { viewAlert = MobilePRAlert(title: "Could not save view", message: problem); return }
                    if let r = p.rename {
                        persist { $0.map { $0.id == r.id ? MobileIssueSavedView(id: r.id, name: name, filters: $0.filters) : $0 } }
                    } else {
                        let v = MobileIssueSavedView(name: name, filters: filters)
                        if persist({ $0 + [v] }) { selectedViewId = v.id }
                    }
                }
            }
    }

    private var issuesBody: some View {
        let rows = shown
        // Pastilles en tête du contenu défilant (pas au-dessus dans un VStack) : sous l'en-tête
        // transparent, la ScrollView seule reçoit l'inset de la barre, la liste suit sans vide.
        return VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    chips
                    ForEach(notices, id: \.self) { n in
                        Text(n).textFont(14).foregroundStyle(MStyle.muted).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 6)
                    }
                    // [perf] Erreurs par projet repliées en une ligne ; projets sans remote ignorés.
                    MobileListErrorsSummary(errors: MobileListErrorsSummary.visible(errors.map { ($0.projectName, $0.message) }))
                        .padding(.horizontal, 16)
                    if rows.isEmpty {
                        emptyState
                    } else {
                        // Les 8 dernières lignes demandent la page suivante en apparaissant.
                        let prefetchIds = Set(rows.suffix(8).map(\.id))
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, i in
                            MobileScreensDetailLink(value: MobileIssueRoute.issue(i)) { MobileIssueRow(item: i).mobileZoomSource(.issue(i.id), background: MStyle.screen) } // [ios-screens] iPad : détail ; [motion] zoom
                                .mobileSkeletonReveal(index: index, gate: reveal) { MobileForgeSkeletonRow(index: index).padding(.horizontal, 16) }
                                .buttonStyle(.plain)
                                .onAppear { if prefetchIds.contains(i.id) { loadMore() } }
                        }
                        // Défilement infini : pied discret (spinner, End of list, Retry), sans bouton.
                        MobileListFooter(phase: moreFailure != nil ? .failed : (loadingMore || hasMore) ? .loading : .end,
                                         noun: "issues", token: items.count, onVisible: loadMore,
                                         onRetry: { moreFailure = nil; loadMore() })
                    }
                }
            }
            .refreshable { await load(fresh: true) }
        }
        .navigationDestination(for: MobileIssueRoute.self) { r in
            switch r {
            case .issue(let i): MobileIssueDetailScreen(store: store, item: i).modifier(MobileHidesDock()).mobileZoomDestination(.issue(i.id)) // [motion]
            }
        }
        .sheet(item: Binding(get: { filterSearch.map { MobileIssueFilterKind(id: $0) } }, set: { filterSearch = $0?.id })) { kind in
            MobileIssueFilterSearchScreen(kind: kind.id, items: items, selectedLabels: $filters.labels, selectedAssignee: $filters.assignee)
        }
        .sheet(isPresented: $addingComputer) { MobileAddEnvironmentSheet(store: store) }
        // Again when the Mac is back (#8), as the pull requests do; a cut leaves the list as it is.
        .task(id: "\(filters.state)|\(store.baseURL.absoluteString)|\(store.isConnected)") {
            guard store.isConnected || items.isEmpty || loadedState != filters.state else { return }
            await load()
        }
        .onChange(of: filters.state) {
            moreTask?.cancel(); moreTask = nil
            limit = 50; loadingMore = false; moreFailure = nil
        }
    }

    private var notices: [String] {
        (loadError != nil && !items.isEmpty ? [loadError!] : [])
            + (trackerReadable || items.isEmpty ? [] : ["github.com: This tracker cannot be read."]) // empty list: the empty state says it
    }

    @ViewBuilder
    private var emptyState: some View {
        if loading && items.isEmpty {
            MobileForgeSkeletonRows(a11y: "Loading issues", gate: reveal).padding(.horizontal, 16) // [perf] pas de spinner plein écran
        } else {
            emptyContent.padding(.vertical, 24).accessibilityElement(children: .contain)
        }
    }

    // [ui-mode] Shared empty state (FondationUI).
    @ViewBuilder
    private var emptyContent: some View {
        // Ne lit pas un environnement hors ligne : l'état de connexion passe avant l'erreur de lecture.
        if !store.isConnected && MobileEnvironmentStore.shared.saved.isEmpty {
            FEmptyState(String(localized: "No computer connected"), systemImage: "desktopcomputer", prominent: true,
                        action: ("Add computer", { addingComputer = true }))
        } else if !store.isConnected {
            FEmptyState("Computer offline", systemImage: "desktopcomputer",
                        message: "Issues load once \(store.presenceMachineName) is back.",
                        action: ("Reconnect", { store.retryConnectionNow() }))
        } else if let loadError {
            FEmptyState("Couldn't load issues", systemImage: "exclamationmark.triangle", message: loadError,
                        action: ("Try again", { Task { await load(fresh: true) } }))
        } else if !trackerReadable {
            FEmptyState("Issues unavailable", systemImage: "lock", message: "Sign in to the tracker on your computer.")
        } else if !query.isEmpty {
            FEmptyState("Nothing matches \u{201C}\(query)\u{201D}", systemImage: "magnifyingglass")
        } else if filters.customized {
            FEmptyState("No matching issues", systemImage: "line.3.horizontal.decrease",
                        action: ("Reset filters", { filters = MobileIssueFilters(); selectedViewId = nil }))
        } else {
            FEmptyState("You're all caught up", systemImage: "checkmark.circle", message: "No open issues.")
        }
    }

    private var chips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(savedViews) { v in
                        Button { apply(v) } label: {
                            if v.id == selectedViewId && v.filters == filters { Label(v.name, systemImage: "checkmark") } else { Text(v.name) }
                        }
                    }
                    Button("Issues Assigned to Me") { filters = MobileIssueFilters(); filters.involvement = "assigned"; selectedViewId = nil }
                    Button("Reset filters") { filters = MobileIssueFilters(); selectedViewId = nil }.disabled(!filters.customized)
                    Divider()
                    Button("Save current view…") { viewNamePrompt = (nil, filters.involvement == "assigned" ? "Issues Assigned to Me" : "") }
                    if let v = selectedView {
                        if v.filters != filters {
                            Button("Update saved view") { persist { $0.map { $0.id == v.id ? MobileIssueSavedView(id: v.id, name: v.name, filters: filters) : $0 } } }
                        }
                        Button("Rename view…") { viewNamePrompt = (v, v.name) }
                        Button("Delete view", role: .destructive) { if persist({ $0.filter { $0.id != v.id } }) { selectedViewId = nil } }
                    }
                } label: { chipLabel(selectedView.map { $0.name + ($0.filters != filters ? " *" : "") } ?? "Views", active: selectedView != nil) }
                .accessibilityLabel(selectedView.map { "Saved view, \($0.name)" } ?? "Saved views")
                menuChip(MobileIssueFilters.title(MobileIssueFilters.states, filters.state), active: filters.state != "open",
                         ax: "Filter by state", options: MobileIssueFilters.states, selected: filters.state) { filters.state = $0 }
                menuChip(MobileIssueFilters.title(MobileIssueFilters.involvements, filters.involvement), active: filters.involvement != "all",
                         ax: "Filter by involvement", options: MobileIssueFilters.involvements, selected: filters.involvement) { filters.involvement = $0 }
                menuChip(projects.first { $0.id == filters.projectId }?.name ?? "Project", active: filters.projectId != nil,
                         ax: "Filter by project", options: [("", "All projects")] + projects.map { ($0.id, $0.name) },
                         selected: filters.projectId ?? "") { filters.projectId = $0.isEmpty ? nil : $0 }
                Button { filterSearch = "labels" } label: {
                    chipLabel(filters.labels.isEmpty ? "Labels" : filters.labels.count == 1 ? filters.labels[0] : "Labels \(filters.labels.count)", active: !filters.labels.isEmpty)
                }
                .accessibilityLabel("Filter by label")
                Button { filterSearch = "assignee" } label: { chipLabel(filters.assignee ?? "Assignee", active: filters.assignee != nil) }
                    .accessibilityLabel("Filter by assignee")
                menuChip(MobileIssueFilters.title(MobileIssueFilters.sorts, filters.sort), active: filters.sort != "updated",
                         ax: "Sort issues", options: MobileIssueFilters.sorts, selected: filters.sort) { filters.sort = $0 }
            }
            // Same height on screen as the bar of the Pull requests list: the toggle does not move it.
            .padding(.horizontal, 16).padding(.top, 11).padding(.bottom, 7)
        }
        .scrollIndicators(.never)
        .fixedSize(horizontal: false, vertical: true)
        // A scroll view draws into the side safe area. A List row cuts it at the content's edge (Pull
        // requests); in a stack the chips ran under the clock strip of the iPhone Duo.
        .clipped()
    }

    private func menuChip(_ label: String, active: Bool, ax: String, options: [(String, String)], selected: String, onPick: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(options, id: \.0) { o in MSMenuCheck(title: o.1, on: o.0 == selected) { onPick(o.0) } }
        } label: { chipLabel(label, active: active) }
        .accessibilityLabel(ax)
        .accessibilityValue(label)
    }

    private func chipLabel(_ title: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            Text(title).textFont(14)
            Image(systemName: "chevron.down").glyphFont(10, weight: .semibold)
        }
        .foregroundStyle(active ? MStyle.fg : MStyle.muted)
        .padding(.horizontal, 11).frame(minHeight: 30)
        .background(active ? MStyle.primary.opacity(0.22) : MStyle.groupedCard, in: Capsule())
        // A 44 pt touch target around the 30 pt capsule, laid out at 30 pt (MobilePRListContent.chip).
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .padding(.vertical, -7)
    }

    /// [perf] Même chemin que la liste PR : disque, cache du daemon, deuxième passe `fresh` si
    /// la réponse est périmée. Une tâche annulée (changement d'état) n'écrit rien.
    private func load(fresh: Bool = false) async {
        let state = filters.state
        // Pages déjà déroulées pendant la session : même nombre de lignes, revalidé à cette limite.
        if loadedState != state,
           let s = ActivityListSession.recall(AggregatedList<AggregatedIssue>.self,
                                              key: store.activitySessionKey("mobile-issues", state: state), beyond: limit) {
            apply(s.value, limit: s.limit)
            limit = s.limit
            loadedState = state
        }
        let want = limit
        if loadedState != state {
            if let saved = store.cachedMobileIssues(state: state, limit: want) { apply(saved, limit: want) }
            else { items = []; errors = [] }
            loadedState = state
        }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            var (list, meta) = try await store.fetchAllIssuesCached(state: state, limit: want, fresh: fresh)
            guard !Task.isCancelled else { return }
            apply(list, limit: want)
            if meta?.isStale == true && !fresh {
                (list, _) = try await store.fetchAllIssuesCached(state: state, limit: want, fresh: true)
                guard !Task.isCancelled else { return }
                apply(list, limit: want)
            }
        } catch {
            guard !mobileIsCancellation(error) else { return }
            loadError = FondationErrorText.describe(error)
        }
    }

    private func apply(_ list: AggregatedList<AggregatedIssue>, limit: Int) {
        if items != list.items { items = list.items }
        viewer = list.viewer
        errors = list.errors
        trackerReadable = list.trackerReadable != false
        hasMore = list.items.count >= limit
        loadError = nil
        moreFailure = nil
    }

    /// Page suivante (une seule à la fois) : un échec garde la liste et propose Retry.
    /// Les lignes sont remplacées par la liste plus longue (mêmes identifiants, position gardée).
    private func loadMore() {
        guard hasMore, !loadingMore, moreFailure == nil, loadError == nil else { return }
        let state = filters.state, want = limit + 50
        loadingMore = true
        moreTask = Task {
            defer { if !Task.isCancelled { loadingMore = false } }
            do {
                let (list, _) = try await store.fetchAllIssuesCached(state: state, limit: want, fresh: false)
                guard !Task.isCancelled, state == filters.state else { return }
                limit = want
                apply(list, limit: want)
                ActivityListSession.remember(list, key: store.activitySessionKey("mobile-issues", state: state), limit: want)
            } catch {
                guard !Task.isCancelled, !mobileIsCancellation(error) else { return }
                moreFailure = FondationErrorText.describe(error)
            }
        }
    }
}

enum MobileIssueRoute: Hashable {
    case issue(AggregatedIssue)
    static func == (a: Self, b: Self) -> Bool { a.key == b.key }
    func hash(into h: inout Hasher) { h.combine(key) }
    private var key: String { switch self { case .issue(let i): return i.id } }
}

private struct MobileIssueFilterKind: Identifiable { let id: String }

/// Same pattern as MobilePRListRow: the title, one quiet meta line, then the labels when there are some.
struct MobileIssueRow: View, Equatable {
    let item: AggregatedIssue
    nonisolated static func == (a: Self, b: Self) -> Bool { a.item == b.item }

    var body: some View {
        let s = MobileIssueStatus.icon(item.issue.state)
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: s.0).glyphFont(16).foregroundStyle(s.1).frame(width: 20, height: 20).modifier(MobileForgeRowGlyphTop())
            VStack(alignment: .leading, spacing: 4) {
                let age = MobileIssueTime.relative(item.issue.updatedAt)
                MobileForgeRowTitle(title: item.issue.title, age: age)
                MobileForgeRowMeta(author: item.issue.author, source: item.projectName, number: "#\(item.issue.number)",
                                   age: age) { EmptyView() }
                if !item.issue.labels.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(item.issue.labels.prefix(2), id: \.self) { l in
                            Text(l).textFont(11).foregroundStyle(MStyle.muted)
                                .padding(.horizontal, 7).padding(.vertical, 2).background(MStyle.groupedCard, in: Capsule())
                        }
                        if item.issue.labels.count > 2 { Text("+\(item.issue.labels.count - 2)").textFont(11).foregroundStyle(MStyle.muted) }
                    }
                }
            }
            .padding(.vertical, 10)
            .overlay(alignment: .bottom) { Rectangle().fill(MStyle.borderSubtle).frame(height: 1) }
        }
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel([
            "Issue #\(item.issue.number)", item.issue.title, s.2, item.projectName,
            "by \(item.issue.author.isEmpty || item.issue.author == "unknown" ? "Unknown author" : item.issue.author)",
            item.issue.labels.isEmpty ? nil : item.issue.labels.joined(separator: ", "),
        ].compactMap { $0 }.joined(separator: ", "))
    }
}

// MARK: - Filtre par étiquette / personne (IssueFilterSearchScreen + IssueCandidatesSheet)

struct MobileIssueFilterSearchScreen: View {
    let kind: String
    let items: [AggregatedIssue]
    @Binding var selectedLabels: [String]
    @Binding var selectedAssignee: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let candidates = kind == "labels"
            ? Array(Set(items.flatMap { $0.issue.labels })).sorted()
            : Array(Set(items.flatMap { $0.assignees })).sorted()
        MobileIssueCandidatesSheet(
            title: kind == "labels" ? "Filter by label" : "Filter by assignee",
            people: kind != "labels", candidates: candidates.map { ($0, "") }, loadError: nil,
            selected: kind == "labels" ? Set(selectedLabels) : Set([selectedAssignee].compactMap { $0 }),
            onRetry: nil
        ) { name in
            if kind == "labels" {
                if let i = selectedLabels.firstIndex(of: name) { selectedLabels.remove(at: i) } else { selectedLabels.append(name) }
            } else {
                selectedAssignee = selectedAssignee == name ? nil : name
                dismiss()
            }
        }
    }
}

/// IssueCandidatesSheet.tsx : recherche, liste cochable, états vides et erreur de chargement.
struct MobileIssueCandidatesSheet: View {
    let title: String
    let people: Bool
    let candidates: [(String, String)]   // nom, couleur
    let loadError: String?
    let selected: Set<String>
    var note: String? = nil
    /// Faux sans droit de triage : la liste reste lisible, les choix sont désactivés.
    var allowed = true
    let onRetry: (() -> Void)?
    let onToggle: (String) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let list = candidates.filter { q.isEmpty || $0.0.lowercased().contains(q) }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let note { MSNote(note).padding(.horizontal, 16).padding(.bottom, 10) }
                    if let e = loadError {
                        VStack(spacing: 8) {
                            Text(people ? "Couldn't load people" : "Couldn't load labels").textFont(17, weight: .semibold)
                            Text(e).textFont(14).foregroundStyle(MStyle.muted)
                            if let onRetry { Button("Retry", action: onRetry).buttonStyle(.bordered) }
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 40)
                    } else if candidates.isEmpty {
                        empty(people ? "Nobody can be assigned here" : "This tracker has no labels", "Add them on the tracker to use them here.")
                    } else if list.isEmpty {
                        empty(people ? "No matching people" : "No matching labels", "Try another name.")
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(list.enumerated()), id: \.element.0) { i, c in
                                if i > 0 { MSSeparator() }
                                Button { if allowed { onToggle(c.0) } } label: {
                                    HStack(spacing: 10) {
                                        if people { MobileIssueAvatar(login: c.0, size: 22) }
                                        else if let col = UInt32(c.1, radix: 16) { Circle().fill(FStyle.hex(col)).frame(width: 10, height: 10) }
                                        Text(c.0).textFont(16).foregroundStyle(MStyle.fg).frame(maxWidth: .infinity, alignment: .leading)
                                        if selected.contains(c.0) { Image(systemName: "checkmark").foregroundStyle(MStyle.primary) }
                                    }
                                    .padding(.horizontal, 16).frame(minHeight: 48).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected.contains(c.0) ? .isSelected : [])
                            }
                        }
                        .background(MStyle.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .padding(.horizontal, 16)
                        // IssueCandidatesSheet truncated : plafonds du démon (gh label list --limit 200,
                        // assignableUsers de gh repo view : 100).
                        if candidates.count >= (people ? 100 : 200) {
                            Text(people ? "More people exist than are listed here." : "More labels exist than are listed here.")
                                .textFont(12).foregroundStyle(MStyle.muted).padding(.horizontal, 20).padding(.vertical, 16)
                        }
                    }
                }
                .padding(.top, 8)
            }
            .background(MStyle.screen.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: people ? "Search people" : "Search labels")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close \(title.lowercased())")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func empty(_ t: String, _ d: String) -> some View {
        VStack(spacing: 6) {
            Text(t).textFont(17, weight: .semibold)
            Text(d).textFont(14).foregroundStyle(MStyle.muted)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 40)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Détail (IssueRouteScreen)

struct MobileIssueDetailScreen: View {
    static func authorLabel(_ author: String) -> String {
        (author.isEmpty || author == "unknown") ? "Unknown author" : author
    }

    @Bindable var store: FondationStoreViewModel
    let item: AggregatedIssue
    @State private var detail: IssueFullDetail?
    @State private var loadError: String?
    @State private var mutationError: String?
    @State private var comment = ""
    @State private var posting = false
    @State private var edit: String?          // "title" | "body"
    @State private var candidates: String?    // "labels" | "assignees"
    @State private var repoLabels: [ForgeLabel] = []
    @State private var labelsError: String?
    @State private var linkedPRs: [AggregatedPullRequest] = []
    @State private var copied = false
    @State private var audience = "internal"   // emptyCommentDraft
    @State private var people: [ForgePerson] = []
    @State private var peopleError: String?
    @State private var linkedIssueThreadIds: Set<String> = []
    @State private var olderComments: [ForgeComment] = []
    @State private var olderLeft: UInt64 = 0
    @State private var loadingOlder = false
    @State private var olderError: String?

    private var projectName: String { item.projectName }

    private var linkedThreads: [ThreadSummary] {
        let all = (store.shell?.activeThreads ?? []) + store.settledThreads
        // Liens explicites (/api/thread-links?kind=issue, issueEnvironment.linkedThreads), puis titre "#n ".
        return all.filter { linkedIssueThreadIds.contains($0.id) || ($0.projectId == item.projectId && $0.title.hasPrefix("#\(item.issue.number) ")) }
    }

    var body: some View {
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        sheets(chrome(scrollContent))
    }

    private var scrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let d = detail {
                    loadedContent(d)
                } else if let loadError {
                    VStack(spacing: 8) {
                        Text("Couldn't load this issue").textFont(18, weight: .bold)
                        Text(loadError).textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 48)
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 48).accessibilityLabel("Loading issue")
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
        }
    }

    @ViewBuilder private func loadedContent(_ d: IssueFullDetail) -> some View {
        identity(d)
        if let e = mutationError ?? olderError {
            Text(e).textFont(14).foregroundStyle(MStyle.danger).textSelection(.enabled)
        }
        descriptionSection(d)
        if !linkedPRs.isEmpty {
            linkedPRsSection
        }
        if !linkedThreads.isEmpty {
            linkedThreadsSection
        }
        // [ios-misc] WorkflowRunsAbout : runs dont cette issue est le sujet ; cachée sans run.
        VStack(alignment: .leading, spacing: 0) {
            MobileWorkflowRunsAbout(store: store, subject: "issue:\(item.issue.number)")
            activitySection(d)
        }
    }

    private func descriptionText(_ d: IssueFullDetail) -> AttributedString {
        if d.body.isEmpty { return AttributedString(" ") }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: d.body, options: options)) ?? AttributedString(d.body)
    }

    private func descriptionSection(_ d: IssueFullDetail) -> some View {
        let text: AttributedString = descriptionText(d)
        return section("Description") {
            Text(text)
                .textFont(15).foregroundStyle(MStyle.fg).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14).background(MStyle.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var linkedPRsSection: some View {
        section("Linked pull requests") {
            ForEach(linkedPRs) { p in linkedPRRow(p) }
        }
    }

    private func linkedPRRow(_ p: AggregatedPullRequest) -> some View {
        // [w4] « · closes » quand la PR ferme l'issue (mot-clé de fermeture devant #N).
        let closes = W4IssueLinks.closes(title: p.pr.title, number: item.issue.number)
        let label: String = "\(p.pr.state.capitalized) pull request \(p.pr.number), \(p.pr.title)" + (closes ? ", \(W4IssueLinks.closesWord)" : "")
        return HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.pull").foregroundStyle(MStyle.emerald)
            Text(p.pr.title).textFont(14).lineLimit(1)
            Spacer()
            Text(closes ? "#\(p.pr.number) · \(W4IssueLinks.closesWord)" : "#\(p.pr.number)").textFont(13).foregroundStyle(MStyle.muted)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private var linkedThreadsSection: some View {
        section("Linked chats") {
            ForEach(linkedThreads) { t in linkedThreadRow(t) }
        }
    }

    private func linkedThreadRow(_ t: ThreadSummary) -> some View {
        let title: String = t.title.isEmpty ? "Untitled chat" : t.title
        let icon: String = t.settledAtMs != nil ? "archivebox" : "text.bubble"
        return Button { NotificationCenter.default.post(name: .mobileOpenThreadFromIssue, object: t.id) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(MStyle.muted)
                Text(title).textFont(14).lineLimit(1)
                if t.settledAtMs != nil { Text("Archived chat").textFont(12).foregroundStyle(MStyle.muted) }
                Spacer()
                Image(systemName: "chevron.right").glyphFont(11).foregroundStyle(MStyle.muted)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open chat \(title)")
    }

    private func activityTitle(_ total: Int) -> String {
        if total == 0 { return "Activity" }
        let noun: String = total == 1 ? "comment" : "comments"
        return "Activity · \(total) \(noun)"
    }

    private func activitySection(_ d: IssueFullDetail) -> some View {
        let total: Int = d.comments.count + olderComments.count + Int(olderLeft)
        let all: [ForgeComment] = olderComments + d.comments
        return section(activityTitle(total)) {
            if olderLeft > 0 {
                Button(loadingOlder ? "Loading…" : "Load older comments") { Task { await loadOlder() } }
                    .buttonStyle(.bordered).disabled(loadingOlder)
            }
            if d.commentsUnavailable == true {
                Text("Comments could not be loaded.").textFont(14).foregroundStyle(MStyle.muted)
            } else if d.comments.isEmpty && olderComments.isEmpty {
                Text("Nothing has happened here yet.").textFont(14).foregroundStyle(MStyle.muted)
            }
            ForEach(all) { c in commentRow(c) }
        }
    }

    private func commentRow(_ c: ForgeComment) -> some View {
        let isInternal: Bool = c.isInternal == true
        let fill: Color = isInternal ? MStyle.warning.opacity(0.1) : MStyle.card
        let stroke: Color = isInternal ? MStyle.warning.opacity(0.4) : Color.clear
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                MobileIssueAvatar(login: c.author, size: 18)
                Text(Self.authorLabel(c.author)).textFont(12, weight: .medium)
                Spacer()
                if isInternal {
                    Text("Internal note").textFont(11, weight: .medium).foregroundStyle(MStyle.warning)
                }
                Text(MobileIssueTime.relative(c.createdAt)).textFont(11).foregroundStyle(MStyle.muted)
            }
            Text(c.body).textFont(15).textSelection(.enabled)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(fill, in: shape)
        .overlay(shape.stroke(stroke))
    }

    private func chrome<V: View>(_ content: V) -> some View {
        content
            .background(MStyle.screen.ignoresSafeArea())
            .refreshable { await load() }
            .safeAreaInset(edge: .bottom) { bottomInset }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { principalTitle }
                ToolbarItem(placement: .topBarTrailing) { actionsMenu }
            }
    }

    @ViewBuilder private var bottomInset: some View {
        if let d = detail {
            if d.viewerCanComment == false {
                // IssueCommentComposer `blocked` : la raison remplace l'éditeur.
                Text("You cannot comment here.").textFont(14).foregroundStyle(MStyle.muted)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .mobileGlassCapsule().padding(.horizontal, 12).padding(.bottom, 6)
            } else { composer }
        }
    }

    private var principalTitle: some View {
        let subtitle: String = store.isConnected ? projectName : "\(projectName) · Offline"
        return VStack(spacing: 0) {
            Text("#\(item.issue.number)").textFont(16, weight: .semibold)
            Text(subtitle).textFont(12).foregroundStyle(MStyle.muted)
        }
        .accessibilityElement(children: .combine)
    }

    private var editItem: Binding<MobileIssueFilterKindBox?> {
        Binding(get: { edit.map { MobileIssueFilterKindBox(id: $0) } }, set: { edit = $0?.id })
    }
    private var candidatesItem: Binding<MobileIssueFilterKindBox?> {
        Binding(get: { candidates.map { MobileIssueFilterKindBox(id: $0) } }, set: { candidates = $0?.id })
    }

    private func editSheet(_ field: String) -> some View {
        let initial: String = field == "title" ? (detail?.title ?? "") : (detail?.body ?? "")
        return MobileIssueEditScreen(field: field, initial: initial, allowed: detail?.viewerCanTriage != false) { text in
            try await perform(field == "title" ? .issueEditTitle(text) : .issueEditBody(text))
        }
    }

    private func sheets<V: View>(_ content: V) -> some View {
        content
            .sheet(item: editItem) { f in editSheet(f.id) }
            .sheet(item: candidatesItem) { k in candidatesSheet(k.id) }
            .task { await load() }
    }

    private var actionsMenu: some View {
        Menu {
            Button { edit = "title" } label: { Label("Edit title", systemImage: "pencil") }
            Button { edit = "body" } label: { Label("Edit description", systemImage: "doc.text") }
            if let url = detail?.url ?? Optional(item.issue.url), let u = URL(string: url) {
                Link(destination: u) { Label("Open on the tracker", systemImage: "arrow.up.right") }
                Button { UIPasteboard.general.string = url; copied = true } label: { Label("Copy link", systemImage: "link") }
                ShareLink(item: u) { Label("Share…", systemImage: "square.and.arrow.up") }
            }
        } label: { Image(systemName: "ellipsis") }
        .accessibilityLabel("Issue actions")
    }

    private func identity(_ d: IssueFullDetail) -> some View {
        let s = MobileIssueStatus.icon(d.state, reason: d.stateReason)
        return VStack(alignment: .leading, spacing: 12) {
            Menu {
                if d.isOpen {
                    Button("Closed") { Task { try? await perform(.issueClose(reason: "completed")) } }
                    Button("Not planned") { Task { try? await perform(.issueClose(reason: "not planned")) } }
                } else {
                    Button("Open") { Task { try? await perform(.issueReopen) } }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: s.0).glyphFont(13).foregroundStyle(s.1)
                    Text(d.isOpen ? "Open" : "Closed").textFont(12, weight: .medium).foregroundStyle(s.1)
                    Image(systemName: "chevron.down").glyphFont(9).foregroundStyle(MStyle.muted)
                }
                .frame(minHeight: 32)
            }
            .accessibilityLabel("Issue state, \(d.isOpen ? "Open" : "Closed")")
            Text(d.title).textFont(20, weight: .bold).textSelection(.enabled)
            HStack(spacing: 8) {
                MobileIssueAvatar(login: d.author, size: 20)
                Text(d.author.isEmpty || d.author == "unknown" ? "Unknown author" : d.author).textFont(12, weight: .medium).lineLimit(1)
                Spacer()
                // « Closed … ago » quand closedAt existe, sinon « Opened … ago ».
                Text(d.closedAt.map { "Closed \(MobileIssueTime.relative($0)) ago" } ?? "Opened \(MobileIssueTime.relative(d.createdAt)) ago")
                    .textFont(11).foregroundStyle(MStyle.muted)
            }
            FlowRow(spacing: 8) {
                ForEach(d.labels) { l in MobileIssueLabelPill(name: l.name, color: l.color) }
                Button { candidates = "labels" } label: {
                    Label(d.labels.isEmpty ? "Add labels" : "Edit", systemImage: "tag").textFont(12)
                        .padding(.horizontal, 10).padding(.vertical, 4).background(MStyle.groupedCard, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit labels")
            }
            HStack(spacing: 8) {
                Text("Assignees").textFont(12).foregroundStyle(MStyle.muted)
                if d.assignees.isEmpty { Text("none").textFont(12).foregroundStyle(MStyle.muted) }
                ForEach(d.assignees, id: \.self) { a in
                    HStack(spacing: 6) { MobileIssueAvatar(login: a, size: 18); Text(a).textFont(12, weight: .medium) }
                }
                Button { candidates = "assignees" } label: {
                    Label(d.assignees.isEmpty ? "Assign" : "Edit", systemImage: "person.badge.plus").textFont(12)
                        .padding(.horizontal, 10).padding(.vertical, 4).background(MStyle.groupedCard, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit assignees")
            }
        }
    }

    @ViewBuilder
    private func candidatesSheet(_ kind: String) -> some View {
        if kind == "labels" {
            MobileIssueCandidatesSheet(title: "Labels", people: false, candidates: repoLabels.map { ($0.name, $0.color) }, loadError: labelsError,
                                       selected: Set(detail?.labels.map(\.name) ?? []),
                                       note: detail?.viewerCanTriage == false ? "Changing labels needs triage access on this tracker." : nil,
                                       allowed: detail?.viewerCanTriage != false,
                                       onRetry: { Task { await loadLabels() } }) { name in
                let has = detail?.labels.contains { $0.name == name } ?? false
                Task { try? await perform(.issueEditLabels(add: has ? [] : [name], remove: has ? [name] : [])) }
            }
            .task { await loadLabels() }
        } else {
            // [ios-screens] Candidats lus sur le dépôt (gh repo view assignableUsers), comme issueEnvironment.candidates.
            MobileIssueCandidatesSheet(title: "Assignees", people: true, candidates: people.map { ($0.login, "") }, loadError: peopleError,
                                       selected: Set(detail?.assignees ?? []),
                                       note: detail?.viewerCanTriage == false ? "Changing assignees needs triage access on this tracker." : nil,
                                       allowed: detail?.viewerCanTriage != false, onRetry: { Task { await loadPeople() } }) { name in
                let has = detail?.assignees.contains(name) ?? false
                Task { try? await perform(.issueEditAssignees(add: has ? [] : [name], remove: has ? [name] : [])) }
            }
            .task { await loadPeople() }
        }
    }

    /// Avec des audiences, l'éditeur a sa ligne et le menu "Comment audience".
    private var audiences: Bool {
        let a = detail?.commentAudiences ?? []
        return a.contains("internal") && a.contains("public")
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
            TextField("Leave a comment", text: $comment, axis: .vertical)
                .lineLimit(audiences ? 2...5 : 1...5).textFont(16)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .accessibilityLabel("Leave a comment")
            if audiences {
                Menu {
                    Picker("Comment audience", selection: $audience) {
                        Text("Internal note").tag("internal")
                        Text("Reply to customer").tag("public")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(audience == "internal" ? "Internal note" : "Reply to customer")
                        Image(systemName: "chevron.up.chevron.down").glyphFont(10)
                    }
                    .textFont(13, weight: .medium).foregroundStyle(audience == "internal" ? MStyle.warning : MStyle.fg)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(MStyle.overlay.opacity(0.08), in: Capsule())
                }
                .accessibilityLabel("Comment audience")
                .accessibilityValue(audience == "internal" ? "Internal note" : "Reply to customer")
                .disabled(posting)
                .padding(.leading, 10).padding(.bottom, 6)
            }
            }
            Button { submit() } label: {
                Group {
                    if posting { ProgressView() } else { Image(systemName: "arrow.up").glyphFont(15, weight: .bold) }
                }
                .frame(width: 34, height: 34)
                .foregroundStyle(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .white : MStyle.onPrimary)
                .background(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? MStyle.mutedDecor.opacity(0.4) : MStyle.primary, in: Circle())
            }
            .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || posting)
            .accessibilityLabel(posting ? "Posting comment" : "Post comment")
            .padding(6)
        }
        .mobileGlassCapsule()
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private func submit() {
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        posting = true
        Task {
            do { try await perform(.issueComment(body: text, internal: audiences && audience == "internal")); comment = "" } catch {}
            posting = false
        }
    }

    private func perform(_ action: ForgeAction) async throws {
        do {
            let r = try await store.performForgeAction(projectId: item.projectId, number: item.issue.number, action, confirmed: true)
            if !r.ok { mutationError = r.output.isEmpty ? "The tracker refused it." : r.output; throw CancellationError() }
            mutationError = nil
            await load()
        } catch let e as ActivityAPIError {
            mutationError = e.message
            throw e
        }
    }

    private func load() async {
        do {
            let d = try await store.fetchIssueDetail(projectId: item.projectId, number: item.issue.number)
            detail = d
            olderComments = []
            olderLeft = d.olderComments ?? 0
            olderError = nil
            loadError = nil
        } catch {
            loadError = FondationErrorText.describe(error)
        }
        await loadIssueLinks()
        if let prs = try? await store.fetchAllPullRequests(state: "all", limit: 50) {
            linkedPRs = prs.items.filter { $0.projectId == item.projectId && $0.pr.title.contains("#\(item.issue.number)") }
        }
    }

    private struct IssueLink: Decodable { let thread_id: String; let url: String; let number: UInt64? }

    private func loadIssueLinks() async {
        var comps = URLComponents(url: store.baseURL.appendingPathComponent("api/thread-links"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "kind", value: "issue")]
        guard let url = comps?.url, let (data, resp) = try? await DaemonClient.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let links = try? JSONDecoder().decode([IssueLink].self, from: data) else { return }
        let projectThreads = Set(((store.shell?.activeThreads ?? []) + store.settledThreads).filter { $0.projectId == item.projectId }.map(\.id))
        if links.contains(where: { l in !projectThreads.contains(l.thread_id) }) && store.settledThreads.isEmpty {
            await store.refreshSettledThreads()
        }
        let ids = links.filter { l in
            l.url == item.issue.url || (l.number == item.issue.number && projectThreads.contains(l.thread_id))
        }.map(\.thread_id)
        linkedIssueThreadIds = Set(ids)
    }

    private func loadOlder() async {
        guard !loadingOlder, let d = detail else { return }
        loadingOlder = true
        olderError = nil
        defer { loadingOlder = false }
        do {
            let page = try await store.fetchOlderIssueComments(projectId: item.projectId, number: item.issue.number,
                                                              before: d.comments.count + olderComments.count)
            olderComments = page.comments + olderComments
            olderLeft = page.older
        } catch {
            olderError = "Older comments could not be read."
        }
    }

    private func loadPeople() async {
        do { people = try await store.fetchAssignableUsers(projectId: item.projectId); peopleError = nil }
        catch { peopleError = FondationErrorText.describe(error) }
    }

    private func loadLabels() async {
        do { repoLabels = try await store.fetchRepoLabels(projectId: item.projectId); labelsError = nil }
        catch { labelsError = FondationErrorText.describe(error) }
    }

    private func section<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).textFont(13, weight: .semibold).foregroundStyle(MStyle.muted).accessibilityAddTraits(.isHeader)
            content()
        }
    }
}

private struct MobileIssueFilterKindBox: Identifiable { let id: String }

extension Notification.Name {
    static let mobileOpenThreadFromIssue = Notification.Name("fondation.mobile.openThreadFromIssue")
}

/// Rangée qui passe à la ligne (étiquettes de l'issue).
struct FlowRow: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > w { x = 0; y += line + spacing; line = 0 }
            x += sz.width + spacing; line = max(line, sz.height); maxX = max(maxX, x)
        }
        return CGSize(width: min(maxX, w), height: y + line)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += sz.width + spacing; line = max(line, sz.height)
        }
    }
}

// MARK: - Édition (IssueEditScreen)

struct MobileIssueEditScreen: View {
    let field: String
    let initial: String
    /// Faux sans droit d'édition : Save désactivé, raison affichée.
    var allowed = true
    let onSave: (String) async throws -> Void
    @State private var text = ""
    @State private var saving = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                if field == "title" {
                    TextField("Issue title", text: $text, axis: .vertical)
                        .textFont(17).padding(14)
                        .background(MStyle.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .accessibilityLabel("Issue title")
                } else {
                    ZStack(alignment: .topLeading) {
                        if text.isEmpty { Text("Write in Markdown…").foregroundStyle(MStyle.muted).padding(.horizontal, 18).padding(.vertical, 22) }
                        TextEditor(text: $text).scrollContentBackground(.hidden).padding(10)
                            .accessibilityLabel("Issue description")
                    }
                    .background(MStyle.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                if !allowed { Text("You can't edit this issue.").textFont(12).foregroundStyle(MStyle.muted) }
                if let error { Text(error).textFont(14).foregroundStyle(MStyle.danger).textSelection(.enabled) }
                Spacer()
            }
            .padding(16)
            .background(MStyle.screen.ignoresSafeArea())
            .sheetTitle(field == "title" ? "Edit title" : "Edit description")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        saving = true
                        Task {
                            do { try await onSave(text); dismiss() } catch { self.error = (error as? ActivityAPIError)?.message ?? FondationErrorText.describe(error) }
                            saving = false
                        }
                    }
                    .disabled(!allowed || saving || text == initial || (field == "title" && text.trimmingCharacters(in: .whitespaces).isEmpty))
                }
            }
        }
        .onAppear { text = initial }
    }
}
