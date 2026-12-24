import FondationKit
import SwiftUI

// Onglet Chats iPad : `NavigationSplitView` natif. Colonne : la liste des fils (ligne ouverte surlignée,
// menu de filtre de projet). Détail : l'accueil composer sans sélection, sinon le fil, le
// brouillon, la page d'un bot ou « Thread not found ». En largeur compacte (Split View 1/3), le split se
// replie en pile avec le retour natif.

struct PadChatsTab: View {
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController
    @Environment(PadNavigationModel.self) private var nav
    /// Pile repliée : le détail au premier plan (l'accueil, comme sur iPhone) ; Back ramène à la liste.
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    @State private var share = MobileThreadB1ShareInbox.shared

    init(store: FondationStoreViewModel, voice: VoiceController) {
        self.store = store
        self.voice = voice
    }

    var body: some View {
        @Bindable var nav = nav
        return NavigationSplitView(preferredCompactColumn: $compactColumn) {
            MobileScreensRenderGuard(title: "The sidebar couldn't be displayed",
                                     exit: ("Open settings", { nav.route(.openSettings) })) {
                MobileChatsListScreen(store: store, onOpen: open, onCompose: compose, sidebar: true,
                                      selectedThreadId: selectedThreadId, projectFilter: nav.chatsProjectFilter,
                                      onProjectScope: { nav.chatsProjectFilter = $0 })
            }
            .environment(\.mobileScreensSelectedDetail, selectedThreadId.map { AnyHashable($0) })
            .toolbar { ToolbarItem(placement: .topBarTrailing) { projectMenu } }
            .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 420)
        } detail: {
            NavigationStack(path: $nav.chatsPath) {
                MobileScreensRenderGuard(title: "This screen couldn't be displayed") { root }
                    .navigationDestination(for: MobileRoute.self) { route in
                        if case .screen(let r) = route {
                            MobileScreensRenderGuard(title: "This screen couldn't be displayed") {
                                MobileScreensDestination(store: store, route: r) { nav.route(.compose) }
                            }
                        }
                    }
            }
        }
        // Une sélection venue d'ailleurs (push, lien, palette) montre le détail en pile repliée.
        .onChange(of: nav.chatsSelection) { _, _ in compactColumn = .detail }
    }

    /// Filtre de projet de la liste (`nav.chatsProjectFilter`) : « All chats » et les 8 projets les plus récents.
    private var projectMenu: some View {
        @Bindable var nav = nav
        let all = MobileProjectOrder.byActivity(store.shell, settled: store.settledThreads)
        var shown = Array(all.prefix(8))
        if let f = nav.chatsProjectFilter, !shown.contains(where: { $0.id == f }), let p = all.first(where: { $0.id == f }) {
            shown.append(p) // projet filtré hors des 8 : reste visible et coché
        }
        let title = nav.chatsProjectFilter.flatMap { f in all.first { $0.id == f }?.name } ?? "All chats"
        return Menu {
            Picker("Project", selection: $nav.chatsProjectFilter) {
                Text("All chats").tag(String?.none)
                ForEach(shown) { p in Text(p.name).tag(Optional(p.id)) }
            }
        } label: {
            Label(title, systemImage: "line.3.horizontal.decrease.circle").foregroundStyle(MStyle.fg)
        }
        .accessibilityLabel("Project filter, \(title)")
    }

    /// Fil ouvert, pour le surlignage de sa ligne.
    private var selectedThreadId: String? {
        if case .thread(let id)? = nav.chatsSelection { id } else { nil }
    }

    private func open(_ id: String) {
        nav.route(.openThread(id))
        compactColumn = .detail
    }

    private func compose() {
        nav.route(.compose)
        compactColumn = .detail
    }

    @ViewBuilder private var root: some View {
        switch nav.chatsSelection {
        case .thread(let id)?:
            thread(id)
        case .draft(let pid)?:
            PadThreadDetail(store: store, voice: voice, route: .draft(pid))
        case nil, .chooseProject?, .screen?, .home?, .chatsList?:
            home
        }
    }

    @ViewBuilder private func thread(_ id: String) -> some View {
        if let reason = unavailableReason(id) {
            MobileThreadBUnavailableScreen(store: store, threadId: id, reason: reason) // [threads-B]
        } else if let botId = MobileBotsData.botId(forHomeThread: id, store: store) {
            // [bots] Le fil d'accueil d'un bot (lien, recherche, notification) montre la page du bot.
            MobileBotPage(store: store, botId: botId, initialTab: .conversation)
        } else {
            PadThreadDetail(store: store, voice: voice, route: .thread(id))
        }
    }

    /// Fil introuvable (`nav.unavailableThreads`) ; les autres raisons (environnement absent, éteint,
    /// version non prise en charge) restent celles de `MobileThreadBRouteState`, comme sur iPhone.
    private func unavailableReason(_ id: String) -> MobileThreadBRouteState.Reason? {
        if nav.unavailableThreads.contains(id) { return .notFound(store.environmentLabel) }
        return MobileThreadBRouteState.shared.reason(threadId: id, store: store)
    }

    /// Sans sélection : « No environments connected », « Choose project » pour un partage entrant
    /// (comme `compose()` sur iPhone), sinon l'accueil composer centré.
    @ViewBuilder private var home: some View {
        if let id = nav.lastUnavailableThread {
            // Fil sélectionné introuvable : la sélection est effacée, l'écran le dit (spec 5.4).
            MobileThreadBUnavailableScreen(store: store, threadId: id, reason: .notFound(store.environmentLabel))
        } else if MobileEnvironmentStore.shared.saved.isEmpty && !store.isConnected {
            MobileScreensWorkspaceEmptyDetail(tab: .chats, onNewThread: compose, onAddConnection: { nav.route(.openSettings) }, addStore: store)
        } else if share.current != nil {
            MobileChooseProjectScreen(store: store) { nav.route(.draft(projectId: $0)) }
        } else {
            let pid = Self.homeProjectId(filter: nav.chatsProjectFilter)
            MobileHomeScreen(store: store, voice: voice, projectId: pid)
                .id(pid ?? "")
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
                .background(MStyle.screen.ignoresSafeArea())
        }
    }

    /// Projet de l'accueil : celui du filtre de la liste, sinon le dernier projet (ou le brouillon non envoyé).
    static func homeProjectId(filter: String?) -> String? {
        if let f = filter, f != Project.noProjectId { return f }
        return MobileLaunchRoute.homeProjectId
    }
}

/// Fil ou brouillon dans le détail de Chats. Provisoire : `MobileShellView` intégré comme aujourd'hui,
/// remplacé par `PadThreadScreen` à la tâche 5.
struct PadThreadDetail: View {
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController
    let route: MobileRoute
    @Environment(PadNavigationModel.self) private var nav

    init(store: FondationStoreViewModel, voice: VoiceController, route: MobileRoute) {
        self.store = store
        self.voice = voice
        self.route = route
    }

    var body: some View {
        content
            // [ios-pr] Texte d'un « Start a thread » (PR) : inséré une fois le composer monté, sans délai fixe.
            // Clé : la route et le texte en attente (un même fil resélectionné reçoit aussi son texte).
            .task(id: [AnyHashable(route), AnyHashable(nav.pendingInsert?.text)]) {
                await Task.yield()
                let target: (String?, String?) = switch route {
                case .thread(let id): (id, nil)
                case .draft(let pid): (nil, pid)
                default: (nil, nil)
                }
                if let text = nav.takePendingInsert(threadId: target.0, projectId: target.1) {
                    NotificationCenter.default.post(name: .fondationAddToChat, object: text)
                }
            }
    }

    @ViewBuilder private var content: some View {
        switch route {
        case .thread(let id):
            MobileShellView(store: store, voice: voice, embeddedThreadId: id, embedded: true).id(id)
                .mobileConnectionStatus(store, threadId: id) // also with the list hidden (#8)
        case .draft(let pid):
            // Identité par projet : passer d'un brouillon à un autre recrée le composer.
            MobileShellView(store: store, voice: voice, embeddedProjectId: pid, embedded: true)
                .id(PadNavigationModel.draftKey(pid))
                .mobileConnectionStatus(store)
        case .chooseProject, .screen, .home, .chatsList:
            EmptyView()
        }
    }
}

/// [ios] Écran d'ouverture (MobileLaunchRoute) sur iPad : le dernier fil revient au lancement selon
/// « Open on launch », la sélection est mémorisée, et au retour après 10 minutes l'accueil revient.
struct PadLaunchRouteTracker: ViewModifier {
    let nav: PadNavigationModel
    let store: FondationStoreViewModel
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear {
                // La route d'ouverture est lue avant toute écriture de la dernière route. Les hooks de test
                // (FONDATION_THREAD…) l'emportent : `initialPath` est alors vide.
                if case .thread(let id)? = MobileLaunchRoute.initialPath().last, nav.chatsSelection == nil {
                    nav.route(.openThread(id))
                }
                record(nav.chatsSelection)
            }
            .onChange(of: nav.chatsSelection) { _, sel in record(sel) }
            .onChange(of: scenePhase) { _, phase in
                let path = nav.chatsSelection.map { [$0] } ?? []
                if phase == .background { MobileLaunchRoute.didEnterBackground(path: path) }
                guard phase == .active, let r = MobileLaunchRoute.resumeState(current: path, isLive: { MobileLaunchRoute.isLive($0, store: store) }) else { return }
                // Même écran qu'un lancement à froid (comme le retour d'arrière-plan de l'iPhone).
                switch r.last {
                case .thread(let id)?: nav.route(.openThread(id))
                case .draft(let pid)?: nav.route(.draft(projectId: pid))
                default: nav.route(.compose)
                }
            }
    }

    private func record(_ selection: MobileRoute?) {
        MobileLaunchRoute.record(path: selection.map { [$0] } ?? [], homeIsRoot: true,
                                 homeProjectId: PadChatsTab.homeProjectId(filter: nav.chatsProjectFilter), store: store)
    }
}
