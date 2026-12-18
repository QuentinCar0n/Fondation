import FondationKit
import SwiftUI
import UIKit

// Coque native calquée sur l'app iOS de T3 (apps/mobile, WorkspaceNativeTabs.ios.tsx) :
// barre d'onglets système (icônes seules, teinte primary), pile de navigation par onglet,
// liste "Chats" (thread-list-v2-items.tsx) et écran de thread poussé (ThreadRouteScreen).
// Tout est SwiftUI natif : List (UICollectionView) pour la liste, lignes Equatable,
// aucun travail lourd dans body.

enum MobileTab: Hashable { case chats, pullRequests, usage, settings, compose }

/// Écrans poussés dans la pile "Chats" (Stack.tsx : Thread, NewTask, NewTaskDraft).
enum MobileRoute: Hashable { case thread(String), chooseProject, draft(String?), screen(MobileScreensRoute) }

/// Couleurs du thème sombre de T3 mobile (generated-uniwind-themes.css).
/// Thème courant (FondationThemeStore) : T3 garde ces valeurs, Claude et Codex remplacent les surfaces,
/// le texte et l'accent. Chaque lecture abonne la vue au thème (Observation).
enum T3M {
    private static var p: ThemePalette? { FondationThemeStore.shared.palette(.dark) }
    static var screen: Color { p.map { T3.hex($0.canvas) } ?? T3.hex(0x0A0A0A) }
    static var card: Color { p.map { T3.hex($0.cardBg) } ?? T3.hex(0x111111) }
    static var groupedCard: Color { p.map { T3.hex($0.groupedCard) } ?? T3.hex(0x1A1B1B) }
    static var fg: Color { p.map { T3.hex($0.fg) } ?? T3.hex(0xF5F5F5) }
    static var muted: Color { p.map { T3.hex($0.fgMuted) } ?? T3.hex(0x838383) }
    static var tertiary: Color { p.map { T3.hex($0.textDim) } ?? T3.hex(0x818181) }
    static var border: Color { p.map { T3.hex($0.divider) } ?? T3.hex(0x191919) }
    static var borderSubtle: Color { p.map { T3.hex($0.divider, 0.7) } ?? T3.hex(0x191919, 0.7) }
    static var chevron: Color { p.map { T3.hex($0.fgMuted, 0.42) } ?? T3.hex(0x818181, 0.42) }
    /// Accent unique (palette d'accent de FondationKit, ou accent du thème Claude / Codex) :
    /// boutons, interrupteurs, liens, sélection, badges.
    static var primary: Color { T3.accent(.dark) }
    /// Glyphe ou texte posé sur `primary` (flèche d'envoi), blanc ou encre selon le contraste.
    static var onPrimary: Color { T3.onAccent(.dark) }
    /// Fond léger teinté d'accent (sélection, puces actives).
    static var primarySoft: Color { T3.accentSoft(.dark) }
    static let sky = T3.hex(0x00BCFF)        // adaptive-sky-600-400 (sombre)
    static let emerald = T3.hex(0x5EE9B5)    // adaptive-emerald-700-300
    static let indigo = T3.hex(0xA3B3FF)     // adaptive-indigo-600-300
    static let warning = T3.hex(0xFFB900)
    static let danger = T3.hex(0xFF6467)
}

struct MobileNativeRoot: View {
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController
    @State private var tab: MobileTab = .chats
    /// iPhone: settings open full screen (the Settings tab is hidden there, see `showSettings`).
    @State private var phoneSettingsOpen = false
    // Écran d'ouverture fixé avant la première image (MobileLaunchRoute.swift) : l'accueil par défaut.
    @State private var path: [MobileRoute] = MobileLaunchRoute.initialPath()
    /// Liste des chats plein écran par-dessus l'accueil (iPhone, MobileHome.swift).
    @State private var chatsOpen = MobileLaunchRoute.initialChatsOpen(path: MobileLaunchRoute.initialPath())
    /// Projet du brouillon de l'accueil, et génération : l'accueil repart neuf à chaque retour sur lui.
    @State private var homeProjectId: String? = MobileLaunchRoute.homeProjectId
    @State private var homeGeneration = 0
    /// « New chat » demandé depuis un autre onglet : l'accueil, pas la liste.
    @State private var composing = false
    @State private var keyboard = MobileKeyboard.shared
    @State private var showWelcome = false // [ios-misc] MobileMiscWelcome.swift
    @State private var showPalette = false // [ios-misc] MobileMiscCommandPalette.swift
    @State private var paletteSheet: MobilePaletteSheet?
    @State private var screenSheet: MobileScreensRoute? // [ios-screens] GitOverview / GitBranches
    @Environment(\.horizontalSizeClass) private var sizeClass // [ios-screens] vue partagée iPad
    @AppStorage("fondation.mobile.hiddenTabs") private var hiddenTabsRaw = "" // [ios-screens] WorkspaceNoTabs
    @Namespace private var zoomNamespace // [motion] MobileZoomTransitions.swift
    @State private var composeFrame: CGRect = .zero // [motion] cadre du bouton New chat (source du zoom)

    var body: some View {
        tabs
        .onChange(of: path) { old, new in
            // Le fil est déjà en place (poussé sans animation) : seule la liste glisse, l'en-tête ne saute pas.
            if !new.isEmpty, chatsOpen { withAnimation(MobileHomeChatsPage<EmptyView, EmptyView>.spring) { chatsOpen = false } }
            // Retour sur l'accueil : brouillon neuf (fil sélectionné remis à zéro, dernier projet).
            if new.isEmpty, !old.isEmpty { homeProjectId = MobileLaunchRoute.homeProjectId; homeGeneration += 1 }
        }
        .onChange(of: tab) { old, new in
            // iPhone : l'onglet Chats de la barre ramène à la liste des chats (là où vit la barre), sauf « New chat ».
            if composing { composing = false; return }
            if phone, new == .chats, old != .chats, path.isEmpty { chatsOpen = true } else if chatsOpen { chatsOpen = false }
        }
        .tint(T3M.primary)
        .mobileActionFailures(store)
        // [motion] Zoom natif partout ; iPad en vue partagée : la source est dans une autre pile, pas de zoom.
        .environment(\.mobileZoomNamespace, MobileScreensIPad.split(sizeClass) ? nil : zoomNamespace)
        .preferredColorScheme(.dark)
        .task(id: store.isConnected) {
            guard store.isConnected else { return }
            await store.pullTheme() // thème partagé avec le Mac
            await T3ClientPrefs.sync(store, platform: "ios") // préférences importées de T3
        }
        .modifier(MobileLaunchRouteTracker(store: store, path: $path, tab: $tab, chatsOpen: $chatsOpen,
                                           homeProjectId: homeProjectId)) // écran d'ouverture
        // Promos (widgets) only on the Chats list, never over a thread opened or restored at launch.
        .onChange(of: tab == .chats && path.isEmpty && MobileDockState.shared.pushed == 0, initial: true) { _, home in
            MobileDockState.shared.atChatsHome = home
        }
        .onAppear {
            applyDebugEnvironment()
            MobileFrameProbe.shared.startIfRequested()
        }
        .task { // [ios-misc] Welcome au premier lancement (T3 App.tsx)
            if !MobileWelcomeGate.forced { try? await Task.sleep(for: .seconds(2)) }
            showWelcome = MobileWelcomeGate.shouldShow(store: store)
        }
        .fullScreenCover(isPresented: $phoneSettingsOpen) { MobileSettingsTab(store: store, onClose: { phoneSettingsOpen = false }) }
        .fullScreenCover(isPresented: $showWelcome) { MobileWelcomeScreen(store: store) { showWelcome = false } }
        .sheet(item: Binding(get: { screenSheet.map(MobileScreensSheetItem.init) }, set: { screenSheet = $0?.route })) { item in
            MobileScreensDestination(store: store, route: item.route) { screenSheet = nil; path = [] }
        }
        .modifier(MobilePaletteHost(store: store, show: $showPalette, sheet: $paletteSheet, activeThreadId: activeThreadId) { runPalette($0) })
        .modifier(MobileLinkedThreadHost(store: store)) // [ios-threads] T3 LinkedThreadSheet
        .task(id: store.baseURL) { MobileScreensFavicons.shared.base = store.baseURL } // [ios-screens] favicons de projet
        .onReceive(NotificationCenter.default.publisher(for: .mobileOpenThreadFromIssue)) { n in // [ios-misc] Linked threads
            if let id = n.object as? String { tab = .chats; path = [.thread(id)] }
        }
        // [ios-thread] "Open automation" d'un message envoyé par une tâche planifiée (ThreadFeed.tsx :
        // openSettings(navigation, "SettingsScheduledTasks")) : commande `scheduledSettings` de FondationKit.
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("fondation.command"))) { n in
            if (n.object as? String) == "scheduledSettings" { paletteSheet = .settings("Scheduled tasks") }
            if (n.object as? String) == "compose" { compose() } // [ios-parity2] raccourci « New task »
            if (n.object as? String) == "usage" { tab = .usage } // [ios-parity2] widget Usage
        }
    }

    /// Barre d'onglets dans la pile Chats : liste des chats, et pages de premier niveau (Bots, Health,
    /// Automations, Usage, Environments…). Jamais sur l'accueil, un fil, un brouillon ou un détail.
    private var showsTabBarInChats: Bool {
        if path.isEmpty { return chatsOpen }
        return topLevelScreenOnTop
    }

    /// Page de premier niveau en haut de la pile Chats (Bots, Health, Automations, Usage…) : la barre reste.
    private var topLevelScreenOnTop: Bool {
        guard case .screen(let r)? = path.last else { return false }
        switch r {
        // [bots] Not a bot's page: on iPhone it is a chat, with its composer where the bar would be.
        case .bots, .automations, .automation, .health, .usage, .environments, .repositories: return true
        default: return false
        }
    }

    /// iPhone (et fenêtre étroite) : accueil Claude avec liste des chats plein écran et barre d'onglets ; iPad : barre latérale.
    private var phone: Bool { !MobileScreensIPad.split(sizeClass) }

    /// Onglets (barre système masquée) et barre d'onglets maison par-dessus.
    private var tabs: some View {
        TabView(selection: tabBinding) {
            Tab(value: MobileTab.chats) {
                // AnyView : casse la profondeur du type (sinon débordement de pile au lancement sur appareil).
                AnyView(MobileHomeChatsPage(isOpen: phone ? $chatsOpen : .constant(false), edgeSwipeEnabled: phone && tab == .chats && path.isEmpty) {
                    chatsColumn // [ios-screens] vue partagée iPad (MobileScreensIPad.swift)
                } page: {
                    if phone {
                        NavigationStack {
                            MobileChatsListScreen(store: store, onOpen: { openFromChats(.thread($0)) }, onCompose: compose)
                                .modifier(MobileChatsPageCloseItem { withAnimation(MobileHomeChatsPage<EmptyView, EmptyView>.spring) { chatsOpen = false } })
                        }
                    }
                }
                // iPhone : barre d'onglets système (Liquid Glass) dans la liste des chats, jamais sur l'accueil ni dans un fil.
                .toolbar(phone && showsTabBarInChats ? .visible : .hidden, for: .tabBar)
                .animation(MobileMotion.snappy, value: chatsOpen)
                .modifier(MobileDockInset(visible: dockVisible && !phone))
                .onReceive(NotificationCenter.default.publisher(for: MobileScreensIPadEvents.openSettingsName)) { _ in showSettings() }
                // Thread inconnu du démon (ex. FONDATION_THREAD resté dans les préférences) : retour à la liste.
                .onReceive(NotificationCenter.default.publisher(for: .fondationThreadNotFound)) { n in
                    guard let id = n.object as? String, case .thread(let top)? = path.last, top == id else { return }
                    // [threads-B] T3 ThreadUnavailableScreen "Thread not found" instead of popping the route.
                    MobileThreadBRouteState.shared.notFound.insert(id)
                }
                .onReceive(NotificationCenter.default.publisher(for: .mobileB2PushThread)) { n in // [threads-B2] lien de fil "Open thread"
                    if let id = n.object as? String { pushExternal(.thread(id)) }
                }
                .onReceive(NotificationCenter.default.publisher(for: .mobileReplaceThread)) { replaceTopThread($0) }
                .onReceive(NotificationCenter.default.publisher(for: .mobilePRStartThread)) { n in // [ios-pr] agents PR (brouillon, rien n'est envoyé)
                    guard let pid = n.userInfo?["projectId"] as? String, let text = n.userInfo?["text"] as? String else { return }
                    let tid = n.userInfo?["threadId"] as? String
                    Task { @MainActor in
                        // usePullRequestThreads.ts : un fil qui ne s'ouvre pas donne l'alerte "Couldn't open a thread".
                        if let tid, let failure = await MobileThreadPRLinks.threadOpenFailure(store: store, threadId: tid) {
                            MobileThreadPRLinks.alert("Couldn't open a thread", failure)
                            return
                        }
                        // The text waits for the screen (thread or new-thread draft) instead of a timed post
                        // that a draft screen never received and a slow push could miss.
                        MobileComposerInbox.deliver(text, threadId: tid, projectId: pid)
                        if let tid { tab = .chats; path = [.thread(tid)] } else { tab = .chats; path = [.draft(pid)] }
                    }
                }
                // [ios-screens] Routes de MobileScreensRouter.swift (push, replace, feuilles Git, projet ajouté).
                .onReceive(NotificationCenter.default.publisher(for: .mobileScreensPush)) { n in
                    guard let r = n.object as? MobileScreensRoute else { return }
                    if r.isSheet { screenSheet = r } else { pushExternal(.screen(r)) }
                }
                .onReceive(NotificationCenter.default.publisher(for: .mobileScreensReplace)) { n in
                    guard let r = n.object as? MobileScreensRoute else { return }
                    // [bots] `root`: an iPad sidebar row opens the route alone, like a thread row.
                    if path.isEmpty || n.userInfo?["root"] as? Bool == true { path = [.screen(r)] } else { path[path.count - 1] = .screen(r) }
                }
                .onReceive(NotificationCenter.default.publisher(for: .mobileScreensProjectAdded)) { n in
                    tab = .chats; path = [.draft(n.object as? String)]
                }
                // use-open-thread-pull-requests.ts : pastille PR d'une ligne de fil.
                .onReceive(NotificationCenter.default.publisher(for: .mobileOpenThreadPR)) { n in
                    guard let number = n.userInfo?["number"] as? UInt64 else { return }
                    MobileThreadPRLinks.openPullRequest(store: store, number: number, projectId: n.userInfo?["projectId"] as? String) { pr in
                        MobilePRRouter.shared.pending = pr
                        tab = .pullRequests
                    }
                })
            } label: {
                if phone { Label("Chats", systemImage: "bubble.left.and.bubble.right") }
                else { (tab == .chats ? Image(systemName: "text.bubble.fill") : MobileTabGlyph.symbol("text.bubble")).accessibilityLabel("Chats") }
            }
            Tab(value: MobileTab.pullRequests) {
                MobilePullRequestsTab(store: store).toolbar(phone ? .visible : .hidden, for: .tabBar).modifier(MobileDockInset(visible: dockVisible && !phone))
            } label: {
                if phone { Label("Pull requests", systemImage: "arrow.triangle.pull") }
                else { MobileTabGlyph.pullRequest.accessibilityLabel("Pull requests") }
            }
            Tab(value: MobileTab.usage) {
                MobileUsageScreen(store: store).toolbar(phone ? .visible : .hidden, for: .tabBar).modifier(MobileDockInset(visible: dockVisible && !phone))
            } label: {
                if phone { Label("Usage", systemImage: "chart.bar") }
                else { (tab == .usage ? Image(systemName: "chart.bar.fill") : MobileTabGlyph.symbol("chart.bar")).accessibilityLabel("Usage") }
            }
            Tab(value: MobileTab.settings) {
                MobileSettingsTab(store: store, onClose: { tab = .chats }).toolbar(.hidden, for: .tabBar).modifier(MobileDockInset(visible: dockVisible))
            } label: {
                MobileTabGlyph.symbol("gearshape").accessibilityLabel("Settings")
            }
            .hidden(phone) // iPhone : réglages par l'avatar, pas dans la barre
        }
        // Barre système masquée (sur chaque onglet) : iPhone, barre d'onglets de l'accueil (MobileHomeTabBar) ;
        // iPad, MobileTabDock (onglets + pastille "New chat").
        .modifier(MobileStandardTabBar(enabled: phone)) // iPhone : barre Liquid Glass standard, réduite au défilement
        .overlay { MSGlobalVoicePill() } // [ios-settings] dictée globale (T3 GlobalVoiceInputControl)
        .overlay(alignment: .bottom) {
            if phone {
                EmptyView() // barre système Liquid Glass (onglets ci-dessus)
            } else if dockVisible {
                MobileTabDock(selection: tabBinding, onCompose: compose, onComposeFrame: { composeFrame = $0 })
                    .overlay(alignment: .topLeading) { // [motion] source invisible du zoom "New chat"
                        Color.clear.frame(width: composeFrame.width, height: composeFrame.height)
                            .mobileZoomSource(.compose, cornerRadius: composeFrame.height / 2)
                            .offset(x: composeFrame.minX, y: composeFrame.minY)
                            .allowsHitTesting(false)
                    }
                    .frame(height: 128)
                    .ignoresSafeArea(edges: .bottom)
                    .transition(.opacity)
            }
        }
    }

    /// Chat choisi dans la liste plein écran : il s'ouvre par-dessus l'accueil, la liste se ferme.
    private func openFromChats(_ route: MobileRoute) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            tab = .chats
            path = [route]
        }
    }

    /// [ios-screens] Pile Chats ; sur iPad, liste en barre latérale et détail à droite.
    @ViewBuilder private var chatsColumn: some View {
                // [ios-screens] iPad : liste des fils en barre latérale, détail à droite (MobileScreensIPad.swift).
                MobileScreensIPadChatsSplit(active: MobileScreensIPad.split(sizeClass) && !MobileScreensNavigationSections.enabled(hiddenTabsRaw).isEmpty,
                                            detailPushed: !path.isEmpty, sidebar: {
                    NavigationStack {
                        MobileChatsListScreen(store: store, onOpen: { path = [.thread($0)] }, onCompose: compose, sidebar: true)
                    }
                }) {
                NavigationStack(path: $path) {
                    Group {
                        if MobileScreensNavigationSections.enabled(hiddenTabsRaw).isEmpty {
                            // [ios-screens] WorkspaceNoTabs.tsx : toutes les sections masquées.
                            MobileScreensWorkspaceNoTabs { paletteSheet = .settings("Navigation tabs") }
                                .navigationTitle("Navigation")
                                .navigationBarTitleDisplayMode(.inline)
                        } else if MobileScreensIPad.split(sizeClass) && MobileEnvironmentStore.shared.saved.isEmpty && !store.isConnected {
                            MobileScreensWorkspaceEmptyDetail(tab: .chats, onNewThread: compose, onAddConnection: { showSettings() })
                                .navigationTitle("")
                                .toolbar {
                                    ToolbarItem(placement: .topBarTrailing) {
                                        Button(action: compose) { Image(systemName: "plus") }.accessibilityLabel("New chat").accessibilityIdentifier("fd.sidebar.newThread")
                                    }
                                }
                        } else if MobileScreensIPad.split(sizeClass) {
                            // iPad : même accueil que l'iPhone dans le détail, la barre latérale garde la liste.
                            MobileHomeScreen(store: store, voice: voice, projectId: homeProjectId)
                                .id(homeGeneration)
                        } else {
                            // Accueil (style app Claude) : nouveau chat, liste des chats en page plein écran (bouton menu).
                            MobileHomeScreen(store: store, voice: voice, projectId: homeProjectId,
                                             onMenu: { chatsOpen = true },
                                             bottomInset: 0)
                                .id(homeGeneration)
                        }
                    }
                        .navigationDestination(for: MobileRoute.self) { route in
                            Group { // [ios-screens] iPad : bouton de la barre latérale dans l'en-tête (MobileScreensSidebarToggleItem)
                            switch route {
                            case .thread(let id):
                                // [ios-misc] Une autre route .thread remplace la vue (Watch live d'un workflow).
                                // [bots] A bot's home thread, opened from a link, search or a notification, shows its bot page.
                                if let botId = MobileBotsData.botId(forHomeThread: id, store: store) {
                                    MobileBotPage(store: store, botId: botId, initialTab: .conversation)
                                } else if let reason = MobileThreadBRouteState.shared.reason(threadId: id, store: store) {
                                    MobileThreadBUnavailableScreen(store: store, threadId: id, reason: reason) // [threads-B]
                                } else {
                                MobileScreensRenderGuard(title: "This screen couldn't be displayed") { // [ios-screens] RenderErrorBoundary
                                    MobileShellView(store: store, voice: voice, embeddedThreadId: id, embedded: true).id(id)
                                }
                                }
                            case .chooseProject:
                                MobileChooseProjectScreen(store: store) { path.append(.draft($0)) }
                            case .draft(let pid):
                                MobileShellView(store: store, voice: voice, embeddedProjectId: pid, embedded: true)
                            case .screen(let r): // [ios-screens] MobileScreensRouter.swift
                                MobileScreensDestination(store: store, route: r) { path = [] }
                            }
                            }
                            .modifier(MobileScreensSidebarToggleItem())
                            // [motion] Standard push for a route the app opened by itself (MobileLaunchRoute.zoomID).
                            .mobileZoomDestination(MobileLaunchRoute.zoomID(for: route))
                        }
                }
                } // [ios-screens] MobileScreensIPadChatsSplit
                // [threads-B1] partage entrant (fichier ouvert dans Fondation, fondation://share?text=) : « Start a task ».
                .onOpenURL { url in
                    if MobileAppShortcuts.open(url) { return } // [ios-parity2] widgets et raccourcis de l'icône
                    // [w4] T3 prompt-links : brouillon prérempli depuis un lien (jamais envoyé seul).
                    if let r = W4PromptLinks.parse(url) {
                        Task {
                            await W4PromptLinks.open(r, store: store, openDraft: { pid in tab = .chats; path = [.draft(pid)] },
                                                     clone: { tab = .chats; path = [.screen(.addProject)] })
                        }
                        return
                    }
                    if MobileThreadB1ShareInbox.shared.handle(url: url) { compose() }
                }
                .task {
                    MobileThreadB1ShareInbox.shared.seedFromTestHook()
                    if MobileThreadB1ShareInbox.shared.current != nil { compose() }
                }
    }

    /// T3 cache la barre d'onglets sur les écrans poussés de Chats (thread, Choose project, brouillon).
    // T3 : le dock disparaît sur un écran poussé (thread, page de réglages).
    private var dockVisible: Bool {
        tab != .settings && !(tab == .chats && !path.isEmpty && !topLevelScreenOnTop) && MobileDockState.shared.pushed == 0
    }

    /// iPhone hides the Settings tab (`.hidden(phone)`). Selecting a hidden tab trips a UIKit assertion
    /// (`-[_UITabModel _setSelectedItem:]`, SIGABRT), so on iPhone settings open full screen, as from the avatar.
    private func showSettings() {
        if phone { phoneSettingsOpen = true } else { tab = .settings }
    }

    /// Le faux onglet "New chat" ne se sélectionne jamais : il ouvre le brouillon New chat dans Chats.
    private var tabBinding: Binding<MobileTab> {
        Binding(get: { tab }, set: { new in
            if new == .compose { compose() } else { tab = new }
        })
    }

    private var activeThreadId: String? {
        guard tab == .chats, case .thread(let id)? = path.last else { return nil }
        // [bots] A home thread shown as a bot page gets no thread commands (Continue elsewhere, Share).
        guard MobileBotsData.botId(forHomeThread: id, store: store) == nil else { return nil }
        return id
    }

    /// [ios-misc] Actions de la palette de commandes (CommandPalette.tsx).
    private func runPalette(_ action: MobilePaletteAction) {
        switch action {
        case .compose: compose()
        case .newThread(let pid): tab = .chats; path = [.draft(pid)]
        case .addProject: tab = .chats; path.append(.screen(.addProject)) // [ios-screens] route poussée comme T3
        case .tab(let t): if t == "usage" { tab = .usage } else { showSettings() }
        case .settings(let title): paletteSheet = .settings(title)
        case .openThread(let id):
            tab = .chats
            // [bots] A bot's home thread opens on its bot page.
            if let botId = MobileBotsData.botId(forHomeThread: id, store: store) { path = [.screen(.bot(id: botId))] } else { path = [.thread(id)] }
        case .triage: Task { await MobileScreensTriage.start(store: store) } // [ios-screens] MobileScreensTriage.swift
        case .threadCommand(let c):
            guard let tid = activeThreadId else { return }
            switch c {
            case "agents": paletteSheet = .agents(tid)
            case "continueElsewhere": paletteSheet = .handoff(tid) // [ios-screens] T3 ThreadHandoff
            case "shareWithGuest": paletteSheet = .guestShare(tid) // [ios-screens] T3 ThreadGuestShare
            case "copyThreadReference": MobileThreadReference.copy(store: store, threadId: tid)
            default: NotificationCenter.default.post(name: .mobilePaletteCommand, object: c)
            }
        }
    }

    /// Écran du haut remplacé par un fil (fork, brouillon devenu fil). `instant` : brouillon dont le premier
    /// message vient de créer le fil, remplacé sans animation (même contenu) et seulement s'il est encore affiché.
    private func replaceTopThread(_ n: Notification) {
        guard let id = n.object as? String else { return }
        let instant = n.userInfo?["instant"] as? Bool == true
        // Premier message envoyé depuis l'accueil : le fil s'ouvre par-dessus (l'accueil reste dessous).
        if instant, path.isEmpty {
            guard tab == .chats else { return }
            path = [.thread(id)]
            return
        }
        if instant { guard case .draft? = path.last else { return } }
        var t = Transaction()
        t.disablesAnimations = instant
        if let top = path.last { MobileLaunchRoute.inheritTransition(from: top, to: .thread(id)) }
        withTransaction(t) { if path.isEmpty { path = [.thread(id)] } else { path[path.count - 1] = .thread(id) } }
    }

    /// Lien entrant (notification, Open thread, route d'écran) : remplace l'écran d'ouverture automatique.
    private func pushExternal(_ route: MobileRoute) {
        tab = .chats
        MobileLaunchRoute.push(route, onto: &path)
    }

    /// Nouveau chat : l'accueil lui-même (il porte la pastille du projet). Un partage entrant garde
    /// « Choose project », qui réserve le partage au projet choisi.
    private func compose() {
        if tab != .chats { composing = true }
        withAnimation(MobileMotion.spring) { chatsOpen = false }
        tab = .chats
        if MobileThreadB1ShareInbox.shared.current != nil { path = [.chooseProject]; return }
        if !path.isEmpty { path = [] }
    }

    /// FONDATION_THREAD ouvre directement le thread ; FONDATION_TAB=prs|usage|settings|new choisit l'écran.
    private func applyDebugEnvironment() {
        let d = UserDefaults.standard
        if let t = d.string(forKey: "FONDATION_THREAD") ?? ProcessInfo.processInfo.environment["FONDATION_THREAD"], path.isEmpty {
            path = [.thread(t)]
        }
        if let r = MobileScreens.debugRoute(threadId: { if case .thread(let t)? = path.last { return t } else { return nil } }()) {
            if r.isSheet { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { screenSheet = r } } else { path.append(.screen(r)) }
        }
        MobileScreensA11yDump.scheduleIfRequested() // [ios-screens] réglage de test FONDATION_A11Y_DUMP
        switch d.string(forKey: "FONDATION_TAB") {
        case "prs": tab = .pullRequests
        case "usage": tab = .usage
        case "settings": showSettings()
        case "new": path = [.chooseProject]
        default: break
        }
    }
}

// MARK: - Onglet Chats (HomeScreen + ThreadListV2)

struct MobileChatsScreen: View {
    @Bindable var store: FondationStoreViewModel
    let onOpen: (String) -> Void
    let onCompose: () -> Void
    @State private var query = ""
    @State private var searching = false
    @State private var projectScope = "all"
    @AppStorage("fondation.mobile.shelf.snoozed") private var snoozedExpanded = false
    @AppStorage("fondation.mobile.shelf.settled") private var settledExpanded = false

    var body: some View {
        let model = MobileChatsModel(shell: store.shell, settled: store.settledThreads, scope: projectScope, query: query)
        List {
            if store.shell == nil {
                VStack(spacing: 8) {
                    Text("Loading environments").font(.scaled(18, weight: .bold)).foregroundStyle(T3M.fg)
                    Text("Checking saved environments on this device.").font(.scaled(14)).foregroundStyle(T3M.muted)
                        .multilineTextAlignment(.center)
                    ProgressView().padding(.top, 20)
                }
                .padding(.horizontal, 50)
                .frame(maxWidth: .infinity).padding(.top, 230)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
            } else {
                filterChips
                rows(model.active, last: model.snoozed.isEmpty && model.settled.isEmpty)
                if !model.snoozed.isEmpty {
                    shelf("Snoozed", count: model.snoozed.count, expanded: $snoozedExpanded)
                    if snoozedExpanded { rows(model.snoozed, last: true, faded: true) }
                }
                if model.settledCount > 0 {
                    shelf("Settled", count: model.settledCount, expanded: $settledExpanded)
                    if settledExpanded { rows(model.settled, last: true, faded: true, settled: true) }
                }
                if model.active.isEmpty && model.snoozed.isEmpty && model.settledCount == 0 {
                    Text(query.isEmpty ? "No threads yet" : "No matching threads")
                        .font(.scaled(14)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity).padding(.top, 80)
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(T3M.screen.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, 1)
        .mobileSearch(text: $query, isPresented: $searching, prompt: "Search threads")
        .refreshable { await store.refreshShell(); await store.refreshSettledThreads() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(T3M.screen, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { MobileBrandTitle() }.withoutGlass()
            // WorkspaceToolbar.tsx : onglets flottants, donc "New chat" est dans la barre d'onglets (MobileTabDock)
            // et l'en-tête ne garde que la loupe.
            ToolbarItem(placement: .topBarTrailing) {
                Button { searching = true } label: { Image(systemName: "magnifyingglass").foregroundStyle(T3M.fg) }
                    .accessibilityLabel("Search")
            }
        }
        .task(id: settledExpanded) {
            if settledExpanded && store.settledThreads.isEmpty { await store.refreshSettledThreads() }
        }
    }

    /// ThreadListFilters.tsx : puces "All environments" / "All projects" sous le titre.
    private var filterChips: some View {
        let projectName = store.shell?.projects.first { $0.id == projectScope }?.name
        return HStack(spacing: 8) {
            Menu {
                Button { } label: { Label("All environments", systemImage: "checkmark") }
                if let env = store.shell?.environment { Button(env.name) { } }
            } label: {
                chip("All environments")
            }
            .accessibilityLabel("Filter threads by environment")
            Menu {
                Picker("Project", selection: $projectScope) {
                    Text("All projects").tag("all")
                    ForEach(store.userProjects) { p in Text(p.name).tag(p.id) }
                }
                .pickerStyle(.inline)
            } label: {
                chip(projectName ?? "All projects")
            }
            .accessibilityLabel("Filter threads by project")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 2)
        .padding(.bottom, 10)
        .listRowInsets(EdgeInsets())
        .listRowBackground(T3M.screen)
        .listRowSeparator(.hidden)
    }

    private func chip(_ title: String) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.scaled(15)).lineLimit(1)
            Image(systemName: "chevron.down").font(.scaled(11, weight: .semibold))
        }
        .foregroundStyle(T3M.muted)
        .padding(.horizontal, 11)
        .frame(height: 29)
        .background(T3.hex(0x1F1F1F), in: Capsule())
        .overlay(Capsule().stroke(T3.hex(0x2A2A2A), lineWidth: 1))
    }

    private var filterMenu: some View {
        Menu {
            Section("Environment") {
                Button { } label: { Label("All environments", systemImage: "checkmark") }
                if let env = store.shell?.environment { Button(env.name) { } }
            }
            Section("Project") {
                Picker("Project", selection: $projectScope) {
                    Text("All projects").tag("all")
                    ForEach(store.userProjects) { p in Text(p.name).tag(p.id) }
                }
                .pickerStyle(.inline)
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("Filter threads")
    }

    @ViewBuilder
    private func rows(_ threads: [MobileThreadRowData], last: Bool, faded: Bool = false, settled: Bool = false) -> some View {
        ForEach(threads) { row in
            Button { onOpen(row.thread.id) } label: {
                MobileThreadRow(data: row, faded: faded)
                    .equatable()
            }
            .buttonStyle(MobileRowPressStyle())
            .listRowInsets(EdgeInsets())
            .listRowBackground(T3M.screen)
            .listRowSeparator(.hidden)
            .accessibilityLabel(row.accessibilityLabel)
            .accessibilityHint(settled ? "Opens the thread. Swipe right to un-settle." : row.isSnoozed ? "Opens the thread. Swipe right to wake." : "Opens the thread. Swipe right to settle, left to snooze.")
            // [swipe-ios26] Primary action leads (full swipe), Snooze trails.
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if settled {
                    Button { Task { await store.settleThread(row.thread.id, settled: false) } } label: {
                        Label("Un-settle", systemImage: "arrow.uturn.backward")
                    }
                    .tint(MobileSwipeTint.neutral).labelStyle(.iconOnly)
                } else if row.isSnoozed {
                    Button { Task { await store.snoozeThread(row.thread.id, until: nil) } } label: {
                        Label("Wake", systemImage: "alarm")
                    }
                    .tint(MobileSwipeTint.wake).labelStyle(.iconOnly)
                } else {
                    Button { Task { await store.settleThread(row.thread.id) } } label: {
                        Label("Settle", systemImage: "checkmark")
                    }
                    .tint(MobileSwipeTint.settle).labelStyle(.iconOnly)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                if !settled && !row.isSnoozed {
                    Button { Task { await store.snoozeThread(row.thread.id, until: Date().addingTimeInterval(3600)) } } label: {
                        Label("Snooze", systemImage: "clock")
                    }
                    .tint(MobileSwipeTint.snooze).labelStyle(.iconOnly)
                }
            }
            .contextMenu { contextMenu(row, settled: settled) }
        }
    }

    @ViewBuilder
    private func contextMenu(_ row: MobileThreadRowData, settled: Bool) -> some View {
        let t = row.thread
        if settled {
            Button { Task { await store.settleThread(t.id, settled: false) } } label: { Label("Un-settle", systemImage: "arrow.uturn.backward") }
        } else if row.isSnoozed {
            Button { Task { await store.snoozeThread(t.id, until: nil) } } label: { Label("Wake thread", systemImage: "clock") }
        } else {
            Button { Task { await store.settleThread(t.id) } } label: { Label("Settle", systemImage: "checkmark") }
            Menu {
                Button("In 1 hour") { Task { await store.snoozeThread(t.id, until: Date().addingTimeInterval(3600)) } }
                Button("Tomorrow") { Task { await store.snoozeThread(t.id, until: Date().addingTimeInterval(86_400)) } }
                Button("Next week") { Task { await store.snoozeThread(t.id, until: Date().addingTimeInterval(7 * 86_400)) } }
            } label: { Label("Snooze until", systemImage: "clock") }
        }
        Button { Task { await store.updateThread(threadId: t.id, pinned: !(t.pinned == true)) } } label: {
            Label(t.pinned == true ? "Unpin" : "Pin", systemImage: t.pinned == true ? "pin.slash" : "pin")
        }
        Button { MobileCopy.copy(t.title) } label: { Label("Copy thread", systemImage: "text.bubble") }
        Button { MobileCopy.copy(t.id) } label: { Label("Copy thread ID", systemImage: "doc.on.doc") }
    }

    private func shelf(_ label: String, count: Int, expanded: Binding<Bool>) -> some View {
        Button { withAnimation(MobileMotion.snappy) { expanded.wrappedValue.toggle() } } label: {
            HStack(spacing: 8) {
                Text(label).font(.scaled(13, weight: .medium)).frame(maxWidth: .infinity, alignment: .leading)
                Text("\(count)").font(.scaled(13).monospacedDigit())
                Image(systemName: "chevron.down").font(.scaled(12))
                    .rotationEffect(.degrees(expanded.wrappedValue ? 0 : -90))
            }
            .foregroundStyle(T3M.muted)
            .padding(.horizontal, 20)
            .frame(minHeight: 32)
            .padding(.top, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .listRowBackground(T3M.screen)
        .listRowSeparator(.hidden)
        .accessibilityLabel("\(count) \(label.lowercased()) thread\(count == 1 ? "" : "s")")
        .accessibilityHint(expanded.wrappedValue ? "Collapses the \(label.lowercased()) threads." : "Expands the \(label.lowercased()) threads.")
    }
}

/// Bulle du compte Fondation Connect (en-tête des fils) : initiales du profil, sinon icône personne.
/// Taille du bouton loupe voisin ; le verre vient de la barre de navigation (cible 44 pt).
struct MobileAccountBubble: View {
    @State private var account = AccountStore.shared

    private var initials: String {
        guard account.isSignedIn, let p = account.profile else { return "" }
        return T3.monogram(p.displayName.isEmpty ? p.email : p.displayName)
    }

    var body: some View {
        ZStack {
            if account.isSignedIn, let photo = account.avatarImage {
                // Photo du compte (synchronisée par etag depuis le service).
                Image(decorative: photo, scale: 1).resizable().interpolation(.high).scaledToFill()
                    .frame(width: 28, height: 28).clipShape(Circle())
            } else if initials.isEmpty {
                Image(systemName: "person.crop.circle").font(.scaled(19, weight: .regular)).foregroundStyle(T3M.fg)
            } else {
                Circle().fill(T3M.primary.opacity(0.9)).frame(width: 28, height: 28)
                Text(initials).font(.scaled(12, weight: .semibold)).foregroundStyle(T3M.onPrimary)
                    .minimumScaleFactor(0.7).lineLimit(1)
            }
        }
        .frame(width: 28, height: 28)
        .contentShape(Circle())
    }
}

/// Titre de marque (CompactBrandTitle.tsx) : mot-symbole, suffixe 21 pt moyen, badge de stade.
struct MobileBrandTitle: View {
    /// [w4] T3 CompactBrandTitle : « <produit>, <onglet> », l'onglet affiché suit la navigation.
    var tabTitle = "Threads"
    var body: some View {
        HStack(spacing: 5) {
            // T3 : mot-symbole "T3" plein + "Code" 21 pt moyen atténué ; version production sans badge de stade.
            Text("Fondation")
                .font(.scaled(20, weight: .heavy))
                .kerning(-0.6)
                .foregroundStyle(T3M.fg)
            Text("Ultra")
                .font(.scaled(21, weight: .medium))
                .kerning(-0.5)
                .foregroundStyle(T3M.muted)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Self.product), \(tabTitle)")
        .accessibilityAddTraits(.isHeader)
    }
    static let product = "Fondation"
}

/// Tri et filtrage hors du body des lignes : calculé une fois par rendu de la liste.
struct MobileChatsModel {
    var active: [MobileThreadRowData] = []
    var snoozed: [MobileThreadRowData] = []
    var settled: [MobileThreadRowData] = []
    var settledCount = 0

    init(shell: ShellSnapshot?, settled settledThreads: [ThreadSummary], scope: String, query: String) {
        guard let shell else { return }
        var names: [String: String] = [:]
        for p in shell.projects { names[p.id] = p.name }
        let machine: String? = shell.environment.name
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func keep(_ t: ThreadSummary) -> Bool {
            t.isSideChat != true && (scope == "all" || t.projectId == scope)
                && (q.isEmpty || t.title.lowercased().contains(q) || (t.branch?.lowercased().contains(q) ?? false))
        }
        func data(_ t: ThreadSummary) -> MobileThreadRowData {
            MobileThreadRowData(thread: t, projectName: names[t.projectId], machine: machine, nowMs: now)
        }
        let visible = shell.activeThreads.filter(keep)
        let sleeping = visible.filter { ($0.snoozedUntilMs ?? 0) > now }
        let awake = visible.filter { ($0.snoozedUntilMs ?? 0) <= now }
        active = (awake.filter { $0.pinned == true } + awake.filter { $0.pinned != true }).map(data)
        snoozed = sleeping.map(data)
        settled = settledThreads.filter(keep).map(data)
        settledCount = q.isEmpty && scope == "all" ? max(Int(shell.settledCount), settled.count) : settled.count
    }
}

/// Statut d'une ligne (STATUS_LABEL_BY_STATUS dans thread-list-v2-items.tsx).
struct MobileRowStatus: Equatable {
    let label: String
    let symbol: String
    let color: Color

    static func of(_ t: ThreadSummary, nowMs: Int64) -> MobileRowStatus? {
        if t.waitsOnApproval { return .init(label: "Approval", symbol: "exclamationmark.shield", color: T3M.warning) }
        if t.runState.isAwaitingInput || t.pendingRequestKind == "user_input" { return .init(label: "Input", symbol: "questionmark.bubble", color: T3M.indigo) }
        if t.runState.kind == "starting" { return .init(label: "Setting up", symbol: "circle.dashed", color: T3M.sky) }
        if t.runState.isWorking { return .init(label: "Working", symbol: "circle.dashed", color: T3M.sky) }
        if t.runState.isPausedLimit { return .init(label: "Limited", symbol: "exclamationmark.circle", color: T3M.warning) }
        if t.runState.kind == "failed" || t.runState.kind == "error" {
            return .init(label: "Failed", symbol: "exclamationmark.circle", color: T3M.danger)
        }
        if t.runState.kind == "completed" && nowMs - t.updatedAtMs < 120_000 {
            return .init(label: "Done", symbol: "checkmark.circle", color: T3M.emerald)
        }
        return nil
    }
}

struct MobileThreadRowData: Identifiable, Equatable {
    let thread: ThreadSummary
    let projectName: String?
    let machine: String?
    let status: MobileRowStatus?
    let timeLabel: String
    let isSnoozed: Bool
    var id: String { thread.id }

    init(thread: ThreadSummary, projectName: String?, machine: String?, nowMs: Int64) {
        self.thread = thread
        self.projectName = projectName
        self.machine = machine
        status = MobileRowStatus.of(thread, nowMs: nowMs)
        timeLabel = T3.relative(thread.updatedAtMs)
        isSnoozed = (thread.snoozedUntilMs ?? 0) > nowMs
    }

    var accessibilityLabel: String {
        var parts = [thread.title, projectName ?? "No project"]
        if let s = status { parts.append(s.label) } else { parts.append(timeLabel) }
        return parts.joined(separator: ", ")
    }
}

/// Ligne de thread (ThreadRowLines, mise en page mobile par défaut) :
/// haut = icône + projet … statut ou heure ; milieu = titre 16 pt moyen ; bas = branche mono · machine, agent à droite.
struct MobileThreadRow: View, Equatable {
    let data: MobileThreadRowData
    var faded = false

    var body: some View {
        let t = data.thread
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if let name = data.projectName { MobileScreensProjectIcon(projectId: t.projectId, name: name, size: 20) } else { NoProjectGlyph(size: 20) }
                Text(data.projectName ?? "No project")
                    .font(.scaled(13))
                    .foregroundStyle(T3M.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if t.pinned == true {
                    Image(systemName: "pin").font(.scaled(11)).foregroundStyle(T3M.tertiary)
                }
                if let s = data.status {
                    HStack(spacing: 4) {
                        Image(systemName: s.symbol).font(.scaled(13, weight: .semibold))
                        Text(s.label).font(.scaled(13, weight: .bold))
                    }
                    .foregroundStyle(s.color)
                } else {
                    Text(data.timeLabel).font(.scaled(13)).foregroundStyle(T3M.tertiary)
                }
            }
            .frame(minHeight: 20)
            Text(t.title)
                .font(.scaled(16, weight: faded ? .regular : .medium))
                .foregroundStyle(T3M.fg)
                .lineLimit(1)
                .threadTitleFade(t.title)
                .frame(minHeight: 23, alignment: .leading)
            HStack(spacing: 4) {
                if let branch = t.branch, !branch.isEmpty {
                    Text(branch).font(.scaled(13, design: .monospaced)).lineLimit(1)
                    Text("·")
                }
                if let m = data.machine { Text(m).lineLimit(1) }
                if t.worktreePath?.isEmpty == false {
                    Image(systemName: "rectangle.split.3x1").font(.scaled(10))
                }
                Spacer(minLength: 8)
                MobileInstanceLogo(instanceId: t.providerInstanceId, size: 16).opacity(0.8)
            }
            .font(.scaled(13))
            .foregroundStyle(T3M.tertiary)
            .frame(minHeight: 17)
        }
        .opacity(faded ? 0.55 : 1)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(T3M.border).frame(height: 1).padding(.leading, 20)
        }
        .contentShape(Rectangle())
    }
}

struct MobileRowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? T3M.card : Color.clear)
    }
}

// MARK: - En-tête de l'écran de thread (ThreadHeader / capture App Store "chat")

/// Barre native : retour système, titre + sous-titre "<projet> · <machine>", groupe terminal / fichiers / git.
/// La barre d'onglets se cache sur l'écran poussé, comme dans T3.
struct MobileEmbeddedChrome: ViewModifier {
    let enabled: Bool
    let title: String
    let subtitle: String
    let isDraft: Bool
    let terminalActive: Bool
    let filesActive: Bool
    let onTerminal: () -> Void
    let onFiles: () -> Void
    let onGit: () -> Void
    var branch: String = ""
    /// Contenu réel du menu "Git controls" (MobileThreadGitMenuItems) ; nil = menu de repli.
    var gitItems: AnyView? = nil
    /// En-tête redessiné : projet (badge), machine et état du fil sous le titre.
    var projectName: String? = nil
    var machine: String? = nil
    var working = false
    var connected = true
    /// Écran « New chat » du téléphone : retour seul, sans titre (la salutation fait office de titre)
    /// ni terminal / Git / fichiers, qui reviennent une fois le fil lancé.
    var minimal = false
    /// Offline-first: a thread whose title is not known yet (nothing cached) shows a placeholder, never "New chat".
    var titleLoading = false
    /// E2E contract: run state kind of the open thread (`fd.thread.status` value).
    var runStateKind = ""
    /// [ios-threads] DraftThreadHeader.tsx : sur un brouillon, terminal et Git demandent un fil enregistré.
    @State private var draftNeedsThread = false
    @Environment(\.horizontalSizeClass) private var sizeClass

    @ViewBuilder private var terminalItems: some View {
        Button(action: { if isDraft { draftNeedsThread = true } else { onTerminal() } }) {
            Label { Text("Open new terminal"); Text("Start another shell for this thread") } icon: { Image(systemName: "plus") }
        }
        Button {} label: {
            Label { Text("No project scripts"); Text("This project has no saved scripts yet") } icon: { Image(systemName: "play") }
        }
        .disabled(true)
    }

    @ViewBuilder private var gitMenuItems: some View {
        if let gitItems { gitItems } else {
            if !branch.isEmpty {
                Button(action: onGit) {
                    Label { Text(branch); Text("Repository worktrees") } icon: {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                    }
                }
            }
            Button(action: onGit) {
                Label { Text("Review changes"); Text("Turn diffs and worktree changes") } icon: { Image(systemName: "text.bubble") }
            }
            Button(action: onGit) { Label("More", systemImage: "ellipsis") }
        }
    }

    func body(content: Content) -> some View {
        if enabled {
            content
                .alert("Available after the first message", isPresented: $draftNeedsThread) {
                    Button("OK", role: .cancel) {}
                } message: { Text("This action needs a saved thread.") }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .tabBar)
                .modifier(MobileGlassNavBar(translucent: !minimal)) // thread: clear header, the chat scrolls under it
                .toolbar {
                    if !minimal { ToolbarItem(placement: .principal) {
                        MobileThreadHeaderTitle(title: title, subtitle: subtitle, projectName: projectName,
                                                machine: machine, working: working, connected: connected,
                                                titleLoading: titleLoading)
                            .accessibilityIdentifier("fd.thread.title") // E2E contract
                            // E2E contract: status of the open thread, a container around the title element.
                            .accessibilityElement(children: .contain)
                            .e2eMarker("fd.thread.status", value: runStateKind)
                    } }
                    if enabled && !minimal { // [ios-threads] brouillon aussi (DraftThreadHeader.tsx)
                        // ThreadHeader.tsx : menus [Terminal, Git controls] puis action "Open files" (même groupe).
                        if MobileScreensIPad.split(sizeClass) {
                            ToolbarItemGroup(placement: .topBarTrailing) {
                                Menu { terminalItems } label: { MobileThreadToolbarGlyph(symbol: "terminal") }
                                    .accessibilityLabel("Terminal")
                                Menu { gitMenuItems } label: { MobileThreadToolbarGlyph(symbol: "arrow.triangle.branch") }
                                    .accessibilityLabel("Git controls")
                                // The zoom source wraps the fixed square frame: around the bare glyph, its 18 pt clip cut
                                // the folder's corners off and the icon read as a broken rectangle.
                                Button(action: onFiles) { MobileThreadToolbarGlyph(symbol: filesActive ? "folder.fill" : "folder").mobileZoomSource(.preview("panel"), cornerRadius: 8) } // [motion]
                                    .accessibilityLabel(filesActive ? "Close files" : "Open files")
                            }
                        } else {
                            // iPhone: one "more" menu (Files, Terminal, Git) in place of the three-icon capsule,
                            // so the title keeps the width.
                            ToolbarItem(placement: .topBarTrailing) {
                                Menu {
                                    Button(action: onFiles) {
                                        Label(filesActive ? "Close files" : "Files", systemImage: filesActive ? "folder.fill" : "folder")
                                    }
                                    Section("Terminal") { terminalItems }
                                    Section("Git") { gitMenuItems }
                                } label: {
                                    // An image, not Text(Image): as text, the symbol was exposed as a clipped "More"
                                    // (XCUITest audit, E2E G3).
                                    Image(systemName: "ellipsis")
                                        .font(.scaled(16, weight: .regular))
                                        .foregroundStyle(T3M.fg)
                                }
                                    .accessibilityLabel("Thread actions")
                                    .accessibilityIdentifier("fd.thread.menu") // E2E contract
                                    .accessibilityHint("Files, terminal and Git")
                            }
                        }
                        // iPhone : nouveau chat depuis un fil (retour sur l'accueil, style app Claude).
                        if !isDraft && !MobileScreensIPad.split(sizeClass) {
                            MobileToolbarGap()
                            ToolbarItem(placement: .topBarTrailing) {
                                Button { NotificationCenter.default.post(name: Notification.Name("fondation.command"), object: "compose") } label: {
                                    MobileBarTextGlyph(symbol: "square.and.pencil", size: 15, weight: .medium)
                                }
                                .accessibilityLabel("New chat")
                                .accessibilityIdentifier("fd.sidebar.newThread") // E2E contract
                            }
                        }
                    }
                }
        } else {
            content
        }
    }
}

/// Glyph of the thread toolbar group (Terminal, Git, Files): one size, weight and square frame, so the
/// three symbols share an optical size and spacing in their capsule.
struct MobileThreadToolbarGlyph: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.scaled(16, weight: .regular))
            .imageScale(.medium)
            .foregroundStyle(T3M.fg)
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
    }
}

/// Symbol of a pushed screen's bar button, drawn as text (`Text(Image)`). A label that is an `Image`
/// becomes a UIKit image item, which iOS 27 moves into the floating side bar on the iPhone Duo layout and
/// which does not show there on the thread screen (nor does the system back button); a text item stays
/// in the navigation bar and renders on every layout.
struct MobileBarTextGlyph: View {
    let symbol: String
    var size: CGFloat = 16
    var weight: Font.Weight = .regular

    var body: some View {
        Text(Image(systemName: symbol))
            .font(.scaled(size, weight: weight))
            .foregroundStyle(T3M.fg)
    }
}

extension ToolbarContent {
    /// Pas de fond Liquid Glass partagé (titre de marque T3 posé à nu dans la barre).
    @ToolbarContentBuilder
    func withoutGlass() -> some ToolbarContent {
        if #available(iOS 26.0, *) { self.sharedBackgroundVisibility(.hidden) } else { self }
    }
}

/// T3 sépare le bouton "New chat" (separateBackground) du menu de filtre.
struct MobileToolbarGap: ToolbarContent {
    var body: some ToolbarContent {
        if #available(iOS 26.0, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
    }
}

extension View {
    /// Recherche T3 : champ masqué tant que le bouton loupe n'est pas touché (pas de tiroir permanent).
    @ViewBuilder
    func mobileSearch(text: Binding<String>, isPresented: Binding<Bool>, prompt: String = "Search") -> some View {
        if isPresented.wrappedValue || !text.wrappedValue.isEmpty {
            self.searchable(text: text, isPresented: isPresented, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
        } else {
            self
        }
    }
}

/// Glyphe "pull request" de T3 (PULL_REQUEST_ICON) rendu une fois en image modèle pour la barre d'onglets.
@MainActor
enum MobileTabGlyph {
    private static var cache: [String: Image] = [:]
    /// Symbole SF figé en image modèle : la barre d'onglets ne lui applique pas la variante pleine (T3 garde le trait).
    static func symbol(_ name: String) -> Image {
        if let i = cache[name] { return i }
        let cfg = UIImage.SymbolConfiguration(pointSize: 19, weight: .regular)
        let img = UIImage(systemName: name, withConfiguration: cfg).map { Image(uiImage: $0.withRenderingMode(.alwaysTemplate)) } ?? Image(systemName: name)
        cache[name] = img
        return img
    }
    static let pullRequest: Image = {
        let renderer = ImageRenderer(content: T3Icon(name: .pullRequests, size: 24, color: .black, strokeScale: 0.85).frame(width: 26, height: 26))
        renderer.scale = 3
        if let ui = renderer.uiImage { return Image(uiImage: ui.withRenderingMode(.alwaysTemplate)) }
        return Image(systemName: "arrow.triangle.pull")
    }()
}


// MARK: - New chat

/// Choix du projet et du focus pour le bouton "New chat" (+).
@MainActor
enum MobileNewChat {
    /// Projet du filtre de la liste des chats (nil : « All projects »), tenu à jour par MobileChatsListScreen.
    static var filterProjectId: String?
    /// Posé par le bouton : le brouillon qui s'ouvre donne le clavier à son composer, une seule fois.
    static var focusComposer = false

    /// Projet filtré, sinon dernier projet utilisé (comme l'accueil), sinon « Just chat » (nil).
    static var projectId: String? { filterProjectId ?? MobileLaunchRoute.newChatProjectId }

    static func takeFocusRequest() -> Bool {
        defer { focusComposer = false }
        return focusComposer
    }
}


// MARK: - Barre d'onglets T3 avec pastille "New chat" (WorkspaceTabDock.ios.tsx)

/// T3 dessine une UITabBar autonome (flottante, Liquid Glass) réduite à droite de 64 pt, et pose à côté
/// un bouton verre "New chat" (plus) aligné sur la rangée d'onglets. SwiftUI ne sait pas
/// placer ce bouton à côté de la barre de TabView : la TabView garde la navigation, sa barre est masquée,
/// et cette vue UIKit native la remplace.
struct MobileTabDock: UIViewRepresentable {
    @Binding var selection: MobileTab
    let onCompose: () -> Void
    var onComposeFrame: (CGRect) -> Void = { _ in } // [motion]

    func makeUIView(context: Context) -> MobileTabDockView {
        let v = MobileTabDockView()
        v.onSelect = { selection = $0 }
        v.onCompose = onCompose
        v.onComposeFrame = onComposeFrame
        return v
    }

    func updateUIView(_ v: MobileTabDockView, context: Context) {
        v.onSelect = { selection = $0 }
        v.onCompose = onCompose
        v.select(selection)
    }
}

final class MobileTabDockView: UIView, UITabBarDelegate {
    private final class DockTabBar: UITabBar {
        var onRowLayout: ((CGRect) -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            // Rangée réelle des boutons d'onglet (sans la copie agrandie de la loupe de verre).
            let buttons = controls(in: self).filter {
                let size = convert($0.bounds, from: $0).size
                return abs(size.width - $0.bounds.width) < 1 && abs(size.height - $0.bounds.height) < 1
            }
            let row = buttons.reduce(CGRect.null) { $0.union(convert($1.bounds, from: $1)) }
            if !row.isNull { onRowLayout?(row) }
        }
        private func controls(in view: UIView) -> [UIView] {
            view.subviews.filter { !$0.isHidden }.flatMap { $0 is UIControl ? [$0] : controls(in: $0) }
        }
    }

    /// Settings n'est plus dans le dock : la bulle du compte de l'en-tête des fils l'ouvre.
    static let tabs: [MobileTab] = [.chats, .pullRequests, .usage]
    var onSelect: (MobileTab) -> Void = { _ in }
    var onCompose: () -> Void = {}
    var onComposeFrame: (CGRect) -> Void = { _ in } // [motion] source SwiftUI du zoom
    private let tabBar = DockTabBar()
    private let composeButton = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        overrideUserInterfaceStyle = .dark
        tabBar.itemPositioning = .fill
        tabBar.delegate = self
        tabBar.tintColor = UIColor(T3M.primary)
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tabBar)
        NSLayoutConstraint.activate([
            tabBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            tabBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -76),
            tabBar.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        tabBar.onRowLayout = { [weak self] row in self?.placeCompose(alongside: row) }
        var config: UIButton.Configuration = if #available(iOS 26.0, *) { .glass() } else { .gray() }
        config.cornerStyle = .capsule
        config.baseForegroundColor = .label
        config.image = Self.icon(UIImage(systemName: "plus"), side: 21) // le + remplit sa boîte : un peu plus petit, même poids optique
        composeButton.configuration = config
        composeButton.accessibilityLabel = "New chat"
        composeButton.accessibilityIdentifier = "fd.sidebar.newThread" // E2E contract
        composeButton.addAction(UIAction { [weak self] _ in self?.onCompose() }, for: .touchUpInside)
        addSubview(composeButton)
        let items: [(MobileTab, String, UIImage?, UIImage?)] = [
            (.chats, "Chats", UIImage(systemName: "text.bubble"), UIImage(systemName: "text.bubble.fill")),
            (.pullRequests, "Pull requests", Self.pullRequestImage, nil),
            (.usage, "Usage", UIImage(systemName: "chart.bar"), UIImage(systemName: "chart.bar.fill")),
        ]
        tabBar.items = items.enumerated().map { i, t in
            let item = UITabBarItem(title: nil, image: Self.icon(t.2), tag: i)
            if let sel = t.3 { item.selectedImage = Self.icon(sel) }
            item.accessibilityLabel = t.1
            return item
        }
        tabBar.selectedItem = tabBar.items?.first
    }

    required init?(coder: NSCoder) { fatalError() }

    func select(_ tab: MobileTab) {
        guard let i = Self.tabs.firstIndex(of: tab), let item = tabBar.items?[i], tabBar.selectedItem !== item else { return }
        tabBar.selectedItem = item
    }

    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        guard Self.tabs.indices.contains(item.tag) else { return }
        onSelect(Self.tabs[item.tag])
    }

    private func placeCompose(alongside frame: CGRect) {
        guard frame.height > 0 else { return }
        let row = convert(frame, from: tabBar)
        let size = row.height + 8
        let target = CGRect(x: row.maxX + 16, y: row.midY - size / 2, width: size, height: size)
        guard composeButton.frame != target else { return }
        composeButton.frame = target
        DispatchQueue.main.async { [weak self] in self?.onComposeFrame(target) } // [motion] hors de la passe de mise en page
    }

    /// Laisse passer les touches hors de la barre et du bouton vers le contenu dessous.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let hit = composeButton.hitTest(convert(point, to: composeButton), with: event) { return hit }
        return tabBar.hitTest(convert(point, to: tabBar), with: event)
    }

    /// Même boîte 28 x 28 pour les symboles et le glyphe PR (UIKit agrandit sinon les symboles à part).
    private static func icon(_ image: UIImage?, side: CGFloat = 24) -> UIImage? {
        guard let image else { return nil }
        let canvas = CGSize(width: 28, height: 28)
        let scale = min(side / image.size.width, side / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return UIGraphicsImageRenderer(size: canvas).image { _ in
            image.draw(in: CGRect(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2,
                                  width: size.width, height: size.height))
        }.withRenderingMode(.alwaysTemplate)
    }

    @MainActor private static let pullRequestImage: UIImage? = {
        let r = ImageRenderer(content: T3Icon(name: .pullRequests, size: 24, color: .black, strokeScale: 0.85).frame(width: 26, height: 26))
        r.scale = 3
        return r.uiImage
    }()
}


/// Réserve sous le contenu de chaque onglet la hauteur du MobileTabDock flottant (un inset posé sur le
/// TabView ne descend pas dans les onglets : la dernière ligne restait cachée sous le dock).
struct MobileDockInset: ViewModifier {
    let visible: Bool
    func body(content: Content) -> some View {
        // contentMargins descend dans chaque List/ScrollView de l'onglet (pages poussées comprises).
        content.contentMargins(.bottom, visible ? 72 : 0, for: .scrollContent)
    }
}


/// Compte des écrans poussés qui masquent le dock (pages de réglages), lu par MobileNativeRoot.
@Observable @MainActor final class MobileDockState {
    static let shared = MobileDockState()
    var pushed = 0
    /// True while the Chats list is the visible screen (no thread, draft or page pushed).
    var atChatsHome = false
}

/// À poser sur une page poussée : masque le MobileTabDock tant qu'elle est affichée.
struct MobileHidesDock: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear { MobileDockState.shared.pushed += 1 }
            .onDisappear { MobileDockState.shared.pushed = max(0, MobileDockState.shared.pushed - 1) }
    }
}


/// Barre de navigation des fils : verre système sur iOS 26 (le fil défile dessous, flou en bord d'écran),
/// fond plein avant.
struct MobileGlassNavBar: ViewModifier {
    /// Thread screen: a clear bar, the messages scroll under the title.
    var translucent = false

    func body(content: Content) -> some View {
        if translucent {
            // Clear header: no band; the title and the glass buttons float over the chat, which fades
            // under a dark veil with a progressive blur (MobileHeaderScrim) instead of the lighter
            // system scroll edge.
            content.modifier(MobileHeaderScrimBar())
        } else if #available(iOS 26.0, *) {
            content.toolbarBackgroundVisibility(.automatic, for: .navigationBar)
        } else {
            content.toolbarBackground(T3M.screen, for: .navigationBar)
        }
    }
}

/// Titre d'un fil : nom en semi-gras, dessous badge du projet · machine, et l'état
/// (point vert qui respire pendant un tour, ambre si la machine est injoignable).
struct MobileThreadHeaderTitle: View {
    let title: String
    let subtitle: String
    let projectName: String?
    let machine: String?
    let working: Bool
    let connected: Bool
    var titleLoading = false
    @State private var breathe = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if title.isEmpty && titleLoading {
                Capsule().fill(T3M.fg.opacity(0.1)).frame(width: 140, height: 12).padding(.vertical, 4)
                    .accessibilityLabel("Loading thread title")
            } else {
            Text(title.isEmpty ? "New chat" : title)
                .font(.scaled(16, weight: .semibold))
                .kerning(-0.2)
                .foregroundStyle(T3M.fg)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.opacity)
                .animation(MobileMotion.snappy, value: title)
            }
            HStack(spacing: 5) {
                // Calm header: the project alone; the machine only when the thread has no project.
                if let p = projectName {
                    Text(p).lineLimit(1)
                } else if let m = machine {
                    Text(m).lineLimit(1)
                } else if !subtitle.isEmpty {
                    Text(subtitle).lineLimit(1)
                }
                if working || !connected {
                    Circle()
                        .fill(!connected ? T3M.warning : T3M.emerald)
                        .frame(width: 6, height: 6)
                        .opacity(breathe ? 0.35 : 1)
                        .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: breathe)
                        // Reduce Motion: a steady dot, no breathing.
                        .onAppear { breathe = !UIAccessibility.isReduceMotionEnabled }
                        .padding(.leading, 2)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .font(.scaled(12, weight: .medium))
            // fg at 70 %: muted nearly failed the contrast audit over the glass header (E2E G3).
            .foregroundStyle(T3M.fg.opacity(0.7))
            .animation(MobileMotion.snappy, value: working)
            .animation(MobileMotion.snappy, value: connected)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(working ? "Working" : (connected ? "" : "Reconnecting"))
    }
}

/// iPhone : comportement standard de la barre d'onglets Liquid Glass (iOS 26), réduite quand on fait défiler vers le bas.
struct MobileStandardTabBar: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), enabled {
            content.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            content
        }
    }
}
