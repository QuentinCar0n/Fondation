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
    case pullRequest = "Pull Request"
    case browser = "Browser"
    case device = "Device"
    var id: String { rawValue }
}

@main
struct FondationMacApp: App {
    @State private var store = FondationStoreViewModel()

    var body: some Scene {
        WindowGroup("Fondation Ultra") {
            FondationMacRootView(store: store)
                .frame(minWidth: 1080, minHeight: 680)
                .task { store.startSync() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact)

        WindowGroup("Surface", id: "popout-surface", for: String.self) { $surfaceName in
            VStack(alignment: .leading) {
                Text("Pop-out · \(surfaceName ?? "Diff")")
                    .font(.headline)
                    .padding()
                DiffInspectorView(files: store.currentDiffs) { comment in
                    Task { await store.sendTurn(text: comment) }
                }
            }
            .frame(minWidth: 520, minHeight: 480)
        }
    }
}

struct FondationMacRootView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @Bindable var store: FondationStoreViewModel

    @State private var promptText = ""
    @State private var selectedProvider = "claude-default"
    @State private var selectedMode = "auto"
    @State private var rightSurface: RightSurface = .diff
    @State private var showRightPanel = true
    @State private var showEnvPopover = false
    @State private var showSearchSheet = false
    @State private var searchQuery = ""

    var body: some View {
        ZStack {
            TranslucentSidebarView()
                .ignoresSafeArea()

            HStack(spacing: 0) {
                sidebar
                    .frame(width: 248)

                // Opaque inset rounded T3 workspace sheet next to translucent sidebar
                HStack(spacing: 0) {
                    chatColumn
                    if showRightPanel {
                        Divider()
                        rightPanel
                            .frame(width: 396)
                    }
                }
                .background(FondationPalette.contentBg(scheme))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(FondationPalette.hairline(scheme), lineWidth: 1)
                )
                .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.08), radius: 14, y: 4)
                .padding(.top, 7)
                .padding(.trailing, 7)
                .padding(.bottom, 7)
            }
        }
        .sheet(isPresented: $showSearchSheet) {
            commandPalette
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Fondation Ultra")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    showSearchSheet = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12.5))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("k", modifiers: .command)

                Button {
                    if let firstProject = store.shell?.projects.first {
                        Task {
                            await store.createThread(
                                projectId: firstProject.id,
                                title: "Nouveau thread",
                                provider: selectedProvider,
                                runtimeMode: selectedMode
                            )
                        }
                    } else {
                        Task {
                            await store.createProject(name: "Fondation Ultra", rootPath: FileManager.default.currentDirectoryPath)
                        }
                    }
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 12.5))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("n", modifiers: .command)
            }
            .padding(.top, 26)
            .padding(.horizontal, 14)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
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
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 8)

                            let projectThreads = shell.activeThreads.filter { $0.projectId == project.id }
                            ForEach(projectThreads) { thread in
                                Button {
                                    Task { await store.loadThread(thread.id) }
                                } label: {
                                    HStack {
                                        Text(thread.title)
                                            .font(.system(size: 12.5))
                                            .lineLimit(1)
                                        Spacer()
                                        if thread.runState.isWorking {
                                            Text("Working")
                                                .font(.system(size: 11))
                                                .foregroundStyle(FondationPalette.workingBlue)
                                        } else if thread.runState.kind == "completed" {
                                            Text("✓ Done")
                                                .font(.system(size: 11))
                                                .foregroundStyle(FondationPalette.doneGreen)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        store.selectedThreadId == thread.id
                                            ? Color.primary.opacity(0.1)
                                            : Color.clear
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                                .padding(.horizontal, 8)
                            }
                        }
                    } else {
                        Text(store.isConnected ? "Aucun projet" : "Connexion à fondationd…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(14)
                    }
                }
            }

            Divider().opacity(0.4)

            VStack(spacing: 8) {
                HStack {
                    Text("Settled")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(store.shell?.settledCount ?? 0) ›")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Circle()
                        .fill(store.isConnected ? FondationPalette.doneGreen : FondationPalette.diffRed)
                        .frame(width: 7, height: 7)
                    Text(store.shell?.environment.rssMegabytes ?? "offline")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(FondationPalette.doneGreen)
                    Spacer()
                    Text("fondationd")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
    }

    private var chatColumn: some View {
        VStack(spacing: 0) {
            HStack {
                Text(store.currentPage?.thread.title ?? "Fondation Ultra")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    showEnvPopover.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showEnvPopover) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(store.shell?.environment.hostname ?? "Mac")
                            .font(.headline)
                        Text("Branch: \(store.currentPage?.thread.branch ?? "main")")
                            .font(.system(size: 12, design: .monospaced))
                        Text("Changes: +\(store.currentPage?.thread.diffAdded ?? 0) -\(store.currentPage?.thread.diffRemoved ?? 0)")
                            .font(.system(size: 12, design: .monospaced))
                    }
                    .padding(14)
                    .frame(width: 220)
                }

                Button {
                    showRightPanel.toggle()
                } label: {
                    Image(systemName: "rectangle.righthalf.inset.filled")
                }
                .buttonStyle(.plain)
                .keyboardShortcut("\\", modifiers: .command)
            }
            .frame(height: 44)
            .padding(.horizontal, 18)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let items = store.currentPage?.items {
                        ForEach(items) { item in
                            TurnItemRow(item: item) { reqId, approve in
                                Task { await store.respondApproval(requestId: reqId, approve: approve) }
                            }
                        }
                    } else {
                        Text("Créez un thread (`⌘N`) ou démarrez `fondationd up` pour piloter Claude Code, Codex ou ACP.")
                            .font(.system(size: 13.5))
                            .foregroundStyle(.secondary)
                            .padding(.top, 40)
                    }
                }
                .frame(maxWidth: 680)
                .padding(24)
                .frame(maxWidth: .infinity)
            }

            // Minimal T3 Composer
            VStack(spacing: 12) {
                TextField("Ask anything. @ files, / commands…", text: $promptText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .lineLimit(1...6)
                    .onSubmit {
                        let msg = promptText
                        promptText = ""
                        Task { await store.sendTurn(text: msg, provider: selectedProvider, runtimeMode: selectedMode) }
                    }

                HStack {
                    Picker("", selection: $selectedProvider) {
                        Text("Claude Code").tag("claude-default")
                        Text("Replay (dev)").tag("replay")
                    }
                    .labelsHidden()
                    .frame(width: 124)

                    Picker("", selection: $selectedMode) {
                        Text("Supervised").tag("supervised")
                        Text("Auto-accept").tag("auto_accept_edits")
                        Text("Auto").tag("auto")
                        Text("Full access").tag("full_access")
                    }
                    .labelsHidden()
                    .frame(width: 112)

                    Spacer()

                    Button {
                        let msg = promptText
                        promptText = ""
                        Task { await store.sendTurn(text: msg, provider: selectedProvider, runtimeMode: selectedMode) }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(FondationPalette.terracotta)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(14)
            .background(FondationPalette.surfaceCard(scheme))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(FondationPalette.strongBorder(scheme), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .frame(maxWidth: 680)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
    }

    private var rightPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $rightSurface) {
                    ForEach(RightSurface.allCases) { s in
                        Text(s.rawValue).tag(s)
                    }
                }
                .labelsHidden()
                .frame(width: 140)
                Spacer()
                Button {
                    openWindow(id: "popout-surface", value: rightSurface.rawValue)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.plain)
                .help("Ouvrir dans une fenêtre séparée")
            }
            .frame(height: 44)
            .padding(.horizontal, 12)

            Divider()

            switch rightSurface {
            case .diff:
                DiffInspectorView(files: store.currentDiffs) { comment in
                    Task { await store.sendTurn(text: comment) }
                }
            default:
                VStack(spacing: 8) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    Text("Surface \(rightSurface.rawValue)")
                        .font(.headline)
                    Text("Connectée au daemon `fondationd` (V1/V2).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(FondationPalette.rightPanelBg(scheme))
    }

    private var commandPalette: some View {
        VStack(spacing: 12) {
            TextField("Recherche plein texte tantivy (⌘K)…", text: $searchQuery)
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
                Spacer()
                Button("Fermer") { showSearchSheet = false }
            }
        }
        .padding(16)
        .frame(width: 520, height: 360)
    }
}
