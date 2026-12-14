import AppKit
import FondationKit
import SwiftUI
import UniformTypeIdentifiers

/// Native macOS frosted transparent sidebar backing (`NSVisualEffectView(material: .sidebar)`).
struct TranslucentSidebarView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

enum RightSurface: String, CaseIterable, Identifiable {
    case browser = "Browser"
    case terminal = "Terminal"
    case files = "Files"
    case diff = "Diff"
    case pullRequest = "Pull request"
    case linkedItems = "Linked items"
    case device = "Device"
    case sideChat = "Side chat"
    case subagents = "Subagents"
    var id: String { rawValue }
    var title: String { rawValue }

    /// Identifiant court (lettre de raccourci T3 : B, T, F, D, P, L, M, S).
    var key: String {
        switch self {
        case .browser: return "browser"
        case .terminal: return "terminal"
        case .files: return "files"
        case .diff: return "diff"
        case .pullRequest: return "pr"
        case .linkedItems: return "linked"
        case .device: return "mdevice"
        case .sideChat: return "sidechat"
        case .subagents: return "agents"
        }
    }

    /// Icône lucide du menu "+" et des onglets T3.
    var t3Icon: T3IconName {
        switch self {
        case .diff: return .fileDiff
        case .files: return .files
        case .terminal: return .squareTerminal
        case .pullRequest: return .pullRequests
        case .linkedItems: return .link2
        case .browser: return .earth
        case .device: return .smartphone
        case .sideChat: return .messages
        case .subagents: return .bot
        }
    }

    var icon: String {
        switch self {
        case .diff: return "doc.text"
        case .files: return "doc.on.doc"
        case .terminal: return "terminal"
        case .pullRequest: return "arrow.triangle.pull"
        case .linkedItems: return "link"
        case .browser: return "globe"
        case .device: return "iphone"
        case .sideChat: return "bubble.left.and.bubble.right"
        case .subagents: return "person.2"
        }
    }
}

@main
struct FondationMacApp: App {
    // First stored property: Release builds drop FONDATION_* test hooks before anything reads them.
    @State private var store: FondationStoreViewModel = {
        ReleaseEnvironmentGuard.apply()
        return FondationStoreViewModel()
    }()
    @State private var supervisor = DaemonSupervisor()
    @State private var voice = VoiceController()

    /// Captures de parité : l'app tourne en arrière-plan, App Nap gèlerait le rendu des mises à jour asynchrones.
    private static let captureActivity: NSObjectProtocol? = {
        let env = ProcessInfo.processInfo.environment
        guard env.keys.contains(where: { $0.hasPrefix("FONDATION_") && $0 != "FONDATION_REPLAY_FIXTURES" }) else { return nil }
        return ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "parity capture")
    }()

    init() {
        _ = Self.captureActivity
        // T3 (Chromium) dessine le texte sans lissage renforcé : même rendu, traits plus fins.
        UserDefaults.standard.register(defaults: ["AppleFontSmoothing": 0])
    }

    var body: some Scene {
        WindowGroup("Fondation") {
            FondationMacRootView(store: store, supervisor: supervisor, voice: voice)
                .frame(minWidth: 1120, minHeight: 700)
                .task {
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
                    // [browser] "Prendre la main" ouvre le panneau Browser sur l'onglet ; notification d'intervention.
                    PreviewStreamRouter.open = { tab in
                        ServerBrowserSelection.requestedTabId = tab
                        NotificationCenter.default.post(name: .fondationOpenInPreviewBrowser, object: nil)
                    }
                    BrowserInterventionNotifier.shared.start(store)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    supervisor.shutdownIfOwned()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1871, height: 1113)
        .commands {
            FondationCommands()
            CheckForUpdatesCommand()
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
                    DiffInspectorView(store: store) { comment in
                        Task { await store.sendTurn(text: comment) }
                    }
                case .files:
                    FilesExplorerView(store: store) { quote in
                        Task { await store.sendTurn(text: quote) }
                    }
                case .terminal:
                    LiveTerminalView(store: store)
                case .pullRequest, .linkedItems:
                    PullRequestsSurfaceView(store: store) { issue in
                        if let pid = store.activeProject?.id {
                            Task {
                                let tid = await store.createThread(projectId: pid, title: "#\(issue.number) \(issue.title)")
                                await store.sendTurn(text: "Résoudre l'issue #\(issue.number) (\(issue.url)) : \(issue.title)", threadId: tid)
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
                }
            }
            .frame(minWidth: 560, minHeight: 520)
        }

        Settings {
            FondationSettingsView(store: store)
        }
    }
}

struct FondationMacRootView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @Bindable var store: FondationStoreViewModel
    let supervisor: DaemonSupervisor
    let voice: VoiceController

    @State private var promptText = ""
    @State private var selectedProvider = "claude-default"
    @State private var selectedModel = "Default"
    @State private var selectedMode = "auto"
    @State private var planMode = false
    @State private var pendingAttachments: [AssetRef] = []

    @State private var openTabs: [RightSurface] = [.diff]
    @State private var rightSurface: RightSurface = .diff
    @State private var showRightPanel = true
    @State private var showSidebar = true
    @State private var showEnvCard = true
    @FocusState private var paletteFocused: Bool
    @State private var showSearchSheet = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "palette"
    @State private var showSettledDrawer = ProcessInfo.processInfo.environment["FONDATION_SETTLED_OPEN"] == "1"
    @State private var collapsedProjects: Set<String> = []
    @State private var searchQuery = ""
    @State private var newBranchName = ""
    @State private var didApplyLaunchState = false
    @State private var showSettings = false
    @State private var searchActive = false
    @State private var showWorkingDrawer = false
    @State private var flatOverride = false
    @State private var browserTitle: String?
    private let launchBrowserURL = ProcessInfo.processInfo.environment["FONDATION_BROWSER_URL"].flatMap(URL.init(string:))
    @FocusState private var searchFocused: Bool
    @AppStorage(Pref.boringSidebar) private var boringSidebar = false
    @AppStorage(SidebarRowLayout.key) private var sidebarRowLayoutJSON = ""
    @AppStorage("pref.workingSection") private var workingSection = true
    @AppStorage("pref.confirmDelete") private var confirmDelete = true
    @AppStorage(Pref.navPRs) private var navPRs = true
    @AppStorage(Pref.navIssues) private var navIssues = true
    @AppStorage(Pref.navUsage) private var navUsage = true
    @AppStorage(Pref.projectOrder) private var projectOrder = "updated_at"
    @AppStorage(ManualProjectOrder.key) private var manualProjectOrder = ""
    @AppStorage(Pref.sendShortcut) private var sendShortcut = "enter"
    @AppStorage(Pref.chatWidth) private var chatWidth = "comfortable"
    @AppStorage(Pref.defaultModel) private var prefDefaultModel = ""
    @AppStorage(Pref.defaultEffort) private var prefDefaultEffort = "medium"
    @AppStorage(Pref.defaultWorkspace) private var prefDefaultWorkspace = "local"
    @AppStorage(OnboardingKeys.completed) private var onboarded = false

    // Composer T3
    @State private var modelId: String? = nil
    /// Thread (ou "draft") pour lequel l'utilisateur a choisi le modèle dans le sélecteur (ComposerSendTarget).
    @State private var modelPickedFor: String? = nil
    /// Dépôts git du projet du brouillon (T3 "Repositories in the new worktree").
    @State private var draftRepositories: [ProjectRepository] = []
    @State private var effort = "medium"
    @State private var fast = false
    @State private var ultracode = false
    @State private var useWorktree = false
    @State private var dictation = DictationController()
    @State private var dictationBase = ""
    @State private var draftProjectId: String?

    // Carte env
    @State private var showSurfaceMenu = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "surfaces"
    @State private var showEditorMenu = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "editor"
    @State private var showBranchPicker = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "branch"
    @State private var showEnvBranchPicker = false
    @State private var showCommitSheet = false
    @State private var commitMessage = ""
    @State private var showAddScript = false
    @State private var showPreviousAgents = false
    @State private var envModel = EnvCardModel()
    @AppStorage(ThreadDetailsLayout.itemsKey) private var tdItems = ""
    @AppStorage(ThreadDetailsLayout.orderKey) private var tdOrder = ""
    @State private var scriptsRevision = 0

    // Pages plein écran (pied de sidebar) et navigation
    @State private var page: MainPage?
    @State private var showAddProject = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "addproject"
    @State private var addSource: AddProjectSource?
    /// Palette Add project ouverte en choix de dossier ("Use folder"), ex. Move thread to project > Choose folder.
    @State private var useFolderAction: ((String) -> Void)?
    @State private var showWelcome = false
    @State private var backStack: [String] = []
    @State private var forwardStack: [String] = []
    @State private var pendingDelete: ThreadSummary?
    @State private var paletteQuery = ""
    @State private var navigatingHistory = false
    @State private var renamingThreadId: String?
    @State private var renameText = ""
    @State private var hoveredThreadId: String?
    @State private var snoozes = ThreadSnoozeStore()
    @State private var showFind = false
    @State private var findText = ""
    @State private var findIndex = 0
    @State private var closedTabs: [RightSurface] = []
    @State private var hoveredTab: RightSurface?
    /// Onglet Device en cours de renommage ("Device tab name") et nom choisi (PanelTabStrip.swift).
    @State private var renamingDeviceTab = false
    @AppStorage("panel.deviceTabName") private var deviceTabName = ""
    @State private var browserMuted = false
    @State private var showSnoozedDrawer = false
    // Sidebar T3
    @State private var sb = SidebarState()
    @State private var scopeOpen = false
    @State private var customSnoozeIds: [String]?
    @State private var groupDialog: GroupDialogState?
    @State private var pendingBulkDelete: [String]?
    @State private var draggingThreadId: String?
    @State private var collapsedGroups: Set<String> = []
    @State private var sections = SidebarSectionState()
    /// Horloge de la sidebar : fait passer les threads de Snoozed à "Woke" sans action.
    @State private var sidebarNow = Date()
    @FocusState private var renameFocused: Bool
    @AppStorage(Pref.confirmArchive) private var confirmArchive = true
    @State private var triggers = ComposerTriggerController()
    @State private var queued = QueuedMessagesStore()
    @State private var stash = StashStore()
    @State private var cx = ComposerExtras()
    @AppStorage(Pref.followUpBehavior) private var followUp = "steer"
    // Shell T3 : raccourcis, palette, dialogues, bannières (Palette.swift, ShellCommands.swift, ShellViews.swift)
    @State private var keyRouter = ShellKeyRouter()
    @State private var banners = ShellBannerState()
    @State private var showFilePicker = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "filepicker"
    @State private var showProjectSearch = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "projectsearch"
    @State private var pickerFromPalette = false
    @State private var paletteStart: String?
    @State private var rightMaximized = false
    @State private var moveThread: ThreadSummary?
    @State private var continueThread: ThreadSummary?
    /// T3 AddProjectToMachineDialog (menu Run on > Add to another machine). FONDATION_OPEN_DIALOG=addToMachine l'ouvre (preuve).
    @State private var addToMachine = ProcessInfo.processInfo.environment["FONDATION_OPEN_DIALOG"] == "addToMachine"
    @State private var hoverCardId: String?
    @State private var scrollTarget: String?
    @State private var headerRenaming = false
    @State private var savedDraft: (text: String, projectId: String?)?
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
                    .frame(width: sidebarWidth)
                    .background {
                        if translucent {
                            TranslucentSidebarView().ignoresSafeArea()
                        } else {
                            T3.sidebarOpaque(scheme).ignoresSafeArea()
                        }
                    }
                Rectangle().fill(T3.panelDivider(scheme)).frame(width: 1).ignoresSafeArea()
                    .overlay { sidebarResizeHandle }
            }

            if !(rightMaximized && showRightPanel) {
            chatColumn
                .frame(maxWidth: .infinity)
                .background(T3.canvas(scheme).ignoresSafeArea())
            }

            if showRightPanel {
                Rectangle().fill(T3.panelDivider(scheme)).frame(width: 1).ignoresSafeArea()
                rightPanel
                    .frame(width: rightMaximized ? nil : rightWidth)
                    .frame(maxWidth: rightMaximized ? .infinity : rightWidth)
                    .background(T3.canvas(scheme).ignoresSafeArea())
            }
        }
        .ignoresSafeArea()
        .t3PopoverHost()
        .blur(radius: showAddProject || showSearchSheet ? 2 : 0)
        .overlay {
            if showSettings {
                ZStack {
                    Color.black.opacity(0.8).ignoresSafeArea()
                        .onTapGesture { showSettings = false }
                    GeometryReader { geo in
                        T3SettingsView(store: store) { showSettings = false }
                            .frame(width: min(1280, geo.size.width - 80), height: min(960, geo.size.height - 120))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .ignoresSafeArea()
                .transition(.opacity)
            }
        }
        .overlay {
            // T3 : Usage est une modale 1280x960 centrée qui assombrit toute la fenêtre, comme Settings.
            // UsagePage se positionne elle-même au centre de la fenêtre ; son bouton fermer poste "back".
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
        .overlay {
            // Palette ⌘K de T3 : même dialogue que "Add project", fond noir 64 %.
            if showSearchSheet {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.64).ignoresSafeArea()
                        .onTapGesture { showSearchSheet = false }
                    GeometryReader { geo in
                        CommandPaletteView(root: paletteSections, onQuery: { q in if !q.isEmpty { Task { await store.search(q) } } },
                                           onClose: { showSearchSheet = false }, start: paletteStart.flatMap(paletteSubmenu))
                            .frame(maxWidth: .infinity)
                            .padding(.top, (geo.size.height * 0.25).rounded())
                    }
                }
                .ignoresSafeArea()
            }
        }
        .overlay { shellOverlays }
        .overlay { WorktreeLayoutApprovalOverlay() }
        .overlay {
            // T3 : dialogue "Add project" centré sur fond assombri, pas une feuille macOS.
            if showAddProject {
                ZStack(alignment: .top) {
                    // T3 : fond noir 64 % flouté, dialogue centré horizontalement, haut à 25 % de la fenêtre.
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
                    .background(T3.canvas(scheme))
                    .ignoresSafeArea()
            }
        }
        .background(WindowChromeConfigurator())
        .preferredColorScheme(preferredScheme)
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
        .sheet(item: Bindable(envModel).editingScript) { script in
            AddProjectScriptSheet(initial: script) { edited in
                if let pid = store.activeProject?.id { ProjectScriptStore(projectId: pid).upsert(edited); scriptsRevision += 1 }
                envModel.editingScript = nil
            }
        }
        .alert("Delete thread \"\(pendingDelete?.title ?? "")\"?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button("Cancel", role: .cancel) { pendingDelete = nil }
            Button("Delete", role: .destructive) {
                if let t = pendingDelete { Task { await store.deleteThread(t.id) } }
                pendingDelete = nil
            }
        } message: { Text("This permanently clears conversation history for this thread.") }
        .alert(pendingBulkDelete?.count ?? 0 > 1 ? "Delete \(pendingBulkDelete?.count ?? 0) threads?" : "Delete thread \"\(pendingBulkDelete.flatMap { ids in visibleThreads.first { $0.id == ids.first } ?? store.settledThreads.first { $0.id == ids.first } }?.title ?? "")\"?",
               isPresented: Binding(get: { pendingBulkDelete != nil }, set: { if !$0 { pendingBulkDelete = nil } })) {
            Button("Cancel", role: .cancel) { pendingBulkDelete = nil }
            Button("Delete", role: .destructive) {
                if let ids = pendingBulkDelete { sb.selection.subtract(ids); Task { for id in ids { await store.deleteThread(id) } } }
                pendingBulkDelete = nil
            }
        } message: { Text(pendingBulkDelete?.count ?? 0 > 1 ? "This permanently clears conversation history for these threads." : "This permanently clears conversation history for this thread.") }
        .onReceive(NotificationCenter.default.publisher(for: ArchiveSettingsPage.unarchiveNotification)) { n in sb.setArchived(n.object as? [String] ?? [], false) }
        .onReceive(NotificationCenter.default.publisher(for: ProjectsSettingsPage.togglePinNotification)) { n in if let id = n.object as? String { sb.toggleProjectPin(id) } }
        .onReceive(NotificationCenter.default.publisher(for: ScheduledSettingsPage.openThreadNotification)) { n in
            if let id = n.object as? String { showSettings = false; store.selectedThreadId = id }
        }
        .onReceive(NotificationCenter.default.publisher(for: T3SettingsView.openWelcomeNotification)) { _ in
            showSettings = false; showWelcome = true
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
        .onReceive(NotificationCenter.default.publisher(for: .fondationOpenInPreviewBrowser)) { _ in
            showRightPanel = true
            open(.browser)
        }
        // Menu T3 d'un lien de fichier / d'une image dans une réponse (FondationKit FileLinkCommands).
        .onReceive(NotificationCenter.default.publisher(for: .fondationFileLinkCommand)) { note in
            FileLinkCommandHandler.handle(note, store: store, openFile: { path in
                let root = store.activeProject?.rootPath ?? ""
                showRightPanel = true; open(.files)
                if let pid = store.activeProject?.id { Task { await store.readFile(projectId: pid, path: path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path) } }
            }, openDiff: { showRightPanel = true; open(.diff) }, openBrowser: { showRightPanel = true; open(.browser) })
        }
        .onAppear { installShellKeys() }
        .onChange(of: store.selectedThreadId) { old, new in
            if let old, old != new, !navigatingHistory { backStack.append(old); forwardStack.removeAll() }
            navigatingHistory = false
            if new != nil { page = nil }
            shellThreadChanged(from: old, to: new)
        }
        .onAppear { applyLaunchStateIfNeeded() }
        .onChange(of: store.isConnected) { _, _ in applyLaunchStateIfNeeded() }
        .onChange(of: store.shell?.activeThreads) { _, threads in
            let working = threads?.contains(where: { $0.runState.isWorking }) ?? false
            supervisor.updateKeepAwake(isWorking: working, enabled: store.settings?.keepAwakeWhileWorking ?? true)
            applyLaunchStateIfNeeded()
        }
    }

    /// Permet de figer un état d'écran pour les captures de parité (FONDATION_THREAD, FONDATION_SURFACE, FONDATION_ENV_CARD).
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
        if env["FONDATION_RIGHT"] == "0" { showRightPanel = false }
        if env["FONDATION_SETTINGS"] == "1" { showSettings = true }
        if let d = env["FONDATION_FLOAT_DEVICE"] { store.floatingDeviceId = d }
        if let q = env["FONDATION_SEARCH"] {
            searchActive = true; searchQuery = q
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { searchFocused = true }
            if !q.isEmpty { Task { await store.search(q) } }
        }
        if env["FONDATION_FLAT"] == "1" { flatOverride = true }
        if env["FONDATION_WELCOME"] == "1" || (!onboarded && (store.shell?.projects.isEmpty ?? true)) { showWelcome = true }
        if let pg = env["FONDATION_PAGE"] {
            page = MainPage(rawValue: pg)
            // La restauration du dernier fil (selectedThreadId) remet page à nil : réappliquer après.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { page = MainPage(rawValue: pg) }
        }
        if env["FONDATION_NEWTHREAD"] == "1" { store.selectedThreadId = nil; store.currentPage = nil; return }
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

    // ── Sidebar (structure T3, fond transparent macOS) ──
    // T3 récent : liste plate de cartes. Épinglés puis actifs (sans en-têtes hors glisser-déposer),
    // étagères Working / Snoozed / Settled poussées en bas, lignes fines pour Snoozed et Settled.

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Ligne titre : feux (système) + toggle + nom + navigation
            HStack(spacing: 2) {
                Spacer().frame(width: 82)
                T3IconButton(icon: .sidebarLeft, help: "Toggle sidebar (⌘B)") { showSidebar.toggle() }
                // T3 : le logo ramène à l'accueil (nouveau brouillon).
                Button { page = nil; startDraft() } label: {
                    Text("Fondation")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(T3.textStrong(scheme))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.leading, 2)
                }
                .buttonStyle(.plain)
                .help("Fondation home")
                .accessibilityLabel("Fondation home")
                Spacer(minLength: 4)
                ChromeIcon(symbol: "arrow.left", size: 12) { goBack() }
                    .disabled(backStack.isEmpty)
                    .opacity(backStack.isEmpty ? 0.4 : 1)
                    .help("Go back (⌘[)")
                ChromeIcon(symbol: "arrow.right", size: 12) { goForward() }
                    .disabled(forwardStack.isEmpty)
                    .opacity(forwardStack.isEmpty ? 0.4 : 1)
                    .help("Go forward (⌘])")
            }
            .frame(height: 52)
            .padding(.trailing, 10)

            sidebarSearchRow

            GeometryReader { geo in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        sidebarListContent
                    }
                    .frame(minHeight: geo.size.height, alignment: .top)
                }
                .scrollIndicators(.never)
            }

            // Pied : sur une page (PR, Issues, Usage), T3 affiche "Back" à la place des raccourcis.
            if columnPage != nil {
                HStack {
                    Button { page = nil } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.left").font(.system(size: 12))
                            Text("Back").font(T3.body)
                        }
                        .foregroundStyle(T3.text(scheme))
                        .padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])
                    Spacer()
                }
                .padding(.horizontal, 10)
                .frame(height: 46)
            } else {
            HStack(spacing: 4) {
                // T3 : boutons 32 x 32, icônes lucide 16 en 8B8B8B, pas de 36.
                T3IconButton(icon: .settings, size: 32, help: "Settings (⌘,)", restColor: T3.hex(0x8B8B8B)) { showSettings = true }
                if navPRs {
                    T3IconButton(icon: .pullRequests, size: 32, help: "Pull requests", restColor: T3.hex(0x8B8B8B)) { page = .pullRequests }
                }
                if navIssues {
                    T3IconButton(icon: .issues, size: 32, help: "Issues", restColor: T3.hex(0x8B8B8B)) { page = .issues }
                }
                if navUsage {
                    T3IconButton(icon: .usage, size: 32, help: "Usage (⌘U)", restColor: T3.hex(0x8B8B8B)) { page = .usage }
                }
                if let u = sb.undo {
                    SidebarUndoPill(undo: u) { runUndo() }.transition(.opacity)
                } else {
                    Spacer()
                }
                SidebarHealthFooter(store: store, onOpenProviders: { openSettings(.providers) },
                                    onRestartDaemon: { Task { await supervisor.ensureDaemonRunning() } })
            }
            .padding(.leading, 10)
            .padding(.trailing, 10)
            .frame(height: 46)
            }
        }
        .background {
            // Échap vide la multi-sélection (T3).
            if !sb.selection.isEmpty {
                Button("") { sb.selection = []; sb.anchorId = nil }.keyboardShortcut(.cancelAction).opacity(0)
            }
        }
        .animation(.easeOut(duration: 0.18), value: sb.undo?.id)
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { sidebarNow = $0 }
        // T3 (desktop) : déposer des dossiers sur la sidebar les ajoute comme projets.
        .onDrop(of: [.fileURL], isTargeted: nil) { addDroppedFolders($0) }
        .task { await runSidebarDropInject() }
    }

    /// Recherche + sélecteur de portée "Projects" + nouveau thread (T3 : 28 pt chacun, accolés).
    private var sidebarSearchRow: some View {
        HStack(spacing: 0) {
            if searchActive {
                HStack(spacing: 6) {
                    T3Icon(name: .search, size: 16, color: T3.fgMuted(scheme))
                    TextField("Search", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(T3.body)
                        .focused($searchFocused)
                        .accessibilityLabel("Search threads")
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
                            Image(systemName: "clock.arrow.circlepath").font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme))
                                .frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .help("Recent searches")
                    }
                    if !searchQuery.isEmpty {
                        Button { searchQuery = ""; searchFocused = true } label: {
                            T3Icon(name: .x, size: 12, color: T3.fgMuted(scheme)).frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help("Clear thread search")
                    }
                }
                .foregroundStyle(T3.text(scheme))
                .padding(.leading, 8).padding(.trailing, 4)
                .frame(height: 32)
                .background(T3.hex(0x161617), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(searchFocused ? T3.hex(0x4752A9) : T3.hex(0x303030), lineWidth: 1))
                .onChange(of: searchFocused) { _, f in if !f && searchQuery.isEmpty { searchActive = false } }
            } else {
                Button {
                    searchActive = true
                    DispatchQueue.main.async { searchFocused = true }
                } label: {
                    HStack(spacing: 8) {
                        T3Icon(name: .search, size: 16, color: T3.fgMuted(scheme))
                        Text("Search")
                            .font(.system(size: 14))
                            .foregroundStyle(T3.fgMuted(scheme))
                        Spacer()
                    }
                    .padding(.leading, 8)
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button { scopeOpen.toggle() } label: {
                Group {
                    if let p = scopedProject {
                        T3ProjectBadge(name: p.name, size: 16)
                    } else if sb.scope == "none" {
                        RoundedRectangle(cornerRadius: 3).strokeBorder(T3.fgMuted(scheme), style: StrokeStyle(lineWidth: 1.3, dash: [2, 2])).frame(width: 14, height: 14)
                    } else {
                        T3Icon(name: .folder, size: 16, color: scopeOpen ? T3.fg(scheme) : T3.fgMuted(scheme))
                    }
                }
                .frame(width: 28, height: 28)
                .background(scopeOpen ? Color.white.opacity(0.06) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Projects")
            .accessibilityLabel("Projects")
            .t3Popover(isPresented: $scopeOpen, id: "sidebar-scope", placement: .belowLeading, gap: 5) {
                ProjectScopeMenu(projects: store.shell?.projects ?? [], state: sb,
                                 onAddProject: { showAddProject = true },
                                 onProjectSettings: { _ in showSettings = true },
                                 onClose: { scopeOpen = false })
            }
            T3IconButton(icon: .newThread, help: "New thread (⌘N)") {
                // T3 : Maj-clic = nouveau thread dans le projet courant.
                if NSEvent.modifierFlags.contains(.shift), let pid = store.activeProject?.id { startDraft(projectId: pid) } else { startDraft() }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 48)
    }

    @ViewBuilder
    private var sidebarListContent: some View {
        if store.shell == nil {
            Text(store.isConnected ? "No projects" : "Connecting to fondationd…")
                .font(T3.small).foregroundStyle(T3.textMuted(scheme)).padding(17)
        } else if !searchQuery.isEmpty {
            let hits = sidebarSearchHits
            ForEach(hits) { cardRow($0) }
            let messageHits = store.searchResults.filter { h in !hits.contains { $0.id == h.threadId } }
            if !messageHits.isEmpty {
                sectionLabel("In messages")
                ForEach(messageHits.prefix(12)) { h in
                    if let t = visibleThreads.first(where: { $0.id == h.threadId }) {
                        Button { sb.rememberSearch(searchQuery); open(t) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(h.threadTitle).font(.system(size: 13, weight: .medium)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                                Text(h.snippet).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme)).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
                        }
                        .buttonStyle(T3RowButtonStyle())
                        .padding(.horizontal, 8)
                    }
                }
            }
            if hits.isEmpty && messageHits.isEmpty {
                Text("No matching threads").font(T3.small).foregroundStyle(T3.textMuted(scheme)).padding(17)
            }
        } else if boringSidebar && !flatOverride {
            // "Boring sidebar" (Labs T3) : épinglés en haut, puis dossiers par projet, Snoozed et Settled en dessous.
            draftRow
            ForEach(pinnedThreads) { cardRow($0) }
            ForEach(sidebarProjects.filter { p in sb.scope == "all" || sb.scope == p.id }) { project in
                projectSection(project, threads: activeThreads.filter { $0.projectId == project.id })
            }
            Spacer(minLength: 12)
            sidebarShelves
        } else {
            if store.shell != nil && sidebarProjects.isEmpty && pinnedThreads.isEmpty && activeThreads.isEmpty {
                // T3 : état vide sans projet, bouton "Add project".
                SidebarEmptyProjects { showAddProject = true }
            } else if pinnedThreads.isEmpty && activeThreads.isEmpty && workingThreads.isEmpty && snoozedThreads.isEmpty {
                Text(sb.scope == "all" ? "No threads yet" : "No threads in \(scopedProject?.name ?? "No project")")
                    .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                    .frame(maxWidth: .infinity).frame(height: 64)
                if sb.scope != "all" {
                    Button("Show all projects") { sb.scope = "all" }.buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme)).frame(maxWidth: .infinity)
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
        shelfHeader("Settled", count: Int(store.shell?.settledCount ?? UInt64(store.settledThreads.count)), expanded: showSettledDrawer) {
            showSettledDrawer.toggle()
            if showSettledDrawer { Task { await store.refreshSettledThreads() } }
        }
        .onDrop(of: [.text], isTargeted: nil) { dropThread($0, onto: nil, section: "settled") }
        // An open Settled drawer follows settles made elsewhere (auto-settle, another client) live.
        .task(id: store.shell?.settledCount) { if showSettledDrawer { await store.refreshSettledThreads() } }
        .task(id: store.shell != nil) { await sb.migrateLegacyAutoSettleOptOut(store) }
        if showSettledDrawer {
            let settled = store.settledThreads.filter { inScope($0) }
            if settled.isEmpty {
                Text("No settled threads").font(T3.small).foregroundStyle(T3.textMuted(scheme)).padding(.horizontal, 18).frame(height: 30)
            }
            ForEach(settled.prefix(sections.settledLimit)) { slimRow($0, kind: .settled) }
            SettledMoreRow(state: sections, loaded: settled.count,
                           total: max(settled.count, Int(store.shell?.settledCount ?? 0))) {
                await SidebarSectionState.loadSettled(store)
            }
        }
    }

    private func shelfHeader(_ title: String, count: Int, expanded: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack {
                Text(title).font(T3.small)
                Spacer()
                Text("\(count)").font(T3.small)
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(T3.text(scheme))
            .padding(.horizontal, 18)
            .frame(height: 33)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sectionLabel(_ t: String, target: Bool = false) -> some View {
        Text(t).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).frame(height: 26)
            .background(target ? T3.fg(scheme).opacity(0.04) : .clear)
    }

    /// En-tête de groupe T3 (SidebarThreadGroup) : repli, nom, compte, menu "Group actions".
    private func groupHeader(_ name: String, threads: [ThreadSummary]) -> some View {
        let collapsed = collapsedGroups.contains(name)
        let ids = threads.map(\.id)
        return HStack(spacing: 6) {
            Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .semibold))
            Text(name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
            Text("\(threads.count)").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
            Spacer()
            Menu { groupMenu(name, ids: ids) } label: {
                T3Icon(name: .more, size: 14, color: T3.fgMuted(scheme)).frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Group actions for \(name)")
        }
        .foregroundStyle(T3.text(scheme))
        .padding(.leading, 18).padding(.trailing, 12).frame(height: 30)
        .contentShape(Rectangle())
        .onTapGesture { if collapsed { collapsedGroups.remove(name) } else { collapsedGroups.insert(name) } }
        .contextMenu { groupMenu(name, ids: ids) }
        // T3 : déposer un thread sur l'en-tête d'un groupe l'y range.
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
        Button("New thread in group") { startDraft(projectId: threads.first?.projectId) }
        let allPinned = threads.allSatisfy { $0.pinned == true }
        Button(allPinned ? "Unpin group" : "Pin group") { setPinned(ids, !allPinned) }
        Button("Settle group") { settle(ids) }
        // T3 : "Wake group" quand le groupe contient des threads en snooze.
        let sleeping = visibleThreads.filter { $0.groupName == name && isSnoozed($0) }
        if !sleeping.isEmpty { Button("Wake group") { sleeping.forEach { wake($0.id) } } }
        Menu("Snooze group") { snoozeChoices(ids) }
        Divider()
        Button("Rename group") { groupDialog = GroupDialogState(ids: ids, renaming: name) }
        Button("Ungroup threads") { Task { for id in ids { await SidebarAPI.setGroup(store.baseURL, id, "") }; await store.refreshShell() } }
    }

    // ── Données de la sidebar ──

    /// Page affichée dans la colonne centrale. Usage est une modale (overlay), pas une page de colonne.
    private var columnPage: MainPage? { page == .usage ? nil : page }

    private var visibleThreads: [ThreadSummary] {
        (store.shell?.activeThreads ?? []).filter { $0.isSideChat != true && !sb.archived.contains($0.id) }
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
    /// Réveillé d'un snooze et pas encore vu : badge "Woke" (T3).
    private func isWoke(_ t: ThreadSummary) -> Bool { (t.snoozedUntilMs ?? .max) <= nowMs }

    private var scopedThreads: [ThreadSummary] { visibleThreads.filter(inScope) }
    private var snoozedThreads: [ThreadSummary] {
        scopedThreads.filter(isSnoozed).sorted { ($0.snoozedUntilMs ?? 0) < ($1.snoozedUntilMs ?? 0) }
    }
    private var workingThreads: [ThreadSummary] {
        workingSection && !(boringSidebar && !flatOverride) ? scopedThreads.filter { !isSnoozed($0) && $0.runState.isWorking && $0.pinned != true } : []
    }
    private var pinnedThreads: [ThreadSummary] {
        sb.orderPinned(scopedThreads.filter { !isSnoozed($0) && $0.pinned == true })
    }
    /// Avec la section Working active, les threads en cours quittent la liste principale (comportement T3).
    private var activeThreads: [ThreadSummary] {
        let working = Set(workingThreads.map(\.id))
        return sb.orderActive(scopedThreads.filter { !isSnoozed($0) && $0.pinned != true && !working.contains($0.id) })
    }
    /// Actifs regroupés : un groupe apparaît à la place de son thread le plus récent.
    private var groupedActive: [(key: String, group: String?, threads: [ThreadSummary])] { grouped(activeThreads) }
    private func grouped(_ active: [ThreadSummary]) -> [(key: String, group: String?, threads: [ThreadSummary])] {
        var out: [(key: String, group: String?, threads: [ThreadSummary])] = []
        var seen = Set<String>()
        for t in active {
            if let g = t.groupName, !g.isEmpty, g != "subagents" {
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

    /// T3 NoProjectsHero : aucun projet et aucun brouillon "sans projet" démarré.
    private var showNoProjectsHero: Bool { store.shell != nil && sidebarProjects.isEmpty && draftProjectId == nil && store.selectedThreadId == nil && columnPage == nil }

    private var sidebarProjects: [Project] {
        let ps = (store.shell?.projects ?? []).filter { !$0.isNoProject }
        switch projectOrder {
        case "created_at": return ps
        case "manual": return ManualProjectOrder.apply(ps, csv: manualProjectOrder)
        default: return ps.sorted { $0.updatedAtMs > $1.updatedAtMs }
        }
    }

    private var sidebarSearchHits: [ThreadSummary] {
        let q = searchQuery.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let names = Dictionary(uniqueKeysWithValues: (store.shell?.projects ?? []).map { ($0.id, $0.name) })
        return scopedThreads.filter {
            $0.title.localizedCaseInsensitiveContains(q) || (names[$0.projectId] ?? "").localizedCaseInsensitiveContains(q)
        }
        .sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    private func open(_ thread: ThreadSummary) {
        snoozes.markRead(thread.id)
        Task {
            await store.loadThread(thread.id)
            await store.refreshProjectContext(projectId: thread.projectId)
            await store.refreshGit(projectId: thread.projectId)
        }
    }

    /// Clic de ligne T3 : ⌘-clic ajoute/retire de la sélection, Maj-clic étend la plage, clic simple ouvre.
    private func rowClick(_ thread: ThreadSummary) {
        hoverCardId = nil
        let flags = NSEvent.modifierFlags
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
        Task {
            for id in ids { await store.updateThread(threadId: id, pinned: pinned) }
        }
        if !pinned {
            sb.notify("Unpinned", count: ids.count) { [store] in for id in ids { await store.updateThread(threadId: id, pinned: true) } }
        }
    }

    private func settle(_ ids: [String]) {
        Task { for id in ids { await store.settleThread(id, settled: true) } }
        sb.selection.subtract(ids)
        sb.notify("Settled", count: ids.count) { [store] in for id in ids { await store.settleThread(id, settled: false) } }
    }

    private func snooze(_ ids: [String], until: Date) {
        let base = store.baseURL
        Task { for id in ids { await SidebarAPI.snooze(base, id, until: until) }; await store.refreshShell() }
        sb.selection.subtract(ids)
        sb.notify("Snoozed", count: ids.count) { [store] in
            for id in ids { await SidebarAPI.snooze(base, id, until: nil) }
            await store.refreshShell()
        }
    }

    private func wake(_ id: String) {
        Task { await SidebarAPI.snooze(store.baseURL, id, until: nil); await store.refreshShell() }
    }

    private func archive(_ ids: [String]) {
        sb.setArchived(ids, true)
        sb.selection.subtract(ids)
        if let cur = store.selectedThreadId, ids.contains(cur) { store.selectedThreadId = nil; store.currentPage = nil }
        sb.notify("Archived", count: ids.count) { [sb] in sb.setArchived(ids, false) }
    }

    private func regenerateTitles(_ ids: [String]) {
        let base = store.baseURL
        sb.regenerating.formUnion(ids)
        Task {
            for id in ids {
                let current = visibleThreads.first { $0.id == id }?.title
                if let t = await SidebarAPI.suggestedTitle(base, id) {
                    if t == current { ToastCenter.shared.show(.info, "Title kept", description: "The current title already fits this thread.") }
                    else { await store.updateThread(threadId: id, title: t) }
                }
                sb.regenerating.remove(id)
            }
        }
    }

    private func setGroup(_ ids: [String], _ name: String) {
        Task { for id in ids { await SidebarAPI.setGroup(store.baseURL, id, name) }; await store.refreshShell() }
    }

    private func runUndo() {
        guard let u = sb.undo else { return }
        sb.undo = nil
        Task { await u.run() }
    }

    /// Glisser-déposer T3 : réordonner les épinglés, épingler/désépingler, déposer sur Settled pour régler.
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
            sb.movePinned(id, before: target, current: pinnedThreads.map(\.id))
            if t.pinned != true { Task { await store.updateThread(threadId: id, pinned: true) } }
        case "settled":
            settle([id])
        default:
            if t.pinned == true { setPinned([id], false) }
            else if target != id { sb.moveActive(id, before: target, current: activeThreads.map(\.id)) }
        }
    }

    // ── Lignes ──

    /// Carte T3 (82 pt) : projet + statut/âge, titre, machine. Survol : Snooze + Settle (et Unpin si épinglé).
    @ViewBuilder
    private func cardRow(_ thread: ThreadSummary) -> some View {
        let selected = store.selectedThreadId == thread.id || sb.selection.contains(thread.id)
        let hovered = hoveredThreadId == thread.id
        let projectName = store.shell?.projects.first(where: { $0.id == thread.projectId })?.name ?? "No project"
        // Mise en page T3 (Settings > Appearance > Sidebar thread rows > Customize) : SidebarRowLayout.swift.
        SidebarCardLines(layout: SidebarRowLayout.decode(sidebarRowLayoutJSON), content: SidebarCardContent(
            projectIcon: AnyView(ProjectBadge(name: projectName)),
            projectName: projectName,
            title: { wrap in AnyView(
                    HStack(spacing: 6) {
                        if snoozes.isUnread(thread.id) {
                            Circle().fill(T3.working).frame(width: 6, height: 6).help("Unread")
                        }
                        if renamingThreadId == thread.id {
                            TextField("Thread title", text: $renameText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 14))
                                .focused($renameFocused)
                                .onSubmit { commitRename(thread) }
                                .onExitCommand { renamingThreadId = nil }
                        } else {
                            Text(sb.regenerating.contains(thread.id) ? "Regenerating…" : thread.title)
                                .font(.system(size: 14, weight: snoozes.isUnread(thread.id) ? .semibold : .regular))
                                .foregroundStyle(T3.textStrong(scheme))
                                .lineLimit(wrap ? 2 : 1)
                        }
                    }
            ) },
            environment: Host.current().localizedName ?? store.shell?.environment.name ?? "This machine",
            branch: thread.branch,
            agent: AnyView(AgentLogo(id: store.providers.first { $0.instanceId == thread.providerInstanceId }?.driverKind ?? thread.providerInstanceId, label: thread.providerInstanceId, size: 12)),
            subagents: (store.shell?.activeThreads ?? []).filter { $0.parentThreadId == thread.id && $0.runState.isWorking }.count,
            time: AnyView(HStack(spacing: 7) {
                        // T3 : le bouton "Woke" garde sa place au survol, les actions s'ajoutent à côté.
                        if isWoke(thread) {
                            Button { wake(thread.id) } label: {
                                HStack(spacing: 4) { Image(systemName: "alarm").font(.system(size: 11)); Text("Woke").font(.system(size: 12.5, weight: .medium)) }
                                    .foregroundStyle(FondationPalette.amber)
                            }
                            .buttonStyle(.plain).help("Dismiss Woke notification")
                        }
                        if hovered && renamingThreadId != thread.id {
                            HStack(spacing: 2) {
                                if thread.pinned == true {
                                    rowAction("pin.slash", "Unpin thread") { setPinned([thread.id], false) }
                                }
                                Menu { snoozeChoices([thread.id]) } label: {
                                    Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme)).frame(width: 22, height: 18).contentShape(Rectangle())
                                }
                                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                                .help("Snooze thread")
                                rowAction("checkmark.circle", "Settle thread") { settle([thread.id]) }
                            }
                        } else if isWoke(thread) {
                            EmptyView()
                        } else {
                            HStack(spacing: 5) {
                                if thread.pinned == true {
                                    Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(T3.textMuted(scheme)).help("Pinned")
                                }
                                // T3 : indicateur de pression mémoire sur les threads qui tournent.
                                if thread.runState.isWorking && HostHealth.shared.pressure {
                                    let msg = "Using \(store.shell?.environment.rssMegabytes ?? "memory") while this machine is low on memory. Stopping it helps the rest."
                                    Image(systemName: "memorychip").font(.system(size: 10)).foregroundStyle(FondationPalette.amber)
                                        .help(msg).accessibilityLabel(msg)
                                }
                                ThreadStatusLabel(thread: thread)
                            }
                        }
            })
        ))
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(selected ? T3.selectedRow(scheme) : (hovered ? T3.fg(scheme).opacity(0.04) : .clear))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { startRename(thread) }
        .onTapGesture { rowClick(thread) }
        // T3 : la ligne est un bouton "<titre>, <projet>" (ex. "…, No project") pour l'accessibilité.
        .background {
            Button { rowClick(thread) } label: { Color.clear }
                .buttonStyle(.plain)
                .accessibilityLabel("\(thread.title), \(projectName)")
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 2)
        .modifier(ThreadHoverPreview(thread: thread, hovered: $hoveredThreadId, card: $hoverCardId, suppressed: renamingThreadId == thread.id || draggingThreadId != nil, projectName: projectName, base: store.baseURL))
        .overlay { ShellMenuArea(items: { rowSMItems(thread) }) }
        .onDrag {
            draggingThreadId = thread.id
            return NSItemProvider(object: thread.id as NSString)
        }
        .onDrop(of: [.text], isTargeted: nil) { dropThread($0, onto: thread, section: thread.pinned == true ? "pinned" : "active") }
    }

    enum SlimKind { case snoozed, settled, grouped }

    /// Ligne fine T3 (36 pt) des étagères Snoozed / Settled.
    @ViewBuilder
    private func slimRow(_ thread: ThreadSummary, kind: SlimKind) -> some View {
        let selected = store.selectedThreadId == thread.id || sb.selection.contains(thread.id)
        let hovered = hoveredThreadId == thread.id
        HStack(spacing: 6) {
            Text(thread.title)
                .font(T3.body)
                .foregroundStyle(selected ? T3.textStrong(scheme) : T3.textMuted(scheme))
                .lineLimit(1)
                .accessibilityLabel("\(thread.title), \(store.shell?.projects.first { $0.id == thread.projectId }?.name ?? "No project")")
            Spacer(minLength: 6)
            switch kind {
            case .snoozed:
                if hovered {
                    rowAction("sunrise", "Wake thread now") { wake(thread.id) }
                } else if let ms = thread.snoozedUntilMs {
                    HStack(spacing: 4) { Image(systemName: "clock").font(.system(size: 10)); Text(sidebarWakeLabel(ms)) }
                        .font(.system(size: 12)).foregroundStyle(T3.working)
                }
            case .settled:
                if hovered {
                    rowAction("checkmark.circle", "Un-settle thread") { Task { await store.settleThread(thread.id, settled: false) } }
                } else {
                    Text(T3.relative(thread.settledAtMs ?? thread.updatedAtMs)).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                }
            case .grouped:
                if hovered && renamingThreadId != thread.id {
                    GroupedRowHoverActions(snooze: { snoozeChoices([thread.id]) }, settle: { settle([thread.id]) })
                } else {
                    ThreadStatusLabel(thread: thread)
                }
            }
        }
        .padding(.leading, kind == .grouped ? 36 : 10)
        .padding(.trailing, 10)
        .frame(height: 34)
        .background(selected ? T3.selectedRow(scheme) : (hovered ? T3.fg(scheme).opacity(0.04) : .clear))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { if kind == .settled { open(thread) } else { rowClick(thread) } }
        .padding(.horizontal, 8)
        .modifier(ThreadHoverPreview(thread: thread, hovered: $hoveredThreadId, card: $hoverCardId, suppressed: false,
                                     projectName: store.shell?.projects.first(where: { $0.id == thread.projectId })?.name ?? "No project", base: store.baseURL))
        .overlay { ShellMenuArea(items: { rowSMItems(thread) }) }
    }

    @ViewBuilder
    private func projectSection(_ project: Project, threads: [ThreadSummary]) -> some View {
        let collapsed = collapsedProjects.contains(project.id)
        Button {
            if collapsed { collapsedProjects.remove(project.id) } else { collapsedProjects.insert(project.id) }
        } label: {
            HStack(spacing: 8) {
                ProjectBadge(name: project.name)
                Text(project.name)
                    .font(T3.body)
                    .foregroundStyle(T3.text(scheme))
                    .lineLimit(1)
                Spacer()
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(T3.textMuted(scheme))
            }
            .padding(.leading, 17)
            .padding(.trailing, 20)
            .frame(height: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("New thread in \(project.name)")
        .modifier(ProjectReorderModifier(projectId: project.id, visible: sidebarProjects.map(\.id), enabled: projectOrder == "manual"))
        .contextMenu {
            Button("New thread") { startDraft(projectId: project.id) }
            Button("Copy path") { copy(project.rootPath) }
            Button(sb.isProjectPinned(project.id) ? "Unpin project" : "Pin project") { sb.toggleProjectPin(project.id) }
            Button("Project settings") { showSettings = true }
        }

        if !collapsed {
            // T3 : 6 threads par dossier, puis "Show N more" / "Show less".
            let expanded = sections.expandedProjects.contains(project.id)
            ForEach(expanded ? threads : Array(threads.prefix(SidebarSectionState.folderLimit))) { slimRow($0, kind: .grouped) }
            ProjectFolderMoreRow(state: sections, projectId: project.id, hidden: max(0, threads.count - SidebarSectionState.folderLimit))
        }
    }

    private func rowAction(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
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
            Button { if let d = opt.t3Target() { snooze(ids, until: d) } } label: {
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
        // T3 : un titre vide est refusé, le champ reste ouvert.
        guard !t.isEmpty else { NSSound.beep(); return }
        renamingThreadId = nil
        guard t != thread.title else { return }
        Task { await store.updateThread(threadId: thread.id, title: t) }
    }

    private func requestDelete(_ ids: [String]) {
        if confirmDelete { pendingBulkDelete = ids } else { Task { for id in ids { await store.deleteThread(id) } } }
    }

    // ── Colonne centrale ──

    private var chatColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !showSidebar {
                    Spacer().frame(width: 76)
                    ChromeIcon(symbol: "sidebar.left", size: 13) { showSidebar.toggle() }
                }
                if columnPage == nil, let project = store.activeProject {
                    // T3 : le fil d'Ariane projet ouvre les réglages du projet ; "+" = nouveau thread dans ce projet.
                    Button { openSettings(.projects) } label: {
                        HStack(spacing: 6) {
                            T3ProjectBadge(name: project.name)
                            Text(project.name)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(T3.fgMuted(scheme))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Project settings")
                    .accessibilityLabel("Project settings for \(project.name)")
                    if store.selectedThreadId != nil {
                        Button { startDraft(projectId: project.id) } label: {
                            T3Icon(name: .plus, size: 13, color: T3.fgMuted(scheme)).frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("New thread in \(project.name)")
                        .accessibilityLabel("New thread in \(project.name)")
                    }
                    Text("/")
                        .font(.system(size: 14))
                        .foregroundStyle(T3.fgMuted(scheme))
                        .padding(.horizontal, 4)
                }
                if let t = store.selectedThread, columnPage == nil {
                    // T3 : fil d'Ariane parent quand le thread est un sous-agent ou une branche.
                    if let pid = t.parentThreadId, let parent = store.shell?.activeThreads.first(where: { $0.id == pid }) {
                        Button { open(parent) } label: {
                            Text(parent.title).font(.system(size: 14, weight: .medium)).foregroundStyle(T3.fgMuted(scheme)).lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .help("Open parent thread: \(parent.title)")
                        .accessibilityLabel("Open parent thread: \(parent.title)")
                        Text("/").font(.system(size: 14)).foregroundStyle(T3.fgMuted(scheme)).padding(.horizontal, 4)
                    }
                    if headerRenaming {
                        TextField("Thread title", text: $renameText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 14, weight: .medium))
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
                            // T3 : perdre le focus enregistre aussi (titre vide : abandon).
                            .onChange(of: renameFocused) { was, now in
                                guard was, !now, headerRenaming else { return }
                                let v = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                                headerRenaming = false
                                if !v.isEmpty, v != t.title { Task { await store.updateThread(threadId: t.id, title: v) } }
                            }
                            .accessibilityLabel("Rename thread")
                    } else {
                        // Barre de titre : un bouton reçoit le clic ; clic simple = menu (après le délai de double-clic),
                        // double-clic = renommage, clic droit = même menu (ShellRightClick).
                        Button { ShellClickTimer.shared.click(single: { ShellMenu.popUpAtMouse(threadSMItems(t)) },
                                                              double: { renameText = t.title; headerRenaming = true }) } label: {
                            Text(t.title).font(.system(size: 14, weight: .medium)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                                .fixedSize()
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Thread actions")
                        .onHover { inside in ShellRightClick.shared.provider = inside ? { threadSMItems(t) } : nil }
                            .help("Thread actions")
                    }
                    if !headerRenaming, let origin = ThreadLinkBadge.label(for: t.linkOrigin) { ThreadLinkBadge(origin: origin) }
                    if !headerRenaming, t.linkOrigin == "fork" { MacMergeBackButton(store: store, thread: t) { open($0) } } // T3 "Merge back to <parent>"
                } else {
                    MainPageTitle(title: showNoProjectsHero ? "" : columnPage?.title ?? "New thread", isPullRequests: columnPage == .pullRequests && !showNoProjectsHero)
                }
                Spacer()
                if columnPage == nil && !showNoProjectsHero {
                    T3IconButton(icon: .panelList, active: showEnvCard, help: "Toggle thread details panel (⌘⇧B)") {
                        showEnvCard.toggle()
                        if showEnvCard, let pid = store.activeProject?.id { Task { await store.refreshGit(projectId: pid) } }
                    }
                }
                if !showRightPanel && !showNoProjectsHero {
                    // Sur les pages PR / Issues, T3 n'affiche que le bouton du panneau droit.
                    if columnPage == nil {
                        T3IconButton(icon: .panelBottom, help: "Toggle terminal drawer (⌘J)") { toggleTerminal() }
                    }
                    T3IconButton(icon: .panelRight, help: "Toggle right panel (⌘⌥B)") { showRightPanel = true }
                }
            }
            .padding(.leading, 20)
            .padding(.trailing, 12)
            .frame(height: 52)

            ZStack(alignment: .topTrailing) {
                if let page = columnPage {
                    Group {
                        switch page {
                        case .pullRequests: PullRequestsPage(store: store, onAddProject: { showAddProject = true })
                        case .issues: IssuesPage(store: store, onAddProject: { showAddProject = true }, onStartThread: { iss in
                            Task {
                                let tid = await store.createThread(projectId: iss.projectId, title: "#\(iss.issue.number) \(iss.issue.title)")
                                await store.sendTurn(text: "Fix issue #\(iss.issue.number) (\(iss.issue.url)): \(iss.issue.title)", threadId: tid)
                            }
                        })
                        case .usage: EmptyView()
                        case .workflows: WorkflowsPage(store: store)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Les fonds des pages débordent dans la zone sûre du titre et masquaient l'en-tête.
                    .clipped()
                } else if store.selectedThreadId == nil {
                    if showNoProjectsHero { NoProjectsHero(onAdd: { showAddProject = true }, onStartWithout: startDraftWithoutProject) } else { newThreadView }
                } else if store.shell != nil, store.selectedThread == nil,
                          let sid = store.selectedThreadId, !store.settledThreads.contains(where: { $0.id == sid }) {
                    // T3 : thread introuvable dans les environnements connectés.
                    ThreadUnavailableView(onOpenEnvironments: { openSettings(.environments) })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    GeometryReader { geo in
                        let (left, width) = newThreadColumn(full: geo.size.width)
                        VStack(spacing: 0) {
                            if showFind { findBar }
                            timeline(left: left, width: width)
                            ThreadBannerStack(store: store, state: banners, children: childThreads,
                                              onOpenItem: { id in scrollTarget = id },
                                              onOpenThread: { open($0) },
                                              onOpenSettings: { openSettings($0) })
                                .frame(width: width)
                                .padding(.leading, left)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.bottom, 6)
                            ComposerShell(cx: cx, store: store, width: width, prompt: $promptText) { composerCore() }
                                .frame(width: width)
                                .padding(.leading, left)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.bottom, 20)
                        }
                    }
                }

                if showEnvCard && columnPage == nil && !showNoProjectsHero {
                    environmentCard
                        .padding(.top, 12)
                        .padding(.trailing, 12)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let dev = store.floatingDeviceId {
                    FloatingDeviceView(store: store, deviceId: dev)
                        .padding(.trailing, 12)
                        .padding(.bottom, 13)
                }
            }
            .modifier(ComposerDropTarget(cx: cx, store: store, attachments: $pendingAttachments, prompt: $promptText))
        }
    }

    private var findMatches: [String] {
        let q = findText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let items = store.currentPage?.items else { return [] }
        return items.filter { $0.searchableText.localizedCaseInsensitiveContains(q) }.map(\.id)
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(T3.textMuted(scheme))
            TextField("Find in thread", text: $findText)
                .textFieldStyle(.plain)
                .onSubmit { findIndex += 1 }
                .onExitCommand { showFind = false; findText = "" }
            Text(findMatches.isEmpty ? "0/0" : "\(findIndex % findMatches.count + 1)/\(findMatches.count)")
                .font(T3.small).foregroundStyle(T3.textMuted(scheme))
            rowAction("chevron.up", "Previous match") { findIndex = max(0, findIndex - 1 + max(findMatches.count, 1)) }
            rowAction("chevron.down", "Next match") { findIndex += 1 }
            rowAction("xmark", "Close find") { showFind = false; findText = "" }
        }
        .padding(.horizontal, 12).frame(height: 34)
        .background(T3.cardBg(scheme))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(T3.cardBorder(scheme)))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 48).padding(.top, 6)
    }

    /// T3 : la colonne des messages suit exactement celle du composer (même bord gauche, même largeur, retrait 4).
    private func timeline(left: CGFloat, width: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                ZStack(alignment: .topLeading) {
                    if let items = store.currentPage?.items, items.count > 2 {
                        TimelineMinimapView(items: items) { itemId in
                            withAnimation { proxy.scrollTo(itemId, anchor: .center) }
                        }
                        .frame(width: 16)
                        .padding(.leading, 28)
                        .padding(.top, 440)
                    }

                    LazyVStack(alignment: .leading, spacing: 18) {
                        if let page = store.currentPage {
                            if page.hasEarlier, let gap = page.gapBeforeOrdinal {
                                Button("Load earlier turns") {
                                    Task { await store.loadThread(page.thread.id, includeDiff: false, beforeOrdinal: gap) }
                                }
                                .buttonStyle(.plain)
                                .font(T3.small)
                                .foregroundStyle(T3.textMuted(scheme))
                                .frame(maxWidth: .infinity)
                            }
                            TimelineThreadHeader(store: store, page: page) { if !openTabs.contains(.terminal) { openTabs.append(.terminal) }; rightSurface = .terminal; showRightPanel = true }
                            let workingRun = page.thread.runState.isWorking ? page.thread.runState.runId : nil
                            ForEach(TimelineBlock.build(page.items, workingRunId: workingRun)) { block in
                                TimelineGapRow(store: store, block: block, items: page.items, threadId: page.thread.id)
                                switch block {
                                case .item(let item):
                                    row(item, threadId: page.thread.id).id(item.id)
                                case .work(_, let items, let dur, let running):
                                    WorkedForRow(items: items, durationMs: dur, running: running) { it in
                                        AnyView(row(it, threadId: page.thread.id).id(it.id))
                                    }
                                }
                            }
                            TimelineCompactingFooter(thread: page.thread)
                        } else {
                            emptyState
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(width: max(0, width - 8), alignment: .leading)
                    .padding(.leading, left + 4)
                    .padding(.vertical, 16)
                    .environment(\.timelineMachines, store.peers.map { TimelineMachine(id: $0.environmentId, label: $0.name, linked: true) })
                    .environment(\.timelineWorkingRunId, TimelineDebug.workingRunId(store.currentPage))
                    .environment(\.timelineRetryWorkspace, store.retryWorkspaceAction)
                    .environment(\.timelineAssetLoader, { await store.downloadAssetForPreview($0) })
                    .environment(\.timelineStore, store)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: store.currentPage?.items.count) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: findIndex) { _, i in
                if !findMatches.isEmpty { withAnimation { proxy.scrollTo(findMatches[i % findMatches.count], anchor: .center) } }
            }
            .onChange(of: findText) { _, _ in
                findIndex = 0
                if let f = findMatches.first { withAnimation { proxy.scrollTo(f, anchor: .center) } }
            }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            // Bannières "Open approval" / "Open question" : défilement jusqu'à l'élément.
            .onChange(of: scrollTarget) { _, id in
                guard let id else { return }
                withAnimation { proxy.scrollTo(id, anchor: .center) }
                scrollTarget = nil
            }
            .modifier(TimelineExtras(proxy: proxy, store: store))
        }
    }

    /// Écran "nouveau thread" de T3 : question centrée, composer centré, ligne de contexte dessous.
    private var draftProject: Project? {
        if let id = draftProjectId, let p = store.shell?.projects.first(where: { $0.id == id }) { return p }
        return store.activeProject
    }

    private var newThreadView: some View {
        let project = draftProject
        return GeometryReader { geo in
            // T3 : largeur max 736, centrée ; si la carte environnement chevauche, le bloc se cale à 32 pt à sa gauche.
            let (left, width) = newThreadColumn(full: geo.size.width)
            // Bloc (titre 36 + 8 + sous-titre 24 + 16 + composer 112 + ligne 32) : haut du titre à 367 pt pour 1061 pt.
            let top = max(24, (geo.size.height - 228) / 2 - 49.5)
            VStack(spacing: 0) {
                if cx.triage { TriageDraftHero() } else {
                HStack(spacing: 0) {
                    if project?.isNoProject == true {
                        Text("What should we work on")
                    } else {
                    Text(project == nil ? "What should we build" : "What should we build in ")
                    }
                    if let project, !project.isNoProject {
                        DraftProjectPicker(project: project, projects: sidebarProjects,
                                           onPick: { draftProjectId = $0 }, onAdd: { showAddProject = true },
                                           onStartWithout: startDraftWithoutProject)
                    }
                    Text("?")
                }
                .font(.system(size: 30))
                .kerning(-0.75)
                .foregroundStyle(T3.fg(scheme))
                .frame(height: 36)
                .padding(.bottom, 8)
                NoProjectSubtitle(project: project, projects: sidebarProjects, shortcut: shortcutGlyph("chat.newWithoutProject"),
                                  onPick: { draftProjectId = $0 }, onStartWithout: startDraftWithoutProject, onAdd: { showAddProject = true })
                    .frame(height: 24)
                    .padding(.bottom, 16)
                }

                ComposerShell(cx: cx, store: store, width: width, prompt: $promptText, newThread: true) { composerCore(newThread: true) }

                HStack(spacing: 4) {
                    WorkspaceMenuButton(useWorktree: $useWorktree, previous: store.previousWorktree(projectId: draftProject?.id))
                        .task(id: draftProject?.id) {
                            guard let pid = draftProject?.id else { draftRepositories = []; return }
                            draftRepositories = (try? await CloneToMachineAPI.repositories(base: store.baseURL, projectId: pid)) ?? []
                        }
                    // T3 : "Repositories in the new worktree" pour un projet à plusieurs dépôts, en New worktree.
                    if useWorktree, let pid = draftProject?.id, draftRepositories.count > 1 {
                        WorktreeRepositoriesButton(projectId: pid, choices: draftRepositories)
                    }
                    Spacer(minLength: 4)
                    Button { showBranchPicker.toggle() } label: {
                        ComposerFooterLabel(icon: .branch, text: store.gitStatus?.branch ?? "main", active: showBranchPicker)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Branch: \(store.gitStatus?.branch ?? "main")")
                    .t3Popover(isPresented: $showBranchPicker, id: "newBranch", placement: .aboveTrailing) { branchPicker }
                    PermissionsMenuButton(mode: permissionBinding)
                }
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .frame(height: 32)
            }
            .frame(width: width)
            .padding(.leading, left)
            .padding(.top, top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func newThreadColumn(full: CGFloat) -> (CGFloat, CGFloat) {
        let cardLeft = full - 12 - 280
        var width = min(736, full - 96)
        var left = (full - width) / 2
        if showEnvCard, left + width > cardLeft - 32 {
            let right = cardLeft - 32
            width = max(320, min(736, right - 48))
            left = right - width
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
            onSwitch: { b in showBranchPicker = false; showEnvBranchPicker = false; if let pid = draftProject?.id { Task { await store.switchBranch(projectId: pid, name: b) } } },
            onCreate: { b in showBranchPicker = false; showEnvBranchPicker = false; if let pid = draftProject?.id { Task { await store.createBranch(projectId: pid, name: b) } } }
        )
    }

    private var chatMaxWidth: CGFloat {
        switch chatWidth {
        case "compact": return 600
        case "wide": return 900
        case "full": return .infinity
        default: return 698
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

    private var emptyState: some View {
        VStack(spacing: 8) {
            Text("Start a new thread")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(T3.textStrong(scheme))
            Text("Ask anything. @ files, $ skills, / commands")
                .font(T3.body)
                .foregroundStyle(T3.textMuted(scheme))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 220)
    }

    private func row(_ item: TurnItem, threadId: String) -> TurnItemRow {
        TurnItemRow(
            item: item,
            liveCommandOutput: item.kind.commandId.flatMap { store.commandOutputs[$0] },
            callbacks: TurnItemCallbacks(
                onApprove: { reqId, mode, fb in Task { await store.respondApproval(requestId: reqId, mode: mode, feedback: fb) } },
                onAnswerQuestion: { reqId, ans in Task { await store.respondUserInput(requestId: reqId, answer: ans) } },
                onSubmitSecret: { reqId, secret, keychain in Task { await store.respondSecret(requestId: reqId, secretValue: secret, saveToKeychain: keychain) } },
                onApprovePlan: { itemId, approved, fb in Task { await store.approvePlan(itemId: itemId, approved: approved, feedback: fb) } },
                onRollbackCheckpoint: { cpId in Task { await store.rollbackCheckpoint(threadId: threadId, checkpointId: cpId) } },
                onOpenChildThread: { cid in Task { await store.loadThread(cid) } },
                onOpenDiffFile: { _ in open(.diff) },
                onFetchCommandOutput: { cid in Task { await store.fetchCommandOutput(commandId: cid) } },
                onSpeakText: { txt in voice.speak(txt) },
                onEditFromHere: { req in promptText = req.text; Task { await store.editFromHere(req) } },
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
                // App MCP (T3) : "Send this message" accepté = message du thread, provider du thread conservé.
                onSendMessage: { text in Task { await store.sendTurn(text: text, threadId: threadId) } }
            )
        )
    }

    // ── Composer T3 ──

    private var modelLabel: String {
        if let m = store.selectedThread?.modelId, !m.isEmpty { return m }
        if let p = store.providers.first(where: { $0.instanceId == (store.selectedThread?.providerInstanceId ?? selectedProvider) }) {
            return p.defaultModel ?? p.label
        }
        return "Opus 5.5 Medium"
    }

    private func composerCore(newThread: Bool = false) -> some View {
        let isWorking = store.selectedThread?.runState.isWorking == true
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                ComposerTriggerMenu(controller: triggers) { item in
                    if let cmd = triggers.accept(item, text: &promptText) { runBuiltin(cmd) }
                } onViewInstructions: { path in NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                QueuedMessagesView(queue: queued, threadId: store.selectedThreadId, isWorking: isWorking,
                    onEdit: { m in promptText = m.text; pendingAttachments = m.attachments },
                    onSendNow: { m in Task { await queued.sendNow(m.id, store: store, isWorking: isWorking) } })
                AttachmentStrip(attachments: pendingAttachments, store: store) { a in
                    pendingAttachments.removeAll { $0 == a }
                }
                AttachmentUploadsStrip(store: store)
            }
            .padding(.horizontal, 16)
            .padding(.top, pendingAttachments.isEmpty && ComposerDebug.attachments.isEmpty && AttachmentUploads.shared.entries.isEmpty ? 0 : 12)

            TextField(cx.visibleSuggestion(store: store, text: promptText) == nil ? PendingQuestion.placeholder(store, fallback: "Ask anything. @ files, $ skills, / commands") : "", text: $promptText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .lineSpacing(5.75)
                .foregroundStyle(T3.fg(scheme))
                .lineLimit(1...8)
                .onSubmit {
                    if triggers.isOpen { return }
                    if PendingQuestion.submit(store, text: &promptText) { return }
                    if sendShortcut == "cmdEnter" { promptText += "\n" } else { submitPrompt() }
                }
                .composerTriggerKeys(triggers, text: $promptText, onBuiltin: runBuiltin)
                .composerShiftReturnNewline(text: $promptText)
                .composerSuggestedPrompt(cx: cx, store: store, text: $promptText)
                .accessibilityLabel("Message \(store.selectedThread?.title ?? "New thread")")
                .onChange(of: promptText) { _, t in
                    triggers.update(text: t, store: store, projectId: store.activeProject?.id ?? draftProjectId)
                }
                .frame(minHeight: 43, alignment: .topLeading)
                .padding(.horizontal, 16)
                .padding(.top, 19)
                .padding(.bottom, 8)

            HStack(spacing: 0) {
                ComposerAttachMenu(store: store, onAttached: { pendingAttachments += $0 },
                                   onFolder: { p in promptText += (promptText.isEmpty || promptText.hasSuffix(" ") ? "" : " ") + "@\(p) " }) {
                    T3Icon(name: .attach, size: 16, color: T3.fgMuted(scheme))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                StashBadge(stash: stash,
                    onStash: { if stash.stash(text: promptText, attachments: pendingAttachments) { promptText = ""; pendingAttachments = [] } },
                    onRestore: { s in
                        if let e = stash.restore(s.id, current: promptText, currentAttachments: pendingAttachments) {
                            promptText = e.text; pendingAttachments = e.attachments
                        }
                    })
                    .padding(.leading, 8)

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    MoreComposerControlsButton(permission: permissionBinding)
                    ModelPickerButton(model: Binding(get: {
                        // T3 : dans un thread, le sélecteur montre le modèle du thread tant que l'utilisateur n'en choisit pas un autre.
                        let t = store.shell?.activeThreads.first { $0.id == store.selectedThreadId }
                        return ComposerSendTarget.displayModel(picked: modelId, pickedExplicitly: modelPickedFor != nil && modelPickedFor == store.selectedThreadId,
                                                               threadProvider: t?.providerInstanceId, threadModel: t?.modelId, providers: store.providers)
                    }, set: { modelId = $0; modelPickedFor = store.selectedThreadId ?? "draft" }), effort: $effort, fast: $fast,
                                      models: ModelOption.merged(with: store.providers),
                                      ultracode: $ultracode, permission: permissionBinding,
                                      multi: store.selectedThreadId == nil ? Binding(get: { cx.multiModels }, set: { cx.multiModels = $0 }) : nil,
                                      setupProviders: store.providers.filter { !$0.available }.map(\.label))

                    DictationMicButton(controller: dictation, onWillStart: {
                        dictationBase = promptText.isEmpty ? "" : promptText + " "
                        // T3 "Esc discards" : le composer revient au texte d'avant la dictée.
                        dictation.onDiscard = { promptText = dictationBase.hasSuffix(" ") ? String(dictationBase.dropLast()) : dictationBase }
                    }) { t in promptText = dictationBase + t }
                        .keyboardShortcut("d", modifiers: [.command, .shift])

                    if PendingQuestion.current(store) != nil {
                        ComposerSubmitAnswerButton(enabled: PendingQuestion.canSubmit(store, text: promptText)) { PendingQuestion.submit(store, text: &promptText) }
                    } else if isWorking, let tid = store.selectedThreadId, promptText.isEmpty {
                        Button { banners.stopRequestedAt[tid] = Date(); Task { await store.cancelRun(threadId: tid) } } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .background(T3.stop)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(".", modifiers: .command)
                        .stopGenerationButtonStyle(stopping: banners.stopRequestedAt[tid] != nil)
                    } else {
                        let canSend = !(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingAttachments.isEmpty)
                        let sendable = canSend || cx.isPaused(store)
                        if let t = cx.compactionTokens(store) { CompactionToggle(cx: cx, tokens: t) }
                        Button { cx.routeSend(store: store, canSend: canSend, sendShortcut: sendShortcut, setText: { promptText = $0 }, submit: submitPrompt) } label: {
                            T3Icon(name: .submit, size: 14, color: sendable ? T3.canvas(scheme) : T3.fgMuted(scheme))
                                .frame(width: 32, height: 32)
                                .background(sendable ? T3.fg(scheme) : T3.fg(scheme).opacity(0.12))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!sendable)
                        .help(cx.sendHelp(store: store))
                        .accessibilityLabel(cx.sendLabel(store: store, editingQueued: queued.editing != nil, followUp: followUp))
                        ComposerKeySendRegistrar(cx: cx) { opt in cx.routeSend(store: store, canSend: !(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingAttachments.isEmpty), sendShortcut: sendShortcut, forceNewThread: opt, forceCommand: true, setText: { promptText = $0 }, submit: submitPrompt) }
                    }
                }
            }
            .frame(height: 32)
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .background(T3.newComposerBg(scheme))
        .onChange(of: isWorking) { _, working in
            if !working, let tid = store.selectedThreadId {
                banners.stopRequestedAt[tid] = nil
                Task { await queued.drainIfIdle(threadId: tid, isWorking: false, store: store) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(T3.newComposerBorder(scheme), lineWidth: 1))
        .composerAttachedDrawer(ComposerAttachedDrawer(
            triggers: triggers,
            onSelect: { item in if let cmd = triggers.accept(item, text: &promptText) { runBuiltin(cmd) } },
            onViewInstructions: { path in NSWorkspace.shared.open(URL(fileURLWithPath: path)) },
            queue: queued, threadId: store.selectedThreadId, isWorking: isWorking,
            onEditQueued: { m in promptText = m.text; pendingAttachments = m.attachments },
            onSendQueued: { m in Task { await queued.sendNow(m.id, store: store, isWorking: isWorking) } },
            stash: stash,
            onRestore: { s in
                if let e = stash.restore(s.id, current: promptText, currentAttachments: pendingAttachments) {
                    promptText = e.text; pendingAttachments = e.attachments
                }
            },
            pendingQuestion: PendingQuestion.current(store).map { ComposerPendingQuestionPanel(store: store, item: $0) }))
    }

    // ── Panneau droit : onglets T3 ──

    /// ⌘J : ouvre le terminal, ou le referme s'il est déjà affiché (comme le tiroir T3).
    private func toggleTerminal() {
        if showRightPanel && rightSurface == .terminal { closeTab(.terminal) } else { open(.terminal) }
    }

    private func closeTab(_ tab: RightSurface) {
        guard openTabs.contains(tab) else { return }
        openTabs.removeAll { $0 == tab }
        closedTabs.append(tab)
        if rightSurface == tab { rightSurface = openTabs.last ?? .diff }
        if openTabs.isEmpty { showRightPanel = false }
    }

    private func reopenClosedTab() {
        if let t = closedTabs.popLast() { open(t) }
    }

    private func open(_ s: RightSurface) {
        if !openTabs.contains(s) { openTabs.append(s) }
        rightSurface = s
        showRightPanel = true
    }

    /// Libellé d'onglet T3 : titre de la page pour Browser, numéro pour Terminal.
    private func tabLabel(_ tab: RightSurface) -> String {
        switch tab {
        case .browser:
            guard let t = browserTitle else { return tab.title }
            return t.count > 18 ? String(t.prefix(17)) + "…" : t
        case .terminal: return "Terminal 1"
        case .device: return deviceTabName.isEmpty ? tab.title : deviceTabName
        default: return tab.title
        }
    }

    private var rightPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                PanelTabScroller(activeId: "tab-\(openTabs.firstIndex(of: rightSurface) ?? 0)") {
                ForEach(Array(openTabs.enumerated()), id: \.element) { tabIndex, tab in
                    Button { rightSurface = tab } label: {
                        HStack(spacing: 4) {
                            T3Icon(name: tab.t3Icon, size: 12, color: rightSurface == tab ? T3.fg(scheme) : T3.fgMuted(scheme))
                                .frame(width: 16, height: 16)
                            if tab == .device && renamingDeviceTab {
                                PanelTabRenameField(initial: tabLabel(tab)) { name in
                                    if let name { deviceTabName = name.trimmingCharacters(in: .whitespaces) }
                                    renamingDeviceTab = false
                                }
                            } else {
                                Text(tabLabel(tab)).font(.system(size: 12)).lineLimit(1)
                            }
                            Color.clear.frame(width: 14, height: 14)
                        }
                        .foregroundStyle(rightSurface == tab ? T3.fg(scheme) : T3.fgMuted(scheme))
                        .padding(.leading, 6)
                        .padding(.trailing, 8)
                        .frame(height: 24)
                        .background(rightSurface == tab ? Color.white.opacity(0.04) : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .trailing) {
                        PanelTabCloseButton(title: tabLabel(tab), visible: hoveredTab == tab) { closeTab(tab) }.padding(.trailing, 6)
                    }
                    .onHover { hoveredTab = $0 ? tab : (hoveredTab == tab ? nil : hoveredTab) }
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
                    .id("tab-\(tabIndex)")
                }
                }
                Button { showSurfaceMenu.toggle() } label: {
                    T3Icon(name: .plus, size: 14, color: T3.fgMuted(scheme))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(T3RowButtonStyle())
                .help("Add panel surface")
                .accessibilityLabel("Add panel surface")
                .t3Popover(isPresented: $showSurfaceMenu, id: "surfaces", placement: .belowLeading, gap: 6) {
                    // Même liste que le menu "+" de T3 (Browser B, Terminal T, Files F, Diff D, Pull request P, Linked items L, Device M, Side chat S).
                    T3MenuList(width: 160) {
                        ForEach(RightSurface.allCases) { s in
                            let unavailable = PanelSurfaceAvailability(store: store).reason(s)
                            T3MenuListRow(title: s.title, shortcut: String(s.key.prefix(1).uppercased()), enabled: unavailable == nil) {
                                T3Icon(name: s.t3Icon, size: 16, color: T3.fgMuted(scheme))
                            } action: { showSurfaceMenu = false; open(s) }
                            .help(unavailable ?? "")
                            .accessibilityHint(unavailable ?? "")
                        }
                    }
                }
                // Raccourcis ⌘⌥ + lettre, comme avant (boutons invisibles).
                ForEach(RightSurface.allCases) { s in
                    Button("") { open(s) }
                        .keyboardShortcut(KeyEquivalent(Character(s.key.prefix(1).uppercased())), modifiers: [.command, .option])
                        .opacity(0).frame(width: 0, height: 0)
                }

                Spacer()
                HStack(spacing: 4) {
                    T3IconButton(icon: .maximize, active: rightMaximized,
                                 help: rightMaximized ? "Restore panel size" : "Maximize panel (\(shortcutGlyph("rightPanel.toggleMaximized")))") {
                        rightMaximized.toggle()
                    }
                    T3IconButton(icon: .panelBottom, help: "Toggle terminal drawer (⌘J)") { toggleTerminal() }
                    T3IconButton(icon: .panelRight, active: true, help: "Toggle right panel (⌘⌥B)") { showRightPanel = false }
                        .keyboardShortcut("\\", modifiers: .command)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 13)
            .frame(height: 52)

            Group {
                switch rightSurface {
                case .linkedItems:
                    PullRequestsSurfaceView(store: store, linkedOnly: true) { _ in }
                case .diff:
                    DiffInspectorView(store: store) { comment in Task { await store.sendTurn(text: comment) } }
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
                    // [browser] Onglet du navigateur du démon : flux T3 (ServerBrowserPanel.swift).
                    ServerBrowserPanel(store: store) {
                        BrowserPreviewView(initialURL: launchBrowserURL, showDeviceToolbar: launchBrowserURL != nil) { browserTitle = $0 }
                    }
                case .device:
                    DeviceSurfaceView(store: store, onClose: { closeTab(.device) })
                case .sideChat:
                    SideChatView(store: store, onClose: {
                        openTabs.removeAll { $0 == .sideChat }
                        rightSurface = openTabs.first ?? .diff
                        if openTabs.isEmpty { showRightPanel = false }
                    }, onAddToChat: { mention in promptText += mention }, onOpenInMainView: { t in
                        closeTab(.sideChat)
                        open(t)
                    })
                case .subagents:
                    SubagentsPanelView(store: store, subagents: childThreads.filter { $0.isSideChat != true } + SubagentsPanelView.testSubagents,
                                       onOpenInMainView: { t in open(t) }, onClose: { closeTab(.subagents) })
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    // ── Carte Environnement flottante (signature T3) ──

    /// Ligne de la carte environnement T3 : bouton 32 pt, marge 10, icône 18, texte 13/500 à 80 %.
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
                    Text(title).foregroundStyle(T3.controlFg(scheme)).lineLimit(2)
                    if let detail { Text(detail).foregroundStyle(T3.fgMuted(scheme)).lineLimit(1) }
                }
                .font(.system(size: 13, weight: .medium))
                Spacer(minLength: 6)
                trailing()
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(T3RowButtonStyle())
    }

    private func envIcon(_ name: T3IconName, size: CGFloat = 16) -> some View {
        T3Icon(name: name, size: size, color: T3.fgMuted(scheme))
    }

    private var environmentCard: some View {
        let order = ThreadDetailsLayout.order(tdOrder).filter { envBlockShown($0) }
        var sections: [[ThreadDetailsBlock]] = []
        for b in order {
            if let last = sections.last?.last, let g = b.group, last.group == g { sections[sections.count - 1].append(b) } else { sections.append([b]) }
        }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sections.enumerated()), id: \.offset) { i, sec in
                if i > 0 { Rectangle().fill(T3.cardDivider).frame(height: 1) }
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
                Text("Right-click to choose what to show").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                    .frame(maxWidth: .infinity).padding(12)
            }
        }
        .frame(width: 278)
        .padding(1)
        .background(T3.surfaceDark)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(T3.hairline(scheme), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu { ThreadDetailsChooseMenu(itemsCSV: $tdItems, orderCSV: $tdOrder) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Thread details")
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

    /// Un bloc n'occupe la carte que s'il est coché et a quelque chose à montrer (comme T3).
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
        let machine = Host.current().localizedName ?? store.shell?.environment.name ?? "Mac"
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
                Button { showEditorMenu.toggle() } label: {
                    envIcon(.chevronDown).frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(T3RowButtonStyle())
                .help("Choose editor")
                .accessibilityLabel("Choose editor")
                .t3Popover(isPresented: $showEditorMenu, id: "editor", placement: .belowTrailing) {
                    T3MenuList(width: 262) {
                        if let remote = EnvSSHRoute.remoteName(store) { EnvSSHRouteHintRow(environment: remote) } else {
                        T3MenuListRow(title: "VS Code", shortcut: "⌘O") { VSCodeLogo() } action: {
                            showEditorMenu = false
                            if let pid { Task { await store.openInEditor(projectId: pid) } }
                        }
                        T3MenuListRow(title: "Finder") { FinderLogo() } action: {
                            showEditorMenu = false
                            if let p = store.activeProject { NSWorkspace.shared.open(URL(fileURLWithPath: p.rootPath)) }
                        }
                        T3MenuListRow(title: "Terminal") { envIcon(.terminal) } action: {
                            showEditorMenu = false
                            if let p = store.activeProject { openInTerminalApp(p.rootPath) }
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
                        if let k = primary.keybinding { Text(k).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fgMuted(scheme)) }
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
                envRow(branch) {
                    envIcon(.branch)
                } trailing: {
                    envIcon(.chevronDown)
                } action: {
                    showEnvBranchPicker.toggle()
                }
                .t3Popover(isPresented: $showEnvBranchPicker, id: "envBranch", placement: .belowTrailing) { branchPicker }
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
                    EnvGitActionsT3(store: store)
                }
                if envItem(.changes) {
                    envRow("Changes", detail: dirty || !hasRemote ? "Uncommitted" : "vs origin/\(branch)") {
                        envIcon(.fileDiff)
                    } trailing: {
                        HStack(spacing: 7) {
                            Text("+\(thread?.diffAdded ?? 0)")
                            Text("-\(thread?.diffRemoved ?? 0)")
                        }
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(T3.fgMuted(scheme))
                        .padding(.trailing, 3)
                    } action: { open(.diff) }
                    .accessibilityLabel("Changes: open Diff")
                }
            }
        case .repositories:
            EnvRepositoriesBlock(threadId: store.selectedThreadId ?? "draft",
                                 primary: store.activeProject.map { ($0.name, branch) },
                                 revision: Bindable(envModel).reposRevision)
        case .servers:
            EnvServersBlock(servers: envModel.servers) { s in
                setenv("FONDATION_BROWSER_URL", s.url, 1)
                open(.browser)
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

    // ── Shell T3 : palette ⌘K, raccourcis, dialogues globaux (Palette.swift, ShellCommands.swift, ShellViews.swift) ──

    /// Ouvre la modale Settings, éventuellement sur une page (T3 `/settings/<slug>`).
    private func openSettings(_ p: SettingsPage? = nil) {
        if let p { setenv("FONDATION_SETTINGS_PAGE", p.slug, 1) } else { unsetenv("FONDATION_SETTINGS_PAGE") }
        showSettings = true
    }

    /// Raccourci effectif d'une commande T3, en glyphes ("⌘N"), vide si aucun.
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
        case "newin": return (title: "New thread in...", sections: { newThreadInSections })
        default: return nil
        }
    }

    private var themeSections: [PaletteSection] {
        let current = UserDefaults.standard.string(forKey: Pref.themeName) ?? "t3code"
        return [PaletteSection(label: "Themes", items: ThemePreset.all.map { th in
            PaletteEntry(id: "theme:" + th.id, title: th.name, icon: .star, badge: th.id == current ? "Current" : nil,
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
            PaletteEntry(id: "newin:" + p.id, title: p.name, icon: .folder, kind: .action { startDraft(projectId: p.id) })
        })]
    }

    /// Racine de la palette T3 : Actions, Projects, Threads, puis Settings et Directories selon la requête.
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
        let t = store.selectedThread
        let proj = draftProject
        var actions: [PaletteEntry] = []
        if let p = proj {
            actions.append(.init(id: "new", title: "New thread in", bold: p.name, icon: .newThread, shortcut: shortcutGlyph("chat.new"),
                                 kind: .action { startDraft(projectId: p.id) }))
        }
        actions.append(.init(id: "newin", title: "New thread in...", icon: .newThread, kind: .submenu { newThreadInSections }))
        actions.append(.init(id: "newwithout", title: "New thread without a project", icon: .newThread, shortcut: shortcutGlyph("chat.newWithoutProject"),
                             terms: ["new thread", "no project", "without project", "none", "chat"], kind: .action { startDraftWithoutProject() }))
        actions.append(.init(id: "triage", title: "Triage an issue", description: "An agent investigates a Fondation problem and helps file an issue", icon: .issues,
                             kind: .action { startDraft(); cx.triage = true }))
        if t != nil {
            actions.append(.init(id: "find", title: "Find in current thread", icon: .search, shortcut: shortcutGlyph("chat.find"), kind: .action { showFind = true }))
        }
        actions.append(.init(id: "gotofile", title: "Go to file", icon: .files, shortcut: shortcutGlyph("filePicker.toggle"), keepOpen: true,
                             kind: .action { pickerFromPalette = true; showFilePicker = true }))
        actions.append(.init(id: "searchcontents", title: "Search project contents", icon: .search, shortcut: shortcutGlyph("projectSearch.toggle"), keepOpen: true,
                             kind: .action { pickerFromPalette = true; showProjectSearch = true }))
        actions.append(.init(id: "newproject", title: "New project", icon: .folder, keepOpen: true, kind: .action { addSource = .newProject; showAddProject = true }))
        actions.append(.init(id: "add", title: "Add project", icon: .folder, keepOpen: true, kind: .action { addSource = nil; showAddProject = true }))
        actions.append(.init(id: "prs", title: "Open pull requests", icon: .pullRequests, kind: .action { page = .pullRequests }))
        actions.append(.init(id: "issues", title: "Open issues", icon: .issues, kind: .action { page = .issues }))
        if UserDefaults.standard.bool(forKey: "pref.labs.workflows") {
            actions.append(.init(id: "workflows", title: "Open workflows", icon: .issues, kind: .action { page = .workflows }))
        }
        actions.append(.init(id: "mcp", title: "Use Fondation in another app (MCP)", icon: .link, kind: .action { openSettings(.tools) }))
        actions.append(.init(id: "usage", title: "Open usage", icon: .usage, shortcut: shortcutGlyph("usage.open"), kind: .action { page = .usage }))
        actions.append(.init(id: "settings", title: "Open settings", icon: .settings, shortcut: "⌘,", kind: .action { openSettings() }))
        if let p = store.activeProject {
            let pinned = sb.isProjectPinned(p.id)
            actions.append(.init(id: "pinproject", title: pinned ? "Unpin project" : "Pin project", bold: p.name, icon: .star, kind: .action { sb.toggleProjectPin(p.id) }))
            actions.append(.init(id: "projectsettings", title: "Project settings", icon: .settings, kind: .action { openSettings(.projects) }))
        }
        actions.append(.init(id: "theme", title: "Change theme", icon: .star, shortcut: shortcutGlyph("theme.select"), kind: .submenu { themeSections }))
        actions.append(.init(id: "appearance", title: "Change appearance", icon: .zap, shortcut: shortcutGlyph("appearance.cycle"), kind: .submenu { appearanceSections }))

        var out: [PaletteSection] = []
        let a = actions.filter { $0.matches(query) }
        if !a.isEmpty { out.append(PaletteSection(label: "Actions", items: a)) }
        let projects = sidebarProjects.map { p in
            PaletteEntry(id: "project:" + p.id, title: p.name, icon: .folder, terms: [p.rootPath], kind: .action { startDraft(projectId: p.id) })
        }.filter { $0.matches(query) }
        if !projects.isEmpty { out.append(PaletteSection(label: "Projects", items: query.isEmpty ? Array(projects.prefix(5)) : projects)) }
        let names = Dictionary(uniqueKeysWithValues: (store.shell?.projects ?? []).map { ($0.id, $0.name) })
        let full = Set(store.searchResults.map(\.threadId))
        let threads = visibleThreads.sorted { $0.updatedAtMs > $1.updatedAtMs }
            .filter { query.isEmpty || PaletteEntry(id: $0.id, title: $0.title, kind: .action {}).matches(query) || full.contains($0.id) }
            .prefix(query.isEmpty ? 6 : 30)
            .map { th in
                PaletteEntry(id: "thread:" + th.id, title: th.title, icon: .messages, badge: names[th.projectId], terms: full.contains(th.id) ? [query] : [],
                             kind: .action { open(th) })
            }
        if !threads.isEmpty { out.append(PaletteSection(label: query.isEmpty ? "Recent Threads" : "Threads", items: Array(threads))) }
        if !query.isEmpty {
            let settings = PaletteSettingsIndex.entries.map { e in
                PaletteEntry(id: "settings:" + e.page.slug + ":" + e.title, title: e.title, description: "Settings · " + e.page.rawValue, icon: .settings, terms: [e.page.rawValue],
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
                                 // T3 : la palette s'ouvre en "Choose a workspace folder", validée par "Use folder".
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
                                        ToastCenter.shared.show(.warning, "Could not move thread", description: "\(peer.name) cannot receive threads from this machine yet.")
                                    },
                                    onLinkMachine: { continueThread = nil; openSettings(.devices) },
                                    onClose: { continueThread = nil })
        }
        FirstRunGate(store: store)
        ToastHost()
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
        guard let (data, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else { return (false, "The server did not answer.") }
        let ok = (200..<300).contains(http.statusCode)
        return (ok, ok ? nil : String(data: data, encoding: .utf8))
    }

    private func moveThreadToProject(_ t: ThreadSummary, _ projectId: String) {
        let name = store.shell?.projects.first { $0.id == projectId }?.name ?? "project"
        Task {
            let r = await shellPost("api/shell/threads/\(t.id)/move", ["project_id": projectId])
            await store.refreshShell()
            if r.ok { ToastCenter.shared.show(.success, "Moved to \(name)") }
            else { ToastCenter.shared.show(.error, "Could not move thread", description: r.message) }
        }
    }

    private func turnIntoProject(_ t: ThreadSummary) {
        Task {
            let r = await shellPost("api/shell/threads/\(t.id)/turn-into-project")
            await store.refreshShell()
            if r.ok { ToastCenter.shared.show(.success, "Turned into project") }
            else { ToastCenter.shared.show(.error, "Could not turn thread into project", description: r.message) }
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
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), dir.boolValue else { return }
                Task { @MainActor in await store.createProject(name: url.lastPathComponent, rootPath: url.path) }
            }
        }
        return any
    }

    /// Poignée de redimensionnement de la sidebar (T3 SidebarRail) : 200 à 420 pt, double-clic = largeur par défaut.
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

    /// Contexte des clauses `when` T3 à partir du premier répondeur.
    private func shellKeyContext() -> ShellKeyContext {
        let r = NSApp.keyWindow?.firstResponder
        let cls = r.map { String(describing: type(of: $0)) } ?? ""
        let terminal = cls.localizedCaseInsensitiveContains("terminal") || (TerminalFocus.active && showRightPanel && rightSurface == .terminal)
        // T3 previewFocus : la page, ou un champ du navigateur d'aperçu (adresse, recherche dans la page).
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
        keyRouter.handle = { cmd in shellCommand(cmd) }
        keyRouter.context = { shellKeyContext() }
        // Les dialogues plein écran (Settings, Add project, palette, file picker) gèrent leur clavier eux-mêmes.
        keyRouter.suspended = { showSettings || showAddProject || showWelcome }
        keyRouter.scripts = { projectScripts }
        keyRouter.install()
        SlowRequestWatch.shared.start(base: { [store] in store.baseURL })
        ShellRightClick.shared.install()
        QuitShortcutGuard.shared.install()
        Task { await ProviderUpdateToasts.run(store: store) }
        Task { await DeviceApprovalToasts.run(store: store) }
    }

    private func shellThreadChanged(from old: String?, to new: String?) {
        // Brouillon T3 : le texte du nouveau thread survit à la navigation et reste listé dans la sidebar.
        if old == nil, new != nil {
            let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { savedDraft = (text: promptText, projectId: draftProjectId); promptText = "" }
        }
        if new == nil, let d = savedDraft, promptText.isEmpty { promptText = d.text; if let p = d.projectId { draftProjectId = p } }
        if let new, let b = store.shell?.activeThreads.first(where: { $0.id == new })?.branch, banners.threadBranch[new] == nil {
            banners.threadBranch[new] = b
        }
        headerRenaming = false
    }

    private func discardDraft() {
        savedDraft = nil
        if store.selectedThreadId == nil { promptText = "" }
    }

    /// Ordre de navigation Thread: Previous / Next / Jump (ordre affiché de la sidebar).
    private var navigationOrder: [ThreadSummary] {
        pinnedThreads + groupedActive.flatMap(\.threads) + (showWorkingDrawer ? workingThreads : [])
    }

    private func stepThread(_ d: Int) {
        let list = navigationOrder
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == store.selectedThreadId }.map { ($0 + d + list.count) % list.count } ?? (d > 0 ? 0 : list.count - 1)
        open(list[i])
    }

    /// Commandes T3 (ids du catalogue Keybindings). Retourne false si la commande appartient à une autre vue.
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
        switch cmd {
        case "commandPalette.toggle":
            if showFilePicker || showProjectSearch { showFilePicker = false; showProjectSearch = false }
            paletteStart = nil; showSearchSheet.toggle()
        case "filePicker.toggle": showSearchSheet = false; showProjectSearch = false; pickerFromPalette = false; showFilePicker.toggle()
        case "projectSearch.toggle": showSearchSheet = false; showFilePicker = false; pickerFromPalette = false; showProjectSearch.toggle()
        case "navigation.back": if page == .usage { page = nil } else { goBack() }
        case "navigation.forward": goForward()
        case "thread.previous": stepThread(-1)
        case "thread.next": stepThread(1)
        case "chat.new": startDraft(projectId: store.activeProject?.id)
        case "chat.newLocal": useWorktree = false; startDraft(projectId: store.activeProject?.id)
        case "chat.newWithoutProject": startDraftWithoutProject()
        case "pullRequest.copyNumber": if let pr = envLinkedPR { _ = shellCopy("#\(pr.number)", what: "PR number") }
        case "editor.openFavorite": guard let pid = store.activeProject?.id else { return false }; Task { await store.openInEditor(projectId: pid) }
        // File des messages : ⇧⌘↵ / ⌃↵ envoie le premier, ⌥↑ édite le dernier (T3).
        case "thread.steerQueuedMessage":
            guard let first = queued.messages(for: store.selectedThreadId).first else { return false }
            let working = store.selectedThread?.runState.isWorking ?? false
            Task { await queued.sendNow(first.id, store: store, isWorking: working) }
        case "thread.editQueuedMessage":
            guard promptText.isEmpty, let last = queued.messages(for: store.selectedThreadId).last, let e = queued.beginEdit(last.id) else { return false }
            promptText = e.text; pendingAttachments = e.attachments
        case "sidebar.toggle": showSidebar.toggle()
        case "rightPanel.toggle": showRightPanel.toggle(); if !showRightPanel { rightMaximized = false }
        case "rightPanel.toggleMaximized":
            if !showRightPanel { showRightPanel = true }
            rightMaximized.toggle()
        case "rightPanel.close":
            guard showRightPanel else { return false }
            closeTab(rightSurface)
        case "rightPanel.new":
            guard showRightPanel else { return false }
            showSurfaceMenu = true
        case "threadPanel.toggle": showEnvCard.toggle()
        case "terminal.toggle": toggleTerminal()
        case "terminal.open": showRightPanel = true; open(.terminal)
        case "terminal.new": NotificationCenter.default.post(name: .fondationTerminalNew, object: nil)
        case "terminal.split", "terminal.splitVertical", "terminal.close", "terminal.next", "terminal.previous": guard TerminalFocus.active else { return false }; NotificationCenter.default.post(name: TerminalShortcuts.name(cmd), object: nil)
        case "diff.toggle": if showRightPanel && rightSurface == .diff { showRightPanel = false } else { open(.diff) }
        case "preview.toggle": if showRightPanel && rightSurface == .browser { showRightPanel = false } else { open(.browser) }
        case "preview.refresh", "preview.focusUrl", "preview.zoomIn", "preview.zoomOut", "preview.resetZoom", "preview.find":
            guard showRightPanel, rightSurface == .browser else { return false }
            NotificationCenter.default.post(name: .fondationPreviewCommand, object: cmd)
        case "view.reopenClosed": reopenClosedTab()
        case "usage.open": page = page == .usage ? nil : .usage
        case "chat.find": guard t != nil else { return false }; showFind = true
        case "thread.pin": guard let t else { return false }; setPinned([t.id], t.pinned != true)
        case "thread.settle": guard let t else { return false }; settle([t.id])
        case "thread.copyReference":
            guard let t else { return false }
            if shellCopy("[\(t.title)](fondation://thread/\(t.id))", what: "thread reference") { ToastCenter.shared.show(.success, "Copied thread reference") }
        case "thread.undo":
            guard sb.undo != nil else { return false }
            runUndo()
        case "theme.select": paletteStart = "theme"; showSearchSheet = true
        case "appearance.cycle":
            let order = ["light", "dark", "system"]
            let i = order.firstIndex(of: currentAppearance) ?? 2
            setAppearance(order[(i + 1) % order.count])
        case "themeEditor.toggle": openSettings(.appearance)
        // Composer (T3 ⌘⇧G / ⌘⇧X / ⌘⇧E / ⌘⇧A / ⌘⇧H).
        case "composer.branch":
            if store.selectedThreadId == nil { showBranchPicker.toggle() } else { showEnvCard = true; showEnvBranchPicker.toggle() }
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
        case "composer.effort":
            let levels = ["low", "medium", "high", "xhigh", "max"]
            effort = levels[((levels.firstIndex(of: effort) ?? 1) + 1) % levels.count]
            ToastCenter.shared.show(.info, "Effort: \(effort.capitalized)")
        case "composer.mode":
            planMode.toggle()
            ToastCenter.shared.show(.info, planMode ? "Plan mode" : "Build mode")
        case "composer.host": showEnvCard = true; showEnvBranchPicker = false
        case "composer.increaseEffort", "composer.decreaseEffort":
            let levels = ["low", "medium", "high", "xhigh", "max"]
            let i = (levels.firstIndex(of: effort) ?? 1) + (cmd == "composer.increaseEffort" ? 1 : -1)
            effort = levels[max(0, min(levels.count - 1, i))]
            ToastCenter.shared.show(.info, "Effort: \(effort.capitalized)")
        case "composer.cycleHost":
            // Une seule machine locale : le cycle revient sur elle (T3 passe à l'hôte suivant).
            ToastCenter.shared.show(.info, "Host: \(store.shell?.environment.name ?? "This Mac")")
        case "workspace.focusNext", "workspace.focusPrevious":
            if cmd == "workspace.focusNext" { NSApp.keyWindow?.selectNextKeyView(nil) } else { NSApp.keyWindow?.selectPreviousKeyView(nil) }
        // Ids du menu de l'app et des autres vues (anciens noms).
        case "thread.regenerateTitle": guard let t else { return false }; regenerateTitles([t.id])
        case "thread.stop": guard let t else { return false }; banners.stopRequestedAt[t.id] = Date(); Task { await store.cancelRun(threadId: t.id) }
        case "rename": guard let t else { return false }; headerRenaming = true; renameText = t.title
        case "pullRequests": page = .pullRequests
        case "issues": page = .issues
        case "welcome": showWelcome = true
        case "addProject": showAddProject = true
        case "settings": openSettings()
        default: return false
        }
        return true
    }

    // ── Menus natifs des lignes et de l'en-tête (ShellMenu.swift) ──

    private func snoozeSMItems(_ ids: [String]) -> [SMItem] {
        var items = SnoozeOption.sortedPresets.map { opt in
            SMItem(title: opt.menuLabel(), detail: opt.whenLabel) { if let d = opt.t3Target() { snooze(ids, until: d) } }
        }
        items.append(SMItem(title: "Indefinitely") { snooze(ids, until: SidebarAPI.indefinitely) })
        items.append(SMItem(title: "Custom…", separatorBefore: true) { customSnoozeIds = ids })
        return items
    }

    private func copySMItems(_ thread: ThreadSummary) -> [SMItem] {
        let base = store.baseURL
        let root = store.shell?.projects.first(where: { $0.id == thread.projectId })?.rootPath
        var items: [SMItem] = []
        if let path = thread.worktreePath ?? root { items.append(SMItem(title: "Path", icon: "folder") { _ = shellCopy(path, what: "path") }) }
        if let b = thread.branch, !b.isEmpty { items.append(SMItem(title: "Branch", icon: "arrow.triangle.branch") { _ = shellCopy(b, what: "branch") }) }
        items.append(SMItem(title: "Thread", icon: "message") { Task { _ = shellCopy(await SidebarAPI.transcript(base, thread.id), what: "thread") } })
        items.append(SMItem(title: "Thread ID", icon: "number") { _ = shellCopy(thread.id, what: "thread ID") })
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

    /// Menu T3 d'un thread (`buildSidebarThreadMenuItems`), commun à la ligne et au titre de l'en-tête.
    private func threadSMItems(_ thread: ThreadSummary) -> [SMItem] {
        let snoozed = isSnoozed(thread)
        let running = thread.runState.isWorking
        var items: [SMItem] = []
        if store.selectedThreadId == thread.id {
            items.append(SMItem(title: "Find in thread", icon: "text.magnifyingglass", shortcut: shortcutGlyph("chat.find")) { showFind = true })
        }
        if let b = thread.branch, !b.isEmpty, b != "main" {
            items.append(SMItem(title: "New thread on \(b)", icon: "plus.bubble") { startDraft(projectId: thread.projectId) })
        }
        items.append(SMItem(title: thread.pinned == true ? "Unpin thread" : "Pin thread", icon: thread.pinned == true ? "pin.slash" : "pin",
                            shortcut: shortcutGlyph("thread.pin")) { setPinned([thread.id], thread.pinned != true) })
        items.append(SMItem(title: thread.settledAtMs != nil ? "Un-settle thread" : "Settle thread", icon: "checkmark.circle",
                            shortcut: shortcutGlyph("thread.settle")) {
            if thread.settledAtMs != nil { Task { await store.settleThread(thread.id, settled: false) } } else { settle([thread.id]) }
        })
        if snoozed {
            items.append(SMItem(title: "Wake thread", icon: "clock") { wake(thread.id) })
        } else {
            items.append(SMItem(title: "Snooze", icon: "clock", enabled: !running, children: snoozeSMItems([thread.id])))
        }
        items.append(SMItem(title: "Rename thread", icon: "pencil", separatorBefore: true) {
            if store.selectedThreadId == thread.id && hoveredThreadId != thread.id { renameText = thread.title; headerRenaming = true } else { startRename(thread) }
        })
        let regen = sb.regenerating.contains(thread.id)
        items.append(SMItem(title: regen ? "Regenerating…" : "Regenerate title", icon: "arrow.clockwise", enabled: !regen) { regenerateTitles([thread.id]) })
        if !running { items.append(SMItem(title: "Mark unread", icon: "envelope.badge") { snoozes.markUnread(thread.id) }) }
        items.append(SMItem(title: "Move to project…", icon: "folder", enabled: !running) { moveThread = thread })
        items.append(SMItem(title: "Continue on another machine…", icon: "laptopcomputer.and.arrow.down") { continueThread = thread })
        let pname = store.shell?.projects.first(where: { $0.id == thread.projectId })?.name ?? "No project"
        let pscope = store.shell?.projects.contains(where: { $0.id == thread.projectId }) == true ? thread.projectId : "none"
        items.append(SMItem(title: sb.scope == pscope ? "Show all projects" : "Filter by \(pname)", icon: "line.3.horizontal.decrease") {
            sb.scope = sb.scope == pscope ? "all" : pscope
        })
        if let wt = thread.worktreePath, !wt.isEmpty, !(store.shell?.projects.contains { $0.rootPath == wt } ?? false) {
            items.append(SMItem(title: "Turn into project", icon: "folder.badge.plus", enabled: !running) { turnIntoProject(thread) })
        }
        items.append(SMItem(title: "Organize", icon: "square.stack", children: groupSMItems(thread)))
        let never = thread.autoSettleDisabledAtMs != nil
        items.append(SMItem(title: "Auto-settle behavior", icon: "timer", children: [
            SMItem(title: "Follow settings", checked: !never) { Task { await store.setThreadAutoSettle(thread.id, disabled: false) } },
            SMItem(title: "Never", checked: never) { Task { await store.setThreadAutoSettle(thread.id, disabled: true) } },
        ]))
        items.append(SMItem(title: "Copy", icon: "doc.on.doc", separatorBefore: true, children: copySMItems(thread)))
        items.append(SMItem(title: "Project settings", icon: "gearshape") { openSettings(.projects) })
        items.append(SMItem(title: "Archive thread", icon: "archivebox", enabled: !running, separatorBefore: true,
                            confirmTitle: confirmArchive ? "Click again to archive" : nil) { archive([thread.id]) })
        items.append(SMItem(title: confirmDelete ? "Delete…" : "Delete", icon: "trash", destructive: true) { requestDelete([thread.id]) })
        return items
    }

    /// Menu groupé T3 (multi-sélection).
    private func bulkSMItems(_ ids: [String]) -> [SMItem] {
        let n = ids.count
        let threads = ids.compactMap { id in visibleThreads.first { $0.id == id } }
        let anyPinned = threads.contains { $0.pinned == true }
        let newGroup = SMItem(title: "New group…", separatorBefore: !existingGroups.isEmpty) { groupDialog = GroupDialogState(ids: ids, renaming: nil) }
        return [
            SMItem(title: anyPinned ? "Unpin (\(n))" : "Pin (\(n))") { setPinned(ids, !anyPinned) },
            SMItem(title: "Snooze (\(n))", children: snoozeSMItems(ids)),
            SMItem(title: "Settle (\(n))") { settle(ids) },
            SMItem(title: "Mark unread (\(n))") { ids.forEach { snoozes.markUnread($0) } },
            SMItem(title: "Regenerate titles (\(n))") { regenerateTitles(ids) },
            SMItem(title: "Add to group", children: existingGroups.map { g in SMItem(title: g) { setGroup(ids, g) } } + [newGroup]),
            SMItem(title: "Delete (\(n))…", destructive: true, separatorBefore: true) { requestDelete(ids) },
        ]
    }

    private func rowSMItems(_ thread: ThreadSummary) -> [SMItem] {
        if sb.selection.count > 1 && sb.selection.contains(thread.id) { return bulkSMItems(Array(sb.selection)) }
        return threadSMItems(thread)
    }

    /// Ligne brouillon T3 : nouveau thread non envoyé, menu Copy / Project settings / Discard draft.
    @ViewBuilder
    private var draftRow: some View {
        let text = store.selectedThreadId == nil ? promptText : (savedDraft?.text ?? "")
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let pid = store.selectedThreadId == nil ? draftProjectId ?? draftProject?.id : savedDraft?.projectId
            let project = store.shell?.projects.first { $0.id == pid }
            let selected = store.selectedThreadId == nil && page == nil
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    ProjectBadge(name: project?.name ?? "No project")
                    Text(project?.name ?? "No project").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                    Spacer(minLength: 6)
                    Text("Draft").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                }
                .frame(height: 20)
                Text(text.split(separator: "\n").first.map(String.init) ?? "New thread")
                    .font(.system(size: 14)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
            }
            .padding(10)
            .background(selected ? T3.selectedRow(scheme) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { startDraft(projectId: pid) }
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
            .accessibilityLabel("Draft thread")
        }
    }

    // ── Actions ──

    private func submitPrompt() {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingAttachments.isEmpty || !cx.citations.isEmpty else { return }
        if cx.interceptSend(store: store, text: promptText, resume: { submitPrompt() }) { return }

        if queued.editing != nil {
            queued.commitEdit(text: promptText, attachments: pendingAttachments)
            promptText = ""; pendingAttachments = []; return
        }
        if let (cmd, arg) = ComposerBuiltinCommand.parse(trimmed), cmd == .side || cmd == .btw {
            promptText = ""
            open(.sideChat)
            if !arg.isEmpty, let pid = store.activeProject?.id, let parent = store.selectedThreadId {
                Task {
                    let tid = await store.createThread(projectId: pid, title: String(arg.prefix(48)), isSideChat: true, parentThreadId: parent)
                    await store.sendTurn(text: arg, threadId: tid)
                }
            }
            return
        }
        if store.selectedThread?.runState.isWorking == true, let tid = store.selectedThreadId {
            let msg = cx.applyReply(promptText), atts = pendingAttachments
            promptText = ""; pendingAttachments = []
            let alt = (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.command)
            Task { await queued.submitFollowUp(text: msg, attachments: atts, threadId: tid,
                                               behavior: .resolve(pref: followUp, alternate: alt), store: store) }
            return
        }

        // Local slash shortcuts
        if trimmed == "/compact", let tid = store.selectedThreadId {
            promptText = ""
            Task { await store.compactThread(tid) }
            return
        }
        if trimmed == "/fork", let tid = store.selectedThreadId {
            promptText = ""
            Task { await store.forkThread(tid) }
            return
        }
        if trimmed == "/settle", let tid = store.selectedThreadId {
            promptText = ""
            Task { await store.settleThread(tid, settled: true) }
            return
        }

        let msg = cx.applyReply(promptText)
        let atts = pendingAttachments
        promptText = ""
        pendingAttachments = []
        let sentFrom = store.selectedThreadId
        Task {
            var target = store.selectedThreadId
            // T3 "Choose models" : un thread par modèle, chacun dans son worktree.
            if target == nil, cx.multiModels.count > 1, let project = draftProject ?? store.shell?.projects.first {
                await MultiModelSend.run(store: store, cx: cx, projectId: project.id, text: msg, attachments: atts,
                                         fallbackProvider: selectedProvider, runtimeMode: selectedMode,
                                         interactionMode: planMode ? "plan" : "default")
                return
            }
            if target == nil, let project = draftProject ?? store.shell?.projects.first {
                // T3 : approbation des commandes de worktree du projet ; Cancel bloque et rend le message.
                let wtScripts = useWorktree ? ProjectScriptStore.load(projectId: project.id).filter(\.runOnWorktreeCreate) : []
                if !wtScripts.isEmpty, !(await WorktreeLayoutApproval.shared.ensure(projectId: project.id, projectTitle: project.name, scripts: wtScripts)) {
                    promptText = msg; pendingAttachments = atts
                    return
                }
                // Brouillon T3 : le thread naît au premier message, titré par ce message.
                let title = String(msg.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
                if useWorktree, draftRepositories.count > 1 { await WorktreeRepositoriesAPI.save(base: store.baseURL, projectId: project.id, repositories: RepositorySelection.resolve(choices: draftRepositories, chosen: WorktreeRepositoriesPrefs.chosen(project.id)).selected) }
                target = await store.createThread(
                    projectId: project.id,
                    title: title.isEmpty ? "New thread" : title,
                    provider: ComposerSendTarget.resolve(threadProvider: nil, pickedModel: modelId ?? selectedModel, pickedExplicitly: true,
                                                         providers: store.providers, draftProvider: selectedProvider).provider,
                    runtimeMode: selectedMode,
                    interactionMode: planMode ? "plan" : "default",
                    useWorktree: useWorktree,
                    baseBranch: useWorktree && !WorktreeRepositoriesPrefs.base(project.id).isEmpty ? WorktreeRepositoriesPrefs.base(project.id) : nil
                )
                // T3 : dépôts choisis pour le worktree, repris par le bloc Repositories du thread.
                if useWorktree, let target, draftRepositories.count > 1 {
                    let sel = RepositorySelection.resolve(choices: draftRepositories, chosen: WorktreeRepositoriesPrefs.chosen(project.id)).selected
                    ThreadRepositories.set(target, sel.filter { $0 != project.rootPath })
                }
                if let p = PreviousWorktreeChoice.shared.picked, let target { PreviousWorktreeChoice.shared.picked = nil; await store.bindWorktree(threadId: target, to: p) }
                if !wtScripts.isEmpty, let target { Task { await WorktreeLayoutApproval.runWhenReady(store: store, threadId: target, scripts: wtScripts) } }
            }
            await cx.compactFirstIfNeeded(store: store, threadId: target)
            // T3 : le provider du thread gagne, sauf modèle choisi par l'utilisateur pour ce thread.
            let send = ComposerSendTarget.resolve(
                threadProvider: store.shell?.activeThreads.first { $0.id == target }?.providerInstanceId ?? (target == store.selectedThreadId ? store.selectedThread?.providerInstanceId : nil),
                pickedModel: modelId ?? selectedModel, pickedExplicitly: sentFrom == nil || modelPickedFor == sentFrom,
                providers: store.providers, draftProvider: selectedProvider)
            await store.sendTurn(
                text: msg,
                threadId: target,
                attachments: atts,
                provider: send.provider,
                modelId: send.model,
                runtimeMode: selectedMode,
                interactionMode: planMode ? "plan" : "default",
                effort: effort,
                thinking: ComposerTurnOptions.thinking(model: send.model, store: store),
                fastMode: ComposerTurnOptions.fastMode(model: send.model, store: store, fast: fast),
                agent: ComposerTurnOptions.agent(model: send.model, store: store)
            )
        }
    }

    private func createNewThread(useWorktree: Bool) {
        if let project = store.activeProject ?? store.shell?.projects.first {
            Task {
                _ = await store.createThread(
                    projectId: project.id,
                    title: "Nouveau thread",
                    provider: selectedProvider,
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
        case .settle: Task { await store.settleThread(tid, settled: true) }
        case .side, .btw: open(.sideChat)
        }
    }

    /// ⌥⌘N "New thread without a project" : brouillon dans le projet intégré "No project" du daemon.
    private func startDraftWithoutProject() {
        Task { if let id = await store.ensureNoProject() { startDraft(projectId: id) } }
    }

    private func startDraft(projectId: String? = nil) {
        if let projectId { draftProjectId = projectId }
        page = nil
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

    /// Lance un script de projet dans un terminal intégré, comme T3.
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
        case "toggleRight": showRightPanel.toggle()
        case "toggleTerminal": toggleTerminal()
        case "toggleEnvCard": showEnvCard.toggle()
        case "back": if page == .usage { page = nil } else { goBack() }
        case "forward": goForward()
        case "usage": page = .usage
        case "pullRequests": page = .pullRequests
        case "issues": page = .issues
        case "workflows": page = .workflows
        case "addProject": showAddProject = true
        case "find": if store.selectedThreadId != nil { showFind = true }
        case "closeTab": closeTab(rightSurface)
        case "reopenTab": reopenClosedTab()
        case "rename": if let t = store.selectedThread { startRename(t) }
        case "welcome": showWelcome = true
        case "pin": if let t = store.selectedThread { setPinned([t.id], t.pinned != true) }
        case "settle": if let t = store.selectedThread { settle([t.id]) }
        case "providerSettings": openSettings(.providers)
        case "sharingSettings": openSettings(.sharing)
        case "scheduledSettings": openSettings(.scheduled)
        case let c where c.hasPrefix("draftIn:"): startDraft(projectId: String(c.dropFirst(8)))
        default: break
        }
    }

    private func attachFileViaPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) {
            Task {
                if let ref = await store.uploadAttachment(
                    filename: url.lastPathComponent,
                    mime: "application/octet-stream",
                    data: data
                ) {
                    pendingAttachments.append(ref)
                }
            }
        }
    }
}

struct GroupDialogState {
    let ids: [String]
    let renaming: String?
}

enum MainPage: String {
    case pullRequests, issues, usage, workflows
    var title: String {
        switch self {
        case .pullRequests: return "Pull requests"
        case .issues: return "Issues"
        case .usage: return "Usage"
        case .workflows: return "Workflows"
        }
    }
}

extension Notification.Name {
    static let fondationCommand = Notification.Name("fondation.command")
}

struct PaletteRowStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(hover || configuration.isPressed ? 0.07 : 0)))
            .onHover { hover = $0 }
    }
}

/// Snooze et non-lu : état local par appareil (T3 les garde aussi côté client pour les presets).
@MainActor
@Observable
final class ThreadSnoozeStore {
    private(set) var until: [String: Double]
    private(set) var unread: Set<String>
    private let d = UserDefaults.standard

    init() {
        until = (d.dictionary(forKey: "fondation.snoozes") as? [String: Double]) ?? [:]
        unread = Set(d.stringArray(forKey: "fondation.unread") ?? [])
    }

    static let presets: [(String, () -> Date)] = [
        ("In 1 hour", { Date().addingTimeInterval(3600) }),
        ("In 3 hours", { Date().addingTimeInterval(3 * 3600) }),
        ("Today 18:00", { Calendar.current.date(bySettingHour: 18, minute: 0, second: 0, of: Date()) ?? Date() }),
        ("Tomorrow 09:00", { Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date().addingTimeInterval(86400)) ?? Date() }),
        ("Next week", { Date().addingTimeInterval(7 * 86400) }),
    ]

    var snoozedIds: [String] { until.filter { $0.value > Date().timeIntervalSince1970 }.map(\.key) }
    func isSnoozed(_ id: String) -> Bool { (until[id] ?? 0) > Date().timeIntervalSince1970 }
    func snooze(_ id: String, until date: Date) { until[id] = date.timeIntervalSince1970; save() }
    func wake(_ id: String) { until[id] = nil; save() }
    func isUnread(_ id: String) -> Bool { unread.contains(id) }
    func markUnread(_ id: String) { unread.insert(id); save() }
    func markRead(_ id: String) { if unread.remove(id) != nil { save() } }
    private func save() {
        d.set(until, forKey: "fondation.snoozes")
        d.set(Array(unread), forKey: "fondation.unread")
    }
}

extension TurnItem {
    /// Texte cherchable par la barre "Find in thread" (⌘F).
    var searchableText: String {
        [kind.text, kind.command, kind.path, kind.title, kind.markdown, kind.message, kind.summary, kind.body, kind.query]
            .compactMap { $0 }.joined(separator: " ")
    }
}
