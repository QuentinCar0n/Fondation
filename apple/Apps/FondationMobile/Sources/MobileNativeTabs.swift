import FondationKit
import SwiftUI
import UIKit

// Onglets Pull requests, Usage et Settings, et écran "Choose project" de la coque native.

// MARK: - Choose project (NewTaskRouteScreen)

struct MobileChooseProjectScreen: View {
    @Bindable var store: FondationStoreViewModel
    let onChoose: (String?) -> Void
    @State private var query = ""
    @State private var addingProject = false
    @State private var share = MobileThreadB1ShareInbox.shared // [threads-B1] partage entrant
    @State private var b1Failure: MobileThreadB1Failure?
    @State private var startingScratch = false

    /// [threads-B1] « No project » passe par le projet intégré du démon.
    private func startScratch() {
        guard !startingScratch else { return }
        startingScratch = true
        Task {
            switch await MobileThreadB1Projects.startWithoutProject(store: store) {
            case .success(let pid): choose(pid)
            case .failure(let f): b1Failure = f
            }
            startingScratch = false
        }
    }

    /// [threads-B1] Le partage entrant est réservé au projet choisi.
    private func choose(_ pid: String?) {
        if let pid, !share.reserve(projectId: pid) {
            if let f = share.failure { b1Failure = .init(title: f.title, message: f.message); share.failure = nil }
            return
        }
        onChoose(pid)
    }

    var body: some View {
        // [threads-B1] Le projet intégré « No project » n'est pas listé.
        let listed = MobileProjectOrder.byActivity(store.shell, settled: store.settledThreads).filter { $0.id != MobileThreadB1Projects.noProjectId }
        let projects = listed.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.rootPath.localizedCaseInsensitiveContains(query)
        }
        ScrollView {
            VStack(spacing: 16) {
                // Un shell en cache (périmé) ou une connexion en cours ne prouve pas l'absence de projets :
                // « No projects found » n'apparaît que sur une réponse fraîche du démon sans aucun projet.
                if store.shell == nil || (listed.isEmpty && (store.shellIsStale || !store.isConnected)) {
                    VStack(spacing: 8) {
                        ProgressView().padding(.bottom, 4)
                        Text("Loading environments").font(.scaled(18, weight: .bold)).foregroundStyle(MStyle.fg)
                        Text("Checking saved environments on this device.")
                            .font(.scaled(14)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    }
                    .padding(.vertical, 28).padding(.horizontal, 24)
                    .frame(maxWidth: .infinity)
                    .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                } else if listed.isEmpty { // [threads-B1] deriveProjectEmptyState
                    MobileThreadB1NoProjectsCard(canStartScratch: share.current == nil && store.isConnected,
                                                 onAdd: { MobileScreens.push(.addProject) }, onScratch: startScratch)
                } else {
                    if share.current == nil {
                        group {
                            projectRow(title: "No project", subtitle: "Start a task without a project", icon: AnyView(
                                Image(systemName: "text.bubble").font(.scaled(18)).foregroundStyle(MStyle.muted))) { startScratch() }
                                .mobileZoomSource(.project(MobileThreadB1Projects.noProjectId), background: MStyle.groupedCard) // [motion]
                        }
                    }
                    if projects.isEmpty {
                        MobileThreadB1NoMatchingProjects()
                    } else {
                        group {
                            ForEach(Array(projects.enumerated()), id: \.element.id) { i, p in
                                projectRow(title: p.name, subtitle: p.rootPath, icon: AnyView(MobileScreensProjectIcon(projectId: p.id, name: p.name, size: 20))) {
                                    choose(p.id)
                                }
                                .mobileZoomSource(.project(p.id), background: MStyle.groupedCard) // [motion] la ligne s'agrandit en nouveau fil
                                .overlay(alignment: .top) { if i > 0 { Rectangle().fill(MStyle.borderSubtle).frame(height: 1) } }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }
        .background(MStyle.screen.ignoresSafeArea())
        // Liste à jour à chaque ouverture (projets importés depuis le Mac), et tirer pour rafraîchir.
        .task { await store.refreshShell() }
        .refreshable { await store.refreshShell() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                // [threads-B1] « Start a task » + sous-titre pour un partage entrant.
                VStack(alignment: .leading, spacing: 0) {
                    Text(share.current == nil ? "Choose project" : "Start a task").font(.scaled(18, weight: .bold)).foregroundStyle(MStyle.fg)
                        .accessibilityAddTraits(.isHeader)
                    if let sub = share.current?.subtitle {
                        Text(sub).font(.scaled(12)).foregroundStyle(MStyle.muted)
                    }
                }
                .fixedSize()
            }
            .withoutGlass()
            ToolbarItem(placement: .topBarTrailing) {
                // [ios-screens] Pousse AddProject (Stack.tsx:705) au lieu d'une feuille.
                Button { MobileScreens.push(.addProject) } label: { Image(systemName: "plus").foregroundStyle(MStyle.fg) }
                    .accessibilityLabel("Add project")
            }
        }
        .sheet(isPresented: $addingProject) { MobileAddProjectSheet(store: store) }
        .alert(b1Failure?.title ?? "", isPresented: Binding(get: { b1Failure != nil }, set: { if !$0 { b1Failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(b1Failure?.message ?? "") }
        // Champ de recherche en bas d'écran (headerSearchBarOptions placé dans la barre d'outils inférieure).
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(MStyle.muted)
                TextField("Search projects", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(MStyle.fg)
                    .accessibilityLabel("Search projects")
            }
            .font(.scaled(17))
            .padding(.horizontal, 16)
            .frame(height: 48)
            .mobileGlassCapsule()
            .padding(.horizontal, 28)
            .padding(.bottom, 4)
        }
    }

    private func group<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 0, content: content)
            .background(MStyle.groupedCard)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func projectRow(title: String, subtitle: String, icon: AnyView, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                icon.frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.scaled(16, weight: .bold)).foregroundStyle(MStyle.fg).lineLimit(1)
                    Text(subtitle).font(.scaled(13)).foregroundStyle(MStyle.muted).lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.scaled(14, weight: .semibold)).foregroundStyle(MStyle.chevron)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .accessibilityLabel(title)
    }
}

// MARK: - Onglet Pull requests (pull-requests, emplacement partagé avec Issues)

struct MobilePullRequestsTab: View {
    @Bindable var store: FondationStoreViewModel
    /// Section ouverte : Pull requests par défaut (the tab's name), puis le dernier choix fait
    /// avec le toggle (`reviewSectionKey`). Réglage de test FONDATION_PR_SECTION=issues|prs : force la section.
    @State private var showIssuesStored = MobilePullRequestsTab.initialShowsIssues()
    /// Settings > Navigation tabs: "PRs" or "Issues" hidden drops that list from the toggle.
    @AppStorage("fondation.mobile.hiddenTabs") private var hiddenTabsRaw = ""
    private var sections: [String] { MobileScreensNavigationSections.enabled(hiddenTabsRaw) }
    private var prsOn: Bool { sections.contains("PRs") }
    private var issuesOn: Bool { sections.contains("Issues") }
    /// Issues when chosen and on, or when pull requests are hidden.
    private var showIssues: Bool { issuesOn && (showIssuesStored || !prsOn) }
    static let reviewSectionKey = "FondationMobile.reviewSection"
    static func initialShowsIssues() -> Bool {
        let d = UserDefaults.standard
        let v = d.string(forKey: "FONDATION_PR_SECTION") ?? d.string(forKey: reviewSectionKey)
        return v == "issues"
    }
    /// Choix de l'utilisateur avec le toggle : retenu pour la prochaine ouverture.
    private var sectionChoice: Binding<Bool> {
        Binding(get: { showIssues }, set: { v in
            showIssuesStored = v
            UserDefaults.standard.set(v ? "issues" : "prs", forKey: Self.reviewSectionKey)
        })
    }
    @State private var stateFilter = "Open"
    @State private var query = ""
    @State private var searching = false
    @State private var prPath = NavigationPath()
    /// [ios-screens] iPad : pile du détail à côté de la liste (WorkspaceEmptyDetail "Select a pull request").
    @State private var detailPath = NavigationPath()
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var router = MobilePRRouter.shared

    init(store: FondationStoreViewModel) { self.store = store }

    private var split: Bool { MobileScreensIPad.split(sizeClass) }

    private func consumePendingPR() {
        guard let pr = router.pending else { return }
        router.pending = nil
        showIssuesStored = false
        if split { detailPath.mobileScreensReplace(with: pr); return }
        prPath = NavigationPath()
        prPath.append(pr)
    }

    var body: some View {
        // [ios-screens] iPad : liste en barre latérale, page ouverte dans le détail (MobileScreensIPad.swift).
        MobileScreensIPadChatsSplit(active: split, detailPushed: !detailPath.isEmpty, sidebar: {
            listStack
                .environment(\.mobileScreensOpenDetail, MobileScreensDetailOpener { detailPath.mobileScreensReplace(with: $0) })
        }) {
            if split {
                NavigationStack(path: $detailPath) {
                    MobileScreensWorkspaceEmptyDetail(tab: showIssues ? .issues : .pullRequests)
                        .navigationTitle("")
                        .navigationDestination(for: MobilePullRequest.self) { pr in
                            MobilePRDetailScreen(store: store, summary: pr).modifier(MobileScreensSidebarToggleItem())
                        }
                        .navigationDestination(for: MobileIssueRoute.self) { r in
                            switch r {
                            case .issue(let i): MobileIssueDetailScreen(store: store, item: i).modifier(MobileScreensSidebarToggleItem())
                            }
                        }
                }
                .onChange(of: showIssues) { detailPath = NavigationPath() }
            } else {
                listStack
            }
        }
    }

    private var listStack: some View {
        NavigationStack(path: $prPath) {
            VStack(spacing: 0) {
                // The toggle crossfades the two lists, quick (MobileSkeletonReveal.swift).
                Group {
                    if showIssues { MobileIssuesListContent(store: store, query: query) /* [ios-misc] */ } else { MobilePRListContent(store: store, query: query) } // [ios-pr]
                }
                .transition(.opacity)
            }
            .animation(.mobileContentSwap, value: showIssues)
            // Pastille PR d'un fil (liste des fils) : ouverture du détail.
            .onAppear { consumePendingPR() }
            .onChange(of: router.pending) { consumePendingPR() }
            .background(MStyle.screen.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .mobileTransparentHeader()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    // One section for both lists: a visible toggle, like the Mac page
                    // (ActivityKindToggle). The last choice is kept (`reviewSectionKey`).
                    if prsOn && issuesOn {
                        BotSegmentedTabs([BotSegment(id: false, title: "Pull requests", identifier: "fd.activity.kind.pullRequests"),
                                          BotSegment(id: true, title: "Issues", identifier: "fd.activity.kind.issues")],
                                         selection: showIssues) { sectionChoice.wrappedValue = $0 }
                            .frame(width: 236)
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel("Pull requests or issues")
                            .accessibilityIdentifier("fd.activity.kind")
                    } else {
                        Text(showIssues ? "Issues" : "Pull requests").font(.scaled(18, weight: .bold)).foregroundStyle(MStyle.fg).fixedSize()
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                .withoutGlass()
                ToolbarItem(placement: .topBarTrailing) {
                    // [ios-screens] WorkspaceToolbar.tsx:175 : la loupe devient « Close search » (xmark) pendant la recherche.
                    Button { if searching { searching = false; query = "" } else { searching = true } } label: {
                        Image(systemName: searching ? "xmark" : "magnifyingglass").foregroundStyle(MStyle.fg)
                            .contentTransition(.symbolEffect(.replace)) // [motion]
                    }
                    .accessibilityLabel(searching ? "Close search" : "Search")
                }
            }
            .mobileSearch(text: $query, isPresented: $searching)
            .task(id: store.shell?.projects.count) {
                if let pid = store.activeProject?.id ?? store.shell?.projects.first?.id {
                    await store.refreshPullRequestsAndIssues(projectId: pid)
                }
            }
        }
    }

    private var chips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip("Views", menu: true) { Button("Default") { } }
                chip("Filters", icon: "line.3.horizontal.decrease") { Button("Clear filters") { stateFilter = "Open" } }
                chip(stateFilter, menu: true) {
                    Picker("State", selection: $stateFilter) {
                        Text("Open").tag("Open"); Text("Closed").tag("Closed"); Text("Merged").tag("Merged"); Text("All").tag("All")
                    }
                }
                chip(showIssues ? "All issues" : "All pull requests", menu: true) { Button(showIssues ? "All issues" : "All pull requests") { } }
                chip("Labels", menu: true) { Button("No labels") { } }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.never)
        .frame(height: 44)
    }

    private func chip<M: View>(_ title: String, icon: String? = nil, menu: Bool = false, @ViewBuilder items: () -> M) -> some View {
        Menu { items() } label: {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.scaled(12)) }
                Text(title).font(.scaled(14))
                if menu { Image(systemName: "chevron.down").font(.scaled(10, weight: .semibold)) }
            }
            .foregroundStyle(MStyle.muted)
            .padding(.horizontal, 11).frame(height: 30)
            .background(MStyle.groupedCard, in: Capsule())
        }
    }

    private func matches(_ state: String) -> Bool {
        switch stateFilter {
        case "Open": return state.lowercased() == "open"
        case "Closed": return state.lowercased() == "closed"
        case "Merged": return state.lowercased() == "merged"
        default: return true
        }
    }

    @ViewBuilder
    private var content: some View {
        if !store.isConnected && store.shell == nil {
            emptyState("Connect an environment", showIssues ? "Add an environment in Settings to browse its issues." : "Add an environment in Settings to browse its pull requests.")
        } else if showIssues {
            let items = store.issues.filter { matches($0.state) && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)) }
            if items.isEmpty {
                emptyState("No issues", "Issues for this project show here.")
            } else {
                List(items) { i in
                    row(glyph: "smallcircle.filled.circle", tint: i.state.lowercased() == "open" ? MStyle.emerald : MStyle.muted,
                        title: i.title, meta: "#\(i.number) · \(i.author)\(i.labels.isEmpty ? "" : " · " + i.labels.joined(separator: ", "))", diff: nil)
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
            }
        } else {
            let items = store.pullRequests.filter { matches($0.state) && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)) }
            if items.isEmpty {
                emptyState(query.isEmpty ? "No matching pull requests" : "No results", "Pull requests from the selected computers' projects appear here.")
            } else {
                List(items) { p in
                    row(glyph: "arrow.triangle.pull", tint: p.isDraft ? MStyle.muted : (p.state.lowercased() == "merged" ? FStyle.hex(0xC084FC) : MStyle.emerald),
                        title: p.title, meta: "#\(p.number) · \(p.author) · \(p.headRef)", diff: (p.additions, p.deletions))
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
            }
        }
    }

    private func row(glyph: String, tint: Color, title: String, meta: String, diff: (UInt32, UInt32)?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: glyph).font(.scaled(14, weight: .semibold)).foregroundStyle(tint).frame(width: 20, height: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.scaled(16, weight: .medium)).foregroundStyle(MStyle.fg).lineLimit(2)
                HStack(spacing: 6) {
                    Text(meta).lineLimit(1)
                    if let d = diff {
                        Text("+\(d.0)").foregroundStyle(MStyle.emerald)
                        Text("-\(d.1)").foregroundStyle(MStyle.danger)
                    }
                }
                .font(.scaled(13)).foregroundStyle(MStyle.tertiary)
            }
        }
        .padding(.vertical, 6)
        .listRowBackground(MStyle.screen)
        .listRowSeparatorTint(MStyle.border)
        .accessibilityElement(children: .combine)
    }

    private func emptyState(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.scaled(18, weight: .bold)).foregroundStyle(MStyle.fg)
            Text(detail).font(.scaled(14)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 40).padding(.top, 70)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Onglet Usage (Cost / Tokens / Limits)

struct MobileUsageTab: View {
    @Bindable var store: FondationStoreViewModel
    @State private var mode = "Limits"
    @State private var usage: UsageReport?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MobileGlassSegments(options: ["Cost", "Tokens", "Limits"], selection: $mode)
                    .padding(.horizontal, 18).padding(.top, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) { content }
                        .padding(20)
                        .frame(maxWidth: .infinity)
                }
            }
            .background(MStyle.screen.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(MStyle.screen, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Usage").font(.scaled(18, weight: .bold)).foregroundStyle(MStyle.fg).fixedSize()
                        .accessibilityAddTraits(.isHeader)
                }
                .withoutGlass()
            }
            .task(id: store.isConnected) {
                guard store.isConnected else { return }
                do { usage = try await store.fetchUsage() } catch { self.error = FondationErrorText.describe(error) }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !store.isConnected {
            note("Select an environment to see \(mode == "Limits" ? "limits" : "usage").")
        } else if mode == "Limits" {
            note("No usage limits reported for this environment.")
        } else if let u = usage {
            if mode == "Cost" {
                stat("Last 30 days", String(format: "$%.2f", u.totals.costUsd))
                stat("Threads", "\(u.totals.threads)")
                stat("Messages", "\(u.totals.messages)")
            } else {
                stat("Input tokens", "\(u.totals.inputTokens)")
                stat("Output tokens", "\(u.totals.outputTokens)")
                ForEach(u.byModel) { m in stat(m.model, "\(m.inputTokens + m.outputTokens)") }
            }
        } else if let error {
            note(error)
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.scaled(15)).foregroundStyle(MStyle.muted)
            .frame(maxWidth: .infinity).multilineTextAlignment(.center).padding(.top, 40)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(MStyle.muted)
            Spacer()
            Text(value).monospacedDigit().foregroundStyle(MStyle.fg)
        }
        .font(.scaled(15))
        .padding(.horizontal, 16).padding(.vertical, 13)
        .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
    }
}

// MARK: - Onglet Settings (liste groupée)

struct MobileSettingsTab: View {
    @Bindable var store: FondationStoreViewModel
    /// Bouton fermer de l'en-tête : retour à l'onglet Chats.
    var onClose: () -> Void = {}
    @State private var query = ""
    @State private var searching = false
    /// [ios-screens] iPad : pile du détail à côté de la liste (WorkspaceEmptyDetail "Select a setting").
    @State private var detailPath = NavigationPath()
    @Environment(\.horizontalSizeClass) private var sizeClass

    private struct Item: Identifiable {
        let title: String
        let icon: String
        let enabled: Bool
        var id: String { title }
    }

    private var groups: [(String?, [Item])] {
        let live = store.isConnected
        return [
            ("Computers", [Item(title: "Environments", icon: "desktopcomputer", enabled: true)]),
            (nil, [Item(title: "General", icon: "gearshape", enabled: true),
                   Item(title: "Appearance", icon: "paintbrush.pointed", enabled: true),
                   Item(title: "Thread rows", icon: "text.alignleft", enabled: true),
                   Item(title: "Chat", icon: "bubble.left.and.text.bubble.right", enabled: true),
                   Item(title: "Navigation tabs", icon: "line.3.horizontal", enabled: true),
                   Item(title: "Keyboard", icon: "keyboard", enabled: true),
                   Item(title: "Voice", icon: "mic", enabled: true)]),
            ("Agents", [Item(title: "Providers", icon: "person.crop.circle", enabled: live),
                        Item(title: "Threads", icon: "text.bubble", enabled: live),
                        Item(title: "Scheduled tasks", icon: "clock", enabled: true)]),
            ("Code", [Item(title: "Projects", icon: "folder", enabled: true),
                      Item(title: "Source control & issues", icon: "arrow.triangle.branch", enabled: live),
                      Item(title: "Worktrees", icon: "square.on.square", enabled: live)]),
            (nil, [Item(title: "Maintenance", icon: "arrow.clockwise", enabled: live),
                   Item(title: "Labs", icon: "flask", enabled: true),
                   Item(title: "About", icon: "info.circle", enabled: true),
                   Item(title: "Archive", icon: "archivebox", enabled: true)]),
        ]
    }

    var body: some View {
        let split = MobileScreensIPad.split(sizeClass)
        // [ios-screens] iPad : liste en barre latérale, page ouverte dans le détail (MobileScreensIPad.swift).
        MobileScreensIPadChatsSplit(active: split, detailPushed: !detailPath.isEmpty, sidebar: {
            listStack
                .environment(\.mobileScreensOpenDetail, MobileScreensDetailOpener { detailPath.mobileScreensReplace(with: $0) })
        }) {
            if split {
                NavigationStack(path: $detailPath) {
                    MobileScreensWorkspaceEmptyDetail(tab: .settings)
                        .navigationTitle("")
                        .navigationDestination(for: String.self) { title in
                            MobileSettingsPage(store: store, title: title)
                                .modifier(MobileScreensSidebarToggleItem())
                        }
                }
            } else {
                listStack
            }
        }
    }

    private var listStack: some View {
        NavigationStack {
            // Accueil façon ChatGPT (MobileSettingsHome.swift) : compte, Customize, groupe unique, Log out.
            MobileSettingsHome(store: store, query: query)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .mobileTransparentHeader()
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("Settings").font(FStyle.heading(17, .semibold)).foregroundStyle(MStyle.fg)
                        .accessibilityAddTraits(.isHeader)
                }
                // One sheet, one close button, top left (home redesign, 2026-12-19).
                if !MobileScreensIPad.split(sizeClass) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onClose) { MobileRoundGlyph(symbol: "xmark", size: 15, weight: .semibold) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Close")
                            .accessibilityIdentifier("fd.settings.close")
                    }.withoutGlass()
                }
            }
            // iPhone: a floating search field docked at the bottom; iPad: the native field under the header.
            .modifier(MobileSettingsSearch(phone: !MobileScreensIPad.split(sizeClass), query: $query, searching: $searching))
            .navigationDestination(for: String.self) { title in
                MobileSettingsPage(store: store, title: title)
                    .modifier(MobileHidesDock())
            }
        }
    }
}

/// Pages de réglages : les vraies données de fondationd quand elles existent.
struct MobileSettingsPage: View {
    @Bindable var store: FondationStoreViewModel
    let title: String

    var body: some View {
        Group {
            switch title {
            case "Environments": MobileEnvironmentsScreen(store: store)
            case "Fondation Account": MobileAccountScreen(store: store) // [account] MobileAccountScreens.swift
            default: MobileSettingsDetail(store: store, title: title)
            }
        }
        .navigationTitle(Self.displayTitle(title))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
    }

    /// One name per thing: routes keep their old titles (links, search, palette), the screen shows the new one.
    static func displayTitle(_ route: String) -> String {
        switch route {
        case "Environments": "Computers"
        case "Archive": "Archived chats"
        case "Agents", "Customize": "AI accounts"
        case "Providers": "Accounts"
        case "Projects": "Chats & projects"
        default: route
        }
    }
}

extension View {
    /// Pastille Liquid Glass (iOS 26) ou matériau épais avant.
    @ViewBuilder
    func mobileGlassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self.background(.thickMaterial, in: Capsule())
        }
    }
}


/// Sélecteur à segments en Liquid Glass (iOS 26) : pastille de verre, segment choisi en verre interactif
/// qui glisse d'un onglet à l'autre. Matériau épais avant iOS 26.
struct MobileGlassSegments: View {
    let options: [String]
    @Binding var selection: String
    @Namespace private var ns

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 0) { row(glass: true) }
        } else {
            row(glass: false)
        }
    }

    @ViewBuilder
    private func row(glass: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { o in
                let on = o == selection
                Button {
                    withAnimation(MobileMotion.spring) { selection = o }
                } label: {
                    Text(o)
                        .font(.scaled(15, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? MStyle.fg : MStyle.muted)
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .contentShape(Capsule())
                        .background {
                            if on { selectedPill(glass: glass).matchedGeometryEffect(id: "seg", in: ns) }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(4)
        .mobileGlassCapsule()
    }

    @ViewBuilder
    private func selectedPill(glass: Bool) -> some View {
        if #available(iOS 26.0, *), glass {
            Capsule().fill(MStyle.overlay.opacity(0.06)).glassEffect(.regular.interactive(), in: Capsule())
        } else {
            Capsule().fill(MStyle.overlay.opacity(0.14))
        }
    }
}

/// Search of the Settings home. iPhone (home redesign, 2026-12-19): a floating glass field docked at
/// the bottom, over the list. iPad: the native field under the header (pull down, as in iOS Settings).
struct MobileSettingsSearch: ViewModifier {
    let phone: Bool
    @Binding var query: String
    @Binding var searching: Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        if phone {
            content.safeAreaInset(edge: .bottom, spacing: 0) { field.background(alignment: .bottom) { fade } }
        } else {
            content.searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search settings")
        }
    }

    /// The page fades out under the field: a row left behind the glass read through it, its title
    /// over "Search settings" (G3 contrast audit, short screens).
    private var fade: some View {
        // Short: opaque from the field's top edge, so a row is either clear or hidden, never half faded.
        LinearGradient(stops: [.init(color: MStyle.screen.opacity(0), location: 0), .init(color: MStyle.screen, location: 0.12)],
                       startPoint: .top, endPoint: .bottom)
            .padding(.top, -8)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.scaled(17, weight: .medium)).foregroundStyle(MStyle.fg.opacity(0.7))
                .accessibilityHidden(true)
            TextField("Search settings", text: $query)
                .font(.scaled(17))
                .foregroundStyle(MStyle.fg)
                .focused($focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .accessibilityLabel("Search settings")
                .accessibilityIdentifier("fd.settings.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.scaled(17)).foregroundStyle(MStyle.fg.opacity(0.6))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 18).padding(.trailing, 10)
        .frame(minHeight: 50)
        .mobileScreensGlass(Capsule(), interactive: true)
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .onChange(of: focused) { _, f in searching = f }
        .onChange(of: searching) { _, s in if !s { focused = false } }
    }
}
