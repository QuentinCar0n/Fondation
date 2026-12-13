import FondationKit
import SwiftUI
import UIKit

enum MobileSurface: String, CaseIterable, Identifiable {
    case diff = "Diff"
    case files = "Files"
    case terminal = "Terminal"
    case pr = "PR & Issues"
    case browser = "Browser"
    case sideChat = "Side Chat"
    var id: String { rawValue }
}

@main
struct FondationMobileApp: App {
    // Arguments de lancement (`-FONDATION_DAEMON_URL http://...`, utilisés par agent-device --launch-args) ou variable d'environnement.
    @State private var store = FondationStoreViewModel(
        baseURL: UserDefaults.standard.string(forKey: "FONDATION_DAEMON_URL").flatMap(URL.init(string:))
            ?? FondationStoreViewModel.defaultBaseURL
    )
    @State private var voice = VoiceController()

    var body: some Scene {
        WindowGroup {
            // Coque T3 mobile (voir MobileShell.swift). L'ancienne vue reste disponible avec FONDATION_LEGACY_UI=1.
            Group {
                if ProcessInfo.processInfo.environment["FONDATION_LEGACY_UI"] == "1" {
                    FondationMobileRootView(store: store, voice: voice)
                } else if UserDefaults.standard.string(forKey: "FONDATION_WEB_SHELL") == "1" {
                    MobileShellView(store: store, voice: voice)
                } else {
                    // Référence : app iOS native de T3 (onglets + pile), voir MobileNativeRoot.swift.
                    MobileNativeRoot(store: store, voice: voice)
                }
            }
            .mobileAccountRoot(store: store) // [account] deep links, tunnel restore, device approval alert
            .task {
                store.startSync()
                MSNotifier.shared.start(store)
                // [browser] "Prendre la main" ouvre l'écran Browser sur l'onglet ; notification d'intervention.
                PreviewStreamRouter.open = { tab in MobileScreens.push(.browser(tabId: tab)) }
                BrowserInterventionNotifier.shared.start(store)
                MobileThreadA11yDump.startIfRequested() // [ios-threads] test hook, off unless -FONDATION_A11Y_HINT_DUMP 1
            }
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
                    .tabItem { Label("Réglages", systemImage: "gear") }
                }
            }
        }
        .tint(FondationPalette.terracotta)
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
                            Button("Fermer") { showInspectorSheet = false }
                        }
                    }
            }
        }
    }

    private var fleetList: some View {
        List {
            if let shell = store.shell {
                // Action-First Approval Inbox
                let pending = shell.activeThreads.filter { $0.pendingApprovals > 0 }
                if !pending.isEmpty {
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

                // Live Tantivy Search Results
                if !searchQuery.isEmpty && !store.searchResults.isEmpty {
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

                // Projects & Threads Fleet
                ForEach(shell.projects) { proj in
                    let threads = shell.activeThreads.filter { $0.projectId == proj.id && $0.isSideChat != true }
                    Section("\(proj.name) · \(shell.environment.rssMegabytes)") {
                        ForEach(threads) { t in
                            NavigationLink(value: t.id) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(t.title).font(.body).lineLimit(1)
                                        Text("\(t.branch ?? "main") · \(t.providerInstanceId)")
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
                                Button(t.pinned == true ? "Unpin" : "Pin") {
                                    Task { await store.updateThread(threadId: t.id, pinned: t.pinned != true) }
                                }
                                .tint(.orange)
                            }
                            .swipeActions(edge: .trailing) {
                                if let until = t.snoozedUntilMs, until > Int64(Date().timeIntervalSince1970 * 1000) {
                                    Button("Wake") { Task { await store.snoozeThread(t.id, until: nil) } }
                                        .tint(.blue)
                                }
                                Button("Settle") {
                                    Task { await store.settleThread(t.id, settled: true) }
                                }
                                .tint(FondationPalette.doneGreen)
                            }
                        }
                    }
                }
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
                                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                        Task { await store.respondApproval(requestId: reqId, mode: mode, feedback: fb) }
                                    },
                                    onAnswerQuestion: { reqId, ans in
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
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
                            Task { await store.cancelRun(threadId: threadId) }
                        } label: {
                            Image(systemName: "stop.circle.fill")
                                .font(.system(size: 28))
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
                            .font(.system(size: 28))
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
