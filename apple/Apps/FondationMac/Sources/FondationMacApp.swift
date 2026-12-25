import AppKit
import FondationKit
import SwiftUI
import UniformTypeIdentifiers
import FondationJumpspace

@main
struct FondationMacApp: App {
    @NSApplicationDelegateAdaptor private var quit: MacQuitDelegate // asks before unsaved words are lost (MacQuitDelegate.swift)
    // SwiftUI builds these values lazily, during the first view update: nothing here may run a
    // hook, spin the run loop or set other state (see `init` and `scheduleDebugLaunchHooks`).
    @State private var store = FondationStoreViewModel()
    @State private var supervisor = DaemonSupervisor()
    @State private var voice = VoiceController()

    /// Captures de parité : l'app tourne en arrière-plan, App Nap gèlerait le rendu des mises à jour asynchrones.
    private static let captureActivity: NSObjectProtocol? = {
        let env = ProcessInfo.processInfo.environment
        guard env.keys.contains(where: { $0.hasPrefix("FONDATION_") && $0 != "FONDATION_REPLAY_FIXTURES" }) else { return nil }
        return ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "parity capture")
    }()

    init() {
        // First: Release builds drop FONDATION_* test hooks before anything reads them.
        ReleaseEnvironmentGuard.apply()
        AccountKeychain.runSelfTestIfRequested() // Debug only, inert without FONDATION_KEYCHAIN_SELFTEST; no UI
        #if DEBUG
        Self.scheduleDebugLaunchHooks()
        #endif
        CrashDiagnosticsCollector.shared.start() // MetricKit crashes, kept locally (Settings > Diagnostics > Crashes)
        _ = Self.relaunchPlace
        // Debug only, inert without FONDATION_AUTOMATIONS_SNAPSHOT; runs before SwiftUI builds the scene.
        #if DEBUG
        AutomationsSnapshot.runIfRequested()
        #endif
        _ = Self.captureActivity
        // Texte sans lissage renforcé : traits plus fins, comme un rendu web.
        // Réglage "Font smoothing" (activé par défaut). Sur un écran 1x (pas Retina),
        // ces traits fins perdent un pixel sur deux et le texte paraît flou : on garde alors le
        // lissage de macOS. Pris en compte au lancement.
        let thin = UserDefaults.standard.object(forKey: Pref.fontSmoothing) as? Bool ?? true
        let maxScale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        if thin && maxScale >= 2 {
            UserDefaults.standard.register(defaults: ["AppleFontSmoothing": 0])
        }
    }

    /// The thread that was open when the previous run crashed or was killed (nil after a clean quit).
    private static let relaunchPlace = LaunchSession.shared.begin()

    var body: some Scene {
        // id "main": the menu bar extra and Settings open this window again once it is closed (BotsRouter).
        WindowGroup("Fondation", id: BotsRouter.mainWindowId) {
            FondationMacRootView(store: store, supervisor: supervisor, voice: voice)
                .protocolCompatibilityBanner(store) // other device too old or too new (FondationKit WireCompatibility.swift)
                .modifier(AppFontsRoot()) // Settings > Appearance: text size and fonts (AppFontsRoot.swift)
                .frame(minWidth: 1120, minHeight: 700)
                .deviceConnectorsHost(baseURL: store.baseURL) // [connectors] canal fondation-device et invites d'approbation
                .benchReduceMotion() // FONDATION_REDUCE_MOTION=1, Debug only (FondationKit Motion.swift)
                .macWhatsNew() // release notes once per edition, Help > What's New (MacWhatsNew.swift)
                .task {
                    MacQuitDelegate.store = store
                    // Lecture à voix haute hébergée : un refus du fournisseur ou une clé absente devient un toast.
                    VoiceController.onError = { msg in ToastCenter.shared.show(.error, "Could not read aloud", description: msg) }
                    MediaPlayback.onRefused = { ToastCenter.shared.show(.info, $0) }
                    ChatPerfProbe.startIfRequested(store: store) // perf bench, inert without FONDATION_PERF_PROBE
                    Task { await BrowserProfiles.shared.start() } // each browser profile has its own store
                    SettingsPerfProbe.startIfRequested() // Settings scroll bench, inert without FONDATION_PERF_SETTINGS
                    // Daemon relaunched after a crash, possibly on a new port: point the store at it.
                    supervisor.onDaemonRelaunched = { [store] url in store.reconnect(to: url) }
                    MacTimelineRestore.arm(Self.relaunchPlace) // and back to where the reader was in it
                    store.restore(Self.relaunchPlace) // after a crash: back to the thread that was open
                    if ProcessInfo.processInfo.environment["FONDATION_NEWTHREAD"] == "1" {
                        store.selectedThreadId = nil
                        store.draftRequested = true
                    } else if let tid = ProcessInfo.processInfo.environment["FONDATION_THREAD"] {
                        store.selectedThreadId = tid
                    }
                    if let url = await supervisor.ensureDaemonRunning(), url.absoluteString != store.baseURL.absoluteString {
                        store.reconnect(to: url)
                    } else {
                        store.startSync()
                    }
                    _ = AppUpdater.shared
                    ThreadNotifier.shared.start(store)
                    // [notices] Centre unique : appareils à approuver (compte et appairage), connexion,
                    // bannière en haut, cloche et notification système avec boutons (AppNoticeSources, FondationKit).
                    AppNoticeSources.start(store: store) { [store] in store.shell?.environment.name ?? Host.current().localizedName ?? "this Mac" }
                    // Garde anti auto-approbation : clics du helper (FOND) et du bureau à distance (FDSK) ignorés ;
                    // Always allow et l'approbation d'un appareil demandent Touch ID ou le mot de passe.
                    HelperEventGuard.install()
                    NoticeCenter.shared.confirmOwner = { reason in await OwnerAuthentication.confirm(reason: reason) }
                    Jumpspace.register() // bundled extension: store, surface and launchers in the registry (plan 5.5)
                    RemoteDesktopRequests.shared.start(store) // demande de contrôle du Mac : notification et bandeau Always allow / Allow once / Deny
                    MacShortcutHost.shared.attach(store) // Siri and Shortcuts (MacShortcutHost.swift, #3)
                    SnapShotService.shared.start() // Settings > SnapShots : raccourci global de capture
                    BotsStopHotkey.shared.start(store) // bots: global stop shortcut (KV bots.stop_hotkey)
                    // [browser] "Prendre la main" ouvre le panneau Browser sur l'onglet ; notification d'intervention.
                    PreviewStreamRouter.open = { tab in
                        ServerBrowserSelection.requestedTabId = tab
                        NotificationCenter.default.post(name: .fondationOpenInPreviewBrowser, object: nil)
                    }
                    BrowserInterventionNotifier.shared.start(store)
                    // Thème de l'app partagé avec l'iPhone (KV settings.appTheme du démon).
                    try? await Task.sleep(for: .seconds(1))
                    await store.pullTheme()
                    // Préférences de l'app importées (`fondationd import-settings` ou un autre appareil).
                    await ImportedClientPrefs.sync(store, platform: "mac")
                    BrowserProfiles.shared.addRequestedProfiles()
                }
                .onChange(of: store.selectedThreadId) { _, id in LaunchSession.shared.remember(threadId: id, baseURL: store.baseURL) }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    LaunchSession.shared.endCleanly()
                    supervisor.shutdownIfOwned()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1871, height: 1113)
        .commands {
            FondationCommands()
            BotsCommands(store: store) // [menus] Bots menu (BotsMenus.swift)
            CheckForUpdatesCommand()
            WhatsNewCommand() // Help > What's New in Fondation (MacWhatsNew.swift)
        }

        WindowGroup("Surface", id: "popout-surface", for: String.self) { $surfaceName in
            let surface = RightSurface(rawValue: surfaceName ?? "Diff") ?? .diff
            VStack(spacing: 0) {
                HStack {
                    Label(surface.rawValue, systemImage: surface.icon)
                        .font(.headline)
                    Spacer()
                }
                .padding(12)
                Divider()
                switch surface {
                case .diff:
                    DiffInspectorView(store: store) { store.sendThroughOutbox($0) } // kept until the host has it (#16)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("fd.diff.view")
                case .files:
                    FilesExplorerView(store: store) { store.sendThroughOutbox($0) }
                case .terminal:
                    LiveTerminalView(store: store)
                case .pullRequest, .linkedItems:
                    PullRequestsSurfaceView(store: store) { issue in
                        if let pid = store.activeProject?.id {
                            Task {
                                let tid = await store.createThread(projectId: pid, title: "#\(issue.number) \(issue.title)")
                                await store.sendTurn(text: "Fix issue #\(issue.number) (\(issue.url)): \(issue.title)", threadId: tid)
                            }
                        }
                    }
                case .browser:
                    BrowserPreviewView()
                case .device:
                    DeviceSurfaceView(store: store)
                case .sideChat:
                    SideChatView(store: store)
                case .subagents:
                    SubagentsPanelView(store: store, subagents: SubagentsPanelView.testSubagents, onOpenInMainView: { _ in }, onClose: {})
                default: surface.extensionView(store: store) // an extension's surface (ContributionRegistry)
                }
            }
            .frame(minWidth: 560, minHeight: 520)
        }

        Settings {
            FondationSettingsView(store: store)
        }

        BotsMenuBarExtra(store: store)
    }
}

struct FondationMacRootView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.appFonts) private var appFonts
    @Environment(\.openWindow) private var openWindow
    @Bindable var store: FondationStoreViewModel
    let supervisor: DaemonSupervisor
    let voice: VoiceController

    /// Composer text: held by an @Observable model read at body time only inside the composer subtree
    /// and the sidebar draft row, so a keystroke does not re-evaluate this `body` (ComposerDraftModel.swift).
    @State private var composerDraft = ComposerDraftModel()
    var promptText: String {
        get { composerDraft.text }
        nonmutating set { composerDraft.text = newValue }
    }
    private var promptBinding: Binding<String> { Bindable(composerDraft).text }
    @State private var selectedProvider = "claude-default"
    @State private var selectedModel = "Default"
    @State private var selectedMode = "auto"
    @State private var planMode = false
    @State private var pendingAttachments: [AssetRef] = []
    @State private var draftHovered = false
    @State private var sidebarFileDropTargeted = false

    @State private var openTabs: [RightSurface] = [.diff]
    @State private var rightSurface: RightSurface = .diff
    @State var showRightPanel = RightPanelChoice.atLaunch // closed, then as last left
    @State private var showSidebar = true
    @State private var showEnvCard = true
    /// Carte de détails du thread montrée à la demande quand le panneau droit est ouvert : la carte
    /// permanente est alors masquée, le bouton la fait apparaître sous lui comme un popover.
    /// FONDATION_OPEN_MENU=envcard : ouverte au lancement (captures).
    @State var envCardPeek = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "envcard"
    /// Cadres globaux du bouton panelList et de la zone de contenu : la carte à la demande s'aligne sous le bouton.
    @State private var envCardButtonFrame: CGRect = .zero
    @State private var envCardHostFrame: CGRect = .zero
    @FocusState private var paletteFocused: Bool
    @State var showSearchSheet = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "palette"
    /// UseInAnotherAppDialog (UseInAnotherAppSheet.swift).
    @State private var showUseInAnotherApp = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "mcp"
    @State private var showSettledDrawer = ProcessInfo.processInfo.environment["FONDATION_SETTLED_OPEN"] == "1"
    /// Folded project folders and the Chats section, kept across launches (as the iOS list).
    @AppStorage("sidebar.collapsedFolders") private var collapsedFoldersCSV = ""
    private var collapsedProjects: Set<String> {
        get { Set(collapsedFoldersCSV.split(separator: ",").map(String.init)) }
        nonmutating set { collapsedFoldersCSV = newValue.sorted().joined(separator: ",") }
    }
    @State private var searchQuery = ""
    @State private var newBranchName = ""
    @State private var didApplyLaunchState = false
    @State var showSettings = false
    @State private var searchActive = false
    @State private var showWorkingDrawer = false
    @State private var flatOverride = false
    @State private var browserTitle: String?
    private let launchBrowserURL = ProcessInfo.processInfo.environment["FONDATION_BROWSER_URL"].flatMap(URL.init(string:))
    @FocusState private var searchFocused: Bool
    @AppStorage(Pref.boringSidebar) private var boringSidebar = false
    @AppStorage(LabsW3.boringMultilineKey) private var boringMultiline = false
    @AppStorage(SidebarRowLayout.key) private var sidebarRowLayoutJSON = ""
    @AppStorage("pref.workingSection") private var workingSection = true
    @AppStorage("pref.confirmDelete") private var confirmDelete = true
    @AppStorage(Pref.navPRs) private var navPRs = true
    @AppStorage(Pref.navIssues) private var navIssues = true
    /// Simple or advanced interface (About > Show advanced settings). Simple hides Issues,
    /// Automations, the health dot and the advanced row actions (docs/ui-simplification/PLAN.md, lot 4).
    @UIModeSetting private var uiMode
    private var advancedUI: Bool { uiMode == .advanced }
    @AppStorage(ActivityKind.lastKey) private var activityKindLast = ActivityKind.pullRequests.rawValue
    @AppStorage(Pref.projectOrder) private var projectOrder = "updated_at"
    @AppStorage(ManualProjectOrder.key) private var manualProjectOrder = ""
    @AppStorage(Pref.sendShortcut) private var sendShortcut = "enter"
    /// Settings > Devices > "Use devices": lists Device in the "+" launcher and enables ⌥⌘M.
    @AppStorage(Pref.deviceHub) private var deviceHubOn = true
    @AppStorage(Pref.chatWidth) private var chatWidth = "comfortable"
    /// Settings > Chat > "Tool calls in chat": read by TimelineBlockCache; part of the rows key so a change redraws.
    @AppStorage(Pref.toolCallsInChat) private var toolCallsInChat = ToolCallsInChat.showAll.rawValue
    @AppStorage(Pref.composerContext) private var composerContext = false
    @AppStorage(Pref.panelAnimationMs) private var panelAnimationMs = 0
    @AppStorage(Pref.defaultModel) private var prefDefaultModel = ""
    @AppStorage(Pref.defaultEffort) private var prefDefaultEffort = "medium"
    @AppStorage(Pref.defaultWorkspace) private var prefDefaultWorkspace = "local"
    @AppStorage(OnboardingKeys.completed) private var onboarded = false

    // Composer
    @State private var modelId: String? = nil
    /// Thread (ou "draft") pour lequel l'utilisateur a choisi le modèle dans le sélecteur (ComposerSendTarget).
    @State private var modelPickedFor: String? = nil
    /// Dépôts git du projet du brouillon.
    @State private var draftRepositories: [ProjectRepository] = []
    @State private var effort = "medium"
    @State private var fast = false
    @State private var ultracode = false
    @State private var useWorktree = false
    @State var dictation = DictationController()
    @State var dictationField = DictationField()
    /// Thread où la dictée a commencé (nil = nouveau chat) : le texte y reste même si on change de thread.
    @State var dictationKey = ComposerDraftStore.newThreadKey
    /// The chat whose text the composer holds: the open chat can change a moment before the text does.
    @State var shownDraftKey: String?
    @State private var draftProjectId: String?

    // Carte env
    /// Onglet vierge « New tab » ouvert par le "+" : liste des surfaces, remplacé par le choix.
    /// FONDATION_OPEN_MENU=surfaces : ouvert et actif au lancement (captures).
    @State private var showBlankTab = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "surfaces"
    @State private var blankTabActive = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "surfaces"
    /// Open flags of the root's popovers (Projects scope, editor, branch pickers): read only inside
    /// `PopoverFlagHost`, so opening one does not re-evaluate this whole view (SidebarIsolation.swift).
    @State private var popovers = ShellPopoverFlags()
    @State private var showCommitSheet = false
    @State private var commitMessage = ""
    @State private var showAddScript = false
    @State private var showPreviousAgents = false
    @State private var envModel = EnvCardModel()
    @AppStorage(ThreadDetailsLayout.itemsKey) private var tdItems = ""
    @AppStorage(ThreadDetailsLayout.orderKey) private var tdOrder = ""
    @State private var scriptsRevision = 0

    // Pages plein écran (pied de sidebar) et navigation
    @State var page: MainPage?
    /// Bot page (BotPage.swift): the bot shown and its open tab.
    @State private var selectedBotId: String?
    @State private var botTab: BotTab = .conversation
    /// Automation page (AutomationPage.swift): the automation shown and its open tab.
    @State private var selectedAutomationId: String?
    @State private var automationTab: AutomationTab = .overview
    @State private var showAddProject = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "addproject"
    @State private var addSource: AddProjectSource?
    /// Palette Add project ouverte en choix de dossier ("Use folder"), ex. Move thread to project > Choose folder.
    @State private var useFolderAction: ((String) -> Void)?
    @State var showWelcome = false
    @State private var welcomeGate = SetupGuideLaunchGate() // cached guess, then the live shell settles it
    @State private var backStack: [String] = []
    @State private var forwardStack: [String] = []
    @State private var pendingDelete: ThreadSummary?
    @State private var paletteQuery = ""
    @State private var navigatingHistory = false
    @State private var renamingThreadId: String?
    @State private var renameText = ""
    /// Sidebar row hover: @Observable model read at body time only inside the row hosts (SidebarIsolation.swift).
    @State private var sidebarHover = SidebarHoverModel()
    private var hoveredThreadId: String? {
        get { sidebarHover.hoveredThreadId }
        nonmutating set { sidebarHover.hoveredThreadId = newValue }
    }
    /// Timeline row callbacks, created once so rows stay equal across passes (TimelineRowActions.swift).
    @State private var rowActions = TimelineRowActions()
    /// Archive en deux clics (Settings > General > Archive confirmation) : fil armé par le premier clic.
    @State private var archiveArmedId: String?
    @State private var snoozes = ThreadSnoozeStore()
    @State private var showFind = false
    @State private var findText = ""
    @State private var findIndex = 0
    @State private var closedTabs: [RightSurface] = []
    /// Onglet Device en cours de renommage ("Device tab name") et nom choisi (PanelTabStrip.swift).
    @State private var renamingDeviceTab = false
    @AppStorage("panel.deviceTabName") private var deviceTabName = ""
    @State private var browserMuted = false
    @State private var showSnoozedDrawer = false
    // Sidebar
    @State private var sb = SidebarState()
    @State private var customSnoozeIds: [String]?
    @State private var groupDialog: GroupDialogState?
    @State private var pendingBulkDelete: [String]?
    @State private var draggingThreadId: String?
    @State private var collapsedGroups: Set<String> = []
    @State private var sections = SidebarSectionState()
    /// Horloge de la sidebar : fait passer les threads de Snoozed à "Woke" sans action.
    /// Held by an @Observable model ticked by SidebarListHost and read at body time only inside the
    /// sidebar list, so a tick does not re-evaluate this `body` (SidebarIsolation.swift).
    @State private var sidebarClock = SidebarClockModel()
    private var sidebarNow: Date { sidebarClock.now }
    @FocusState private var renameFocused: Bool
    @AppStorage(Pref.confirmArchive) private var confirmArchive = true
    @State var triggers = ComposerTriggerController()
    @State var queued = QueuedMessagesStore()
    @State var stash = StashStore()
    @State var cx = ComposerExtras()
    @AppStorage(Pref.followUpBehavior) private var followUp = "steer"
    // Shell : raccourcis, palette, dialogues, bannières (Palette.swift, ShellCommands.swift, ShellViews.swift)
    @State private var keyRouter = ShellKeyRouter()
    @State private var banners = ShellBannerState()
    @State var showFilePicker = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "filepicker"
    @State var showProjectSearch = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "projectsearch"
    @State private var pickerFromPalette = false
    @State private var paletteStart: String?
    @State private var rightMaximized = false
    @State private var moveThread: ThreadSummary?
    @State private var continueThread: ThreadSummary?
    /// "Share with guest…" (Labs > Guest links) : feuille de création du lien invité, et état invité du fil ouvert.
    @State private var guestShareThread: ThreadSummary?
    @State private var guestMonitor = GuestShareMonitor()
    @AppStorage(Pref.guestLinks) private var guestLinksOn = false
    /// AddProjectToMachineDialog (menu Run on > Add to another machine). FONDATION_OPEN_DIALOG=addToMachine l'ouvre (preuve).
    @State private var addToMachine = ProcessInfo.processInfo.environment["FONDATION_OPEN_DIALOG"] == "addToMachine"
    @State private var hoverCardId: String?
    @State private var scrollTarget: String?
    /// Hauteur des bannières et du composer flottant posés sur le bas du fil.
    @State private var floatingComposerInset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Height of the composer itself (home and chat stage): places it in the middle of the home by an offset.
    @State private var stageComposerHeight: CGFloat = 112
    /// SwiftUI timeline: the reader is at the end, so a growing reply keeps the view there (TimelineFollow).
    @State private var timelineFollowsEnd = true
    /// The reader is scrolling the timeline: only then does a move up stop following the end.
    @State private var timelineUserScrolling = false
    @State private var minimapState = TimelineMinimapState()
    /// Jumps into the AppKit timeline and its "Scroll to end" state (TimelineAppKit.swift).
    @State private var timelineController = MacTimelineController()
    @State private var headerRenaming = false
    @State private var sidebarDragStart: Double?
    @AppStorage("fondation.sidebar.width") private var sidebarWidthPref: Double = 255

    private var sidebarWidth: CGFloat { CGFloat(min(420, max(200, sidebarWidthPref))) }
    private let rightWidth: CGFloat = 539

    private var preferredScheme: ColorScheme? {
        switch store.settings?.theme {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    private var translucent: Bool { store.settings?.translucentSidebar ?? true }

    var body: some View {
        HStack(spacing: 0) {
            if showSidebar {
                sidebar
                    // Leading-aligned and clipped: a too-wide row must never push the whole column off both edges.
                    .frame(width: sidebarWidth, alignment: .leading)
                    .clipped()
                    .background {
                        if translucent {
                            // Light: the .sidebar material samples the desktop behind the window, so a dark
                            // wallpaper (or a system in Dark mode) turned it a flat muddy grey that clashed
                            // with the light canvas and dulled the traffic lights. A veil of the theme's light
                            // sidebar color keeps a hint of vibrancy on a light surface.
                            ZStack {
                                TranslucentSidebarView()
                                if scheme == .light { FStyle.sidebarOpaque(scheme).opacity(0.86) }
                            }
                            .ignoresSafeArea()
                        } else {
                            FStyle.sidebarOpaque(scheme).ignoresSafeArea()
                        }
                    }
                Rectangle().fill(FStyle.panelDivider(scheme)).frame(width: 1).ignoresSafeArea()
                    .overlay { sidebarResizeHandle }
            }

            if !(rightMaximized && showRightPanel && !botInspectorShown) {
            chatColumn
                .frame(maxWidth: .infinity)
                .background(FStyle.canvas(scheme).ignoresSafeArea())
                // La carte à la demande ne vit qu'avec le panneau droit ouvert.
                .onChange(of: showRightPanel) { _, open in
                    if !open { envCardPeek = false }
                    // [bots] Opening the right panel on a bot's page closes its live surface.
                    if open && botInspectorShown { BotPaneState.shared.pane = nil }
                    // Rouvert après la fermeture du dernier onglet : revenir sur Diff plutôt qu'un panneau vide.
                    if open && openTabs.isEmpty && !showBlankTab { openTabs = [.diff]; rightSurface = .diff }
                }
            }

            if botInspectorShown, let botId = selectedBotId {
                // [bots] BOT-1: a bot's Today, Screen or Journal takes the right panel's place.
                Rectangle().fill(FStyle.panelDivider(scheme)).frame(width: 1).ignoresSafeArea()
                BotInspectorPanel(store: store, botId: botId) { botTab = .settings }
                    .frame(width: BotInspectorPanel.width)
                    .background(FStyle.canvas(scheme).ignoresSafeArea())
                    .transition(.move(edge: .trailing))
            } else if showRightPanel {
                Rectangle().fill(FStyle.panelDivider(scheme)).frame(width: 1).ignoresSafeArea()
                rightPanel
                    .frame(width: rightMaximized ? nil : rightWidth)
                    .frame(maxWidth: rightMaximized ? .infinity : rightWidth)
                    .background(FStyle.canvas(scheme).ignoresSafeArea())
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(PanelAnimation.curve(ms: panelAnimationMs), value: showSidebar)
        .animation(PanelAnimation.curve(ms: panelAnimationMs), value: showRightPanel)
        .modifier(TransitionProbeMarks(threadId: store.selectedThreadId, page: page?.rawValue, settings: showSettings,
                                       sidebar: showSidebar, rightPanel: showRightPanel))
        .onChange(of: chatCovered, initial: true) { _, covered in NoticeCenter.shared.coverChat(covered) }
        .ignoresSafeArea()
        .fPopoverHost()
        .blur(radius: showAddProject || showSearchSheet ? 2 : 0)
        .overlay { SettingsOverlay(store: store, shown: $showSettings) }
        .overlay {
            // Usage est une modale 1280x960 centrée qui assombrit toute la fenêtre, comme Settings.
            // UsagePage se positionne elle-même au centre de la fenêtre ; son bouton fermer poste "back".
            ZStack {
            if page == .usage {
                ZStack {
                    Color.black.opacity(0.8).ignoresSafeArea()
                        .onTapGesture { page = nil }
                    UsagePage(store: store)
                }
                .ignoresSafeArea()
                .transition(.opacity)
            }
            }
            .animation(FMotion.fade, value: page == .usage)
        }
        .overlay {
            // Palette ⌘K : même dialogue que "Add project", fond noir 64 %.
            if showSearchSheet {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.64).ignoresSafeArea()
                        .onTapGesture { showSearchSheet = false }
                    GeometryReader { geo in
                        CommandPaletteView(root: paletteSections, onQuery: { q in if !q.isEmpty { await store.search(q) } },
                                           onClose: { showSearchSheet = false }, start: paletteStart.flatMap(paletteSubmenu))
                            .frame(maxWidth: .infinity)
                            .padding(.top, (geo.size.height * 0.25).rounded())
                    }
                }
                .ignoresSafeArea()
            }
        }
        .overlay { shellOverlays }
        .sheet(isPresented: $showUseInAnotherApp) {
            UseInAnotherAppSheet(store: store, onClose: { showUseInAnotherApp = false },
                                 onManageAccess: { showUseInAnotherApp = false; openSettings(.sharing) })
        }
        .overlay { WorktreeLayoutApprovalOverlay() }
        .overlay {
            // Dialogue "Add project" centré sur fond assombri, pas une feuille macOS.
            if showAddProject {
                ZStack(alignment: .top) {
                    // Fond noir 64 % flouté, dialogue centré horizontalement, haut à 25 % de la fenêtre.
                    Color.black.opacity(0.64).ignoresSafeArea()
                        .onTapGesture { showAddProject = false; addSource = nil }
                    GeometryReader { geo in
                        AddProjectSheet(store: store, initialSource: addSource, onAdded: { added in
                            Task { await store.refreshProjectContext(projectId: added.projectId) }
                            draftProjectId = added.projectId
                        }, onClose: { showAddProject = false; addSource = nil; useFolderAction = nil }, onUseFolder: useFolderAction)
                        .fixedSize()
                        .frame(maxWidth: .infinity)
                        .padding(.top, (geo.size.height * 0.25).rounded())
                    }
                    Button("") { showAddProject = false; addSource = nil }
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                }
                .ignoresSafeArea()
                .transition(.opacity)
            }
        }
        .overlay {
            if let ids = customSnoozeIds {
                CustomSnoozeDialog(count: ids.count, onSnooze: { d in snooze(ids, until: d); customSnoozeIds = nil },
                                   onEditOptions: { customSnoozeIds = nil; openSettings(.threads) },
                                   onClose: { customSnoozeIds = nil })
            } else if let g = groupDialog {
                ThreadGroupDialog(renaming: g.renaming, onSave: { name in
                    if let old = g.renaming { collapsedGroups.remove(old) }
                    setGroup(g.ids, name); groupDialog = nil
                }, onClose: { groupDialog = nil })
            }
        }
        .overlay {
            if showWelcome {
                WelcomeView(store: store) { onboarded = true; showWelcome = false }
                    .background(FStyle.canvas(scheme))
                    .ignoresSafeArea()
            }
        }
        .background(WindowChromeConfigurator())
        .preferredColorScheme(preferredScheme)
        // Accent unique (palette d'accent ou thème) : liens, contrôles système, sélections.
        .tint(FStyle.accent(scheme))
        .sheet(isPresented: $showCommitSheet) {
            CommitSheet(message: $commitMessage, onCommit: {
                commitCurrent(push: false)
            }, onCommitAndPush: {
                commitCurrent(push: true)
            }, changeSummary: store.gitStatus.map { "\($0.dirtyFiles) changed files" })
        }
        .sheet(isPresented: $showAddScript) {
            AddProjectScriptSheet { script in
                if let pid = store.activeProject?.id { ProjectScriptStore(projectId: pid).upsert(script); scriptsRevision += 1 }
                showAddScript = false
            }
        }
        .sheet(item: $guestShareThread) { t in // GuestShareDialog
            GuestShareCreateView(store: store, threadId: t.id) {
                guestShareThread = nil
                Task { await guestMonitor.refresh(store) }
            }
        }
        .sheet(item: Bindable(envModel).editingScript) { script in
            AddProjectScriptSheet(initial: script) { edited in
                if let pid = store.activeProject?.id { ProjectScriptStore(projectId: pid).upsert(edited); scriptsRevision += 1 }
                envModel.editingScript = nil
            }
        }
        .alert("Delete chat \"\(pendingDelete?.title ?? "")\"?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button("Cancel", role: .cancel) { pendingDelete = nil }
            Button("Delete", role: .destructive) {
                if let t = pendingDelete { Task { await store.deleteThread(t.id) } }
                pendingDelete = nil
            }
        } message: { Text("This permanently clears conversation history for this chat.") }
        .alert(pendingBulkDelete?.count ?? 0 > 1 ? "Delete \(pendingBulkDelete?.count ?? 0) chats?" : "Delete chat \"\(pendingBulkDelete.flatMap { ids in visibleThreads.first { $0.id == ids.first } ?? store.settledThreads.first { $0.id == ids.first } }?.title ?? "")\"?",
               isPresented: Binding(get: { pendingBulkDelete != nil }, set: { if !$0 { pendingBulkDelete = nil } })) {
            Button("Cancel", role: .cancel) { pendingBulkDelete = nil }
            Button("Delete", role: .destructive) {
                if let ids = pendingBulkDelete { sb.selection.subtract(ids); Task { for id in ids { await store.deleteThread(id) } } }
                pendingBulkDelete = nil
            }
        } message: { Text(pendingBulkDelete?.count ?? 0 > 1 ? "This permanently clears conversation history for these chats." : "This permanently clears conversation history for this chat.") }
        .task(id: store.baseURL) { await sb.migrateLegacyArchived(store); await store.refreshArchivedThreads() }
        .onReceive(NotificationCenter.default.publisher(for: ProjectsSettingsPage.togglePinNotification)) { n in if let id = n.object as? String { sb.toggleProjectPin(id) } }
        .onReceive(NotificationCenter.default.publisher(for: ScheduledSettingsPage.openThreadNotification)) { n in
            if let id = n.object as? String { showSettings = false; if let bot = store.bots.first(where: { $0.homeThreadId == id }) { openBot(bot.id) } else { page = nil; store.openChat(id) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: SettingsRootView.openWelcomeNotification)) { _ in
            showSettings = false; showWelcome = true; welcomeGate.settle()
        }
        .onAppear {
            if !prefDefaultModel.isEmpty, modelId == nil { modelId = prefDefaultModel }
            effort = prefDefaultEffort
            useWorktree = prefDefaultWorkspace == "worktree"
        }
        .onReceive(NotificationCenter.default.publisher(for: .fondationCommand)) { note in
            handleCommand(note.object as? String ?? "")
        }
        // "Open file in preview browser" (aperçu de fichier HTML) : ouvre l'onglet Browser.
        .onReceive(NotificationCenter.default.publisher(for: .fondationOpenInPreviewBrowser)) { _ in open(.browser) }
        // Menu d'un lien de fichier / d'une image dans une réponse (FondationKit FileLinkCommands).
        .onReceive(NotificationCenter.default.publisher(for: .fondationFileLinkCommand)) { note in
            FileLinkCommandHandler.handle(note, store: store, openFile: { path in
                let root = store.activeProject?.rootPath ?? ""
                open(.files)
                if let pid = store.activeProject?.id { Task { await store.readFile(projectId: pid, path: path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path) } }
            }, openDiff: { open(.diff) }, openBrowser: { open(.browser) })
        }
        // Settings > Diffs: a finished turn opens its pull request or Changes (ProactivePanelOpener.swift).
        .modifier(ProactivePanelOpener(store: store, panelOpen: showRightPanel) { open($0) })
        .modifier(ScreenReaderSupport(store: store)) // Settings > Chat > Screen reader
        .modifier(MacActionFailureToast(store: store)).modifier(MacOutboxFlush(store: store)) // messages leave whatever the window shows (#16)
        .onAppear { installShellKeys(); AgentBrowserWatcher.shared.start(store: store) } // [agent-browser] ServerBrowserPanel.swift
        .onChange(of: store.selectedThreadId) { old, new in
            if let old, old != new, !navigatingHistory { backStack.append(old); forwardStack.removeAll() }
            navigatingHistory = false
            if let new { showPage(ofChat: new) }
            shellThreadChanged(from: old, to: new); SeenChats.shared.moved(from: old, to: new)
            guestMonitor.watch(store, threadId: new)
        }
        .onReceive(NotificationCenter.default.publisher(for: .fondationOpenChatAskedAgain, object: store)) { _ in
            if let id = store.selectedThreadId { showPage(ofChat: id) }
        }
        .onAppear { guestMonitor.watch(store, threadId: store.selectedThreadId) }
        .modifier(ComposerThreadModeSync(store: store, selectedMode: $selectedMode)) // ComposerPermissionChip.swift
        .onAppear { applyLaunchStateIfNeeded() }
        .botsSheetHost(store: store) { openBot($0, tab: $1) } // New bot and helper permissions sheets
        // Bots menu (menu bar): the bot whose page is open gets Today, Screen, Journal and Pause.
        .onChange(of: page == .bot ? selectedBotId : nil, initial: true) { _, id in MacBotFocus.shared.botId = id }
        .onReceive(NotificationCenter.default.publisher(for: .fondationBotDeleted)) { n in
            if page == .bot, selectedBotId == n.object as? String { closeBot() }
        }
        .onChange(of: store.isConnected) { _, _ in applyLaunchStateIfNeeded(); settleWelcomeGuide() }
        .onChange(of: store.shell?.activeThreads) { _, threads in
            let working = threads?.contains(where: { $0.runState.isWorking }) ?? false
            supervisor.updateKeepAwake(isWorking: working, enabled: store.settings?.keepAwakeWhileWorking ?? true)
            applyLaunchStateIfNeeded()
        }
    }

    /// Permet de figer un état d'écran pour les captures de parité (FONDATION_THREAD, FONDATION_SURFACE, FONDATION_ENV_CARD).
    /// First live shell from the daemon: it decides the guide, not the cache (SetupGuideLaunchGate).
    private func settleWelcomeGuide() {
        guard !onboarded, store.isConnected, !store.shellIsStale,
              let show = welcomeGate.live(hasProjects: !(store.shell?.projects.isEmpty ?? true)) else { return }
        showWelcome = show
    }

    private func applyLaunchStateIfNeeded() {
        guard !didApplyLaunchState, store.shell != nil else { return }
        didApplyLaunchState = true
        let env = ProcessInfo.processInfo.environment
        if let s = env["FONDATION_SURFACE"], let surf = RightSurface.allCases.first(where: { $0.key == s }) {
            if !openTabs.contains(surf) { openTabs.append(surf) }
            rightSurface = surf
        }
        // FONDATION_TABS=terminal,files,... : ouvre d'autres onglets (captures de la barre d'onglets).
        for key in (env["FONDATION_TABS"] ?? "").split(separator: ",") {
            if let surf = RightSurface.allCases.first(where: { $0.key == String(key) }), !openTabs.contains(surf) {
                openTabs.append(surf)
            }
        }
        if env["FONDATION_ENV_CARD"] == "0" { showEnvCard = false }
        // Ouvert après la première présentation : ouvert pendant le lancement, la fenêtre restait à 0×0 hors écran.
        if env["FONDATION_SETTINGS"] == "1" { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { showSettings = true } }
        if let d = env["FONDATION_FLOAT_DEVICE"] { store.floatingDeviceId = d }
        if let q = env["FONDATION_SEARCH"] {
            searchActive = true; searchQuery = q
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { searchFocused = true }
            if !q.isEmpty { Task { await store.search(q) } }
        }
        if env["FONDATION_FLAT"] == "1" { flatOverride = true }
        // First-run guide: shown until finished or skipped, resumed after a quit half way (FondationKit SetupProgress.swift).
        if env["FONDATION_WELCOME"] == "1" { showWelcome = true; welcomeGate.settle() }
        else if !onboarded { showWelcome = welcomeGate.initial(cachedHasProjects: store.shell.map { !$0.projects.isEmpty }); settleWelcomeGuide() }
        if let pg = env["FONDATION_PAGE"] {
            page = MainPage(rawValue: pg)
            // La restauration du dernier fil (selectedThreadId) remet page à nil : réappliquer après.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { page = MainPage(rawValue: pg) }
        }
        // FONDATION_BOT=<id> FONDATION_BOT_TAB=today|conversation|screen|journal|settings: a bot's page (captures).
        if let bid = env["FONDATION_BOT"] {
            let tab = BotTab(rawValue: env["FONDATION_BOT_TAB"] ?? "") ?? .conversation
            openBot(bid, tab: tab)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { openBot(bid, tab: tab) }
        }
        if env["FONDATION_NEWTHREAD"] == "1" {
            store.selectedThreadId = nil; store.currentPage = nil
            // Captures : brouillon « No project » (sélecteur de projet sous le titre).
            if env["FONDATION_DRAFT_NO_PROJECT"] == "1" { startDraftWithoutProject() }
            return
        }
        if let tid = env["FONDATION_THREAD"] {
            Task {
                try? await Task.sleep(for: .milliseconds(900))
                await store.loadThread(tid)
                if let pid = store.selectedThread?.projectId {
                    await store.refreshProjectContext(projectId: pid)
                    await store.refreshGit(projectId: pid)
                }
            }
        }
    }

    // ── Sidebar (structure, fond transparent macOS) ──
    // Récent : liste plate de cartes. Épinglés puis actifs (sans en-têtes hors glisser-déposer),
    // étagères Working / Snoozed / Settled poussées en bas, lignes fines pour Snoozed et Settled.

    /// Wordmark texte bicolore : « Fondation » en couleur forte, « Ultra » à l'accent du thème. Pas de logo.
    /// Même vue que les écrans vides (FondationWordmark, FondationKit).
    private func wordmark(size: CGFloat, ultra: Bool = true) -> some View {
        FondationWordmark(size: size, ultra: ultra)
    }

    private func sidebarTitleRow(size: CGFloat, arrows: Bool) -> some View {
        HStack(spacing: 2) {
            Button { page = nil; startDraft() } label: {
                wordmark(size: size).padding(.leading, 2)
            }
            .buttonStyle(.plain)
            .help("Fondation home")
            .accessibilityLabel("Fondation home")
            Spacer(minLength: 4)
            NoticeInboxButton(size: 13) // [notices] cloche : ce qui attend une réponse
            if arrows {
                ChromeIcon(symbol: "arrow.left", size: 12) { goBack() }
                    .disabled(backStack.isEmpty)
                    .opacity(backStack.isEmpty ? 0.4 : 1)
                    .help("Go back (⌘[)")
                ChromeIcon(symbol: "arrow.right", size: 12) { goForward() }
                    .disabled(forwardStack.isEmpty)
                    .opacity(forwardStack.isEmpty ? 0.4 : 1)
                    .help("Go forward (⌘])")
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Ligne titre : feux (système) + toggle + nom + navigation
            HStack(spacing: 2) {
                Spacer().frame(width: 82)
                FIconButton(icon: .sidebarLeft, help: "Toggle sidebar (⌘B)") { showSidebar.toggle() }
                // Le logo ramène à l'accueil (nouveau brouillon).
                // Wordmark complet « Fondation Ultra » toujours : si la place manque, les flèches
                // retour/avance disparaissent (⌘[ et ⌘] restent), puis le texte rétrécit.
                ViewThatFits(in: .horizontal) {
                    sidebarTitleRow(size: 14, arrows: true)
                    sidebarTitleRow(size: 13, arrows: true)
                    sidebarTitleRow(size: 14, arrows: false)
                    sidebarTitleRow(size: 13, arrows: false)
                    sidebarTitleRow(size: 12, arrows: false)
                    sidebarTitleRow(size: 11, arrows: false)
                }
            }
            .frame(height: 52)
            .padding(.trailing, 10)

            sidebarSearchRow
            // Primary nav: Health (MacHealthPage.swift), like the Claude app's sidebar item.
            SidebarHealthNavRow(active: columnPage == .health) { page = columnPage == .health ? nil : .health }

            GeometryReader { geo in
                ScrollView {
                    // Own `body` and clock timer: a tick re-evaluates the list, not the window.
                    SidebarListHost(clock: sidebarClock) {
                        sidebarListContent
                    }
                    .frame(minHeight: geo.size.height, alignment: .top)
                }
                .scrollIndicators(.never)
            }

            // Ligne d'alerte (mémoire, fournisseurs, mise à jour, connexion), seulement s'il y a une action.
            SidebarHealthFooter(store: store, onOpenProviders: { openSettings(.providers) },
                                onRestartDaemon: { Task { if let url = await supervisor.ensureDaemonRunning() { store.reconnect(to: url) } } }, placement: .banner)
            // Pied : les raccourcis restent toujours là, même sur une page (PR, Issues). Pas de ligne
            // "Back" : l'icône de la page ouverte est mise en avant et la referme au second clic ;
            // Échap, ⌘[ ou un clic sur un thread ramènent aussi au thread.
            HStack(spacing: 4) {
                // Boutons 32 x 32, icônes lucide 16 en 8B8B8B, pas de 36.
                FIconButton(icon: .settings, size: 32, help: "Settings (⌘,)", restColor: FStyle.hex(0x8B8B8B)) { showSettings = true }
                // One entry for Pull requests and Issues: the page's toggle switches between them,
                // the button reopens the last one chosen (ActivityListChrome.swift).
                if navPRs || navIssues {
                    let onActivity = columnPage == .pullRequests || columnPage == .issues
                    FIconButton(icon: .pullRequests, active: onActivity, size: 32, help: ActivityKind.navHelp(prs: navPRs, issues: navIssues), restColor: FStyle.hex(0x8B8B8B)) {
                        page = onActivity ? nil : MainPage(rawValue: ActivityKind.navTarget(last: activityKindLast, prs: navPRs, issues: navIssues).rawValue)
                    }
                    .accessibilityIdentifier("fd.sidebar.activity")
                }
                if let u = sb.undo {
                    SidebarUndoPill(undo: u) { runUndo() }.transition(.opacity)
                }
                Spacer(minLength: 0)
                // Témoin de santé quand tout va bien (un point) ; les alertes ont leur ligne au-dessus.
                SidebarHealthFooter(store: store, onOpenProviders: { openSettings(.providers) },
                                    onRestartDaemon: { Task { if let url = await supervisor.ensureDaemonRunning() { store.reconnect(to: url) } } }, placement: .indicator)
                    .advancedOnly()
            }
            .padding(.leading, 10)
            .padding(.trailing, 10)
            .frame(height: 40)
            // Barre de compte pleine largeur (SidebarAccountBar.swift) et son menu.
            SidebarAccountBar(openSettings: { openSettings($0) }, openUsage: { page = .usage },
                              appearance: currentAppearance, setAppearance: { setAppearance($0) },
                              limitsBase: store.baseURL)
                // Réglages > Account > Usage (mode simple) ouvre la page Usage.
                .onReceive(NotificationCenter.default.publisher(for: SettingsRootView.openUsageNotification)) { _ in page = .usage }
        }
        .background {
            // Échap vide la multi-sélection.
            if !sb.selection.isEmpty {
                Button("") { sb.selection = []; sb.anchorId = nil }.keyboardShortcut(.cancelAction).opacity(0)
            } else if columnPage != nil, page != .bot {
                // Échap referme la page (PR, Issues) et rend le thread, sans ligne "Back" dans la sidebar.
                Button("") { page = nil }.keyboardShortcut(.cancelAction).opacity(0)
            }
        }
        .animation(.easeOut(duration: 0.18), value: sb.undo?.id)
        // Déposer des dossiers sur la sidebar les ajoute comme projets.
        .onDrop(of: [.fileURL], isTargeted: $sidebarFileDropTargeted) { addDroppedFolders($0) }
        .overlay { if sidebarFileDropTargeted { SidebarFolderDropOverlay() } }
        .task { await runSidebarDropInject() }
    }

    /// Recherche + sélecteur de portée "Projects" + nouveau thread.
    private var sidebarSearchRow: some View {
        HStack(spacing: 0) {
            if searchActive {
                HStack(spacing: 6) {
                    FIcon(name: .search, size: 16, color: FStyle.fgMuted(scheme))
                    TextField("Search", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .textFont(FStyle.body)
                        .focused($searchFocused)
                        .accessibilityLabel("Search chats")
                        .accessibilityIdentifier("fd.sidebar.search")
                        .onSubmit {
                            sb.rememberSearch(searchQuery)
                            if let hit = sidebarSearchHits.first { open(hit) }
                        }
                        .onExitCommand { closeSearch() }
                        .onChange(of: searchQuery) { _, val in
                            if !val.isEmpty { Task { await store.search(val) } }
                        }
                    if searchQuery.isEmpty && !sb.recentSearches.isEmpty {
                        Menu {
                            ForEach(sb.recentSearches, id: \.self) { q in
                                Button(q) { searchQuery = q; Task { await store.search(q) } }
                            }
                            Divider()
                            Button("Clear search history") { searchQuery = ""; sb.clearSearchHistory() }
                        } label: {
                            Image(systemName: "clock.arrow.circlepath").glyphFont(11).foregroundStyle(FStyle.fgMuted(scheme))
                                .frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .help("Recent searches")
                    }
                    if !searchQuery.isEmpty {
                        Button { searchQuery = ""; searchFocused = true } label: {
                            FIcon(name: .x, size: 12, color: FStyle.fgMuted(scheme)).frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help("Clear chat search")
                    }
                }
                .foregroundStyle(FStyle.text(scheme))
                .padding(.leading, 8).padding(.trailing, 4)
                .frame(height: 32)
                .background(FStyle.fieldBg(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(searchFocused ? FStyle.focusRing(scheme) : FStyle.fieldBorder(scheme), lineWidth: 1))
                .onChange(of: searchFocused) { _, f in if !f && searchQuery.isEmpty { searchActive = false } }
            } else {
                Button {
                    searchActive = true
                    DispatchQueue.main.async { searchFocused = true }
                } label: {
                    HStack(spacing: 8) {
                        FIcon(name: .search, size: 16, color: FStyle.fgMuted(scheme))
                        Text("Search")
                            .textFont(14)
                            .foregroundStyle(FStyle.fgMuted(scheme))
                        Spacer()
                    }
                    .padding(.leading, 8)
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Same id as the field it opens: press it, then type into it.
                .accessibilityIdentifier("fd.sidebar.search")
            }
            // Project scope filter: advanced. In simple mode it shows only while a scope set in
            // advanced mode is active, so the list can always go back to all projects.
            if advancedUI || sb.scope != "all" {
            PopoverFlagHost(flags: popovers, flag: \.scope) { scopeOpen in
            Button { scopeOpen.wrappedValue.toggle() } label: {
                Group {
                    if let p = scopedProject {
                        FProjectBadge(name: p.name, size: 16)
                    } else if sb.scope == "none" {
                        RoundedRectangle(cornerRadius: 3).strokeBorder(FStyle.fgMuted(scheme), style: StrokeStyle(lineWidth: 1.3, dash: [2, 2])).frame(width: 14, height: 14)
                    } else {
                        FIcon(name: .folder, size: 16, color: scopeOpen.wrappedValue ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                    }
                }
                .frame(width: 28, height: 28)
                .background(scopeOpen.wrappedValue ? FStyle.fg(scheme).opacity(scheme == .dark ? 0.06 : 0.07) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Projects")
            .accessibilityLabel("Projects")
            .fPopover(isPresented: scopeOpen, id: "sidebar-scope", placement: .belowLeading, gap: 5) {
                ProjectScopeMenu(projects: (store.shell?.projects ?? []).filter { !$0.isBotProject }, state: sb,
                                 onAddProject: { showAddProject = true },
                                 onProjectSettings: { _ in showSettings = true },
                                 onClose: { popovers.scope = false })
            }
            }
            }
            FIconButton(icon: .newThread, help: !advancedUI ? "New chat (⌘N)" : store.activeProject == nil ? "New chat (⌘N)" : "New chat (⌘N)\nNew chat in current project: Shift+click") {
                // Maj-clic = nouveau thread dans le projet courant.
                if NSEvent.modifierFlags.contains(.shift), let pid = store.activeProject?.id { startDraft(projectId: pid) } else { startDraft() }
            }
            .accessibilityIdentifier("fd.sidebar.newThread")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 48)
    }

    @ViewBuilder
    private var sidebarListContent: some View {
        if store.shell == nil {
            Text(store.isConnected ? "No projects" : "Connecting to fondationd…")
                .textFont(FStyle.small).foregroundStyle(FStyle.textMuted(scheme)).padding(17)
        } else if !searchQuery.isEmpty {
            let hits = sidebarSearchHits
            let mainHit = mainChat?.title.localizedCaseInsensitiveContains(searchQuery.trimmingCharacters(in: .whitespaces)) == true
            if mainHit { mainChatRow }
            ForEach(hits) { cardRow($0) }
            let messageHits = store.searchResults.filter { h in !hits.contains { $0.id == h.threadId } && !(mainHit && h.threadId == MainChat.threadId) }
            if !messageHits.isEmpty {
                sectionLabel("In messages")
                ForEach(messageHits.prefix(12)) { h in
                    if let t = visibleThreads.first(where: { $0.id == h.threadId }) {
                        Button { sb.rememberSearch(searchQuery); open(t) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(h.threadTitle).textFont(13, weight: .medium).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(1)
                                SearchMatchExcerpt(hit: h, query: searchQuery, size: 12, lineLimit: 2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
                        }
                        .buttonStyle(FRowButtonStyle())
                        .padding(.horizontal, 8)
                    }
                }
            }
            if hits.isEmpty && messageHits.isEmpty && !mainHit {
                Text("No matching chats").textFont(FStyle.small).foregroundStyle(FStyle.textMuted(scheme)).padding(17)
            }
        } else if boringSidebar && !flatOverride {
            // "Boring sidebar" (group by project), same model as the iOS list (design/chat-list):
            // Pinned, Chats without a project, then Projects (3 latest chats each), Snoozed and Settled below.
            mainChatRow
            draftRow
            automationsSection
            botsSection
            if !pinnedThreads.isEmpty { sectionLabel("Pinned") }
            ForEach(pinnedThreads) { cardRow($0) }
            let standalone = activeThreads.filter { ThreadListOrder.isStandalone($0, knownProjects: Set(sidebarProjects.map(\.id))) }
            if !standalone.isEmpty { chatsSection(standalone) }
            // Only projects with a conversation in progress get a folder (a scoped or drafting project stays).
            let folders = sidebarProjects.filter { p in
                (sb.scope == "all" || sb.scope == p.id)
                    && (sb.scope == p.id || draftProjectId == p.id || activeThreads.contains { $0.projectId == p.id })
            }
            if !folders.isEmpty { sectionLabel("Projects") }
            ForEach(folders) { project in
                projectSection(project, threads: activeThreads.filter { $0.projectId == project.id })
            }
            Spacer(minLength: 12)
            sidebarShelves
        } else {
            mainChatRow
            automationsSection
            botsSection
            if store.shell != nil && sidebarProjects.isEmpty && pinnedThreads.isEmpty && activeThreads.isEmpty {
                // État vide sans projet, bouton "Add project".
                SidebarEmptyProjects { showAddProject = true }
            } else if pinnedThreads.isEmpty && activeThreads.isEmpty && workingThreads.isEmpty && snoozedThreads.isEmpty {
                // « No active threads in X » s'il reste des threads réglés, sinon « No threads in X yet ».
                let scopedName = scopedProject?.name ?? "No project"
                let hasSettled = store.settledThreads.contains { sb.scope == "all" || $0.projectId == sb.scope }
                Text(sb.scope == "all" ? "No chats yet" : (hasSettled ? "No active chats in \(scopedName)" : "No chats in \(scopedName) yet"))
                    .textFont(12).foregroundStyle(FStyle.textMuted(scheme))
                    .frame(maxWidth: .infinity).frame(height: 64)
                if sb.scope != "all" {
                    Button("Show all projects") { sb.scope = "all" }.buttonStyle(.plain)
                        .textFont(12, weight: .medium).foregroundStyle(FStyle.fg(scheme)).frame(maxWidth: .infinity)
                }
            }
            draftRow
            if draggingThreadId != nil { sectionLabel("Pinned", target: true).onDrop(of: [.text], isTargeted: nil) { dropThread($0, onto: nil, section: "pinned") } }
            // Les groupes épinglés gardent leur en-tête (menu "Unpin group").
            ForEach(grouped(pinnedThreads), id: \.key) { entry in
                if let name = entry.group {
                    groupHeader(name, threads: entry.threads)
                    if !collapsedGroups.contains(name) { ForEach(entry.threads) { cardRow($0) } }
                } else {
                    ForEach(entry.threads) { cardRow($0) }
                }
            }
            if draggingThreadId != nil { sectionLabel("Active", target: true).onDrop(of: [.text], isTargeted: nil) { dropThread($0, onto: nil, section: "active") } }
            ForEach(groupedActive, id: \.key) { entry in
                if let name = entry.group {
                    groupHeader(name, threads: entry.threads)
                    if !collapsedGroups.contains(name) { ForEach(entry.threads) { cardRow($0) } }
                } else {
                    ForEach(entry.threads) { cardRow($0) }
                }
            }
            Spacer(minLength: 12)
            sidebarShelves
        }
    }

    /// Étagères du bas : Working (si activée et non vide), Snoozed (si non vide), Settled (toujours).
    @ViewBuilder
    private var sidebarShelves: some View {
        if workingSection && !workingThreads.isEmpty {
            shelfHeader("Working", count: workingThreads.count, expanded: showWorkingDrawer) { showWorkingDrawer.toggle() }
            if showWorkingDrawer { ForEach(workingThreads) { cardRow($0) } }
        }
        if !snoozedThreads.isEmpty {
            shelfHeader("Snoozed", count: snoozedThreads.count, expanded: showSnoozedDrawer) { showSnoozedDrawer.toggle() }
            if showSnoozedDrawer { ForEach(snoozedThreads) { slimRow($0, kind: .snoozed) } }
        }
        shelfHeader("Settled", count: settledShownCount, expanded: showSettledDrawer) {
            showSettledDrawer.toggle()
            if showSettledDrawer { Task { await store.refreshSettledThreads() } }
        }
        .onDrop(of: [.text], isTargeted: nil) { dropThread($0, onto: nil, section: "settled") }
        .contextMenu {
            Button("Archive settled") { archiveSettled() }.disabled(settledShownCount == 0)
            Button("Show archived chats") { openSettings(.archive) }
        }
        // An open Settled drawer follows settles made elsewhere (auto-settle, another client) live.
        .task(id: store.shell?.settledCount) { if showSettledDrawer { await store.refreshSettledThreads() } }
        .task(id: store.shell != nil) { await sb.migrateLegacyAutoSettleOptOut(store) }
        if showSettledDrawer {
            let homes = botHomeThreadIds
            let settled = store.settledThreads.filter { inScope($0) && !isBotProject($0.projectId) && !homes.contains($0.id) }
            if settled.isEmpty {
                Text("No settled chats").textFont(FStyle.small).foregroundStyle(FStyle.textMuted(scheme)).padding(.horizontal, 18).frame(height: 30)
            }
            ForEach(settled.prefix(sections.settledLimit)) { slimRow($0, kind: .settled) }
            SettledMoreRow(state: sections, loaded: settled.count,
                           total: max(settled.count, settledShownCount)) {
                await SidebarSectionState.loadSettled(store)
            }
            if !settled.isEmpty {
                ArchiveShelfButton(title: "Archive settled", icon: "archivebox") { archiveSettled() }
            }
        }
        if !store.archivedThreadIds.isEmpty {
            ArchiveShelfButton(title: "Archived chats", icon: "archivebox", count: store.archivedThreadIds.count) { openSettings(.archive) }
        }
    }

    private func shelfHeader(_ title: String, count: Int, expanded: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack {
                Text(title).textFont(FStyle.small)
                Spacer()
                Text("\(count)").textFont(FStyle.small)
                Image(systemName: expanded ? "chevron.down" : "chevron.right").glyphFont(9.5, weight: .semibold)
            }
            .foregroundStyle(FStyle.text(scheme))
            .padding(.horizontal, 18)
            .frame(height: 33)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The main chat (#28, MacMainChat.swift): first, once, whatever the project filter.
    private var mainChatRow: some View {
        MacMainChatRow(store: store, selected: markedChatId == MainChat.threadId, onOpen: { open($0) }, menu: mainChatSMItems)
    }
    private var mainChat: ThreadSummary? { visibleThreads.first(where: MainChatCenter.shared.owns) }

    /// Automations section (AutomationsSidebarSection.swift), above the bots.
    private var automationsSection: some View {
        AutomationsSidebarSection(store: store, activeId: page == .automation ? selectedAutomationId : nil) { openAutomation($0.id) }
            .advancedOnly()
    }

    /// Bots section (BotsSidebarSection.swift), above the projects.
    private var botsSection: some View {
        BotsSidebarSection(store: store, activeBotId: page == .bot ? selectedBotId : nil) { openBot($0.id) }
    }

    private func sectionLabel(_ t: String, target: Bool = false) -> some View {
        Text(t).textFont(12, weight: .medium).foregroundStyle(FStyle.textMuted(scheme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).frame(height: 26)
            .background(target ? FStyle.fg(scheme).opacity(0.04) : .clear)
    }

    /// En-tête de groupe (SidebarThreadGroup) : repli, nom, compte, menu "Group actions".
    private func groupHeader(_ name: String, threads: [ThreadSummary]) -> some View {
        let collapsed = collapsedGroups.contains(name)
        let ids = threads.map(\.id)
        return HStack(spacing: 6) {
            Image(systemName: collapsed ? "chevron.right" : "chevron.down").glyphFont(9, weight: .semibold)
            Text(name).textFont(12.5, weight: .medium).lineLimit(1)
            Text("\(threads.count)").textFont(12).foregroundStyle(FStyle.textMuted(scheme))
            Spacer()
            Menu { groupMenu(name, ids: ids) } label: {
                FIcon(name: .more, size: 14, color: FStyle.fgMuted(scheme)).frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Group actions for \(name)")
        }
        .foregroundStyle(FStyle.text(scheme))
        .padding(.leading, 18).padding(.trailing, 12).frame(height: 30)
        .contentShape(Rectangle())
        .onTapGesture { if collapsed { collapsedGroups.remove(name) } else { collapsedGroups.insert(name) } }
        .contextMenu { groupMenu(name, ids: ids) }
        // Déposer un thread sur l'en-tête d'un groupe l'y range.
        .onDrop(of: [.text], isTargeted: nil) { dropOnGroup($0, name: name) }
    }

    private func dropOnGroup(_ providers: [NSItemProvider], name: String) -> Bool {
        guard let p = providers.first else { return false }
        _ = p.loadObject(ofClass: NSString.self) { obj, _ in
            guard let id = obj as? String else { return }
            DispatchQueue.main.async {
                draggingThreadId = nil
                if visibleThreads.first(where: { $0.id == id })?.groupName != name { setGroup([id], name) }
            }
        }
        return true
    }

    /// FONDATION_SIDEBAR_DROP (test) : rejoue des dépôts par les mêmes gestionnaires que `.onDrop`.
    private func runSidebarDropInject() async {
        for step in SidebarDropInject.steps {
            try? await Task.sleep(for: SidebarDropInject.delay)
            let t = step.target
            if t == "folders" { _ = addDroppedFolders(step.providers) }
            else if t.hasPrefix("group:") { _ = dropOnGroup(step.providers, name: String(t.dropFirst(6))) }
            else if t.hasPrefix("row:"), let row = visibleThreads.first(where: { $0.id == String(t.dropFirst(4)) }) {
                _ = dropThread(step.providers, onto: row, section: row.pinned == true ? "pinned" : "active")
            } else { _ = dropThread(step.providers, onto: nil, section: t) }
        }
    }

    @ViewBuilder
    private func groupMenu(_ name: String, ids: [String]) -> some View {
        let threads = ids.compactMap { id in visibleThreads.first { $0.id == id } }
        Button("New chat in group") { startDraft(projectId: threads.first?.projectId) }
        let allPinned = threads.allSatisfy { $0.pinned == true }
        Button(allPinned ? "Unpin group" : "Pin group") { setPinned(ids, !allPinned) }
        Button("Settle group") { settle(ids) }
        // "Wake group" quand le groupe contient des threads en snooze.
        let sleeping = visibleThreads.filter { $0.groupName == name && isSnoozed($0) }
        if !sleeping.isEmpty { Button("Wake group") { sleeping.forEach { wake($0.id) } } }
        Menu("Snooze group") { snoozeChoices(ids) }
        Divider()
        Button("Rename group") { groupDialog = GroupDialogState(ids: ids, renaming: name) }
        Button("Ungroup chats") { Task { for id in ids { await SidebarAPI.setGroup(store.baseURL, id, "") }; await store.refreshShell() } }
    }

    // ── Données de la sidebar ──

    /// Page affichée dans la colonne centrale. Usage est une modale (overlay), pas une page de colonne.
    /// Something stands in front of the open chat. A bot's page is its chat, on its first tab.
    private var chatCovered: Bool {
        showSettings || showWelcome || (page == .bot ? botTab != .conversation : page != nil)
    }

    private var columnPage: MainPage? { page == .usage || page == .bot ? nil : page }

    private var visibleThreads: [ThreadSummary] {
        let all = store.shell?.activeThreads ?? [] // a sub-agent shows in its chat (#12)
        return all.filter { $0.isSideChat != true && !$0.isListedInItsChat(among: all) && !store.archivedThreadIds.contains($0.id) && !isBotProject($0.projectId) && !botHomeThreadIds.contains($0.id) }
    }

    private var scopedProject: Project? {
        guard sb.scope != "all", sb.scope != "none" else { return nil }
        return store.shell?.projects.first { $0.id == sb.scope }
    }

    private func inScope(_ t: ThreadSummary) -> Bool {
        switch sb.scope {
        case "all": return true
        case "none": return !(store.shell?.projects.contains { $0.id == t.projectId } ?? false)
        default: return t.projectId == sb.scope
        }
    }

    private var nowMs: Int64 { Int64(sidebarNow.timeIntervalSince1970 * 1000) }
    private func isSnoozed(_ t: ThreadSummary) -> Bool { (t.snoozedUntilMs ?? 0) > nowMs }
    /// Réveillé d'un snooze et pas encore vu : badge "Woke".
    private func isWoke(_ t: ThreadSummary) -> Bool { (t.snoozedUntilMs ?? .max) <= nowMs }

    private var scopedThreads: [ThreadSummary] { visibleThreads.filter { inScope($0) && !MainChatCenter.shared.owns($0) } }
    private var snoozedThreads: [ThreadSummary] {
        scopedThreads.filter(isSnoozed).sorted { ($0.snoozedUntilMs ?? 0) < ($1.snoozedUntilMs ?? 0) }
    }
    /// The chats whose sub-agent or side chat waits for an answer (#12): "Needs you", out of the Working section.
    private var chatsWithAWaitingChild: Set<String> { WaitingChats.above(store.shell?.activeThreads ?? []) }
    private var workingThreads: [ThreadSummary] {
        guard workingSection, !(boringSidebar && !flatOverride) else { return [] }
        let asked = chatsWithAWaitingChild
        return scopedThreads.filter { !isSnoozed($0) && $0.runState.isWorking && $0.pinned != true && !$0.waitsOnAnswer && !asked.contains($0.id) }
    }
    private var pinnedThreads: [ThreadSummary] {
        sb.orderPinned(scopedThreads.filter { !isSnoozed($0) && $0.pinned == true })
    }
    /// Avec la section Working active, les threads en cours quittent la liste principale (comportement).
    private var activeThreads: [ThreadSummary] {
        let working = Set(workingThreads.map(\.id))
        return sb.orderActive(scopedThreads.filter { !isSnoozed($0) && $0.pinned != true && !working.contains($0.id) })
    }
    /// Actifs regroupés : un groupe apparaît à la place de son thread le plus récent.
    private var groupedActive: [(key: String, group: String?, threads: [ThreadSummary])] { grouped(activeThreads) }
    private func grouped(_ active: [ThreadSummary]) -> [(key: String, group: String?, threads: [ThreadSummary])] {
        var out: [(key: String, group: String?, threads: [ThreadSummary])] = []
        var seen = Set<String>()
        // Thread groups are advanced: in simple mode every thread is its own row, no group header.
        let groups = advancedUI
        for t in active {
            if groups, let g = t.groupName, !g.isEmpty, g != "subagents" {
                guard !seen.contains(g) else { continue }
                seen.insert(g)
                out.append((key: "g:" + g, group: g, threads: active.filter { $0.groupName == g }))
            } else {
                out.append((key: t.id, group: nil, threads: [t]))
            }
        }
        return out
    }
    private var existingGroups: [String] {
        Array(Set(visibleThreads.compactMap(\.groupName).filter { !$0.isEmpty && $0 != "subagents" })).sorted()
    }
    /// Ordre affiché, pour la sélection Maj-clic.
    private var orderedSidebarIds: [String] {
        (pinnedThreads + activeThreads + (showWorkingDrawer ? workingThreads : []) + (showSnoozedDrawer ? snoozedThreads : [])).map(\.id)
    }

    /// Aucun projet et aucun brouillon "sans projet" démarré.
    private var showNoProjectsHero: Bool { store.shell != nil && sidebarProjects.isEmpty && draftProjectId == nil && store.selectedThreadId == nil && columnPage == nil }

    private var sidebarProjects: [Project] {
        let ps = (store.shell?.projects ?? []).filter { !$0.isNoProject && !$0.isBotProject }
        switch projectOrder {
        case "created_at": return ps
        case "manual": return ManualProjectOrder.apply(ps, csv: manualProjectOrder)
        // "Last user message": latest thread activity, the order the phone shows too.
        default: return ThreadListOrder.projectsByActivity(store.shell, settled: store.settledThreads).filter { !$0.isNoProject && !$0.isBotProject }
        }
    }

    private var sidebarSearchHits: [ThreadSummary] {
        let q = searchQuery.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let names = Dictionary((store.shell?.projects ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        return scopedThreads.filter {
            $0.title.localizedCaseInsensitiveContains(q) || (names[$0.projectId] ?? "").localizedCaseInsensitiveContains(q)
        }
        .sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    /// Home thread of the bot whose page is open.
    private var botHomeThreadId: String? { store.bots.first { $0.id == selectedBotId }?.homeThreadId }
    /// [bots] A bot's page with one of its live surfaces open (BotInspector.swift).
    private var botInspectorShown: Bool { page == .bot && selectedBotId != nil && BotPaneState.shared.pane != nil }

    /// Settled count of the shelf: the bots' home threads are hidden (only the loaded ones are
    /// known, the daemon leaves them out of its count too once it filters them).
    private var settledShownCount: Int {
        let homes = botHomeThreadIds
        let botSettled = store.settledThreads.filter { isBotProject($0.projectId) || homes.contains($0.id) }.count
        return max(0, Int(store.shell?.settledCount ?? UInt64(store.settledThreads.count)) - botSettled)
    }

    /// Title of a page in the column header; a bot page shows the bot's name.
    private var columnPageTitle: String? {
        if columnPage == .automation {
            return AutomationsStore.shared.automations.first { $0.id == selectedAutomationId }?.name ?? columnPage?.title
        }
        guard columnPage == .bot else { return columnPage?.title }
        return store.bots.first { $0.id == selectedBotId }?.name ?? columnPage?.title
    }

    /// Home threads of the known bots (a moved one may sit outside `prj_bot_`).
    private var botHomeThreadIds: Set<String> { Set(store.bots.map(\.homeThreadId)) }

    /// A bot's home thread: never settled, archived, deleted or moved by hand (the bot page shows it).
    /// Only the bots' own home threads, as the daemon decides (`link_origin`): a fork or a subagent
    /// thread in a `prj_bot_` project is an ordinary thread and keeps the full menu.
    private func isBotHomeThread(_ id: String) -> Bool {
        botHomeThreadIds.contains(id)
    }

    /// [bots] Design v4: on a bot's page, its approval cards in the thread (`MacBotApprovalItem`).
    private var botApprovalItem: TimelineBotApprovalItem? {
        guard page == .bot, let botId = selectedBotId else { return nil }
        let store = store
        return TimelineBotApprovalItem { item, _ in AnyView(MacBotApprovalItem(store: store, item: item, botId: botId)) }
    }

    /// Opens a bot's page: its home thread, with the bot's face, name and status in the header.
    private func openBot(_ id: String, tab: BotTab? = nil) {
        if let tab { botTab = tab } else if selectedBotId != id { botTab = .conversation }
        selectedBotId = id
        page = .bot
        Task {
            if !store.bots.contains(where: { $0.id == id }) { await store.loadBots() }
            guard page == .bot, selectedBotId == id, let home = botHomeThreadId, !home.isEmpty,
                  store.selectedThreadId != home else { return }
            if let t = store.shell?.activeThreads.first(where: { $0.id == home }) { open(t) } else { await store.loadThread(home) }
        }
    }

    /// Opens an automation's page (Overview tab when switching automation).
    private func openAutomation(_ id: String) {
        if selectedAutomationId != id { automationTab = .overview }
        selectedAutomationId = id
        page = .automation
    }

    private func closeAutomation() {
        page = nil
        selectedAutomationId = nil
    }

    /// The bot was deleted from its page.
    private func closeBot() {
        page = nil
        selectedBotId = nil
        store.selectedThreadId = nil
        store.currentPage = nil
    }

    /// What the window shows for chat `id`: a bot's home thread (notification, search, history) opens on
    /// the bot's page, any other chat takes the place of the open page.
    private func showPage(ofChat id: String) {
        guard let bot = store.bots.first(where: { $0.homeThreadId == id }) else { page = nil; return }
        guard page != .bot || selectedBotId != bot.id else { return }
        selectedBotId = bot.id
        botTab = .conversation
        page = .bot
    }

    /// The chat whose row is marked: none while a page takes the place of the chat.
    private var markedChatId: String? { SidebarPlace.markedChat(store.selectedThreadId, page: page?.rawValue) }

    private func open(_ thread: ThreadSummary) {
        snoozes.markRead(thread.id)
        store.openChat(thread.id)
    }

    /// Clic de ligne : ⌘-clic ajoute/retire de la sélection, Maj-clic étend la plage, clic simple ouvre.
    private func rowClick(_ thread: ThreadSummary) {
        hoverCardId = nil
        // Multi-selection (⌘-click, ⇧-click) belongs to the advanced interface.
        let flags = advancedUI ? NSEvent.modifierFlags : []
        if flags.contains(.command) {
            if sb.selection.isEmpty, let cur = store.selectedThreadId, cur != thread.id { sb.selection.insert(cur) }
            if sb.selection.contains(thread.id) { sb.selection.remove(thread.id) } else { sb.selection.insert(thread.id) }
            sb.anchorId = thread.id
        } else if flags.contains(.shift) {
            let order = orderedSidebarIds
            let anchor = sb.anchorId ?? store.selectedThreadId ?? thread.id
            if let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: thread.id) {
                sb.selection = Set(order[min(a, b)...max(a, b)])
            }
        } else {
            sb.selection = []
            sb.anchorId = thread.id
            open(thread)
        }
    }

    private func closeSearch() {
        searchQuery = ""
        searchActive = false
        searchFocused = false
    }

    // ── Actions (serveur quand la route existe, sinon client) ──

    private func setPinned(_ ids: [String], _ pinned: Bool) {
        if !pinned, !SidebarConfirmations.confirmUnpin(titles: ids.map { id in visibleThreads.first { $0.id == id }?.title ?? "" }) { return }
        let base = store.baseURL
        Task {
            var failed = false
            for id in ids where !(await SidebarAPI.pin(base, id, pinned)) { failed = true }
            if failed { ToastCenter.shared.show(.error, pinned ? "Failed to pin chat" : "Failed to unpin chat", description: "An error occurred.") }
            await store.refreshShell()
        }
        if !pinned {
            sb.notify("Unpinned", count: ids.count) { [store] in
                var failed = false
                for id in ids where !(await SidebarAPI.pin(base, id, true)) { failed = true }
                if failed { ToastCenter.shared.show(.error, "Failed to pin chat", description: "An error occurred.") }
                await store.refreshShell()
            }
        }
    }

    private func settle(_ ids: [String]) {
        // A bot's home thread is never settled: the daemon refuses it and its message is shown.
        // The Settle entries are hidden for it, so this is only reached from `/settle`.
        let homes = ids.filter(isBotHomeThread)
        if !homes.isEmpty {
            Task {
                for id in homes {
                    guard let msg = await store.settleThreadReporting(id, settled: true) else { continue }
                    ToastCenter.shared.show(.error, "Could not settle the chat", description: msg)
                }
            }
        }
        let ids = ids.filter { !homes.contains($0) }
        guard !ids.isEmpty else { return }
        Task { for id in ids { await store.settleThread(id, settled: true) } }
        // fondation.json `runOnSettle` : actions du projet lancées dans le worktree de chaque fil réglé.
        ProjectSettleActions.run(store: store, threadIds: ids)
        sb.selection.subtract(ids)
        sb.notify("Settled", count: ids.count) { [store] in
            var failed = false
            for id in ids where !(await SidebarAPI.settle(store.baseURL, id, false)) { failed = true }
            if failed { ToastCenter.shared.show(.error, "Failed to un-settle chat", description: "An error occurred.") }
            await store.refreshShell(); await store.refreshSettledThreads()
        }
    }

    private func snooze(_ ids: [String], until: Date) {
        let base = store.baseURL
        Task {
            var failures = 0
            for id in ids where !(await SidebarAPI.snooze(base, id, until: until)) { failures += 1 }
            // « Failed to snooze threads », ou « Failed to snooze N thread(s) » si une partie a réussi.
            if failures > 0 {
                let title = failures == ids.count ? "Failed to snooze chats" : "Failed to snooze \(failures) \(failures == 1 ? "chat" : "chats")"
                ToastCenter.shared.show(.error, title, description: "An error occurred.")
            }
            await store.refreshShell()
        }
        sb.selection.subtract(ids)
        sb.notify("Snoozed", count: ids.count) { [store] in
            for id in ids { await SidebarAPI.snooze(base, id, until: nil) }
            await store.refreshShell()
        }
    }

    private func wake(_ id: String) {
        Task { await SidebarAPI.snooze(store.baseURL, id, until: nil); await store.refreshShell() }
    }

    /// Le démon range les fils (`archived_at_ms`) et refuse un fil au travail.
    private func archive(_ ids: [String]) {
        sb.selection.subtract(ids)
        Task {
            let r = await store.archiveThreads(ids)
            ArchiveFeedback.report(r, total: ids.count)
            guard !r.done.isEmpty else { return }
            let done = r.done
            sb.notify("Archived", count: done.count) { [store] in _ = await store.archiveThreads(done, archived: false) }
        }
    }

    /// « Archive settled » : tous les fils réglés de la portée courante.
    private func archiveSettled() {
        let project = (sb.scope == "all" || sb.scope == "none") ? nil : sb.scope
        // The daemon leaves the bots' home threads out of archive-settled.
        Task {
            let r = await store.archiveSettledThreads(projectId: project)
            ArchiveFeedback.report(r, total: r.done.count + r.failures.count)
            guard !r.done.isEmpty else { return }
            let done = r.done
            sb.notify("Archived", count: done.count) { [store] in _ = await store.archiveThreads(done, archived: false) }
        }
    }

    private func regenerateTitles(_ ids: [String]) {
        sb.regenerating.formUnion(ids)
        Task {
            // The daemon asks the model, as on iPhone; a rename from here would mark the chats as named by hand (#22).
            let r = await store.regenerateThreadTitles(ids)
            sb.regenerating.subtract(ids)
            guard let first = r.failures.values.sorted().first else { return }
            let n = r.failures.count
            ToastCenter.shared.show(.error, n == 1 ? "Could not regenerate title" : "Could not regenerate \(n) titles", description: first)
        }
    }

    private func setGroup(_ ids: [String], _ name: String) {
        Task { for id in ids { await SidebarAPI.setGroup(store.baseURL, id, name) }; await store.refreshShell() }
    }

    private func runUndo() {
        guard let u = sb.undo else { return }
        sb.undo = nil
        Task { await u.run(); u.announceUndone() }
    }

    /// Glisser-déposer : réordonner les épinglés, épingler/désépingler, déposer sur Settled pour régler.
    private func dropThread(_ providers: [NSItemProvider], onto target: ThreadSummary?, section: String) -> Bool {
        guard let p = providers.first else { return false }
        _ = p.loadObject(ofClass: NSString.self) { obj, _ in
            guard let id = obj as? String else { return }
            DispatchQueue.main.async { applyDrop(id, onto: target?.id, section: section) }
        }
        return true
    }

    private func applyDrop(_ id: String, onto target: String?, section: String) {
        draggingThreadId = nil
        guard let t = visibleThreads.first(where: { $0.id == id }) else { return }
        switch section {
        case "pinned":
            sb.movePinned(id, before: target, current: pinnedThreads.map(\.id), store: store)
            if t.pinned != true { Task { await store.updateThread(threadId: id, pinned: true) } }
        case "settled":
            settle([id])
        default:
            if t.pinned == true { setPinned([id], false) }
            else if target != id { sb.moveActive(id, before: target, current: activeThreads.map(\.id), store: store) }
        }
    }

    // ── Lignes ──

    /// Thread card (52 pt by default, NAV-1): title + status/age, then project (machine only with several connected, provider logo in advanced mode). Hover: Snooze + Settle (and Unpin when pinned).
    /// Each row is built in its own `body` (IsolatedSubtree): a hover re-evaluates that row only.
    private func cardRow(_ thread: ThreadSummary, layoutOverride: SidebarRowLayout? = nil) -> some View {
        IsolatedSubtree { cardRowContent(thread, layoutOverride: layoutOverride) }
    }

    @ViewBuilder
    private func cardRowContent(_ thread: ThreadSummary, layoutOverride: SidebarRowLayout?) -> some View {
        let selected = markedChatId == thread.id || sb.selection.contains(thread.id)
        let hovered = sidebarHover.isHovered(thread.id)
        let projectName = store.shell?.projects.first(where: { $0.id == thread.projectId })?.name ?? "No project"
        // Mise en page (Settings > Appearance > Sidebar thread rows > Customize) : SidebarRowLayout.swift.
        SidebarCardLines(layout: layoutOverride ?? SidebarRowLayout.decodeCached(sidebarRowLayoutJSON), content: SidebarCardContent(
            projectIcon: AnyView(ProjectBadge(name: projectName, size: 14)),
            projectName: (store.shell?.projects.count ?? 0) > 1 || projectName == "No project" ? projectName : nil,
            title: { wrap in AnyView(
                    HStack(spacing: 6) {
                        if snoozes.isUnread(thread.id) {
                            Circle().fill(FStyle.working).frame(width: 6, height: 6).help("Unread")
                        }
                        if renamingThreadId == thread.id {
                            TextField("Chat title", text: $renameText)
                                .textFieldStyle(.plain)
                                .textFont(ReadingMetrics.macListTitle, weight: .medium)
                                .focused($renameFocused)
                                .onSubmit { commitRename(thread) }
                                .onExitCommand { renamingThreadId = nil }
                        } else {
                            Text(sb.regenerating.contains(thread.id) ? "Regenerating…" : thread.title)
                                .textFont(ReadingMetrics.macListTitle, weight: snoozes.isUnread(thread.id) || selected ? .semibold : .medium)
                                .foregroundStyle(selected ? FStyle.textStrong(scheme) : FStyle.text(scheme))
                                .lineLimit(wrap ? 2 : 1)
                                .threadTitleFade(thread.title)
                        }
                    }
            ) },
            environment: store.peers.contains { $0.status == "connected" } ? (MacHostName.current ?? store.shell?.environment.name ?? "This machine") : nil,
            branch: thread.branch,
            agent: !advancedUI ? nil : AnyView({
                let inst = store.providers.first { $0.instanceId == thread.providerInstanceId }
                return ProviderAccountMark(name: inst?.label ?? thread.providerInstanceId, appearance: inst?.appearance ?? ProviderAppearance(), badgeSize: 9) {
                    AgentLogo(id: inst?.logoKey ?? thread.providerInstanceId, label: inst?.label ?? thread.providerInstanceId, size: 12)
                }
            }()),
            subagents: (store.shell?.activeThreads ?? []).reduce(into: 0) { n, t in if t.parentThreadId == thread.id && t.runState.isWorking { n += 1 } },
            time: AnyView(HStack(spacing: 7) {
                        // Le bouton "Woke" garde sa place au survol, les actions s'ajoutent à côté.
                        if isWoke(thread) {
                            Button { wake(thread.id) } label: {
                                HStack(spacing: 4) { Image(systemName: "alarm").glyphFont(11); Text("Woke").textFont(12.5, weight: .medium) }
                                    .foregroundStyle(FondationPalette.amber)
                            }
                            .buttonStyle(.plain).help("Dismiss Woke notification")
                        }
                        if hovered && renamingThreadId != thread.id {
                            HStack(spacing: 2) {
                                if thread.pinned == true {
                                    rowAction("pin.slash", "Unpin chat") { setPinned([thread.id], false) }
                                }
                                // Snooze and Settle: advanced interface only. Simple keeps Archive.
                                if advancedUI {
                                    Menu { snoozeChoices([thread.id]) } label: {
                                        Image(systemName: "clock").glyphFont(11).foregroundStyle(FStyle.textMuted(scheme)).frame(width: 22, height: 18).contentShape(Rectangle())
                                    }
                                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                                    .help("Snooze chat")
                                    rowAction("checkmark.circle", "Settle chat") { settle([thread.id]) }
                                }
                                if !thread.runState.isWorking { archiveRowAction(thread) }
                            }
                        } else if isWoke(thread) {
                            EmptyView()
                        } else {
                            HStack(spacing: 5) {
                                if store.selectedThreadId != thread.id { UnsentDraftIndicator(threadId: thread.id) }
                                if thread.pinned == true {
                                    Image(systemName: "pin.fill").glyphFont(9).foregroundStyle(FStyle.textMuted(scheme)).help("Pinned")
                                }
                                // Indicateur de pression mémoire sur les threads qui tournent.
                                if thread.runState.isWorking && HostHealth.shared.pressure {
                                    let msg = "Using \(store.shell?.environment.rssMegabytes ?? "memory") while this machine is low on memory. Stopping it helps the rest."
                                    Image(systemName: "memorychip").glyphFont(10).foregroundStyle(FondationPalette.amber)
                                        .help(msg).accessibilityLabel(msg)
                                }
                                ThreadStatusLabel(thread: thread, childWaits: chatsWithAWaitingChild.contains(thread.id))
                            }
                        }
            })
        ))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(selected ? FStyle.accentSoft(scheme) : (hovered ? FStyle.fg(scheme).opacity(0.04) : .clear))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        // Chat ouvert : contour + barre d'accent à gauche, visible d'un coup d'œil.
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(FStyle.accent(scheme).opacity(0.45), lineWidth: 1)
            }
        }
        .overlay(alignment: .leading) {
            if selected {
                Capsule().fill(FStyle.accent(scheme)).frame(width: 3).padding(.vertical, 12).offset(x: -5)
            }
        }
        .contentShape(Rectangle())
        // One gesture for both clicks (SidebarClick): the first opens at once, the second renames.
        .onTapGesture { if SidebarClick.isDouble { startRename(thread) } else { rowClick(thread) } }
        // La ligne est un bouton "<titre>, <projet>" (ex. "…, No project") pour l'accessibilité.
        .background {
            Button { rowClick(thread) } label: { Color.clear }
                .buttonStyle(.plain)
                .accessibilityLabel("\(thread.title), \(projectName)")
                .accessibilityAddTraits(markedChatId == thread.id ? .isSelected : [])
                .e2eMarker("fd.sidebar.thread.\(thread.id)", value: thread.runState.kind)
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 2)
        .modifier(ThreadHoverPreview(thread: thread, hovered: sidebarHover.binding, card: $hoverCardId, suppressed: renamingThreadId == thread.id || draggingThreadId != nil || !advancedUI, projectName: projectName, store: store))
        .overlay { ShellMenuArea(items: { rowSMItems(thread) }) }
        .onDrag {
            draggingThreadId = thread.id
            return NSItemProvider(object: thread.id as NSString)
        }
        // Des fichiers lâchés sur la ligne ouvrent le thread et rejoignent son composer.
        .onDrop(of: [.text, .fileURL], isTargeted: nil) { p in
            SidebarFileDrop.hasFiles(p) ? SidebarFileDrop.attach(p) { sb.selection = []; sb.anchorId = thread.id; open(thread) }
                : dropThread(p, onto: thread, section: thread.pinned == true ? "pinned" : "active")
        }
    }

    enum SlimKind { case snoozed, settled, grouped }

    /// Ligne fine (36 pt) des étagères Snoozed / Settled.
    private func slimRow(_ thread: ThreadSummary, kind: SlimKind) -> some View {
        IsolatedSubtree { slimRowContent(thread, kind: kind) }
    }

    @ViewBuilder
    private func slimRowContent(_ thread: ThreadSummary, kind: SlimKind) -> some View {
        let selected = markedChatId == thread.id || sb.selection.contains(thread.id)
        let hovered = sidebarHover.isHovered(thread.id)
        HStack(spacing: 6) {
            Text(thread.title)
                .textFont(FStyle.body)
                .foregroundStyle(selected ? FStyle.textStrong(scheme) : FStyle.textMuted(scheme))
                .lineLimit(1)
                .threadTitleFade(thread.title)
                .accessibilityLabel("\(thread.title), \(store.shell?.projects.first { $0.id == thread.projectId }?.name ?? "No project")")
            Spacer(minLength: 6)
            switch kind {
            case .snoozed:
                if hovered {
                    rowAction("sunrise", "Wake chat now") { wake(thread.id) }
                } else if let ms = thread.snoozedUntilMs {
                    HStack(spacing: 4) { Image(systemName: "clock").glyphFont(10); Text(sidebarWakeLabel(ms)) }
                        .textFont(12).foregroundStyle(FStyle.working)
                }
            case .settled:
                if hovered {
                    HStack(spacing: 2) {
                        rowAction("checkmark.circle", "Un-settle chat") { Task { await store.settleThread(thread.id, settled: false) } }
                        archiveRowAction(thread)
                    }
                } else {
                    Text(FStyle.relative(thread.settledAtMs ?? thread.updatedAtMs)).textFont(12).foregroundStyle(FStyle.textMuted(scheme))
                }
            case .grouped:
                if hovered && renamingThreadId != thread.id && advancedUI {
                    GroupedRowHoverActions(snooze: { snoozeChoices([thread.id]) }, settle: { settle([thread.id]) })
                } else {
                    if store.selectedThreadId != thread.id { UnsentDraftIndicator(threadId: thread.id) }
                    ThreadStatusLabel(thread: thread, childWaits: chatsWithAWaitingChild.contains(thread.id))
                }
            }
        }
        .padding(.leading, kind == .grouped ? 36 : 10)
        .padding(.trailing, 10)
        .frame(height: 34)
        .background(selected ? FStyle.accentSoft(scheme) : (hovered ? FStyle.fg(scheme).opacity(0.04) : .clear))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(alignment: .leading) {
            if selected { Capsule().fill(FStyle.accent(scheme)).frame(width: 3).padding(.vertical, 8).offset(x: -5) }
        }
        .contentShape(Rectangle())
        .onTapGesture { if kind == .settled { open(thread) } else { rowClick(thread) } }
        // Same pressable element as the card row (clear button behind): E2E bench id and run state.
        .background {
            Button { if kind == .settled { open(thread) } else { rowClick(thread) } } label: { Color.clear }
                .buttonStyle(.plain)
                .accessibilityLabel(thread.title)
                .accessibilityAddTraits(markedChatId == thread.id ? .isSelected : [])
                .e2eMarker("fd.sidebar.thread.\(thread.id)", value: thread.runState.kind)
        }
        .padding(.horizontal, 8)
        .modifier(ThreadHoverPreview(thread: thread, hovered: sidebarHover.binding, card: $hoverCardId, suppressed: false,
                                     projectName: store.shell?.projects.first(where: { $0.id == thread.projectId })?.name ?? "No project", store: store))
        .overlay { ShellMenuArea(items: { rowSMItems(thread) }) }
    }

    @ViewBuilder
    private func projectSection(_ project: Project, threads: [ThreadSummary]) -> some View {
        let collapsed = collapsedProjects.contains(project.id)
        let toggle = { if collapsed { collapsedProjects.remove(project.id) } else { collapsedProjects.insert(project.id) } }
        HStack(spacing: 0) {
        Button(action: toggle) {
            HStack(spacing: 8) {
                ProjectBadge(name: project.name)
                Text(project.name)
                    .textFont(FStyle.body)
                    .foregroundStyle(FStyle.text(scheme))
                    .lineLimit(1)
                // Chat count and last activity, as the iOS project rows.
                if !threads.isEmpty {
                    Text("\(threads.count)").textFont(11.5).monospacedDigit().foregroundStyle(FStyle.textMuted(scheme))
                }
                Spacer()
                if let last = threads.map(\.updatedAtMs).max() {
                    Text(FStyle.relative(last)).textFont(11.5).foregroundStyle(FStyle.textMuted(scheme))
                }
            }
            .padding(.leading, 17)
            .frame(height: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
        .accessibilityIdentifier("fd.sidebar.project.\(project.id)")
        // "+" : nouveau chat dans ce projet, juste avant le chevron.
        Button { startDraft(projectId: project.id) } label: {
            Image(systemName: "plus").glyphFont(11, weight: .medium)
                .foregroundStyle(FStyle.textMuted(scheme))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 4)
        .help("New chat in \(project.name)")
        .accessibilityLabel("New chat in \(project.name)")
        Button(action: toggle) {
            Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                .glyphFont(10, weight: .semibold)
                .foregroundStyle(FStyle.textMuted(scheme))
                .frame(width: 18, height: 38).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(collapsed ? "Expand \(project.name)" : "Collapse \(project.name)")
        }
        .padding(.trailing, 15)
        .modifier(ProjectReorderModifier(projectId: project.id, visible: sidebarProjects.map(\.id), enabled: projectOrder == "manual"))
        .contextMenu {
            Button("New chat") { startDraft(projectId: project.id) }
            Button("Copy path") { copy(project.rootPath) }
            Button(sb.isProjectPinned(project.id) ? "Unpin project" : "Pin project") { sb.toggleProjectPin(project.id) }
            Button("Project settings") { showSettings = true }
        }

        if !collapsed {
            // The 3 latest chats per project, then "Show N more" / "Show less" (iOS shows the same 3).
            let expanded = sections.expandedProjects.contains(project.id)
            ForEach(expanded ? threads : Array(threads.prefix(Self.folderPreview))) { t in folderRow(t) }
            ProjectFolderMoreRow(state: sections, projectId: project.id, hidden: max(0, threads.count - Self.folderPreview))
        }
    }

    static let folderPreview = 3
    static let chatsPreview = 5
    static let chatsFolderId = "__chats__"

    /// Labs « Two-line folder rows » : le titre, puis les éléments de la carte réglés dans Appearance.
    @ViewBuilder
    private func folderRow(_ t: ThreadSummary) -> some View {
        if boringMultiline { cardRow(t, layoutOverride: SidebarRowLayout.decodeCached(sidebarRowLayoutJSON).folderTwoLines) } else { slimRow(t, kind: .grouped) }
    }

    /// Chats without a project (the hidden "No project" one): a foldable section above the projects,
    /// 5 latest chats then "Show N more", "+" starts a chat without a project.
    @ViewBuilder
    private func chatsSection(_ threads: [ThreadSummary]) -> some View {
        let id = Self.chatsFolderId
        let collapsed = collapsedProjects.contains(id)
        HStack(spacing: 6) {
            Button {
                if collapsed { collapsedProjects.remove(id) } else { collapsedProjects.insert(id) }
            } label: {
                HStack(spacing: 6) {
                    Text("Chats").textFont(12, weight: .medium)
                    Text("\(threads.count)").textFont(12).monospacedDigit().opacity(0.7)
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down").glyphFont(9, weight: .semibold)
                    Spacer()
                }
                .frame(height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Chats, \(threads.count)")
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            Button { startDraftWithoutProject() } label: {
                Image(systemName: "plus").glyphFont(11, weight: .medium).frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New chat without a project")
            .accessibilityLabel("New chat without a project")
        }
        .foregroundStyle(FStyle.textMuted(scheme))
        .padding(.leading, 18).padding(.trailing, 14)
        if !collapsed {
            let expanded = sections.expandedProjects.contains(id)
            ForEach(expanded ? threads : Array(threads.prefix(Self.chatsPreview))) { t in folderRow(t) }
            ProjectFolderMoreRow(state: sections, projectId: id, hidden: max(0, threads.count - Self.chatsPreview))
        }
    }

    /// Action de survol « Archive thread » ; avec la confirmation, le premier clic arme (rouge, « Click again to archive »).
    private func archiveRowAction(_ thread: ThreadSummary) -> some View {
        let armed = archiveArmedId == thread.id
        return Button {
            if confirmArchive && !armed {
                archiveArmedId = thread.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if archiveArmedId == thread.id { archiveArmedId = nil } }
            } else {
                archiveArmedId = nil
                archive([thread.id])
            }
        } label: {
            Image(systemName: "archivebox").glyphFont(11)
                .foregroundStyle(armed ? FStyle.hex(0xF87171) : FStyle.textMuted(scheme))
                .frame(width: 22, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(armed ? "Click again to archive" : "Archive chat")
        .accessibilityLabel(armed ? "Click again to archive" : "Archive chat")
    }

    private func rowAction(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).glyphFont(11).foregroundStyle(FStyle.textMuted(scheme))
                .frame(width: 22, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    /// Presets de snooze (Settings › Threads › Snooze, triés) avec l'heure de réveil, "Indefinitely", puis "Custom…".
    @ViewBuilder
    private func snoozeChoices(_ ids: [String]) -> some View {
        ForEach(SnoozeOption.sortedPresets) { opt in
            Button { if let d = opt.presetTarget() { snooze(ids, until: d) } } label: {
                Text(opt.menuLabel())
                Text(opt.whenLabel)
            }
        }
        Button("Indefinitely") { snooze(ids, until: SidebarAPI.indefinitely) }
        Divider()
        Button("Custom…") { customSnoozeIds = ids }
    }

    private func startRename(_ thread: ThreadSummary) {
        renameText = thread.title
        renamingThreadId = thread.id
        focusRenameField()
    }

    /// Le composer (NSTextView) garde le premier répondeur AppKit : on le libère avant de donner le focus au champ.
    private func focusRenameField() {
        DispatchQueue.main.async {
            NSApp.keyWindow?.makeFirstResponder(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { renameFocused = true }
        }
    }

    private func commitRename(_ thread: ThreadSummary) {
        let t = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Un titre vide est refusé, le champ reste ouvert.
        guard !t.isEmpty else { NSSound.beep(); return }
        renamingThreadId = nil
        guard t != thread.title else { return }
        Task { await store.updateThread(threadId: thread.id, title: t) }
    }

    private func requestDelete(_ ids: [String]) {
        // A bot's home thread goes only with its bot.
        if ids.contains(where: isBotHomeThread) {
            ToastCenter.shared.show(.info, "This conversation belongs to a bot", description: "Delete the bot in its Settings tab to remove it.")
        }
        let ids = ids.filter { !isBotHomeThread($0) }
        guard !ids.isEmpty else { return }
        if confirmDelete { pendingBulkDelete = ids } else { Task { for id in ids { await store.deleteThread(id) } } }
    }

    // ── Colonne centrale ──

    /// Pages Issues / Pull requests : la page dessine sa barre unique (titre, recherche, contrôles).
    private var activityPageOwnsHeader: Bool {
        (columnPage == .issues || columnPage == .pullRequests) && !showNoProjectsHero
    }

    /// Boutons de l'en-tête repris dans la barre de ces pages.
    private var activityHeaderSlots: ActivityHeaderSlots {
        ActivityHeaderSlots(
            leading: AnyView(Group {
                if !showSidebar {
                    Spacer().frame(width: 74)
                    ChromeIcon(symbol: "sidebar.left", size: 13) { showSidebar.toggle() }
                    NoticeInboxButton(size: 13) // [notices]
                }
            }),
            trailing: AnyView(Group {
                if !showRightPanel {
                    FIconButton(icon: .panelRight, help: "Toggle right panel (⌘⌥B)") { setRightPanel(true) }
                }
            })
        )
    }

    private var chatColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !showSidebar {
                    Spacer().frame(width: 76)
                    ChromeIcon(symbol: "sidebar.left", size: 13) { showSidebar.toggle() }
                    NoticeInboxButton(size: 13) // [notices] la cloche reste visible sans la barre latérale
                }
                if columnPage == nil, page != .bot, store.selectedThreadId != MainChat.threadId, // #28: it follows every project
                   let project = (store.selectedThreadId == nil ? draftProject : store.activeProject) {
                    // Brouillon : le projet choisi dans le titre (« What should we build in <projet>? »).
                    // Le fil d'Ariane projet ouvre les réglages du projet ; "+" = nouveau thread dans ce projet.
                    Button { openSettings(.projects) } label: {
                        HStack(spacing: 6) {
                            FProjectBadge(name: project.name)
                            Text(project.name)
                                .textFont(14, weight: .medium)
                                .foregroundStyle(FStyle.fgMuted(scheme))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Project settings")
                    .accessibilityLabel("Project settings for \(project.name)")
                    if store.selectedThreadId != nil {
                        Button { startDraft(projectId: project.id) } label: {
                            FIcon(name: .plus, size: 13, color: FStyle.fgMuted(scheme)).frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("New chat in \(project.name)")
                        .accessibilityLabel("New chat in \(project.name)")
                    }
                    Text("/")
                        .textFont(14)
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .padding(.horizontal, 4)
                }
                if page == .bot, let id = selectedBotId {
                    // [bots] Design v4: the bot's face, name and live status; its settings open in a sheet.
                    BotThreadHeader(store: store, botId: id, tab: $botTab, onDeleted: closeBot)
                } else if let t = store.selectedThread, columnPage == nil {
                    // Fil d'Ariane parent quand le thread est un sous-agent ou une branche.
                    if let pid = t.parentThreadId, let parent = store.shell?.activeThreads.first(where: { $0.id == pid }) {
                        Button { open(parent) } label: {
                            Text(parent.title).textFont(14, weight: .medium).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .help("Open parent chat: \(parent.title)")
                        .accessibilityLabel("Open parent chat: \(parent.title)")
                        Text("/").textFont(14).foregroundStyle(FStyle.fgMuted(scheme)).padding(.horizontal, 4)
                    }
                    if headerRenaming {
                        TextField("Chat title", text: $renameText)
                            .textFieldStyle(.plain)
                            .textFont(14, weight: .medium)
                            .frame(maxWidth: 360)
                            .focused($renameFocused)
                            .onAppear { focusRenameField() }
                            .onSubmit {
                                let v = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !v.isEmpty else { NSSound.beep(); return }
                                headerRenaming = false
                                if v != t.title { Task { await store.updateThread(threadId: t.id, title: v) } }
                            }
                            .onExitCommand { headerRenaming = false }
                            // Perdre le focus enregistre aussi (titre vide : abandon).
                            .onChange(of: renameFocused) { was, now in
                                guard was, !now, headerRenaming else { return }
                                let v = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                                headerRenaming = false
                                if !v.isEmpty, v != t.title { Task { await store.updateThread(threadId: t.id, title: v) } }
                            }
                            .accessibilityLabel("Rename chat")
                    } else {
                        // Barre de titre : un bouton reçoit le clic ; clic simple = menu (après le délai de double-clic),
                        // double-clic = renommage, clic droit = même menu (ShellRightClick).
                        // E2E bench: the title is the label of the menu button; a container carries fd.thread.title.
                        HStack(spacing: 0) {
                            Button { ShellClickTimer.shared.click(single: { ShellMenu.popUpAtMouse(threadSMItems(t)) },
                                                                  double: { renameText = t.title; headerRenaming = true }) } label: {
                                Text(t.title).textFont(14, weight: .medium).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                                    .fixedSize()
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("More chat actions")
                            .accessibilityIdentifier("fd.thread.menu")
                            .onHover { inside in ShellRightClick.shared.provider = inside ? { threadSMItems(t) } : nil }
                                .help("More chat actions")
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(t.title)
                        .accessibilityIdentifier("fd.thread.title")
                    }
                    if !headerRenaming, let origin = ThreadLinkBadge.label(for: t.linkOrigin) { ThreadLinkBadge(origin: origin) }
                    if !headerRenaming, t.linkOrigin == "fork" { MacMergeBackButton(store: store, thread: t) { open($0) } } // "Merge back to <parent>"
                    if !headerRenaming { GuestShareBanner(monitor: guestMonitor, store: store).padding(.leading, 8) } // GuestShareIndicator
                } else {
                    MainPageTitle(title: showNoProjectsHero || columnPage == .health ? "" : columnPageTitle ?? "New chat", isPullRequests: columnPage == .pullRequests && !showNoProjectsHero)
                }
                Spacer()
                if page == .bot, let id = selectedBotId {
                    BotPauseButton(store: store, botId: id) // BOT-2: Pause and Resume in the header
                    BotPanePicker(store: store, botId: id)
                    BotSettingsGear(tab: $botTab)
                }
                if columnPage == nil && page != .bot && !showNoProjectsHero {
                    FIconButton(icon: .panelList, active: envCardShown, help: "Toggle chat details panel (⌘⇧B)") {
                        toggleThreadDetails()
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { envCardButtonFrame = $0 }
                }
                if !showRightPanel && !showNoProjectsHero && !botInspectorShown {
                    // Pas de bouton terminal : le terminal est une surface du panneau droit (⌥⌘T, ⌘J).
                    FIconButton(icon: .panelRight, help: "Toggle right panel (⌘⌥B)") { setRightPanel(true) }
                }
            }
            .padding(.leading, 20)
            .padding(.trailing, 12)
            // Issues / Pull requests : titre, recherche et contrôles dans la barre de 52 pt de la page.
            .frame(height: activityPageOwnsHeader ? 0 : 52)
            .opacity(activityPageOwnsHeader ? 0 : 1)
            .clipped()
            .allowsHitTesting(!activityPageOwnsHeader)
            .accessibilityHidden(activityPageOwnsHeader)

            if page == .bot, let id = selectedBotId {
                BotThreadIssueBar(store: store, botId: id)
            }
            ZStack(alignment: .topTrailing) {
                if columnPage == nil {
                    chatOrHome
                }
                // Pages (PR / Issues, Health, Automation, a bot) fade in over the chat and out of it, short and
                // calm; the fade is scoped to this layer, so the chat under it never animates with it.
                ZStack {
                if let page = columnPage {
                    Group {
                        switch page {
                        case .pullRequests: PullRequestsPage(store: store, onAddProject: { showAddProject = true }, headerSlots: activityHeaderSlots)
                        case .issues: IssuesPage(store: store, onAddProject: { showAddProject = true }, headerSlots: activityHeaderSlots, onStartThread: { iss in
                            Task {
                                let tid = await store.createThread(projectId: iss.projectId, title: "#\(iss.issue.number) \(iss.issue.title)")
                                await store.sendTurn(text: "Fix issue #\(iss.issue.number) (\(iss.issue.url)): \(iss.issue.title)", threadId: tid)
                            }
                        })
                        case .usage: EmptyView()
                        case .workflows: WorkflowsPage(store: store)
                        case .bot: EmptyView() // [bots] The bot's page is its thread (BotPage.swift).
                        case .automation: AutomationMainPage(automationId: selectedAutomationId ?? "", tab: $automationTab, onClose: closeAutomation)
                        case .health: MacHealthPage(store: store, onOpenThread: { t in self.page = nil; open(t) })
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Les fonds des pages débordent dans la zone sûre du titre et masquaient l'en-tête.
                    .clipped()
                    .background(FStyle.canvas(scheme))
                    .transition(.opacity)
                }
                }
                .animation(FMotion.fade, value: columnPage)

                if showEnvCard && columnPage == nil && page != .bot && !showNoProjectsHero && !showRightPanel { // ne recouvre pas le panneau Diff
                    environmentCard
                        .padding(.top, 12)
                        .padding(.trailing, 12)
                } else if envCardPeek && showRightPanel && columnPage == nil && page != .bot && !showNoProjectsHero {
                    // Panneau droit ouvert : la carte s'ouvre sous son bouton (EnvCardPeek.swift), épinglable.
                    EnvCardPeek(open: $envCardPeek, buttonFrame: envCardButtonFrame, hostFrame: envCardHostFrame,
                                closeMenu: { let m = popovers.editor || popovers.envBranch; popovers.editor = false; popovers.envBranch = false; return m }) { environmentCard }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { envCardHostFrame = $0 }
            .overlay(alignment: .bottomTrailing) {
                if let dev = store.floatingDeviceId {
                    FloatingDeviceView(store: store, deviceId: dev)
                        .padding(.trailing, 12)
                        .padding(.bottom, 13)
                }
            }
            .modifier(ComposerDropTarget(cx: cx, store: store, attachments: $pendingAttachments, prompt: promptBinding) { composerField.add($0, to: $1) })
        }
    }

    /// The page of the selected thread, nil while another thread's page is still loaded. `loadThread`
    /// selects the thread at once and keeps the previous page until the new one (cached copy or daemon)
    /// lands: showing it would rebuild the old thread under the new selection (iOS: MobileShell mainColumn).
    private var shownPage: TimelinePage? {
        guard let page = store.currentPage, page.thread.id == store.selectedThreadId else { return nil }
        return page
    }

    private var findMatches: [String] {
        let q = findText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let items = shownPage?.items else { return [] }
        return items.filter { $0.searchableText.localizedCaseInsensitiveContains(q) }.map(\.id)
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(FStyle.textMuted(scheme))
            TextField("Find in chat", text: $findText)
                .textFieldStyle(.plain).focusedOnAppear()
                .onSubmit { findIndex += 1 }
                .onExitCommand { showFind = false; findText = "" }
            Text(findMatches.isEmpty ? "0/0" : "\(findIndex % findMatches.count + 1)/\(findMatches.count)")
                .textFont(FStyle.small).foregroundStyle(FStyle.textMuted(scheme))
            rowAction("chevron.up", "Previous match") { findIndex = max(0, findIndex - 1 + max(findMatches.count, 1)) }
            rowAction("chevron.down", "Next match") { findIndex += 1 }
            rowAction("xmark", "Close find") { showFind = false; findText = "" }
        }
        .padding(.horizontal, 12).frame(height: 34)
        .background(FStyle.cardBg(scheme))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.cardBorder(scheme)))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 48).padding(.top, 6)
    }

    /// La colonne des messages suit exactement celle du composer (même bord gauche, même largeur, retrait 4).
    private func timeline(left: CGFloat, width: CGFloat) -> some View {
        ScrollViewReader { proxy in
            Group {
                if MacTimelineMode.appKit {
                    // Perf: virtualized AppKit timeline (TimelineAppKit.swift), the default.
                    let rows = appKitRows(left: left, width: width)
                    ComposerInsetMotion(floatingComposerInset) { inset in
                        MacTimelineCollection(model: rows, controller: timelineController, minimap: minimapState, bottomInset: inset,
                                              loadAround: { tid, ordinal in Task { await store.loadThreadAround(tid, ordinal: ordinal) } })
                    }
                } else {
                    swiftUITimeline(left: left, width: width, proxy: proxy)
                }
            }
            .coordinateSpace(.named(TimelineMinimapState.viewportSpace))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { minimapState.viewportHeight = $0 }
            // Minimap fixe : hors du contenu défilant, centrée dans la partie visible au-dessus du composer.
            // Elle occupe x 26 à 46 et n'a de place que dans une gouttière d'au moins 48 pt.
            .overlay(alignment: .leading) {
                if left >= 48, let items = shownPage?.items, items.count > 2 {
                    GeometryReader { g in
                        TimelineMinimapOverlay(state: minimapState, items: items,
                                               workingRunId: shownPage.flatMap { $0.thread.runState.isWorking ? $0.thread.runState.runId : nil },
                                               maxHeight: max(80, g.size.height - floatingComposerInset - 24),
                                               threadProvider: shownPage?.thread.providerInstanceId,
                                               driverKind: { id in store.providers.first { $0.instanceId == id }?.driverKind ?? id }) { id, jump in
                            // Glisser : suit le pointeur sans animation ; clic et chevrons : saut animé.
                            self.jump(proxy, to: id, anchor: .top, animation: jump == .scrub ? nil : .snappy(duration: 0.3))
                        }
                        .frame(width: 20)
                        .frame(maxHeight: max(80, g.size.height - floatingComposerInset))
                        .padding(.leading, 26)
                    }
                    .allowsHitTesting(true)
                }
            }
            .onChange(of: store.selectedThreadId) { _, _ in minimapState.reset() }
            .onChange(of: shownPage?.items.count) { _, _ in
                if ChatPerfFlags.legacy { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onAppear { if ChatPerfFlags.legacy { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: floatingComposerInset, initial: true) { _, h in minimapState.bottomInset = h }
            .onChange(of: findIndex) { _, i in
                if !findMatches.isEmpty {
                    jump(proxy, to: findMatches[i % findMatches.count], anchor: .center, animation: .default)
                }
            }
            .onChange(of: findText) { _, _ in
                findIndex = 0
                if let f = findMatches.first {
                    jump(proxy, to: f, anchor: .center, animation: .default)
                }
            }
            // Bannières "Open approval" / "Open question" : défilement jusqu'à l'élément.
            .onChange(of: scrollTarget) { _, id in
                guard let id else { return }
                jump(proxy, to: id, anchor: .center, animation: .default)
                scrollTarget = nil
            }
            .modifier(TimelineExtras(proxy: proxy, store: store, bottomInset: floatingComposerInset,
                                     controller: MacTimelineMode.appKit ? timelineController : nil))
        }
    }


    /// Jump to a row (minimap, find, banners): AppKit timeline, or the SwiftUI one through its proxy.
    private func jump(_ proxy: ScrollViewProxy, to id: String, anchor: UnitPoint, animation: Animation?) {
        if MacTimelineMode.appKit {
            timelineController.scroll(to: id, anchor: anchor == .top ? .top : .center, animated: animation != nil)
        } else {
            TimelineTailWindow.shared.scroll(proxy, to: id, anchor: anchor, threadId: shownPage?.thread.id, animation: animation)
        }
    }

    /// SwiftUI timeline (default, and `FONDATION_PERF_LEGACY=1`): lazy stack in a scroll view.
    private func swiftUITimeline(left: CGFloat, width: CGFloat, proxy: ScrollViewProxy) -> some View {
        ScrollView {
            ZStack(alignment: .topLeading) {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if let page = shownPage {
                        let workingRun = page.thread.runState.isWorking ? page.thread.runState.runId : nil
                        let blocks = TimelineBlockCache.blocks(page.items, workingRunId: workingRun)
                        if TimelineTailWindow.shared.hidesEarlier(blocks, threadId: page.thread.id) {
                            // Perf: rows above the render window (TimelinePerf.swift), added on demand.
                            Button("Show earlier turns") { TimelineTailWindow.shared.showMore(blocks, threadId: page.thread.id) }
                                .buttonStyle(.plain)
                                .textFont(FStyle.small)
                                .foregroundStyle(FStyle.textMuted(scheme))
                                .frame(maxWidth: .infinity)
                        } else if page.hasEarlier, let gap = page.gapBeforeOrdinal {
                            Button("Load earlier turns") {
                                Task { await store.loadThread(page.thread.id, includeDiff: false, beforeOrdinal: gap) }
                            }
                            .buttonStyle(.plain)
                            .textFont(FStyle.small)
                            .foregroundStyle(FStyle.textMuted(scheme))
                            .frame(maxWidth: .infinity)
                        }
                        TimelineThreadHeader(store: store, page: page) { open(.terminal) }
                        ForEach(TimelineTailWindow.shared.visible(blocks, threadId: page.thread.id)) { block in
                            TimelineGapRow(store: store, block: block, items: page.items, threadId: page.thread.id)
                            switch block {
                            case .item(let item):
                                if TimelineBlockCache.proactiveIds.contains(item.id) { ProactiveMessageBadge() }
                                row(item, threadId: page.thread.id).id(item.id)
                                    .minimapVisibility(minimapState, id: item.id)
                            case .work(_, let items, let dur, let running):
                                WorkedForRow(items: items, durationMs: dur, running: running) { it in
                                    AnyView(row(it, threadId: page.thread.id).id(it.id))
                                }
                                .id(block.id)
                                .minimapVisibility(minimapState, id: block.id)
                            case .artifacts(let items):
                                ArtifactCardGroup(items: items).id(block.id)
                                    .minimapVisibility(minimapState, id: block.id)
                            }
                        }
                        TimelineCompactingFooter(page: page, shownItems: TimelineToolCallFilter.shownNow(page))
                        GuestPendingMessagesView(monitor: guestMonitor, store: store) // GuestPendingMessages
                    } else {
                        emptyState
                    }
                    // Réserve la hauteur du composer flottant : la dernière ligne reste lisible au-dessus.
                    // Porte l'ancre "bottom", pour que le défilement en fin de fil s'arrête au-dessus du composer.
                    // Ici, `floatingComposerInset` est la hauteur du composer à cette image de son mouvement (#25).
                    ComposerInsetMotion(floatingComposerInset) { floatingComposerInset in
                    VStack(alignment: .leading, spacing: 0) {
                        // The live line of the turn (#23), with its own space: it comes and goes without a jump.
                        if let page = shownPage { ThreadLiveRow(store: store, page: page, insets: .init(top: 0, leading: 0, bottom: 18, trailing: 0)) }
                        Color.clear.frame(height: max(1, floatingComposerInset + 12))
                    }.id("bottom")
                    }.id("bottom")
                }
                .scrollTargetLayout().frame(width: max(0, width - 8), alignment: .leading)
                .padding(.leading, left + 4)
                .padding(.vertical, 16)
                .environment(\.timelineMachines, store.peers.map { TimelineMachine(id: $0.environmentId, label: $0.name, linked: true) })
                .environment(\.timelineWorkingRunId, TimelineDebug.workingRunId(shownPage))
                .environment(\.timelineRetryWorkspace, store.retryWorkspaceAction)
                .environment(\.timelineAssetLoader, { await store.downloadAssetForPreview($0) })
                .environment(\.timelineStore, store)
                // Logo des lignes "Context handoff" (TimelineHandoffRow, FondationKit).
                .environment(\.timelineProviderLogo, TimelineProviderLogo { _, driver, size in
                    AnyView(ProviderLogo(provider: driver, size: size))
                })
                // Barre d'actions toujours visible sous la seule dernière réponse ; les autres au survol.
                .environment(\.timelineLatestAssistantId, shownPage.flatMap {
                    TimelineLatestAssistant.id(items: $0.items, workingRunId: $0.thread.runState.isWorking ? $0.thread.runState.runId : nil)
                })
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Minimap : repère des lignes, et position du contenu dans le ScrollView.
            .coordinateSpace(.named(TimelineMinimapState.contentSpace))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TimelineMinimapState.viewportSpace)) } action: {
                minimapState.contentTop = $0.minY
                minimapState.contentHeight = $0.height
            }
        }
        // Perf: the thread opens at its end without `scrollTo("bottom")`, which made the LazyVStack lay out
        // every row above the end (200+ ms to open a long thread). Once open, TimelineFollow keeps it there
        // as rows arrive (a `scrollTo` from the end, where the rows are already laid out).
        // One scroll view per shown thread, so a newly opened thread always starts at its end. Keyed on the
        // page, not the selection: keying on the selection rebuilt the old thread once more before its page came.
        // `shownPage` is nil until the selected thread's page (cached or from the daemon) is loaded.
        .defaultScrollAnchor(ChatPerfFlags.legacy ? nil : .bottom, for: .initialOffset)
        .defaultScrollAnchor(ChatPerfFlags.legacy ? nil : .bottom, for: .alignment)
        // Content size changes keep the offset; following the end is done by TimelineFollow below.
        .defaultScrollAnchor(ChatPerfFlags.legacy ? nil : .top, for: .sizeChanges)
        .id(ChatPerfFlags.legacy ? nil : shownPage?.thread.id)
        .onScrollGeometryChange(for: TimelineFollow.Geometry.self) { TimelineFollow.geometry($0) } action: { old, new in
            guard !ChatPerfFlags.legacy else { return }
            let step = TimelineFollow.next(following: timelineFollowsEnd, old: old, new: new,
                                           userScrolling: timelineUserScrolling)
            if timelineFollowsEnd != step.follow {
                timelineFollowsEnd = step.follow
                if !step.follow, let id = shownPage?.thread.id {
                    TimelineTailWindow.shared.hold(TimelineBlockCache.last, threadId: id)
                }
            }
            if step.repin { proxy.scrollTo("bottom", anchor: .bottom) }
        }
        .onScrollPhaseChange { _, phase in timelineUserScrolling = TimelineFollow.isUserScrolling(phase) }
        .onChange(of: shownPage?.thread.id) { _, _ in timelineFollowsEnd = true }
        // A message sent from here: back to the end and follow the reply.
        .onChange(of: store.lastLocalSend) { _, send in
            guard !ChatPerfFlags.legacy, let send, send.threadId == shownPage?.thread.id else { return }
            timelineFollowsEnd = true
            proxy.scrollTo("bottom", anchor: .bottom)
        }
        .onReceive(NotificationCenter.default.publisher(for: .fondationJumpToThreadEnd)) { n in // [THR-1] status line tap
            if (n.object as? String) == shownPage?.thread.id { timelineFollowsEnd = true; proxy.scrollTo("bottom", anchor: .bottom) } }
        // Near the top: the next rows of the render window join the stack.
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y < 1200 } action: { _, near in
            guard near, let id = shownPage?.thread.id else { return }
            TimelineTailWindow.shared.showMore(TimelineBlockCache.last, threadId: id)
        }
        .contentMargins(.bottom, floatingComposerInset, for: .scrollIndicators).timelineKeepsReaderPosition(threadId: shownPage?.thread.id)
    }

    /// Environment every timeline row reads, set on each row of the AppKit timeline (its rows are hosted
    /// outside this view tree, they do not inherit it).
    private func timelineRowEnvironment<V: View>(_ v: V, page: TimelinePage?) -> some View {
        let scheme = scheme
        let store = store
        return v
            .environment(\.colorScheme, scheme)
            .appTextSize(appFonts)
            .tint(FStyle.accent(scheme))
            .environment(\.timelineContext, TimelineContext(page: page))
            .environment(\.timelineCommandOutputCut, { [store] cid in store.commandOutputIsCut(cid) })
            .environment(\.timelineBotApprovalItem, page == nil ? nil : botApprovalItem)
            .environment(\.markdownRunInTerminal, { cmd in TerminalRunQueue.run(cmd) })
            .environment(\.planSaveToWorkspace, { path, content in
                guard let pid = store.currentPage?.thread.projectId else { return }
                Task { await PlanWorkspaceSave.save(store: store, projectId: pid, path: path, content: content) }
            })
            .environment(\.timelineMachines, store.peers.map { TimelineMachine(id: $0.environmentId, label: $0.name, linked: true) })
            .environment(\.timelineWorkingRunId, TimelineDebug.workingRunId(page))
            .environment(\.timelineRetryWorkspace, store.retryWorkspaceAction)
            .environment(\.timelineAssetLoader, { await store.downloadAssetForPreview($0) })
            .environment(\.timelineStore, store)
            .environment(\.timelineProviderLogo, TimelineProviderLogo { _, driver, size in
                AnyView(ProviderLogo(provider: driver, size: size))
            })
            .environment(\.timelineLatestAssistantId, page.flatMap {
                TimelineLatestAssistant.id(items: $0.items, workingRunId: $0.thread.runState.isWorking ? $0.thread.runState.runId : nil)
            })
    }

    /// Rows of the AppKit timeline: the same views as the SwiftUI stack, one row per block, a few fixed rows.
    private func appKitRows(left: CGFloat, width: CGFloat) -> MacTimelineRows {
        var model = MacTimelineRows(threadId: shownPage?.thread.id)
        model.columnLeft = left + 4
        model.columnWidth = max(0, width - 8)
        guard let page = shownPage else {
            let failed = store.selectedThreadId.flatMap { store.threadLoadFailed($0) } != nil
            model.head = [MacTimelineFixedRow(id: failed ? "load-failed" : "empty") { AnyView(timelineRowEnvironment(emptyState, page: nil)) }]
            return model
        }
        let threadId = page.thread.id
        let workingRun = page.thread.runState.isWorking ? page.thread.runState.runId : nil
        let info = TimelineBlockCache.rowInfo(page.items, workingRunId: workingRun)
        let latest = TimelineLatestAssistant.id(items: page.items, workingRunId: workingRun)
        let context = TimelineContext(page: page)
        var key = Hasher()
        key.combine(scheme == .dark)
        key.combine(String(describing: FStyle.theme))
        key.combine(String(describing: FStyle.accent(scheme)))
        key.combine(context.running)
        key.combine(context.checkpointOrdinals)
        key.combine(context.unreadSteerIds)
        key.combine(self.page == .bot ? selectedBotId : nil)
        key.combine(TimelineDebug.workingRunId(page))
        key.combine(store.peers.map { TimelineMachine(id: $0.environmentId, label: $0.name, linked: true) })
        key.combine(toolCallsInChat)
        key.combine(appFonts)
        model.contextKey = key.finalize()

        if page.hasEarlier, let gap = page.gapBeforeOrdinal {
            model.head.append(MacTimelineFixedRow(id: "earlier", key: AnyHashable(gap)) {
                AnyView(timelineRowEnvironment(
                    Button("Load earlier turns") {
                        Task { await store.loadThread(threadId, includeDiff: false, beforeOrdinal: gap) }
                    }
                    .buttonStyle(.plain)
                    .textFont(FStyle.small)
                    .foregroundStyle(FStyle.textMuted(scheme))
                    .frame(maxWidth: .infinity), page: page))
            })
        }
        model.head.append(MacTimelineFixedRow(id: "header", key: AnyHashable(page.thread)) {
            AnyView(timelineRowEnvironment(TimelineThreadHeader(store: store, page: page) { open(.terminal) }, page: page))
        })
        model.blockIds = info.ids
        model.content = { b in
            let block = info.blocks[b]
            return AnyView(timelineRowEnvironment(VStack(alignment: .leading, spacing: 18) {
                TimelineGapRow(store: store, block: block, items: page.items, threadId: threadId)
                blockView(block, threadId: threadId)
            }, page: page))
        }
        model.token = { b in
            switch info.blocks[b] {
            case .item(let it):
                return MacTimelineToken(items: [it], outputs: [it.kind.commandId.flatMap { store.commandOutputs[$0] }],
                                        latest: it.id == latest, previousOrdinal: info.previousOrdinal(b))
            case .work(_, let its, let dur, let running):
                return MacTimelineToken(items: its, outputs: its.map { $0.kind.commandId.flatMap { store.commandOutputs[$0] } },
                                        running: running, durationMs: dur, previousOrdinal: info.previousOrdinal(b))
            case .artifacts(let its):
                return MacTimelineToken(items: its, outputs: [], previousOrdinal: info.previousOrdinal(b))
            }
        }
        model.ordinal = { info.firstOrdinal($0) }
        model.version = { info.version($0) }
        model.tail.append(MacTimelineFixedRow(id: "compacting", key: AnyHashable(page.thread.runState.kind)) {
            AnyView(timelineRowEnvironment(TimelineCompactingFooter(page: page, shownItems: TimelineToolCallFilter.shownNow(page)), page: page))
        })
        model.tail.append(MacTimelineFixedRow(id: "guest-pending", key: AnyHashable(threadId)) {
            AnyView(timelineRowEnvironment(GuestPendingMessagesView(monitor: guestMonitor, store: store), page: page)) // GuestPendingMessages
        })
        // Always a row: the live line comes and goes in it (#23).
        model.tail.append(MacTimelineFixedRow(id: "thinking", key: AnyHashable(page.thread.id)) {
            AnyView(timelineRowEnvironment(ThreadLiveRow(store: store, page: page), page: page))
        })
        return model
    }

    /// One block of the timeline: a row, or a "Worked for" fold with its rows.
    @ViewBuilder private func blockView(_ block: TimelineBlock, threadId: String) -> some View {
        switch block {
        case .item(let item):
            if TimelineBlockCache.proactiveIds.contains(item.id) { ProactiveMessageBadge() }
            row(item, threadId: threadId)
        case .work(_, let items, let dur, let running):
            WorkedForRow(items: items, durationMs: dur, running: running) { it in
                AnyView(row(it, threadId: threadId).id(it.id))
            }
        case .artifacts(let items):
            ArtifactCardGroup(items: items)
        }
    }

    /// Écran "nouveau thread" : question centrée, composer centré, ligne de contexte dessous.
    var draftProject: Project? {
        if let id = draftProjectId, let p = store.shell?.projects.first(where: { $0.id == id }) { return p }
        // A bot's project is reserved for its bot: a new chat never starts there (the daemon refuses it,
        // "Bot projects are reserved for their bot"), even when the bot's thread was the last one active.
        if let p = store.activeProject, p.isBotProject { return sidebarProjects.first }
        return store.activeProject
    }

    /// The column without a page: the no-projects hero, a thread that cannot be found, or the stage of
    /// the home and the chats.
    @ViewBuilder private var chatOrHome: some View {
        if store.selectedThreadId == nil && showNoProjectsHero {
            NoProjectsHero(onAdd: { showAddProject = true }, onStartWithout: startDraftWithoutProject)
        } else if store.shell != nil, store.selectedThreadId != nil, store.selectedThread == nil,
                  let sid = store.selectedThreadId, !store.settledThreads.contains(where: { $0.id == sid }) {
            // Thread introuvable dans les environnements connectés.
            ThreadUnavailableView(onOpenEnvironments: { openSettings(.environments) })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            conversationStage
        }
    }

    /// Home and chat share one composer, never rebuilt (text, focus, popovers stay): it travels between the
    /// home's middle and the chat's bottom (ComposerTravel); the timeline fades in under it.
    private var conversationStage: some View {
        let home = store.selectedThreadId == nil
        return GeometryReader { geo in
            let (left, width) = newThreadColumn(full: geo.size.width)
            ZStack(alignment: .top) {
                // The timeline layer animates only its own arrival and departure (a fade).
                ZStack {
                if !home {
                    // Composer flottant (Claude, Codex ; même idiome que l'iPhone) : le fil prend toute la
                    // hauteur et défile sous le composer, posé par-dessus avec un fondu vers le fond du thème.
                    VStack(spacing: 0) {
                        if showFind { findBar }
                        timeline(left: left, width: width)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            // [bots] A bot's approval cards are drawn in its thread (design v4).
                            .environment(\.timelineBotApprovalItem, botApprovalItem)
                    }
                    // E2E bench (scripts/e2e-user/CONTRACT.md): the open thread and its run state.
                    .accessibilityElement(children: .contain)
                    .e2eMarker("fd.thread.view", value: store.selectedThreadId ?? "")
                    .overlay(alignment: .topLeading) { E2EThreadStatusMarker(kind: store.selectedThread?.runState.kind ?? "") }
                    .transition(HomeChatMotion.part(reduceMotion))
                }
                }
                .animation(HomeChatMotion.conversation(reduceMotion), value: home)
                composerStage(home: home, left: left, width: width, height: geo.size.height)
                    .animation(HomeChatMotion.column(reduceMotion), value: home)
            }
        }
    }

    /// The composer column: banners and composer in a chat, greeting, composer and workspace row on the home.
    private func composerStage(home: Bool, left: CGFloat, width: CGFloat, height: CGFloat) -> some View {
        // Bloc (titre 36 + 8 + sous-titre 24 + 16 + composer 112 + ligne 32) : haut du titre à 367 pt pour 1061 pt.
        let homeTop = max(24, (height - 228) / 2 - 49.5)
        // Always laid out at the bottom; on the home an offset (a render transform, no layout per frame)
        // lifts it so the composer sits under the greeting (title 36 + 8 + subtitle 24 + 16).
        let homeLift = min(0, homeTop + 84 - (height - 32 - stageComposerHeight))
        let archivedId = store.selectedThreadId.flatMap { store.isThreadArchived($0) ? $0 : nil }
        let contextThread = composerContext && !home ? store.selectedThread : nil
        return VStack(spacing: 0) {
            if home {
                homeGreeting.frame(width: width).transition(HomeChatMotion.part(reduceMotion))
            } else {
                ThreadBannerStack(store: store, state: banners, connectionSaid: dictationTrouble?.isConnection == true,
                                  onOpenItem: { id in scrollTarget = id },
                                  onOpenThread: { open($0) },
                                  onOpenSettings: { openSettings($0) })
                    .frame(width: width)
                    .padding(.bottom, 6)
                    .transition(HomeChatMotion.part(reduceMotion))
            }
            if let sid = archivedId { // read-only (thread_archived)
                ArchivedThreadComposerBar { await store.unarchiveFromThread(sid) }.frame(width: width)
            } else {
                ComposerShell(cx: cx, store: store, width: width, prompt: promptBinding, newThread: home,
                              dictating: dictation.isRecording || dictation.isBusy, onDictate: startDictation) { composerCore(newThread: home) }
                    .frame(width: width)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                        if abs(h - stageComposerHeight) > 0.5 { stageComposerHeight = h }
                    }
                    .firstMessageComposer()
                    .modifier(ComposerTravel(trigger: home, reduceMotion: reduceMotion))
            }
            if home {
                homeFooter.frame(width: width).transition(HomeChatMotion.part(reduceMotion))
            } else if let thread = contextThread {
                ComposerContextRow(thread: thread).frame(width: width).transition(HomeChatMotion.part(reduceMotion))
            }
        }
        .padding(.leading, left)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, home ? 0 : contextThread != nil ? 14 : 20)
        .background(alignment: .bottom) {
            // Fondu court, sous le composer seulement : au-dessus, le fil reste visible à
            // travers le verre dépoli du composer.
            LinearGradient(stops: [.init(color: FStyle.canvas(scheme).opacity(0), location: 0),
                                   .init(color: FStyle.canvas(scheme).opacity(0.9), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 34)
                .opacity(home ? 0 : 1)
                .allowsHitTesting(false)
        }
        .composerInset($floatingComposerInset, draft: home ? nil : composerField.shown, files: { composerField.fileCount + (cx.held.shows ? 1 : 0) })
        // Reduce Motion: the lift jumps (no travel) while the composer fades in at its new place.
        .animation(reduceMotion ? nil : FMotion.travel) { $0.offset(y: home ? homeLift : 0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private var homeGreeting: some View {
        MacHomeGreetingView(triage: cx.triage, project: draftProject, projects: sidebarProjects,
                            shortcut: shortcutGlyph("chat.newWithoutProject"), onPick: { draftProjectId = $0 },
                            onAdd: { showAddProject = true }, onStartWithout: startDraftWithoutProject)
    }

    /// The row under the home composer: workspace, repositories, branch (MacHomeFooter).
    private var homeFooter: some View {
        MacHomeFooter(store: store, projectId: draftProject?.id, useWorktree: $useWorktree,
                      repositories: $draftRepositories, popovers: popovers) { branchPicker }
    }

    /// `--chat-content-max-width` (46rem par défaut, 72rem en "wide", 100 % en "full"), gouttière
    /// `ps-3 sm:ps-12`. La colonne suit la fenêtre et le panneau de droite ; la carte d'environnement ne la
    /// rétrécit que lorsqu'elle est vraiment affichée (masquée quand le panneau de droite est ouvert).
    private func newThreadColumn(full: CGFloat) -> (CGFloat, CGFloat) {
        let gutter: CGFloat = full < 640 ? 24 : 48
        let maxWidth = chatMaxWidth
        var width = max(280, min(maxWidth, full - 2 * gutter))
        var left = (full - width) / 2
        let cardVisible = showEnvCard && !showRightPanel && columnPage == nil && !showNoProjectsHero
        let cardLeft = full - 12 - 280
        if cardVisible, left + width > cardLeft - 32 {
            // Stay centered: narrow the column symmetrically so it clears the environment card.
            let centered = 2 * (cardLeft - 32 - full / 2)
            if centered >= 420 {
                width = min(maxWidth, centered)
                left = (full - width) / 2
            } else {
                // Very narrow window: fall back to placement, left of the card.
                let right = cardLeft - 32
                width = max(320, min(maxWidth, right - 48))
                left = right - width
            }
        }
        return (left, width)
    }

    private var permissionBinding: Binding<PermissionMode> {
        Binding(get: { PermissionMode(rawValue: selectedMode) ?? .auto }, set: { selectedMode = $0.rawValue })
    }

    private var branchPicker: some View {
        BranchPickerList(
            branches: store.gitRefs.filter { !$0.isRemote }.map(\.name),
            current: store.gitStatus?.branch ?? "main",
            onSwitch: { b in popovers.newBranch = false; popovers.envBranch = false; if let pid = draftProject?.id { Task {
                if let e = await store.switchBranchReporting(projectId: pid, name: b) { ToastCenter.shared.show(.error, "Failed to switch ref.", description: e) }
            } } },
            onCreate: { b in popovers.newBranch = false; popovers.envBranch = false; if let pid = draftProject?.id { Task {
                if let e = await store.createBranchReporting(projectId: pid, name: b) { ToastCenter.shared.show(.error, "Failed to create and switch ref.", description: e) }
            } } }
        )
    }

    private var chatMaxWidth: CGFloat {
        switch chatWidth {
        case "compact": return 600
        case "wide": return 1152 // 72rem
        case "full": return .greatestFiniteMagnitude
        default: return 736 // 46rem, largeur max du contenu du fil
        }
    }

    private var accessLabel: String {
        switch selectedMode {
        case "supervised": return "Supervised"
        case "auto_accept_edits": return "Auto-accept edits"
        case "full_access": return "Full access"
        default: return "Auto"
        }
    }

    @ViewBuilder private var emptyState: some View {
        // D11: the open thread's page keeps failing: an error with Retry, not an empty timeline.
        if let tid = store.selectedThreadId, let failure = store.threadLoadFailed(tid) {
            ThreadLoadFailedView(message: failure.message) { Task { await store.retryThreadLoad() } }
                .padding(.top, 160)
        } else {
            // The page is on its way (another chat was just opened): an empty canvas, never the old
            // "Start a new thread" prompt, which flashed between two chats.
            Color.clear.frame(maxWidth: .infinity, minHeight: 1)
        }
    }

    @ViewBuilder private func row(_ item: TurnItem, threadId: String) -> some View {
        if item.kind.type == "error" { errorCard(item, threadId: threadId) } else { turnRow(item, threadId: threadId) }
    }

    /// Ligne d'échec compacte (FondationKit TimelineFailureRow) : compte qui a échoué, Retry, Details ;
    /// "Switch account" ouvre les réglages des providers.
    private func errorCard(_ item: TurnItem, threadId: String) -> some View {
        TimelineFailureItemRow(item: item, onSwitchAccount: { openSettings(.providers) })
            // E2E bench (scripts/e2e-user/CONTRACT.md): same id as the iOS failure row.
            .accessibilityElement(children: .contain)
            .e2eMarker("fd.error.card", value: item.kind.code ?? "")
    }

    /// Row equal on its data (StableTurnItemRow): unrelated root state changes skip its body. The
    /// callbacks come from `rowActions`, built by `turnCallbacks` only when a row body really runs.
    private func turnRow(_ item: TurnItem, threadId: String) -> some View {
        rowActions.provider = { tid in turnCallbacks(threadId: tid) }
        return StableTurnItemRow(
            item: item,
            liveCommandOutput: item.kind.commandId.flatMap { store.commandOutputs[$0] },
            threadId: threadId,
            actions: rowActions
        )
        .equatable()
    }

    /// Settings > Chat > "Open subagents and side chats in" (`Pref.openSubagentsIn`): a subagent or side
    /// chat of the open thread shows in the right panel; ⌘-click and other threads open in the main view.
    private func openChildThread(_ id: String) {
        let child = childThreads.first { $0.id == id }
        switch ChildThreadPlacement.placement(stored: UserDefaults.standard.string(forKey: Pref.openSubagentsIn), isChild: child != nil,
                                              isSideChat: child?.isSideChat == true, commandHeld: NSEvent.modifierFlags.contains(.command)) {
        case .mainView: Task { await store.loadThread(id) }
        case .sideChatPanel: Task { await store.loadSideChat(id) }; open(.sideChat)
        case .subagentsPanel: SubagentPanelRoute.shared.pendingId = id; open(.subagents)
        }
    }

    private func turnCallbacks(threadId: String) -> TurnItemCallbacks {
        var callbacks = TurnItemCallbacks(
                onApprove: { reqId, mode, fb in Task { await store.respondApproval(requestId: reqId, mode: mode, feedback: fb) } },
                onAnswerQuestion: { reqId, ans in Task { await store.respondUserInput(requestId: reqId, answer: ans) } },
                onApprovePlan: { itemId, approved, fb in Task { await store.approvePlan(itemId: itemId, approved: approved, feedback: fb) } },
                onRollbackCheckpoint: { cpId in Task { await store.rollbackCheckpoint(threadId: threadId, checkpointId: cpId) } },
                onOpenChildThread: { cid in openChildThread(cid) },
                onOpenDiffFile: { _ in open(.diff) },
                onFetchCommandOutput: { cid in Task { await store.fetchCommandOutput(commandId: cid) } },
                onSpeakText: { txt in voice.speak(txt) },
                onEditFromHere: { req in restoreUnsent(req.text, []); Task { await store.editFromHere(req) } },
                onFork: { id in
                    if let it = store.currentPage?.items.first(where: { $0.id == id }) { Task { await store.forkFromItem(it) } }
                },
                onReply: { quote in cx.replyQuote = quote },
                onRequestAction: { act in Task { await store.respond(to: act, threadId: threadId) } },
                onOpenFile: { path in
                    let root = store.activeProject?.rootPath ?? ""
                    let rel = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
                    open(.files)
                    if let pid = store.activeProject?.id { Task { await store.readFile(projectId: pid, path: rel) } }
                },
                // App MCP : "Send this message" accepté = message du thread, provider du thread conservé.
                onSendMessage: { text in Task { await store.sendTurn(text: text, threadId: threadId) } },
                onRequestActionChecked: { act in await store.respondChecked(to: act, threadId: threadId) }
        )
        // Subagent cards show their thread's title and live status (#17).
        callbacks.childThread = { id in store.shell?.activeThreads.first { $0.id == id } ?? store.settledThreads.first { $0.id == id } }
        return callbacks
    }

    // ── Composer ──

    private var modelLabel: String {
        if let m = store.selectedThread?.modelId, !m.isEmpty { return m }
        if let p = store.providers.first(where: { $0.instanceId == (store.selectedThread?.providerInstanceId ?? draftProvider(for: draftProject)) }) {
            return p.defaultModel ?? p.label
        }
        return "Opus 5.6 Medium"
    }

    private func composerCore(newThread: Bool = false) -> some View {
        let isWorking = store.selectedThread?.runState.isWorking == true
        let limited = newThread ? nil : store.selectedThread.flatMap { $0.runState.isPausedLimit ? $0 : nil }
        return VStack(alignment: .leading, spacing: 0) {
            if let limited {
                UsageLimitCard(store: store, thread: limited, attached: true) { openSettings(.providers) }
                    .id(limited.id).transition(.opacity)
            }
            VStack(alignment: .leading, spacing: 6) {
                ComposerTriggerMenu(controller: triggers) { item in
                    if let cmd = triggers.accept(item, text: &promptText) { runBuiltin(cmd) }
                } onViewInstructions: { path in NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                QueuedMessagesView(queue: queued, threadId: store.selectedThreadId, isWorking: isWorking,
                    onEdit: { _ in showQueuedEdit() },
                    onSendNow: { m in Task { await queued.sendNow(m.id, store: store, isWorking: isWorking) } })
                // Rangée de puces : envois en cours et pièces prêtes (MacAttachmentTray.swift).
                MacAttachmentChipRow(attachments: pendingAttachments, draft: composerField.draft, store: store, onAttached: { composerField.add($0, to: $1) }) { a in
                    pendingAttachments.removeAll { $0 == a }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, composerField.fileCount == 0 && ComposerDebug.attachments.isEmpty ? 0 : 12)

            SavedDictationLine(draftKey: draftKey, fieldKey: composerKey)
            MacOutboxLines(store: store, onEdit: { m in if MessageOutbox.shared.take(m.id, into: composerKey) != nil { restoreUnsent(m.text, m.attachments ?? []) } }) { tid in
                if let r = MessageOutbox.shared.takeRejected(tid, into: composerKey) { restoreUnsent(r.text, r.attachments); MacThreadCommand.tell(r) }
            }
            DictationConnectionLine(dictationTrouble).padding(.horizontal, 16).padding(.top, 10)
            ArtifactDraftChip(draftKey: composerKey, store: store)
            TextField(cx.visibleSuggestion(store: store, text: promptText) == nil ? PendingQuestion.placeholder(store, fallback: ThreadStatusLine.composerPlaceholder(store.selectedThread) ?? (UIMode.isAdvanced ? "Ask anything. @ files, $ skills, / commands" : "Ask anything. @ files, / commands")) : "", text: promptBinding, axis: .vertical)
                .textFieldStyle(.plain)
                .font(appFonts.prompt(ReadingMetrics.macMessage))
                .lineSpacing(5.75)
                .foregroundStyle(FStyle.fg(scheme))
                .lineLimit(1...8)
                .onSubmit {
                    // The menu takes Return only when it has an entry to accept. With no match (an
                    // unknown "/echo hi"), Return used to do nothing at all: the message is sent as typed.
                    if triggers.isOpen && triggers.highlightedItem != nil { return }
                    if submitAnswer() { return }
                    if sendShortcut == "cmdEnter" { ComposerCaret.insertNewline(into: promptBinding) } else { submitPrompt() }
                }
                .composerTriggerKeys(triggers, text: promptBinding, onBuiltin: runBuiltin)
                .composerShiftReturnNewline(text: promptBinding)
                .composerSuggestedPrompt(cx: cx, store: store, text: promptBinding)
                .accessibilityLabel("Message \(store.selectedThread?.title ?? "New chat")")
                .accessibilityIdentifier("fd.composer.field") // AXValue is the text itself
                .onAppear { ComposerAutocomplete.install() } // prédictions en ligne du système
                .task { await DictationAutoScroll.keepOpenedDraft() } // the first key must not replace the draft (#16)
                .onChange(of: promptText) { old, t in
                    if ComposerDraftStore.shared.wasCleared(composerKey, from: old, to: t) { DictationDraftTakes.shared.confirm(composerKey) } // thrown away by hand (#16, #18)
                    keepDraft()
                    triggers.update(text: t, store: store, projectId: store.activeProject?.id ?? draftProjectId)
                }
                .onChange(of: pendingAttachments) { _, _ in keepDraft() }
                .onChange(of: dictation.isRecording || dictation.isBusy) { _, live in if !live { keepDraft(); ComposerDraftStore.shared.flush() } }
                .frame(minHeight: 43, alignment: .topLeading)
                .padding(.horizontal, 16)
                .padding(.top, 19)
                .padding(.bottom, 8)

            HStack(spacing: 0) {
                ComposerAttachMenu(store: store, onAttached: { composerField.add($0, to: $1) },
                                   onFolder: { p in promptText += (promptText.isEmpty || promptText.hasSuffix(" ") ? "" : " ") + "@\(p) " },
                                   onConnectors: { openSettings(.connectors) },
                                   onSkills: { promptText += (promptText.isEmpty || promptText.hasSuffix(" ") ? "" : " ") + "$" },
                                   permission: permissionBinding,
                                   compaction: cx.compactionTokens(store).map { (cx: cx, tokens: $0) }) {
                    FIcon(name: .plus, size: 16, color: FStyle.fgMuted(scheme))
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(FStyle.fg(scheme).opacity(0.06)))
                        .contentShape(Circle())
                }
                StashBadge(stash: stash,
                    onStash: { if stash.stash(text: promptText, attachments: pendingAttachments, from: composerKey) { composerField.fill("") } },
                    onRestore: { s in
                        if let e = stash.restore(s.id, current: promptText, currentAttachments: pendingAttachments, into: composerKey) {
                            composerField.fill(e.text, e.attachments)
                        }
                    })
                    .padding(.leading, 8)

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    ModelPickerButton(model: Binding(get: {
                        // Dans un thread, le sélecteur montre le modèle du thread tant que l'utilisateur n'en choisit pas un autre.
                        let t = store.shell?.activeThreads.first { $0.id == store.selectedThreadId }
                        return ComposerSendTarget.displayModel(picked: modelId, pickedExplicitly: modelPickedFor != nil && modelPickedFor == store.selectedThreadId,
                                                               threadProvider: t?.providerInstanceId, threadModel: t?.modelId, providers: store.providers)
                    }, set: { modelId = $0; modelPickedFor = store.selectedThreadId ?? "draft" }), effort: $effort, fast: $fast,
                                      models: ModelOption.merged(with: store.providers),
                                      ultracode: $ultracode, permission: permissionBinding,
                                      multi: store.selectedThreadId == nil ? Binding(get: { cx.multiModels }, set: { cx.multiModels = $0 }) : nil,
                                      setupProviders: store.providers.filter { !$0.available }.map(\.label),
                                      providerStatuses: store.providers)
                    // Récents du sélecteur partagés avec l'iPhone (KV du démon).
                    .task(id: store.baseURL) { await ModelRecents.shared.sync(store) }

                    DictationMicButton(controller: dictation, isHere: dictationIsHere, onWillStart: dictationWillStart, onText: writeDictation)

                    if PendingQuestion.current(store) != nil {
                        if let title = PendingQuestion.submitTitle(store, text: promptText) {
                            ComposerSubmitAnswerButton(title: title, enabled: PendingQuestion.canSubmit(store, text: promptText)) { submitAnswer() }
                        }
                    } else if store.selectedThread?.hasOpenTurn == true, let tid = store.selectedThreadId, promptText.isEmpty {
                        Button { banners.stopRequestedAt[tid] = Date(); Task { await store.cancelRun(threadId: tid) } } label: {
                            Image(systemName: "stop.fill")
                                .glyphFont(10)
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .background(FStyle.stop)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(".", modifiers: .command)
                        .stopGenerationButtonStyle(stopping: banners.stopRequestedAt[tid] != nil)
                        .accessibilityIdentifier("fd.composer.stop").accessibilityLabel("Stop")
                    } else {
                        let canSend = composerField.hasMessage
                        let sendable = canSend || cx.isPaused(store)
                        Button { cx.routeSend(store: store, canSend: canSend, sendShortcut: sendShortcut, setText: { promptText = $0 }, submit: { submitPrompt() }) } label: {
                            // Accent du thème quand il y a un message à envoyer, pastille neutre sinon. A paused chat can
                            // be resumed with an empty field: neutral too, the limit's own button is the main one.
                            FIcon(name: .submit, size: 14, color: canSend ? FStyle.sendGlyph(scheme) : FStyle.fgMuted(scheme).opacity(0.8))
                                .frame(width: 32, height: 32)
                                .background(canSend ? FStyle.sendFill(scheme) : FStyle.fg(scheme).opacity(0.08))
                                .clipShape(Circle())
                                .overlay(Circle().strokeBorder(canSend ? Color.white.opacity(0.18) : Color.clear, lineWidth: 1))
                                .shadow(color: canSend ? FStyle.sendFill(scheme).opacity(0.35) : .clear, radius: 6, y: 2)
                                .animation(ComposerFilesMotion.places(reduceMotion, .easeOut(duration: 0.15)), value: canSend) // its place too
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!sendable)
                        .help(cx.sendHelp(store: store))
                        .accessibilityLabel(cx.sendLabel(store: store, editingQueued: queued.editing(in: store.selectedThreadId) != nil,
                                                          followUp: store.followUpSetting == FollowUpSettingValue.ask ? followUp : store.followUpSetting))
                        .accessibilityIdentifier("fd.composer.send")
                        ComposerKeySendRegistrar(cx: cx) { opt in cx.routeSend(store: store, canSend: composerField.hasMessage, sendShortcut: sendShortcut, forceNewThread: opt, forceCommand: true, setText: { promptText = $0 }, submit: { submitPrompt() }) }
                    }
                }
            }
            .frame(height: 32)
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .onChange(of: isWorking) { _, working in
            if !working, let tid = store.selectedThreadId {
                banners.stopRequestedAt[tid] = nil
                Task { await queued.drainIfIdle(threadId: tid, isWorking: false, store: store) }
            }
        }
        // A turn that waited for an answer was not working: its Stop ends here (#2).
        .onChange(of: store.selectedThread?.hasOpenTurn == true) { _, open in if !open, let tid = store.selectedThreadId { banners.stopRequestedAt[tid] = nil } }
        // File d'attente tenue par fondationd : relue au changement de thread, de compteur ou d'état du tour.
        .onChange(of: queued.editing?.id) { old, new in if let old, new == nil { queuedEditEnded(old) } }
        .task(id: "\(store.selectedThreadId ?? "")|\(store.selectedThread?.queuedTurns ?? 0)|\(isWorking)|\(TurnQueueChanges.shared.revision(store.selectedThreadId))") {
            queued.attach(store)
            if let tid = store.selectedThreadId { await queued.refresh(threadId: tid) }
        }
        // Verre dépoli (MacChrome.swift) : le fil défile dessous, flouté mais deviné.
        .frostedComposerSurface(radius: 16)
        .animation(FMotion.spring, value: dictationTrouble) // its line pushes the field down (#18)
        .onChange(of: [draftKey, composerKey], initial: true) { MacDictationTakes.shared.chatOpened(chat: draftKey, field: composerKey) }
        .composerAttachedDrawer(ComposerAttachedDrawer(
            triggers: triggers,
            onSelect: { item in if let cmd = triggers.accept(item, text: &promptText) { runBuiltin(cmd) } },
            onViewInstructions: { path in NSWorkspace.shared.open(URL(fileURLWithPath: path)) },
            queue: queued, threadId: store.selectedThreadId, isWorking: isWorking,
            onEditQueued: { _ in showQueuedEdit() },
            onSendQueued: { m in Task { await queued.sendNow(m.id, store: store, isWorking: isWorking) } },
            stash: stash,
            onRestore: { s in
                if let e = stash.restore(s.id, current: promptText, currentAttachments: pendingAttachments, into: composerKey) {
                    composerField.fill(e.text, e.attachments)
                }
            },
            pendingQuestion: PendingQuestion.current(store).map { ComposerPendingQuestionPanel(store: store, item: $0) }))
    }

    /// La carte de détails du thread est-elle visible ? Carte permanente panneau droit fermé,
    /// carte à la demande (`envCardPeek`) panneau droit ouvert.
    private var envCardShown: Bool { showRightPanel ? envCardPeek : showEnvCard }

    /// Bouton et ⌘⇧B : sans panneau droit, bascule la carte permanente ; avec, ouvre ou ferme la carte
    /// sous le bouton (la carte permanente y est masquée, le bouton semblait ne rien faire).
    private func toggleThreadDetails() {
        if showRightPanel { envCardPeek.toggle() } else { showEnvCard.toggle() }
        if envCardShown, let pid = store.activeProject?.id { Task { await store.refreshGit(projectId: pid) } }
    }

    /// Montre la carte de détails, quel que soit l'état du panneau droit.
    private func revealThreadDetails() {
        if showRightPanel { envCardPeek = true } else { showEnvCard = true }
    }

    // ── Panneau droit : onglets ──

    /// ⌘J : ouvre le terminal, ou le referme s'il est déjà affiché (comme le tiroir).
    private func toggleTerminal() {
        if showRightPanel && rightSurface == .terminal { closeTab(.terminal) } else { open(.terminal) }
    }

    /// État des onglets du panneau droit vu comme un seul modèle (FondationKit `PanelTabsModel`,
    /// testé) : fermer un onglet, même le dernier, ne ferme jamais le panneau.
    private var panelTabs: PanelTabsModel<RightSurface> {
        get {
            PanelTabsModel(tabs: openTabs, active: rightSurface, blankTabShown: showBlankTab,
                           blankTabActive: blankTabActive, closed: closedTabs, panelOpen: showRightPanel)
        }
        nonmutating set {
            openTabs = newValue.tabs
            rightSurface = newValue.active
            showBlankTab = newValue.blankTabShown
            blankTabActive = newValue.blankTabActive
            closedTabs = newValue.closed
            if newValue.panelOpen != showRightPanel { setRightPanel(newValue.panelOpen) }
        }
    }

    /// The person opened or closed the panel: remembered for the next launch (RightPanelChoice).
    private func setRightPanel(_ open: Bool) {
        showRightPanel = open
        if !open { rightMaximized = false }
        RightPanelChoice.record(open: open, threadId: store.selectedThreadId)
    }

    /// Le dernier onglet fermé ferme aussi le panneau (PanelTabsModel).
    private func closeTab(_ tab: RightSurface) {
        guard openTabs.contains(tab) else { return }
        panelTabs.close(tab, fallback: .diff)
    }

    /// ⌘W (rightPanel.close) : onglet actif, puis onglet vierge ; sur le panneau déjà vide, un second
    /// ⌘W ferme le panneau (comme un navigateur ferme la fenêtre sans onglet), jamais la fenêtre.
    private func closeActivePanelTab() -> Bool {
        panelTabs.performClose(fallback: .diff)
    }

    /// "+" : un onglet vierge « New tab », actif, qui liste les surfaces (un seul à la fois).
    private func openBlankTab() {
        showBlankTab = true
        blankTabActive = true
        showRightPanel = true
    }

    private func closeBlankTab() {
        showBlankTab = false
        blankTabActive = false
    }

    private func reopenClosedTab() {
        if let t = closedTabs.popLast() { open(t) }
    }

    private func open(_ s: RightSurface) {
        // Choisir une surface depuis l'onglet vierge le remplace (il est toujours en dernière position).
        if blankTabActive { closeBlankTab() }
        if !openTabs.contains(s) { openTabs.append(s) }
        rightSurface = s
        showRightPanel = true
    }

    /// Libellé d'onglet : titre de la page pour Browser, numéro pour Terminal.
    private func tabLabel(_ tab: RightSurface) -> String {
        switch tab {
        case .browser:
            guard let t = browserTitle else { return tab.displayTitle }
            return t.count > 18 ? String(t.prefix(17)) + "…" : t
        case .terminal: return "Terminal 1"
        case .device: return deviceTabName.isEmpty ? tab.title : deviceTabName
        default: return tab.displayTitle // « Changes », « Preview » (plan de simplification 2.4)
        }
    }

    private var rightPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                PanelTabScroller(activeId: blankTabActive ? "tab-blank" : "tab-\(openTabs.firstIndex(of: rightSurface) ?? 0)") {
                ForEach(Array(openTabs.enumerated()), id: \.element) { tabIndex, tab in
                    // Survol tenu par l'onglet (HoverHost) : en @State de la racine, il réévaluait toute la fenêtre.
                    HoverHost { tabHovered in
                    Button { rightSurface = tab; blankTabActive = false } label: {
                        HStack(spacing: 4) {
                            FIcon(name: tab.fIcon, size: 12, color: isActiveTab(tab) ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                                .frame(width: 16, height: 16)
                            if tab == .device && renamingDeviceTab {
                                PanelTabRenameField(initial: tabLabel(tab)) { name in
                                    if let name { deviceTabName = name.trimmingCharacters(in: .whitespaces) }
                                    renamingDeviceTab = false
                                }
                            } else {
                                Text(tabLabel(tab)).textFont(12).lineLimit(1)
                            }
                            Color.clear.frame(width: 14, height: 14)
                        }
                        .foregroundStyle(isActiveTab(tab) ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                        .padding(.leading, 6)
                        .padding(.trailing, 8)
                        .frame(height: 28)
                        .background(isActiveTab(tab) ? FStyle.fg(scheme).opacity(scheme == .dark ? 0.07 : 0.08) : tabHovered ? FStyle.fg(scheme).opacity(0.04) : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // Before the overlay: the close button must not share the tab's id.
                    .accessibilityIdentifier("fd.panel.tab.\(tab.key)")
                    .overlay(alignment: .trailing) {
                        PanelTabCloseButton(title: tabLabel(tab), visible: tabHovered) { closeTab(tab) }.padding(.trailing, 6)
                            .accessibilityIdentifier("fd.panel.tabClose.\(tab.key)")
                    }
                    .simultaneousGesture(TapGesture(count: 2).onEnded { if tab == .device { renamingDeviceTab = true } })
                    .contextMenu {
                        PanelTabMenuItems(tab: tab, index: tabIndex, count: openTabs.count, actions: PanelTabMenuActions(
                            openInMainView: tab == .sideChat ? {
                                let t = store.sideChatPage?.thread
                                closeTab(.sideChat)
                                if let t { open(t) }
                            } : nil,
                            rename: { renamingDeviceTab = true },
                            duplicate: nil,
                            toggleMute: { browserMuted.toggle(); NotificationCenter.default.post(name: .fondationBrowserMute, object: browserMuted) },
                            muted: browserMuted,
                            close: { closeTab(tab) },
                            closeOthers: { for t in openTabs where t != tab { closeTab(t) } },
                            closeToRight: { if let i = openTabs.firstIndex(of: tab) { for t in openTabs[(i + 1)...] { closeTab(t) } } },
                            closeAll: { for t in openTabs { closeTab(t) } }))
                        Divider()
                        Button("Open in separate window") { openWindow(id: "popout-surface", value: tab.rawValue) }
                    }
                    }
                    .id("tab-\(tabIndex)")
                }
                    if showBlankTab { blankTabChip.id("tab-blank") }
                }
                .layoutPriority(1)
                // "+" collé aux onglets, comme le bouton d'ajout d'une barre d'onglets.
                FIconButton(icon: .plus, iconSize: 14, help: newTabHelp) { openBlankTab() }.accessibilityIdentifier("fd.panel.newTab")
                // Raccourcis ⌘⌥ + lettre, comme avant (boutons invisibles).
                // Same surfaces as the "+" launcher: no advanced ones in simple mode, Device while "Use devices" is on.
                ForEach(RightSurface.offered(advanced: UIMode.isAdvanced, deviceHub: deviceHubOn)) { s in
                    Button("") { open(s) }
                        .keyboardShortcut(KeyEquivalent(Character(s.shortcutKey)), modifiers: [.command, .option])
                        .opacity(0).frame(width: 0, height: 0)
                }

                Spacer(minLength: 8)
                // Contrôles de fenêtre du panneau, groupés à droite : agrandir | panneau droit. Pas de bouton
                // terminal : le terminal est déjà une surface de ce panneau (⌥⌘T, ⌘J restent actifs).
                HStack(spacing: 2) {
                    FIconButton(icon: .maximize, active: rightMaximized, iconSize: 15,
                                 help: rightMaximized ? "Restore panel size" : "Maximize panel (\(shortcutGlyph("rightPanel.toggleMaximized")))") {
                        rightMaximized.toggle()
                    }
                    Rectangle().fill(FStyle.fgMuted(scheme).opacity(0.25)).frame(width: 1, height: 16).padding(.horizontal, 4)
                    FIconButton(icon: .panelRight, active: true, iconSize: 15, help: "Toggle right panel (⌘⌥B)") { setRightPanel(false) }
                        .keyboardShortcut("\\", modifiers: .command)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(height: 52)
            .overlay(alignment: .bottom) { Rectangle().fill(FStyle.fgMuted(scheme).opacity(0.12)).frame(height: 1) }

            Group {
                if openTabs.isEmpty || blankTabActive {
                    PanelSurfaceLauncher(availability: PanelSurfaceAvailability(store: store)) { open($0) }
                } else {
                switch rightSurface {
                case .linkedItems:
                    PullRequestsSurfaceView(store: store, linkedOnly: true) { _ in }
                case .diff:
                    DiffInspectorView(store: store) { store.sendThroughOutbox($0) }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("fd.diff.view")
                case .files:
                    FilesExplorerView(store: store) { quote in promptText += quote }
                case .terminal:
                    LiveTerminalView(store: store, onAddToChat: { txt in promptText += (promptText.isEmpty ? "" : "\n") + txt })
                case .pullRequest:
                    PullRequestsSurfaceView(store: store) { issue in
                        if let pid = store.activeProject?.id {
                            Task {
                                let tid = await store.createThread(projectId: pid, title: "#\(issue.number) \(issue.title)")
                                await store.sendTurn(text: "Fix issue #\(issue.number): \(issue.title)", threadId: tid)
                            }
                        }
                    }
                case .browser:
                    // [browser] Onglet du navigateur du démon : flux (ServerBrowserPanel.swift).
                    ServerBrowserPanel(store: store) {
                        BrowserPreviewView(initialURL: launchBrowserURL, showDeviceToolbar: launchBrowserURL != nil) { browserTitle = $0 }
                    }
                case .device:
                    DeviceSurfaceView(store: store, onClose: { closeTab(.device) })
                        .modifier(DeviceSourcesSync(store: store)) // ssh:// sources listed by the daemon
                case .sideChat:
                    // Fermer le side chat ferme son onglet, jamais le panneau (même s'il était le dernier).
                    SideChatView(store: store, onClose: { closeTab(.sideChat) }, onAddToChat: { mention in promptText += mention }, onOpenInMainView: { t in
                        closeTab(.sideChat)
                        open(t)
                    })
                case .subagents:
                    SubagentsPanelView(store: store, subagents: childThreads.filter { $0.isSideChat != true } + SubagentsPanelView.testSubagents,
                                       onOpenInMainView: { t in open(t) }, onClose: { closeTab(.subagents) })
                default: rightSurface.extensionView(store: store) // an extension's surface (ContributionRegistry)
                }
                }
            }
            // Une surface plus large que le panneau reste à l'intérieur (alignée à gauche, rognée)
            // au lieu de se centrer et de passer sous le fil à gauche.
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(openTabs.isEmpty ? "Workspace panel" : "Workspace panel: \(blankTabActive ? "New tab" : tabLabel(rightSurface))")
    }

    private var newTabHelp: String {
        let g = shortcutGlyph("rightPanel.new")
        return g.isEmpty ? "New tab" : "New tab (\(g))"
    }

    private func isActiveTab(_ tab: RightSurface) -> Bool { !blankTabActive && rightSurface == tab }

    /// Onglet vierge « New tab » : même gabarit que les autres onglets, croix au survol, ⌘W le ferme.
    private var blankTabChip: some View {
        HoverHost { blankTabHovered in
        Button { blankTabActive = true } label: {
            HStack(spacing: 4) {
                FIcon(name: .plus, size: 12, color: blankTabActive ? FStyle.fg(scheme) : FStyle.fgMuted(scheme)).frame(width: 16, height: 16)
                Text("New tab").textFont(12).lineLimit(1)
                Color.clear.frame(width: 14, height: 14)
            }
            .foregroundStyle(blankTabActive ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .frame(height: 28)
            .background(blankTabActive ? FStyle.fg(scheme).opacity(scheme == .dark ? 0.07 : 0.08) : blankTabHovered ? FStyle.fg(scheme).opacity(0.04) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            PanelTabCloseButton(title: "New tab", visible: blankTabHovered || blankTabActive) { panelTabs.closeBlankTab() }.padding(.trailing, 6)
        }
        .contextMenu { Button("Close") { panelTabs.closeBlankTab() } }
        .accessibilityLabel("New tab")
        .accessibilityIdentifier("fd.panel.tab.new")
        }
    }

    // ── Carte Environnement flottante (signature) ──

    /// Ligne de la carte environnement : bouton 32 pt, marge 10, icône 18, texte 13/500 à 80 %.
    private func envRow<Icon: View, Trailing: View>(
        _ title: String,
        detail: String? = nil,
        @ViewBuilder icon: () -> Icon,
        @ViewBuilder trailing: () -> Trailing,
        action: @escaping () -> Void = {}
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon().frame(width: 18, height: 18)
                HStack(spacing: 6) {
                    Text(title).foregroundStyle(FStyle.controlFg(scheme)).lineLimit(2)
                    if let detail { Text(detail).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1) }
                }
                .textFont(13, weight: .medium)
                Spacer(minLength: 6)
                trailing()
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(FRowButtonStyle())
    }

    private func envIcon(_ name: FIconName, size: CGFloat = 16) -> some View {
        FIcon(name: name, size: size, color: FStyle.fgMuted(scheme))
    }

    private var environmentCard: some View {
        let order = ThreadDetailsLayout.order(tdOrder).filter { envBlockShown($0) }
        var sections: [[ThreadDetailsBlock]] = []
        for b in order {
            if let last = sections.last?.last, let g = b.group, last.group == g { sections[sections.count - 1].append(b) } else { sections.append([b]) }
        }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sections.enumerated()), id: \.offset) { i, sec in
                if i > 0 { Rectangle().fill(scheme == .dark ? FStyle.cardDivider : FStyle.divider(scheme)).frame(height: 1) }
                VStack(spacing: 0) {
                    ForEach(sec) { b in
                        envBlock(b)
                            .overlay(alignment: .topLeading) {
                                ThreadDetailsMoveHandle(block: b, orderCSV: $tdOrder, visible: envModel.hovered == b).offset(x: -9)
                            }
                            .onHover { if $0 { envModel.hovered = b } else if envModel.hovered == b { envModel.hovered = nil } }
                            .onDrop(of: [.text], delegate: ThreadDetailsDropDelegate(target: b, orderCSV: $tdOrder))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 10)
            }
            if sections.isEmpty {
                Text("Right-click to choose what to show").textFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(maxWidth: .infinity).padding(12)
            }
        }
        .frame(width: 278)
        .padding(1)
        .background(scheme == .dark ? FStyle.surfaceDark : FStyle.hex(0xFFFFFF))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(FStyle.hairline(scheme), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu { ThreadDetailsChooseMenu(itemsCSV: $tdItems, orderCSV: $tdOrder) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chat details")
        .task(id: store.selectedThreadId) {
            if ProcessInfo.processInfo.environment["FONDATION_ENV_NO_SCAN"] != "1" {
                envModel.servers = await LocalServerScanner.scan(daemonPort: store.baseURL.port, configuredURLs: projectScripts.compactMap(\.previewURL))
            }
            if store.schedules.isEmpty { await store.refreshAdminData() }
            if store.pullRequests.isEmpty, let pid = store.activeProject?.id { await store.refreshPullRequestsAndIssues(projectId: pid) }
        }
    }

    private func envItem(_ i: ThreadDetailsItem) -> Bool { ThreadDetailsLayout.isVisible(i, csv: tdItems) }

    private var envLinkedPR: PullRequestSummary? {
        let branch = store.gitStatus?.branch ?? store.selectedThread?.branch
        return store.pullRequests.first { $0.headRef == branch && !envModel.stoppedWatching.contains($0.number) }
    }

    private var envLinkedIssues: [IssueSummary] {
        guard let tid = store.selectedThreadId else { return [] }
        let nums = ThreadLinkedIssues.numbers(tid)
        return store.issues.filter { nums.contains($0.number) }
    }

    private var envAutomations: [ScheduledTask] {
        guard let pid = store.activeProject?.id else { return [] }
        return store.schedules.filter { $0.projectId == pid && ($0.lastThreadId == nil || $0.lastThreadId == store.selectedThreadId) }
    }

    private var envParentThread: ThreadSummary? {
        guard let p = store.selectedThread?.parentThreadId else { return nil }
        return (store.shell?.activeThreads ?? []).first { $0.id == p } ?? store.settledThreads.first { $0.id == p }
    }

    private var envTodos: [TodoEntryDTO] {
        store.currentPage?.items.last { $0.kind.type == "todo_list" }?.kind.items ?? []
    }

    /// Un bloc n'occupe la carte que s'il est coché et a quelque chose à montrer.
    private func envBlockShown(_ b: ThreadDetailsBlock) -> Bool {
        switch b {
        case .environment: return envItem(.environment)
        case .openIn: return envItem(.openIn)
        case .scripts: return envItem(.scripts)
        case .branch: return envItem(.branch)
        case .git: return envItem(.gitActions) || envItem(.changes)
        case .repositories: return store.selectedThreadId.map { !ThreadRepositories.list($0).isEmpty } ?? false || ProcessInfo.processInfo.environment["FONDATION_ENV_REPOS"] == "1"
        case .servers: return envItem(.servers) && !envModel.servers.isEmpty
        case .automations: return envItem(.automations) && !envAutomations.isEmpty
        case .relationships:
            return (envItem(.lineage) && (envParentThread != nil || childThreads.contains { $0.isSideChat != true }))
                || (envItem(.sideChats) && childThreads.contains { $0.isSideChat == true })
        case .tasks: return envItem(.tasks)
        case .usage: return envItem(.usage)
        case .context: return envItem(.context)
        case .machineLoad: return envItem(.machineLoad)
        }
    }

    @ViewBuilder
    private func envBlock(_ b: ThreadDetailsBlock) -> some View {
        let pid = store.activeProject?.id
        let thread = store.selectedThread
        let dirty = (store.gitStatus?.dirtyFiles ?? 0) > 0
        let ahead = (store.gitStatus?.ahead ?? 0) > 0
        let hasRemote = store.gitRefs.contains { $0.isRemote }
        let branch = store.gitStatus?.branch ?? thread?.branch ?? "main"
        let machine = MacHostName.current ?? store.shell?.environment.name ?? "Mac"
        switch b {
        case .environment:
            HStack(spacing: 0) {
                envRow(machine) {
                    envIcon(.laptop, size: 18)
                } trailing: {
                    envIcon(.folder)
                } action: {
                    if let p = store.activeProject { NSWorkspace.shared.open(URL(fileURLWithPath: p.rootPath)) }
                }
                .accessibilityLabel("Run context: \(machine), \(thread?.worktreePath != nil ? "Worktree" : (store.selectedThreadId == nil && useWorktree ? "New worktree" : "Current checkout"))")
                .contextMenu { EnvCardPathMenu(path: thread?.worktreePath ?? store.activeProject?.rootPath) }
                EnvRunOnMenu(machine: machine, peers: store.peers.map(\.name), isDraft: store.selectedThreadId == nil,
                             useWorktree: $useWorktree, worktreePath: thread?.worktreePath,
                             previous: store.selectedThreadId == nil ? store.previousWorktree(projectId: store.activeProject?.id) : nil,
                             onAddMachine: { addToMachine = true })
            }
        case .openIn:
            HStack(spacing: 0) {
                envRow("Open in VS Code") {
                    VSCodeLogo().frame(width: 16, height: 16)
                } trailing: {
                    EmptyView()
                } action: {
                    if let pid { Task { await store.openInEditor(projectId: pid) } }
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(EnvSSHRoute.remoteName(store) != nil)
                .help(EnvSSHRoute.remoteName(store).map { EnvSSHRoute.hint($0) } ?? "Open in VS Code")
                PopoverFlagHost(flags: popovers, flag: \.editor) { showEditorMenu in
                Button { showEditorMenu.wrappedValue.toggle() } label: {
                    envIcon(.chevronDown).frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(FRowButtonStyle())
                .help("Choose editor")
                .accessibilityLabel("Choose editor")
                .fPopover(isPresented: showEditorMenu, id: "editor", placement: .belowTrailing) {
                    FMenuList(width: 262) {
                        if let remote = EnvSSHRoute.remoteName(store) { EnvSSHRouteHintRow(environment: remote) } else {
                        FMenuListRow(title: "VS Code", shortcut: "⌘O") { VSCodeLogo() } action: {
                            popovers.editor = false
                            if let pid { Task { await store.openInEditor(projectId: pid) } }
                        }
                        FMenuListRow(title: "Finder") { FinderLogo() } action: {
                            popovers.editor = false
                            if let p = store.activeProject { NSWorkspace.shared.open(URL(fileURLWithPath: p.rootPath)) }
                        }
                        FMenuListRow(title: "Terminal") { envIcon(.terminal) } action: {
                            popovers.editor = false
                            if let p = store.activeProject { openInTerminalApp(p.rootPath) }
                        }
                        }
                    }
                }
                }
            }
        case .scripts:
            let scripts = projectScripts
            if let primary = scripts.first {
                HStack(spacing: 0) {
                    envRow(primary.name) {
                        envIcon(.terminal)
                    } trailing: {
                        if let k = primary.keybinding { Text(k).textFont(12, weight: .medium).foregroundStyle(FStyle.fgMuted(scheme)) }
                    } action: { runScript(primary) }
                    .accessibilityLabel("Run \(primary.name)")
                    .contextMenu {
                        Button("Edit \(primary.name)") { envModel.editingScript = primary }
                        Button("Delete action", role: .destructive) {
                            if let pid { ProjectScriptStore(projectId: pid).remove(id: primary.id); scriptsRevision += 1 }
                        }
                    }
                    EnvScriptActionsMenu(scripts: scripts,
                                         importable: EnvScriptActionsMenu.importable(root: store.activeProject?.rootPath, existing: scripts),
                                         onRun: { runScript($0) },
                                         onEdit: { envModel.editingScript = $0 },
                                         onAdd: { showAddScript = true },
                                         onImport: { s in if let pid { ProjectScriptStore(projectId: pid).upsert(s); scriptsRevision += 1 } })
                }
            } else {
                envRow("Add project script") { envIcon(.plus, size: 14) } trailing: { EmptyView() } action: { showAddScript = true }
            }
        case .branch:
            VStack(spacing: 0) {
                PopoverFlagHost(flags: popovers, flag: \.envBranch) { open in
                    envRow(branch) {
                        envIcon(.branch)
                    } trailing: {
                        envIcon(.chevronDown)
                    } action: {
                        open.wrappedValue.toggle()
                    }
                    .fPopover(isPresented: open, id: "envBranch", placement: .belowTrailing) { branchPicker }
                }
                if let pr = envLinkedPR {
                    EnvPullRequestRow(pr: pr,
                                      onOpen: { ActivityRoute.open(.pullRequest, pr.number); page = .pullRequests },
                                      onFix: { Task { await store.sendTurn(text: "Fix the review feedback on pull request #\(pr.number) (\(pr.url)).") } },
                                      onMerge: { head in if let pid { Task { if let e = await store.mergePullRequest(projectId: pid, number: pr.number, expectedHeadSha: head) { ToastCenter.shared.show(.error, "Couldn't complete the merge action", description: e) } } } },
                                      loadHead: { guard let pid else { return nil }; let d: PullRequestFullDetail? = try? await store.fetchPullRequestDetail(projectId: pid, number: pr.number); return d?.headOid },
                                      onReady: { if let u = URL(string: pr.url) { NSWorkspace.shared.open(u) } },
                                      onStopWatching: { envModel.stoppedWatching.insert(pr.number) })
                }
                EnvIssueRows(issues: envLinkedIssues) { i in ActivityRoute.open(.issue, i.number); page = .issues }
            }
        case .git:
            VStack(spacing: 0) {
                if envItem(.gitActions) {
                    EnvGitActions(store: store)
                }
                if envItem(.changes) {
                    envRow("Changes", detail: dirty || !hasRemote ? "Uncommitted" : "vs origin/\(branch)") {
                        envIcon(.fileDiff)
                    } trailing: {
                        HStack(spacing: 7) {
                            Text("+\(thread?.diffAdded ?? 0)")
                            Text("-\(thread?.diffRemoved ?? 0)")
                        }
                        .textFont(12, design: .monospaced)
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .padding(.trailing, 3)
                    } action: { envCardPeek = envCardShown; open(.diff) } // the card stays, over the panel
                    .accessibilityLabel("Changes: open Diff")
                    .accessibilityIdentifier("fd.diff.open")
                }
            }
        case .repositories:
            EnvRepositoriesBlock(threadId: store.selectedThreadId ?? "draft",
                                 primary: store.activeProject.map { ($0.name, branch) },
                                 revision: Bindable(envModel).reposRevision)
        case .servers:
            EnvServersBlock(servers: envModel.servers) { s in
                setenv("FONDATION_BROWSER_URL", s.url, 1)
                envCardPeek = envCardShown; open(.browser)
            }
        case .automations:
            EnvAutomationsBlock(tasks: envAutomations,
                                onRunNow: { t in Task { await store.runScheduleNow(t.id) } },
                                onToggle: { t in Task { await store.setScheduleEnabled(t, enabled: !t.enabled) } },
                                onManage: { openSettings(.scheduled) })
        case .relationships:
            EnvLineageBlock(parent: envParentThread, children: childThreads,
                            showLineage: envItem(.lineage), showSideChats: envItem(.sideChats),
                            onOpen: { open($0) },
                            onStop: { c in Task { await store.cancelRun(threadId: c.id) } })
        case .tasks:
            EnvAgentTasksBlock(entries: envTodos)
        case .usage:
            EnvUsageLimitsBlock(providerId: store.selectedThread?.providerInstanceId ?? "claude-default") { page = .usage }
        case .context:
            EnvUsageBlock(title: "Context window", detail: store.selectedThread?.modelId ?? "No model", fill: nil) { page = .usage }
        case .machineLoad:
            EnvMachineLoadBlock()
        }
    }

    // ── Shell : palette ⌘K, raccourcis, dialogues globaux (Palette.swift, ShellCommands.swift, ShellViews.swift) ──

    /// Ouvre la modale Settings, éventuellement sur une page.
    private func openSettings(_ p: SettingsPage? = nil) {
        if let p { setenv("FONDATION_SETTINGS_PAGE", p.slug, 1) } else { unsetenv("FONDATION_SETTINGS_PAGE") }
        showSettings = true
    }

    /// Raccourci effectif d'une commande, en glyphes ("⌘N"), vide si aucun.
    private func shortcutGlyph(_ command: String) -> String {
        guard let kb = KeybindingCatalog.load().first(where: { KeybindingCatalog.baseCommand($0.command) == command }), !kb.shortcut.isEmpty else { return "" }
        return KeybindingCatalog.glyphs(kb.shortcut)
    }

    private var currentAppearance: String { store.settings?.theme ?? "system" }
    private func setAppearance(_ v: String) { store.serverBinding(\.theme, fallback: "system").wrappedValue = v }

    /// Sous-menus de la palette ouvrables directement (⌘⌥A "Theme: Select").
    private func paletteSubmenu(_ id: String) -> (title: String, sections: () -> [PaletteSection])? {
        switch id {
        case "theme": return (title: "Change theme", sections: { themeSections })
        case "appearance": return (title: "Change appearance", sections: { appearanceSections })
        case "newin": return (title: "New chat in...", sections: { newThreadInSections })
        default: return nil
        }
    }

    private var themeSections: [PaletteSection] {
        let current = UserDefaults.standard.string(forKey: Pref.themeName) ?? AccentStore.fallbackID
        return [PaletteSection(label: "Themes", items: ThemePreset.all.map { th in
            PaletteEntry(id: "theme:" + th.id, title: th.name, icon: .star, badge: th.id == AccentPalette.canonicalID(current) ? "Current" : nil,
                         kind: .action { UserDefaults.standard.set(th.id, forKey: Pref.themeName) })
        })]
    }

    private var appearanceSections: [PaletteSection] {
        let cur = currentAppearance
        let modes: [(String, String)] = [("light", "Light"), ("dark", "Dark"), ("system", "System")]
        return [PaletteSection(label: "Appearance", items: modes.map { m in
            PaletteEntry(id: "appearance:" + m.0, title: m.1, icon: .zap, badge: cur == m.0 ? "Current" : nil, kind: .action { setAppearance(m.0) })
        })]
    }

    private var newThreadInSections: [PaletteSection] {
        [PaletteSection(label: "Projects", items: sidebarProjects.map { p in
            PaletteEntry(id: "newin:" + p.id, title: p.name, description: "Local · " + p.rootPath, icon: .folder, project: (p.id, p.name),
                         kind: .action { startDraft(projectId: p.id) })
        })]
    }

    /// Racine de la palette : Actions, Projects, Threads, puis Settings et Directories selon la requête.
    private func paletteSections(_ q: String) -> [PaletteSection] {
        let query = q.trimmingCharacters(in: .whitespaces)
        if query.hasPrefix("/") || query.hasPrefix("~") {
            let (base, dirs) = PaletteDirectories.list(query)
            return [PaletteSection(label: "Directories", items: dirs.map { name in
                let path = (base as NSString).appendingPathComponent(name)
                return PaletteEntry(id: "dir:" + path, title: name, description: path, icon: .folder,
                                    kind: .action { Task { await store.createProject(name: name, rootPath: path) } })
            })]
        }
        // [menus] Design review NAV-4: Suggested, Create, Go to, Bots, View (PaletteGroups.swift), then Projects and Chats.
        let ctx = PaletteGroupsContext(
            draftProject: draftProject.map { ($0.id, $0.name) },
            activeProject: store.activeProject.map { ($0.id, $0.name, sb.isProjectPinned($0.id)) },
            hasThread: store.selectedThread != nil, workflows: UserDefaults.standard.bool(forKey: "pref.labs.workflows"),
            glyph: { shortcutGlyph($0) }, newChatIn: { startDraft(projectId: $0) }, newChatInSections: { newThreadInSections },
            newChatWithoutProject: { startDraftWithoutProject() }, newBot: { BotsRouter.shared.request(.newBot, openWindow: openWindow) },
            newProject: { addSource = .newProject; showAddProject = true }, addProject: { addSource = nil; showAddProject = true },
            triage: { startDraft(); cx.triage = true }, find: { showFind = true },
            goToFile: { pickerFromPalette = true; showFilePicker = true }, searchContents: { pickerFromPalette = true; showProjectSearch = true },
            open: { page = $0 }, settings: { openSettings($0) }, mcp: { showUseInAnotherApp = true },
            themes: { themeSections }, appearances: { appearanceSections }, toggleProjectPin: { sb.toggleProjectPin($0) }, openBot: { openBot($0) })
        var out = PaletteGroups.sections(ctx, store: store, query: query)
        let projects = sidebarProjects.map { p in
            PaletteEntry(id: "project:" + p.id, title: p.name, description: (p.id == draftProject?.id ? "Current · " : "") + "Local · " + p.rootPath,
                         icon: .folder, project: (p.id, p.name), terms: [p.rootPath], kind: .action { startDraft(projectId: p.id) })
        }.filter { $0.matches(query) }
        if !projects.isEmpty { out.append(PaletteSection(label: "Projects", items: query.isEmpty ? Array(projects.prefix(5)) : projects)) }
        let names = Dictionary((store.shell?.projects ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let full = Set(store.searchResults.map(\.threadId))
        let threads = visibleThreads.sorted { $0.updatedAtMs > $1.updatedAtMs }
            .filter { query.isEmpty || PaletteEntry(id: $0.id, title: $0.title, kind: .action {}).matches(query) || full.contains($0.id) }
            .prefix(query.isEmpty ? 6 : 30)
            .map { th in
                PaletteEntry(id: "thread:" + th.id, title: th.title, icon: .messages, badge: names[th.projectId], terms: full.contains(th.id) ? [query] : [],
                             kind: .action { open(th) })
            }
        if !threads.isEmpty { out.append(PaletteSection(label: query.isEmpty ? "Recent Chats" : "Chats", items: Array(threads))) }
        // Les fils archivés restent trouvables, avec le badge « Archived ».
        if !query.isEmpty {
            let archived = store.archivedThreads
                .filter { PaletteEntry(id: $0.id, title: $0.title, kind: .action {}).matches(query) || full.contains($0.id) }
                .prefix(20)
                .map { th in
                    PaletteEntry(id: "archived:" + th.id, title: th.title, description: names[th.projectId], icon: .messages, badge: "Archived",
                                 terms: [query], kind: .action { open(th) })
                }
            if !archived.isEmpty { out.append(PaletteSection(label: "Archived Chats", items: Array(archived))) }
        }
        if !query.isEmpty {
            let settings = PaletteSettingsIndex.entries.map { e in
                PaletteEntry(id: "settings:" + e.page.slug + ":" + e.title, title: e.title, description: "Settings · " + e.page.navTitle, icon: .settings, terms: [e.page.rawValue],
                             kind: .action { openSettings(e.page) })
            }.filter { $0.matches(query) }
            if !settings.isEmpty { out.append(PaletteSection(label: "Settings", items: Array(settings.prefix(8)))) }
        }
        return out
    }

    /// Dialogues du shell : file picker, recherche projet, déplacement, autre machine, toasts, maintien ⌘Q.
    @ViewBuilder
    private var shellOverlays: some View {
        if showFilePicker || showProjectSearch {
            ZStack(alignment: .top) {
                Color.black.opacity(0.64).ignoresSafeArea()
                    .onTapGesture { showFilePicker = false; showProjectSearch = false; pickerFromPalette = false }
                GeometryReader { geo in
                    Group {
                        if showFilePicker {
                            FilePickerView(store: store, projectId: store.activeProject?.id ?? draftProject?.id, canGoBack: pickerFromPalette,
                                           onOpen: { path in openProjectFile(path) },
                                           onBack: { showFilePicker = false; pickerFromPalette = false; showSearchSheet = true },
                                           onClose: { showFilePicker = false; pickerFromPalette = false })
                        } else {
                            ProjectSearchView(base: store.baseURL, projectId: store.activeProject?.id ?? draftProject?.id, canGoBack: pickerFromPalette,
                                              onOpen: { path, _ in openProjectFile(path) },
                                              onBack: { showProjectSearch = false; pickerFromPalette = false; showSearchSheet = true },
                                              onClose: { showProjectSearch = false; pickerFromPalette = false })
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, (geo.size.height * 0.25).rounded())
                }
            }
            .ignoresSafeArea()
        }
        if let t = moveThread {
            MoveThreadDialog(thread: t, projects: sidebarProjects.filter { $0.id != t.projectId },
                             onMove: { pid in moveThread = nil; moveThreadToProject(t, pid) },
                             onChooseFolder: {
                                 // La palette s'ouvre en "Choose a workspace folder", validée par "Use folder".
                                 useFolderAction = { path in
                                     Task {
                                         await store.createProject(name: (path as NSString).lastPathComponent, rootPath: path)
                                         if let p = store.shell?.projects.first(where: { $0.rootPath == path }) { moveThreadToProject(t, p.id) }
                                     }
                                 }
                                 moveThread = nil; addSource = .localFolder; showAddProject = true
                             },
                             onContinueWithout: { moveThread = nil },
                             onCheckAgain: { Task { await store.refreshShell() } },
                             onClose: { moveThread = nil })
        }
        if addToMachine, let p = store.activeProject {
            AddProjectToMachineDialog(project: p, sourceLabel: Host.current().localizedName ?? "This machine", sourceBase: store.baseURL,
                                      machines: store.peers.filter { $0.status != "offline" },
                                      onClose: { addToMachine = false },
                                      onCloned: { peer, added in
                                          addToMachine = false
                                          ToastCenter.shared.show(.success, "Cloned to \(peer.name)", description: added.rootPath)
                                      })
        }
        if let t = continueThread {
            ContinueElsewhereDialog(thread: t, machines: store.peers,
                                    onMove: { peer, _ in
                                        continueThread = nil
                                        ToastCenter.shared.show(.warning, "Could not move chat", description: "\(peer.name) cannot receive chats from this machine yet.")
                                    },
                                    onLinkMachine: { continueThread = nil; openSettings(.devices) },
                                    onClose: { continueThread = nil })
        }
        FirstRunGate(store: store)
        ToastHost()
        NoticeSurfaceHost() // [notices] bannière en haut et panneau Notifications sous la cloche
        QuitHoldOverlay()
    }

    private func openProjectFile(_ path: String) {
        guard let pid = store.activeProject?.id ?? draftProject?.id else { return }
        open(.files)
        Task { await store.readFile(projectId: pid, path: path) }
    }

    /// Route shell du daemon (`crates/fondation-remote/src/shell.rs`).
    private func shellPost(_ path: String, _ body: [String: Any] = [:]) async -> (ok: Bool, message: String?) {
        var req = URLRequest(url: store.baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req), let http = resp as? HTTPURLResponse else { return (false, "The server did not answer.") }
        let ok = (200..<300).contains(http.statusCode)
        return (ok, ok ? nil : String(data: data, encoding: .utf8))
    }

    private func moveThreadToProject(_ t: ThreadSummary, _ projectId: String) {
        let name = store.shell?.projects.first { $0.id == projectId }?.name ?? "project"
        Task {
            let r = await shellPost("api/shell/threads/\(t.id)/move", ["project_id": projectId])
            await store.refreshShell()
            if r.ok { ToastCenter.shared.show(.success, "Moved to \(name)") }
            else { ToastCenter.shared.show(.error, "Could not move chat", description: r.message) }
        }
    }

    private func turnIntoProject(_ t: ThreadSummary) {
        Task {
            let r = await shellPost("api/shell/threads/\(t.id)/turn-into-project")
            await store.refreshShell()
            if r.ok { ToastCenter.shared.show(.success, "Turned into project") }
            else { ToastCenter.shared.show(.error, "Could not turn chat into project", description: r.message) }
        }
    }

    /// Dépôt de dossiers sur la sidebar : chacun devient un projet.
    private func addDroppedFolders(_ providers: [NSItemProvider]) -> Bool {
        var any = false
        for p in providers where p.hasItemConformingToTypeIdentifier("public.file-url") {
            any = true
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                var dir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) else { return }
                // Un fichier (pas un dossier) ne devient pas un projet ; dire où le lâcher.
                guard dir.boolValue else { Task { @MainActor in SidebarFileDrop.toastFilesNotProjects() }; return }
                Task { @MainActor in await store.createProject(name: url.lastPathComponent, rootPath: url.path) }
            }
        }
        return any
    }

    /// Poignée de redimensionnement de la sidebar : 200 à 420 pt, double-clic = largeur par défaut.
    private var sidebarResizeHandle: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { v in
                    if sidebarDragStart == nil { sidebarDragStart = Double(sidebarWidth) }
                    sidebarWidthPref = min(420, max(200, (sidebarDragStart ?? 255) + Double(v.translation.width)))
                }
                .onEnded { _ in sidebarDragStart = nil })
            .onTapGesture(count: 2) { sidebarWidthPref = 255 }
            .accessibilityElement()
            .accessibilityLabel("Resize sidebar")
            .accessibilityValue("\(Int(sidebarWidth))")
            .accessibilityAdjustableAction { dir in
                sidebarWidthPref = min(420, max(200, sidebarWidthPref + (dir == .increment ? 20 : -20)))
            }
    }

    /// Contexte des clauses `when` à partir du premier répondeur.
    private func shellKeyContext() -> ShellKeyContext {
        let r = NSApp.keyWindow?.firstResponder
        let cls = r.map { String(describing: type(of: $0)) } ?? ""
        let terminal = cls.localizedCaseInsensitiveContains("terminal") || (TerminalFocus.active && showRightPanel && rightSurface == .terminal)
        // La page, ou un champ du navigateur d'aperçu (adresse, recherche dans la page).
        let browserField = ((r as? NSTextView)?.delegate as? NSTextField)?.placeholderString.map { ["Search or enter URL", "Find on page"].contains($0) } ?? false
        let preview = cls.contains("WK") || cls.localizedCaseInsensitiveContains("webview") || (browserField && showRightPanel && rightSurface == .browser)
        let editable = (r as? NSTextView)?.isEditable == true || r is NSTextField
        return ShellKeyContext(flags: [
            "terminalFocus": terminal, "previewFocus": preview, "editableFocus": editable && !terminal,
            "composerFocus": editable && !terminal, "rightPanelOpen": showRightPanel, "usagePageOpen": page == .usage,
            "draftThreadRoute": store.selectedThreadId == nil,
            "turnRunning": store.selectedThread?.runState.isWorking ?? false,
            "composerEmpty": promptText.isEmpty,
            "modelPickerOpen": ModelPickerJump.shared.isOpen,
        ])
    }

    private func installShellKeys() {
        if promptText.isEmpty, pendingAttachments.isEmpty { loadDraft(draftKey) } else { shownDraftKey = draftKey } // what was typed before the app quit (#16)
        keyRouter.handle = { cmd in shellCommand(cmd) }
        keyRouter.context = { shellKeyContext() }
        // Les dialogues plein écran (Settings, Add project, palette, file picker) gèrent leur clavier eux-mêmes.
        keyRouter.suspended = { showSettings || showAddProject || showWelcome }
        keyRouter.scripts = { projectScripts }
        keyRouter.install(); ModelPickerJump.shared.onOpen = { [store] in Task { await store.refreshProviders() } }
        SlowRequestWatch.shared.start(base: { [store] in store.baseURL })
        ShellRightClick.shared.install()
        QuitShortcutGuard.shared.install()
        Task { await ProviderUpdateToasts.run(store: store) }
        MacDictationTakes.shared.attach(store, stash: stash) { insertTake($0, in: $1) }
    }

    private func shellThreadChanged(from old: String?, to new: String?) {
        // Chaque thread garde son texte et ses pièces jointes non envoyés.
        if old != new {
            if cx.heldFlags != nil { cx.leaveHeld() } // a message that still waits goes on without the composer (#25)
            keepDraft(composerKey(old))
            loadDraft(composerKey(new))
        }
        if let new, let b = store.shell?.activeThreads.first(where: { $0.id == new })?.branch, banners.threadBranch[new] == nil {
            banners.threadBranch[new] = b
        }
        headerRenaming = false
    }

    var draftKey: String { store.selectedThreadId ?? ComposerDraftStore.newThreadKey }
    var composerKey: String { composerKey(store.selectedThreadId) }
    /// What the field of this chat holds: its draft, or the queued message edited in it (#16).
    private func composerKey(_ chat: String?) -> String {
        ComposerDraftStore.composerKey(chat: chat ?? ComposerDraftStore.newThreadKey, editing: queued.editing.map { ($0.threadId, $0.id) })
    }
    /// What the composer holds, with the files on their way to its draft (MacAttachmentTray.swift, #25).
    private var composerField: ComposerField { .init(cx: cx, text: promptBinding, attachments: $pendingAttachments, shown: shownDraftKey ?? composerKey, chat: draftKey, projectId: draftProjectId) }
    /// Nil: a chat takes the place of another, the field still holds the text of the last one (#25).
    private func fieldShows(_ key: String) -> Bool? { ComposerDraftStore.shows(key, open: composerKey, field: shownDraftKey) }

    /// Texte d'un brouillon : dans le composer si son chat est ouvert, sinon dans le brouillon gardé (jamais dans le chat ouvert entre-temps).
    func editDraft(_ key: String, _ change: (String) -> String) {
        if key == shownDraftKey ?? composerKey { promptText = change(promptText); return }
        ComposerDraftStore.shared.edit(key, projectId: key == ComposerDraftStore.newThreadKey ? draftProjectId : nil, change)
    }

    /// The text and files not sent, kept on this Mac as they change (#16). Not while the person speaks: the
    /// words still move, and the audio is in the journal.
    func keepDraft(_ of: String? = nil) {
        let key = of ?? composerKey
        guard key == shownDraftKey, of != nil || dictationKey != key || !(dictation.isRecording || dictation.isBusy) else { return }
        ComposerDraftStore.shared.save(key, .init(text: promptText, attachments: pendingAttachments,
                                                  projectId: key == ComposerDraftStore.newThreadKey ? draftProjectId : nil))
    }

    func loadDraft(_ key: String) {
        shownDraftKey = key
        let edited = queued.editing.flatMap { ComposerDraftStore.editKey($0.id) == key ? ComposerDraftStore.Draft(text: ComposerDraftStore.shared.editText($0.id, original: $0.text), attachments: $0.attachments) : nil }
        let d = ComposerDraftStore.shared.draft(key) ?? edited
        promptText = d?.text ?? ""
        pendingAttachments = [AssetRef]().addingFiles(d?.attachments ?? [])
        if key == ComposerDraftStore.newThreadKey, let p = d?.projectId { draftProjectId = p }
    }

    /// "Edit" on a queued message: the draft of the chat is kept first, the edit takes the field.
    private func showQueuedEdit() {
        if cx.heldFlags != nil { cx.leaveHeld() }; if let shownDraftKey { keepDraft(shownDraftKey) }
        loadDraft(composerKey)
    }

    private func discardDraft() {
        ComposerDraftStore.shared.save(ComposerDraftStore.newThreadKey, .init(text: ""))
        DictationDraftTakes.shared.confirm(ComposerDraftStore.newThreadKey)
        withAnimation(FMotion.spring) { AttachmentUploads.shared.queue.removeAll(of: ComposerDraftStore.newThreadKey) }
        if store.selectedThreadId == nil { composerField.fill("") }
    }

    /// Ordre de navigation Thread: Previous / Next / Jump (ordre affiché de la sidebar).
    private var navigationOrder: [ThreadSummary] {
        [mainChat].compactMap { $0 } + pinnedThreads + groupedActive.flatMap(\.threads) + (showWorkingDrawer ? workingThreads : [])
    }

    private func stepThread(_ d: Int) {
        let list = navigationOrder
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == store.selectedThreadId }.map { ($0 + d + list.count) % list.count } ?? (d > 0 ? 0 : list.count - 1)
        open(list[i])
    }

    /// Commandes (ids du catalogue Keybindings). Retourne false si la commande appartient à une autre vue.
    @discardableResult
    private func shellCommand(_ cmd: String) -> Bool {
        let t = store.selectedThread
        if cmd.hasPrefix("modelPicker.jump."), let n = Int(cmd.dropFirst("modelPicker.jump.".count)) {
            return ModelPickerJump.shared.jump(n)
        }
        if cmd.hasPrefix("thread.jump."), let n = Int(cmd.dropFirst("thread.jump.".count)) {
            let list = navigationOrder
            guard list.indices.contains(n - 1) else { return false }
            open(list[n - 1]); return true
        }
        if cmd.hasPrefix("script."), cmd.hasSuffix(".run") {
            let id = cmd.dropFirst("script.".count).dropLast(".run".count)
            guard let s = projectScripts.first(where: { $0.id.uuidString == id }) else { return false }
            runScript(s); return true
        }
        if let t, MainChatCenter.shared.owns(t), ["thread.pin", "thread.settle", "thread.archive"].contains(cmd) { return false } // #28
        switch cmd {
        case "commandPalette.toggle":
            if showFilePicker || showProjectSearch { showFilePicker = false; showProjectSearch = false }
            paletteStart = nil; showSearchSheet.toggle()
        case "filePicker.toggle": showSearchSheet = false; showProjectSearch = false; pickerFromPalette = false; showFilePicker.toggle()
        case "projectSearch.toggle": showSearchSheet = false; showFilePicker = false; pickerFromPalette = false; showProjectSearch.toggle()
        case "navigation.back": if page != nil { page = nil } else { goBack() }
        case "navigation.forward": goForward()
        case "thread.previous": stepThread(-1)
        case "thread.next": stepThread(1)
        case "chat.new": startDraft(projectId: store.activeProject?.id)
        case "chat.newLocal": useWorktree = false; startDraft(projectId: store.activeProject?.id)
        case "chat.newWithoutProject": startDraftWithoutProject()
        case "pullRequest.copyNumber": if let pr = envLinkedPR { _ = shellCopy("#\(pr.number)", what: "PR number") }
        case "editor.openFavorite": guard let pid = store.activeProject?.id else { return false }; Task { await store.openInEditor(projectId: pid) }
        // File des messages : ⇧⌘↵ / ⌃↵ envoie le premier, ⌥↑ édite le dernier.
        case "thread.steerQueuedMessage": if MacFollowUpMode.sendsTyped(promptText, sendShortcut: sendShortcut) { submitPrompt(); return true }
            guard let first = queued.messages(for: store.selectedThreadId).first else { return false }
            let working = store.selectedThread?.runState.isWorking ?? false
            Task { await queued.sendNow(first.id, store: store, isWorking: working) }
        case "thread.editQueuedMessage":
            guard promptText.isEmpty, let last = queued.messages(for: store.selectedThreadId).last, let e = queued.beginEdit(last.id) else { return false }
            _ = e; showQueuedEdit()
        case "sidebar.toggle": showSidebar.toggle()
        case "rightPanel.toggle": setRightPanel(!showRightPanel)
        case "rightPanel.toggleMaximized":
            if !showRightPanel { showRightPanel = true }
            rightMaximized.toggle()
        case "rightPanel.close":
            // Onglet actif, onglet vierge, puis le panneau vide lui-même (PanelTabsModel.performClose).
            return closeActivePanelTab()
        case "rightPanel.new":
            guard showRightPanel else { return false }
            openBlankTab()
        case "threadPanel.toggle": toggleThreadDetails()
        case "terminal.toggle": toggleTerminal()
        case "terminal.open": open(.terminal)
        case "terminal.new": NotificationCenter.default.post(name: .fondationTerminalNew, object: nil)
        case "terminal.split", "terminal.splitVertical", "terminal.close", "terminal.next", "terminal.previous": guard TerminalFocus.active else { return false }; NotificationCenter.default.post(name: TerminalShortcuts.name(cmd), object: nil)
        case "diff.toggle": if showRightPanel && rightSurface == .diff { setRightPanel(false) } else { open(.diff) }
        case "preview.toggle": if showRightPanel && rightSurface == .browser { setRightPanel(false) } else { open(.browser) }
        case "preview.refresh", "preview.focusUrl", "preview.zoomIn", "preview.zoomOut", "preview.resetZoom", "preview.find":
            guard showRightPanel, rightSurface == .browser else { return false }
            NotificationCenter.default.post(name: .fondationPreviewCommand, object: cmd)
        case "view.reopenClosed": reopenClosedTab()
        case "usage.open": page = page == .usage ? nil : .usage
        case "chat.find": guard t != nil else { return false }; showFind = true
        case "thread.pin": guard let t else { return false }; setPinned([t.id], t.pinned != true)
        case "thread.settle": guard let t, !isBotHomeThread(t.id) else { return false }; settle([t.id])
        case "thread.archive": guard let t, t.isSideChat != true, !isBotHomeThread(t.id) else { return false }; archive([t.id])
        case "thread.copyReference":
            guard let t else { return false }
            if shellCopy("[\(t.title)](fondation://thread/\(t.id))", what: "chat reference") { ToastCenter.shared.show(.success, "Copied chat reference") }
        case "thread.undo":
            guard sb.undo != nil else { return false }
            runUndo()
        case "theme.select": paletteStart = "theme"; showSearchSheet = true
        case "appearance.cycle":
            let order = ["light", "dark", "system"]
            let i = order.firstIndex(of: currentAppearance) ?? 2
            let next = order[(i + 1) % order.count]
            setAppearance(next)
            // Toast « Appearance: System / Light / Dark » (1,5 s) après chaque cycle.
            ToastCenter.shared.show(.info, ["light": "Appearance: Light", "dark": "Appearance: Dark"][next] ?? "Appearance: System")
        case "themeEditor.toggle": openSettings(.appearance)
        // Composer.
        case "composer.branch":
            if store.selectedThreadId == nil { popovers.newBranch.toggle() } else { revealThreadDetails(); popovers.envBranch.toggle() }
        case "composer.previousWorktree":
            guard store.selectedThreadId == nil else { return false }
            if let p = store.previousWorktree(projectId: draftProject?.id) {
                PreviousWorktreeChoice.shared.picked = p; useWorktree = false
                ToastCenter.shared.show(.info, "Previous worktree: \(p.label)")
            } else { ToastCenter.shared.show(.info, "No previous worktree") }
        case "composer.workspace":
            guard store.selectedThreadId == nil else { return false }
            useWorktree.toggle()
            ToastCenter.shared.show(.info, useWorktree ? "New worktree" : "Current checkout")
        case "composer.effort", "modelPicker.toggle":
            // One meaning for ⇧⌘E and ⇧⌘M: open the model and effort picker (ModelPickerButton).
            NotificationCenter.default.post(name: .fondationModelPickerToggle, object: nil)
        case "composer.mode":
            planMode.toggle()
            ToastCenter.shared.show(.info, planMode ? "Plan mode" : "Build mode")
        case "composer.host": revealThreadDetails(); popovers.envBranch = false
        case "composer.increaseEffort", "composer.decreaseEffort":
            let levels = ["low", "medium", "high", "xhigh", "max"]
            let i = (levels.firstIndex(of: effort) ?? 1) + (cmd == "composer.increaseEffort" ? 1 : -1)
            effort = levels[max(0, min(levels.count - 1, i))]
            ToastCenter.shared.show(.info, "Effort: \(effort.capitalized)")
        case "composer.cycleHost":
            // Une seule machine locale : le cycle revient sur elle.
            ToastCenter.shared.show(.info, "Host: \(store.shell?.environment.name ?? "This Mac")")
        case "workspace.focusNext", "workspace.focusPrevious":
            if cmd == "workspace.focusNext" { NSApp.keyWindow?.selectNextKeyView(nil) } else { NSApp.keyWindow?.selectPreviousKeyView(nil) }
        // Ids du menu de l'app et des autres vues (anciens noms).
        case "thread.regenerateTitle": guard let t else { return false }; regenerateTitles([t.id])
        case "thread.stop": guard let t else { return false }; banners.stopRequestedAt[t.id] = Date(); Task { await store.cancelRun(threadId: t.id) }
        case "rename": guard let t else { return false }; headerRenaming = true; renameText = t.title
        case "pullRequests": showSettings = false; page = .pullRequests
        case "issues": page = .issues
        case "welcome": showWelcome = true; welcomeGate.settle()
        case "addProject": showAddProject = true
        case "settings": openSettings()
        default: return false
        }
        return true
    }

    // ── Menus natifs des lignes et de l'en-tête (ShellMenu.swift) ──

    private func snoozeSMItems(_ ids: [String]) -> [SMItem] {
        var items = SnoozeOption.sortedPresets.map { opt in
            SMItem(title: opt.menuLabel(), detail: opt.whenLabel) { if let d = opt.presetTarget() { snooze(ids, until: d) } }
        }
        items.append(SMItem(title: "Indefinitely") { snooze(ids, until: SidebarAPI.indefinitely) })
        items.append(SMItem(title: "Custom…", separatorBefore: true) { customSnoozeIds = ids })
        return items
    }

    private func copySMItems(_ thread: ThreadSummary) -> [SMItem] {
        let base = store.baseURL
        let root = store.shell?.projects.first(where: { $0.id == thread.projectId })?.rootPath
        var items: [SMItem] = []
        // [menus] Same text as Chat > Copy Link (`thread.copyReference`).
        items.append(SMItem(title: "Link", icon: "link") {
            if shellCopy("[\(thread.title)](fondation://thread/\(thread.id))", what: "chat reference") { ToastCenter.shared.show(.success, "Copied chat reference") }
        })
        // useThreadActionMenu "copy-path" : sans chemin, toast « Path unavailable ».
        items.append(SMItem(title: "Path", icon: "folder") {
            if let path = thread.worktreePath ?? root { _ = shellCopy(path, what: "path") }
            else { ToastCenter.shared.show(.error, "Path unavailable", description: "This chat does not have a workspace path to copy.") }
        })
        if let b = thread.branch, !b.isEmpty { items.append(SMItem(title: "Branch", icon: "arrow.triangle.branch") { _ = shellCopy(b, what: "branch") }) }
        items.append(SMItem(title: "Transcript", icon: "message") { Task { _ = shellCopy(await SidebarAPI.transcript(base, thread.id), what: "chat") } })
        items.append(SMItem(title: "Chat ID", icon: "number") { _ = shellCopy(thread.id, what: "chat ID") })
        return items
    }

    private func groupSMItems(_ thread: ThreadSummary) -> [SMItem] {
        let newGroup = SMItem(title: "New group…", separatorBefore: true) { groupDialog = GroupDialogState(ids: [thread.id], renaming: nil) }
        if let g = thread.groupName, !g.isEmpty, g != "subagents" {
            let others = existingGroups.filter { $0 != g }.map { name in SMItem(title: name) { setGroup([thread.id], name) } }
            return [SMItem(title: "Move to group", children: others + [newGroup]), SMItem(title: "Remove from group") { setGroup([thread.id], "") }]
        }
        if existingGroups.isEmpty { return [SMItem(title: "Add to group…") { groupDialog = GroupDialogState(ids: [thread.id], renaming: nil) }] }
        return [SMItem(title: "Add to group", children: existingGroups.map { name in SMItem(title: name) { setGroup([thread.id], name) } } + [newGroup])]
    }

    // [menus] Design review NAV-2: grouped menus, macOS title case, no "thread" in the words (the UI
    // says "chat"). Groups: find; state; name and place; elsewhere; copy and advanced; archive, delete.

    private func renameAction(_ thread: ThreadSummary) {
        if store.selectedThreadId == thread.id && hoveredThreadId != thread.id { renameText = thread.title; headerRenaming = true } else { startRename(thread) }
    }

    private func findSMItems(_ thread: ThreadSummary) -> [SMItem] {
        guard store.selectedThreadId == thread.id else { return [] }
        return [SMItem(title: "Find in Chat", icon: "text.magnifyingglass", shortcut: shortcutGlyph("chat.find")) { showFind = true }]
    }

    private func pinSMItem(_ thread: ThreadSummary, separator: Bool) -> SMItem {
        SMItem(title: thread.pinned == true ? "Unpin" : "Pin", icon: thread.pinned == true ? "pin.slash" : "pin",
               shortcut: shortcutGlyph("thread.pin"), separatorBefore: separator) { setPinned([thread.id], thread.pinned != true) }
    }
    private func snoozeSMItem(_ thread: ThreadSummary) -> SMItem {
        if isSnoozed(thread) { return SMItem(title: "Wake", icon: "clock") { wake(thread.id) } }
        return SMItem(title: "Snooze", icon: "clock", enabled: !thread.runState.isWorking, children: snoozeSMItems([thread.id]))
    }

    /// Menu d'un thread (`buildSidebarThreadMenuItems`), commun à la ligne et au titre de l'en-tête.
    /// Menu of a bot's home thread: no Settle, Archive, Delete, Move, Continue, Turn into project
    /// or project entries. The thread belongs to the bot and goes away only with it.
    private func botHomeSMItems(_ thread: ThreadSummary) -> [SMItem] {
        let running = thread.runState.isWorking
        var items = findSMItems(thread)
        items.append(pinSMItem(thread, separator: true))
        if !running { items.append(SMItem(title: "Mark as Unread", icon: "envelope.badge") { snoozes.markUnread(thread.id) }) }
        items.append(snoozeSMItem(thread))
        items.append(SMItem(title: "Rename…", icon: "pencil", separatorBefore: true) { renameAction(thread) })
        items.append(SMItem(title: "Copy", icon: "doc.on.doc", separatorBefore: true, children: copySMItems(thread)))
        return items
    }

    /// The main chat stays first: no Pin, Snooze, Settle, Archive, Delete or Move while it is on (#28).
    private func mainChatSMItems(_ thread: ThreadSummary) -> [SMItem] {
        var items = findSMItems(thread)
        if !thread.runState.isWorking {
            items.append(SMItem(title: "Mark as Unread", icon: "envelope.badge", separatorBefore: true) { snoozes.markUnread(thread.id) })
        }
        if store.selectedThreadId == thread.id { items.append(SMItem(title: "Rename…", icon: "pencil") { renameAction(thread) }) }
        items.append(SMItem(title: "Copy", icon: "doc.on.doc", separatorBefore: true, children: copySMItems(thread)))
        return items
    }

    private func threadSMItems(_ thread: ThreadSummary) -> [SMItem] {
        if MainChatCenter.shared.owns(thread) { return mainChatSMItems(thread) }
        if isBotHomeThread(thread.id) { return botHomeSMItems(thread) }
        if !advancedUI { return simpleThreadSMItems(thread) }
        let running = thread.runState.isWorking
        var items = findSMItems(thread)
        // State.
        items.append(pinSMItem(thread, separator: true))
        if !running { items.append(SMItem(title: "Mark as Unread", icon: "envelope.badge") { snoozes.markUnread(thread.id) }) }
        items.append(snoozeSMItem(thread))
        items += CoordinatorMenu.items(thread, store: store) // #12
        items.append(SMItem(title: thread.settledAtMs != nil ? "Un-settle" : "Settle", icon: "checkmark.circle",
                            shortcut: shortcutGlyph("thread.settle")) {
            if thread.settledAtMs != nil { Task { await store.settleThread(thread.id, settled: false) } } else { settle([thread.id]) }
        })
        // Name and place.
        items.append(SMItem(title: "Rename…", icon: "pencil", separatorBefore: true) { renameAction(thread) })
        let regen = sb.regenerating.contains(thread.id)
        items.append(SMItem(title: regen ? "Regenerating…" : "Regenerate Title", icon: "arrow.clockwise", enabled: !regen) { regenerateTitles([thread.id]) })
        items.append(SMItem(title: "Move to Project…", icon: "folder", enabled: !running) { moveThread = thread })
        items.append(SMItem(title: "Organize", icon: "square.stack", children: groupSMItems(thread)))
        // Elsewhere.
        items.append(SMItem(title: "Continue on Another Machine…", icon: "laptopcomputer.and.arrow.down", separatorBefore: true) { continueThread = thread })
        if guestLinksOn { // Seulement avec Labs > Guest links
            items.append(SMItem(title: "Share with Guest…", icon: "person.badge.plus") { guestShareThread = thread })
        }
        if let wt = thread.worktreePath, !wt.isEmpty, !(store.shell?.projects.contains { $0.rootPath == wt } ?? false) {
            items.append(SMItem(title: "Turn into Project", icon: "folder.badge.plus", enabled: !running) { turnIntoProject(thread) })
        }
        if let b = thread.branch, !b.isEmpty, b != "main" {
            items.append(SMItem(title: "New Chat on \(b)", icon: "square.and.pencil") { startDraft(projectId: thread.projectId) })
        }
        // Copy and advanced.
        items.append(SMItem(title: "Copy", icon: "doc.on.doc", separatorBefore: true, children: copySMItems(thread)))
        items.append(SMItem(title: "Advanced", icon: "gearshape", children: advancedSMItems(thread)))
        // Archive, delete.
        items.append(SMItem(title: "Archive", icon: "archivebox", enabled: !running, separatorBefore: true,
                            confirmTitle: confirmArchive ? "Click again to archive" : nil) { archive([thread.id]) })
        items.append(SMItem(title: confirmDelete ? "Delete…" : "Delete", icon: "trash", destructive: true) { requestDelete([thread.id]) })
        return items
    }

    /// "Advanced" submenu: auto-settle, backup, project filter and settings.
    private func advancedSMItems(_ thread: ThreadSummary) -> [SMItem] {
        var items: [SMItem] = []
        let never = thread.autoSettleDisabledAtMs != nil
        items.append(SMItem(title: "Auto-settle", icon: "timer", children: [
            SMItem(title: "Follow Settings", checked: !never) { Task { await store.setThreadAutoSettle(thread.id, disabled: false) } },
            SMItem(title: "Never", checked: never) { Task { await store.setThreadAutoSettle(thread.id, disabled: true) } },
        ]))
        // Fondation : sauvegarde des conversations (Réglages > Memory).
        let memory = ConversationMemoryModel.shared
        if memory.status == nil { Task { await memory.load(store.baseURL) } }
        let excluded = memory.isThreadExcluded(thread.id)
        items.append(SMItem(title: excluded ? "Include in Backup" : "Exclude from Backup", icon: excluded ? "externaldrive.badge.plus" : "externaldrive.badge.xmark") {
            Task { await memory.setThreadExcluded(thread.id, !excluded) }
        })
        let pname = store.shell?.projects.first(where: { $0.id == thread.projectId })?.name ?? "No project"
        let pscope = store.shell?.projects.contains(where: { $0.id == thread.projectId }) == true ? thread.projectId : "none"
        items.append(SMItem(title: sb.scope == pscope ? "Show All Projects" : "Filter by \(pname)", icon: "line.3.horizontal.decrease", separatorBefore: true) {
            sb.scope = sb.scope == pscope ? "all" : pscope
        })
        items.append(SMItem(title: "Project Settings", icon: "gearshape") { openSettings(.projects) })
        return items
    }

    /// Simple interface (docs/ui-simplification/PLAN.md 2.2): Pin, Rename, Archive, Delete.
    /// Settle, Snooze, Move, Fork, Organize, Copy and the rest stay in the advanced menu above.
    private func simpleThreadSMItems(_ thread: ThreadSummary) -> [SMItem] {
        let running = thread.runState.isWorking
        var items = findSMItems(thread)
        items.append(pinSMItem(thread, separator: true))
        items += CoordinatorMenu.items(thread, store: store) // #12
        items.append(SMItem(title: "Rename…", icon: "pencil", separatorBefore: true) { renameAction(thread) })
        items.append(SMItem(title: "Archive", icon: "archivebox", enabled: !running, separatorBefore: true,
                            confirmTitle: confirmArchive ? "Click again to archive" : nil) { archive([thread.id]) })
        items.append(SMItem(title: confirmDelete ? "Delete…" : "Delete", icon: "trash", destructive: true) { requestDelete([thread.id]) })
        return items
    }

    /// Menu groupé (multi-sélection).
    private func bulkSMItems(_ ids: [String]) -> [SMItem] {
        let n = ids.count
        let threads = ids.compactMap { id in visibleThreads.first { $0.id == id } }
        let anyPinned = threads.contains { $0.pinned == true }
        let newGroup = SMItem(title: "New group…", separatorBefore: !existingGroups.isEmpty) { groupDialog = GroupDialogState(ids: ids, renaming: nil) }
        return [
            SMItem(title: anyPinned ? "Unpin (\(n))" : "Pin (\(n))") { setPinned(ids, !anyPinned) },
            SMItem(title: "Snooze (\(n))", children: snoozeSMItems(ids)),
            SMItem(title: "Settle (\(n))") { settle(ids) },
            SMItem(title: "Mark as Unread (\(n))") { ids.forEach { snoozes.markUnread($0) } },
            SMItem(title: "Regenerate Titles (\(n))") { regenerateTitles(ids) },
            SMItem(title: "Add to Group", children: existingGroups.map { g in SMItem(title: g) { setGroup(ids, g) } } + [newGroup]),
            SMItem(title: "Delete (\(n))…", destructive: true, separatorBefore: true) { requestDelete(ids) },
        ]
    }

    private func rowSMItems(_ thread: ThreadSummary) -> [SMItem] {
        if advancedUI, sb.selection.count > 1 && sb.selection.contains(thread.id) { return bulkSMItems(Array(sb.selection)) }
        return threadSMItems(thread)
    }

    /// Ligne brouillon : nouveau thread non envoyé, menu Copy / Project settings / Discard draft.
    /// Built in its own `body`: it previews the live composer text, so a keystroke re-evaluates it alone.
    private var draftRow: some View {
        IsolatedSubtree { draftRowContent }
    }

    @ViewBuilder
    private var draftRowContent: some View {
        let saved = store.selectedThreadId == nil ? nil : ComposerDraftStore.shared.draft(ComposerDraftStore.newThreadKey)
        let text = store.selectedThreadId == nil ? promptText : saved?.text ?? ""
        let draftFiles = store.selectedThreadId == nil ? pendingAttachments.count : saved?.attachments.count ?? 0
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftFiles > 0 {
            let preview = DraftPreview.text(prompt: text, attachmentCount: draftFiles)
            let pid = store.selectedThreadId == nil ? draftProjectId ?? draftProject?.id : saved?.projectId
            let project = store.shell?.projects.first { $0.id == pid }
            let selected = store.selectedThreadId == nil && page == nil
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    // Crayon, projet, puis « Discard draft » (×) au survol.
                    Image(systemName: "square.and.pencil").glyphFont(10, weight: .medium).foregroundStyle(FondationPalette.amber).accessibilityHidden(true)
                    ProjectBadge(name: project?.name ?? "No project")
                    Text(project?.name ?? "No project").textFont(12.5).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
                    Spacer(minLength: 6)
                    Button { discardDraft() } label: {
                        Image(systemName: "xmark").glyphFont(9, weight: .semibold).foregroundStyle(FStyle.textMuted(scheme))
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("Discard draft").accessibilityLabel("Discard draft")
                    .opacity(draftHovered ? 1 : 0).allowsHitTesting(draftHovered)
                }
                .frame(height: 20)
                Text(preview)
                    .textFont(14).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(1)
            }
            .padding(10)
            .background(selected ? FStyle.selectedRow(scheme) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { startDraft(projectId: pid) }
            .onHover { draftHovered = $0 }
            .overlay {
                ShellMenuArea(items: {
                    var items: [SMItem] = []
                    var copy: [SMItem] = []
                    if let path = project?.rootPath { copy.append(SMItem(title: "Path", icon: "folder") { _ = shellCopy(path, what: "path") }) }
                    if let b = store.gitStatus?.branch, !b.isEmpty { copy.append(SMItem(title: "Branch", icon: "arrow.triangle.branch") { _ = shellCopy(b, what: "branch") }) }
                    if !copy.isEmpty { items.append(SMItem(title: "Copy", icon: "doc.on.doc", children: copy)) }
                    items.append(SMItem(title: "Project settings", icon: "gearshape") { openSettings(.projects) })
                    items.append(SMItem(title: "Discard draft", icon: "trash", destructive: true, separatorBefore: true) { discardDraft() })
                    return items
                })
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 2)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(DraftPreview.accessibilityLabel(preview: preview))
            .accessibilityAddTraits(.isButton)
        }
    }

    // ── Actions ──

    private func submitPrompt(asMessage: Bool = false, followUp chosen: String? = nil) { // asMessage: sent before an approval came, it does not answer it (#25)
        if let committed = ComposerCaret.committedComposerText() { promptText = committed } // only text the user committed
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard composerField.hasMessage || !cx.citations.isEmpty else { return }
        let builtin = ComposerBuiltinCommand.parse(trimmed)?.0, edit = queued.editing(in: store.selectedThreadId)
        let approval = !asMessage && store.selectedThread.map { ApprovalRedirect.applies(to: $0) } == true
        let message = edit == nil && !approval ? store.selectedThreadId.map { threadMessage($0, text: "") } : nil
        if afterDictation(message, files: composerField.wait, { submitPrompt(asMessage: message != nil, followUp: message?.followUp) }) { return }
        // The outbox carries a message through a cut and a quit. Only what it does not carry waits for the host here
        // (#16). A message also waits for its files on their way; when one fails, it stays in the composer (#25).
        let direct = edit != nil || builtin == .side || builtin == .btw || MacThreadCommand.all.contains(trimmed)
        let key = composerKey, files = direct ? nil : composerField.wait // another key: the chat is being left, `left` goes on
        if cx.interceptSend(text: promptText, waits: { direct ? !store.isConnected : files?.holds == true || key != composerKey }, resume: {
            guard key == composerKey, files?.lost != true, composerField.hasMessage || !cx.citations.isEmpty else { return false }
            submitPrompt(asMessage: message != nil, followUp: message?.followUp); return true
        }, left: { keys in if !direct { Task { await MacSendAfterDictation.away(key, keys: keys, message: message, files: files, store: store, cx: cx, onScreen: { fieldShows(key) }, next: { submitPrompt(asMessage: message != nil, followUp: message?.followUp) }) } } }) { return }

        if let edit {
            queued.commitEdit(text: promptText, attachments: pendingAttachments) { editDraft($0, $1) }
            queuedEditEnded(edit.id); return
        }
        if let (cmd, arg) = ComposerBuiltinCommand.parse(trimmed), cmd == .side || cmd == .btw {
            open(.sideChat)
            if arg.isEmpty || MacThreadCommand.side(arg, typed: trimmed, from: key, store: store) { promptText = "" }
            return
        }
        if approval, let tid = store.selectedThreadId {
            guard ApprovalRedirect.accepts(pendingAttachments) else { return }
            var m = OutboxMessage(threadId: tid, text: cx.applyReply(promptText))
            m.route = .decline
            MacMessageSend.send(m, store: store, from: draftKey)
            promptText = ""
            return
        }
        // Local slash shortcuts. During a turn they are text for the agent, as any follow-up.
        let working = store.selectedThread?.runState.isWorking == true, command = working ? "" : trimmed
        if MacThreadCommand.all.contains(command), let tid = store.selectedThreadId {
            promptText = ""
            if command == "/settle", isBotHomeThread(tid) { settle([tid]) } else { MacThreadCommand.run(command, on: tid, store: store) }
            return
        }

        if store.selectedThreadId == nil { MacFrameProbe.mark("home-first-message") } // the step starts at the Return (issue #26)
        guard let tid = store.selectedThreadId else { submitNewChat(cx.applyReply(promptText)); return }
        let m = threadMessage(tid, text: cx.applyReply(promptText), followUp: chosen)
        // On this Mac first, then the field empties (#16).
        MacMessageSend.send(m, store: store, from: draftKey) { [store, cx] in
            if working { await store.migrateFollowUpSettingIfNeeded(oldKey: Pref.followUpBehavior) }
            else { await cx.compactFirstIfNeeded(store: store, threadId: tid) }
        }
        composerField.fill(""); ComposerDraftStore.shared.save(key, .init(text: "")) // the window may be closed by now (#25)
    }

    /// Sent while dictating: the take ends first, then `next` runs. In a chat left meanwhile, `message` leaves (#16).
    private func afterDictation(_ message: OutboxMessage?, files: DraftUploadQueue.Wait? = nil, _ next: @escaping () -> Void) -> Bool {
        let key = composerKey
        guard dictationKey == key, dictation.isRecording || dictation.isBusy else { return false }
        cx.keepKeys() // they are up when the take ends
        let keys = cx.heldFlags
        Task {
            await MacSendAfterDictation.end(dictation)
            await MacSendAfterDictation.away(key, keys: keys, message: message, files: files, store: store, cx: cx, onScreen: { fieldShows(key) }, next: next)
            cx.releaseKeys()
        }
        return true
    }

    /// The text answers the question on screen, if there is one.
    @discardableResult
    private func submitAnswer() -> Bool {
        guard PendingQuestion.current(store) != nil else { return false }
        if afterDictation(nil, { submitAnswer() }) { return true }
        return PendingQuestion.submit(store, text: &promptText, from: composerKey)
    }

    private func threadMessage(_ tid: String, text: String, followUp chosen: String? = nil) -> OutboxMessage {
        // Le provider du thread gagne, sauf modèle choisi par l'utilisateur pour ce thread.
        let send = ComposerSendTarget.resolve(
            threadProvider: store.selectedThread?.providerInstanceId, pickedModel: modelId ?? selectedModel,
            pickedExplicitly: modelPickedFor == tid, providers: store.providers, draftProvider: selectedProvider)
        var m = outboxMessage(threadId: tid, text: text, send: send)
        m.followUp = chosen ?? MacFollowUpMode.requested(setting: store.followUpSetting, localPref: followUp, alternate: store.selectedThread?.runState.isWorking == true && MacThreadCommand.alternate(sendShortcut, held: cx.heldFlags))
        return m
    }

    private func outboxMessage(threadId: String, text: String, send: ComposerSendTarget.Target) -> OutboxMessage {
        var m = OutboxMessage(threadId: threadId, text: text, attachments: pendingAttachments, provider: send.provider, model: send.model, runtimeMode: selectedMode)
        m.interactionMode = planMode ? "plan" : "default"
        m.effort = effort
        m.thinking = ComposerTurnOptions.thinking(model: send.model, store: store)
        m.fastMode = ComposerTurnOptions.fastMode(model: send.model, store: store, fast: fast)
        m.agent = ComposerTurnOptions.agent(model: send.model, store: store)
        return m
    }

    /// First message: the chat opens at once, the outbox creates it and sends behind (MacMessageSend).
    private func submitNewChat(_ msg: String) {
        let project = draftProject ?? store.shell?.projects.first { !$0.isBotProject }, pid = project?.id ?? Project.noProjectId
        let title = String(msg.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
        // "Choose models" : un thread par modèle, chacun dans son worktree.
        if cx.multiModels.count > 1, let project {
            let sent = MultiModelSend.run(store: store, cx: cx, projectId: project.id, title: title, from: draftKey, fallbackProvider: draftProvider(for: project)) { outboxMessage(threadId: MessageOutbox.newThreadId(), text: msg, send: $0) }
            if sent { promptText = ""; pendingAttachments = [] }
            return
        }
        // Approbation des commandes de worktree du projet, avant que le champ se vide ; Cancel garde le message.
        let scripts = useWorktree ? ProjectScriptStore.load(projectId: pid).filter(\.runOnWorktreeCreate) : []
        if !scripts.isEmpty, let project, !WorktreeLayoutApproval.shared.isApproved(projectId: pid, scripts: scripts) {
            Task { if await WorktreeLayoutApproval.shared.ensure(projectId: pid, projectTitle: project.name, scripts: scripts) { submitNewChat(msg) } }
            return
        }
        let send = ComposerSendTarget.resolve(threadProvider: nil, pickedModel: modelId ?? selectedModel, pickedExplicitly: true,
                                              providers: store.providers, draftProvider: draftProvider(for: project))
        var m = outboxMessage(threadId: MessageOutbox.newThreadId(), text: msg, send: send)
        // Dépôts choisis pour le worktree, repris par le bloc Repositories du thread.
        let repos = useWorktree && draftRepositories.count > 1 ? RepositorySelection.resolve(choices: draftRepositories, chosen: WorktreeRepositoriesPrefs.chosen(pid)).selected : []
        m.create = .init(projectId: pid, title: title.isEmpty ? "New chat" : title, provider: send.provider, model: send.model, useWorktree: useWorktree,
                         baseBranch: useWorktree && !WorktreeRepositoriesPrefs.base(pid).isEmpty ? WorktreeRepositoriesPrefs.base(pid) : nil,
                         extras: MacMessageSend.extras(repositories: repos, previous: PreviousWorktreeChoice.shared.picked, runsScripts: !scripts.isEmpty))
        PreviousWorktreeChoice.shared.picked = nil
        let draft = draftKey
        MacMessageSend.send(m, store: store, from: draft)
        AttachmentUploads.shared.queue.move(from: draft, to: m.threadId) // a file that failed keeps its Retry in the chat it opened
        ComposerDraftStore.shared.save(draft, .init(text: ""))
        promptText = ""; pendingAttachments = []
    }

    /// A message the host did not take returns to the composer, before what was typed since.
    private func restoreUnsent(_ message: String, _ atts: [AssetRef]) {
        let msg = ComposerDraftStore.shared.artifacts.take(message, for: composerKey) // its artifact is a chip (#31)
        composerField.fill([msg, promptText].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n"),
                           atts + pendingAttachments)
    }

    /// Provider of a new thread in `project`: the project's default provider when the daemon offers
    /// it (Project settings), else the composer's. Before, every new chat went to `claude-default`.
    private func draftProvider(for project: Project?) -> String {
        if let id = project?.defaultProviderInstanceId, !id.isEmpty,
           store.providers.contains(where: { $0.instanceId == id && $0.available }) { return id }
        return selectedProvider
    }

    private func createNewThread(useWorktree: Bool) {
        // A bot project takes only its bot's threads (Task 23): never the default for a new thread.
        if let project = store.activeProject.flatMap({ $0.isBotProject ? nil : $0 }) ?? store.shell?.projects.first(where: { !$0.isBotProject }) {
            Task {
                _ = await store.createThread(
                    projectId: project.id,
                    title: "Nouveau chat",
                    provider: draftProvider(for: project),
                    runtimeMode: selectedMode,
                    interactionMode: planMode ? "plan" : "default",
                    useWorktree: useWorktree
                )
            }
        } else {
            addProjectViaPanel()
        }
    }

    private func addProjectViaPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Ajouter le projet"
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await store.createProject(name: url.lastPathComponent, rootPath: url.path)
            }
        }
    }

    // ── Navigation, scripts, git, commandes ──

    private func runBuiltin(_ c: ComposerBuiltinCommand) {
        guard let tid = store.selectedThreadId else { if c == .clear { startDraft() }; return }
        switch c {
        case .model: break
        case .clear: cx.freshSessionThreads.insert(tid)
        case .compact: Task { await store.compactThread(tid) }
        case .fork: Task { await store.forkThread(tid) }
        case .settle: if isBotHomeThread(tid) { settle([tid]) } else { Task { await store.settleThread(tid, settled: true) } }
        case .side, .btw:
            // Un side chat n'en ouvre pas d'autre.
            if store.selectedThread?.isSideChat == true { _ = ToastCenter.shared.show(.info, "Side chats cannot start side chats.") } else { open(.sideChat) }
        }
    }

    /// ⌥⌘N "New thread without a project" : brouillon dans le projet intégré "No project" du daemon.
    private func startDraftWithoutProject() {
        Task { if let id = await store.ensureNoProject() { startDraft(projectId: id) } }
    }

    private func startDraft(projectId: String? = nil) {
        if let projectId { draftProjectId = projectId }
        page = nil; showSettings = false // a shortcut can ask while Settings is open (#3)
        store.selectedThreadId = nil
        store.currentPage = nil
        store.draftRequested = true
    }

    private func goBack() {
        guard let prev = backStack.popLast() else { return }
        if let cur = store.selectedThreadId { forwardStack.append(cur) }
        navigatingHistory = true
        Task { await store.loadThread(prev) }
    }

    private func goForward() {
        guard let next = forwardStack.popLast() else { return }
        if let cur = store.selectedThreadId { backStack.append(cur) }
        navigatingHistory = true
        Task { await store.loadThread(next) }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private var childThreads: [ThreadSummary] {
        guard let tid = store.selectedThreadId else { return [] }
        return (store.shell?.activeThreads ?? []).filter { $0.parentThreadId == tid }
    }

    private var projectScripts: [ProjectScript] {
        _ = scriptsRevision
        guard let pid = store.activeProject?.id else { return [] }
        return ProjectScriptStore(projectId: pid).scripts
    }

    /// Lance un script de projet dans un terminal intégré.
    private func runScript(_ script: ProjectScript) {
        guard let p = store.activeProject else { return }
        let tid = "term_\(p.id)"
        open(.terminal)
        Task {
            await store.openTerminal(terminalId: tid, cwd: p.rootPath)
            await store.writeTerminal(terminalId: tid, input: script.command + "\r")
            if let u = script.previewURL, !u.isEmpty { open(.browser) }
        }
    }

    private func openInTerminalApp(_ path: String) {
        let cfg = NSWorkspace.OpenConfiguration()
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: app, configuration: cfg)
        }
    }

    private func commitCurrent(push: Bool) {
        guard let pid = store.activeProject?.id else { return }
        let msg = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        showCommitSheet = false
        commitMessage = ""
        Task {
            await store.gitCommit(projectId: pid, message: msg.isEmpty ? "Update" : msg)
            if push { await store.gitPush(projectId: pid) }
        }
    }

    private func handleCommand(_ cmd: String) {
        if shellCommand(cmd) { return }
        switch cmd {
        case "newThread": startDraft()
        case "palette": paletteStart = nil; showSearchSheet = true
        case "toggleSidebar": showSidebar.toggle()
        case "toggleRight": setRightPanel(!showRightPanel)
        case "toggleTerminal": toggleTerminal()
        case "toggleEnvCard": toggleThreadDetails()
        case "back": if page != nil { page = nil } else { goBack() }
        case "forward": goForward()
        case "usage": page = .usage
        case "pullRequests": showSettings = false; page = .pullRequests
        case "issues": page = .issues
        case "workflows": page = .workflows
        case "health": page = .health
        case "addProject": showAddProject = true
        case "find": if store.selectedThreadId != nil { showFind = true }
        case "closeTab": _ = closeActivePanelTab()
        case "reopenTab": reopenClosedTab()
        case "rename": if let t = store.selectedThread { startRename(t) }
        case "welcome": showWelcome = true; welcomeGate.settle()
        case "help.open", "help.report", "help.contact": MacSupportCenter.shared.handle(cmd, store: store) // MacHelpSupport.swift
        case "pin": if let t = store.selectedThread { setPinned([t.id], t.pinned != true) }
        case "settle": if let t = store.selectedThread, !isBotHomeThread(t.id) { settle([t.id]) }
        case "providerSettings": openSettings(.providers)
        case "sharingSettings": openSettings(.sharing)
        case "devicesSettings": openSettings(.devices)
        // "Show on Mac" from a device (RemoteDesktopRequests): the page with the guided setup.
        case "remoteDesktopSetup": openSettings(Jumpspace.isEnabled() ? .jumpspace : .devices)
        case "scheduledSettings": openSettings(.scheduled)
        case "keybindingsSettings": openSettings(.keybindings) // [menus] Help > Keyboard Shortcuts
        // [menus] Chat > Permissions: the composer's permission mode for the next send.
        case let c where c.hasPrefix("permission:"):
            if let m = PermissionMode(rawValue: String(c.dropFirst("permission:".count))) { selectedMode = m.rawValue }
        case let c where c.hasPrefix("draftIn:"): startDraft(projectId: String(c.dropFirst(8)))
        default: break
        }
    }
}
