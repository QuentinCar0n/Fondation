import AppKit
import FondationKit
import SwiftUI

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
    case diff = "Diff"
    case files = "Files"
    case terminal = "Terminal"
    case pullRequest = "PR & Issues"
    case browser = "Browser"
    case device = "Device"
    case sideChat = "Side Chat"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .diff: return "doc.text.magnifyingglass"
        case .files: return "folder"
        case .terminal: return "terminal"
        case .pullRequest: return "arrow.triangle.pull"
        case .browser: return "globe"
        case .device: return "iphone"
        case .sideChat: return "bubble.left.and.bubble.right"
        }
    }
}

@main
struct FondationMacApp: App {
    @State private var store = FondationStoreViewModel()
    @State private var supervisor = DaemonSupervisor()
    @State private var voice = VoiceController()

    var body: some Scene {
        WindowGroup("Fondation Ultra") {
            FondationMacRootView(store: store, supervisor: supervisor, voice: voice)
                .frame(minWidth: 1120, minHeight: 700)
                .task {
                    await supervisor.ensureDaemonRunning()
                    store.startSync()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    supervisor.shutdownIfOwned()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact)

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
                case .pullRequest:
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

    @State private var rightSurface: RightSurface = .diff
    @State private var showRightPanel = true
    @State private var showEnvPopover = false
    @State private var showSearchSheet = false
    @State private var showSettledDrawer = false
    @State private var searchQuery = ""
    @State private var newBranchName = ""
    @State private var renamingThreadId: String?
    @State private var renameDraft = ""

    private var preferredScheme: ColorScheme? {
        switch store.settings?.theme {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    var body: some View {
        ZStack {
            if store.settings?.translucentSidebar ?? true {
                TranslucentSidebarView()
                    .ignoresSafeArea()
            } else {
                FondationPalette.rightPanelBg(scheme).ignoresSafeArea()
            }

            HStack(spacing: 0) {
                sidebar
                    .frame(width: 254)

                // Opaque inset rounded T3 workspace sheet next to translucent macOS sidebar
                HStack(spacing: 0) {
                    chatColumn
                    if showRightPanel {
                        Divider()
                        rightPanel
                            .frame(width: 416)
                    }
                }
                .background(FondationPalette.contentBg(scheme))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(FondationPalette.hairline(scheme), lineWidth: 1)
                )
                .shadow(color: .black.opacity(scheme == .dark ? 0.38 : 0.09), radius: 14, y: 4)
                .padding(.top, 7)
                .padding(.trailing, 7)
                .padding(.bottom, 7)
            }
        }
        .preferredColorScheme(preferredScheme)
        .sheet(isPresented: $showSearchSheet) { commandPalette }
        .onChange(of: store.shell?.activeThreads) { _, threads in
            let working = threads?.contains(where: { $0.runState.isWorking }) ?? false
            supervisor.updateKeepAwake(isWorking: working, enabled: store.settings?.keepAwakeWhileWorking ?? true)
        }
    }

    // ── Left Frosted Sidebar ──

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Fondation Ultra")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    showSearchSheet = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("k", modifiers: .command)
                .help("Palette de commandes & Recherche (⌘K)")

                Button {
                    addProjectViaPanel()
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .help("Ajouter un dossier projet")

                Button {
                    createNewThread(useWorktree: false)
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("n", modifiers: .command)
                .help("Nouveau thread (⌘N)")
            }
            .padding(.top, 28)
            .padding(.horizontal, 14)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if let shell = store.shell {
                        ForEach(shell.projects) { project in
                            HStack(spacing: 8) {
                                Text(project.monogram)
                                    .font(.system(size: 9.5, weight: .bold))
                                    .frame(width: 18, height: 18)
                                    .background(FondationPalette.terracotta.opacity(0.22))
                                    .foregroundStyle(FondationPalette.terracotta)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                                Text(project.name)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    Task {
                                        _ = await store.createThread(
                                            projectId: project.id,
                                            title: "Nouveau thread",
                                            provider: selectedProvider,
                                            runtimeMode: selectedMode,
                                            interactionMode: planMode ? "plan" : "default"
                                        )
                                    }
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                            .padding(.bottom, 2)

                            let projectThreads = shell.activeThreads
                                .filter { $0.projectId == project.id && $0.isSideChat != true }
                                .sorted { ($0.pinned == true ? 1 : 0) > ($1.pinned == true ? 1 : 0) }

                            ForEach(projectThreads) { thread in
                                threadRow(thread)
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(store.isConnected ? "Aucun projet" : "Connexion à fondationd…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Button("Ouvrir un dossier…") { addProjectViaPanel() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        .padding(14)
                    }

                    if showSettledDrawer && !store.settledThreads.isEmpty {
                        Divider().padding(.vertical, 8)
                        Text("Settled")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                        ForEach(store.settledThreads) { t in
                            HStack {
                                Text(t.title).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                                Spacer()
                                Button("Restaurer") {
                                    Task { await store.settleThread(t.id, settled: false) }
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5))
                                .foregroundStyle(FondationPalette.terracotta)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                        }
                    }
                }
            }

            Divider().opacity(0.4)

            VStack(spacing: 8) {
                Button {
                    showSettledDrawer.toggle()
                    if showSettledDrawer { Task { await store.refreshSettledThreads() } }
                } label: {
                    HStack {
                        Text("Settled")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(store.shell?.settledCount ?? 0) ›")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)

                HStack(spacing: 6) {
                    Circle()
                        .fill(store.isRealtimeStreaming ? FondationPalette.doneGreen
                              : (store.isConnected ? FondationPalette.amber : FondationPalette.diffRed))
                        .frame(width: 7, height: 7)
                    Text(store.shell?.environment.rssMegabytes ?? "offline")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(FondationPalette.doneGreen)
                    Spacer()
                    Text(store.isRealtimeStreaming ? "WS live" : "fondationd")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private func threadRow(_ thread: ThreadSummary) -> some View {
        Button {
            Task {
                await store.loadThread(thread.id)
                await store.refreshProjectContext(projectId: thread.projectId)
            }
        } label: {
            HStack(spacing: 6) {
                if thread.pinned == true {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(FondationPalette.terracotta)
                }
                if thread.parentThreadId != nil {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                Text(thread.title)
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if thread.pendingApprovals > 0 {
                    Text("\(thread.pendingApprovals)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(FondationPalette.terracotta)
                        .clipShape(Capsule())
                } else if thread.runState.isWorking {
                    ProgressView().controlSize(.mini)
                } else if thread.runState.kind == "completed" {
                    Text("✓")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(FondationPalette.doneGreen)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .background(store.selectedThreadId == thread.id ? Color.primary.opacity(0.11) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .contextMenu {
            Button("Épingler / Désépingler") {
                Task { await store.updateThread(threadId: thread.id, pinned: !(thread.pinned ?? false)) }
            }
            Button("Forker le thread") {
                Task { await store.forkThread(thread.id) }
            }
            Button("Compacter le contexte") {
                Task { await store.compactThread(thread.id) }
            }
            Divider()
            Button("Settle (Archiver)") {
                Task { await store.settleThread(thread.id, settled: true) }
            }
            Button("Supprimer", role: .destructive) {
                Task { await store.deleteThread(thread.id) }
            }
        }
    }

    // ── Center Chat Column ──

    private var chatColumn: some View {
        VStack(spacing: 0) {
            // Header bar
            HStack(spacing: 10) {
                Text(store.selectedThread?.title ?? "Fondation Ultra")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)

                if let br = store.selectedThread?.branch {
                    Label(br, systemImage: "arrow.branch")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(FondationPalette.surfaceCard(scheme))
                        .clipShape(Capsule())
                }
                if store.selectedThread?.worktreePath != nil {
                    Text("worktree")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(FondationPalette.workingBlue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(FondationPalette.workingBlue.opacity(0.14))
                        .clipShape(Capsule())
                }

                Spacer()

                // Floating Environment / Git Popover (T3 signature control)
                Button {
                    showEnvPopover.toggle()
                    if showEnvPopover, let pid = store.activeProject?.id {
                        Task { await store.refreshGit(projectId: pid) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "laptopcomputer")
                        Text(store.shell?.environment.name ?? "Mac")
                            .font(.system(size: 11.5))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(FondationPalette.surfaceCard(scheme))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showEnvPopover) { environmentPopover }

                Button {
                    rightSurface = .terminal
                    showRightPanel = true
                } label: {
                    Image(systemName: "terminal")
                }
                .buttonStyle(.plain)
                .keyboardShortcut("j", modifiers: .command)
                .help("Terminal PTY (⌘J)")

                Button {
                    showRightPanel.toggle()
                } label: {
                    Image(systemName: "rectangle.righthalf.inset.filled")
                }
                .buttonStyle(.plain)
                .keyboardShortcut("\\", modifiers: .command)
                .help("Afficher/masquer le panneau droit (⌘\\)")
            }
            .frame(height: 44)
            .padding(.horizontal, 18)

            Divider()

            // Timeline + Vertical Minimap Ticks
            ScrollViewReader { proxy in
                ZStack(alignment: .trailing) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if let page = store.currentPage {
                                if page.hasEarlier, let gap = page.gapBeforeOrdinal {
                                    Button("Charger les messages précédents (\(page.totalItems - UInt64(page.items.count)) restants)") {
                                        Task { await store.loadThread(page.thread.id, includeDiff: false, beforeOrdinal: gap) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .frame(maxWidth: .infinity)
                                }

                                ForEach(page.items) { item in
                                    TurnItemRow(
                                        item: item,
                                        liveCommandOutput: item.kind.commandId.flatMap { store.commandOutputs[$0] },
                                        callbacks: TurnItemCallbacks(
                                            onApprove: { reqId, mode, fb in
                                                Task { await store.respondApproval(requestId: reqId, mode: mode, feedback: fb) }
                                            },
                                            onAnswerQuestion: { reqId, ans in
                                                Task { await store.respondUserInput(requestId: reqId, answer: ans) }
                                            },
                                            onSubmitSecret: { reqId, secret, keychain in
                                                Task { await store.respondSecret(requestId: reqId, secretValue: secret, saveToKeychain: keychain) }
                                            },
                                            onApprovePlan: { itemId, approved, fb in
                                                Task { await store.approvePlan(itemId: itemId, approved: approved, feedback: fb) }
                                            },
                                            onRollbackCheckpoint: { cpId in
                                                Task { await store.rollbackCheckpoint(threadId: page.thread.id, checkpointId: cpId) }
                                            },
                                            onOpenChildThread: { cid in
                                                Task { await store.loadThread(cid) }
                                            },
                                            onOpenDiffFile: { _ in
                                                rightSurface = .diff
                                                showRightPanel = true
                                            },
                                            onFetchCommandOutput: { cid in
                                                Task { await store.fetchCommandOutput(commandId: cid) }
                                            },
                                            onSpeakText: { txt in
                                                voice.speak(txt)
                                            }
                                        )
                                    )
                                    .id(item.id)
                                }
                            } else {
                                VStack(spacing: 10) {
                                    Text("Fondation Ultra")
                                        .font(.system(size: 18, weight: .semibold))
                                    Text("Créez un thread (`⌘N`), tapez `/plan`, `/approve`, `/question`, `/html` sur Replay, ou lancez Claude Code / Codex / ACP.")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: 460)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 70)
                            }
                        }
                        .frame(maxWidth: 690)
                        .padding(24)
                        .frame(maxWidth: .infinity)
                    }

                    if let items = store.currentPage?.items, items.count > 2 {
                        TimelineMinimapView(items: items) { itemId in
                            withAnimation { proxy.scrollTo(itemId, anchor: .center) }
                        }
                    }
                }
            }

            // Minimal T3 + Anthropic Composer
            composerView
        }
    }

    private var composerView: some View {
        let isWorking = store.selectedThread?.runState.isWorking == true
        return VStack(spacing: 10) {
            if !pendingAttachments.isEmpty {
                HStack(spacing: 6) {
                    ForEach(pendingAttachments, id: \.hashBlake3) { att in
                        Label(att.filename, systemImage: "paperclip")
                            .font(.system(size: 11, design: .monospaced))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(FondationPalette.userBubble(scheme))
                            .clipShape(Capsule())
                    }
                    Spacer()
                }
            }

            TextField(
                isWorking ? "Réorienter l'agent en cours (Steer) ou Enter pour mettre en file…" : "Ask anything. @ files, /plan, /compact, /fork…",
                text: $promptText,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .lineLimit(1...6)
            .onSubmit { submitPrompt() }

            HStack(spacing: 8) {
                Button {
                    attachFileViaPanel()
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Joindre un fichier ou une image (stockage BLAKE3)")

                Picker("", selection: $selectedProvider) {
                    if store.providers.isEmpty {
                        Text("Claude Code").tag("claude-default")
                        Text("Replay").tag("replay")
                    } else {
                        ForEach(store.providers) { p in
                            Text(p.label).tag(p.instanceId)
                        }
                    }
                }
                .labelsHidden()
                .frame(width: 126)

                Picker("", selection: $selectedMode) {
                    Text("Supervised").tag("supervised")
                    Text("Auto-accept").tag("auto_accept_edits")
                    Text("Auto").tag("auto")
                    Text("Full access").tag("full_access")
                }
                .labelsHidden()
                .frame(width: 112)

                Button {
                    planMode.toggle()
                } label: {
                    Text("Plan")
                        .font(.system(size: 11.5, weight: planMode ? .semibold : .regular))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(planMode ? FondationPalette.terracotta.opacity(0.2) : Color.clear)
                        .foregroundStyle(planMode ? FondationPalette.terracotta : .secondary)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Spacer()

                if isWorking, let tid = store.selectedThreadId {
                    Button {
                        Task { await store.cancelRun(threadId: tid) }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(FondationPalette.diffRed)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Arrêter le run (⌘.)")
                }

                Button {
                    submitPrompt()
                } label: {
                    Image(systemName: isWorking ? "arrow.turn.up.right" : "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(FondationPalette.terracotta)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingAttachments.isEmpty)
            }
        }
        .padding(14)
        .background(FondationPalette.surfaceCard(scheme))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(FondationPalette.strongBorder(scheme), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .frame(maxWidth: 690)
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
    }

    // ── Right Multi-Surface Panel (7 Surfaces + Pop-out) ──

    private var rightPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("", selection: $rightSurface) {
                    ForEach(RightSurface.allCases) { s in
                        Label(s.rawValue, systemImage: s.icon).tag(s)
                    }
                }
                .labelsHidden()
                .frame(width: 150)

                Spacer()

                Button {
                    openWindow(id: "popout-surface", value: rightSurface.rawValue)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .help("Ouvrir dans une fenêtre macOS séparée")
            }
            .frame(height: 44)
            .padding(.horizontal, 12)

            Divider()

            switch rightSurface {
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
            case .pullRequest:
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
            case .device:
                DeviceSurfaceView(store: store)
            case .sideChat:
                SideChatView(store: store)
            }
        }
        .background(FondationPalette.rightPanelBg(scheme))
    }

    // ── Floating Environment & Git Popover ──

    private var environmentPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(store.activeProject?.name ?? store.shell?.environment.hostname ?? "Mac")
                    .font(.headline)
                Spacer()
                if let pid = store.activeProject?.id {
                    Button("Éditeur") { Task { await store.openInEditor(projectId: pid) } }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }

            if let st = store.gitStatus {
                HStack {
                    Label(st.branch ?? "detached", systemImage: "arrow.branch")
                        .font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Text("↑\(st.ahead) ↓\(st.behind) · \(st.dirtyFiles) mod.")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if let pid = store.activeProject?.id {
                HStack(spacing: 6) {
                    Button("Git Pull") { Task { await store.gitPull(projectId: pid) } }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("Worktree Thread") { createNewThread(useWorktree: true) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(FondationPalette.terracotta)
                }

                Divider()

                HStack {
                    TextField("Nouvelle branche…", text: $newBranchName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                    Button("Créer") {
                        let b = newBranchName
                        newBranchName = ""
                        Task { await store.createBranch(projectId: pid, name: b) }
                    }
                    .controlSize(.small)
                    .disabled(newBranchName.isEmpty)
                }

                if !store.gitRefs.isEmpty {
                    Text("Branches").font(.caption).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(store.gitRefs.filter { !$0.isRemote }.prefix(8)) { ref in
                                Button {
                                    Task { await store.switchBranch(projectId: pid, name: ref.name) }
                                } label: {
                                    HStack {
                                        Text(ref.name).font(.system(size: 11.5, design: .monospaced))
                                        Spacer()
                                        if ref.isCurrent {
                                            Image(systemName: "checkmark").font(.system(size: 10))
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 110)
                }
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    // ── Command Palette (⌘K) ──

    private var commandPalette: some View {
        VStack(spacing: 12) {
            TextField("Rechercher dans tous les threads (tantivy ⌘K)…", text: $searchQuery)
                .textFieldStyle(.roundedBorder)
                .onChange(of: searchQuery) { _, val in
                    Task { await store.search(val) }
                }
            List(store.searchResults) { hit in
                Button {
                    showSearchSheet = false
                    Task { await store.loadThread(hit.threadId) }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(hit.threadTitle).font(.headline)
                        Text(hit.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .buttonStyle(.plain)
            }
            HStack {
                Button("Nouveau thread") { showSearchSheet = false; createNewThread(useWorktree: false) }
                Button("Ouvrir Terminal") { showSearchSheet = false; rightSurface = .terminal; showRightPanel = true }
                Spacer()
                Button("Fermer") { showSearchSheet = false }
            }
        }
        .padding(16)
        .frame(width: 540, height: 380)
    }

    // ── Actions ──

    private func submitPrompt() {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingAttachments.isEmpty else { return }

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

        let msg = promptText
        let atts = pendingAttachments
        promptText = ""
        pendingAttachments = []
        Task {
            if store.selectedThreadId == nil {
                createNewThread(useWorktree: false)
                try? await Task.sleep(for: .milliseconds(150))
            }
            await store.sendTurn(
                text: msg,
                attachments: atts,
                provider: selectedProvider,
                modelId: selectedModel == "Default" ? nil : selectedModel,
                runtimeMode: selectedMode,
                interactionMode: planMode ? "plan" : "default"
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
