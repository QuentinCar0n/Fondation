import AppKit
import Combine
import FondationKit
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "General", appearance = "Appearance", chat = "Chat", diffs = "Diffs & pull requests"
    case keybindings = "Keybindings", voice = "Voice", snapshots = "SnapShots"
    case providers = "Providers", accounts = "Accounts", tools = "Tools", threads = "Threads", browser = "Browser", devices = "Devices", scheduled = "Scheduled tasks"
    case projects = "Projects", sourceControl = "Source control & issues", worktrees = "Worktrees"
    case environments = "Environments", connect = "Fondation Connect", sharing = "Sharing & access"
    case maintenance = "Maintenance", labs = "Labs", about = "About", archive = "Archive"
    case customize = "Customize", connectors = "Connectors", memory = "Memory"
    case secrets = "Secrets"
    case notifications = "Notifications"
    case bots = "Bots"
    case extensions = "Extensions"
    case jumpspace = "Jumpspace"
    var id: String { rawValue }

    /// Libellé de la barre latérale (carte des réglages façon ChatGPT), le titre de page reste `rawValue`.
    /// Simple mode uses the unified words (Computers, AI providers, Archived chats); advanced keeps the detailed ones.
    var navTitle: String {
        if !UIMode.isAdvanced {
            switch self {
            case .environments: return "Computers"
            case .connect: return "Account"
            case .providers: return "AI providers"
            case .threads: return "Chat defaults"
            case .sourceControl: return "GitHub"
            case .archive: return "Archived chats"
            default: break
            }
        }
        switch self {
        // One name per thing in both modes (navigation flow 2026-12-19): Computers, Archived chats.
        case .environments: return "Computers"
        case .sharing: return "Security and login"
        case .maintenance: return "Storage and diagnostics"
        case .archive: return "Archived chats"
        case .connect: return "Account"
        case .tools: return "MCP servers"
        case .threads: return "Chat defaults"
        default: return rawValue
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
        case .accounts: "person.2"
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
        case .extensions: "puzzlepiece.extension"
        case .jumpspace: "display"
        case .notifications: "bell"
        }
    }

    /// Pages ouvertes depuis la carte « Customize Fondation ».
    var isCustomize: Bool { [.customize, .providers, .accounts, .tools, .connectors, .memory].contains(self) }

    /// Icône Lucide (même tracé que la barre latérale web).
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
        case .accounts: "users"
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
        case .extensions: "blocks"
        case .jumpspace: "monitor"
        case .notifications: "bell"
        }
    }

    /// Identifiant d'URL (`/settings/<slug>`), aussi accepté par `FONDATION_SETTINGS_PAGE`.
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
        case .accounts: "accounts"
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
        case .extensions: "extensions"
        case .jumpspace: "jumpspace"
        case .notifications: "notifications"
        }
    }

    /// Clés `pref.*` propres à la page : l'app n'affiche "Restore device defaults" que si l'une d'elles est modifiée.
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
        case .general: ["Navigation entries", "Project grouping", "Boring sidebar", "Project order", "Working section", "Unpin confirmation", "Archive confirmation", "Delete confirmation", "Terminal close confirmation", "Quit shortcut", "Language", "Time format", "Ask before deleting or archiving"]
        case .appearance: ["Color scheme", "Theme", "Text size", "Themes", "Working indicator", "Contrast", "Glass opacity", "Chat width", "HTML preview width", "Chat details", "Sidebar chat rows", "Effort display", "Render math", "Interface font", "Monospace font", "Word wrap", "Translucent sidebar"]
        case .chat: ["Rich text composer", "Send with", "Send shortcut", "Follow-up behavior", "Subagents", "Side chats", "Tool calls in chat", "Screen reader"]
        case .diffs: ["Diff layout", "Hide whitespace changes", "Default diff file state", "Diff colors", "Pull requests"]
        case .keybindings: ["Shortcuts", "Keyboard", "keybindings.json"]
        case .voice: ["Microphone", "Test microphone", "Dictation shortcut", "Transcribe with", "Silence filtering", "Remove filler words", "Dictionary", "Clean up transcripts", "Read aloud", "Speech provider"]
        case .snapshots: ["Capture a window"]
        case .bots: ["New bot", "Computer helper", "Permissions", "Stop shortcut", "Stop all bots", "Never captured", "Journal retention"]
        case .tools: ["MCP servers", "Add server", "Found in your agents", "Show servers from"]
        case .providers: ["AI providers", "Update all", "Add provider", "Binary path", "Launch arguments", "CODEX_HOME", "Models", "Sign in", "Install", "Usage providers", "Text generators", "Provider health check interval", "Compact idle chats"]
        case .accounts: ["Accounts", "Add account", "Sign in", "Instructions", "Memory and history", "MCP servers", "Skills, agents and commands", "Settings and hooks", "When an account reaches its limit"]
        case .threads: ["Add project starts in", "Clone into host folders", "Default model", "Model", "Fallback model", "Permissions", "Workspace", "Snooze options", "Resume after usage limits", "Auto-settle", "Stream reasoning", "Automatic checkpoints"]
        case .browser: ["Agent browser access", "Browser profiles", "Open links in", "Floating preview", "Search engine", "Recording frame rate", "Key presses", "Mouse presses"]
        case .devices: ["Use devices", "Agents can use devices", "Device sources", "Local simulators", "Remote desktop", "Allow remote control", "Ask on connect"]
        case .scheduled: ["New chat", "Run now"]
        case .projects: ["Add project", "Pin", "Remove project", "Import projects", "Actions", "Add action", "Default branch", "Setup script"]
        case .sourceControl: ["GitHub account", "GitHub App", "Automatically pull", "Remove agent credits", "Default merge method", "Git", "Jujutsu", "GitHub", "GitLab", "Bitbucket", "Azure DevOps", "Linear", "Jira", "Review guides"]
        case .worktrees: ["Worktree location", "Start from remote", "Branch naming", "Branch prefix", "Delete merged worktrees", "Delete inactive worktrees"]
        case .environments: ["Computers", "Add computer", "Map", "List", "Add environment", "Machines"]
        case .connect: ["Fondation Connect", "Enable Fondation Connect", "Sign in", "Relay online", "Require approval for new Fondation Connect devices", "Fondation Connect devices", "Allow", "Revoke", "Machines waiting to join", "Add machine", "Registered servers", "Deregister", "Passkey", "GitHub", "Apple"]
        case .sharing: ["MCP URL", "Preview tunnel", "Approve new devices", "Authorized clients", "Create link", "Pairing", "QR"]
        case .maintenance: ["Provider update checks", "Continue chats after restarts", "Background activity", "Keep awake", "Delete old browser artifacts", "Delete old rotated logs", "Diagnostics"]
        case .labs: ["Boring sidebar", "Guest links", "Linked environments", "Workflows", "Suggest next prompt", "MCP gateway", "Simlock", "Fast worktree checkout", "Agent feedback"]
        case .about: ["Version", "Mobile app", "Paired devices", "Welcome page", "Privacy policy", "Open source licenses", UIMode.toggleTitle]
        case .archive: ["Archived chats", "Archived chats", "Restore", "Data controls"]
        case .customize: ["Customize Fondation", "Providers", "MCP servers", "Skills", "Connectors", "Personality", "Memory"]
        case .connectors: ["Email", "Calendar", "Contacts", "Reminders", "Passwords", "Health", "Finances", "Location"]
        case .memory: ["Conversation backup", "Back up now", "GitHub", "Repository", "Private repository", "fondation-memory", "MEMORY.md", "Use memory in new chats", "Exclude from backup"]
        case .secrets: ["Secret providers", "1Password", "Add provider", "op", "Provider variables"]
        case .extensions: ["Extensions", "Automations", "Jumpspace", "Turn off", "Permissions"]
        case .jumpspace: ["Jumpspace", "Remote desktop", "Allow remote control", "Ask on connect", "Allowed devices", "Stop all"]
        case .notifications: ["Notifications", "System notifications", "Sound", "In-app banners", "Dock badge", "Turn finished", "Needs approval", "Errors", "Pull request and CI updates", "Computer health", "Other devices", "History"]
        }
    }

    /// Réglages visibles en mode simple (section 3.3 du plan) : les autres résultats de recherche
    /// portent « Advanced setting ». Tous les mots-clés d'un groupe entièrement simple.
    var simpleKeywords: Set<String> {
        switch self {
        case .general: ["Language", "Ask before deleting or archiving"]
        case .appearance: ["Color scheme", "Theme", "Themes", "Text size"]
        case .chat: ["Send with"]
        case .voice: ["Dictation shortcut", "Read aloud", "Speech provider"]
        case .providers: ["AI providers", "Sign in", "Install"]
        case .accounts: ["Accounts", "Add account", "Sign in", "When an account reaches its limit"]
        case .threads: ["Default model", "Model", "Permissions"]
        case .memory: ["Back up now", "Use memory in new chats", "Conversation backup"]
        case .projects: ["Add project", "Pin", "Remove project"]
        case .sourceControl: ["GitHub account", "GitHub App", "GitHub"]
        case .connect: ["Sign in", "Passkey", "GitHub", "Apple"]
        case .environments: ["Computers", "Add computer", "List", "Machines"]
        case .about: ["Version", "Mobile app", "Privacy policy", "Open source licenses", UIMode.toggleTitle]
        case .connectors, .archive, .notifications, .extensions, .jumpspace: Set(keywords)
        default: []
        }
    }

    /// Réglage caché en mode simple (groupe absent du mode simple, ou ligne `.advancedOnly()`).
    func isAdvancedKeyword(_ k: String) -> Bool {
        !SettingsDestination.allCases.contains { $0.members(advanced: false).contains(self) } || !simpleKeywords.contains(k)
    }

    /// Pages qui posent la barre « Applying settings for » (portée projet ou machine).
    var hasScopeBar: Bool {
        [.keybindings, .voice, .providers, .tools, .threads, .browser, .devices, .scheduled, .projects,
         .sourceControl, .worktrees, .maintenance, .labs, .archive].contains(self)
    }

    /// Page de la barre latérale qui contient ce groupe de réglages, dans le mode en cours ; un groupe
    /// caché en mode simple mène à la page qui le contient en mode avancé.
    var destination: SettingsDestination {
        let advanced = UIMode.isAdvanced
        return SettingsDestination.allCases.first { $0.members(advanced: advanced).contains(self) }
            ?? SettingsDestination.allCases.first { $0.members(advanced: true).contains(self) } ?? .general
    }

    /// Shown now: a core page, or a page whose extension is enabled (ContributionRegistry,
    /// CoreSettingsPages.swift). The Jumpspace page goes away while Jumpspace is off.
    @MainActor var isAvailable: Bool {
        ContributionRegistry.shared.showsSettingsPage(rawValue, catalog: .shared)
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
///
/// Mode simple : 6 sections (Account, General, Notifications, Agents, Projects, About). Mode avancé :
/// les mêmes 6, avec leurs groupes complets, puis 4 sections sous « Advanced ».
/// Plan : docs/ui-simplification/PLAN.md, section 3.
enum SettingsDestination: String, CaseIterable, Identifiable {
    case account, general, notifications, agents, projects, extensions, about
    case sourceControl, browserDevices, automations, data
    var id: String { rawValue }

    var title: String {
        switch self {
        case .account: "Account"
        case .general: "General"
        case .notifications: "Notifications"
        case .agents: "Agents"
        case .projects: "Projects"
        case .extensions: "Extensions"
        case .about: "About"
        case .sourceControl: "Git & pull requests"
        case .browserDevices: "Browser & devices"
        case .automations: "Automations & bots"
        case .data: "Data & storage"
        }
    }

    /// Symbole SF au trait (même jeu que l'iPhone).
    var symbol: String {
        switch self {
        case .account: "person.crop.circle"
        case .general: "gearshape"
        case .notifications: "bell"
        case .agents: "sparkles"
        case .projects: "folder"
        case .extensions: "puzzlepiece.extension"
        case .about: "info.circle"
        case .sourceControl: "arrow.triangle.branch"
        case .browserDevices: "globe"
        case .automations: "clock"
        case .data: "internaldrive"
        }
    }

    /// Section présente seulement en mode avancé (sous le séparateur « Advanced »).
    var isAdvanced: Bool { Self.advancedGroup.contains(self) }

    /// Groupes de réglages, dans l'ordre de la page, en mode simple ou avancé. Le mode simple cache des
    /// groupes entiers ; les lignes avancées des groupes restants portent `.advancedOnly()`.
    func members(advanced: Bool) -> [SettingsPage] {
        switch self {
        case .account: advanced ? [.connect, .environments, .sharing, .secrets] : [.connect, .environments]
        case .general: advanced ? [.general, .appearance, .chat, .voice, .keybindings] : [.general, .appearance, .chat, .voice]
        case .notifications: [.notifications]
        case .agents: advanced ? [.customize, .providers, .accounts, .threads, .tools, .connectors, .memory] : [.providers, .accounts, .threads, .connectors, .memory]
        // Le compte GitHub (Source control) vit dans Projects en mode simple, dans Git en mode avancé.
        case .projects: advanced ? [.projects, .archive] : [.projects, .sourceControl, .archive]
        case .extensions: [.extensions, .jumpspace]
        case .about: advanced ? [.about, .labs] : [.about]
        case .sourceControl: advanced ? [.sourceControl, .diffs, .worktrees] : []
        case .browserDevices: advanced ? [.browser, .devices, .snapshots] : []
        case .automations: advanced ? [.scheduled, .bots] : []
        case .data: advanced ? [.maintenance] : []
        }
    }

    /// Groupes de la page dans le mode en cours, sans ceux d'une extension coupée (plan task 3.5).
    @MainActor var members: [SettingsPage] { members(advanced: UIMode.isAdvanced).filter(\.isAvailable) }

    /// Groupes de la page en mode avancé : ce qu'un lien profond ou la recherche peut viser.
    @MainActor var allMembers: [SettingsPage] { members(advanced: true).filter(\.isAvailable) }

    static let simpleGroup: [SettingsDestination] = [.account, .general, .notifications, .agents, .projects, .extensions, .about]
    static let advancedGroup: [SettingsDestination] = [.sourceControl, .browserDevices, .automations, .data]

    /// Barre latérale : 6 sections, puis 4 sous « Advanced » en mode avancé.
    static var groups: [[SettingsDestination]] {
        UIMode.isAdvanced ? [simpleGroup, advancedGroup] : [simpleGroup]
    }

    /// Anciens identifiants de page (avant la simplification) : page et groupe visés.
    private static let legacy: [String: SettingsPage] = [
        "appearance": .appearance,
        "chatvoice": .chat, "chat-voice": .chat,
        "providerstools": .providers, "providers-tools": .providers,
        "threadsprojects": .threads, "threads-projects": .threads,
        "git": .sourceControl,
        "browser-devices": .browser,
    ]

    /// Identifiant de page : nouveau (`agents`, `git`...) ou ancien (`chat-voice`, `voice`, `snap-shot`...).
    static func from(slug: String) -> (SettingsDestination, SettingsPage?)? {
        let k = slug.lowercased()
        if let p = legacy[k] { return (p.destination, p) }
        if let d = allCases.first(where: { $0.slug == k || $0.rawValue.lowercased() == k }) { return (d, nil) }
        if let p = SettingsPage.from(slug: k) { return (p.destination, p) }
        return nil
    }

    var slug: String {
        switch self {
        case .sourceControl: "git-pull-requests"
        case .browserDevices: "browser-and-devices"
        default: rawValue
        }
    }

    @MainActor var hasDeviceOverrides: Bool { members.contains { $0.hasDeviceOverrides } }

    /// Recherche : titre de la page, d'un groupe ou d'un réglage (groupes avancés compris).
    @MainActor func matches(_ q: String) -> Bool {
        title.localizedCaseInsensitiveContains(q) || allMembers.contains { p in
            p.navTitle.localizedCaseInsensitiveContains(q) || p.rawValue.localizedCaseInsensitiveContains(q)
                || p.keywords.contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    /// Le groupe montre la barre de portée seulement si aucun groupe plus haut ne l'a déjà montrée.
    @MainActor func hidesScopeBar(_ p: SettingsPage) -> Bool {
        guard let i = members.firstIndex(of: p) else { return false }
        return members[..<i].contains { $0.hasScopeBar }
    }
}

struct SettingsRootView: View {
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
    /// Explanations of the page's rows and sections, shown behind the info button (#14).
    @State private var pageNotes = PageInfoNotes()
    /// Cible de défilement : groupe de réglages puis, s'il existe, la ligne du réglage trouvé.
    @State private var scrollTarget: ScrollTarget?
    /// Compte Fondation chargé (Trousseau lu hors du fil principal, voir AccountStore.loadShared).
    @State private var accountReady = AccountStore.isSharedLoaded
    /// Simple or advanced: the sidebar, the groups and their rows follow it live.
    @UIModeSetting private var uiMode

    static var accent: Color { FStyle.accent(.dark) }
    /// Notification postée par About > Welcome page ; l'app ouvre son écran d'accueil.
    static let openWelcomeNotification = Notification.Name("fondation.settings.openWelcome")
    /// Posted by Account > Usage (simple mode); the app opens its Usage page (observer: lot 4, FondationMacApp).
    static let openUsageNotification = Notification.Name("fondation.settings.openUsage")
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
                            // Simple mode: the scope is always this computer, all projects.
                            .environment(\.sScopeBarHidden, uiMode == .simple ? true : false)
                            .environment(\.sSearchQuery, query)
                            .environment(\.pageInfoHosted, true)
                            // The frames below align the column. Without explicit guides, every
                            // scrolled frame asked the whole page for its alignment, which placed
                            // every row again (profiled: design/perf/settings-scroll-2026-12-20.md).
                            // Same values as the defaults, so the layout does not move.
                            .alignmentGuide(.leading) { _ in 0 }
                            .alignmentGuide(HorizontalAlignment.center) { $0.width / 2 }
                            .alignmentGuide(.trailing) { $0.width }
                            .alignmentGuide(VerticalAlignment.center) { $0.height / 2 }
                            .alignmentGuide(.top) { _ in 0 }
                            .alignmentGuide(.bottom) { $0.height }
                            .frame(maxWidth: Self.columnWidth, alignment: .leading)
                            .padding(.top, 18)
                            .padding(.bottom, 32)
                            .padding(.horizontal, 20)
                            .frame(maxWidth: .infinity)
                    }
                    .scrollIndicators(.never)
                    .onPreferenceChange(PageInfoNotesKey.self) { [pageNotes] notes in pageNotes.set(notes) }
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
                    // Settings scroll bench (SettingsPerfProbe): it picks the page to measure.
                    .onReceive(NotificationCenter.default.publisher(for: SettingsPerfProbe.showPage)) { n in
                        if let slug = n.object as? String, let d = SettingsDestination.from(slug: slug)?.0 { dest = d }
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
        // E2E bench (scripts/e2e-user/CONTRACT.md): Settings is open, on this page. The reference
        // shots wait for it, so a launch that lands on a thread is a failure, not a wrong picture.
        .accessibilityElement(children: .contain)
        // A group has no value on macOS: the page is also in the label ("Settings, General").
        .accessibilityLabel("Settings, \(dest.title)")
        .e2eMarker("fd.settings.view", value: dest.slug)
        .confirmationDialog("Restore device defaults?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Restore device defaults", role: .destructive) { resetDefaults(includeServer: false) }
            Button("Restore device and server defaults", role: .destructive) { resetDefaults(includeServer: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            // Liste les réglages modifiés ; « New thread mode » quand le Workspace par défaut n'est plus « Current checkout ».
            let mixed = ThemeMix.changedLabels() + ((UserDefaults.standard.string(forKey: Pref.defaultWorkspace) ?? "local") != "local" ? ["New chat mode"] : [])
            Text("Resets every preference saved on this device: notifications, sidebar and navigation entries, confirmations, appearance, chat, diffs, keybindings, voice, browser and Labs. Server defaults also reset theme, permissions, checkpoints, reasoning and keep awake for every device." + (mixed.isEmpty ? "" : " Changed: " + mixed.joined(separator: ", ") + "."))
        }
        .task {
            #if DEBUG
            if SettingsSnapshots.active { return } // renders never read the Keychain
            #endif
            if !accountReady {
                _ = await AccountStore.loadShared()
                accountReady = true
            }
        }
        .task {
            #if DEBUG
            if SettingsSnapshots.active { return }
            #endif
            await MacServerSettings.load(store)
            await store.refreshProviders()
            await store.refreshAdminData()
            await store.refreshSettledThreads()
        }
    }

    // ── Title bar, laid out as on the iPhone: Close at the left, the page's info button at the right ──

    private var titleBar: some View {
        HStack(spacing: 0) {
            Button(action: onClose) {
                LucideIcon(name: "x", size: 16).foregroundStyle(SettingsColors.strong(scheme).opacity(0.75))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Close")
            .accessibilityLabel("Close")
            // Close and the title sit on the icon and text columns of the sidebar under them.
            .padding(.leading, 13)
            .padding(.trailing, 5)
            Text("Settings").settingsFont(15, .medium).foregroundStyle(SettingsColors.strong(scheme))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            // The page's explanations (#14), gathered from its rows and sections.
            PageInfoNotesButton(pageTitle: dest.title, notes: pageNotes)
        }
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
                                    .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 6)
                                Text("Advanced").settingsFont(11.5, .medium).foregroundStyle(SettingsColors.muted(scheme))
                                    .padding(.horizontal, 10).padding(.bottom, 4)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            ForEach(group) { navItem($0) }
                        }
                    } else {
                        ForEach(visibleDestinations) { d in
                            navItem(d)
                            ForEach(matches(in: d), id: \.self) { m in navMatch(m, in: d) }
                        }
                        if visibleDestinations.isEmpty {
                            Text("No settings found").settingsFont(13).foregroundStyle(SettingsColors.muted(scheme))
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
            if uiMode == .advanced { navFooter }
        }
    }

    private func navItem(_ d: SettingsDestination) -> some View {
        let sel = dest == d
        return Button { go(d) } label: {
            SHover { hover in
                HStack(spacing: 10) {
                    Image(systemName: d.symbol).glyphFont(SettingsNavGlyph.size(d.symbol))
                        .foregroundStyle(SettingsColors.navIcon(scheme))
                        .frame(width: 18, height: 18)
                    SHighlightedText(text: d.title, query: query).settingsFont(14)
                        .foregroundStyle(SettingsColors.strong(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if uiMode == .simple && d.isAdvanced {
                        Text("Advanced").settingsFont(11.5).foregroundStyle(SettingsColors.muted(scheme))
                    }
                    if d == .account, accountReady, AccountStore.shared.unavailable != nil {
                        Text("Unavailable").settingsFont(11.5).foregroundStyle(SettingsColors.muted(scheme))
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
        .accessibilityIdentifier("fd.settings.nav.\(d.slug)")
    }

    /// Résultat sous sa page : un groupe (« Voice ») ou un réglage (« Microphone »).
    private struct NavMatch: Hashable {
        let label: String
        let section: SettingsPage
        let isSection: Bool
        /// Hidden in simple mode: the result says "Advanced setting" and opens About > Show advanced settings.
        var isAdvanced = false
    }

    private func matches(in d: SettingsDestination) -> [NavMatch] {
        let q = query
        let simple = uiMode == .simple
        let shown = d.members
        var out: [NavMatch] = []
        // Simple mode also searches the advanced groups and rows, so a hidden setting stays findable.
        for (i, p) in d.allMembers.enumerated() {
            let groupHidden = simple && !shown.contains(p)
            if i > 0, p.navTitle.localizedCaseInsensitiveContains(q) || p.rawValue.localizedCaseInsensitiveContains(q) {
                out.append(NavMatch(label: p.navTitle, section: p, isSection: true, isAdvanced: groupHidden))
            }
            for k in p.matchedKeywords(q) where !out.contains(where: { $0.label == k }) {
                out.append(NavMatch(label: k, section: p, isSection: false, isAdvanced: simple && (groupHidden || p.isAdvancedKeyword(k))))
            }
        }
        return out
    }

    /// Ouvre la page et fait défiler jusqu'au groupe, puis jusqu'à la ligne du réglage. Un réglage
    /// avancé en mode simple ouvre About, sur l'interrupteur « Show advanced settings ».
    private func navMatch(_ m: NavMatch, in d: SettingsDestination) -> some View {
        Button {
            if m.isAdvanced {
                go(.about, section: .about, row: UIMode.toggleTitle)
            } else {
                go(d, section: m.section, row: m.isSection ? nil : m.label)
            }
        } label: {
            SHover { hover in
                HStack(spacing: 6) {
                    // Advanced result: "Advanced setting" on its own line, under the full name.
                    VStack(alignment: .leading, spacing: 0) {
                        SHighlightedText(text: m.label, query: query).settingsFont(12.5, m.isSection ? .medium : .regular)
                            .foregroundStyle(m.isSection ? SettingsColors.strong(scheme).opacity(0.85) : SettingsColors.muted(scheme))
                            .lineLimit(1)
                        if m.isAdvanced {
                            Text("Advanced setting").settingsFont(11).foregroundStyle(SettingsColors.muted(scheme).opacity(0.7)).lineLimit(1)
                        }
                    }
                    if !m.isAdvanced && !m.isSection && d.members.count > 1 {
                        Text(m.section.navTitle).settingsFont(11).foregroundStyle(SettingsColors.muted(scheme).opacity(0.7)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 38)
                .padding(.trailing, 8)
                .frame(height: m.isAdvanced ? 36 : 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hover ? SettingsColors.navHover(scheme) : .clear))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(m.isAdvanced ? "\(m.label), advanced setting. Opens About to show advanced settings" : "\(m.label), in \(d.title)")
    }

    /// Lien en pied de barre : ouvre keybindings.json dans l'éditeur du Mac (section Keybindings s'il n'existe pas encore).
    private var navFooter: some View {
        Button {
            let url = KeybindingCatalog.fileURL
            if !FileManager.default.fileExists(atPath: url.path) || !NSWorkspace.shared.open(url) { go(.general, section: .keybindings) }
        } label: {
            SHover { hover in
                HStack(spacing: 6) {
                    Text("Keyboard shortcuts").settingsFont(12.5)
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
        // La recherche couvre aussi les sections avancées en mode simple.
        return (SettingsDestination.simpleGroup + SettingsDestination.advancedGroup).filter { $0.matches(query) }
    }

    // ── Pages ──

    /// Groupes de la page, l'un sous l'autre ; chaque groupe après le premier a son titre et son ancre.
    @ViewBuilder
    private var content: some View {
        let members = dest.members
        if members.isEmpty {
            // Lien profond vers une section avancée en mode simple : la page s'ouvre avec son titre.
            Text(dest.title).settingsFont(19, .semibold).foregroundStyle(SettingsColors.strong(scheme))
                .padding(.horizontal, 16).padding(.bottom, 14)
                .accessibilityAddTraits(.isHeader)
        }
        ForEach(Array(members.enumerated()), id: \.element) { i, p in
            if i > 0 { sectionHeader(p) } else { Color.clear.frame(height: 0).id(p.anchor) }
            pageView(p).environment(\.sScopeBarHidden, uiMode == .simple || dest.hidesScopeBar(p))
        }
        if uiMode == .simple && dest != .about { advancedHint }
        // Rare and hard to undo: last on the page, away from Close.
        if showRestore && uiMode == .advanced {
            SGhostButton("Restore device defaults", icon: "rotate-ccw") { confirmReset = true }
                .padding(.horizontal, FMetrics.hPadding)
                .padding(.top, 20)
        }
    }

    /// Bas de page en mode simple : les réglages avancés existent, l'interrupteur est dans About.
    private var advancedHint: some View {
        HStack(spacing: 8) {
            Text(dest.isAdvanced ? "These settings are part of advanced mode." : "More settings are available in advanced mode.")
                .settingsFont(12.5).foregroundStyle(SettingsColors.muted(scheme))
            Button("Show advanced settings") { go(.about, section: .about, row: UIMode.toggleTitle) }
                .buttonStyle(.link)
                .settingsFont(12.5)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    /// Titre d'un groupe regroupé dans une page : filet, puis nom du groupe un cran au-dessus des sections.
    private func sectionHeader(_ p: SettingsPage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(SettingsColors.hairline(scheme)).frame(height: 1)
            Text(p.navTitle).settingsFont(19, .semibold).foregroundStyle(SettingsColors.strong(scheme))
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
        case .chat: ChatSettingsPage(store: store)
        case .diffs: DiffsSettingsPage()
        case .keybindings: KeybindingsSettingsPage(store: store, scopeProject: $scopeProject)
        case .voice: VoiceSettingsPage(store: store, scopeProject: $scopeProject)
        case .snapshots: SnapshotsSettingsPage()
        case .bots: BotsSettingsPage(store: store)
        case .providers: ProvidersSettingsPage(store: store, scopeProject: $scopeProject)
        case .accounts: AccountsSettingsPage(store: store)
        case .tools: ToolsSettingsPage(store: store, scopeProject: $scopeProject)
        case .threads: ThreadsSettingsPage(store: store, scopeProject: $scopeProject)
        case .browser: BrowserSettingsPage(store: store, scopeProject: $scopeProject)
        case .devices: DevicesSettingsPage(store: store, scopeProject: $scopeProject)
        case .scheduled: ScheduledSettingsPage(store: store, scopeProject: $scopeProject)
        case .projects: ProjectsSettingsPage(store: store, scopeProject: $scopeProject)
        case .sourceControl: SourceControlSettingsPage(store: store, scopeProject: $scopeProject)
        case .worktrees: WorktreesSettingsPage(store: store, scopeProject: $scopeProject)
        case .environments:
            EnvironmentsSettingsPage(store: store)
            if uiMode == .simple {
                SettingsUsageSection(store: store) {
                    NotificationCenter.default.post(name: Self.openUsageNotification, object: nil)
                    onClose()
                }
            }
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
            // Under "Mobile app", in simple mode too: devices paired through a link (SettingsPairedClients.swift).
            PairedClientsSettingsSection(store: store)
        case .archive: ArchiveSettingsPage(store: store, scopeProject: $scopeProject)
        case .customize: CustomizeSettingsPage(store: store) { go($0.destination, section: $0) }
        case .connectors: MacConnectorsPage(store: store)
        case .memory: MemorySettingsPage(store: store)
        case .secrets: SecretsSettingsPage(store: store)
        case .extensions: ExtensionsSettingsPage(store: store)
        case .jumpspace: JumpspaceSettingsPage(store: store)
        case .notifications: NotificationsSettingsPage(store: store)
        }
    }

    /// Réinitialise toutes les préférences `pref.*` (nav comprise), les raccourcis (fichier + serveur)
    /// et, sur demande, les réglages serveur.
    private func resetDefaults(includeServer: Bool) {
        Pref.resetAllDeviceDefaults()
        // Thème imposé (profil géré) ou non effacé : « Couldn’t restore theme settings ».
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
                await store.refreshSettings() // a save sends what differs from the host
                await store.saveSettings(defaults)
            }
        }
    }

    /// Miroir de `ServerSettings::default()` côté Rust.
    private static let defaultServerSettingsJSON = """
    {"keep_awake_while_working":true,"stream_reasoning":true,"auto_capture_checkpoints":true,
     "require_device_approval":false,"worktree_cleanup_after_days":14,"preferred_editor":"cursor",
     "max_runtime_mode_ceiling":null,"theme":"system","translucent_sidebar":true,
     "default_provider_instance_id":"claude-default","default_runtime_mode":"auto"}
    """
}

/// Account > Usage in simple mode: the most used limit from the cache, and a link to the Usage page.
struct SettingsUsageSection: View {
    @Bindable var store: FondationStoreViewModel
    var open: () -> Void

    var body: some View {
        let glance = SidebarUsageGlance.cached(base: store.baseURL)
        SSection("Usage") {
            SRow("Usage", glance.map { "\($0.label): \($0.remaining)% left." } ?? "") {
                SButton("Open") { open() }
            }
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

#if DEBUG
/// Debug proof renders of the Settings window (docs/ui-simplification/captures/lot2/).
///
/// `FONDATION_RENDER_SETTINGS=<dir>` renders every section in simple mode, then every section in
/// advanced mode, in light and dark, writes PNGs to `<dir>` and exits. The store points at a closed
/// port, so no daemon is reached, and the Keychain is never read (Account shows its loading row).
/// The user's simple/advanced choice is put back afterwards. Compiled out of Release builds.
/// `FONDATION_RENDER_HEIGHT` and `FONDATION_RENDER_WIDTH` size the window; `*-info.png` shows what the page's info button holds.
@MainActor
enum SettingsSnapshots {
    static var active = false

    static func runIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_SETTINGS"], !dir.isEmpty else { return }
        active = true
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        let saved = UserDefaults.standard.string(forKey: UIMode.defaultsKey)
        let savedPage = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_PAGE"]
        var written = 0
        let height = ProcessInfo.processInfo.environment["FONDATION_RENDER_HEIGHT"].flatMap(Double.init) ?? 1600
        let width = ProcessInfo.processInfo.environment["FONDATION_RENDER_WIDTH"].flatMap(Double.init) ?? 1180
        for mode in UIMode.allCases {
            UIMode.current = mode
            let pages = mode == .simple ? SettingsDestination.simpleGroup : SettingsDestination.simpleGroup + SettingsDestination.advancedGroup
            for d in pages {
                setenv("FONDATION_SETTINGS_PAGE", d.slug, 1)
                for scheme in [ColorScheme.light, .dark] {
                    let name = "mac-settings-\(mode.rawValue)-\(d.slug)-\(scheme == .dark ? "dark" : "light").png"
                    let notes = PageInfoNotes()
                    let page = SettingsRootView(store: store).onPreferenceChange(PageInfoNotesKey.self) { [notes] n in notes.set(n) }
                    if render(page, scheme: scheme, size: CGSize(width: width, height: height), to: out.appendingPathComponent(name)) { written += 1 }
                    let info = PageInfoNotesList(notes: notes.notes).padding(18).frame(width: 360).frame(maxHeight: .infinity, alignment: .top)
                    if !notes.notes.isEmpty,
                       render(info, scheme: scheme, size: CGSize(width: 360, height: height), to: out.appendingPathComponent(name.replacingOccurrences(of: ".png", with: "-info.png"))) { written += 1 }
                }
            }
        }
        // Search in simple mode: hidden settings stay findable, marked "Advanced setting".
        UIMode.current = .simple
        setenv("FONDATION_SETTINGS_PAGE", "general", 1)
        setenv("FONDATION_SETTINGS_SEARCH", "branch", 1)
        for scheme in [ColorScheme.light, .dark] {
            let name = "mac-settings-simple-search-\(scheme == .dark ? "dark" : "light").png"
            if render(SettingsRootView(store: store), scheme: scheme, size: CGSize(width: 1180, height: 900), to: out.appendingPathComponent(name)) { written += 1 }
        }
        unsetenv("FONDATION_SETTINGS_SEARCH")
        if let savedPage { setenv("FONDATION_SETTINGS_PAGE", savedPage, 1) } else { unsetenv("FONDATION_SETTINGS_PAGE") }
        UserDefaults.standard.set(saved, forKey: UIMode.defaultsKey) // nil removes: the user's choice is untouched
        print("settings snapshots: wrote \(written) files to \(out.path)")
        exit(written == 0 ? 1 : 0)
    }

    /// Lays the view out in an offscreen window (AppKit controls render for real), then caches it.
    private static func render<V: View>(_ view: V, scheme: ColorScheme, size: CGSize, to url: URL) -> Bool {
        let root = view.environment(\.colorScheme, scheme).frame(width: size.width, height: size.height)
            .background(scheme == .dark ? Color.black : Color(white: 0.93))
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        window.orderOut(nil)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }
}
#endif
