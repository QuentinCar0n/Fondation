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
    case customize = "Customize", connectors = "Connectors", memory = "Memory"
    case secrets = "Secrets"
    case notifications = "Notifications"
    case bots = "Bots"
    var id: String { rawValue }

    /// Libellé de la barre latérale (carte des réglages façon ChatGPT), le titre de page reste `rawValue`.
    var navTitle: String {
        switch self {
        case .environments: "Remote control"
        case .sharing: "Security and login"
        case .maintenance: "Storage and diagnostics"
        case .archive: "Data controls"
        case .connect: "Account"
        case .tools: "MCP servers"
        default: rawValue
        }
    }

    /// Symbole SF au trait de la barre latérale. Que des tracés au trait de même densité :
    /// pas de glyphe plein ou dense (camera.viewfinder, waveform, pointes pleines de branch).
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .chat: "bubble.left.and.text.bubble.right"
        case .diffs: "plusminus.circle"
        case .keybindings: "keyboard"
        case .voice: "mic"
        case .snapshots: "camera"
        case .bots: "desktopcomputer"
        case .providers: "sparkles"
        case .tools: "puzzlepiece.extension"
        case .threads: "text.bubble"
        case .browser: "globe"
        case .devices: "iphone"
        case .scheduled: "clock"
        case .projects: "folder"
        case .sourceControl: "arrow.branch"
        case .worktrees: "square.on.square"
        case .environments: "dot.radiowaves.left.and.right"
        case .connect: "person.crop.circle"
        case .sharing: "lock"
        case .maintenance: "internaldrive"
        case .labs: "flask"
        case .about: "info.circle"
        case .archive: "tablecells"
        case .customize: "slider.horizontal.3"
        case .connectors: "link"
        case .memory: "externaldrive.badge.icloud"
        case .secrets: "key"
        case .notifications: "bell"
        }
    }

    /// Pages ouvertes depuis la carte « Customize Fondation ».
    var isCustomize: Bool { [.customize, .providers, .tools, .connectors, .memory].contains(self) }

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
        case .bots: "monitor"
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
        case .customize: "settings-2"
        case .connectors: "link"
        case .memory: "brain"
        case .secrets: "key-round"
        case .notifications: "bell"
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
        case .bots: "bots"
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
        case .customize: "customize"
        case .connectors: "connectors"
        case .memory: "memory"
        case .secrets: "secrets"
        case .notifications: "notifications"
        }
    }

    /// Clés `pref.*` propres à la page : T3 n'affiche "Restore device defaults" que si l'une d'elles est modifiée.
    var deviceKeys: [String] {
        switch self {
        case .general: [Pref.navPRs, Pref.navIssues, Pref.navUsage, Pref.boringSidebar, Pref.projectOrder, Pref.workingSection, Pref.confirmUnpin, Pref.confirmArchive, Pref.confirmDelete, Pref.confirmTerminalClose, QuitShortcutPref.key, Pref.language, Pref.timeFormat]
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
        case .maintenance: [Pref.providerUpdateChecks, Pref.continueAfterRestart, Pref.backgroundProfile, BackgroundActivity.policyKey, BackgroundActivity.activeIntervalKey, BackgroundActivity.idleIntervalKey, Pref.deleteBrowserArtifactsDays, Pref.deleteLogsDays]
        case .labs: ["pref.labs."]
        case .notifications: [Pref.threadNotifications, Pref.inAppNotifications, "pref.notify."]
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
        case .general: ["Navigation entries", "Project grouping", "Boring sidebar", "Project order", "Working section", "Unpin confirmation", "Archive confirmation", "Delete confirmation", "Terminal close confirmation", "Quit shortcut", "Language", "Time format"]
        case .appearance: ["Color scheme", "Themes", "Contrast", "Glass opacity", "Chat width", "HTML preview width", "Thread details", "Sidebar thread rows", "Effort display", "Render math", "Interface font", "Monospace font", "Word wrap", "Translucent sidebar"]
        case .chat: ["Rich text composer", "Send shortcut", "Follow-up behavior", "Subagents", "Side chats", "Tool calls in chat", "Screen reader"]
        case .diffs: ["Diff layout", "Hide whitespace changes", "Default diff file state", "Diff colors", "Pull requests"]
        case .keybindings: ["Shortcuts", "Keyboard", "keybindings.json"]
        case .voice: ["Microphone", "Test microphone", "Dictation shortcut", "Transcribe with", "Silence filtering", "Remove filler words", "Dictionary", "Clean up transcripts", "Read aloud", "Speech provider"]
        case .snapshots: ["Capture a window"]
        case .bots: ["New bot", "Computer helper", "Permissions", "Stop shortcut", "Stop all bots", "Never captured", "Journal retention"]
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
        case .archive: ["Archived threads", "Restore", "Data controls"]
        case .customize: ["Customize Fondation", "Providers", "MCP servers", "Skills", "Connectors", "Personality", "Memory"]
        case .connectors: ["Email", "Calendar", "Contacts", "Reminders", "Passwords", "Health", "Finances", "Location"]
        case .memory: ["Conversation backup", "Back up now", "GitHub", "Repository", "Private repository", "fondation-memory", "MEMORY.md", "Use memory in new threads", "Exclude from backup"]
        case .secrets: ["Secret providers", "1Password", "Add provider", "op", "Provider variables"]
        case .notifications: ["Notifications", "System notifications", "Sound", "In-app banners", "Dock badge", "Turn finished", "Needs approval", "Errors", "Pull request and CI updates", "Machine health", "Other devices", "History"]
        }
    }

    /// Cartes de la barre latérale. Compte et Customize ont leur propre carte au-dessus ;
    /// Providers, MCP servers et Connectors s'ouvrent depuis Customize.
    static let groups: [(String?, [SettingsPage])] = [
        (nil, [.general, .notifications, .appearance, .chat, .voice, .keybindings]),
        ("Workspace", [.threads, .projects, .diffs, .sourceControl, .worktrees, .scheduled, .bots, .browser, .devices, .snapshots]),
        (nil, [.environments, .sharing, .secrets]),
        (nil, [.maintenance, .archive, .labs, .about]),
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
    /// Largeur du volet de droite, pour caler l'en-tête sur la colonne du contenu (848 max, marges 24).
    @State private var paneWidth: CGFloat = 0
    private var columnInset: CGFloat {
        guard paneWidth > 0 else { return 24 }
        return ((paneWidth - min(848, paneWidth - 48)) / 2).rounded()
    }
    /// Compte Fondation chargé (Trousseau lu hors du fil principal, voir AccountStore.loadShared).
    @State private var accountReady = AccountStore.isSharedLoaded

    static var accent: Color { T3.accent(.dark) }
    /// Notification postée par About > Welcome page ; l'app ouvre son écran d'accueil.
    static let openWelcomeNotification = Notification.Name("fondation.settings.openWelcome")

    var body: some View {
        HStack(spacing: 0) {
            nav.frame(width: 268)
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
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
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
            // T3 liste les réglages modifiés ; « New thread mode » quand le Workspace par défaut n'est plus « Current checkout ».
            let mixed = ThemeMix.changedLabels() + ((UserDefaults.standard.string(forKey: Pref.defaultWorkspace) ?? "local") != "local" ? ["New thread mode"] : [])
            Text("Resets every preference saved on this device: notifications, sidebar and navigation entries, confirmations, appearance, chat, diffs, keybindings, voice, browser and Labs. Server defaults also reset theme, permissions, checkpoints, reasoning, keep awake and network access for every device." + (mixed.isEmpty ? "" : " Changed: " + mixed.joined(separator: ", ") + "."))
        }
        .task {
            if !accountReady {
                _ = await AccountStore.loadShared()
                accountReady = true
            }
        }
        .task {
            await MacServerSettings.load(store)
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
                if page.isCustomize && page != .customize {
                    Button { page = .customize } label: { Text("Customize").foregroundStyle(SettingsColors.muted(scheme)) }
                        .buttonStyle(.plain)
                    Text("/").foregroundStyle(SettingsColors.muted(scheme))
                }
                Text(page.navTitle).foregroundStyle(SettingsColors.strong(scheme))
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
            }
        }
        // Fil d'Ariane sur la colonne de texte du contenu (titres de section, 16 pt dans la carte),
        // « Restore » terminé sur la colonne des contrôles ; le bouton fermer reste au bord du volet.
        .padding(.leading, columnInset + 16)
        .padding(.trailing, max(columnInset + 9, 44))
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .trailing) {
            Button(action: onClose) {
                LucideIcon(name: "x", size: 16).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
            .padding(.trailing, 8)
        }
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
            SettingsNavSearchField(text: $search) { if let first = visiblePages.first { page = first } }
                .padding(.horizontal, 10)
                .padding(.top, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if search.trimmingCharacters(in: .whitespaces).isEmpty {
                        if accountReady {
                            SettingsNavAccountCard(selected: page == .connect) { page = .connect }
                        } else {
                            SettingsNavAccountLoading()
                        }
                        SettingsNavCustomizeCard(selected: page.isCustomize) { page = .customize }
                    }
                    ForEach(Array(navGroups.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 6) {
                            if let title = group.0 {
                                Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.navMuted(scheme))
                                    .padding(.horizontal, 12).frame(height: 16)
                            }
                            SettingsNavCard {
                                ForEach(Array(group.1.enumerated()), id: \.element) { i, p in
                                    if i > 0 { SettingsNavSeparator() }
                                    navItem(p)
                                }
                            }
                        }
                    }
                    if visiblePages.isEmpty {
                        Text("No settings found").font(.system(size: 13)).foregroundStyle(SettingsColors.muted(scheme)).padding(8)
                    }
                    if search.isEmpty && accountReady && AccountStore.shared.isSignedIn {
                        SettingsNavLogOut()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 14)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(search.trimmingCharacters(in: .whitespaces).isEmpty ? "Settings" : "Settings search results")
            }
            .scrollIndicators(.never)
        }
    }

    /// Cartes visibles : groupes filtrés par la recherche (les pages de Customize et le compte y figurent alors aussi).
    private var navGroups: [(String?, [SettingsPage])] {
        let visible = visiblePages
        if search.trimmingCharacters(in: .whitespaces).isEmpty {
            return SettingsPage.groups
        }
        let flat = SettingsPage.allCases.filter { visible.contains($0) }
        return flat.isEmpty ? [] : [(nil, flat)]
    }

    private func navItem(_ p: SettingsPage) -> some View {
        let sel = page == p
        // Liste de sélection (HIG Sidebars) : pas de chevron de navigation par ligne, survol léger,
        // sélection nettement visible sur le fond de carte dans les deux modes.
        return Button { page = p } label: {
            SHover { hover in
                HStack(spacing: 10) {
                    Image(systemName: p.symbol).font(.system(size: SettingsNavGlyph.size(p.symbol), weight: .regular))
                        .foregroundStyle(SettingsColors.strong(scheme))
                        .frame(width: 18, height: 18)
                    Text(p.navTitle).font(SFont.ui(13.5, sel ? .semibold : .regular))
                        .foregroundStyle(SettingsColors.strong(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background(SettingsColors.strong(scheme).opacity(sel ? (scheme == .dark ? 0.1 : 0.065) : hover ? (scheme == .dark ? 0.04 : 0.03) : 0))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(p.navTitle)
        .accessibilityAddTraits(sel ? [.isButton, .isSelected] : .isButton)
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
        case .bots: BotsSettingsPage(store: store)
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
        case .connect:
            if accountReady {
                AccountConnectSettingsPage(store: store)
            } else {
                SettingsAccountLoadingPage()
            }
        case .sharing: SharingSettingsPage(store: store)
        case .maintenance: MaintenanceSettingsPage(store: store, scopeProject: $scopeProject)
        case .labs: LabsSettingsPage(store: store, scopeProject: $scopeProject)
        case .about:
            AboutSettingsPage(store: store) {
                NotificationCenter.default.post(name: Self.openWelcomeNotification, object: nil)
                onClose()
            }
        case .archive: ArchiveSettingsPage(store: store, scopeProject: $scopeProject)
        case .customize: CustomizeSettingsPage(store: store) { page = $0 }
        case .connectors: MacConnectorsPage(store: store)
        case .memory: MemorySettingsPage(store: store)
        case .secrets: SecretsSettingsPage(store: store)
        case .notifications: NotificationsSettingsPage(store: store)
        }
    }

    /// Réinitialise toutes les préférences `pref.*` (nav comprise), les raccourcis (fichier + serveur)
    /// et, sur demande, les réglages serveur.
    private func resetDefaults(includeServer: Bool) {
        Pref.resetAllDeviceDefaults()
        // Thème imposé (profil géré) ou non effacé : T3 « Couldn’t restore theme settings ».
        if [Pref.themeName, ThemeMix.lightKey, ThemeMix.darkKey].contains(where: { UserDefaults.standard.object(forKey: $0) != nil }) {
            ToastCenter.shared.show(.error, "Couldn’t restore theme settings", description: "Try again.")
        }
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
/// Arrêt ≠ désactivé : la pastille d'un interrupteur arrêté reste nette (ombre légère en clair) ;
/// désactivé = 40 % d'opacité et aucun clic.
struct T3SwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        T3SwitchBody(isOn: configuration.$isOn)
    }
}

private struct T3SwitchBody: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Binding var isOn: Bool
    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule().fill(isOn ? SettingsColors.switchOn : SettingsColors.switchOff(scheme))
            Circle().fill(isOn ? Color.black : SettingsColors.switchThumbOff(scheme))
                .shadow(color: .black.opacity(!isOn && scheme == .light ? 0.18 : 0), radius: 0.5, y: 0.5)
                .frame(width: 14, height: 14).padding(2)
        }
        .frame(width: 30, height: 18)
        .opacity(enabled ? 1 : 0.4)
        .contentShape(Capsule())
        .onTapGesture {
            guard enabled else { return }
            withAnimation(.easeOut(duration: 0.12)) { isOn.toggle() }
        }
    }
}

/// Taille des symboles de la barre latérale : 14 pt, réduite pour les glyphes larges
/// (bulles, clavier, disque) afin que tous tiennent dans la même boîte optique de 20 pt.
@MainActor enum SettingsNavGlyph {
    private static var cache: [String: CGFloat] = [:]
    static func size(_ symbol: String) -> CGFloat {
        if let s = cache[symbol] { return s }
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        let w = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)?.size.width ?? 14
        let s = w > 20 ? max(12.5, (14 * 20 / w * 2).rounded(.down) / 2) : 14
        cache[symbol] = s
        return s
    }
}
