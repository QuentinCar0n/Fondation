import FondationKit
import SwiftUI
import UIKit

// Native iPhone and iPad shell: system tab bar (icons only, primary tint), one navigation stack per tab,
// the "Chats" list and the pushed thread screen.
// Tout est SwiftUI natif : List (UICollectionView) pour la liste, lignes Equatable,
// aucun travail lourd dans body.

enum MobileTab: Hashable { case chats, pullRequests, usage, settings, compose }

/// Écrans poussés dans la pile "Chats" (Stack.tsx : Thread, NewTask, NewTaskDraft).
/// `home`: a new chat screen pushed over the stack (an unsent draft restored at launch).
/// `chatsList`: iPhone, the full list (Bots, Health, Archived chats, Projects, Recent) pushed from the account button.
enum MobileRoute: Hashable {
    case thread(String), chooseProject, draft(String?), home(String?), chatsList, screen(MobileScreensRoute)

    /// The page is a conversation, a bot's included. Any other hides the chat opened before it.
    var showsChat: Bool {
        switch self {
        case .thread, .draft, .home, .screen(.bot): true
        case .chooseProject, .chatsList, .screen: false
        }
    }
}

struct MobileNativeRoot: View {
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController
    @State private var tab: MobileTab = .chats
    /// iPhone: settings open full screen (the Settings tab is hidden there, see `showSettings`).
    @State private var phoneSettingsOpen = false
    // Écran d'ouverture fixé avant la première image (MobileLaunchRoute.swift) : l'accueil par défaut.
    @State private var path: [MobileRoute] = MobileLaunchRoute.initialPath()
    // iPhone (home redesign 2026-12-19): the new chat screen is the root of the Chats stack, its account
    // button pushes the full list (`.chatsList`).
    /// Project of the new chat screen at the root, and its generation (fresh after a chat).
    @State private var homeProjectId: String? = MobileLaunchRoute.homeProjectId
    @State private var homeGeneration = 0
    /// A chat opened from the home: the home owes a fresh draft (issue #13).
    @State private var homeOwesDraft = false
    /// The home sent the first message of the chat that covers it.
    @State private var homeSent = false
    /// A chat covers the home, or still closes over it. The home takes the store back only once the
    /// close has settled: taken at the tap on Back, the chat went blank while it was closing.
    @State private var homeHeld = false
    @State private var homeHeldRun = 0
    @State private var focusHomeComposer = false
    /// The pencil of the full list: the home composer takes the keyboard once the slide back has
    /// settled, never during it (the keyboard would hide the tab bar sliding out with the list).
    @State private var focusHomeAfterSlide = false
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
        .onChange(of: path) { old, new in pathChanged(from: old, to: new) }
        .onChange(of: tab) { _, new in if new != .chats { focusHomeComposer = false } }
        .onChange(of: tab != .chats || phoneSettingsOpen || showWelcome || path.last?.showsChat != true, initial: true) { _, covered in
            NoticeCenter.shared.coverChat(covered)
        }
        .tint(MStyle.primary)
        .mobileActionFailures(store)
        .modifier(MobileUsageBadgeRefresh(store: store, enabled: phone)) // keeps the Usage screen figures fresh
        .mobileTurnHaptics(store)
        // [motion] Zoom natif partout ; iPad en vue partagée : la source est dans une autre pile, pas de zoom.
        .environment(\.mobileZoomNamespace, MobileScreensIPad.split(sizeClass) ? nil : zoomNamespace)
        .mobileColorScheme()
        .task(id: store.isConnected) {
            guard store.isConnected else { return }
            await store.pullTheme() // thème partagé avec le Mac
            await ImportedClientPrefs.sync(store, platform: "ios") // imported client preferences
        }
        .modifier(MobileLaunchRouteTracker(store: store, path: $path, tab: $tab, homeProjectId: homeProjectId)) // écran d'ouverture
        // Promos (widgets) only on the Chats list, never over a thread opened or restored at launch.
        .onChange(of: tab == .chats && path.isEmpty && !focusHomeComposer && !keyboard.visible && MobileDockState.shared.pushed == 0, initial: true) { _, home in
            MobileDockState.shared.atChatsHome = home
        }
        .onAppear {
            applyDebugEnvironment()
            MobileFrameProbe.shared.startIfRequested()
        }
        .modifier(MobileDebugMotionHooks(navLoop: navLoopHook))
        .task { // [ios-misc] Welcome on first launch
            // Not paired and not signed in: the onboarding shows at once, never a landing that only
            // says the Mac is offline. A paired Mac that is offline keeps the landing and its status chip.
            if !MobileWelcomeGate.forced && !MobileWelcomeGate.unpairedAtLaunch { try? await Task.sleep(for: .seconds(2)) }
            showWelcome = MobileWelcomeGate.shouldShow(store: store)
        }
        .onReceive(NotificationCenter.default.publisher(for: .mobileShowWelcome)) { _ in showWelcome = true } // "Connect", "Pair a Mac"
        .sheet(isPresented: $phoneSettingsOpen) { MobileSettingsTab(store: store, onClose: { phoneSettingsOpen = false }) } // the one Settings (avatar)
        .fullScreenCover(isPresented: $showWelcome) { MobileWelcomeScreen(store: store) { showWelcome = false } }
        .sheet(item: Binding(get: { screenSheet.map(MobileScreensSheetItem.init) }, set: { screenSheet = $0?.route })) { item in
            MobileScreensDestination(store: store, route: item.route) { screenSheet = nil; path = [] }
        }
        .modifier(MobilePaletteHost(store: store, show: $showPalette, sheet: $paletteSheet, activeThreadId: activeThreadId) { runPalette($0) })
        .modifier(MobileLinkedThreadHost(store: store)) // [ios-threads] linked thread sheet
        .task(id: store.baseURL) { MobileScreensFavicons.shared.base = store.baseURL } // [ios-screens] favicons de projet
        .task { MobileConnectionPresence.shared.attach(store) } // one connection model (MobileConnectionPresence.swift)
        .onReceive(NotificationCenter.default.publisher(for: .mobilePairedMac)) { _ in // MobilePairing.swift
            tab = .chats
            path = []
        }
        .onReceive(NotificationCenter.default.publisher(for: .mobileOpenThreadFromIssue)) { n in // [ios-misc] Linked threads
            if let id = n.object as? String { tab = .chats; path = [.thread(id)] }
        }
        // [ios-thread] "Open automation" d'un message envoyé par une tâche planifiée (ThreadFeed.tsx :
        // openSettings(navigation, "SettingsScheduledTasks")) : commande `scheduledSettings` de FondationKit.
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("fondation.command"))) { n in
            if (n.object as? String) == "scheduledSettings" { paletteSheet = .settings("Scheduled tasks") }
            if (n.object as? String) == "compose" { closeRootSheets(); compose() } // [ios-parity2] raccourci « New task »
            if (n.object as? String) == "usage" { tab = .usage } // [ios-parity2] widget Usage
            // Dictation Live Activity on a new-chat draft (#19): back to the composer of that draft, the root or a pushed one.
            if (n.object as? String) == "dictationDraft" { closeRootSheets(); tab = .chats; path = MobileLaunchRoute.backToDictation(from: path, home: homeProjectId) }
        }
    }

    /// Debug: the self-driven navigation loop (-FONDATION_NAV_LOOP); nil in Release.
    private var navLoopHook: (() async -> Void)? {
        #if DEBUG
        return { await runNavLoop() }
        #else
        return nil
        #endif
    }

    /// The Chats path changed: keyboard, focus and the home's fresh draft.
    private func pathChanged(from old: [MobileRoute], to new: [MobileRoute]) {
        if !new.isEmpty { focusHomeComposer = false; focusHomeAfterSlide = false }
        // The home composer's keyboard never follows to the full list or a chat, and a chat's
        // keyboard never comes back to the home (issue #24). The pencil asks for the home
        // composer on purpose: MobileComposerArrival gives it the keyboard once the pop ends.
        if !focusHomeComposer { MobileKeyboard.dismiss() }
        // Back on the root new chat screen from a chat: a fresh draft (last project). On iPhone, back
        // from the full list or a page keeps what was typed. The draft is rebuilt while the chat
        // covers the home, once the push has settled, never during the pop: a new home identity
        // mid-pop came up with a transparent header for seconds (issue #13). A covered home leaves
        // the store alone (MobileShellView.covered), so the open chat keeps its thread and page.
        // The home is the composer zoom's source (MobileComposerZoom): it is rebuilt only while no
        // transition shows it, never under a running push or pop (button or swipe).
        if homeCovered(new) {
            homeHeld = true
            homeHeldRun += 1
        } else if homeCovered(old) {
            homeHeldRun += 1
            let run = homeHeldRun
            Task { @MainActor in
                await MobileComposerZoom.waitForTransitions()
                if run == homeHeldRun { homeHeld = false }
            }
        }
        if homeCovered(new), !homeCovered(old) {
            homeOwesDraft = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(600))
                while homeOwesDraft, homeCovered(path) {
                    // A chat opened from the full list: the home is beside it, still in the window, and
                    // no zoom uses it, so there is nothing to wait for.
                    if path.first == .chatsList || MobileComposerZoom.homeOffscreen {
                        homeOwesDraft = false
                        homeSent = false
                        homeProjectId = MobileLaunchRoute.homeProjectId // the last project, as on Back
                        homeGeneration += 1
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
        guard new.isEmpty, homeCovered(old) else { return }
        // Back before the draft was rebuilt: it is, once the pop has settled.
        guard homeOwesDraft else { return }
        Task { @MainActor in
            await MobileComposerZoom.waitForTransitions()
            guard homeOwesDraft, path.isEmpty else { return }
            homeOwesDraft = false
            // Only a look at another chat: this home is still a fresh draft. A new one blinked its
            // greeting and its project in front of the reader (issue #13).
            if !homeSent, homeProjectId == MobileLaunchRoute.homeProjectId, case .thread? = old.first { return }
            homeSent = false
            if !focusHomeComposer { homeProjectId = MobileLaunchRoute.homeProjectId; homeGeneration += 1 }
        }
    }

    /// iPhone tab bar, one rule: shown on the full chats list (the Chats tab content), PR / Issues and
    /// Usage; hidden on the new chat root (the start screen, its composer on the bottom edge) and on every
    /// screen pushed over the list (thread, Bots, Health...). With the pager, UIKit keeps it shown on the
    /// new chat root too, so the safe area stays the same through a slide; the pager moves the bar with
    /// the list and takes it off the new chat (MobileChatsPagerTabBar.swift).
    private var showsTabBarInChats: Bool { path == [.chatsList] || (pagerEnabled && path.isEmpty) }

    private var pagerEnabled: Bool { phone && !MobileScreensNavigationSections.enabled(hiddenTabsRaw).isEmpty }

    /// iPhone (et fenêtre étroite) : accueil Claude avec liste des chats plein écran et barre d'onglets ; iPad : barre latérale.
    private var phone: Bool { !MobileScreensIPad.split(sizeClass) }

    /// Onglets (barre système masquée) et barre d'onglets maison par-dessus.
    private var tabs: some View {
        TabView(selection: tabBinding) {
            Tab(value: MobileTab.chats) {
                // AnyView : casse la profondeur du type (sinon débordement de pile au lancement sur appareil).
                AnyView(chatsColumn // [ios-screens] vue partagée iPad (MobileScreensIPad.swift)
                // iPhone : barre d'onglets système (Liquid Glass) dans la liste des chats, jamais sur l'accueil ni dans un fil.
                .toolbar(phone && showsTabBarInChats ? .visible : .hidden, for: .tabBar)
                .modifier(MobileDockInset(visible: dockVisible && !phone))
                .onReceive(NotificationCenter.default.publisher(for: MobileScreensIPadEvents.openSettingsName)) { _ in showSettings() }
                // Thread inconnu du démon (ex. FONDATION_THREAD resté dans les préférences) : retour à la liste.
                .onReceive(NotificationCenter.default.publisher(for: .fondationThreadNotFound)) { n in
                    guard let id = n.object as? String, case .thread(let top)? = path.last, top == id else { return }
                    // [threads-B] "Thread not found" screen instead of popping the route.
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
                            MobileThreadPRLinks.alert("Couldn't open a chat", failure)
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
                    closeRootSheets()
                    tab = .chats; path = [.draft(n.object as? String)]
                }
                // use-open-thread-pull-requests.ts : pastille PR d'une ligne de fil.
                .onReceive(NotificationCenter.default.publisher(for: .mobileOpenThreadPR)) { n in
                    guard let number = n.userInfo?["number"] as? UInt64 else { return }
                    MobileThreadPRLinks.openPullRequest(store: store, number: number, projectId: n.userInfo?["projectId"] as? String) { pr in
                        closeRootSheets()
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
                if phone { Label("PR / Issues", systemImage: "arrow.triangle.pull") }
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

    /// [ios-screens] Pile Chats ; sur iPad, liste en barre latérale et détail à droite.
    @ViewBuilder private var chatsColumn: some View {
                // [ios-screens] iPad : liste des fils en barre latérale, détail à droite (MobileScreensIPad.swift).
                MobileScreensIPadChatsSplit(active: MobileScreensIPad.split(sizeClass) && !MobileScreensNavigationSections.enabled(hiddenTabsRaw).isEmpty,
                                            detailPushed: !path.isEmpty, sidebar: {
                    NavigationStack {
                        MobileChatsListScreen(store: store, onOpen: { path = [.thread($0)] }, onCompose: compose, sidebar: true)
                    }
                }) {
                MobileChatsPager(enabled: pagerEnabled,
                                 path: $path, onListOpened: { tab = .chats },
                                 onListClosed: { if focusHomeAfterSlide { focusHomeAfterSlide = false; focusHomeComposer = true } }) { stack in
                    MobilePagerPage(key: pageKey(stack.wrappedValue, home: true), stack: stack) { key in
                        chatsRoot(key)
                            .navigationDestination(for: MobileRoute.self) { route in destination(route, inHome: true) }
                    }
                } list: { stack in
                    // iPhone: the full list slides in from the left over the new chat (MobileChatsPager);
                    // a chat opened from it pushes from the right in its own stack.
                    MobilePagerPage(key: pageKey(stack.wrappedValue, home: false), stack: stack) { _ in
                        chatsListPage
                            .navigationDestination(for: MobileRoute.self) { route in destination(route) }
                    }
                }
                } // [ios-screens] MobileScreensIPadChatsSplit
                // [threads-B1] partage entrant (fichier ouvert dans Fondation, fondation://share?text=) : « Start a task ».
                .onOpenURL { url in
                    if MobileAppShortcuts.open(url) { return } // [ios-parity2] widgets et raccourcis de l'icône
                    // [w4] Prompt links: a draft prefilled from a link (never sent on its own).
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

    /// Everything of this screen the pages of the pager are built from: a page is evaluated again only
    /// when its key changes, not at every change of `path` (a tap that starts a slide). `chatsRoot` and
    /// `chatsListPage` read these values from the key, never from the state itself: reading `path` there
    /// would evaluate the page at every slide again. A new value they need belongs here too, unless it is
    /// `@Observable`.
    private struct PageKey: Equatable {
        var stack: [MobileRoute]
        var split: Bool, hiddenTabs: String, connected: Bool
        /// The new chat only.
        var project: String?, generation = 0, covered = false, chatOnTop = false, focus = false
    }

    private func pageKey(_ stack: [MobileRoute], home: Bool) -> PageKey {
        var key = PageKey(stack: stack, split: MobileScreensIPad.split(sizeClass), hiddenTabs: hiddenTabsRaw, connected: store.isConnected)
        guard home else { return key }
        key.project = homeProjectId
        key.generation = homeGeneration
        key.covered = homeCovered(path) || homeHeld
        key.chatOnTop = chatOnTop
        key.focus = focusHomeComposer
        return key
    }

    /// A chat is open or opens over the new chat.
    private var chatOnTop: Bool { if case .thread? = path.first { true } else { false } }

    /// Root of the Chats stack: the new chat on iPhone, the iPad detail states.
    @ViewBuilder private func chatsRoot(_ key: PageKey) -> some View {
                        if MobileScreensNavigationSections.enabled(hiddenTabsRaw).isEmpty {
                            // [ios-screens] WorkspaceNoTabs.tsx : toutes les sections masquées.
                            MobileScreensWorkspaceNoTabs { paletteSheet = .settings("Navigation tabs") }
                                .navigationTitle("Navigation")
                                .navigationBarTitleDisplayMode(.inline)
                        } else if MobileScreensIPad.split(sizeClass) && MobileEnvironmentStore.shared.saved.isEmpty && !store.isConnected {
                            MobileScreensWorkspaceEmptyDetail(tab: .chats, onNewThread: compose, onAddConnection: { showSettings() }, addStore: store)
                                .navigationTitle("")
                                .toolbar {
                                    ToolbarItem(placement: .topBarTrailing) {
                                        Button(action: compose) { Image(systemName: "plus") }.accessibilityLabel("New chat").accessibilityIdentifier("fd.sidebar.newThread")
                                    }
                                }
                        } else if MobileScreensIPad.split(sizeClass) {
                            // iPad : même accueil que l'iPhone dans le détail, la barre latérale garde la liste.
                            MobileHomeScreen(store: store, voice: voice, projectId: key.project, covered: key.covered)
                                .id(key.generation)
                        } else {
                            // iPhone: the new chat is the root of the Chats tab (Perplexity style), without the tab bar.
                            MobileHomeScreen(store: store, voice: voice, projectId: key.project,
                                             onOpenList: { tab = .chats; path = [.chatsList] },
                                             onOpenThread: { tab = .chats; path = [.thread($0)] },
                                             focusComposer: $focusHomeComposer, covered: key.covered,
                                             chatOnTop: key.chatOnTop)
                                .id(key.generation)
                        }
                        }

    /// The full list page (iPhone), the root of its own stack in MobileChatsPager.
    private var chatsListPage: some View {
        // The pencil returns to the existing home draft.
        MobileChatsListScreen(store: store, onOpen: { path.append(.thread($0)) }, onCompose: compose,
                              onClose: { path = []; focusHomeAfterSlide = true }, onSettings: showSettings)
    }

    /// A screen pushed in the Chats stacks. `inHome`: the new chat's own stack (iPhone), where a chat
    /// opens on the home composer (MobileComposerZoom).
    @ViewBuilder private func destination(_ route: MobileRoute, inHome: Bool = false) -> some View {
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
                                .mobileConnectionStatus(store, threadId: id) // chip under the header (MobileConnectionStatus.swift)
                                }
                            case .chooseProject:
                                MobileChooseProjectScreen(store: store) { path.append(.draft($0)) }
                            case .draft(let pid):
                                MobileShellView(store: store, voice: voice, embeddedProjectId: pid, embedded: true)
                                    .mobileConnectionStatus(store, newChat: true)
                            case .home(let pid):
                                // A new chat pushed over the stack (unsent draft at launch): Back returns to the root.
                                MobileHomeScreen(store: store, voice: voice, projectId: pid, showsAccount: false)
                            case .chatsList:
                                // The pencil returns to the existing home draft.
                                MobileChatsListScreen(store: store, onOpen: { path.append(.thread($0)) }, onCompose: compose,
                                                      onClose: { focusHomeComposer = true; path = [] }, onSettings: showSettings)
                                    .mobileKeepsSwipeBack()
                            case .screen(let r): // [ios-screens] MobileScreensRouter.swift
                                MobileScreensDestination(store: store, route: r) { path = [] }
                            }
                            }
                            .modifier(MobileScreensSidebarToggleItem())
                            // [motion] Standard push for a route the app opened by itself (MobileLaunchRoute.zoomID).
                            // A chat opened from the home grows out of the home composer instead.
                            .mobileRouteZoom(MobileLaunchRoute.zoomID(for: route), onComposer: composerZoom(route, inHome: inHome))
                            }

    /// iPhone: the first chat over the home (a recent row, the first message sent from the home composer,
    /// a link) opens on the home composer. Not for a route the app restored at launch, before the home was
    /// ever drawn. Reduce Motion gives the standard push (MobileComposerZoomHost).
    private func composerZoom(_ route: MobileRoute, inHome: Bool) -> Bool {
        guard inHome, phone, case .thread = route, path.first == route else { return false }
        return MobileLaunchRoute.zoomID(for: route) != nil
    }

    /// The tab bar hides on screens pushed in Chats (thread, Choose project, draft) and on any pushed page.
    private var dockVisible: Bool {
        tab != .settings && !(tab == .chats && !path.isEmpty) && MobileDockState.shared.pushed == 0
    }

    /// iPhone hides the Settings tab (`.hidden(phone)`). Selecting a hidden tab trips a UIKit assertion
    /// (`-[_UITabModel _setSelectedItem:]`, SIGABRT), so on iPhone settings open as a sheet, as from the
    /// gear of the full list.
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
        case .addProject: tab = .chats; path.append(.screen(.addProject)) // [ios-screens] pushed route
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
            case "continueElsewhere": paletteSheet = .handoff(tid) // [ios-screens] thread handoff
            case "shareWithGuest": paletteSheet = .guestShare(tid) // [ios-screens] guest share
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
            MobileFrameProbe.shared.reached("chat_ms")
            homeSent = true
            path = [.thread(id)] // grows out of the home composer that sent it (MobileComposerZoom)
            return
        }
        if instant {
            switch path.last { case .draft?, .home?: break; default: return }
        }
        if !instant, let next = MobileLaunchRoute.related(id, over: n.userInfo?["over"] as? Bool == true, in: path) { path = next; return }
        var t = Transaction()
        t.disablesAnimations = instant
        if let top = path.last { MobileLaunchRoute.inheritTransition(from: top, to: .thread(id)) }
        withTransaction(t) { if path.isEmpty { path = [.thread(id)] } else { path[path.count - 1] = .thread(id) } }
    }

    /// Lien entrant (notification, Open thread, route d'écran) : remplace l'écran d'ouverture automatique.
    private func pushExternal(_ route: MobileRoute) {
        // Settings or another sheet of the root stayed in front: the chat of a tapped notification
        // opened under it, out of sight.
        closeRootSheets()
        tab = .chats
        MobileLaunchRoute.push(route, onto: &path)
    }

    private func closeRootSheets() {
        phoneSettingsOpen = false; paletteSheet = nil; screenSheet = nil; showPalette = false; showWelcome = false
        MobileRootSheets.dismissPresented() // and what a chat itself has open: Terminal, Files, Connectors, the model sheet
    }

    /// A chat (or, on iPad, any page) covers the home: the full list on iPhone does not, it keeps the draft.
    private func homeCovered(_ p: [MobileRoute]) -> Bool { phone ? p.contains(where: \.leavesHome) : !p.isEmpty }

    /// New chat (✎ always means this): back to the root new chat screen, fresh, keyboard up (iPhone) or
    /// the detail column (iPad). An incoming share keeps « Choose project », which reserves the share
    /// for the chosen project.
    private func compose() {
        tab = .chats
        if MobileThreadB1ShareInbox.shared.current != nil { path = [.chooseProject]; return }
        guard phone else { if !path.isEmpty { path = [] }; return }
        // From the full list (iPhone pager): the keyboard waits for the slide back to settle.
        if path.first == .chatsList && pagerEnabled { focusHomeAfterSlide = true } else { focusHomeComposer = true }
        homeProjectId = MobileNewChat.projectId
        homeGeneration += 1
        path = []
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

#if DEBUG
extension MobileNativeRoot {
    /// Debug only, never in Release. `-FONDATION_NAV_LOOP <rounds>` (iPhone, Chats root, two recent chats
    /// or more): the app walks its own transitions while MobileFrameProbe counts frames, with no UI test
    /// driver on the main thread. Each round: home > chat (the first recent chat, composer zoom), chat >
    /// home, home > list, list > chat (the second recent chat), chat > chat (the first one over it),
    /// chat > list, list > home, home > first message (typed and sent for real), then the PR / Issues, Usage and Chats tabs. Each transition gets 1.1 s,
    /// then 0.5 s of rest that counts for none. Documents/frame-probe.json holds the frames, hitches
    /// and longest frame of each transition, all rounds together.
    /// Run: `-FONDATION_OPEN_ON_LAUNCH new-chat -FONDATION_NAV_LOOP 5`. With `-FONDATION_NAV_STEPS pager`
    /// it walks only the slides between the new chat and the full list, finger drags included (MobilePagerWalk).
    func runNavLoop() async {
        let rounds = UserDefaults.standard.integer(forKey: "FONDATION_NAV_LOOP")
        guard rounds > 0, phone else { return }
        var recents: [ThreadSummary] = []
        for _ in 0..<120 {
            recents = MobileHomeRecents.recent(store, limit: 2)
            if recents.count >= 2 { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        if MobilePagerWalk.asked {
            tab = .chats
            path = []
            try? await Task.sleep(for: .seconds(2))
            await MobilePagerWalk.shared.run(rounds: rounds, open: { tab = .chats; path = [.chatsList] }, close: { path = [] },
                                             pencil: { path = []; focusHomeAfterSlide = true })
            return
        }
        guard recents.count >= 2 else { return }
        let a = recents[0].id, b = recents[1].id
        tab = .chats
        path = []
        try? await Task.sleep(for: .seconds(2))
        let probe = MobileFrameProbe.shared
        probe.startLoop()
        func step(_ label: String, _ change: () -> Void) async {
            probe.mark(label)
            change()
            try? await Task.sleep(for: .milliseconds(1100))
            probe.mark(nil)
            try? await Task.sleep(for: .milliseconds(500))
        }
        // Issue #26: a real first message, typed and sent by the home composer. The step starts at the tap.
        func firstMessage() async {
            probe.arm("home>first message")
            MobileComposerInbox.deliver("/echo first message \(UUID().uuidString.prefix(4))", threadId: nil,
                                        projectId: homeProjectId, action: .send)
            for _ in 0..<625 {
                try? await Task.sleep(for: .milliseconds(16))
                let shown = store.currentPage?.items.contains { $0.kind.type == "user_message" } ?? false
                if !path.isEmpty, shown || MobileThreadOutbox.shared.messages.contains(where: { path.last == .thread($0.threadId) }) { break }
            }
            probe.reached("message_ms")
            try? await Task.sleep(for: .milliseconds(1100))
            probe.mark(nil)
            try? await Task.sleep(for: .milliseconds(1500))
            path = []
            try? await Task.sleep(for: .milliseconds(1500))
        }
        for _ in 0..<rounds {
            await step("home>chat") { path = [.thread(a)] }
            await step("chat>home") { path = [] }
            await step("home>list") { path = [.chatsList] }
            await step("list>chat") { path = [.chatsList, .thread(b)] }
            await step("chat>chat") { path = [.chatsList, .thread(b), .thread(a)] }
            await step("chat>list") { path = [.chatsList] }
            await step("list>home") { path = [] }
            await firstMessage()
            await step("tab>prs") { tab = .pullRequests }
            await step("tab>usage") { tab = .usage }
            await step("tab>chats") { tab = .chats }
        }
        probe.finishLoop()
    }
}
#endif

extension MobileRoute {
    /// A route that starts or shows a chat: back from it, the root new chat screen starts fresh.
    var leavesHome: Bool {
        switch self {
        case .thread, .draft, .home, .chooseProject: true
        case .chatsList, .screen: false
        }
    }
}

/// Bulle du compte Fondation Connect (en-tête des fils) : initiales du profil, sinon icône personne.
/// Taille du bouton loupe voisin ; le verre vient de la barre de navigation (cible 44 pt).
struct MobileAccountBubble: View {
    @State private var account = AccountStore.shared

    private var initials: String {
        guard account.isSignedIn, let p = account.profile else { return "" }
        return FStyle.monogram(p.displayName.isEmpty ? p.email : p.displayName)
    }

    var body: some View {
        ZStack {
            if account.isSignedIn, let photo = account.avatarImage {
                // Photo du compte (synchronisée par etag depuis le service).
                Image(decorative: photo, scale: 1).resizable().interpolation(.high).scaledToFill()
                    .frame(width: 28, height: 28).clipShape(Circle())
            } else if initials.isEmpty {
                Image(systemName: "person.crop.circle").glyphFont(19, weight: .regular).foregroundStyle(MStyle.fg)
            } else {
                Circle().fill(MStyle.primary.opacity(0.9)).frame(width: 28, height: 28)
                Text(initials).textFont(12, weight: .semibold).foregroundStyle(MStyle.onPrimary)
                    .minimumScaleFactor(0.7).lineLimit(1)
            }
        }
        .frame(width: 28, height: 28)
        .contentShape(Circle())
    }
}

/// Titre de marque (CompactBrandTitle.tsx) : mot-symbole, suffixe 21 pt moyen, badge de stade.
struct MobileBrandTitle: View {
    /// [w4] "<product>, <tab>": the tab shown follows the navigation.
    var tabTitle = "Chats"
    var body: some View {
        HStack(spacing: 5) {
            // Wordmark in full weight, the tab name lighter beside it; no stage badge in production.
            Text("Fondation")
                .textFont(20, weight: .heavy)
                .kerning(-0.6)
                .foregroundStyle(MStyle.fg)
            Text("Ultra")
                .textFont(21, weight: .medium)
                .kerning(-0.5)
                .foregroundStyle(MStyle.muted)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Self.product), \(tabTitle)")
        .accessibilityAddTraits(.isHeader)
    }
    static let product = "Fondation"
}

struct MobileRowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? MStyle.card : Color.clear)
    }
}

// MARK: - En-tête de l'écran de thread (ThreadHeader / capture App Store "chat")

/// Barre native : retour système, titre + sous-titre "<projet> · <machine>", groupe terminal / fichiers / git.
/// La barre d'onglets se cache sur l'écran poussé, comme dans FStyle.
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
    /// Account of the thread, when its provider has more than one (ProviderAccountLookup.showsBadge).
    var account: String? = nil
    /// [menus] iPhone "…" menu (design review NAV-6): Rename / Pin / Share, Model, Permissions on top,
    /// Copy Link, Archive, Delete at the bottom (MobileThreadMenu.swift). nil on a draft.
    var menuTop: AnyView? = nil
    var menuBottom: AnyView? = nil
    /// [ios-threads] DraftThreadHeader.tsx : sur un brouillon, terminal et Git demandent un fil enregistré.
    @State private var draftNeedsThread = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.isPresented) private var isPresented
    private var railBack: Bool { isPresented && !MobileScreensIPad.split(sizeClass) && MobileSideRail.active }

    @ViewBuilder private var terminalItems: some View {
        Button(action: { if isDraft { draftNeedsThread = true } else { onTerminal() } }) {
            Label { Text("New terminal"); Text("Start another shell for this chat") } icon: { Image(systemName: "terminal") }
        }
    }

    @ViewBuilder private var gitMenuItems: some View {
        if let gitItems { gitItems } else {
            if !branch.isEmpty {
                Button(action: onGit) {
                    Label { Text(branch); Text("Switch branch or worktree") } icon: {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                    }
                }
            }
            Button(action: onGit) {
                Label { Text("Review changes"); Text("See what the agent changed") } icon: { Image(systemName: "text.bubble") }
            }
            Button(action: onGit) { Label("More", systemImage: "ellipsis") }
        }
    }

    func body(content: Content) -> some View {
        if enabled {
            content
                .alert("Available after the first message", isPresented: $draftNeedsThread) {
                    Button("OK", role: .cancel) {}
                } message: { Text("This action needs a saved chat.") }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .tabBar)
                .modifier(MobileGlassNavBar(translucent: !minimal)) // thread: clear header, the chat scrolls under it
                // iPhone Duo: no system Back beside its rail (MobileRailBackButton.swift), except while a
                // sheet is open: hidden, or the header had two.
                .navigationBarBackButtonHidden(railBack)
                .toolbar {
                    if railBack {
                        ToolbarItem(placement: .topBarLeading) { MobileRailBackButton() }.withoutGlass()
                    }
                    if !minimal { ToolbarItem(placement: .principal) {
                        MobileThreadHeaderTitle(title: title, subtitle: subtitle, projectName: projectName,
                                                machine: machine, working: working, connected: connected,
                                                titleLoading: titleLoading, account: account)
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
                                // The rest of the iPhone's menu, Coordinator Mode first (#12).
                                if menuTop != nil || menuBottom != nil {
                                    Menu {
                                        if let menuTop { Section { menuTop } }
                                        if let menuBottom { Section { menuBottom } }
                                    } label: { MobileThreadToolbarGlyph(symbol: "ellipsis") }
                                        .accessibilityLabel("Chat actions")
                                        .accessibilityIdentifier("fd.thread.menu") // E2E contract
                                }
                            }
                        } else {
                            // iPhone: one "more" menu (Files, Terminal, Git) in place of the three-icon capsule,
                            // so the title keeps the width.
                            ToolbarItem(placement: .topBarTrailing) {
                                Menu {
                                    if let menuTop { Section { menuTop } }
                                    Section {
                                        Button(action: onFiles) {
                                            Label(filesActive ? "Close files" : "Files", systemImage: filesActive ? "folder.fill" : "folder")
                                        }
                                        terminalItems
                                    }
                                    // Inline, not a submenu: E2E D1 taps "Review changes" right after the menu.
                                    Section("Git") { gitMenuItems }
                                    if let menuBottom { Section { menuBottom } }
                                } label: {
                                    // An image, not Text(Image): as text, the symbol was exposed as a clipped "More"
                                    // (XCUITest audit, E2E G3).
                                    // One true circle, the same as the compose button beside it (MobileRoundBarButton.swift).
                                    MobileRoundGlyph(symbol: "ellipsis")
                                }
                                    .accessibilityLabel("Chat actions")
                                    .accessibilityIdentifier("fd.thread.menu") // E2E contract
                                    .accessibilityHint("Rename, pin, share, model, files, terminal, Git, archive and delete")
                            }.withoutGlass()
                        }
                        // iPhone : nouveau chat depuis un fil (retour sur l'accueil, style app Claude).
                        if !isDraft && !MobileScreensIPad.split(sizeClass) {
                            MobileToolbarGap()
                            ToolbarItem(placement: .topBarTrailing) {
                                Button { NotificationCenter.default.post(name: Notification.Name("fondation.command"), object: "compose") } label: {
                                    MobileRoundGlyph.compose()
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("New chat")
                                .accessibilityIdentifier("fd.sidebar.newThread") // E2E contract
                            }.withoutGlass()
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
            .glyphFont(16, weight: .regular)
            .imageScale(.medium)
            .foregroundStyle(MStyle.fg)
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
    }
}

extension ToolbarContent {
    /// No shared Liquid Glass background (a brand title or avatar sits bare in the bar).
    @ToolbarContentBuilder
    func withoutGlass() -> some ToolbarContent {
        if #available(iOS 26.0, *) { self.sharedBackgroundVisibility(.hidden) } else { self }
    }
}

/// Keeps the "New chat" button apart from the filter menu (separate background).
struct MobileToolbarGap: ToolbarContent {
    var body: some ToolbarContent {
        if #available(iOS 26.0, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
    }
}

extension View {
    /// Search field hidden until the magnifier button is tapped (no permanent drawer).
    @ViewBuilder
    func mobileSearch(text: Binding<String>, isPresented: Binding<Bool>, prompt: String = "Search") -> some View {
        if isPresented.wrappedValue || !text.wrappedValue.isEmpty {
            self.searchable(text: text, isPresented: isPresented, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
        } else {
            self
        }
    }
}

/// The "pull request" glyph, rendered once as a template image for the tab bar.
@MainActor
enum MobileTabGlyph {
    private static var cache: [String: Image] = [:]
    /// Symbole SF figé en image modèle : la barre d'onglets ne lui applique pas la variante pleine (the outline stays).
    static func symbol(_ name: String) -> Image {
        if let i = cache[name] { return i }
        let cfg = UIImage.SymbolConfiguration(pointSize: 19, weight: .regular)
        let img = UIImage(systemName: name, withConfiguration: cfg).map { Image(uiImage: $0.withRenderingMode(.alwaysTemplate)) } ?? Image(systemName: name)
        cache[name] = img
        return img
    }
    static let pullRequest: Image = {
        let renderer = ImageRenderer(content: FIcon(name: .pullRequests, size: 24, color: .black, strokeScale: 0.85).frame(width: 26, height: 26))
        renderer.scale = 3
        if let ui = renderer.uiImage { return Image(uiImage: ui.withRenderingMode(.alwaysTemplate)) }
        return Image(systemName: "arrow.triangle.pull")
    }()
}


// MARK: - New chat

/// Project for the New chat button.
@MainActor
enum MobileNewChat {
    /// Projet du filtre de la liste des chats (nil : « All projects »), tenu à jour par MobileChatsListScreen.
    static var filterProjectId: String?
    /// Projet filtré, sinon dernier projet utilisé (comme l'accueil), sinon « Just chat » (nil).
    static var projectId: String? { filterProjectId ?? MobileLaunchRoute.newChatProjectId }
}


// MARK: - Tab bar with the "New chat" button

/// A standalone UITabBar (floating, Liquid Glass) shortened by 64 pt on the right, with a glass
/// "New chat" (plus) button beside it, aligned on the row of tabs. SwiftUI cannot place that button
/// next to the TabView bar: the TabView keeps the navigation, its bar is hidden, and this native
/// UIKit view replaces it.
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
        tabBar.itemPositioning = .fill
        tabBar.delegate = self
        tabBar.tintColor = UIColor(MStyle.primary)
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
        let r = ImageRenderer(content: FIcon(name: .pullRequests, size: 24, color: .black, strokeScale: 0.85).frame(width: 26, height: 26))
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
    /// Thread screen (kept for its callers): every page now shares the one fading header.
    var translucent = false
    @Environment(\.mobileBotChrome) private var botChrome

    func body(content: Content) -> some View {
        // No band anywhere (owner review 2026-12-20): the page fades under the title and buttons
        // (MobileFadingHeader.swift). A bot's chat sits under the bot's own header, which stays clear.
        content.modifier(MobileFadingHeader(fades: botChrome == nil))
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
    var account: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if title.isEmpty && titleLoading {
                Capsule().fill(MStyle.fg.opacity(0.1)).frame(width: 140, height: 12).padding(.vertical, 4)
                    .accessibilityLabel("Loading chat title")
            } else {
            Text(title.isEmpty ? "New chat" : title)
                .textFont(16, weight: .semibold)
                .kerning(-0.2)
                .foregroundStyle(MStyle.fg)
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
                if let account { Text("· \(account)").lineLimit(1) }
                // No turn dot here (owner review 2026-12-20): Working shows once, inline in the
                // thread (issue #5); the subtitle stays project · account.
            }
            .textFont(12, weight: .medium)
            // fg at 70 %: muted nearly failed the contrast audit over the glass header (E2E G3).
            .foregroundStyle(MStyle.fg.opacity(0.7))
            .animation(MobileMotion.snappy, value: working)
            .animation(MobileMotion.snappy, value: connected)
        }
        // Two lines in a navigation bar, which keeps its height. A long press shows them larger.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(working ? "Working" : (connected ? "" : "Reconnecting"))
        .accessibilityShowsLargeContentViewer { Text(title.isEmpty ? "New chat" : title) }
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
