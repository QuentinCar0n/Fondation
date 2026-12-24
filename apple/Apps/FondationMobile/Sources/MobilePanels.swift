import FondationKit
import SwiftUI
import UIKit

// MARK: - Sidebar (tiroir "Threads" sur téléphone, colonne fixe sur iPad)

struct MobileSidebar: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var searchQuery: String
    @Binding var showSettled: Bool
    let isDrawer: Bool
    let onToggle: () -> Void
    let onOpen: (ThreadSummary) -> Void
    let onNewThread: (String?) -> Void
    let onPage: (MobilePage) -> Void
    @State private var scope = "all"
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                MobileIconButton(icon: .sidebarLeft, label: "Toggle main sidebar", active: isDrawer, action: onToggle)
                if !isDrawer {
                    Text("Fondation")
                        .textFont(14, weight: .semibold)
                        .foregroundStyle(FStyle.textStrong(scheme))
                        .accessibilityLabel("Fondation home")
                        .onTapGesture { onNewThread(nil) }
                }
                Spacer()
            }
            .padding(.leading, 8)
            .frame(minHeight: 52)

            searchRow
                .padding(.horizontal, 8)
                .padding(.top, 8)

            // L'étagère Settled reste collée au bas de la liste (au-dessus du pied).
            GeometryReader { geo in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        listContent
                    }
                    .padding(.top, 8)
                    .frame(minHeight: geo.size.height, alignment: .top)
                }
                .scrollIndicators(.never)
            }

            footer
        }
        .background(FStyle.sidebarOpaque(scheme))
        .task {
            if store.settledThreads.isEmpty { await store.refreshSettledThreads() }
        }
    }

    private var searchRow: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                FIcon(name: .search, size: 16, color: FStyle.fgMuted(scheme))
                TextField("Search", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .textFont(14)
                    .foregroundStyle(FStyle.fg(scheme))
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .accessibilityLabel("Search chats")
                    .onChange(of: searchQuery) { _, q in Task { await store.search(q) } }
                if !searchQuery.isEmpty {
                    Button { searchQuery = "" } label: {
                        FIcon(name: .x, size: 14, color: FStyle.fgMuted(scheme)).frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear chat search")
                }
            }
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                Picker("Projects", selection: $scope) {
                    Text("All projects").tag("all")
                    ForEach(store.userProjects) { p in Text(p.name).tag(p.id) }
                }
            } label: {
                FIcon(name: .folder, size: 16, color: scope == "all" ? FStyle.fgMuted(scheme) : FStyle.fg(scheme))
                    .frame(width: 28, height: 28)
            }
            .accessibilityLabel("Projects")
            Button { onNewThread(scope == "all" ? nil : scope) } label: {
                FIcon(name: .newThread, size: 16, color: FStyle.fgMuted(scheme)).frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New chat")
        }
        .frame(minHeight: 32)
    }

    private var visibleThreads: [ThreadSummary] {
        (store.shell?.activeThreads ?? []).filter { t in
            t.isSideChat != true && (scope == "all" || t.projectId == scope)
        }
    }

    @ViewBuilder
    private var listContent: some View {
        if store.shell == nil {
            Text(store.isConnected ? "No projects" : "Connecting to fondationd…")
                .textFont(FStyle.small).foregroundStyle(FStyle.textMuted(scheme)).padding(17)
        } else if !searchQuery.isEmpty {
            let q = searchQuery.lowercased()
            let hits = visibleThreads.filter { $0.title.lowercased().contains(q) }
            ForEach(hits) { threadRow($0) }
            let messageHits = store.searchResults.filter { h in !hits.contains { $0.id == h.threadId } }
            if !messageHits.isEmpty {
                Text("In messages").textFont(12, weight: .medium).foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.horizontal, 18).frame(minHeight: 26)
                ForEach(messageHits.prefix(12)) { h in
                    if let t = visibleThreads.first(where: { $0.id == h.threadId }) {
                        Button { onOpen(t) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(h.threadTitle).textFont(13, weight: .medium).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(1)
                                SearchMatchExcerpt(hit: h, query: searchQuery, size: 12, lineLimit: 2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 8)
                    }
                }
            }
            if hits.isEmpty && messageHits.isEmpty {
                Text("No matching chats").textFont(FStyle.small).foregroundStyle(FStyle.textMuted(scheme)).padding(17)
            }
        } else {
            let pinned = visibleThreads.filter { $0.pinned == true }
            let active = visibleThreads.filter { $0.pinned != true }
            if pinned.isEmpty && active.isEmpty {
                Text(scope == "all" ? "No chats yet" : "No chats in this project")
                    .textFont(12).foregroundStyle(FStyle.textMuted(scheme))
                    .frame(maxWidth: .infinity).frame(minHeight: 64)
                if scope != "all" {
                    Button("Show all projects") { scope = "all" }.buttonStyle(.plain)
                        .textFont(12, weight: .medium).foregroundStyle(FStyle.fg(scheme)).frame(maxWidth: .infinity)
                }
            }
            ForEach(pinned) { threadRow($0) }
            ForEach(active) { threadRow($0) }
            Spacer(minLength: 24)
                .frame(maxHeight: .infinity)
            shelfHeader("Settled", count: Int(store.shell?.settledCount ?? UInt64(store.settledThreads.count)))
            if showSettled {
                let settled = store.settledThreads.filter { scope == "all" || $0.projectId == scope }
                if settled.isEmpty {
                    Text("No settled chats").textFont(FStyle.small).foregroundStyle(FStyle.textMuted(scheme))
                        .padding(.horizontal, 18).frame(minHeight: 30)
                }
                ForEach(settled) { threadRow($0, settled: true) }
            }
        }
    }

    private func shelfHeader(_ title: String, count: Int) -> some View {
        Button {
            showSettled.toggle()
            if showSettled { Task { await store.refreshSettledThreads() } }
        } label: {
            HStack {
                Text(title).textFont(FStyle.small)
                Spacer()
                Text("\(count)").textFont(FStyle.small)
                Image(systemName: showSettled ? "chevron.down" : "chevron.right").glyphFont(9.5, weight: .semibold)
            }
            .foregroundStyle(FStyle.text(scheme))
            .padding(.horizontal, 18)
            .frame(minHeight: 33)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) \(count)")
    }

    private func threadRow(_ t: ThreadSummary, settled: Bool = false) -> some View {
        let project = store.shell?.projects.first { $0.id == t.projectId }
        let selected = store.selectedThreadId == t.id
        return Button { onOpen(t) } label: {
            HStack(spacing: 10) {
                if let project { MobileProjectBadge(name: project.name, size: 16) } else { NoProjectGlyph(size: 16) }
                Text(t.title)
                    .textFont(14)
                    .foregroundStyle(settled ? FStyle.fgMuted(scheme) : FStyle.fg(scheme))
                    .lineLimit(1)
                Spacer(minLength: 6)
                MobileThreadStatus(thread: t, childWaits: WaitingChats.above(store.shell?.activeThreads ?? []).contains(t.id))
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(selected ? FStyle.selectedRow(scheme) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .accessibilityLabel("\(t.title), \(project?.name ?? "No project")")
        .contextMenu {
            Button(t.pinned == true ? "Unpin" : "Pin") { Task { await store.updateThread(threadId: t.id, pinned: !(t.pinned == true)) } }
            Button(settled ? "Un-settle chat" : "Settle chat") { Task { await store.settleThread(t.id, settled: !settled) } }
            Button("Copy chat ID") { MobileCopy.copy(t.id) }
        }
    }

    private var footer: some View {
        HStack(spacing: 4) {
            MobileIconButton(icon: .settings, label: "Settings", restColor: FStyle.hex(0x8B8B8B)) { onPage(.settings) }
            // One entry: the page shows pull requests and issues together.
            MobileIconButton(icon: .pullRequests, label: "Pull requests and issues", restColor: FStyle.hex(0x8B8B8B)) { onPage(.pullRequests) }
            MobileIconButton(icon: .usage, label: "Usage", restColor: FStyle.hex(0x8B8B8B)) { onPage(.usage) }
            Spacer()
            Circle()
                .fill(store.isConnected ? FStyle.done : FStyle.removed)
                .frame(width: 7, height: 7)
                .frame(width: 32, height: 32)
                .accessibilityLabel(store.isConnected ? "Connected" : "Offline")
        }
        .padding(.horizontal, 8)
        .frame(height: 46)
    }
}

/// Statut d'un thread dans la sidebar : Needs you (le sien ou celui d'un sous-agent, #12), Working, Done ou âge.
struct MobileThreadStatus: View {
    @Environment(\.colorScheme) private var scheme
    let thread: ThreadSummary
    var childWaits = false
    var body: some View {
        Group {
            if thread.waitsOnAnswer || childWaits {
                HStack(spacing: 4) { Image(systemName: FStatus.needsYou.symbol).glyphFont(11); Text(FStatus.needsYou.label) }
                    .foregroundStyle(FStatus.needsYouColor)
            } else if thread.runState.isWorking {
                HStack(spacing: 4) { ProgressView().controlSize(.mini).tint(FStyle.working); Text("Working") }
                    .foregroundStyle(FStyle.working)
            } else if thread.runState.kind == "completed" && Int64(Date().timeIntervalSince1970 * 1000) - thread.updatedAtMs < 120_000 {
                HStack(spacing: 4) { Image(systemName: "checkmark.circle").glyphFont(11); Text("Done") }
                    .foregroundStyle(FStyle.done)
            } else {
                Text(FStyle.relative(thread.updatedAtMs)).foregroundStyle(FStyle.textMuted(scheme))
            }
        }
        .textFont(12.5)
    }
}

// MARK: - Panneau droit ("Workspace panel")

struct MobileRightPanel: View {
    @Environment(\.colorScheme) private var scheme
    @UIModeSetting private var uiMode
    @Bindable var store: FondationStoreViewModel
    @Binding var surface: MobileSurface
    @Binding var maximized: Bool
    let detailsActive: Bool
    let terminalActive: Bool
    let onToggleDetails: () -> Void
    let onToggleTerminal: () -> Void
    let onClose: () -> Void
    let onQuote: (String) -> Void
    /// [ios-screens] Volet inspecteur ancré de la vue partagée iPad : bouton "Close inspector" (AppBar.tsx:304).
    var docked = false
    /// iPhone: the surface's actions (search, refresh) live in the one header line.
    @State private var headerActions = MobilePanelHeaderActions()
    private var phone: Bool { UIDevice.current.userInterfaceIdiom != .pad }

    var body: some View {
        VStack(spacing: 0) {
            if phone {
                MobilePanelHeaderBar(surface: $surface, host: headerActions, onClose: onClose)
            } else {
                padHeader
            }
            surfaceContent
                .environment(\.mobilePanelHeader, phone ? headerActions : nil)
        }
        .task(id: store.selectedThreadId) {
            if let tid = store.selectedThreadId { await store.refreshDiff(threadId: tid) }
            if let pid = store.activeProject?.id { await store.refreshProjectContext(projectId: pid) }
        }
    }

    /// iPad: chip, +, and the panel buttons.
    private var padHeader: some View {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    FIcon(name: surface.icon, size: 13, color: FStyle.fg(scheme))
                    Text(surface.displayTitle).textFont(13, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                }
                .padding(.horizontal, 6)
                .frame(minHeight: 24)
                .background(FStyle.pill(scheme))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityLabel(surface.displayTitle)
                .accessibilityAddTraits(.isSelected)
                Menu {
                    // Picker inline : coche sur la surface ouverte, icône lucide de chaque surface (comme la pastille).
                    Picker("Panel surface", selection: Binding(get: { surface }, set: { s in withAnimation(MobileMotion.fade) { surface = s } })) { // [motion]
                        // Simple mode: Changes, Files, Terminal, Preview. Advanced adds the other surfaces (PLAN 2.4).
                        ForEach(MobileSurface.ordered(advanced: uiMode == .advanced)) { s in
                            Label { Text(s.displayTitle) } icon: { s.menuImage }.tag(s)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    FIcon(name: .plus, size: 16, color: FStyle.fgMuted(scheme)).frame(width: 28, height: 28)
                }
                .accessibilityLabel("Add panel surface")
                Spacer(minLength: 4)
                if UIDevice.current.userInterfaceIdiom == .pad {
                    MobileIconButton(icon: .maximize, label: maximized ? "Restore panel" : "Maximize panel", active: maximized) { maximized.toggle() }
                    MobileIconButton(icon: .panelList, label: "Toggle chat details panel", active: detailsActive, action: onToggleDetails)
                    MobileIconButton(icon: .panelBottom, label: "Toggle terminal drawer", active: terminalActive, action: onToggleTerminal)
                    MobileIconButton(icon: .panelRight, label: docked ? "Close inspector" : "Toggle right panel", active: true, action: onClose)
                } else {
                    // Téléphone : panneau plein écran, un seul bouton Fermer bien visible.
                    // Liquid Glass (iOS 26) : bouton rond en verre, comme les boutons de barre système.
                    FilesGlassIconButton(systemImage: "xmark", label: "Close panel", action: onClose)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 13)
            .frame(height: 52)
    }

    private var surfaceContent: some View {
            // Isoler la largeur : une surface plus large que le tiroir ne doit pas élargir l'en-tête.
            GeometryReader { g in
            Group {
                switch surface {
                case .diff:
                    DiffInspectorView(store: store) { store.sendThroughOutbox($0) } // kept until the Mac has it (#16)
                case .files:
                    // [ios-misc] Variante iOS ThreadFilesRouteScreen (le Mac garde FilesExplorerView).
                    MobileThreadFilesScreen(store: store, onQuote: onQuote, onReturnToChat: onClose)
                case .terminal:
                    LiveTerminalView(store: store, onAddToChat: onQuote)
                case .pr:
                    PullRequestsSurfaceView(store: store) { _ in }
                case .browser:
                    BrowserPreviewView()
                case .devices:
                    MobileDevicesSurface(store: store)
                case .sideChat:
                    SideChatView(store: store, onClose: onClose, onAddToChat: onQuote)
                }
            }
            .id(surface).transition(.opacity) // [motion] fondu entre surfaces (Browser, Devices, ...)
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
            .clipped()
            }
    }
}

// MARK: - Popover "Thread details" (environnement, éditeur, scripts)

struct MobileThreadDetails: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            detailRow(icon: .laptop, text: store.shell?.environment.name ?? store.shell?.environment.hostname ?? "This device", muted: true, trailing: .folder)
                .accessibilityLabel("Run context: \(store.shell?.environment.name ?? "")")
            Button {
                if let pid = store.activeProject?.id { Task { await store.openInEditor(projectId: pid) } }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right").glyphFont(12).foregroundStyle(FStyle.hex(0x3B9DED))
                        .frame(width: 16)
                    Text("Open in VS Code").textFont(14).foregroundStyle(FStyle.fg(scheme))
                    Spacer()
                    FIcon(name: .chevronDown, size: 14, color: FStyle.fgMuted(scheme))
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open in VS Code")
            detailRow(icon: .plus, text: "Add project script", muted: false, trailing: nil)
                .accessibilityLabel("Add project script")
        }
        .padding(8)
        .background(FStyle.cardBg(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FStyle.hairline(scheme), lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 16, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chat details")
    }

    private func detailRow(icon: FIconName, text: String, muted: Bool, trailing: FIconName?) -> some View {
        HStack(spacing: 10) {
            FIcon(name: icon, size: 16, color: FStyle.fgMuted(scheme))
            Text(text).textFont(14).foregroundStyle(muted ? FStyle.fgMuted(scheme) : FStyle.fg(scheme)).lineLimit(1)
            Spacer()
            if let trailing { FIcon(name: trailing, size: 16, color: FStyle.fgMuted(scheme)) }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 32)
    }
}

// MARK: - Pages (Pull requests, Issues, Usage) et réglages

struct MobilePageSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: FondationStoreViewModel
    let page: MobilePage
    var inTab = false
    let onStartThreadFromIssue: (IssueSummary) -> Void
    @State private var usage: UsageReport?
    @State private var usageError: String?

    var body: some View {
        NavigationStack {
            Group {
                switch page {
                case .pullRequests, .issues:
                    PullRequestsSurfaceView(store: store, onStartThreadFromIssue: onStartThreadFromIssue)
                case .usage:
                    usageView
                case .settings:
                    EmptyView()
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !inTab { ToolbarItem(placement: .cancellationAction) { Button("Back") { dismiss() } } }
            }
            .background(FStyle.canvas(scheme))
        }
        .mobileColorScheme()
        .task {
            if let pid = store.activeProject?.id ?? store.shell?.projects.first?.id {
                await store.refreshPullRequestsAndIssues(projectId: pid)
            }
        }
    }

    private var title: String {
        switch page {
        case .pullRequests: return "Pull requests"
        case .issues: return "Issues"
        case .usage: return "Usage"
        case .settings: return "Settings"
        }
    }

    private var usageView: some View {
        FGroupedList {
            if let u = usage {
                Section("Last 30 days") {
                    LabeledContent("Chats", value: "\(u.totals.threads)")
                    LabeledContent("Messages", value: "\(u.totals.messages)")
                    LabeledContent("Input tokens", value: "\(u.totals.inputTokens)")
                    LabeledContent("Output tokens", value: "\(u.totals.outputTokens)")
                    LabeledContent("Cost", value: String(format: "$%.2f", u.totals.costUsd))
                }
                if !u.byModel.isEmpty {
                    Section("By model") {
                        ForEach(u.byModel) { m in LabeledContent(m.model, value: "\(m.inputTokens + m.outputTokens)") }
                    }
                }
            } else if let e = usageError {
                Text(e).foregroundStyle(FStyle.fgMuted(scheme))
            } else {
                ProgressView()
            }
        }
        .task {
            do { usage = try await store.fetchUsage() } catch { usageError = FondationErrorText.describe(error) }
        }
    }
}

/// Réglages iOS : appairage (QR, adresse du serveur) et état de la connexion.
struct MobileSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: FondationStoreViewModel
    var inTab = false
    /// Poussé dans une pile existante (Settings > Environments) : pas de NavigationStack propre.
    var embedded = false
    @State private var hostInput = ""
    @State private var showQRScanner = false

    var body: some View {
        if embedded { form } else { NavigationStack { form }.mobileColorScheme() }
    }

    private var form: some View {
            FGroupedList {
                Section("Computers") {
                    Button { showQRScanner = true } label: {
                        Label("Scan pairing QR code", systemImage: "qrcode.viewfinder")
                    }
                    TextField("http://mac-studio.local:7433", text: $hostInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Connect") {
                        if let url = URL(string: hostInput) { store.reconnect(to: url) }
                    }
                }
                Section("Status") {
                    LabeledContent("Server", value: store.isRealtimeStreaming ? "Live" : (store.isConnected ? "Connected" : "Offline"))
                    if let env = store.shell?.environment {
                        LabeledContent("Host", value: env.hostname)
                        LabeledContent("Version", value: env.daemonVersion)
                        if let ts = env.tailscaleIp { LabeledContent("Tailscale", value: ts) }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if !inTab { ToolbarItem(placement: .cancellationAction) { Button("Back") { dismiss() } } } }
            .onAppear { hostInput = store.baseURL.absoluteString }
            .sheet(isPresented: $showQRScanner) {
                QRScannerSheet { uri in _ = store.applyPairingURI(uri) }
            }
    }
}

extension MobileSurface {
    @MainActor private static var menuImages: [MobileSurface: Image] = [:]

    /// Icône lucide de la surface figée en image modèle : un `Menu` iOS n'affiche que des `Image`.
    @MainActor var menuImage: Image {
        if let i = Self.menuImages[self] { return i }
        let renderer = ImageRenderer(content: FIcon(name: icon, size: 20, color: .black).frame(width: 22, height: 22))
        renderer.scale = 3
        let img = renderer.uiImage.map { Image(uiImage: $0.withRenderingMode(.alwaysTemplate)) } ?? Image(systemName: "square")
        Self.menuImages[self] = img
        return img
    }
}

// MARK: - Simple mode (docs/ui-simplification/PLAN.md, 2.4)

extension MobileSurface {
    /// Hidden from the surface menu in simple mode: Pull request, Devices, Side chat.
    var isAdvanced: Bool {
        switch self {
        case .diff, .files, .terminal, .browser: return false
        case .pr, .devices, .sideChat: return true
        }
    }

    /// Name shown to the user, the same as on the Mac: Diff is "Changes", Browser is "Preview".
    var displayTitle: String {
        switch self {
        case .diff: return "Changes"
        case .browser: return "Preview"
        default: return surfaceLabel
        }
    }

    /// Same order as the Mac panel: Changes, Files, Terminal, Preview, then the advanced surfaces.
    static let displayOrder: [MobileSurface] = [.diff, .files, .terminal, .browser, .pr, .devices, .sideChat]

    /// The surfaces the registry lists for this device, in `displayOrder` (plan task 3.4).
    @MainActor
    static func ordered(advanced: Bool, registry: ContributionRegistry = .shared,
                        catalog: ExtensionCatalog? = .shared, platform: UIPlatform? = nil) -> [MobileSurface] {
        registry.registerMobileCoreSurfaces()
        let listed = Set(registry.surfaces(platform ?? .current, catalog: catalog).map(\.id))
        return displayOrder.filter { listed.contains($0.key) && (advanced || !$0.isAdvanced) }
    }
}

// MARK: - Registry (plan 2026-12-19-extensions-phases-1-5, task 3.4)

extension MobileSurface {
    /// The core descriptor of this surface (Kit `Extensions/CoreSurfaces.swift`): id, label, icon.
    var descriptor: SurfaceDescriptor {
        switch self {
        case .diff: .mobileDiff
        case .files: .mobileFiles
        case .terminal: .mobileTerminal
        case .pr: .mobilePR
        case .browser: .mobileBrowser
        case .devices: .mobileDevices
        case .sideChat: .mobileSideChat
        }
    }
}
