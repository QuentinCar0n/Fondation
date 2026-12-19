import FondationKit
import SwiftUI
import UIKit
import FondationJumpspace

enum MobileSurface: String, CaseIterable, Identifiable {
    case diff = "Diff"
    case files = "Files"
    case terminal = "Terminal"
    case pr = "PR & Issues"
    case browser = "Browser"
    case devices = "Devices"
    case sideChat = "Side Chat"
    var id: String { rawValue }
}

@main
struct FondationMobileApp: App {
    // Arguments de lancement (`-FONDATION_DAEMON_URL http://...`, utilisés par agent-device --launch-args) ou variable d'environnement.
    // Then the environment used last (MobileActiveEnvironment).
    // Built lazily by SwiftUI, during the first view update: no hook or render here (see `init`).
    @State private var store: FondationStoreViewModel = {
        let s = FondationStoreViewModel(baseURL: MobileActiveEnvironment.launchURL())
        // Navigation by pushed routes: no thread picked from the disk cache either, or the first
        // frame of the "New chat" opening screen drew the cache's latest chat.
        s.draftRequested = true
        s.selectedThreadId = nil
        return s
    }()
    @State private var voice = VoiceController()
    /// [ios-parity2] Raccourcis de l'icône (Quick Actions) choisis à froid ou à chaud.
    @UIApplicationDelegateAdaptor(MobileShortcutAppDelegate.self) private var shortcutDelegate
    @Environment(\.scenePhase) private var scenePhase // [notices] suivi des notifications en arrière-plan
    /// Settings > Appearance > Text size: the agent's replies in every thread.
    @AppStorage(MobilePref.baseFontSize.key) private var baseFontSize = MobilePref.defaultBaseFontSize

    init() {
        MobilePref.migrate() // settings saved under a former key ("Show usage consumed")
        MobileLanguage.applyStored() // Settings > General > Language, read by iOS at launch
        MobileBotActivity.wireStopBridge() // [bots] Live Activity Stop, ready before any intent runs
        Jumpspace.register() // bundled extension: its entries follow Settings > Extensions (plan 5.6)
        MSTurnActivity.wireBridge() // [IOS-4] turn Live Activity Stop, Allow, Not now
        #if targetEnvironment(simulator)
        // Simulator tests against the Mac's own daemon: the simulator shares the Mac's loopback and
        // file system, so it can use the Mac's API token (FONDATION_DAEMON_TOKEN_FILE, as a launch
        // argument or a defaults key) for the bot routes that need it. A real iPhone goes through the
        // Fondation Connect tunnel, which is exempt, and never registers a local daemon.
        if let file = UserDefaults.standard.string(forKey: "FONDATION_DAEMON_TOKEN_FILE"), !file.isEmpty {
            let url = MobileActiveEnvironment.launchURL()
            if ["127.0.0.1", "localhost"].contains(url.host ?? "") {
                LocalDaemonAuth.shared.setProvider { LocalDaemonRegistration(baseURL: url, tokenFile: URL(fileURLWithPath: file)) }
            }
        }
        #endif
        // [connect] Launch latency: the tunnel opens before the first view, the store logs when
        // it has a fresh shell and a live stream (Caches/relay-tunnel.log).
        AccountRelayTunnel.appendDiagnostic("[app] launch")
        FondationStoreViewModel.diagnostic = { AccountRelayTunnel.appendDiagnostic($0) }
        MobileActiveEnvironment.warmStart(MobileActiveEnvironment.launchURL())
        CrashDiagnosticsCollector.shared.start() // MetricKit crashes, kept locally (Settings > Diagnostics)
        _ = MobileLaunchRoute.restoreTrigger // reads LaunchSession before the first screen picks its route
        #if DEBUG
        // Design-check renders draw offscreen and quit: only once launching has finished, never
        // inside an App or @State initializer (view update). `scripts/check-debug-hooks.sh`.
        _ = NotificationCenter.default.addObserver(forName: UIApplication.didFinishLaunchingNotification,
                                                   object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { MobileWordmarkHeroRenders.runIfRequested() } // inert without -FONDATION_RENDER_WORDMARK_HERO
            MainActor.assumeIsolated { MobileHostRelaunchRenders.runIfRequested() } // inert without -FONDATION_RENDER_HOST_RELAUNCH
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            // Coque T3 mobile (voir MobileShell.swift). L'ancienne vue reste disponible avec FONDATION_LEGACY_UI=1.
            Group {
                if ProcessInfo.processInfo.environment["FONDATION_LEGACY_UI"] == "1" {
                    FondationMobileRootView(store: store, voice: voice)
                } else if UserDefaults.standard.string(forKey: "FONDATION_WEB_SHELL") == "1" {
                    MobileShellView(store: store, voice: voice)
                } else if PadShell.enabled {
                    // iPad : onglets adaptables en barre latérale (Pad/PadRoot.swift).
                    PadRoot(store: store, voice: voice)
                } else {
                    // Référence : app iOS native de T3 (onglets + pile), voir MobileNativeRoot.swift.
                    MobileNativeRoot(store: store, voice: voice)
                }
            }
            // [notices] One place for requests: banner at the top, inbox sheet (FondationKit).
            .overlay { NoticeSurfaceHost() }
            .protocolCompatibilityBanner(store) // other device too old or too new (FondationKit WireCompatibility.swift)
            .task { ChatPerfProbe.startIfRequested(store: store) } // perf bench, inert without FONDATION_PERF_PROBE
            .environment(\.providerMarks, ProviderMarks(store.providers)) // badge des comptes (lignes de fil)
            .environment(\.timelineReplyScale, CGFloat(MobilePref.replyScale(baseFontSize: baseFontSize)))
            .mobileTextStyle() // Font, Monospace font, Code font size, Render math (MobileTextStyle.swift)
            // Logo T3 des lignes "Context handoff" (TimelineHandoffRow, FondationKit).
            .environment(\.timelineProviderLogo, TimelineProviderLogo { _, driver, size in
                AnyView(MobileProviderLogo(provider: driver, size: size))
            })
            .mobileAccountRoot(store: store) // [account] deep links, tunnel restore, device approval alert
            .onChange(of: store.baseURL) { _, url in MobileActiveEnvironment.save(url) } // [connect]
            .deviceConnectorsHost(baseURL: store.baseURL) // [connectors] canal fondation-device et invites d'approbation
            .msDebugDeepLinks(store: store) // [ios-settings] liens de test, Debug seulement
            .msDictationLive(store: store) // [voice] Live Activity de dictée, alertes micro, dictées enregistrées
            .mobileWidgetPublisher(store: store) // [ios-parity2] widgets Agents et Usage, raccourcis de l'icône
            .mobileWhatsNew(store: store) // release notes, once per edition (MobileWhatsNew.swift)
            .mobilePairingHost(store: store) // pairing links, -FONDATION_SCREEN pair, "pair again" (MobilePairing.swift)
            .task {
                // iOS navigates by pushed routes: the store must never pick a thread on its own.
                // Without this, the first shell after launch selected the latest thread and the
                // "New chat" opening screen turned into that chat.
                store.draftRequested = true
                store.startSync()
                MobileDictation.shared.bind(store) // [voice] moteurs Mac et cloud via l'environnement connecté
                MSNotifier.shared.start(store)
                // [notices] Device approvals, pairing requests, connection: one notice center.
                AppNoticeSources.start(store: store) { [store] in store.shell?.environment.name ?? "your Mac" }
                MSTurnActivity.shared.start(store) // [connect] Live Activity locale du tour en cours
                MobileBotActivity.shared.start(store) // [bots] Live Activity of a bot at work, Stop = global stop
                // [browser] "Prendre la main" ouvre l'écran Browser sur l'onglet ; notification d'intervention.
                PreviewStreamRouter.open = { tab in MobileScreens.push(.browser(tabId: tab)) }
                BrowserInterventionNotifier.shared.start(store)
                MobileThreadA11yDump.startIfRequested() // [ios-threads] test hook, off unless -FONDATION_A11Y_HINT_DUMP 1
            }
        }
        // [notices] Notifications locales quand l'app passe en arrière-plan (MSNotifier).
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                MSNotifier.shared.didEnterBackground()
                ThreadScrollPositions.shared.flush() // reading position kept if iOS evicts the app
                LaunchSession.shared.endCleanly()
            }
            if phase == .active { MSNotifier.shared.didBecomeActive(); LaunchSession.shared.resume() } // [notices] presence for the other devices
        }
        .backgroundTask(.appRefresh(MSNotifier.refreshTaskId)) {
            await MSNotifier.shared.backgroundRefresh()
        }
    }
}

struct FondationMobileRootView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController

    @State private var hostInput = "http://127.0.0.1:7433"
    @State private var promptText = ""
    @State private var selectedProvider = "claude-default"
    @State private var planMode = false
    @State private var activeSurface: MobileSurface = .diff
    @State private var showInspectorSheet = false
    @State private var showQRScanner = false
    @State private var searchQuery = ""

    var body: some View {
        Group {
            if sizeClass == .regular {
                // Native iPadOS 3-column NavigationSplitView layout
                NavigationSplitView {
                    fleetList
                        .navigationTitle("Fondation")
                } content: {
                    if let tid = store.selectedThreadId {
                        mobileThreadView(threadId: tid)
                    } else {
                        ContentUnavailableView("Sélectionnez un thread", systemImage: "bubble.left.and.bubble.right")
                    }
                } detail: {
                    inspectorContainer
                }
            } else {
                // Native iPhone Action-First TabView
                TabView {
                    NavigationStack {
                        fleetList
                            .navigationTitle("Fondation")
                            .navigationDestination(for: String.self) { tid in
                                mobileThreadView(threadId: tid)
                            }
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button {
                                        if let pid = store.activeProject?.id {
                                            Task {
                                                _ = await store.createThread(
                                                    projectId: pid,
                                                    title: "Nouveau thread",
                                                    provider: selectedProvider
                                                )
                                            }
                                        }
                                    } label: {
                                        Image(systemName: "square.and.pencil")
                                    }
                                }
                            }
                    }
                    .tabItem { Label("Flotte", systemImage: "bubble.left.and.bubble.right") }

                    NavigationStack {
                        inspectorContainer
                            .navigationTitle(activeSurface.rawValue)
                            .navigationBarTitleDisplayMode(.inline)
                    }
                    .tabItem { Label("Inspecteur", systemImage: "sidebar.right") }

                    NavigationStack {
                        mobileSettingsForm
                            .navigationTitle("Appairage")
                    }
                    .tabItem { Label("Réglages", systemImage: "gearshape") }
                }
            }
        }
        .tint(T3M.primary)
        .sheet(isPresented: $showQRScanner) {
            QRScannerSheet { uri in
                _ = store.applyPairingURI(uri)
            }
        }
        .sheet(isPresented: $showInspectorSheet) {
            NavigationStack {
                inspectorContainer
                    .navigationTitle(activeSurface.rawValue)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showInspectorSheet = false }
                        }
                    }
            }
        }
    }

    private var fleetList: some View {
        // Découpé en sous-vues : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        List {
            if let shell = store.shell {
                fleetSections(shell)
            } else {
                ContentUnavailableView(
                    "Connexion à fondationd",
                    systemImage: "network",
                    description: Text("Scannez le QR code de votre Mac ou saisissez son adresse LAN/Tailscale dans Réglages.")
                )
            }
        }
        .searchable(text: $searchQuery, prompt: "Rechercher dans tous les threads…")
        .onChange(of: searchQuery) { _, val in
            Task { await store.search(val) }
        }
        .refreshable {
            await store.refreshShell()
        }
    }

    @ViewBuilder
    private func fleetSections(_ shell: ShellSnapshot) -> some View {
        // Action-First Approval Inbox
        let pending: [ThreadSummary] = shell.activeThreads.filter { $0.pendingApprovals > 0 }
        if !pending.isEmpty {
            approvalsSection(pending)
        }

        // Live Tantivy Search Results
        if !searchQuery.isEmpty && !store.searchResults.isEmpty {
            searchResultsSection
        }

        // Projects & Threads Fleet
        ForEach(shell.projects) { proj in
            projectSection(shell, proj)
        }
    }

    private func approvalsSection(_ pending: [ThreadSummary]) -> some View {
        Section("Actions requises (\(pending.count))") {
            ForEach(pending) { t in
                NavigationLink(value: t.id) {
                    HStack(spacing: 10) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundStyle(FondationPalette.terracotta)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.title).font(.headline)
                            Text("\(t.pendingApprovals) approbation(s) en attente")
                                .font(.caption)
                                .foregroundStyle(FondationPalette.terracotta)
                        }
                    }
                }
            }
        }
    }

    private var searchResultsSection: some View {
        Section("Résultats tantivy") {
            ForEach(store.searchResults) { hit in
                NavigationLink(value: hit.threadId) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hit.threadTitle).font(.subheadline.weight(.semibold))
                        Text(hit.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
        }
    }

    private func projectSection(_ shell: ShellSnapshot, _ proj: Project) -> some View {
        let threads: [ThreadSummary] = shell.activeThreads.filter { $0.projectId == proj.id && $0.isSideChat != true }
        return Section("\(proj.name) · \(shell.environment.rssMegabytes)") {
            ForEach(threads) { t in
                fleetRow(t)
            }
        }
    }

    private func fleetRow(_ t: ThreadSummary) -> some View {
        let subtitle: String = "\(t.branch ?? "main") · \(t.providerInstanceId)"
        return NavigationLink(value: t.id) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.title).font(.body).lineLimit(1)
                    Text(subtitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if t.runState.isWorking {
                    ProgressView().controlSize(.small)
                } else {
                    Text("+\(t.diffAdded)")
                        .font(.caption.monospaced())
                        .foregroundStyle(FondationPalette.doneGreen)
                }
            }
        }
        // T3 mobile : actions de balayage Pin / Unpin (début), Settle / Wake (fin).
        .swipeActions(edge: .leading) {
            Button {
                Task { await store.updateThread(threadId: t.id, pinned: t.pinned != true) }
            } label: { Label(t.pinned == true ? "Unpin" : "Pin", systemImage: t.pinned == true ? "pin.slash" : "pin") }
            .tint(MobileSwipeTint.pin).labelStyle(.iconOnly)
        }
        .swipeActions(edge: .trailing) { fleetTrailingActions(t) }
    }

    @ViewBuilder
    private func fleetTrailingActions(_ t: ThreadSummary) -> some View {
        let now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
        if let until = t.snoozedUntilMs, until > now {
            Button { Task { await store.snoozeThread(t.id, until: nil) } } label: { Label("Wake", systemImage: "alarm") }
                .tint(MobileSwipeTint.wake).labelStyle(.iconOnly)
        }
        Button {
            Task { await store.settleThread(t.id, settled: true) }
        } label: { Label("Settle", systemImage: "checkmark") }
        .tint(MobileSwipeTint.settle).labelStyle(.iconOnly)
    }

    @ViewBuilder
    private func mobileThreadView(threadId: String) -> some View {
        let isWorking = store.selectedThread?.runState.isWorking == true
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let items = store.currentPage?.items {
                        ForEach(items) { item in
                            TurnItemRow(
                                item: item,
                                liveCommandOutput: item.kind.commandId.flatMap { store.commandOutputs[$0] },
                                callbacks: TurnItemCallbacks(
                                    onApprove: { reqId, mode, fb in
                                        Haptics.play(.approval(mode: mode))
                                        Task { await store.respondApproval(requestId: reqId, mode: mode, feedback: fb) }
                                    },
                                    onAnswerQuestion: { reqId, ans in
                                        Haptics.tap()
                                        Task { await store.respondUserInput(requestId: reqId, answer: ans) }
                                    },
                                    onSubmitSecret: { reqId, sec, kc in
                                        Task { await store.respondSecret(requestId: reqId, secretValue: sec, saveToKeychain: kc) }
                                    },
                                    onApprovePlan: { itemId, ok, fb in
                                        Task { await store.approvePlan(itemId: itemId, approved: ok, feedback: fb) }
                                    },
                                    onRollbackCheckpoint: { cpId in
                                        Task { await store.rollbackCheckpoint(threadId: threadId, checkpointId: cpId) }
                                    },
                                    onOpenChildThread: { cid in
                                        Task { await store.loadThread(cid) }
                                    },
                                    onOpenDiffFile: { _ in
                                        activeSurface = .diff
                                        showInspectorSheet = true
                                    },
                                    onFetchCommandOutput: { cid in
                                        Task { await store.fetchCommandOutput(commandId: cid) }
                                    },
                                    onSpeakText: { txt in
                                        voice.speak(txt)
                                    }
                                )
                            )
                        }
                    }
                }
                .padding(16)
            }
            .background(FondationPalette.contentBg(scheme))

            Divider()

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Menu {
                        ForEach(store.providers) { p in
                            Button(p.label) { selectedProvider = p.instanceId }
                        }
                    } label: {
                        Text(selectedProvider)
                            .font(.caption.monospaced())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(FondationPalette.surfaceCard(scheme))
                            .clipShape(Capsule())
                    }

                    Button(planMode ? "Plan ✓" : "Plan") {
                        planMode.toggle()
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Spacer()

                    Button {
                        showInspectorSheet = true
                    } label: {
                        Label("Diff / Term", systemImage: "sidebar.right")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                HStack(spacing: 8) {
                    TextField(isWorking ? "Réorienter (Steer)…" : "Message…", text: $promptText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)

                    if isWorking {
                        Button {
                            Haptics.play(.stop)
                            Task { await store.cancelRun(threadId: threadId) }
                        } label: {
                            Image(systemName: "stop.circle.fill")
                                .font(.scaled(28))
                                .foregroundStyle(FondationPalette.diffRed)
                        }
                    }

                    Button {
                        let msg = promptText
                        promptText = ""
                        Task {
                            await store.sendTurn(
                                text: msg,
                                provider: nil, // provider du thread (règle T3), jamais claude-default d'office
                                interactionMode: planMode ? "plan" : "default"
                            )
                        }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.scaled(28))
                            .foregroundStyle(FondationPalette.terracotta)
                    }
                    .disabled(promptText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(12)
            .background(FondationPalette.rightPanelBg(scheme))
        }
        .navigationTitle(store.currentPage?.thread.title ?? "Thread")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: threadId) {
            await store.loadThread(threadId)
            if let pid = store.activeProject?.id {
                await store.refreshProjectContext(projectId: pid)
            }
        }
    }

    private var inspectorContainer: some View {
        VStack(spacing: 0) {
            Picker("Surface", selection: $activeSurface) {
                ForEach(MobileSurface.allCases) { s in
                    Text(s.rawValue).tag(s)
                }
            }
            .pickerStyle(.segmented)
            .padding(10)

            Divider()

            switch activeSurface {
            case .diff:
                DiffInspectorView(store: store) { comment in
                    Task { await store.sendTurn(text: comment) }
                }
            case .files:
                FilesExplorerView(store: store) { quote in
                    promptText += quote
                }
            case .terminal:
                LiveTerminalView(store: store)
            case .pr:
                PullRequestsSurfaceView(store: store) { issue in
                    if let pid = store.activeProject?.id {
                        Task {
                            let tid = await store.createThread(projectId: pid, title: "#\(issue.number) \(issue.title)")
                            await store.sendTurn(text: "Résoudre l'issue #\(issue.number) : \(issue.title)", threadId: tid)
                        }
                    }
                }
            case .browser:
                BrowserPreviewView()
            case .devices:
                MobileDevicesSurface(store: store)
            case .sideChat:
                SideChatView(store: store)
            }
        }
    }

    private var mobileSettingsForm: some View {
        Form {
            Section("Appairage rapide (Ed25519 QR)") {
                Button {
                    showQRScanner = true
                } label: {
                    Label("Scanner le QR code du Mac", systemImage: "qrcode.viewfinder")
                }
            }
            Section("Serveur fondationd (LAN / Tailscale)") {
                TextField("http://mac-studio.local:7433", text: $hostInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Connecter") {
                    if let url = URL(string: hostInput) {
                        store.reconnect(to: url)
                    }
                }
            }
            Section("État temps réel") {
                LabeledContent("WebSocket", value: store.isRealtimeStreaming ? "Streaming live" : (store.isConnected ? "Connecté" : "Hors ligne"))
                if let env = store.shell?.environment {
                    LabeledContent("Hôte", value: env.hostname)
                    LabeledContent("RAM serveur", value: env.rssMegabytes)
                    if let ts = env.tailscaleIp {
                        LabeledContent("Tailscale", value: ts)
                    }
                }
            }
            if !store.schedules.isEmpty {
                Section("Tâches planifiées") {
                    ForEach(store.schedules) { t in
                        HStack {
                            Text(t.title)
                            Spacer()
                            Button("Run") { Task { await store.runScheduleNow(t.id) } }
                        }
                    }
                }
            }
        }
        .task { await store.refreshAdminData() }
    }
}
