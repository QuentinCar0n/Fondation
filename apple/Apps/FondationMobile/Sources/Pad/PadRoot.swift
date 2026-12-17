import FondationKit
import SwiftUI
import UIKit

// Racine iPad : onglets système adaptables en barre latérale (`.sidebarAdaptable`), navigation
// dans `PadNavigationModel`. Les points d'entrée externes passent par `PadEntryBridge`.

/// Choix de la racine iPad, sur l'appareil (jamais la size class).
@MainActor enum PadShell {
    static var enabled: Bool {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return false }
        #if DEBUG
        // Retour à l'ancienne racine pour comparer : `-fondation.pad.newShell NO`.
        return UserDefaults.standard.object(forKey: "fondation.pad.newShell") as? Bool ?? true
        #else
        return true
        #endif
    }
}

struct PadRoot: View {
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController
    @State var nav = PadNavigationModel()
    @AppStorage("fondation.mobile.hiddenTabs") private var hiddenTabsRaw = ""
    @State private var screenSheet: MobileScreensRoute? // feuilles Git et autres routes `isSheet`
    @State private var showWelcome = false // [ios-misc] MobileMiscWelcome.swift
    @State private var showPalette = false // [ios-misc] MobileMiscCommandPalette.swift
    @State private var paletteSheet: MobilePaletteSheet?
    /// Chats partagé par toutes ses entrées de barre latérale (PadChatsHost.swift).
    @State private var chatsHost = PadChatsHost()

    init(store: FondationStoreViewModel, voice: VoiceController) {
        self.store = store
        self.voice = voice
    }

    var body: some View {
        tabs
            .tint(T3M.primary)
            .mobileActionFailures(store)
            .preferredColorScheme(.dark)
            .environment(nav)
            .overlay { MSGlobalVoicePill() } // [ios-settings] dictée globale (T3 GlobalVoiceInputControl)
            .onChange(of: hiddenTabsRaw) { _, raw in nav.applyHiddenTabs(raw) }
            .task(id: store.isConnected) {
                guard store.isConnected else { return }
                await store.pullTheme() // thème partagé avec le Mac
                await T3ClientPrefs.sync(store, platform: "ios") // préférences importées de T3
            }
            // Promos (widgets) seulement sur l'accueil de Chats, jamais par-dessus un fil.
            .onChange(of: nav.tab == .chats && nav.chatsSelection == nil && nav.chatsPath.isEmpty, initial: true) { _, home in
                MobileDockState.shared.atChatsHome = home
            }
            .onAppear {
                nav.applyHiddenTabs(hiddenTabsRaw)
                #if DEBUG
                applyDebugEnvironment()
                #endif
                MobileFrameProbe.shared.startIfRequested()
            }
            .task { // [ios-misc] Welcome au premier lancement (T3 App.tsx)
                if !MobileWelcomeGate.forced { try? await Task.sleep(for: .seconds(2)) }
                showWelcome = MobileWelcomeGate.shouldShow(store: store)
            }
            .fullScreenCover(isPresented: $showWelcome) { MobileWelcomeScreen(store: store) { showWelcome = false } }
            .sheet(item: Binding(get: { screenSheet.map(MobileScreensSheetItem.init) }, set: { screenSheet = $0?.route })) { item in
                MobileScreensDestination(store: store, route: item.route) { screenSheet = nil; nav.route(.compose) }
            }
            .modifier(MobilePaletteHost(store: store, show: $showPalette, sheet: $paletteSheet, activeThreadId: activeThreadId) { runPalette($0) })
            .modifier(MobileLinkedThreadHost(store: store)) // [ios-threads] T3 LinkedThreadSheet
            .modifier(PadEntryBridge(nav: nav, store: store, screenSheet: $screenSheet, paletteSheet: $paletteSheet))
            .modifier(PadLaunchRouteTracker(nav: nav, store: store)) // écran d'ouverture (dernier fil)
            .task(id: store.baseURL) { MobileScreensFavicons.shared.base = store.baseURL } // [ios-screens] favicons de projet
            .task {
                // [threads-B1] partage entrant au lancement : l'accueil de Chats montre « Choose project ».
                MobileThreadB1ShareInbox.shared.seedFromTestHook()
                if MobileThreadB1ShareInbox.shared.current != nil { nav.route(.compose) }
            }
    }

    private var tabs: some View {
        let visible = nav.visibleTabs(hiddenTabsRaw: hiddenTabsRaw)
        let projects = sidebarProjects
        // Sélection bornée : un onglet masqué ou un projet absent de la barre n'est jamais sélectionné (SIGABRT UIKit).
        let current = sidebarSelection(projects: projects)
        let selection = Binding(get: { current }, set: { nav.select($0, hiddenTabsRaw: hiddenTabsRaw) })
        return TabView(selection: selection) {
            // Chats (tous les fils) reste dans la barre d'onglets ; les projets ne sont que dans la barre latérale.
            Tab("Chats", systemImage: "text.bubble", value: PadSidebarItem.allChats) { chatsTab(.allChats, current) }
            TabSection("Projects") {
                ForEach(projects) { p in
                    Tab(p.name, systemImage: "folder", value: PadSidebarItem.project(p.id)) { chatsTab(.project(p.id), current) }
                        .defaultVisibility(.hidden, for: .tabBar)
                }
            }
            Tab("Bots", systemImage: "sparkles", value: PadSidebarItem.tab(.bots)) {
                NavigationStack { MobileBotsList(store: store) }
            }
            if visible.contains(.pullRequests) {
                // Pile propre à l'écran : pas de NavigationStack autour.
                Tab("Pull requests", systemImage: "arrow.triangle.pull", value: PadSidebarItem.tab(.pullRequests)) { MobilePullRequestsTab(store: store) }
            }
            if visible.contains(.issues) {
                Tab("Issues", systemImage: "exclamationmark.circle", value: PadSidebarItem.tab(.issues)) { PadIssuesTab(store: store) }
            }
            if visible.contains(.usage) {
                Tab("Usage", systemImage: "chart.bar", value: PadSidebarItem.tab(.usage)) { MobileUsageScreen(store: store) }
            }
            Tab("Settings", systemImage: "gearshape", value: PadSidebarItem.tab(.settings)) {
                MobileSettingsTab(store: store, onClose: { nav.setTab(.chats, hiddenTabsRaw: hiddenTabsRaw) })
            }
            .tabPlacement(.pinned)
        }
        .tabViewStyle(.sidebarAdaptable)
    }

    /// Projets de la barre latérale : les 8 plus récents, plus le projet filtré s'il n'en fait pas partie.
    private var sidebarProjects: [Project] {
        let all = MobileProjectOrder.byActivity(store.shell, settled: store.settledThreads)
        var shown = Array(all.prefix(8))
        if let f = nav.chatsProjectFilter, !shown.contains(where: { $0.id == f }), let p = all.first(where: { $0.id == f }) {
            shown.append(p)
        }
        return shown
    }

    /// Entrée sélectionnée affichable : un filtre sans entrée dans la barre (« Chats » sans projet) donne Chats.
    private func sidebarSelection(projects: [Project]) -> PadSidebarItem {
        let item = nav.sidebarItem(hiddenTabsRaw: hiddenTabsRaw)
        if case .project(let id) = item, !projects.contains(where: { $0.id == id }) { return .allChats }
        return item
    }

    /// Chats : la liste et son détail (`PadChatsTab`), ou « All sections are hidden ». Une seule instance
    /// de `PadChatsTab` sert toutes les entrées : l'entrée affichée l'héberge, le fil ouvert reste le même.
    @ViewBuilder private func chatsTab(_ item: PadSidebarItem, _ current: PadSidebarItem) -> some View {
        if MobileScreensNavigationSections.enabled(hiddenTabsRaw).isEmpty {
            // [ios-screens] WorkspaceNoTabs.tsx : toutes les sections masquées.
            NavigationStack {
                MobileScreensWorkspaceNoTabs { paletteSheet = .settings("Navigation tabs") }
                    .navigationTitle("Navigation")
                    .navigationBarTitleDisplayMode(.inline)
            }
        } else {
            PadChatsSlot(host: chatsHost, active: item == current) { PadChatsTab(store: store, voice: voice) }
                .ignoresSafeArea()
        }
    }

    /// Fil affiché dans Chats, pour les commandes de fil de la palette.
    private var activeThreadId: String? {
        guard nav.tab == .chats, nav.chatsPath.isEmpty, case .thread(let id)? = nav.chatsSelection else { return nil }
        // [bots] Le fil d'accueil d'un bot n'a pas de commandes de fil (Continue elsewhere, Share).
        guard MobileBotsData.botId(forHomeThread: id, store: store) == nil else { return nil }
        return id
    }

    /// [ios-misc] Actions de la palette de commandes (CommandPalette.tsx).
    private func runPalette(_ action: MobilePaletteAction) {
        switch action {
        case .compose: nav.route(.compose)
        case .newThread(let pid): nav.route(.draft(projectId: pid))
        case .addProject: nav.route(.screen(.addProject))
        case .tab(let t): if t == "usage" { nav.setTab(.usage, hiddenTabsRaw: hiddenTabsRaw) } else { nav.route(.openSettings) }
        case .settings(let title): paletteSheet = .settings(title)
        case .openThread(let id): nav.route(.openThread(id))
        case .triage: Task { await MobileScreensTriage.start(store: store) }
        case .threadCommand(let c):
            guard let tid = activeThreadId else { return }
            switch c {
            case "agents": paletteSheet = .agents(tid)
            case "continueElsewhere": paletteSheet = .handoff(tid)
            case "shareWithGuest": paletteSheet = .guestShare(tid)
            case "copyThreadReference": MobileThreadReference.copy(store: store, threadId: tid)
            default: NotificationCenter.default.post(name: .mobilePaletteCommand, object: c)
            }
        }
    }

    #if DEBUG
    /// FONDATION_THREAD ouvre le fil ; FONDATION_SCREEN une route ; FONDATION_TAB=prs|usage|settings|new l'onglet.
    private func applyDebugEnvironment() {
        let d = UserDefaults.standard
        if let t = d.string(forKey: "FONDATION_THREAD") ?? ProcessInfo.processInfo.environment["FONDATION_THREAD"] {
            nav.route(.openThread(t))
        }
        let tid: String? = if case .thread(let t)? = nav.chatsSelection { t } else { nil }
        if let r = MobileScreens.debugRoute(threadId: tid) {
            if r.isSheet { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { screenSheet = r } } else { nav.route(.screen(r)) }
        }
        MobileScreensA11yDump.scheduleIfRequested() // [ios-screens] réglage de test FONDATION_A11Y_DUMP
        switch d.string(forKey: "FONDATION_TAB") {
        case "prs": nav.setTab(.pullRequests, hiddenTabsRaw: hiddenTabsRaw)
        case "usage": nav.setTab(.usage, hiddenTabsRaw: hiddenTabsRaw)
        case "settings": nav.route(.openSettings)
        case "new": nav.route(.compose)
        default: break
        }
    }
    #endif
}

/// Onglet Issues provisoire : la liste d'issues partagée avec l'onglet PRs, avec sa recherche.
private struct PadIssuesTab: View {
    @Bindable var store: FondationStoreViewModel
    @State private var query = ""

    var body: some View {
        NavigationStack {
            MobileIssuesListContent(store: store, query: query)
                .background(T3M.screen.ignoresSafeArea())
                .navigationTitle("Issues")
                .searchable(text: $query)
        }
    }
}
