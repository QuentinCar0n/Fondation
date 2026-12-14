import AppKit
import Combine
import FondationKit
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "General", appearance = "Appearance", chat = "Chat", diffs = "Diffs & pull requests"
    case keybindings = "Keybindings", voice = "Voice", snapshots = "SnapShots"
    case providers = "Providers", tools = "Tools", threads = "Threads", browser = "Browser", devices = "Devices", scheduled = "Scheduled tasks"
    case projects = "Projects", sourceControl = "Source control & issues", worktrees = "Worktrees"
    case environments = "Environments", connect = "Fondation Connect", sharing = "Sharing & access"
    case maintenance = "Maintenance", labs = "Labs", about = "About", archive = "Archive"
    var id: String { rawValue }

    /// Icône Lucide de T3 (même tracé que la barre latérale web).
    var icon: String {
        switch self {
        case .general: "settings-2"
        case .appearance: "palette"
        case .chat: "message-square-text"
        case .diffs: "file-diff"
        case .keybindings: "keyboard"
        case .voice: "mic"
        case .snapshots: "snap-shot"
        case .providers: "bot"
        case .tools: "plug"
        case .threads: "messages-square"
        case .browser: "globe"
        case .devices: "smartphone"
        case .scheduled: "calendar-clock"
        case .projects: "panels-top-left"
        case .sourceControl: "git-branch"
        case .worktrees: "folder-tree"
        case .environments: "server"
        case .connect: "globe"
        case .sharing: "shield-check"
        case .maintenance: "wrench"
        case .labs: "flask-conical"
        case .about: "info"
        case .archive: "archive"
        }
    }

    /// Identifiant d'URL T3 (`/settings/<slug>`), aussi accepté par `FONDATION_SETTINGS_PAGE`.
    var slug: String {
        switch self {
        case .general: "general"
        case .appearance: "appearance"
        case .chat: "chat"
        case .diffs: "diffs"
        case .keybindings: "keybindings"
        case .voice: "voice"
        case .snapshots: "snap-shot"
        case .providers: "providers"
        case .tools: "tools"
        case .threads: "threads"
        case .browser: "browser"
        case .devices: "devices"
        case .scheduled: "scheduled-tasks"
        case .projects: "projects"
        case .sourceControl: "source-control"
        case .worktrees: "worktrees"
        case .environments: "connections"
        case .connect: "connect"
        case .sharing: "access"
        case .maintenance: "maintenance"
        case .labs: "labs"
        case .about: "about"
        case .archive: "archived"
        }
    }

    /// Clés `pref.*` propres à la page : T3 n'affiche "Restore device defaults" que si l'une d'elles est modifiée.
    var deviceKeys: [String] {
        switch self {
        case .general: [Pref.threadNotifications, Pref.inAppNotifications, Pref.navPRs, Pref.navIssues, Pref.navUsage, Pref.boringSidebar, Pref.projectOrder, Pref.workingSection, Pref.confirmUnpin, Pref.confirmArchive, Pref.confirmDelete, Pref.confirmTerminalClose, QuitShortcutPref.key, Pref.language, Pref.timeFormat]
        case .appearance: ["pref.appearance."]
        case .chat: ["pref.chat."]
        case .diffs: ["pref.diff.", "pref.pr."]
        case .keybindings: [Pref.keybindings]
        case .voice: ["pref.voice."]
        case .snapshots: ["pref.snapshots."]
        case .providers: [Pref.providerHealthInterval, Pref.compactIdleThreads]
        case .threads: ["pref.threads."]
        case .browser: ["pref.browser."]
        case .devices: ["pref.devices."]
        case .sourceControl: ["pref.sc."]
        case .worktrees: ["pref.wt."]
        case .sharing: ["pref.sharing."]
        case .maintenance: [Pref.providerUpdateChecks, Pref.continueAfterRestart, Pref.backgroundProfile, Pref.deleteBrowserArtifactsDays, Pref.deleteLogsDays]
        case .labs: ["pref.labs."]
        default: []
        }
    }

    var hasDeviceOverrides: Bool {
        let stored = UserDefaults.standard.dictionaryRepresentation().keys
        return deviceKeys.contains { k in k.hasSuffix(".") ? stored.contains { $0.hasPrefix(k) } : stored.contains(k) }
    }

    static func from(slug: String) -> SettingsPage? {
        let k = slug.lowercased()
        return allCases.first { $0.slug == k || String(describing: $0).lowercased() == k || $0.rawValue.lowercased() == k }
    }

    /// Libellés des réglages de chaque page, pour la recherche de la barre latérale.
    var keywords: [String] {
        switch self {
        case .general: ["Notifications", "Thread notifications", "In-app notifications", "Navigation entries", "Project grouping", "Boring sidebar", "Project order", "Working section", "Unpin confirmation", "Archive confirmation", "Delete confirmation", "Terminal close confirmation", "Quit shortcut", "Language", "Time format"]
        case .appearance: ["Color scheme", "Themes", "Contrast", "Glass opacity", "Chat width", "HTML preview width", "Thread details", "Sidebar thread rows", "Effort display", "Render math", "Interface font", "Monospace font", "Word wrap", "Translucent sidebar"]
        case .chat: ["Rich text composer", "Send shortcut", "Follow-up behavior", "Subagents", "Side chats", "Tool calls in chat", "Screen reader"]
        case .diffs: ["Diff layout", "Hide whitespace changes", "Default diff file state", "Diff colors", "Pull requests"]
        case .keybindings: ["Shortcuts", "Keyboard", "keybindings.json"]
        case .voice: ["Microphone", "Test microphone", "Dictation shortcut", "Transcribe with", "Silence filtering", "Remove filler words", "Dictionary", "Clean up transcripts", "Read aloud", "Speech provider"]
        case .snapshots: ["Capture a window"]
        case .tools: ["MCP servers", "Add server", "Found in your agents", "Show servers from"]
        case .providers: ["Update all", "Add provider", "Binary path", "Launch arguments", "CODEX_HOME", "Models", "Sign in", "Install", "Usage providers", "Text generators", "Provider health check interval", "Compact idle threads"]
        case .threads: ["Add project starts in", "Clone into host folders", "Model", "Fallback model", "Permissions", "Workspace", "Snooze options", "Resume after usage limits", "Auto-settle", "Stream reasoning", "Automatic checkpoints"]
        case .browser: ["Agent browser access", "Browser profiles", "Open links in", "Floating preview", "Search engine", "Recording frame rate", "Key presses", "Mouse presses"]
        case .devices: ["Use devices", "Agents can use devices", "Device sources", "Local simulators"]
        case .scheduled: ["New task", "Run now"]
        case .projects: ["Import projects", "Actions", "Add action", "Default branch", "Setup script"]
        case .sourceControl: ["Automatically pull", "Remove agent credits", "Default merge method", "Git", "Jujutsu", "GitHub", "GitLab", "Bitbucket", "Azure DevOps", "Linear", "Jira", "Review guides"]
        case .worktrees: ["Worktree location", "Start from remote", "Branch naming", "Branch prefix", "Delete merged worktrees", "Delete inactive worktrees"]
        case .environments: ["Map", "List", "Add environment", "Machines"]
        case .connect: ["Fondation Connect", "Enable Fondation Connect", "Sign in", "Relay online", "Require approval for new Fondation Connect devices", "Fondation Connect devices", "Approve", "Revoke", "Machines waiting to join", "Add machine", "Registered servers", "Deregister", "Passkey", "GitHub", "Apple"]
        case .sharing: ["Network access", "MCP URL", "Preview tunnel", "Authorized clients", "Create link", "Pairing", "QR"]
        case .maintenance: ["Provider update checks", "Continue threads after restarts", "Background activity", "Keep awake", "Delete old browser artifacts", "Delete old rotated logs", "Diagnostics"]
        case .labs: ["Boring sidebar", "Guest links", "Linked environments", "Workflows", "Suggest next prompt", "MCP gateway", "Simlock", "Fast worktree checkout", "Agent feedback"]
        case .about: ["Version", "Mobile app", "Welcome page", "Privacy policy", "Open source licenses"]
        case .archive: ["Archived threads", "Restore"]
        }
    }

    static let groups: [(String?, [SettingsPage])] = [
        (nil, [.general, .appearance, .chat, .diffs, .keybindings, .voice, .snapshots]),
        ("Agents", [.providers, .tools, .threads, .browser, .devices, .scheduled]),
        ("Code", [.projects, .sourceControl, .worktrees]),
        ("Connections", [.environments, .connect, .sharing]),
        (nil, [.maintenance, .labs, .about, .archive]),
    ]
}

struct T3SettingsView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    var onClose: () -> Void = {}

    @State private var page: SettingsPage = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_PAGE"].flatMap(SettingsPage.from(slug:)) ?? .general
    @State private var search = ""
    @State private var scopeProject = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_PROJECT"] ?? ""
    @State private var confirmReset = false
    @State private var resetToken = UUID()
    /// Défilement du contenu [offset, hauteur du contenu, hauteur visible] pour la barre façon Chrome.
    @State private var scrollMetrics: [CGFloat] = [0, 0, 0]
    @State private var showRestore = false

    static let accent = T3.hex(0x5D63E6)
    /// Notification postée par About > Welcome page ; l'app ouvre son écran d'accueil.
    static let openWelcomeNotification = Notification.Name("fondation.settings.openWelcome")

    var body: some View {
        HStack(spacing: 0) {
            nav.frame(width: 239)
                .background(SettingsColors.navBg(scheme))
            Rectangle().fill(SettingsColors.navBorder(scheme)).frame(width: 1)
            VStack(spacing: 0) {
                header
                Rectangle().fill(SettingsColors.headerDivider(scheme)).frame(height: 1)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) { content }
                        .id(resetToken)
                        .frame(maxWidth: 848, alignment: .leading)
                        .padding(.top, 24)
                        .padding(.bottom, 24)
                        .padding(.horizontal, 24)
                        .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.never)
                // Proof captures: FONDATION_SETTINGS_SCROLL=bottom opens the page scrolled to its end.
                .defaultScrollAnchor(ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SCROLL"] == "bottom" ? .bottom : .top)
                .onScrollGeometryChange(for: [CGFloat].self) { g in
                    [g.contentOffset.y, g.contentSize.height, g.containerSize.height]
                } action: { _, v in scrollMetrics = v }
                .overlay(alignment: .topTrailing) { scrollThumb }
            }
            .background(T3.canvas(scheme))
        }
        .padding(1)
        .background(T3.canvas(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .sBorder(SettingsColors.panelBorder(scheme), radius: 12)
        .confirmationDialog("Restore device defaults?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Restore device defaults", role: .destructive) { resetDefaults(includeServer: false) }
            Button("Restore device and server defaults", role: .destructive) { resetDefaults(includeServer: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Resets every preference saved on this device: notifications, sidebar and navigation entries, confirmations, appearance, chat, diffs, keybindings, voice, browser and Labs. Server defaults also reset theme, permissions, checkpoints, reasoning, keep awake and network access for every device.")
        }
        .task {
            await store.refreshSettings()
            await store.refreshProviders()
            await store.refreshAdminData()
            await store.refreshSettledThreads()
        }
    }

    /// Barre de défilement classique de Chrome (pouce carré 6 px, toujours visible) comme sur T3 web.
    @ViewBuilder private var scrollThumb: some View {
        let off = scrollMetrics[0], content = scrollMetrics[1], visible = scrollMetrics[2]
        if content > visible + 1, visible > 0 {
            let len = max(20, (visible * visible / content).rounded())
            let y = ((visible - len) * min(1, max(0, off / (content - visible)))).rounded()
            Rectangle().fill(scheme == .dark ? T3.hex(0x5C5C5C) : T3.hex(0xC1C1C1))
                .frame(width: 6, height: len)
                .padding(.top, y)
                .allowsHitTesting(false)
        }
    }

    // ── En-tête : fil d'Ariane + Restore + fermer ──

    private var header: some View {
        HStack(spacing: 0) {
            HStack(spacing: 11.5) {
                Text("Settings").foregroundStyle(SettingsColors.muted(scheme))
                Text("/").foregroundStyle(SettingsColors.muted(scheme))
                Text(page.rawValue).foregroundStyle(SettingsColors.strong(scheme))
            }
            .font(SFont.ui(14, .medium))
            Spacer()
            if showRestore {
            Button { confirmReset = true } label: {
                HStack(spacing: 4) {
                    LucideIcon(name: "rotate-ccw", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                    Text("Restore device defaults").font(SFont.ui(12, .medium))
                        .foregroundStyle(SettingsColors.muted(scheme))
                }
                .padding(.horizontal, 7)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            }
            Button(action: onClose) {
                LucideIcon(name: "x", size: 16).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .frame(height: 47)
        .onAppear { showRestore = page.hasDeviceOverrides }
        .onChange(of: page) { _, p in showRestore = p.hasDeviceOverrides }
        .onChange(of: resetToken) { _, _ in showRestore = page.hasDeviceOverrides }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
            let v = page.hasDeviceOverrides
            if v != showRestore { showRestore = v }
        }
    }

    // ── Navigation ──

    private var nav: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                LucideIcon(name: "search", size: 16).foregroundStyle(SettingsColors.muted(scheme))
                TextField("", text: $search, prompt: Text("Search").foregroundColor(SettingsColors.muted(scheme)))
                    .textFieldStyle(.plain)
                    .foregroundStyle(SettingsColors.strong(scheme))
                    .onSubmit { if let first = visiblePages.first { page = first } }
                    .accessibilityLabel("Search settings")
                Text("/").font(.system(size: 12, weight: .medium)).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 20, height: 20)
                    .background(SettingsColors.kbd(scheme)).clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .font(SFont.ui(14, .medium))
            .padding(.horizontal, 8)
            .frame(height: 32)
            .padding(.horizontal, 8)
            .padding(.top, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(SettingsPage.groups.enumerated()), id: \.offset) { gi, group in
                        let pages = group.1.filter { visiblePages.contains($0) }
                        if !pages.isEmpty {
                            if gi > 0 { Spacer().frame(height: 16) }
                            if let title = group.0 {
                                Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.navMuted(scheme))
                                    .padding(.horizontal, 8).frame(height: 16).padding(.bottom, 4)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(pages) { p in navItem(p) }
                            }
                        }
                    }
                    if visiblePages.isEmpty {
                        Text("No settings match").font(.system(size: 13)).foregroundStyle(SettingsColors.muted(scheme)).padding(8)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.never)
        }
    }

    private func navItem(_ p: SettingsPage) -> some View {
        let sel = page == p
        return Button { page = p } label: {
            HStack(spacing: 8) {
                LucideIcon(name: p.icon, size: 16)
                    .foregroundStyle(sel ? SettingsColors.strong(scheme) : SettingsColors.navIcon(scheme))
                Text(p.rawValue).font(SFont.ui(14, .medium))
                    .foregroundStyle(sel ? SettingsColors.strong(scheme) : SettingsColors.navMuted(scheme))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(sel ? SettingsColors.navSelected(scheme) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Recherche : nom de page ou libellé d'un réglage de la page.
    private var visiblePages: [SettingsPage] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return SettingsPage.allCases }
        return SettingsPage.allCases.filter { p in
            p.rawValue.localizedCaseInsensitiveContains(q) || p.keywords.contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    // ── Pages ──

    @ViewBuilder
    private var content: some View {
        switch page {
        case .general: GeneralSettingsPage()
        case .appearance: AppearanceSettingsPage(store: store)
        case .chat: ChatSettingsPage()
        case .diffs: DiffsSettingsPage()
        case .keybindings: KeybindingsSettingsPage(store: store, scopeProject: $scopeProject)
        case .voice: VoiceSettingsPage(store: store, scopeProject: $scopeProject)
        case .snapshots: SnapshotsSettingsPage()
        case .providers: ProvidersSettingsPage(store: store, scopeProject: $scopeProject)
        case .tools: ToolsSettingsPage(store: store, scopeProject: $scopeProject)
        case .threads: ThreadsSettingsPage(store: store, scopeProject: $scopeProject)
        case .browser: BrowserSettingsPage(store: store, scopeProject: $scopeProject)
        case .devices: DevicesSettingsPage(store: store, scopeProject: $scopeProject)
        case .scheduled: ScheduledSettingsPage(store: store, scopeProject: $scopeProject)
        case .projects: ProjectsSettingsPage(store: store, scopeProject: $scopeProject)
        case .sourceControl: SourceControlSettingsPage(store: store, scopeProject: $scopeProject)
        case .worktrees: WorktreesSettingsPage(store: store, scopeProject: $scopeProject)
        case .environments: EnvironmentsSettingsPage(store: store)
        case .connect: AccountConnectSettingsPage(store: store)
        case .sharing: SharingSettingsPage(store: store)
        case .maintenance: MaintenanceSettingsPage(store: store, scopeProject: $scopeProject)
        case .labs: LabsSettingsPage(store: store, scopeProject: $scopeProject)
        case .about:
            AboutSettingsPage(store: store) {
                NotificationCenter.default.post(name: Self.openWelcomeNotification, object: nil)
                onClose()
            }
        case .archive: ArchiveSettingsPage(store: store, scopeProject: $scopeProject)
        }
    }

    /// Réinitialise toutes les préférences `pref.*` (nav comprise), les raccourcis (fichier + serveur)
    /// et, sur demande, les réglages serveur.
    private func resetDefaults(includeServer: Bool) {
        Pref.resetAllDeviceDefaults()
        try? FileManager.default.removeItem(at: KeybindingCatalog.fileURL)
        scopeProject = ""
        resetToken = UUID()
        Task {
            await store.deleteKV("keybindings")
            if includeServer, let data = Self.defaultServerSettingsJSON.data(using: .utf8),
               let defaults = try? JSONDecoder().decode(ServerSettings.self, from: data) {
                await store.saveSettings(defaults)
            }
        }
    }

    /// Miroir de `ServerSettings::default()` côté Rust.
    private static let defaultServerSettingsJSON = """
    {"keep_awake_while_working":true,"stream_reasoning":true,"auto_capture_checkpoints":true,
     "require_device_approval":false,"worktree_cleanup_after_days":14,"preferred_editor":"cursor",
     "max_runtime_mode_ceiling":null,"theme":"system","translucent_sidebar":true,
     "default_provider_instance_id":"claude-default","default_runtime_mode":"auto",
     "enable_quic_transport":true,"quic_port":7434}
    """
}

/// Interrupteur T3 : 30×18, marge 2, pastille 14 (bleu + pastille noire si actif, gris sinon).
struct T3SwitchStyle: ToggleStyle {
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        ZStack(alignment: on ? .trailing : .leading) {
            Capsule().fill(on ? SettingsColors.switchOn : SettingsColors.switchOff(scheme))
            Circle().fill(on ? Color.black : SettingsColors.switchThumbOff(scheme)).frame(width: 14, height: 14).padding(2)
        }
        .frame(width: 30, height: 18)
        .contentShape(Capsule())
        .onTapGesture { withAnimation(.easeOut(duration: 0.12)) { configuration.isOn.toggle() } }
    }
}
