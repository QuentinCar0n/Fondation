import FondationKit
import SwiftUI

// Accueil des réglages iOS : en-tête centré avec boutons de verre (fermer, à propos), carte du compte,
// carte « Customize Fondation », un seul groupe d'icônes, puis « Log out ». Chaque ancienne page reste
// joignable, directement ou par une page de groupe (MSHubPage). Les couleurs passent par T3M (thèmes).

/// Mesures communes de l'accueil et des pages de groupe, alignées sur MSMetrics.hig : marges 16 pt,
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
struct MSHomeEntry: Identifiable, Hashable {
    let title: String
    let icon: String
    var route: String? = nil
    var keywords: [String] = []
    var id: String { title }
    var target: String { route ?? title }
}

enum MSHomeIndex {
    /// Groupe principal de l'accueil.
    static let main: [MSHomeEntry] = [
        .init(title: "General", icon: "gearshape", keywords: ["Language", "Project grouping", "Chat", "Thread rows", "Navigation tabs", "Keyboard"]),
        .init(title: "Notifications", icon: "bell"),
        .init(title: "Voice", icon: "waveform", keywords: ["Dictation", "Read aloud", "Speech"]),
        .init(title: "Appearance", icon: "paintbrush", keywords: ["Theme", "Claude", "Codex", "T3", "Color scheme", "Font"]),
        .init(title: "Workspace", icon: "folder", keywords: ["Projects", "Source control", "Worktrees", "Scheduled tasks", "Threads"]),
        .init(title: "Security and login", icon: "lock", keywords: ["Account", "Sign in", "Devices", "Passkey"]),
        .init(title: "Remote control", icon: "dot.radiowaves.left.and.right", route: "Environments", keywords: ["Environments", "Fondation Connect", "Machines"]),
        .init(title: "Storage", icon: "internaldrive", keywords: ["Client storage", "Database", "Caches"]),
        .init(title: "Data controls", icon: "tablecells", keywords: ["Archive", "Archived threads", "Auto-settle"]),
        .init(title: "Diagnostics", icon: "stethoscope", keywords: ["Maintenance", "Updates", "Labs", "About", "Crash"]),
    ]

    /// Toutes les pages finales, pour la recherche.
    static let leaves: [MSHomeEntry] = [
        .init(title: "Fondation Account", icon: "person.crop.circle"),
        .init(title: "Customize", icon: "slider.horizontal.3", keywords: ["Providers", "Skills", "MCP", "Connectors"]),
        .init(title: "Providers", icon: "sparkles", keywords: ["Claude", "Codex", "Accounts"]),
        .init(title: "Skills", icon: "wand.and.stars"),
        .init(title: "MCP servers", icon: "puzzlepiece.extension"),
        .init(title: "Memory", icon: "externaldrive.badge.icloud", keywords: ["Conversation backup", "Back up now", "GitHub", "Repository", "MEMORY.md", "Exclude from backup"]),
        .init(title: "Widgets", icon: "square.grid.2x2", keywords: ["Home Screen", "Templates", "Make your own widgets"]),
        .init(title: "Connectors", icon: "link", keywords: ["Email", "Calendar", "Contacts", "Reminders", "Passwords", "Health", "Finances", "Location"]),
        .init(title: "General", icon: "gearshape", keywords: ["Language", "Project grouping"]),
        .init(title: "Chat", icon: "bubble.left.and.bubble.right"),
        .init(title: "Thread rows", icon: "text.alignleft"),
        .init(title: "Navigation tabs", icon: "line.3.horizontal"),
        .init(title: "Keyboard", icon: "keyboard"),
        .init(title: "Notifications", icon: "bell"),
        .init(title: "Voice", icon: "waveform"),
        .init(title: "Appearance", icon: "paintbrush", keywords: ["Theme", "Claude", "Codex"]),
        .init(title: "Projects", icon: "folder"),
        .init(title: "Threads", icon: "text.bubble", keywords: ["Auto-settle"]),
        .init(title: "Scheduled tasks", icon: "clock"),
        .init(title: "Source control & issues", icon: "arrow.triangle.branch"),
        .init(title: "Worktrees", icon: "square.on.square"),
        .init(title: "Remote control", icon: "dot.radiowaves.left.and.right", route: "Environments", keywords: ["Environments"]),
        .init(title: "Storage", icon: "internaldrive"),
        .init(title: "Archive", icon: "archivebox", keywords: ["Archived threads"]),
        .init(title: "Maintenance", icon: "arrow.clockwise", keywords: ["Updates", "Keep awake"]),
        .init(title: "Labs", icon: "flask"),
        .init(title: "About", icon: "info.circle", keywords: ["Version", "Licenses"]),
    ]

    /// Recherche des réglages (T3 `filterSettingsSections`) : titre de la page, ses mots-clés et ceux de
    /// `MSSettingsSearchTerms`. Classement : titre qui commence par la requête, mot-clé égal ou qui commence
    /// par elle, puis simple contenu ; l'ordre de la liste départage.
    static func search(_ query: String) -> [MSHomeEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        guard !q.isEmpty else { return [] }
        func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        func rank(_ e: MSHomeEntry) -> Int? {
            let title = fold(e.title)
            let terms = (e.keywords + (MSSettingsSearchTerms.byPage[e.title] ?? [])).map(fold)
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
}

/// Accueil des réglages (remplace l'ancienne liste plate MSIndexList).
struct MobileSettingsHome: View {
    @Bindable var store: FondationStoreViewModel
    let query: String
    @State private var account = AccountStore.shared
    @State private var confirmLogOut = false
    @AppStorage("fondation.mobile.hiddenTabs") private var hiddenRaw = ""

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if q.isEmpty {
                    accountCard
                    customizeCard
                    overflow
                    MSHomeCard { rows(MSHomeIndex.main) }
                    if account.isSignedIn { logOutCard }
                } else {
                    results(q)
                }
            }
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(T3M.screen.ignoresSafeArea())
        .confirmationDialog("Log out of Fondation?", isPresented: $confirmLogOut, titleVisibility: .visible) {
            Button("Log out", role: .destructive) { Task { await account.signOut() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This iPhone stops using Fondation Connect until you sign in again. Local environments stay paired.")
        }
    }

    // ── Compte ──

    private var displayName: String {
        guard account.isSignedIn else { return "Sign in" }
        guard let p = account.profile else { return "Signed in" }
        return p.displayName.isEmpty ? (p.email.isEmpty ? "Signed in" : p.email) : p.displayName
    }

    private var initials: String {
        guard account.isSignedIn, let p = account.profile else { return "" }
        let base = p.displayName.isEmpty ? p.email : p.displayName
        return T3.monogram(base)
    }

    private var accountCard: some View {
        MobileScreensDetailLink(value: "Fondation Account") {
            HStack(spacing: MSHome.gap) {
                ZStack {
                    Circle().fill(T3M.primary.opacity(0.9))
                    if account.isSignedIn, let photo = account.avatarImage {
                        Image(decorative: photo, scale: 1).resizable().interpolation(.high).scaledToFill().clipShape(Circle())
                    } else if initials.isEmpty {
                        Image(systemName: "person.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.onPrimary)
                    } else {
                        Text(initials).font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.onPrimary)
                    }
                }
                .frame(width: 30, height: 30)
                Text("Account").font(.system(size: 17)).foregroundStyle(T3M.fg)
                Spacer(minLength: 8)
                Text(displayName).font(T3.status(16)).foregroundStyle(T3M.muted).lineLimit(1)
                MSChevron()
            }
            .padding(.horizontal, MSHome.hPad - 4)
            .frame(height: 58)
            .background(T3M.groupedCard, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Account, \(displayName)")
        .accessibilityAddTraits(.isButton)
    }

    private var customizeCard: some View {
        MobileScreensDetailLink(value: "Customize") {
            HStack(spacing: MSHome.gap) {
                Image(systemName: "slider.horizontal.3").font(.system(size: 19)).foregroundStyle(T3M.fg)
                    .frame(width: MSHome.iconWidth)
                Text("Customize Fondation").font(T3.heading(17, .semibold)).foregroundStyle(T3M.fg)
                Spacer(minLength: 8)
                MSChevron()
            }
            .padding(.horizontal, MSHome.hPad)
            .frame(height: 58)
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: MSHome.radius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Customize Fondation")
        .accessibilityHint("Connectors, memory, personality and more")
        .accessibilityAddTraits(.isButton)
    }

    private var logOutCard: some View {
        Button { confirmLogOut = true } label: {
            HStack(spacing: MSHome.gap) {
                Image(systemName: "rectangle.portrait.and.arrow.right").font(.system(size: 18)).frame(width: MSHome.iconWidth)
                Text("Log out").font(.system(size: 17))
                Spacer()
            }
            .foregroundStyle(T3M.danger)
            .padding(.horizontal, MSHome.hPad)
            .frame(height: MSHome.rowHeight + 4)
            .background(T3M.groupedCard, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Log out")
    }

    /// Onglets masqués (Navigation tabs) : restent joignables ici, comme avant.
    @ViewBuilder private var overflow: some View {
        let hidden = Set(hiddenRaw.split(separator: ",").map(String.init))
        let items = MobileNavigationTabsSettings.entries.filter { hidden.contains($0.id) }.map { MSHomeEntry(title: $0.id, icon: $0.icon) }
        if !items.isEmpty { MSHomeCard { rows(items) } }
    }

    // ── Lignes ──

    @ViewBuilder private func rows(_ items: [MSHomeEntry]) -> some View {
        ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
            if i > 0 { MSHomeSeparator() }
            MSHomeLinkRow(entry: item, enabled: enabled(item))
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
        if hits.isEmpty {
            VStack(spacing: 6) {
                Text("No results").font(.system(size: 18, weight: .semibold)).foregroundStyle(T3M.fg)
                Text("No settings match “\(q)”.").font(MSType.footnote).foregroundStyle(T3M.muted)
            }
            .frame(maxWidth: .infinity).padding(.top, 48)
        } else {
            MSHomeCard { rows(hits) }
        }
    }
}

/// Carte groupée de l'accueil (34 pt).
struct MSHomeCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(T3M.groupedCard)
            .clipShape(RoundedRectangle(cornerRadius: MSHome.radius, style: .continuous))
    }
}

struct MSHomeSeparator: View {
    var inset: CGFloat = MSHome.separatorInset
    var body: some View {
        Rectangle().fill(T3M.fg.opacity(0.08)).frame(height: 0.5).padding(.leading, inset)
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
            Image(systemName: icon).font(.system(size: 19, weight: .regular)).foregroundStyle(T3M.fg)
                .frame(width: MSHome.iconWidth)
            Text(title).font(.system(size: 17)).foregroundStyle(T3M.fg).lineLimit(1)
            Spacer(minLength: 8)
            if let value {
                Text(value).font(T3.status(16)).foregroundStyle(valueColor ?? T3M.muted).lineLimit(1)
            }
            MSChevron()
        }
        .padding(.horizontal, MSHome.hPad)
        .frame(height: MSHome.rowHeight)
        .contentShape(Rectangle())
    }
}

/// Icône pleine et colorée façon app (page Customize).
struct MSAppIcon: View {
    let symbol: String
    let color: Color
    var body: some View {
        Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(
                LinearGradient(colors: [color.mix(with: .white, by: 0.18), color], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .symbolRenderingMode(.hierarchical)
    }
}

// MARK: - Pages de groupe

/// Lien d'une page de groupe vers une page existante (MobileSettingsPage).
struct MSHubLink: Identifiable {
    let title: String
    let icon: String
    var route: String? = nil
    var value: String? = nil
    var enabled = true
    var id: String { title }
}

/// Page de groupe : sections de liens dans des cartes 34 pt.
struct MSHubPage: View {
    @Bindable var store: FondationStoreViewModel
    let sections: [(String?, [MSHubLink])]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(Array(sections.enumerated()), id: \.offset) { _, s in
                    VStack(alignment: .leading, spacing: 8) {
                        if let t = s.0 { MSHeader(t) }
                        MSHomeCard {
                            ForEach(Array(s.1.enumerated()), id: \.element.id) { i, l in
                                if i > 0 { MSHomeSeparator() }
                                NavigationLink {
                                    MobileSettingsPage(store: store, title: l.route ?? l.title).modifier(MobileHidesDock())
                                } label: {
                                    MSHomeRowLabel(icon: l.icon, title: l.title, value: l.value ?? (l.enabled ? nil : MSOffline.label))
                                }
                                .buttonStyle(MSPressStyle())
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel([l.title, l.value ?? (l.enabled ? nil : MSOffline.label)].compactMap { $0 }.joined(separator: ", "))
                                .accessibilityAddTraits(.isButton)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(T3M.screen.ignoresSafeArea())
    }
}

/// Pages de groupe de l'accueil.
struct MobileSettingsHubs {
    @MainActor
    static func sections(_ title: String, store: FondationStoreViewModel) -> [(String?, [MSHubLink])]? {
        let live = store.isConnected
        switch title {
        case "Workspace":
            return [(nil, [MSHubLink(title: "Projects", icon: "folder"),
                           MSHubLink(title: "Threads", icon: "text.bubble", enabled: live),
                           MSHubLink(title: "Scheduled tasks", icon: "clock")]),
                    ("Code", [MSHubLink(title: "Source control & issues", icon: "arrow.triangle.branch", enabled: live),
                              MSHubLink(title: "Worktrees", icon: "square.on.square", enabled: live)])]
        case "Security and login":
            return [(nil, [MSHubLink(title: "Fondation Account", icon: "person.crop.circle",
                                     value: MobileAccountPresentation.settingsValue(AccountStore.shared))]),
                    ("Access", [MSHubLink(title: "Remote control", icon: "dot.radiowaves.left.and.right", route: "Environments")])]
        case "Storage":
            return [(nil, [MSHubLink(title: "Client storage", icon: "internaldrive", route: "Client Storage"),
                           MSHubLink(title: "Database", icon: "cylinder", route: "Database Storage")])]
        case "Data controls":
            return [(nil, [MSHubLink(title: "Archived threads", icon: "archivebox", route: "Archive"),
                           MSHubLink(title: "Auto-settle and threads", icon: "text.bubble", route: "Threads", enabled: live)])]
        case "Diagnostics":
            return [(nil, [MSHubLink(title: "Crash reports", icon: "stethoscope", route: "Crash Reports"),
                           MSHubLink(title: "Maintenance", icon: "arrow.clockwise", enabled: live),
                           MSHubLink(title: "Labs", icon: "flask")]),
                    (nil, [MSHubLink(title: "About", icon: "info.circle")])]
        default:
            return nil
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
