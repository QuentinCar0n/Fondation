import FondationKit
import SwiftUI

// Accueil des réglages iOS (plan docs/ui-simplification, section 3) : carte du compte, puis les
// 6 sections du Mac dans le même ordre et avec les mêmes icônes SF (Account, General, Notifications,
// Agents, Projects, About). En mode avancé, un séparateur « Advanced » ajoute Git & pull requests,
// Browser & devices, Automations & bots et Data & storage. Une section = une page qui défile, comme
// sur le Mac : plus de pages de groupe. Chaque ancienne page reste joignable par son titre
// (recherche, palette, liens profonds). Les couleurs passent par MStyle (thèmes).

/// Mesures communes de l'accueil et des pages de section, alignées sur MSMetrics.hig : marges 16 pt,
/// lignes de 52 pt, cartes concentriques de 19 pt, traits arrêtés avant les deux bords.
enum MSHome {
    static let radius: CGFloat = MSMetrics.hig.radius
    static let rowHeight: CGFloat = MSMetrics.iconRow
    static let iconWidth: CGFloat = 24
    static let hPad: CGFloat = MSMetrics.hig.hPad
    static let gap: CGFloat = MSMetrics.iconGap
    /// Trait inséré après l'icône.
    static var separatorInset: CGFloat { hPad + iconWidth + gap }
}

/// Une entrée de l'index : titre affiché, icône, titre de la page ouverte (MobileSettingsPage).
/// `advanced` : page qui n'apparaît qu'en mode avancé (la recherche la signale en mode simple).
struct MSHomeEntry: Identifiable, Hashable {
    let title: String
    let icon: String
    var route: String? = nil
    var keywords: [String] = []
    var advanced = false
    var id: String { title }
    var target: String { route ?? title }
}

enum MSHomeIndex {
    /// Home redesign 2026-12-19: one Settings, three groups under the account (Account, App, More).
    /// Account: what is yours (the Fondation account, AI accounts, usage, computers).
    static let manageAccount = MSHomeEntry(title: "Manage account", icon: "person.crop.circle", route: "Fondation Account",
                                           keywords: ["Fondation Account", "Profile", "Sign in", "Sign out", "Account"])
    static let account: [MSHomeEntry] = [
        manageAccount,
        .init(title: "AI accounts", icon: "sparkles", route: "Agents",
              keywords: ["Agents", "AI providers", "Providers", "Accounts", "Claude", "Codex", "Cursor", "OpenCode", "Login", "Permissions", "Connectors", "Memory"]),
        .init(title: "Usage & limits", icon: "chart.bar.xaxis", keywords: ["Usage", "Limits", "Plan"]),
        .init(title: "Computers", icon: "desktopcomputer", route: "Environments",
              keywords: ["Remote control", "Environments", "Machines", "Connections", "Fondation Connect", "Pairing"]),
    ]
    /// App: how the app behaves.
    static let app: [MSHomeEntry] = [
        .init(title: "Notifications", icon: "bell"),
        .init(title: "General", icon: "gearshape", keywords: ["Language", "Appearance", "Send with", "Voice", "Dictation", "Read aloud", "Open on launch"]),
        .init(title: "Chats & projects", icon: "folder", route: "Projects", keywords: ["Projects", "Add project", "Project settings"]),
        .init(title: "Extensions", icon: "square.grid.2x2", keywords: ["Automations", "Jumpspace", "Turn off", "Permissions"]),
        .init(title: "Archived chats", icon: "archivebox", route: "Archive", keywords: ["Archive", "Archived", "Archived chats", "Restore"]),
    ]
    /// More: the rest.
    static let more: [MSHomeEntry] = [
        .init(title: "Advanced", icon: "slider.horizontal.3",
              keywords: ["Git & pull requests", "Browser & devices", "Automations & bots", "Data & storage", "Advanced settings"]),
        .init(title: "Help", icon: "questionmark.circle", keywords: ["Support", "Report a problem", "Contact", "Pairing", "Troubleshooting"]),
        .init(title: "About", icon: "info.circle", keywords: ["Version", "Licenses", "Privacy policy"]),
    ]
    static var main: [MSHomeEntry] { account + app + more }

    /// Les 4 sections ajoutées en mode avancé (plan, 3.2).
    static let advanced: [MSHomeEntry] = [
        .init(title: "Git & pull requests", icon: "arrow.triangle.branch", keywords: ["Source control", "Worktrees"], advanced: true),
        .init(title: "Browser & devices", icon: "globe", keywords: ["Preview browser"], advanced: true),
        .init(title: "Automations & bots", icon: "clock", keywords: ["Scheduled tasks", "Bots"], advanced: true),
        .init(title: "Data & storage", icon: "internaldrive", keywords: ["Client storage", "Database", "Maintenance", "Crash reports", "Diagnostics"], advanced: true),
    ]

    /// Toutes les pages, pour la recherche. Les titres restent ceux des routes existantes.
    static let leaves: [MSHomeEntry] = main + advanced + [
        .init(title: "Connectors", icon: "link", keywords: ["Email", "Calendar", "Contacts", "Reminders", "Passwords", "Health", "Finances", "Location"]),
        .init(title: "Memory", icon: "externaldrive.badge.icloud", keywords: ["Conversation backup", "Back up now", "GitHub", "Repository", "MEMORY.md", "Exclude from backup"]),
        .init(title: "Appearance", icon: "paintbrush", keywords: ["Theme", "Claude", "Codex", "Fondation", "Color scheme", "Font", "Text size"]),
        .init(title: "Voice", icon: "mic", keywords: ["Dictation", "Read aloud", "Speech"]),
        .init(title: "Skills", icon: "wand.and.stars", advanced: true),
        .init(title: "MCP servers", icon: "puzzlepiece.extension", advanced: true),
        .init(title: "Widgets", icon: "square.grid.2x2", keywords: ["Home Screen", "Templates", "Make your own widgets"], advanced: true),
        .init(title: "Chat", icon: "bubble.left.and.bubble.right", advanced: true),
        .init(title: "Chat rows", icon: "text.alignleft", advanced: true),
        .init(title: "Navigation tabs", icon: "line.3.horizontal", advanced: true),
        .init(title: "Keyboard", icon: "keyboard", advanced: true),
        .init(title: "Chat defaults", icon: "text.bubble", route: "Threads", keywords: ["Threads", "Auto-settle", "Workspace", "Response streaming"], advanced: true),
        .init(title: "Project settings", icon: "folder.badge.gearshape", keywords: ["Checkouts", "Setup script"], advanced: true),
        .init(title: "Scheduled tasks", icon: "clock", advanced: true),
        .init(title: "Source control & issues", icon: "arrow.triangle.branch", advanced: true),
        .init(title: "Worktrees", icon: "square.on.square", advanced: true),
        .init(title: "Client storage", icon: "internaldrive", route: "Client Storage", advanced: true),
        .init(title: "Database", icon: "cylinder", route: "Database Storage", advanced: true),
        .init(title: "Crash reports", icon: "stethoscope", route: "Crash Reports", advanced: true),
        .init(title: "Maintenance", icon: "arrow.clockwise", keywords: ["Updates", "Keep awake"], advanced: true),
        .init(title: "Labs", icon: "flask", advanced: true),
    ]

    /// Recherche des réglages : titre de la page, ses mots-clés et ceux de
    /// `MSSettingsSearchTerms`. Classement : titre qui commence par la requête, mot-clé égal ou qui commence
    /// par elle, puis simple contenu ; l'ordre de la liste départage. Les pages avancées restent trouvables
    /// en mode simple (plan, règle 2) : la ligne les signale par « Advanced setting ».
    static func search(_ query: String) -> [MSHomeEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        guard !q.isEmpty else { return [] }
        func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        func rank(_ e: MSHomeEntry) -> Int? {
            let title = fold(e.title)
            let terms = (e.keywords + (MSSettingsSearchTerms.byPage[e.title] ?? []) + (e.route.flatMap { MSSettingsSearchTerms.byPage[$0] } ?? [])).map(fold)
            if title.hasPrefix(q) { return 0 }
            if terms.contains(where: { $0 == q || $0.hasPrefix(q) }) { return 1 }
            if title.contains(q) { return 2 }
            if terms.contains(where: { $0.contains(q) }) { return 3 }
            return nil
        }
        return leaves.enumerated()
            .compactMap { i, e in rank(e).map { (r: $0, i: i, e: e) } }
            .sorted { ($0.r, $0.i) < ($1.r, $1.i) }
            .map(\.e)
    }

    /// Libellé d'une page avancée trouvée par la recherche en mode simple.
    static let advancedValue = "Advanced setting"
}

/// Accueil des réglages : carte du compte, 6 sections, puis 4 sections en mode avancé.
struct MobileSettingsHome: View {
    @Bindable var store: FondationStoreViewModel
    let query: String
    @State private var account = AccountStore.shared
    @UIModeSetting private var uiMode
    @AppStorage("fondation.mobile.hiddenTabs") private var hiddenRaw = ""
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// iPhone: a page the account menu of the header opens.
    @State private var heroPage: String?

    private var phone: Bool { !MobileScreensIPad.split(sizeClass) }

    /// Account group: the first row reads « Sign in » while signed out.
    private var accountEntries: [MSHomeEntry] {
        guard !account.isSignedIn else { return MSHomeIndex.account }
        var e = MSHomeIndex.account
        e[0] = MSHomeEntry(title: "Sign in", icon: "person.crop.circle", route: "Fondation Account")
        return e
    }

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces)
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if q.isEmpty {
                    // iPhone (home redesign, 2026-12-19): the account as a centred header; iPad keeps the card.
                    // Signed out there is no account to show: the first row, "Sign in", says it once.
                    if account.isSignedIn { if phone { hero } else { accountCard } }
                    overflow
                    group("Account", accountEntries)
                    group("App", MSHomeIndex.app)
                    group("More", MSHomeIndex.more)
                } else {
                    results(q)
                }
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, phone ? 96 : 40)
        }
        .scrollIndicators(.hidden)
        .background(MStyle.screen.ignoresSafeArea())
        .navigationDestination(item: $heroPage) { MobileSettingsPage(store: store, title: $0).modifier(MobileHidesDock()) }
        #if DEBUG
        // Captures : `-FONDATION_SETTINGS_PAGE "General"` ouvre une page au lancement (avec FONDATION_TAB=settings).
        .navigationDestination(item: $debugPage) { MobileSettingsPage(store: store, title: $0).modifier(MobileHidesDock()) }
        .task {
            guard !Self.debugPageOpened, let p = UserDefaults.standard.string(forKey: "FONDATION_SETTINGS_PAGE"), !p.isEmpty else { return }
            Self.debugPageOpened = true
            try? await Task.sleep(for: .milliseconds(600))
            debugPage = p
        }
        #endif
    }

    #if DEBUG
    @State private var debugPage: String?
    @MainActor private static var debugPageOpened = false
    #endif

    // ── Compte ──

    private var displayName: String {
        guard let p = account.profile else { return "Signed in" }
        // Never the e-mail here (privacy): it shows only on the account detail page.
        return p.displayName.isEmpty ? "Your account" : p.displayName
    }

    private var initials: String {
        guard account.isSignedIn, let p = account.profile else { return "" }
        let base = p.displayName.isEmpty ? p.email : p.displayName
        return FStyle.monogram(base)
    }

    /// iPhone header: the account picture, then its name with a chevron that opens the account menu
    /// (manage, AI accounts).
    private var hero: some View {
        VStack(spacing: 12) {
            MobileAccountPicture(size: 76)
            Menu {
                Button { heroPage = "Fondation Account" } label: {
                    Label("Manage account", systemImage: "person.crop.circle")
                }
                Button { heroPage = "Agents" } label: { Label("AI accounts", systemImage: "sparkles") }
            } label: {
                HStack(spacing: 6) {
                    Text(displayName).textFont(20, weight: .semibold).lineLimit(1)
                    Image(systemName: "chevron.down").glyphFont(12, weight: .semibold).foregroundStyle(MStyle.fg.opacity(0.7))
                }
                .foregroundStyle(MStyle.fg)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Account, \(displayName)")
            .accessibilityHint("Manage your Fondation account or your AI accounts")
            .accessibilityIdentifier("fd.settings.account")
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 2)
    }

    /// Carte du compte, seule en tête (plan, section 5) : ouvre le profil.
    private var accountCard: some View {
        MobileScreensDetailLink(value: "Fondation Account") {
            HStack(spacing: MSHome.gap) {
                ZStack {
                    Circle().fill(MStyle.primary.opacity(0.9))
                    if account.isSignedIn, let photo = account.avatarImage {
                        Image(decorative: photo, scale: 1).resizable().interpolation(.high).scaledToFill().clipShape(Circle())
                    } else if initials.isEmpty {
                        Image(systemName: "person.fill").glyphFont(13, weight: .semibold).foregroundStyle(MStyle.onPrimary)
                    } else {
                        Text(initials).textFont(12, weight: .semibold).foregroundStyle(MStyle.onPrimary)
                    }
                }
                .frame(width: 30, height: 30)
                Text(displayName).textFont(17).foregroundStyle(MStyle.fg).lineLimit(1)
                Spacer(minLength: 8)
                MSChevron()
            }
            .padding(.horizontal, MSHome.hPad - 4)
            .frame(minHeight: 58)
            .background(MStyle.groupedCard, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Profile, \(displayName)")
        .accessibilityAddTraits(.isButton)
    }

    /// Onglets masqués (Navigation tabs) : restent joignables ici, comme avant, dans les deux modes
    /// (le mode simple cache le réglage, il ne le remet pas à zéro).
    @ViewBuilder private var overflow: some View {
        let hidden = Set(hiddenRaw.split(separator: ",").map(String.init))
        let items = MobileNavigationTabsSettings.entries.filter { hidden.contains($0.id) }.map { MSHomeEntry(title: $0.id, icon: $0.icon) }
        if !items.isEmpty { MSHomeCard { rows(items) } }
    }

    // ── Lignes ──

    private func group(_ title: String, _ items: [MSHomeEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            MSHeader(title)
            MSHomeCard { rows(items) }
        }
    }

    @ViewBuilder private func rows(_ items: [MSHomeEntry], flagAdvanced: Bool = false) -> some View {
        ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
            if i > 0 { MSHomeSeparator() }
            MSHomeLinkRow(entry: item, value: flagAdvanced && item.advanced ? MSHomeIndex.advancedValue : nil, enabled: enabled(item))
        }
    }

    private func enabled(_ e: MSHomeEntry) -> Bool {
        switch e.target {
        case "Providers", "Threads", "Source control & issues", "Worktrees", "Maintenance": store.isConnected
        default: true
        }
    }

    @ViewBuilder private func results(_ q: String) -> some View {
        let hits = MSHomeIndex.search(q)
        let simple = uiMode == .simple
        if hits.isEmpty {
            VStack(spacing: 6) {
                Text("No results").textFont(18, weight: .semibold).foregroundStyle(MStyle.fg)
                Text("No settings match “\(q)”.").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
            }
            .frame(maxWidth: .infinity).padding(.top, 48)
        } else {
            MSHomeCard { rows(hits, flagAdvanced: simple) }
            // Plan, règle 2 : un réglage avancé trouvé en mode simple propose d'ouvrir About.
            if simple && hits.contains(where: \.advanced) {
                MSHomeCard {
                    MobileScreensDetailLink(value: "About") {
                        MSHomeRowLabel(icon: "slider.horizontal.3", title: UIMode.toggleTitle)
                    }
                    .buttonStyle(MSPressStyle())
                    .accessibilityHint("Opens About")
                }
            }
        }
    }
}

/// Carte groupée de l'accueil (34 pt).
struct MSHomeCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MStyle.groupedCard)
            .clipShape(RoundedRectangle(cornerRadius: MSHome.radius, style: .continuous))
    }
}

struct MSHomeSeparator: View {
    var inset: CGFloat = MSHome.separatorInset
    var body: some View {
        Rectangle().fill(MStyle.fg.opacity(0.08)).frame(height: 0.5).padding(.leading, inset)
            .padding(.trailing, MSMetrics.hig.separatorTrailing)
    }
}

/// Pages qui lisent le démon (Providers, Threads, Source control, Worktrees, Maintenance) : sans
/// environnement connecté elles restent ouvrables et affichent « Offline » au lieu d'être grisées ;
/// la page explique ce qui manque (« Select a connected environment. »).
enum MSOffline {
    static let label = "Offline"
}

/// Ligne de l'accueil : icône au trait, titre, valeur, chevron. Ouvre la page `entry.target`.
struct MSHomeLinkRow: View {
    let entry: MSHomeEntry
    var value: String? = nil
    var enabled = true
    var body: some View {
        MobileScreensDetailLink(value: entry.target) {
            MSHomeRowLabel(icon: entry.icon, title: entry.title, value: value ?? (enabled ? nil : MSOffline.label))
        }
        .buttonStyle(MSPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([entry.title, value ?? (enabled ? nil : MSOffline.label)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
    }
}

struct MSHomeRowLabel: View {
    let icon: String
    let title: String
    var value: String? = nil
    var valueColor: Color? = nil
    var body: some View {
        HStack(spacing: MSHome.gap) {
            Image(systemName: icon).glyphFont(19, weight: .regular).foregroundStyle(MStyle.fg)
                .frame(width: MSHome.iconWidth)
            TextStack(spacing: 4) {
                Text(loc: title).textFont(17).foregroundStyle(MStyle.fg).multilineTextAlignment(.leading).textLines(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let value {
                    Text(value).textFont(FStyle.status(16)).foregroundStyle(valueColor ?? MStyle.muted).textLines(1)
                }
            }
            MSChevron()
        }
        .padding(.horizontal, MSHome.hPad)
        .textRow(height: MSHome.rowHeight, fixed: true)
        .contentShape(Rectangle())
    }
}

/// Icône pleine et colorée façon app (page Customize).
struct MSAppIcon: View {
    let symbol: String
    let color: Color
    var body: some View {
        Image(systemName: symbol).glyphFont(15, weight: .semibold).foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(
                LinearGradient(colors: [color.mix(with: .white, by: 0.18), color], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .symbolRenderingMode(.hierarchical)
    }
}

// MARK: - Pages de section (plan, 3.1 à 3.3)

/// Lignes d'une page de section qui ouvrent une page existante par son titre (MobileSettingsPage).
struct MSSectionLink: View {
    @Bindable var store: FondationStoreViewModel
    let icon: String
    let label: String
    let route: String
    var value: String? = nil
    var separated = false
    var body: some View {
        MSLinkRow(icon: icon, label: label, value: value, separated: separated) {
            MobileSettingsPage(store: store, title: route)
        }
    }
}

/// 1 Account : profil, Computers, Usage, Sign out.
struct MobileSettingsAccountSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared
    @State private var confirmSignOut = false
    @State private var usage = false

    var body: some View {
        MSPage(spacing: 21) {
            MSSection {
                MSSectionLink(store: store, icon: "person.crop.circle", label: "Profile", route: "Fondation Account",
                              value: MobileAccountPresentation.settingsValue(account))
                MSSectionLink(store: store, icon: "desktopcomputer", label: "Computers", route: "Environments",
                              value: computers, separated: true)
                // Usage a sa propre pile de navigation (onglet) : ouverte en feuille.
                MSActionRow(icon: "chart.bar.xaxis", label: "Usage", separated: true) { usage = true }
            }
            if account.isSignedIn {
                MSSection {
                    MSActionRow(icon: "rectangle.portrait.and.arrow.right", label: "Sign out", danger: true, chevron: false) { confirmSignOut = true }
                        .accessibilityIdentifier("settings.signOut")
                }
            }
        }
        .msPageChrome("Account")
        .sheet(isPresented: $usage) {
            MobileUsageScreen(store: store)
                .overlay(alignment: .topTrailing) {
                    Button { usage = false } label: {
                        Image(systemName: "xmark").glyphFont(15, weight: .semibold).foregroundStyle(MStyle.fg)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Close")
                    .padding(.trailing, 8)
                }
        }
        .confirmationDialog("Sign out of Fondation?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { Task { await account.signOut() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This iPhone stops using Fondation Connect until you sign in again. Local computers stay paired.")
        }
        .task { await account.reload() }
    }

    private var computers: String? {
        let n = MobileEnvironmentStore.shared.saved.count
        return n == 0 ? nil : "\(n)"
    }
}

/// 4 Agents : comptes d'IA (« Accounts »), Permissions, Connectors, Memory (MobileCustomizeScreen, qui remplace
/// l'ancienne carte « Customize »). Skills, MCP servers, Widgets et Chat defaults : avancé.
struct MobileSettingsAgentsSection: View {
    @Bindable var store: FondationStoreViewModel
    var body: some View {
        MobileCustomizeScreen(store: store)
            .msPageChrome("AI accounts")
    }
}

/// Section « Permissions » de la page Agents : mode par défaut des nouveaux chats (le même réglage
/// que « Default permissions » de Chat defaults, écrit sur l'environnement connecté).
struct MSPermissionsSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var targets = MSSettingsTargets.shared
    var body: some View {
        MSSection("Permissions", footer: store.settings == nil ? "Connect a computer to change permissions." : nil) {
            MSChoiceGroup(options: MobileThreadsSettings.modes, selection: store.settings?.defaultRuntimeMode,
                          disabled: store.settings == nil) { v in
                guard var s = store.settings else { return }
                s.defaultRuntimeMode = v
                Task { await store.saveSettings(s); await targets.writeSettings { $0.defaultRuntimeMode = v } }
            }
        }
        .task { if store.settings == nil { await store.refreshSettings() } }
    }
}

/// 5 Projects : liste des projets, Add project, Archived chats. Réglages par projet : avancé.
struct MobileSettingsProjectsSection: View {
    @Bindable var store: FondationStoreViewModel
    @UIModeSetting private var uiMode

    var body: some View {
        let projects = store.shell?.projects ?? []
        MSPage(spacing: 21) {
            MSSection("Projects", footer: store.isConnected ? nil : "Connect a computer to see its projects.") {
                ForEach(Array(projects.enumerated()), id: \.element.id) { i, p in
                    MSProjectRow(name: p.name, path: p.rootPath, separated: i > 0) {
                        MobileProjectOverview(store: store, project: p).msPageChrome(p.name)
                    }
                }
                MSLinkRow(icon: "plus", label: "Add project", separated: !projects.isEmpty, disabled: !store.isConnected) {
                    MobileScreensAddProject(store: store)
                }
            }
            MSSection {
                MSSectionLink(store: store, icon: "archivebox", label: "Archived chats", route: "Archive")
            }
            if uiMode == .advanced {
                MSSection {
                    MSSectionLink(store: store, icon: "folder.badge.gearshape", label: "Project settings", route: "Project settings")
                }
            }
        }
        .msPageChrome("Chats & projects")
    }
}

/// A project and its folder, each on one line. The path is cut in the middle: its two ends tell the folder.
private struct MSProjectRow<Destination: View>: View {
    let name: String
    let path: String
    var separated = false
    @ViewBuilder var destination: Destination
    @Environment(\.msMetrics) private var m

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator.row(icon: "folder") }
            NavigationLink { destination.modifier(MobileHidesDock()) } label: {
                HStack(spacing: MSMetrics.rowIconGap) {
                    Image(systemName: "folder").glyphFont(17).foregroundStyle(MStyle.fg)
                        .frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).textFont(MSType.body).foregroundStyle(MStyle.fg)
                            .multilineTextAlignment(.leading).textLines(1, large: 3)
                        Text(path).textFont(13, design: .monospaced).foregroundStyle(MStyle.muted)
                            .multilineTextAlignment(.leading).textLines(1).truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    MSChevron()
                }
                .padding(.horizontal, m.hPad)
                .padding(.vertical, m.vPad)
                .frame(minHeight: m.minRowDescribed)
                .contentShape(Rectangle())
            }
            .buttonStyle(MSPressStyle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(name), \(path)")
            .accessibilityAddTraits(.isButton)
        }
    }
}

/// Sections du mode avancé (plan, 3.2) : liens vers les pages existantes, inchangées.
struct MobileSettingsAdvancedSection: View {
    @Bindable var store: FondationStoreViewModel
    let title: String
    var body: some View {
        MSPage(spacing: 21) {
            switch title {
            case "Git & pull requests":
                MSSection {
                    MSSectionLink(store: store, icon: "arrow.triangle.branch", label: "Source control & issues", route: "Source control & issues",
                                  value: store.isConnected ? nil : MSOffline.label)
                    MSSectionLink(store: store, icon: "square.on.square", label: "Worktrees", route: "Worktrees",
                                  value: store.isConnected ? nil : MSOffline.label, separated: true)
                }
            case "Browser & devices":
                MSSection(info: "Agent browser access lives in Chat defaults. Device hosts and snapshots are set on the Mac.") {
                    MSSectionLink(store: store, icon: "globe", label: "Chat defaults", route: "Threads",
                                  value: store.isConnected ? nil : MSOffline.label)
                }
            case "Automations & bots":
                MSSection {
                    MSSectionLink(store: store, icon: "clock", label: "Scheduled tasks", route: "Scheduled tasks")
                    MSLinkRow(icon: "cpu", label: "Bots", separated: true) { MobileBotsList(store: store) }
                }
            default: // Data & storage
                MSSection {
                    MSSectionLink(store: store, icon: "internaldrive", label: "Client storage", route: "Client Storage")
                    MSSectionLink(store: store, icon: "cylinder", label: "Database", route: "Database Storage", separated: true)
                    MSSectionLink(store: store, icon: "arrow.clockwise", label: "Maintenance", route: "Maintenance",
                                  value: store.isConnected ? nil : MSOffline.label, separated: true)
                    MSSectionLink(store: store, icon: "stethoscope", label: "Crash reports", route: "Crash Reports", separated: true)
                }
            }
        }
        .msPageChrome(title)
    }
}

/// Settings > More > Advanced: the four advanced sections (Git & pull requests, Browser & devices,
/// Automations & bots, Data & storage) and Help, always reachable here whatever the interface mode.
struct MobileSettingsAdvancedHome: View {
    @Bindable var store: FondationStoreViewModel
    var body: some View {
        MSPage(spacing: 21) {
            MSSection {
                ForEach(Array(MSHomeIndex.advanced.enumerated()), id: \.element.id) { i, e in
                    MSSectionLink(store: store, icon: e.icon, label: e.title, route: e.target, separated: i > 0)
                }
            }
            MSSection {
                MSSectionLink(store: store, icon: "questionmark.circle", label: "Help", route: "Help")
            }
        }
        .msPageChrome("Advanced")
    }
}

/// Anciennes pages de groupe : leur titre ouvre la section qui reprend leur contenu.
enum MSLegacyRoutes {
    static func section(for title: String) -> String? {
        switch title {
        case "Workspace": "Projects"
        case "Security and login", "Account": "Fondation Account"
        case "Remote control": "Environments"
        case "Storage", "Diagnostics": "Data & storage"
        case "Data controls": "Projects"
        default: nil
        }
    }
}

/// Page « Database » : avertissement de stockage du démon (MSDatabaseStorageNotice), seul.
struct MobileDatabaseStoragePage: View {
    @Bindable var store: FondationStoreViewModel
    var body: some View {
        MSPage(spacing: 14) {
            MSDatabaseStorageNotice(store: store)
            MSNote("Nothing to do while this page is empty.")
        }
    }
}
