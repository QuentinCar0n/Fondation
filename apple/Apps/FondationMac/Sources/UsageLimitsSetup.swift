import FondationKit
import SwiftUI

// Bloc "Usage limits" de la carte environnement : ligne "Limits" avec le bouton "Set up"
// quand l'agent n'a pas l'accès à l'usage, puis le dialogue "Allow usage access to show this agent's limits."
// (mêmes descriptions par agent que). L'accès est la préférence par agent de Settings > Providers.

struct EnvUsageLimitsBlock: View {
    @Environment(\.colorScheme) private var scheme
    let providerId: String
    let onOpenUsage: () -> Void
    @State private var asking = false
    @State private var revision = 0
    @State private var pool: MacLimitPool?

    private var hasAccess: Bool {
        _ = revision
        if ProcessInfo.processInfo.environment["FONDATION_USAGE_SETUP"] == "1" { return false }
        return UserDefaults.standard.object(forKey: Pref.providerUsageAccess(providerId)) as? Bool ?? true
    }

    /// Libellés selon l'agent.
    static func accessDescription(_ providerId: String) -> String {
        let id = providerId.lowercased()
        if id.contains("claude") { return "Reads its session history, and its sign-in to match limits to your account and ask Anthropic for your reset credits." }
        if id.contains("gemini") || id.contains("antigravity") { return "Reads its conversation history, and its sign-in to ask Google for your limits." }
        if id.contains("opencode") { return "Reads its usage database, and its Go key to ask OpenCode for your Go limits." }
        return "Reads its sign-in to check limits."
    }

    /// Lowest window left, the card's bar.
    private var tightest: MacLimitWindow? { pool?.accounts.first?.windows.min { $0.remaining < $1.remaining } }
    private var summary: String { tightest.map { "\($0.remaining)% left" } ?? "No limits reported" }
    private var fill: Double? { tightest.map { Double($0.remaining) / 100 } }

    var body: some View {
        VStack(spacing: 0) {
            EnvUsageBlock(title: "Usage limits", detail: hasAccess ? summary : "Unavailable", fill: fill, onOpen: onOpenUsage)
            if hasAccess, let pool, pool.accounts.first?.windows.isEmpty == false {
                MacCompactLimitRows(pool: pool)
            }
            if !hasAccess {
                HStack {
                    Text("Limits").font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
                    Spacer()
                    Button { asking = true } label: {
                        Text("Set up").font(.system(size: 11, weight: .medium)).foregroundStyle(FStyle.controlFg(scheme))
                            .padding(.horizontal, 7).frame(height: 20)
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(FStyle.fg(scheme).opacity(0.18), lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Allow usage access to show this agent's limits.")
                }
                .padding(.horizontal, 10).frame(height: 24)
            }
        }
        .task(id: "\(MacActiveDaemon.base.absoluteString)#\(providerId)#\(revision)") {
            guard hasAccess else { return }
            let base = MacActiveDaemon.base
            if pool == nil, let last = MacLimitsLoader.memory[base] {
                pool = MacLimitsLoader.pool(for: providerId, in: last.pools)
            }
            _ = await MacLimitsLoader.loadRemembering(base: base, fresh: false) { report in
                pool = MacLimitsLoader.pool(for: providerId, in: report.pools)
            }
        }
        .alert("Allow usage access to show this agent's limits.", isPresented: $asking) {
            Button("Allow") {
                UserDefaults.standard.set(true, forKey: Pref.providerUsageAccess(providerId))
                revision += 1
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.accessDescription(providerId))
        }
    }
}

// MARK: - Onglet Limits de la page Usage

/// Une fenêtre de limite telle que GET /api/usage/limits la renvoie.
struct MacLimitWindow: Decodable, Identifiable, Equatable {
    let id: String
    let label: String
    let usedPercent: Double
    let windowMinutes: Int?
    let resetsAtMs: Int64?
    enum CodingKeys: String, CodingKey {
        case id, label, usedPercent = "used_percent", windowMinutes = "window_minutes", resetsAtMs = "resets_at_ms"
    }
    var remaining: Int { max(0, min(100, Int((100 - usedPercent).rounded()))) }

    func timeLeftPercent(now: Date) -> Int? {
        guard let r = resetsAtMs, let m = windowMinutes, m > 0 else { return nil }
        let left = Double(r) / 1000 - now.timeIntervalSince1970
        return max(0, min(100, Int((left / Double(m * 60) * 100).rounded())))
    }

    func resetLabel(now: Date) -> String? {
        guard let r = resetsAtMs else { return nil }
        let s = Int(Double(r) / 1000 - now.timeIntervalSince1970)
        if s <= 0 { return "Resets now" }
        let d = s / 86400, h = (s % 86400) / 3600, mi = (s % 3600) / 60
        if d > 0 { return "Resets in \(d)d \(h)h" }
        if h > 0 { return "Resets in \(h)h \(mi)m" }
        return "Resets in \(max(1, mi))m"
    }
}

struct MacLimitAccount: Decodable, Identifiable, Equatable {
    let key: String
    let label: String
    let plan: String?
    let windows: [MacLimitWindow]
    var email: String? = nil
    var error: String? = nil
    /// Banked resets of the account.
    var resetCredits: UsageResetCredits? = nil
    var id: String { key }
    enum CodingKeys: String, CodingKey { case key, label, plan, windows, email, error, resetCredits = "reset_credits" }
}

struct MacLimitPool: Decodable, Identifiable, Equatable {
    let driver: String
    var key: String? = nil
    let label: String
    let accounts: [MacLimitAccount]
    /// Instance du compte : couleur, badge et typographie.
    var accentColor: String? = nil
    var badgeText: String? = nil
    var fontDesign: String? = nil
    var fontWeight: String? = nil
    /// Provider instance behind the card (matches the thread's provider in the environment card).
    var instanceId: String? = nil
    /// Key of the card read from the same sign-in: same numbers, "Same account as <label>".
    var sameAccountAs: String? = nil
    var id: String { key ?? driver }
    var appearance: ProviderAppearance {
        ProviderAppearance(accentColor: accentColor, badgeLabel: badgeText, fontDesign: fontDesign, fontWeight: fontWeight)
    }

    enum CodingKeys: String, CodingKey {
        case driver, key, label, accounts
        case accentColor = "accent_color", badgeText = "badge_text", fontDesign = "font_design", fontWeight = "font_weight"
        case instanceId = "instance_id", sameAccountAs = "same_account_as"
    }
}

/// Cartes par compte : logo de marque, nom, offre, adresse masquée (clic pour révéler), une barre par fenêtre
/// ("<n>% left", repère du temps restant, "Resets in …"), ou la ligne d'erreur du compte.
struct UsageLimitsList: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    /// Incrémenté par le bouton "Refresh limits" : relit sans le cache d'une minute.
    let revision: Int
    @State private var pools: [MacLimitPool]?
    @State private var canManage = true
    @State private var failed: String?
    /// The limits on screen come from the last report kept (memory or disk) and the daemon did not
    /// answer the refresh: they are shown as such, never as fresh figures.
    @State private var stale = false
    /// "Retry" of the stale notice reads the limits again.
    @State private var retries = 0

    /// Starts from the last report of this daemon, so a reopened sheet shows it with no spinner.
    init(store: FondationStoreViewModel, revision: Int) {
        _store = Bindable(store)
        self.revision = revision
        let last = MacLimitsLoader.cached(base: store.baseURL)
        _pools = State(initialValue: last?.pools)
        _canManage = State(initialValue: last?.canManageProviders ?? true)
    }

    var body: some View {
        Group {
            if let pools, !pools.isEmpty {
                VStack(alignment: .leading, spacing: 28) {
                    if stale {
                        ActivityStaleBanner(message: "Showing the last limits read. Couldn't refresh them.") { retries += 1 }
                            .padding(.bottom, -20)
                            .transition(.opacity)
                    }
                    ForEach(Self.groups(pools), id: \.driver) { group($0) }
                }
                .animation(FMotion.pick(FMotion.reduced, .easeOut(duration: 0.18)), value: stale)
            } else if pools != nil || failed != nil {
                VStack(spacing: 4) {
                    // Démon injoignable : aucun environnement à lire.
                    Text(failed != nil ? "No environments connected." : "No limits to show").font(.system(size: 20, weight: .semibold)).foregroundStyle(FStyle.fg(scheme)).frame(height: 28)
                    Text(failed != nil ? "Connect an environment to see limits." : "Rate limits appear here when an allowed agent reports them.")
                        .font(.system(size: 14)).foregroundStyle(FStyle.fgMuted(scheme))
                        .multilineTextAlignment(.center).frame(maxWidth: 384)
                }
                .frame(maxWidth: .infinity).frame(height: 544)
            } else {
                MacLimitsSkeleton().frame(maxWidth: .infinity, alignment: .top).frame(minHeight: 544, alignment: .top)
            }
        }
        .task(id: "\(store.baseURL.absoluteString)#\(revision)#\(retries)") { await load(fresh: revision > 0 || retries > 0) }
        .accessibilityElement(children: .contain)
        // A group has no value on macOS: the state is in the label (scripts/e2e-user/CONTRACT.md).
        .accessibilityLabel("Usage limits, \(stateWords)")
        .e2eMarker("fd.usage.limits", value: stateWords)
    }

    /// The list's state in words: what VoiceOver says on entering it, and what scenario US3 reads.
    private var stateWords: String {
        guard let pools else { return failed == nil ? "loading" : "could not load" }
        if stale { return "not refreshed" }
        return pools.isEmpty ? "none reported" : "up to date"
    }

    /// "<label>: <n>% left, <t>% of the window left, <resets in>".
    static func axLabel(_ w: MacLimitWindow, timeLeft: Int?, reset: String?) -> String {
        switch (timeLeft, reset) {
        case let (t?, r?): "\(w.label): \(w.remaining)% left, \(t)% of the window left, \(r)"
        case let (t?, nil): "\(w.label): \(w.remaining)% left, \(t)% of the window left"
        case let (nil, r?): "\(w.label): \(w.remaining)% left, \(r)"
        case (nil, nil): "\(w.label): \(w.remaining)% left"
        }
    }

    /// Silent refresh: what is on screen stays until the new report arrives; a failure only shows
    /// when there is nothing to show.
    private func load(fresh: Bool) async {
        let ok = await MacLimitsLoader.loadRemembering(base: store.baseURL, fresh: fresh) { report in
            pools = report.pools
            canManage = report.canManageProviders ?? true
            failed = nil
            stale = false
        }
        guard !Task.isCancelled else { return }
        if !ok && pools == nil { failed = "Could not load limits." }
        if !ok && pools != nil { stale = true }
    }

    // MARK: Groupes par agent, une carte par fenêtre, une barre par compte

    struct Entry: Identifiable {
        let pool: MacLimitPool
        let account: MacLimitAccount
        let window: MacLimitWindow
        /// Label of the card read from the same sign-in, when this card repeats its numbers.
        var sameAccountLabel: String? = nil
        var id: String { "\(pool.id)/\(account.key)/\(window.id)" }
    }

    struct LimitWindowGroup: Identifiable {
        let id: String
        let label: String
        let minutes: Int
        let entries: [Entry]
    }

    struct DriverGroup {
        let driver: String
        let label: String
        let windows: [LimitWindowGroup]
        /// Comptes sans fenêtre (non connectés, erreur) : leur message.
        let notes: [(String, String)]
        /// Resets the provider offers, one card each.
        let resets: [Reset]
    }

    struct Reset: Identifiable {
        let pool: MacLimitPool
        let account: MacLimitAccount
        let choice: UsageResetChoice
        var id: String { "\(pool.id)/\(account.key)/\(choice.id)" }
        /// What is left of the limits it refills.
        var level: Double {
            choice.level(remaining: Dictionary(account.windows.map { ($0.id, $0.remaining) }, uniquingKeysWith: min))
        }
    }

    static func driverLabel(_ d: String) -> String {
        switch d {
        case "claude": "Claude"
        case "codex": "Codex"
        case "antigravity": "Antigravity"
        case "opencode": "OpenCode"
        case "cursor": "Grok Build"
        // Native bots: one card per bot, today's spend against its daily cap (Task 12).
        case "fondation-bot": "Bots"
        default: d.capitalized
        }
    }

    /// Regroupe les instances d'un même agent ; les fenêtres de même identifiant forment une carte.
    static func groups(_ pools: [MacLimitPool]) -> [DriverGroup] {
        var order: [String] = []
        var byDriver: [String: [MacLimitPool]] = [:]
        for p in pools {
            if byDriver[p.driver] == nil { order.append(p.driver) }
            byDriver[p.driver, default: []].append(p)
        }
        return order.map { d in
            let ps = byDriver[d] ?? []
            var winOrder: [String] = []
            var entries: [String: [Entry]] = [:]
            var meta: [String: (String, Int)] = [:]
            var notes: [(String, String)] = []
            var resets: [Reset] = []
            for p in ps {
                if p.accounts.isEmpty { notes.append((p.label, "No accounts reported.")) }
                for a in p.accounts {
                    if a.windows.isEmpty, let e = a.error { notes.append((p.label, e)) }
                    resets += (a.resetCredits?.choices ?? []).map { Reset(pool: p, account: a, choice: $0) }
                    for w in a.windows {
                        if entries[w.id] == nil { winOrder.append(w.id); meta[w.id] = (w.label, w.windowMinutes ?? Int.max) }
                        let same = p.sameAccountAs.flatMap { k in ps.first { $0.key == k }?.label }
                        entries[w.id, default: []].append(Entry(pool: p, account: a, window: w, sameAccountLabel: same))
                    }
                }
            }
            // Fenêtre courte d'abord (Session, puis Weekly, puis Weekly · modèle), ordre d'arrivée sinon.
            let wins = winOrder.enumerated().sorted { l, r in
                let ml = meta[l.element]!.1, mr = meta[r.element]!.1
                return ml != mr ? ml < mr : l.offset < r.offset
            }.map { LimitWindowGroup(id: $0.element, label: meta[$0.element]!.0, minutes: meta[$0.element]!.1, entries: entries[$0.element] ?? []) }
            return DriverGroup(driver: d, label: driverLabel(d), windows: wins, notes: notes, resets: resets)
        }
    }

    private func group(_ g: DriverGroup) -> some View {
        let barSlots = max(2, g.windows.map(\.entries.count).max() ?? 1)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ProviderLogo(provider: g.driver, size: 16).frame(width: 16, height: 16).accessibilityHidden(true)
                Text(g.label).font(.system(size: 14, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
            }
            ForEach(g.windows) { LimitWindowCard(window: $0, slots: barSlots) }
            ForEach(Array(g.notes.enumerated()), id: \.offset) { _, n in
                Text(g.windows.isEmpty && g.notes.count == 1 ? n.1 : "\(n.0): \(n.1)")
                    .font(.system(size: 13)).foregroundStyle(FStyle.fgMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(LimitCardChrome())
            }
            ForEach(g.resets) { r in
                UsageResetCard(choice: r.choice, account: Set(g.resets.map(\.account.key)).count > 1 ? r.pool.label : nil,
                               accountKey: r.account.key, base: store.baseURL, level: r.level,
                               accent: LimitBar.accent(r.pool), canManage: canManage) { await load(fresh: false) }
                    .padding(.horizontal, 18).padding(.vertical, 14)
                    .modifier(LimitCardChrome())
                    .transition(.opacity)
            }
        }
    }
}

/// Fond et bordure d'une carte de limite (référence : fond presque noir, bordure 8 %).
struct LimitCardChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .background(shape.fill(FStyle.fg(scheme).opacity(0.02)))
            .overlay(shape.strokeBorder(FStyle.fg(scheme).opacity(0.09), lineWidth: 1))
    }
}

/// Carte d'une fenêtre (Session, Weekly, Weekly · Fable) : moyenne des comptes à gauche
/// ("N% left", tendance, "+X% in …" au prochain renouvellement), une barre par compte à droite.
struct LimitWindowCard: View {
    @Environment(\.colorScheme) private var scheme
    let window: UsageLimitsList.LimitWindowGroup
    /// Nombre de barres par ligne pour l'agent : mêmes largeurs d'une carte à l'autre.
    let slots: Int

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let now = ctx.date
            // A card that repeats another card's account counts once in the summary.
            let es = window.entries.filter { $0.sameAccountLabel == nil }
            let left = es.isEmpty ? 0 : es.map { Double($0.window.remaining) }.reduce(0, +) / Double(es.count)
            let pace = es.compactMap { $0.window.timeLeftPercent(now: now) }
            let avgPace = pace.isEmpty ? nil : Double(pace.reduce(0, +)) / Double(pace.count)
            let next = es.filter { $0.window.resetsAtMs != nil }.min { $0.window.resetsAtMs! < $1.window.resetsAtMs! }
            let gain = next.map { Double(100 - $0.window.remaining) / Double(max(1, es.count)) } ?? 0
            HStack(alignment: .center, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(window.label).font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(Int(left.rounded()))%").font(.system(size: 30, weight: .medium).monospacedDigit())
                            .foregroundStyle(FStyle.fg(scheme))
                            .contentTransition(.numericText(value: left))
                            .animation(FMotion.pick(FMotion.reduced, .spring(duration: 0.25)), value: left)
                        Text("left").font(.system(size: 14)).foregroundStyle(FStyle.fgMuted(scheme))
                        if let avgPace {
                            // Au-dessus du rythme régulier : la consommation monte.
                            Image(systemName: left < avgPace ? "arrow.up.right" : "arrow.down.right")
                                .font(.system(size: 10, weight: .semibold)).foregroundStyle(FStyle.fgMuted(scheme))
                                .help(left < avgPace ? "Using faster than an even pace" : "Using slower than an even pace")
                        }
                    }
                    if let next, gain >= 0.5, let reset = LimitBar.countdown(next.window, now: now) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .semibold))
                            Text("+\(Int(gain.rounded()))%").fontWeight(.medium).foregroundStyle(FStyle.fg(scheme))
                            Text("in \(reset)")
                        }
                        .font(.system(size: 12).monospacedDigit()).foregroundStyle(FStyle.fgMuted(scheme))
                    }
                }
                .frame(width: 176, alignment: .leading)
                GeometryReader { geo in
                    let spacing: CGFloat = 8
                    let w = (geo.size.width - spacing * CGFloat(slots - 1)) / CGFloat(slots)
                    HStack(spacing: spacing) {
                        ForEach(window.entries) { e in LimitBar(entry: e, now: now).frame(width: max(0, w)) }
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(height: 32)
            }
            .padding(.horizontal, 18).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(LimitCardChrome())
        }
    }
}

/// Barre d'un compte : part restante à la couleur de l'instance, reste hachuré, repère blanc du
/// rythme régulier, nom et pourcentage à l'intérieur, compte à rebours du renouvellement à droite.
struct LimitBar: View {
    @Environment(\.colorScheme) private var scheme
    let entry: UsageLimitsList.Entry
    let now: Date

    static func countdown(_ w: MacLimitWindow, now: Date) -> String? {
        guard let r = w.resetsAtMs else { return nil }
        let s = Int(Double(r) / 1000 - now.timeIntervalSince1970)
        if s <= 0 { return "now" }
        let d = s / 86400, h = (s % 86400) / 3600, mi = (s % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(mi)m" }
        return "\(max(1, mi))m"
    }

    private var accent: Color { Self.accent(entry.pool) }

    /// The color of the account, else of its provider.
    static func accent(_ pool: MacLimitPool) -> Color {
        if let c = pool.accentColor.flatMap(Color.init(providerHex:)) { return c }
        switch pool.driver {
        case "claude": return FStyle.hex(0xD97757)
        case "codex": return FStyle.hex(0x8B8B8B)
        case "antigravity": return FStyle.hex(0x4C8BF5)
        // Bots are not a vendor: a neutral gray (not Codex's), whatever vendor the bot calls.
        case "fondation-bot": return FStyle.hex(0xA1A1AA)
        default: return FStyle.hex(0x10B981)
        }
    }

    var body: some View {
        let w = entry.window
        let remaining = Double(w.remaining) / 100
        let pace = w.timeLeftPercent(now: now).map { Double($0) / 100 }
        let reset = Self.countdown(w, now: now)
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                shape.fill(FStyle.fg(scheme).opacity(0.035))
                LimitHatch().stroke(FStyle.fg(scheme).opacity(0.07), lineWidth: 1).clipShape(shape)
                // Part restante pleine : un fond opaque masque les hachures dessous.
                shape.fill(FStyle.canvas(scheme))
                    .overlay(shape.fill(accent.opacity(scheme == .dark ? 0.34 : 0.3)))
                    .frame(width: width * remaining)
                if let pace {
                    Rectangle().fill(FStyle.fg(scheme)).frame(width: 2, height: 22)
                        .offset(x: min(width - 2, max(0, width * pace - 1)))
                        .help("Even pace")
                }
                HStack(spacing: 6) {
                    Text(entry.pool.label).font(.system(size: 12)).foregroundStyle(FStyle.fg(scheme).opacity(0.9)).lineLimit(1)
                    Text("\(w.remaining)%").font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(FStyle.fg(scheme))
                        .contentTransition(.numericText(value: Double(w.remaining)))
                    Spacer(minLength: 6)
                    if let reset {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.clockwise").font(.system(size: 9, weight: .semibold))
                            Text(reset).font(.system(size: 11).monospacedDigit())
                        }
                        .foregroundStyle(FStyle.fg(scheme).opacity(0.85))
                        .padding(.horizontal, 6).frame(height: 20)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(FStyle.canvas(scheme).opacity(0.55)))
                    }
                }
                .padding(.leading, 8).padding(.trailing, 6)
            }
            .clipShape(shape)
        }
        .frame(height: 32)
        // At its value on the first frame (no refill from zero on each visit); real changes ease in.
        .animation(FMotion.pick(FMotion.reduced, .spring(duration: 0.25)), value: w.remaining)
        .help(entry.sameAccountLabel.map { "Same account as \($0)" } ?? "")
        .accessibilityElement(children: .ignore)
        .accessibilityHint(entry.sameAccountLabel.map { "Same account as \($0)" } ?? "")
        .accessibilityLabel(UsageLimitsList.axLabel(w, timeLeft: w.timeLeftPercent(now: now), reset: w.resetLabel(now: now)).replacingOccurrences(of: w.label, with: "\(entry.pool.label) \(w.label)"))
    }
}

/// Hachures diagonales de la part consommée.
struct LimitHatch: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let step: CGFloat = 6
        var x = -r.height
        while x < r.width {
            p.move(to: CGPoint(x: x, y: r.height))
            p.addLine(to: CGPoint(x: x + r.height, y: 0))
            x += step
        }
        return p
    }
}


/// Chargement de l'onglet Limits : la forme des groupes et des cartes (logo, nom, barres, renouvellement)
/// avec un reflet qui balaie, au lieu d'une roue seule au centre.
struct MacLimitsSkeleton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            ForEach(0..<2, id: \.self) { group in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Circle().frame(width: 16, height: 16)
                        bone(width: group == 0 ? 56 : 46, height: 11)
                    }
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(0..<(group == 0 ? 2 : 1), id: \.self) { _ in card(bars: group == 0 ? 3 : 1) }
                        if group == 1 { Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                    }
                }
            }
        }
        .foregroundStyle(FStyle.fg(scheme).opacity(0.07))
        .overlay {
            GeometryReader { geo in
                LinearGradient(colors: [.clear, FStyle.fg(scheme).opacity(0.06), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: geo.size.width * 0.5)
                    .offset(x: phase * geo.size.width * 1.4)
            }
            .allowsHitTesting(false)
            .opacity(reduceMotion ? 0 : 1)
        }
        .clipped()
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) { phase = 1.1 }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading limits")
    }

    private func card(bars: Int) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                bone(width: 84, height: 11)
                Spacer()
                bone(width: 48, height: 18)
            }
            VStack(spacing: 10) {
                ForEach(0..<bars, id: \.self) { _ in Capsule().frame(height: 6) }
            }
            bone(width: 110, height: 9)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(FStyle.fg(scheme).opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FStyle.fg(scheme).opacity(0.06)))
    }

    private func bone(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous).frame(width: width, height: height)
    }
}
