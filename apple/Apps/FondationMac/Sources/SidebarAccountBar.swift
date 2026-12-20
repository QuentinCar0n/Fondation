import AppKit
import FondationKit
import SwiftUI
#if DEBUG
import ImageIO
import UniformTypeIdentifiers
#endif

// Barre de compte en pied de sidebar (Claude, ChatGPT, Linear) : photo ou initiales sur toute la
// largeur, nom, e-mail masqué, chevron. Un clic ouvre un menu maison au-dessus de la barre
// (carte d'identité, raccourcis, apparence, déconnexion). L'état de santé (mémoire, fournisseurs,
// mise à jour) n'est plus dans la barre : il a sa ligne au-dessus des icônes (SidebarHealthFooter).
//
// Le profil vient du cache disque (AccountStore.restoreSnapshot) puis d'un `reload()` lancé par la
// barre elle-même : sans lui, la barre restait sur « Fondation account » tant que la page de
// réglages du compte n'avait pas été ouverte.

/// Ce que la barre et son menu affichent, sans dépendre du store (aussi utilisé par les captures).
struct SidebarAccountSummary {
    enum State: Equatable { case loading, signedOut, pending, signedIn, unavailable }
    /// Pastille sur l'avatar : en ligne, en attente d'approbation, hors ligne, rien.
    enum Presence: Equatable { case online, pending, offline, none }

    var state: State
    var name: String = ""
    var detail: String = ""
    var email: String = ""
    var initials: String = ""
    var seed: String = ""
    var image: CGImage?
    var approvalCode: String?
    var presence: Presence = .none
    /// Session présente mais profil pas encore lu : la barre montre un squelette, jamais « ? ».
    var profileLoading = false
    var deviceName: String = ""
    var machinesOnline = 0
    var machinesTotal = 0
    /// Offre du compte ("Ultra"), vide quand le profil n'en donne pas.
    var plan: String = ""
    /// Compte illisible (Trousseau verrouillé, build sans droit d'accès) : explication et choix.
    var unavailableExplanation: String = ""
    var canStartOver = false

    /// Initiales exploitables (le store renvoie « ? » sans nom ni e-mail).
    var hasInitials: Bool { !initials.isEmpty && initials != "?" }

    @MainActor
    static func of(_ account: AccountStore?, profileLoading: Bool = false) -> SidebarAccountSummary {
        guard let account else { return SidebarAccountSummary(state: .loading) }
        if let why = account.unavailable {
            // Pas « Sign in » : la session enregistrée est gardée, seul le Trousseau est illisible.
            // Le dernier profil connu reste affiché, estompé.
            let p = account.cachedProfile
            let display = p?.displayName.trimmingCharacters(in: .whitespaces) ?? ""
            var s = SidebarAccountSummary(state: .unavailable, name: display.isEmpty ? "Account unavailable" : display,
                                          detail: why.shortLabel)
            s.email = (p?.email).map(compactMasked) ?? ""
            s.seed = p?.id ?? ""
            s.image = account.cachedAvatarImage
            s.initials = p.map { AccountAvatarInitials.from(name: $0.displayName, email: $0.email) } ?? ""
            s.deviceName = account.deviceName
            s.presence = .offline
            s.unavailableExplanation = why.explanation
            s.canStartOver = why.allowsStartOver
            return s
        }
        guard account.isSignedIn else {
            #if DEBUG
            if account.isEphemeralBuild {
                return SidebarAccountSummary(state: .signedOut, name: "Dev build: account not persisted",
                                             detail: "Ad-hoc signature: the account lives in memory until quit")
            }
            #endif
            return SidebarAccountSummary(state: .signedOut, name: "Sign in", detail: "Sync across your devices")
        }
        let p = account.profile
        let email = p?.email.trimmingCharacters(in: .whitespaces) ?? ""
        let display = p?.displayName.trimmingCharacters(in: .whitespaces) ?? ""
        let local = email.split(separator: "@").first.map(String.init) ?? ""
        let pending = !account.isApproved
        var s = SidebarAccountSummary(state: pending ? .pending : .signedIn)
        s.email = email.isEmpty ? "" : compactMasked(email)
        s.seed = p?.id ?? account.session?.accountID ?? ""
        s.image = account.avatarImage
        s.initials = account.avatarInitials
        s.deviceName = account.deviceName
        s.machinesOnline = account.hosts.filter(\.online).count
        s.machinesTotal = account.hosts.count
        s.plan = p?.plan?.trimmingCharacters(in: .whitespaces) ?? ""
        if p == nil {
            s.profileLoading = profileLoading
            s.name = "Fondation account"
            s.detail = profileLoading ? "Loading profile…" : "Profile unavailable offline"
        } else {
            s.name = !display.isEmpty ? display : (!local.isEmpty ? local : "Fondation account")
            s.detail = s.email.isEmpty ? "Signed in" : s.email
        }
        if pending {
            s.detail = "Waiting for approval"
            s.approvalCode = p?.device.approvalCode ?? account.session?.approvalCode
            s.presence = .pending
        } else {
            s.presence = account.errorMessage == nil && p != nil ? .online : .offline
        }
        return s
    }

    /// E-mail masqué comme dans les réglages (« a•••@example.com »), trois points fixes.
    static func compactMasked(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@") else { return ProviderAccountEmail.masked(email) }
        return String(email[..<at].prefix(1)) + "•••" + email[at...]
    }
}

/// Limite principale pour la ligne Usage du menu (lue dans le cache, jamais sur le réseau).
struct SidebarUsageGlance: Equatable {
    var label: String
    var remaining: Int

    @MainActor
    static func cached(base: URL?) -> SidebarUsageGlance? {
        guard let base, let report = MacLimitsLoader.cached(base: base) else { return nil }
        for pool in report.pools where pool.sameAccountAs == nil {
            guard let acct = pool.accounts.first(where: { $0.error == nil && !$0.windows.isEmpty }) else { continue }
            let remaining = acct.windows.map(\.remaining).min() ?? 100
            return SidebarUsageGlance(label: pool.label, remaining: remaining)
        }
        return nil
    }
}

// MARK: - Barre

struct SidebarAccountBar: View {
    @Environment(\.colorScheme) private var scheme
    /// Ouvre les réglages, sur une page précise ou la dernière ouverte (nil).
    let openSettings: (SettingsPage?) -> Void
    let openUsage: () -> Void
    /// Apparence courante ("light", "dark", "system") et son réglage, pour le menu.
    var appearance: String = "system"
    var setAppearance: (String) -> Void = { _ in }
    /// Serveur dont les limites en cache alimentent la ligne Usage du menu.
    var limitsBase: URL?

    @State private var account: AccountStore? = AccountStore.isSharedLoaded ? AccountStore.shared : nil
    @State private var hover = false
    @State private var menuOpen = false
    @State private var confirmSignOut = false
    @State private var barWidth: CGFloat = 240
    @State private var profileLoading = false
    @State private var lastRefresh: Date?
    /// Limite la plus entamée, lue dans le cache des limites dès le premier rendu.
    @State private var gauge: SidebarLimitGauge?
    @State private var lastLimitsRead: Date?
    /// Onglet de la page Usage (même clé que UsagePage) : le clic sur l'anneau ouvre Limits.
    @AppStorage("activity.usage.tab") private var usageTab = "limits"

    init(openSettings: @escaping (SettingsPage?) -> Void, openUsage: @escaping () -> Void,
         appearance: String = "system", setAppearance: @escaping (String) -> Void = { _ in }, limitsBase: URL? = nil) {
        self.openSettings = openSettings
        self.openUsage = openUsage
        self.appearance = appearance
        self.setAppearance = setAppearance
        self.limitsBase = limitsBase
        _gauge = State(initialValue: SidebarLimitGauge.cached(base: limitsBase))
    }

    var body: some View {
        let summary = SidebarAccountSummary.of(account, profileLoading: profileLoading)
        Button { tapped(summary) } label: {
            SidebarAccountBarLabel(summary: summary, hover: hover, open: menuOpen, gauge: gauge)
        }
        .buttonStyle(SidebarAccountBarButtonStyle())
        .onHover { h in withAnimation(.easeOut(duration: 0.18)) { hover = h } }
        .disabled(summary.state == .loading)
        .help(summary.state == .signedOut ? "Sign in to Fondation" : "Account")
        .accessibilityLabel(accessibility(summary))
        .accessibilityHint(summary.state == .signedOut ? "Opens account settings" : "Shows the account menu")
        // Anneau des limites : sa propre zone de clic, posée sur l'anneau que dessine la barre.
        .overlay(alignment: .trailing) {
            SidebarLimitRingButton(gauge: gauge) { usageTab = "limits"; openUsage() }
                .padding(.trailing, SidebarAccountBarLabel.ringInset)
        }
        .background(GeometryReader { g in Color.clear.onAppear { barWidth = g.size.width }.onChange(of: g.size.width) { _, w in barWidth = w } })
        .fPopover(isPresented: $menuOpen, id: "sidebar-account-menu", placement: .aboveLeading, gap: 6) {
            if summary.state == .unavailable {
                SidebarAccountUnavailableCard(summary: summary, width: max(260, barWidth),
                                              retrying: account?.rechecking ?? false,
                                              retry: { Task { await account?.retryUnavailable() } },
                                              startOver: { if account?.startOver() == true { menuOpen = false } },
                                              dismiss: { menuOpen = false })
            } else {
                SidebarAccountMenu(summary: summary, width: max(260, barWidth), appearance: appearance,
                                   usage: SidebarUsageGlance.cached(base: limitsBase),
                                   setAppearance: setAppearance, dismiss: { menuOpen = false }, run: run)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, 8)
        // Lecture du Trousseau hors du fil principal ; le profil en cache s'affiche aussitôt,
        // puis la barre lit le profil à jour (nom, photo) elle-même.
        .task {
            if account == nil { account = await AccountStore.loadShared() }
            await refreshProfile()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshProfile() }
            Task { await refreshLimits() }
        }
        // Limites : le cache d'abord (déjà affiché), puis le serveur toutes les 5 minutes.
        .task(id: limitsBase) {
            gauge = SidebarLimitGauge.cached(base: limitsBase)
            lastLimitsRead = nil
            while !Task.isCancelled {
                await refreshLimits()
                try? await Task.sleep(for: .seconds(300))
            }
        }
        .confirmationDialog("Sign out of Fondation?", isPresented: $confirmSignOut) {
            Button("Sign out", role: .destructive) { Task { await account?.signOut() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This Mac stops using Fondation Connect until you sign in again. Local environments keep working.")
        }
    }

    /// Limites relues au plus toutes les minutes ; le rapport du serveur (son propre cache) remplace
    /// le cache local, et une panne garde l'anneau sur les derniers chiffres connus.
    private func refreshLimits() async {
        guard let base = limitsBase else { gauge = nil; return }
        if let last = lastLimitsRead, Date().timeIntervalSince(last) < 60 { return }
        lastLimitsRead = Date()
        _ = await MacLimitsLoader.loadRemembering(base: base, fresh: false) { report in
            if let g = SidebarLimitGauge.from(report) { gauge = g }
        }
    }

    /// Profil à jour au lancement puis au retour dans l'app, au plus toutes les 5 minutes.
    private func refreshProfile() async {
        guard let a = account, a.isSignedIn else { return }
        if a.profile != nil, let last = lastRefresh, Date().timeIntervalSince(last) < 300 { return }
        lastRefresh = Date()
        profileLoading = a.profile == nil
        await a.reload()
        profileLoading = false
    }

    private func accessibility(_ s: SidebarAccountSummary) -> String {
        switch s.state {
        case .loading: "Account"
        case .signedOut: "Sign in to Fondation"
        case .pending: "Account, \(s.name), waiting for approval"
        case .unavailable: "Account unavailable, \(s.detail)"
        case .signedIn: s.plan.isEmpty ? "Account, \(s.name)" : "Account, \(s.name), \(s.plan)"
        }
    }

    private func tapped(_ s: SidebarAccountSummary) {
        switch s.state {
        case .loading: return
        case .signedOut: openSettings(.connect)
        case .pending, .signedIn, .unavailable: withAnimation(.easeOut(duration: 0.15)) { menuOpen.toggle() }
        }
    }

    private func run(_ item: SidebarAccountMenu.Item) {
        menuOpen = false
        switch item {
        case .account: openSettings(.connect)
        case .machines: openSettings(.environments)
        case .usage: openUsage()
        case .settings: openSettings(nil)
        case .signOut: confirmSignOut = true
        }
    }
}

/// Fond de la barre : survol et pression en 0,18 s, liseré clair en haut au survol (mode sombre).
struct SidebarAccountBarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Contenu de la barre : une ligne fine, avatar 20, « Nom · Offre », chevron, puis l'anneau des
/// limites au bord droit (dessiné ici pour les captures ; la barre pose sa zone de clic dessus).
struct SidebarAccountBarLabel: View {
    @Environment(\.colorScheme) private var scheme
    let summary: SidebarAccountSummary
    var hover = false
    var open = false
    var gauge: SidebarLimitGauge?
    var showsRing = true

    /// Retrait de l'anneau depuis le bord droit de la barre.
    static let ringInset: CGFloat = 5

    private var lit: Bool { (hover || open) && summary.state != .loading }

    var body: some View {
        HStack(spacing: 8) {
            SidebarAccountAvatar(summary: summary, size: 20, showPresence: false)
                .opacity(summary.state == .unavailable ? 0.5 : 1)
            if summary.state == .loading || summary.profileLoading {
                SkeletonLine(width: 96, height: 9)
            } else {
                HStack(spacing: 5) {
                    title
                        .lineLimit(1).truncationMode(.tail)
                    Image(systemName: summary.state == .signedOut ? "arrow.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(FStyle.fg(scheme).opacity(lit ? 0.75 : 0.4))
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
            }
            Spacer(minLength: 6)
            if showsRing {
                SidebarLimitRing(gauge: gauge).frame(width: 24, height: 24)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, Self.ringInset)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(FStyle.fg(scheme).opacity(open ? (scheme == .dark ? 0.08 : 0.07) : (lit ? (scheme == .dark ? 0.055 : 0.05) : 0)))
        )
        .overlay(
            // Liseré intérieur : lumière qui accroche le haut de la surface.
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.07 : 0.5), .clear],
                                             startPoint: .top, endPoint: .center), lineWidth: 0.5)
                .opacity(lit ? 1 : 0)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// Nom en poids principal, puis l'offre (ou l'attente d'approbation) en couleur secondaire.
    private var title: Text {
        let name = Text(summary.name).font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme))
        switch summary.state {
        case .pending:
            return name + Text(" · Pending").font(.system(size: 13)).foregroundStyle(FondationPalette.amber)
        case .unavailable:
            let dimmed = Text(summary.name).font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.fg(scheme).opacity(0.5))
            return summary.name == "Account unavailable" ? dimmed
                : dimmed + Text(" · Unavailable").font(.system(size: 13)).foregroundStyle(FondationPalette.amber)
        case .signedIn where !summary.plan.isEmpty:
            return name + Text(" · \(summary.plan)").font(.system(size: 13)).foregroundStyle(FStyle.fg(scheme).opacity(0.5))
        default:
            return name
        }
    }
}

/// Avatar : photo, sinon initiales sur teinte stable, sinon silhouette neutre ; anneau de 1 pt et
/// pastille de présence en bas à droite.
struct SidebarAccountAvatar: View {
    @Environment(\.colorScheme) private var scheme
    let summary: SidebarAccountSummary
    let size: CGFloat
    var showPresence = true

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            base
                .frame(width: size, height: size)
                .overlay(Circle().strokeBorder(FStyle.fg(scheme).opacity(scheme == .dark ? 0.14 : 0.10), lineWidth: 1))
            if showPresence, let c = presenceColor {
                let d = max(7, (size * 0.3).rounded())
                Circle().fill(c)
                    .frame(width: d, height: d)
                    .overlay(Circle().strokeBorder(FStyle.sidebarOpaque(scheme), lineWidth: 1.5))
                    .offset(x: 1, y: 1)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var base: some View {
        if summary.state == .loading {
            Circle().fill(FStyle.fg(scheme).opacity(0.07))
        } else if summary.state != .signedOut, summary.image != nil || (summary.hasInitials && !summary.profileLoading) {
            AccountAvatarBadge(image: summary.image, initials: summary.initials, seed: summary.seed, size: size)
        } else {
            ZStack {
                Circle().fill(FStyle.fg(scheme).opacity(scheme == .dark ? 0.09 : 0.06))
                Image(systemName: "person.fill")
                    .font(.system(size: size * 0.44))
                    .foregroundStyle(FStyle.fg(scheme).opacity(0.45))
                    .offset(y: size * 0.04)
            }
            .clipShape(Circle())
        }
    }

    private var presenceColor: Color? {
        switch summary.presence {
        case .online: FStyle.done
        case .pending: FondationPalette.amber
        case .offline: FStyle.fg(scheme).opacity(0.35)
        case .none: nil
        }
    }
}

private struct SkeletonLine: View {
    @Environment(\.colorScheme) private var scheme
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(FStyle.fg(scheme).opacity(0.08))
            .frame(width: width, height: height)
    }
}

// MARK: - Compte indisponible

/// Au clic sur la barre quand le Trousseau est illisible : pourquoi, Réessayer, et « Start over »
/// seulement quand la cause ne peut pas disparaître seule. Rien n'est effacé ici.
struct SidebarAccountUnavailableCard: View {
    @Environment(\.colorScheme) private var scheme
    let summary: SidebarAccountSummary
    let width: CGFloat
    var retrying = false
    var retry: () -> Void
    var startOver: () -> Void
    var dismiss: () -> Void
    @State private var confirmStartOver = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                SidebarAccountAvatar(summary: summary, size: 32, showPresence: false).opacity(0.5)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Account unavailable").font(.system(size: 13, weight: .semibold)).foregroundStyle(FStyle.textStrong(scheme))
                    if summary.name != "Account unavailable" {
                        Text(summary.email.isEmpty ? summary.name : "\(summary.name) · \(summary.email)")
                            .font(.system(size: 11)).foregroundStyle(FStyle.fg(scheme).opacity(0.45)).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            Text(summary.unavailableExplanation)
                .font(.system(size: 12)).foregroundStyle(FStyle.fg(scheme).opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(retrying ? "Checking…" : "Try again", action: retry)
                    .disabled(retrying)
                    .keyboardShortcut(.defaultAction)
                if summary.canStartOver {
                    Button("Start over…") { confirmStartOver = true }
                }
                Spacer(minLength: 0)
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: width, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(scheme == .dark ? FStyle.hex(0x161616) : FStyle.hex(0xFFFFFF)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(scheme == .dark ? .white.opacity(0.09) : .black.opacity(0.09), lineWidth: 0.5))
        .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.12), radius: 24, y: 12)
        .onKeyPress(.escape) { dismiss(); return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Account unavailable")
        .confirmationDialog("Start over on this Mac?", isPresented: $confirmStartOver) {
            Button("Start over", role: .destructive, action: startOver)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This Mac gets a new identity and you sign in again. It then needs approval from one of your other devices.")
        }
    }
}

// MARK: - Menu

/// Menu du compte, posé au-dessus de la barre (largeur de la barre, 260 pt au moins) :
/// carte d'identité, raccourcis, apparence, puis déconnexion. Flèches, Retour et Échap au clavier.
struct SidebarAccountMenu: View {
    enum Item: Int, CaseIterable { case account, machines, usage, settings, signOut }

    @Environment(\.colorScheme) private var scheme
    let summary: SidebarAccountSummary
    let width: CGFloat
    var appearance: String
    var usage: SidebarUsageGlance?
    var setAppearance: (String) -> Void
    var dismiss: () -> Void
    var run: (Item) -> Void
    /// Ligne surlignée (survol ou clavier). Réglable pour les captures.
    @State var highlighted: Item?
    @FocusState private var focused: Bool
    /// Simple interface: Account, Usage, Settings, Sign out. Machines lives in Account (Computers),
    /// Appearance in Settings > General (docs/ui-simplification/PLAN.md 2.1).
    @UIModeSetting private var uiMode

    /// Rows in display order, for the keyboard.
    private var items: [Item] { uiMode == .advanced ? Item.allCases : [.account, .usage, .settings, .signOut] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            identity
            hairline
            VStack(spacing: 0) {
                row(.account, symbol: "person.crop.circle", title: uiMode == .advanced ? "Account settings" : "Account")
                if uiMode == .advanced {
                    row(.machines, symbol: "server.rack", title: "Computers") { machinesTrailing }
                }
                row(.usage, symbol: "gauge.with.dots.needle.33percent", title: "Usage") { usageTrailing }
                row(.settings, symbol: "gearshape", title: "Settings") { shortcut("⌘,") }
            }
            .padding(6)
            hairline
            if uiMode == .advanced {
                appearanceRow.padding(6)
                hairline
            }
            row(.signOut, symbol: "rectangle.portrait.and.arrow.right", title: "Sign out…", destructive: true)
                .padding(6)
        }
        .frame(width: width)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(edge, lineWidth: 0.5))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.06 : 0), .clear], startPoint: .top, endPoint: .init(x: 0.5, y: 0.2)), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.12), radius: 24, y: 12)
        .shadow(color: .black.opacity(scheme == .dark ? 0.3 : 0.06), radius: 2, y: 1)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.return) { if let h = highlighted { run(h) }; return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Account menu")
    }

    private var surface: Color { scheme == .dark ? FStyle.hex(0x161616) : FStyle.hex(0xFFFFFF) }
    private var edge: Color { scheme == .dark ? .white.opacity(0.09) : .black.opacity(0.09) }
    private var hairline: some View { Rectangle().fill(edge).frame(height: 0.5) }
    private var muted: Color { FStyle.fg(scheme).opacity(0.55) }

    private func move(_ d: Int) {
        let all = items
        let i = highlighted.flatMap { all.firstIndex(of: $0) }.map { $0 + d } ?? (d > 0 ? 0 : all.count - 1)
        highlighted = all[(i + all.count) % all.count]
    }

    // Carte d'identité : avatar 32, nom, e-mail masqué, puis cette machine et son état.
    private var identity: some View {
        HStack(alignment: .center, spacing: 12) {
            SidebarAccountAvatar(summary: summary, size: 32, showPresence: false)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.name)
                    .font(.system(size: 13, weight: .semibold)).tracking(-0.1)
                    .foregroundStyle(FStyle.textStrong(scheme)).lineLimit(1)
                if !summary.email.isEmpty {
                    Text(summary.email).font(.system(size: 11)).foregroundStyle(muted).lineLimit(1)
                }
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 6, height: 6)
                    Text(statusText).font(.system(size: 11)).foregroundStyle(muted).lineLimit(1)
                }
                .padding(.top, 2)
                .help(summary.deviceName)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
    }

    private var statusColor: Color {
        switch summary.presence {
        case .online: FStyle.done
        case .pending: FondationPalette.amber
        case .offline, .none: FStyle.fg(scheme).opacity(0.35)
        }
    }

    private var statusText: String {
        switch summary.presence {
        case .online: return "This Mac · Connected"
        case .pending: return summary.approvalCode.map { "Approve with code \($0)" } ?? "Approve from another device"
        case .offline, .none: return "This Mac · Offline"
        }
    }

    @ViewBuilder private var machinesTrailing: some View {
        if summary.machinesTotal > 0 {
            Text(summary.machinesOnline == 0 ? "None online" : "\(summary.machinesOnline) online")
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(muted)
        }
    }

    @ViewBuilder private var usageTrailing: some View {
        if let u = usage {
            HStack(spacing: 6) {
                ZStack(alignment: .leading) {
                    Capsule().fill(FStyle.fg(scheme).opacity(0.10))
                    Capsule().fill(usageTint(u.remaining)).frame(width: max(2, 32 * CGFloat(u.remaining) / 100))
                }
                .frame(width: 32, height: 4)
                Text("\(u.remaining)%").font(.system(size: 11)).monospacedDigit().foregroundStyle(muted)
            }
            .help("\(u.label): \(u.remaining)% left")
        } else {
            shortcut("⌘U")
        }
    }

    private func usageTint(_ r: Int) -> Color {
        r < 15 ? FStyle.removed : (r < 35 ? FondationPalette.amber : FStyle.fg(scheme).opacity(0.6))
    }

    private func shortcut(_ s: String) -> some View {
        Text(s).font(.system(size: 11)).foregroundStyle(FStyle.fg(scheme).opacity(0.4))
    }

    private func row(_ item: Item, symbol: String, title: String, destructive: Bool = false) -> some View {
        row(item, symbol: symbol, title: title, destructive: destructive) { EmptyView() }
    }

    private func row<T: View>(_ item: Item, symbol: String, title: String, destructive: Bool = false,
                              @ViewBuilder trailing: () -> T) -> some View {
        let on = highlighted == item
        let tint: Color = destructive ? FStyle.removed.opacity(on ? 1 : 0.85) : (on ? FStyle.textStrong(scheme) : FStyle.text(scheme))
        return Button { run(item) } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(destructive ? tint : FStyle.fg(scheme).opacity(on ? 0.85 : 0.6))
                    .frame(width: 16)
                Text(title).font(.system(size: 13)).foregroundStyle(tint)
                Spacer(minLength: 8)
                trailing()
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(destructive ? FStyle.removed.opacity(on ? 0.12 : 0) : FStyle.fg(scheme).opacity(on ? (scheme == .dark ? 0.08 : 0.06) : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) {
                if h { highlighted = item } else if highlighted == item { highlighted = nil }
            }
        }
    }

    /// Apparence en un clic : clair, sombre, système.
    private var appearanceRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "paintpalette")
                .font(.system(size: 13)).foregroundStyle(FStyle.fg(scheme).opacity(0.6)).frame(width: 16)
            Text("Appearance").font(.system(size: 13)).foregroundStyle(FStyle.text(scheme))
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                ForEach([("light", "sun.max", "Light"), ("dark", "moon", "Dark"), ("system", "circle.lefthalf.filled", "System")], id: \.0) { m in
                    let on = appearance == m.0
                    Button { setAppearance(m.0) } label: {
                        Image(systemName: m.1)
                            .font(.system(size: 11, weight: on ? .semibold : .regular))
                            .foregroundStyle(FStyle.fg(scheme).opacity(on ? 0.95 : 0.5))
                            .frame(width: 24, height: 20)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(on ? (scheme == .dark ? Color.white.opacity(0.12) : Color.white) : .clear)
                                    .shadow(color: .black.opacity(on && scheme == .light ? 0.12 : 0), radius: 1, y: 0.5)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(m.2)
                    .accessibilityLabel("\(m.2) appearance")
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(FStyle.fg(scheme).opacity(scheme == .dark ? 0.06 : 0.05)))
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
    }
}

// MARK: - Ligne d'état du pied

/// Ligne fine au-dessus des icônes du pied, seulement quand une action est attendue (mémoire,
/// fournisseur à configurer, mise à jour, connexion) : point teinté, phrase courte, actions à droite.
struct SidebarStatusBanner<Trailing: View>: View {
    @Environment(\.colorScheme) private var scheme
    let tint: Color
    let title: String
    var pulse = false
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(tint).frame(width: 6, height: 6)
                .shadow(color: tint.opacity(pulse ? 0.6 : 0), radius: 3)
                .phaseAnimator(pulse ? [1.0, 0.45] : [1.0]) { dot, o in dot.opacity(o) } animation: { _ in .easeInOut(duration: 1.4) }
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(FStyle.textStrong(scheme).opacity(0.9))
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            HStack(spacing: 0) { trailing() }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(scheme == .dark ? 0.09 : 0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(tint.opacity(scheme == .dark ? 0.22 : 0.26), lineWidth: 0.5))
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// Action texte d'une ligne d'état (Retry, Set up, Restart).
struct SidebarStatusAction: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(FStyle.fg(scheme).opacity(hover ? 1 : 0.75))
                .padding(.horizontal, 8).frame(height: 20)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(FStyle.fg(scheme).opacity(hover ? 0.10 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .lineLimit(1).fixedSize()
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

/// Fermeture discrète (x) d'une ligne d'état.
struct SidebarStatusClose: View {
    @Environment(\.colorScheme) private var scheme
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                .foregroundStyle(FStyle.fg(scheme).opacity(hover ? 0.8 : 0.45))
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

// MARK: - Captures (Debug)

#if DEBUG
/// FONDATION_RENDER_ACCOUNT_BAR=<dossier> : rend le pied de sidebar et le menu du compte en PNG
/// (220, 256, 320 pt, clair et sombre, chaque état), puis quitte. Aucune donnée réelle : un
/// compte fictif, jamais le Trousseau.
enum SidebarAccountBarSnapshots {
    @MainActor static func runIfRequested() {
        SidebarLimitRingSnapshots.runIfRequested() // inert without FONDATION_RENDER_ACCOUNT_RING
        runUIModeIfRequested() // inert without FONDATION_RENDER_UI_MODE
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_ACCOUNT_BAR"] else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let photo = makePhoto()
        var signedIn = SidebarAccountSummary(state: .signedIn, name: "Alex Martin", detail: "a•••@example.com", email: "a•••@example.com",
                                             initials: "AM", seed: "acct-alex", presence: .online, deviceName: "Alex's MacBook Pro",
                                             machinesOnline: 2, machinesTotal: 3)
        signedIn.image = photo
        var initials = signedIn
        initials.image = nil
        var pending = initials
        pending.state = .pending
        pending.detail = "Waiting for approval"
        pending.presence = .pending
        pending.approvalCode = "482-913"
        let signedOut = SidebarAccountSummary(state: .signedOut, name: "Sign in", detail: "Sync across your devices")
        var loadingProfile = SidebarAccountSummary(state: .signedIn, name: "Fondation account", detail: "Loading profile…")
        loadingProfile.profileLoading = true
        let states: [(String, SidebarAccountSummary, Bool)] = [
            ("photo", signedIn, false), ("initials", initials, false), ("pending", pending, false),
            ("signed-out", signedOut, false), ("health-issue", initials, true), ("loading-profile", loadingProfile, false),
        ]
        for scheme in [ColorScheme.dark, .light] {
            let tag = scheme == .dark ? "dark" : "light"
            for w in [220, 256, 320] {
                for (name, s, issue) in states {
                    write(Footer(summary: s, issue: issue, hover: false).frame(width: CGFloat(w)), scheme, out.appendingPathComponent("footer-\(name)-\(w)-\(tag).png"))
                }
                write(Footer(summary: initials, issue: false, hover: true).frame(width: CGFloat(w)), scheme, out.appendingPathComponent("footer-hover-\(w)-\(tag).png"))
                write(MenuShot(summary: signedIn, width: CGFloat(w)), scheme, out.appendingPathComponent("menu-photo-\(w)-\(tag).png"))
            }
            // Simple and advanced interface, side by side (docs/ui-simplification, lot 4).
            let saved = UserDefaults.standard.string(forKey: UIMode.defaultsKey)
            for mode in UIMode.allCases {
                UIMode.current = mode
                write(MenuShot(summary: signedIn, width: 256), scheme, out.appendingPathComponent("menu-\(mode.rawValue)-256-\(tag).png"))
                write(Footer(summary: initials, issue: false, hover: false).frame(width: 256), scheme, out.appendingPathComponent("footer-\(mode.rawValue)-256-\(tag).png"))
            }
            UserDefaults.standard.set(saved, forKey: UIMode.defaultsKey)
            write(MenuShot(summary: pending, width: 256), scheme, out.appendingPathComponent("menu-pending-256-\(tag).png"))
            write(MenuShot(summary: initials, width: 256, usage: nil, highlighted: .signOut), scheme, out.appendingPathComponent("menu-initials-signout-256-\(tag).png"))
        }
        print("account bar snapshots written to \(out.path)")
        exit(0)
    }

    @MainActor private static func write<V: View>(_ view: V, _ scheme: ColorScheme, _ url: URL) {
        let r = ImageRenderer(content: view.environment(\.colorScheme, scheme))
        r.scale = 2
        guard let img = r.cgImage, let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }

    /// Portrait fictif : dégradé chaud et silhouette, pour juger le rendu d'une vraie photo.
    @MainActor private static func makePhoto() -> CGImage? {
        let v = ZStack {
            LinearGradient(colors: [Color(red: 0.93, green: 0.62, blue: 0.45), Color(red: 0.42, green: 0.36, blue: 0.62)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(Color(red: 0.98, green: 0.86, blue: 0.76)).frame(width: 84, height: 84).offset(y: -26)
            Ellipse().fill(Color(red: 0.98, green: 0.92, blue: 0.86)).frame(width: 190, height: 120).offset(y: 92)
        }
        .frame(width: 256, height: 256)
        let r = ImageRenderer(content: v)
        r.scale = 1
        return r.cgImage
    }

    /// Pied de sidebar tel que l'app le dessine : Settled, ligne d'alerte, icônes, barre de compte.
    private struct Footer: View {
        @Environment(\.colorScheme) private var scheme
        let summary: SidebarAccountSummary
        let issue: Bool
        let hover: Bool
        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Text("Settled").font(FStyle.small)
                    Spacer()
                    Text("0").font(FStyle.small)
                    Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundStyle(FStyle.text(scheme))
                .padding(.horizontal, 18).frame(height: 33)
                if issue {
                    SidebarStatusBanner(tint: FondationPalette.amber, title: "Memory is low", pulse: true) {
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(FStyle.fg(scheme).opacity(0.5)).frame(width: 20)
                    }
                    .padding(.horizontal, 8).padding(.bottom, 4)
                }
                HStack(spacing: 4) {
                    FIconButton(icon: .settings, size: 32, restColor: FStyle.hex(0x8B8B8B)) {}
                    FIconButton(icon: .pullRequests, size: 32, restColor: FStyle.hex(0x8B8B8B)) {}
                    if UIMode.isAdvanced {
                        FIconButton(icon: .usage, size: 32, restColor: FStyle.hex(0x8B8B8B)) {}
                    }
                    Spacer(minLength: 0)
                    if !issue && UIMode.isAdvanced { Circle().fill(FStyle.done).frame(width: 6, height: 6).frame(width: 32, height: 32) }
                }
                .padding(.horizontal, 10).frame(height: 40)
                SidebarAccountBarLabel(summary: summary, hover: hover)
                    .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 8)
            }
            .padding(.top, 8)
            .background(FStyle.sidebarOpaque(scheme))
        }
    }

    /// Menu ouvert au-dessus de la barre, sur le fond de la sidebar et un peu de fenêtre à droite.
    private struct MenuShot: View {
        @Environment(\.colorScheme) private var scheme
        let summary: SidebarAccountSummary
        let width: CGFloat
        var usage: SidebarUsageGlance? = SidebarUsageGlance(label: "Claude", remaining: 62)
        var highlighted: SidebarAccountMenu.Item? = .usage
        var body: some View {
            let bar = width - 16
            VStack(alignment: .leading, spacing: 6) {
                SidebarAccountMenu(summary: summary, width: max(260, bar), appearance: "dark", usage: usage,
                                   setAppearance: { _ in }, dismiss: {}, run: { _ in }, highlighted: highlighted)
                SidebarAccountBarLabel(summary: summary, open: true).frame(width: bar)
            }
            .padding(.horizontal, 8).padding(.top, 32).padding(.bottom, 8)
            .frame(width: max(width, 260 + 16 + 24), alignment: .leading)
            .background(alignment: .leading) {
                HStack(spacing: 0) {
                    FStyle.sidebarOpaque(scheme).frame(width: width)
                    FStyle.canvas(scheme)
                }
            }
        }
    }
}
/// FONDATION_RENDER_UI_MODE=<folder>: simple and advanced renders of the Mac shell screens of
/// docs/ui-simplification lot 4 (sidebar footer, account menu, welcome, Usage), dark and light,
/// then quits. Offscreen, synthetic data: no daemon (the store points at a closed port), no account.
extension SidebarAccountBarSnapshots {
    @MainActor static func runUIModeIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_UI_MODE"] else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let base = URL(string: "http://127.0.0.1:9")!
        let store = FondationStoreViewModel(baseURL: base)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let json = """
        {"pools":[{"driver":"claude","label":"Claude","accounts":[{"key":"a","label":"Claude","plan":"Max","windows":[
          {"id":"session","label":"Session","used_percent":38,"window_minutes":300,"resets_at_ms":\(now + 7_200_000)},
          {"id":"weekly","label":"Weekly","used_percent":61,"window_minutes":10080,"resets_at_ms":\(now + 259_200_000)}]}]},
          {"driver":"codex","label":"Codex","accounts":[{"key":"b","label":"Codex","plan":"Pro","windows":[
          {"id":"session","label":"Session","used_percent":12,"window_minutes":300,"resets_at_ms":\(now + 3_600_000)}]}]}],
         "can_manage_providers":true}
        """
        if let r = try? JSONDecoder().decode(MacLimitsLoader.Report.self, from: Data(json.utf8)) { MacLimitsLoader.memory[base] = r }
        var who = SidebarAccountSummary(state: .signedIn, name: "Alex Martin", detail: "a•••@example.com", email: "a•••@example.com",
                                        initials: "AM", seed: "acct-alex", presence: .online, deviceName: "Alex's MacBook Pro",
                                        machinesOnline: 2, machinesTotal: 3)
        who.image = nil
        let saved = UserDefaults.standard.string(forKey: UIMode.defaultsKey)
        for mode in UIMode.allCases {
            UIMode.current = mode
            for scheme in [ColorScheme.dark, .light] {
                let tag = "\(mode.rawValue)-\(scheme == .dark ? "dark" : "light")"
                write(MenuShot(summary: who, width: 256), scheme, out.appendingPathComponent("account-menu-\(tag).png"))
                write(VStack(spacing: 0) {
                    SidebarHealthNavRow(active: false) {}
                    Spacer().frame(height: 12)
                    Footer(summary: who, issue: false, hover: false)
                }.frame(width: 280).background(FStyle.sidebarOpaque(scheme)), scheme, out.appendingPathComponent("sidebar-footer-\(tag).png"))
                hosted(WelcomeView(store: store), size: CGSize(width: 1120, height: 1180), scheme, out.appendingPathComponent("welcome-\(tag).png"))
                hosted(UsagePage(store: store).background(Color.black.opacity(0.5)), size: CGSize(width: 1120, height: 760), scheme,
                       out.appendingPathComponent("usage-\(tag).png"))
                write(AddProjectSheet(store: store).frame(width: 640, height: 360), scheme, out.appendingPathComponent("add-project-\(tag).png"))
            }
        }
        UserDefaults.standard.set(saved, forKey: UIMode.defaultsKey) // nil removes: the user's choice is untouched
        print("ui mode snapshots written to \(out.path)")
        exit(0)
    }

    /// Draws through an offscreen window: unlike ImageRenderer, it renders ScrollView content.
    @MainActor private static func hosted<V: View>(_ view: V, size: CGSize, _ scheme: ColorScheme, _ url: URL) {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme).frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
