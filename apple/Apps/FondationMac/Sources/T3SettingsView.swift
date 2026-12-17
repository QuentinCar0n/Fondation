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
        case .general: [Pref.navPRs, Pref.navIssues, Pref.boringSidebar, Pref.projectOrder, Pref.workingSection, Pref.confirmUnpin, Pref.confirmArchive, Pref.confirmDelete, Pref.confirmTerminalClose, QuitShortcutPref.key, Pref.language, Pref.timeFormat]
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
        case .devices: ["Use devices", "Agents can use devices", "Device sources", "Local simulators", "Remote desktop", "Allow remote control", "Ask on connect"]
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

    /// Pages qui posent la barre « Applying settings for » (portée projet ou machine).
    var hasScopeBar: Bool {
        [.keybindings, .voice, .providers, .tools, .threads, .browser, .devices, .scheduled, .projects,
         .sourceControl, .worktrees, .maintenance, .labs, .archive].contains(self)
    }

    /// Page de la barre latérale qui contient ce groupe de réglages.
    var destination: SettingsDestination {
        SettingsDestination.allCases.first { $0.members.contains(self) } ?? .general
    }

    /// Ancre de défilement du groupe dans sa page.
    var anchor: String { "spage:" + slug }

    /// Réglages du groupe qui contiennent la recherche.
    func matchedKeywords(_ q: String) -> [String] {
        guard !q.isEmpty else { return [] }
        return keywords.filter { $0.localizedCaseInsensitiveContains(q) && $0.caseInsensitiveCompare(navTitle) != .orderedSame }
    }
}

/// Page de la barre latérale. Chaque page regroupe un ou plusieurs groupes de réglages (`SettingsPage`),
/// posés l'un sous l'autre avec leur propre titre : les anciens identifiants (`FONDATION_SETTINGS_PAGE`,
/// palette, liens) mènent à la page qui contient le groupe, puis au groupe lui-même.
enum SettingsDestination: String, CaseIterable, Identifiable {
    case account, general, notifications, appearance, chatVoice, providersTools, threadsProjects
    case sourceControl, browserDevices, data, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .account: "Account"
        case .general: "General"
        case .notifications: "Notifications"
        case .appearance: "Appearance"
        case .chatVoice: "Chat & voice"
        case .providersTools: "Providers & tools"
        case .threadsProjects: "Threads & projects"
        case .sourceControl: "Git & pull requests"
        case .browserDevices: "Browser & devices"
        case .data: "Data & storage"
        case .about: "About"
        }
    }

    /// Symbole SF au trait.
    var symbol: String {
        switch self {
        case .account: "person.crop.circle"
        case .general: "gearshape"
        case .notifications: "bell"
        case .appearance: "paintbrush"
        case .chatVoice: "bubble.left.and.text.bubble.right"
        case .providersTools: "sparkles"
        case .threadsProjects: "folder"
        case .sourceControl: "arrow.triangle.branch"
        case .browserDevices: "globe"
        case .data: "internaldrive"
        case .about: "info.circle"
        }
    }

    /// Groupes de réglages, dans l'ordre de la page.
    var members: [SettingsPage] {
        switch self {
        case .account: [.connect, .environments, .sharing, .secrets]
        case .general: [.general, .labs, .keybindings]
        case .notifications: [.notifications]
        case .appearance: [.appearance]
        case .chatVoice: [.chat, .voice]
        case .providersTools: [.customize, .providers, .tools, .connectors, .memory]
        case .threadsProjects: [.threads, .projects, .worktrees, .scheduled, .bots]
        case .sourceControl: [.sourceControl, .diffs]
        case .browserDevices: [.browser, .devices, .snapshots]
        case .data: [.maintenance, .archive]
        case .about: [.about]
        }
    }

    /// Barre latérale : compte et app, présentation, travail des agents, données et app.
    static let groups: [[SettingsDestination]] = [
        [.account, .general, .notifications],
        [.appearance, .chatVoice],
        [.providersTools, .threadsProjects, .sourceControl, .browserDevices],
        [.data, .about],
    ]

    /// Identifiant de page : nouveau (`chat-voice`...) ou ancien (`voice`, `snap-shot`...).
    static func from(slug: String) -> (SettingsDestination, SettingsPage?)? {
        let k = slug.lowercased()
        if let d = allCases.first(where: { $0.slug == k || $0.rawValue.lowercased() == k }) { return (d, nil) }
        if let p = SettingsPage.from(slug: k) { return (p.destination, p) }
        return nil
    }

    var slug: String {
        switch self {
        case .chatVoice: "chat-voice"
        case .providersTools: "providers-tools"
        case .threadsProjects: "threads-projects"
        case .sourceControl: "git"
        case .browserDevices: "browser-devices"
        case .data: "data"
        default: rawValue
        }
    }

    var hasDeviceOverrides: Bool { members.contains { $0.hasDeviceOverrides } }

    /// Recherche : titre de la page, d'un groupe ou d'un réglage.
    func matches(_ q: String) -> Bool {
        title.localizedCaseInsensitiveContains(q) || members.contains { p in
            p.navTitle.localizedCaseInsensitiveContains(q) || p.rawValue.localizedCaseInsensitiveContains(q)
                || p.keywords.contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    /// Le groupe montre la barre de portée seulement si aucun groupe plus haut ne l'a déjà montrée.
    func hidesScopeBar(_ p: SettingsPage) -> Bool {
        guard let i = members.firstIndex(of: p) else { return false }
        return members[..<i].contains { $0.hasScopeBar }
    }
}

struct T3SettingsView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    var onClose: () -> Void = {}

    /// Page ouverte et groupe visé (`FONDATION_SETTINGS_PAGE` accepte les anciens identifiants de page).
    @State private var dest: SettingsDestination
    @State private var initialSection: SettingsPage?
    @State private var search = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SEARCH"] ?? ""
    @State private var scopeProject = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_PROJECT"] ?? ""
    @State private var confirmReset = false
    @State private var resetToken = UUID()
    /// Défilement du contenu [offset, hauteur du contenu, hauteur visible] pour la barre de défilement.
    /// Scroll position for the thin scrollbar. Kept in an observable box that only `SettingsScrollThumb`
    /// reads: as plain @State, every scrolled pixel re-ran this body and rebuilt every settings row.
    @State private var scrollMetrics = SettingsScrollMetrics()
    @State private var showRestore = false
    /// Cible de défilement : groupe de réglages puis, s'il existe, la ligne du réglage trouvé.
    @State private var scrollTarget: ScrollTarget?
    /// Compte Fondation chargé (Trousseau lu hors du fil principal, voir AccountStore.loadShared).
    @State private var accountReady = AccountStore.isSharedLoaded

    static var accent: Color { T3.accent(.dark) }
    /// Notification postée par About > Welcome page ; l'app ouvre son écran d'accueil.
    static let openWelcomeNotification = Notification.Name("fondation.settings.openWelcome")
    /// Largeur de la barre latérale et de la colonne de contenu (lignes comprises, marges internes de 16).
    static let sidebarWidth: CGFloat = 232
    static let columnWidth: CGFloat = 880
    static let maxWidth: CGFloat = 1180

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    struct ScrollTarget: Equatable {
        var section: SettingsPage?
        var row: String?
        var token = UUID()
    }

    init(store: FondationStoreViewModel, onClose: @escaping () -> Void = {}) {
        self.store = store
        self.onClose = onClose
        let resolved = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_PAGE"].flatMap(SettingsDestination.from(slug:))
        _dest = State(initialValue: resolved?.0 ?? .general)
        _initialSection = State(initialValue: resolved?.1)
    }

    private func go(_ d: SettingsDestination, section: SettingsPage? = nil, row: String? = nil) {
        dest = d
        if section != nil || row != nil { scrollTarget = ScrollTarget(section: section, row: row) }
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Rectangle().fill(SettingsColors.hairline(scheme)).frame(height: 1)
            HStack(spacing: 0) {
                nav.frame(width: Self.sidebarWidth)
                    .background(SettingsColors.sidebar(scheme))
                Rectangle().fill(SettingsColors.hairline(scheme).opacity(0.8)).frame(width: 1)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) { content }
                            .id(resetToken)
                            .environment(\.sSearchQuery, query)
                            .frame(maxWidth: Self.columnWidth, alignment: .leading)
                            .padding(.top, 18)
                            .padding(.bottom, 32)
                            .padding(.horizontal, 20)
                            .frame(maxWidth: .infinity)
                    }
                    .scrollIndicators(.never)
                    // Proof captures: FONDATION_SETTINGS_SCROLL=bottom opens the page scrolled to its end.
                    .defaultScrollAnchor(ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SCROLL"] == "bottom" ? .bottom : .top)
                    .onScrollGeometryChange(for: [CGFloat].self) { g in
                        [g.contentOffset.y, g.contentSize.height, g.containerSize.height]
                    } action: { _, v in scrollMetrics.values = v }
                    .overlay(alignment: .topTrailing) { SettingsScrollThumb(metrics: scrollMetrics, scheme: scheme) }
                    .onChange(of: scrollTarget) { _, target in
                        guard let target else { return }
                        // La page vient peut-être de changer : laisser ses lignes se poser avant de défiler.
                        // D'abord le groupe, puis la ligne du réglage quand elle porte exactement ce titre.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            withAnimation(.easeOut(duration: 0.2)) {
                                if let section = target.section, section != dest.members.first { proxy.scrollTo(section.anchor, anchor: .top) }
                                if let row = target.row { proxy.scrollTo(SettingsAnchor.id(row), anchor: .top) }
                            }
                            scrollTarget = nil
                        }
                    }
                    .onAppear {
                        if let initialSection { scrollTarget = ScrollTarget(section: initialSection); self.initialSection = nil }
                    }
                }
                .background(SettingsColors.window(scheme))
            }
        }
        .background(SettingsColors.window(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .sBorder(SettingsColors.panelBorder(scheme), radius: 12)
        // Fenêtre compacte : au-delà, la colonne de contenu flotterait au milieu d'un grand vide.
        .frame(maxWidth: Self.maxWidth)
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

    // ── Barre de titre : « Settings », Restore, fermer ──

    private var titleBar: some View {
        HStack(spacing: 8) {
            Text("Settings").font(SFont.ui(15, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if showRestore {
                SGhostButton("Restore device defaults", icon: "rotate-ccw") { confirmReset = true }
            }
            Button(action: onClose) {
                LucideIcon(name: "x", size: 16).foregroundStyle(SettingsColors.strong(scheme).opacity(0.75))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .frame(height: 46)
        .onAppear { showRestore = dest.hasDeviceOverrides }
        .onChange(of: dest) { _, d in showRestore = d.hasDeviceOverrides }
        .onChange(of: resetToken) { _, _ in showRestore = dest.hasDeviceOverrides }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
            let v = dest.hasDeviceOverrides
            if v != showRestore { showRestore = v }
        }
    }

    // ── Barre latérale : recherche, groupes, lien en pied ──

    private var nav: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsNavSearchField(text: $search) { if let first = visibleDestinations.first { go(first) } }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if query.isEmpty {
                        ForEach(Array(SettingsDestination.groups.enumerated()), id: \.offset) { i, group in
                            if i > 0 {
                                Rectangle().fill(SettingsColors.hairline(scheme)).frame(height: 1)
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                            }
                            ForEach(group) { navItem($0) }
                        }
                    } else {
                        ForEach(visibleDestinations) { d in
                            navItem(d)
                            ForEach(matches(in: d), id: \.self) { m in navMatch(m, in: d) }
                        }
                        if visibleDestinations.isEmpty {
                            Text("No settings found").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
                                .padding(.horizontal, 10).padding(.vertical, 8)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(query.isEmpty ? "Settings" : "Settings search results")
            }
            .scrollIndicators(.never)
            navFooter
        }
    }

    private func navItem(_ d: SettingsDestination) -> some View {
        let sel = dest == d
        return Button { go(d) } label: {
            SHover { hover in
                HStack(spacing: 10) {
                    Image(systemName: d.symbol).font(.system(size: SettingsNavGlyph.size(d.symbol), weight: .regular))
                        .foregroundStyle(SettingsColors.navIcon(scheme))
                        .frame(width: 18, height: 18)
                    SHighlightedText(text: d.title, query: query).font(SFont.ui(14))
                        .foregroundStyle(SettingsColors.strong(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if d == .account, accountReady, AccountStore.shared.unavailable != nil {
                        Text("Unavailable").font(SFont.ui(11.5)).foregroundStyle(SettingsColors.muted(scheme))
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 33)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(sel ? SettingsColors.navPill(scheme) : hover ? SettingsColors.navHover(scheme) : .clear))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(d.title)
        .accessibilityAddTraits(sel ? [.isButton, .isSelected] : .isButton)
    }

    /// Résultat sous sa page : un groupe (« Voice ») ou un réglage (« Microphone »).
    private struct NavMatch: Hashable {
        let label: String
        let section: SettingsPage
        let isSection: Bool
    }

    private func matches(in d: SettingsDestination) -> [NavMatch] {
        let q = query
        var out: [NavMatch] = []
        for (i, p) in d.members.enumerated() {
            if i > 0, p.navTitle.localizedCaseInsensitiveContains(q) || p.rawValue.localizedCaseInsensitiveContains(q) {
                out.append(NavMatch(label: p.navTitle, section: p, isSection: true))
            }
            for k in p.matchedKeywords(q) where !out.contains(where: { $0.label == k }) {
                out.append(NavMatch(label: k, section: p, isSection: false))
            }
        }
        return out
    }

    /// Ouvre la page et fait défiler jusqu'au groupe, puis jusqu'à la ligne du réglage.
    private func navMatch(_ m: NavMatch, in d: SettingsDestination) -> some View {
        Button {
            go(d, section: m.section, row: m.isSection ? nil : m.label)
        } label: {
            SHover { hover in
                HStack(spacing: 6) {
                    SHighlightedText(text: m.label, query: query).font(SFont.ui(12.5, m.isSection ? .medium : .regular))
                        .foregroundStyle(m.isSection ? SettingsColors.strong(scheme).opacity(0.85) : SettingsColors.muted(scheme))
                        .lineLimit(1)
                    if !m.isSection && d.members.count > 1 {
                        Text(m.section.navTitle).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme).opacity(0.7)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 38)
                .padding(.trailing, 8)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hover ? SettingsColors.navHover(scheme) : .clear))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(m.label), in \(d.title)")
    }

    /// Lien en pied de barre : ouvre keybindings.json dans l'éditeur du Mac (section Keybindings s'il n'existe pas encore).
    private var navFooter: some View {
        Button {
            let url = KeybindingCatalog.fileURL
            if !FileManager.default.fileExists(atPath: url.path) || !NSWorkspace.shared.open(url) { go(.general, section: .keybindings) }
        } label: {
            SHover { hover in
                HStack(spacing: 6) {
                    Text("Keyboard shortcuts").font(SFont.ui(12.5))
                    Spacer(minLength: 4)
                    LucideIcon(name: "arrow-up-right", size: 13)
                }
                .foregroundStyle(SettingsColors.muted(scheme).opacity(hover ? 1 : 0.85))
                .padding(.horizontal, 16)
                .frame(height: 40)
            }
        }
        .buttonStyle(.plain)
        .help("Open keybindings.json")
        .accessibilityLabel("Keyboard shortcuts, opens keybindings.json")
    }

    private var visibleDestinations: [SettingsDestination] {
        let ordered = SettingsDestination.groups.flatMap { $0 }
        guard !query.isEmpty else { return ordered }
        return ordered.filter { $0.matches(query) }
    }

    // ── Pages ──

    /// Groupes de la page, l'un sous l'autre ; chaque groupe après le premier a son titre et son ancre.
    @ViewBuilder
    private var content: some View {
        ForEach(Array(dest.members.enumerated()), id: \.element) { i, p in
            if i > 0 { sectionHeader(p) } else { Color.clear.frame(height: 0).id(p.anchor) }
            pageView(p).environment(\.sScopeBarHidden, dest.hidesScopeBar(p))
        }
    }

    /// Titre d'un groupe regroupé dans une page : filet, puis nom du groupe un cran au-dessus des sections.
    private func sectionHeader(_ p: SettingsPage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(SettingsColors.hairline(scheme)).frame(height: 1)
            Text(p.navTitle).font(SFont.ui(19, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                .padding(.top, 28)
                .padding(.bottom, 14)
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .id(p.anchor)
    }

    @ViewBuilder
    private func pageView(_ p: SettingsPage) -> some View {
        switch p {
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
        case .customize: CustomizeSettingsPage(store: store) { go($0.destination, section: $0) }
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

/// Interrupteur des réglages : 36×20, marge 2, pastille blanche 16 (piste bleue si actif, grise sinon).
/// Arrêt ≠ désactivé : la pastille d'un interrupteur arrêté reste nette (ombre légère) ;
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
            Circle().fill(isOn ? SettingsColors.switchThumbOn : SettingsColors.switchThumbOff(scheme))
                .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
                .frame(width: 16, height: 16).padding(2)
        }
        .frame(width: 36, height: 20)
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

/// Scroll position of the settings column (offset, content height, visible height).
@Observable
final class SettingsScrollMetrics {
    var values: [CGFloat] = [0, 0, 0]
}

/// Barre de défilement fine et arrondie, au bord droit du contenu. Its own view, so only it redraws
/// while scrolling.
struct SettingsScrollThumb: View {
    let metrics: SettingsScrollMetrics
    let scheme: ColorScheme

    var body: some View {
        let off = metrics.values[0], content = metrics.values[1], visible = metrics.values[2]
        if content > visible + 1, visible > 0 {
            let track = visible - 8
            let len = max(28, (track * visible / content).rounded())
            let y = 4 + ((track - len) * min(1, max(0, off / (content - visible)))).rounded()
            Capsule().fill(SettingsColors.strong(scheme).opacity(scheme == .dark ? 0.22 : 0.2))
                .frame(width: 5, height: len)
                .padding(.top, y)
                .padding(.trailing, 3)
                .allowsHitTesting(false)
        }
    }
}
