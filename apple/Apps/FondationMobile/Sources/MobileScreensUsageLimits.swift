import FondationKit
import SwiftUI

// [ios-screens] Onglet Limits de l'écran Usage, iOS (features/usage/UsageLimitsPooled.tsx) :
// carte par fournisseur (icône, nom, compte), ligne par fenêtre ("<n>% left" ou "<n>% used"), barre avec la
// marque du temps restant de la fenêtre, "Resets in …", libellé d'accessibilité complet, "Show account details"
// vers l'écran Account ("Hide account email" / "Reveal account email", "Source").
// Données : GET /api/usage/limits (crates/fondation-remote/src/usage_limits.rs) : chaque compte Claude, Codex et
// Antigravity interrogé en direct ; un compte illisible garde sa carte avec une ligne d'erreur.

struct MobileScreensLimitWindow: Decodable, Identifiable, Equatable {
    let id: String
    let label: String
    let usedPercent: Double
    let windowMinutes: Int?
    let resetsAtMs: Int64?
    enum CodingKeys: String, CodingKey {
        case id, label, usedPercent = "used_percent", windowMinutes = "window_minutes", resetsAtMs = "resets_at_ms"
    }
    var remaining: Int { max(0, min(100, Int((100 - usedPercent).rounded()))) }
    var used: Int { 100 - remaining }

    /// paceRemainingPercent : part de la fenêtre qui reste avant la remise à zéro.
    func timeLeftPercent(now: Date) -> Int? {
        guard let r = resetsAtMs, let m = windowMinutes, m > 0 else { return nil }
        let left = Double(r) / 1000 - now.timeIntervalSince1970
        return max(0, min(100, Int((left / Double(m * 60) * 100).rounded())))
    }

    /// refillLabel (UsageLimitsSection.tsx) : prochaine remise d'un compte d'un pool.
    func refillLabel(now: Date, percent: Int) -> String? {
        guard let r = resetsAtMs else { return nil }
        let s = Double(r) / 1000 - now.timeIntervalSince1970
        if s <= 0 { return "↻ +\(percent)% now" }
        if s < 60 { return "↻ +\(percent)% Resets momentarily" }
        let i = Int(s), d = i / 86400, h = (i % 86400) / 3600, mi = (i % 3600) / 60
        let duration = d > 0 ? "\(d)d \(h)h" : h > 0 ? "\(h)h \(mi)m" : "\(max(1, mi))m"
        return "↻ +\(percent)% in \(duration) · \(MobileDateText.exact(ms: r, now: now))"
    }

    /// "Even pace" : part qu'un rythme régulier aurait consommée (ou laissée) à cet instant.
    func evenPaceLabel(now: Date, showUsed: Bool) -> String? {
        guard let left = timeLeftPercent(now: now) else { return nil }
        return showUsed ? "Even pace: \(100 - left)% used by now" : "Even pace: \(left)% left by now"
    }

    func resetLabel(now: Date) -> String? {
        guard let r = resetsAtMs else { return nil }
        let s = Int(Double(r) / 1000 - now.timeIntervalSince1970)
        if s <= 0 { return "Resets now" }
        let d = s / 86400, h = (s % 86400) / 3600, mi = (s % 3600) / 60
        let at = MobileDateText.exact(ms: r, now: now)
        if d > 0 { return "Resets in \(d)d \(h)h · \(at)" }
        if h > 0 { return "Resets in \(h)h \(mi)m · \(at)" }
        return "Resets in \(max(1, mi))m · \(at)"
    }
}

struct MobileScreensLimitAccount: Decodable, Identifiable, Equatable {
    let key: String
    let label: String
    let plan: String?
    let windows: [MobileScreensLimitWindow]
    let observedAtMs: Int64
    var email: String? = nil
    var resetCredits: MobileScreensResetCredits? = nil
    /// Pourquoi les limites n'ont pas pu être lues (fenêtres vides).
    var error: String? = nil
    var id: String { key }
    enum CodingKeys: String, CodingKey {
        case key, label, plan, windows, email, error, observedAtMs = "observed_at_ms", resetCredits = "reset_credits"
    }
}

/// ServerProviderResetCredits (resets mis de côté sur le compte).
struct MobileScreensResetCredits: Decodable, Equatable {
    let availableCount: Int
    let nextExpiresAtMs: Int64?
    let restoresPercent: Int?
    enum CodingKeys: String, CodingKey {
        case availableCount = "available_count", nextExpiresAtMs = "next_expires_at_ms", restoresPercent = "restores_percent"
    }

    /// resetCreditChoices (forme non compacte).
    func summary(now: Date) -> String {
        if availableCount == 0 { return "No reset credits banked" }
        let noun = availableCount == 1 ? "reset credit" : "reset credits"
        if let e = nextExpiresAtMs {
            let s = max(0, Int(Double(e) / 1000 - now.timeIntervalSince1970))
            let d = s / 86400, h = (s % 86400) / 3600
            let left = d > 0 ? "\(d)d \(h)h" : "\(max(1, h))h"
            return "\(availableCount) \(noun) banked · next expires in \(left), \(MobileDateText.exact(ms: e, now: now))"
        }
        return "\(availableCount) \(noun) banked"
    }
}

/// "· <libellé>", masqué "••••••@••••••" si c'est une adresse, touché pour révéler.
struct MobileScreensAccountLabel: View {
    let value: String
    @State private var revealed = false

    var body: some View {
        if value.contains("@") {
            Button { revealed.toggle() } label: {
                Text("· \(revealed ? value : "••••••@••••••")").font(.scaled(12)).foregroundStyle(MStyle.muted).lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(revealed ? "Hide account label" : "Reveal account label")
        } else {
            Text("· \(value)").font(.scaled(12)).foregroundStyle(MStyle.muted).lineLimit(1)
        }
    }
}

/// Ligne de résumé, bouton "Use reset", alerte "Use a reset credit?", ligne d'état.
struct MobileScreensResetCreditsCard: View {
    let base: URL
    let accountKey: String
    let credits: MobileScreensResetCredits
    /// canManageProviders (UsageLimitsSection.tsx:328).
    var canManage = true
    @State private var confirming = false
    @State private var busy = false
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Reset credits").font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.fg)
            if let p = credits.restoresPercent {
                Text("Restores \(p)% of the pool").font(.scaled(14)).foregroundStyle(MStyle.muted)
            }
            HStack(spacing: 12) {
                Text(credits.summary(now: .now)).font(.scaled(12)).monospacedDigit().foregroundStyle(MStyle.muted)
                if credits.availableCount > 0 && canManage {
                    Button { confirming = true } label: {
                        Text(busy ? "Using…" : "Use reset").font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.fg)
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .background(MStyle.fg.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
            if !canManage {
                Text("This connection cannot manage provider accounts.").font(.scaled(12)).foregroundStyle(MStyle.tertiary)
            }
            if let status { Text(status).font(.scaled(14)).foregroundStyle(MStyle.fg) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
        .alert("Use a reset credit?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Use credit") { Task { await redeem() } }
        } message: {
            Text("This redeems one credit on your account and clears the current rate-limit windows. It cannot be undone.")
        }
    }

    private func redeem() async {
        busy = true
        status = nil
        var req = URLRequest(url: base.appendingPathComponent("api/usage/limits/reset-credit"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["account": accountKey])
        let result = try? await DaemonClient.shared.data(for: req)
        busy = false
        if let (d, r) = result {
            let text = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            status = (r as? HTTPURLResponse)?.statusCode == 200 ? (text.isEmpty ? "Reset applied." : text) : (text.isEmpty ? "Could not use the reset credit." : text)
        } else {
            status = "Could not reach the environment."
        }
    }
}

struct MobileScreensLimitPool: Decodable, Identifiable, Equatable {
    /// claude, codex ou antigravity : choisit le logo de marque.
    let driver: String
    /// Unique par carte (plusieurs comptes Claude donnent plusieurs cartes claude).
    var key: String? = nil
    let label: String
    let accounts: [MobileScreensLimitAccount]
    /// Instance du compte (couleur accentColor, badge, typographie), quand la carte en a une.
    var instanceId: String? = nil
    var accentColor: String? = nil
    var badgeText: String? = nil
    var fontDesign: String? = nil
    var fontWeight: String? = nil
    var id: String { key ?? driver }
    var appearance: ProviderAppearance {
        ProviderAppearance(accentColor: accentColor, badgeLabel: badgeText, fontDesign: fontDesign, fontWeight: fontWeight)
    }

    enum CodingKeys: String, CodingKey {
        case driver, key, label, accounts
        case instanceId = "instance_id", accentColor = "accent_color", badgeText = "badge_text"
        case fontDesign = "font_design", fontWeight = "font_weight"
    }
}

private struct MobileScreensLimitsReport: Decodable {
    let pools: [MobileScreensLimitPool]
    var canManageProviders: Bool? = nil
    enum CodingKeys: String, CodingKey { case pools, canManageProviders = "can_manage_providers" }
}

struct MobileScreensUsageLimits: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage(MobilePref.usageShowUsed.key) private var showUsed = false
    @State private var pools: [MobileScreensLimitPool]?
    @State private var error: String?
    @State private var account: AccountTarget?
    @State private var canManage = true
    /// Environnement dont le dernier rafraîchissement a échoué alors que des valeurs étaient déjà affichées.
    @State private var staleFrom: String?
    /// Environnement dont viennent `pools`.
    @State private var loadedURL: URL?

    private struct LimitsRequestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct AccountTarget: Identifiable, Hashable {
        let pool: String, account: String, window: String
        var id: String { "\(pool)|\(account)|\(window)" }
    }

    /// Starts from the last values of this environment (memory, then the device cache), so the first
    /// frame already shows the cards: no placeholder flash and no cards sliding in on each visit.
    init(store: FondationStoreViewModel) {
        _store = Bindable(store)
        let last = Self.lastKnown(for: store.baseURL)
        _pools = State(initialValue: last?.pools)
        _canManage = State(initialValue: last?.canManage ?? true)
        _loadedURL = State(initialValue: last == nil ? nil : store.baseURL)
    }

    var body: some View {
        VStack(spacing: 16) {
            if store.shell == nil && pools == nil {
                Text("Select an environment to see limits.")
                    .font(.scaled(16)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    .padding(.vertical, 48)
            } else if let pools, pools.isEmpty {
                Text("No provider on the selected environments reports subscription limits.")
                    .font(.scaled(16)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    .padding(.vertical, 48)
            } else if let pools {
                if let staleFrom {
                    Text("\(staleFrom) could not refresh limits. Showing the last known values.")
                        .font(.scaled(14)).foregroundStyle(MStyle.muted).frame(maxWidth: .infinity, alignment: .leading)
                }
                // Parité Mac (UsageLimitsList) : un groupe par fournisseur, une carte par fenêtre,
                // une barre colorée par compte.
                ForEach(Self.groups(pools), id: \.driver) { g in driverGroup(g) }
            } else if let error {
                VStack(spacing: 12) {
                    Text("Could not load limits from \(store.environmentLabel).")
                        .font(.scaled(15, weight: .medium)).foregroundStyle(MStyle.fg)
                    Text(error).font(.scaled(13)).foregroundStyle(MStyle.muted)
                    Button {
                        if !store.isConnected { store.retryConnectionNow() }
                        self.error = nil
                        Task { await load() }
                    } label: {
                        Text("Retry").font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.fg)
                            .padding(.horizontal, 20).frame(height: 36).background(MStyle.overlay.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.vertical, 48)
            } else {
                MobileLimitsSkeleton().transition(.opacity)
            }
        }
        // Only the placeholder (or an error) giving way to the first values fades. A new answer over
        // values already on screen never moves the cards: a different set of accounts swaps in place,
        // and each figure or bar that keeps its identity eases to its new value on its own.
        .animation(.mobileContentSwap, value: pools == nil) // the shared skeleton swap (MobileSkeletonReveal.swift)
        // Reloads on reconnect as well: an error shown while offline clears once the daemon answers.
        .task(id: "\(store.baseURL.absoluteString)-\(store.isConnected)") {
            // Another environment: drop the previous one's values. A reconnect keeps them.
            if loadedURL != store.baseURL {
                // Last values seen on this device for this environment: shown at once, refreshed below.
                let last = Self.lastKnown(for: store.baseURL)
                pools = last?.pools; canManage = last?.canManage ?? true; loadedURL = store.baseURL
            }
            staleFrom = nil; error = nil
            // Rafraîchit chaque minute : un échec garde les dernières valeurs connues.
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .navigationDestination(item: $account) { t in
            if let pool = pools?.first(where: { $0.id == t.pool }), let acc = pool.accounts.first(where: { $0.key == t.account }) {
                MobileScreensUsageAccountScreen(pool: pool, account: acc, windowId: t.window, environment: store.shell?.environment.name ?? "This environment", showUsed: showUsed,
                                                canManage: canManage, base: store.baseURL)
                    .mobileZoomDestination(.usage(t.pool)) // [motion]
            } else {
                Text("This account is no longer reporting limits on the selected environments.")
                    .font(.scaled(16)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    .padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MStyle.screen.ignoresSafeArea())
            }
        }
    }

    private func load() async {
        do {
            #if DEBUG
            // Simulator captures: the fixture answers after a network-like delay.
            if let d = MobileUsageStore.fixtureData() {
                try await Task.sleep(for: .milliseconds(700))
                // `offline`: the Mac does not answer (US2): the last known values stay, marked as such.
                if MobileUsageStore.fixtureMode == "offline" { throw LimitsRequestError(message: "The request timed out.") }
                let report = try JSONDecoder().decode(MobileScreensLimitsReport.self, from: d)
                try? d.write(to: Self.cacheURL(for: store.baseURL), options: .atomic)
                apply(report)
                return
            }
            #endif
            let (d, r) = try await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/usage/limits"))
            let status = (r as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                // A failed request is not "no provider reports limits": show the daemon's answer.
                let body = String(data: d, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
                throw LimitsRequestError(message: body)
            }
            let report = try JSONDecoder().decode(MobileScreensLimitsReport.self, from: d)
            try? d.write(to: Self.cacheURL(for: store.baseURL), options: .atomic)
            apply(report)
            staleFrom = nil
        } catch {
            // Leaving the page or switching environment cancels the request: not a failed refresh.
            guard !Task.isCancelled else { return }
            if pools != nil {
                staleFrom = store.shell?.environment.name ?? "This environment"
            } else {
                self.error = FondationErrorText.describe(error)
            }
        }
    }

    /// New answer: kept in memory for the next visit; an identical answer changes nothing on screen.
    private func apply(_ report: MobileScreensLimitsReport) {
        let manage = report.canManageProviders ?? true
        Self.memory[store.baseURL.absoluteString] = Remembered(pools: report.pools, canManage: manage)
        canManage = manage
        if pools != report.pools { pools = report.pools }
    }

    // MARK: Cache local (dernière réponse par environnement)

    private struct Remembered { let pools: [MobileScreensLimitPool]; let canManage: Bool }
    /// Last answer per environment for this launch: a visit to the tab reads no file.
    @MainActor private static var memory: [String: Remembered] = [:]

    @MainActor private static func lastKnown(for base: URL) -> Remembered? {
        if let m = memory[base.absoluteString] { return m }
        guard let d = try? Data(contentsOf: cacheURL(for: base)),
              let r = try? JSONDecoder().decode(MobileScreensLimitsReport.self, from: d), !r.pools.isEmpty else { return nil }
        let m = Remembered(pools: r.pools, canManage: r.canManageProviders ?? true)
        memory[base.absoluteString] = m
        return m
    }

    static func cacheURL(for base: URL) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let key = base.absoluteString.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return dir.appendingPathComponent("usage-limits-\(String(key)).json")
    }

    // MARK: Groupes par fournisseur, une carte par fenêtre, une barre par compte (parité Mac)

    struct Entry: Identifiable {
        let pool: MobileScreensLimitPool
        let account: MobileScreensLimitAccount
        let window: MobileScreensLimitWindow
        var id: String { "\(pool.id)/\(account.key)/\(window.id)" }
        /// Nom affiché dans la barre : le compte quand une carte en regroupe plusieurs.
        var name: String { pool.accounts.count > 1 ? account.label : pool.label }
    }

    struct WindowGroup: Identifiable {
        let id: String
        let label: String
        let entries: [Entry]
    }

    struct DriverGroup {
        let driver: String
        let label: String
        let windows: [WindowGroup]
        /// Comptes sans fenêtre (non connectés, erreur) : nom et message.
        let notes: [(String, String)]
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

    /// Regroupe les cartes d'un même fournisseur ; les fenêtres de même identifiant forment une carte,
    /// la plus courte d'abord (Session, Weekly, Weekly · modèle), dans l'ordre d'arrivée sinon.
    static func groups(_ pools: [MobileScreensLimitPool]) -> [DriverGroup] {
        var order: [String] = []
        var byDriver: [String: [MobileScreensLimitPool]] = [:]
        for p in pools {
            if byDriver[p.driver] == nil { order.append(p.driver) }
            byDriver[p.driver, default: []].append(p)
        }
        return order.map { d in
            var winOrder: [String] = []
            var entries: [String: [Entry]] = [:]
            var meta: [String: (label: String, minutes: Int)] = [:]
            var notes: [(String, String)] = []
            for p in byDriver[d] ?? [] {
                if p.accounts.isEmpty { notes.append((p.label, "No accounts reported.")) }
                for a in p.accounts {
                    if a.windows.isEmpty { notes.append((p.label, a.error ?? "No limits reported.")) }
                    for w in a.windows {
                        if entries[w.id] == nil { winOrder.append(w.id); meta[w.id] = (w.label, w.windowMinutes ?? Int.max) }
                        entries[w.id, default: []].append(Entry(pool: p, account: a, window: w))
                    }
                }
            }
            let wins = winOrder.enumerated().sorted { l, r in
                let ml = meta[l.element]?.minutes ?? .max, mr = meta[r.element]?.minutes ?? .max
                return ml != mr ? ml < mr : l.offset < r.offset
            }.map { WindowGroup(id: $0.element, label: meta[$0.element]?.label ?? $0.element, entries: entries[$0.element] ?? []) }
            return DriverGroup(driver: d, label: driverLabel(d), windows: wins, notes: notes)
        }
    }

    private func driverGroup(_ g: DriverGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                MobileProviderLogo(provider: g.driver, size: 18).frame(width: 18, height: 18).accessibilityHidden(true)
                Text(g.label).font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.fg)
            }
            .padding(.horizontal, 4)
            .accessibilityAddTraits(.isHeader)
            // A card is the same card only while it shows the same accounts: its figures then roll to
            // new values. Another set of accounts (an older cache replaced) draws a new card in place.
            ForEach(g.windows) { w in windowCard(w).id(g.driver + "|" + w.entries.map(\.id).joined(separator: ",")) }
            ForEach(Array(g.notes.enumerated()), id: \.offset) { _, n in
                Text(g.windows.isEmpty && g.notes.count == 1 ? n.1 : "\(n.0): \(n.1)")
                    .font(.scaled(14)).foregroundStyle(MStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
            }
        }
        .transition(.opacity)
    }

    /// Carte d'une fenêtre : moyenne des comptes ("N% left", tendance face au rythme régulier),
    /// une barre par compte, prochain renouvellement du pool.
    private func windowCard(_ g: WindowGroup) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let now = ctx.date
            let es = g.entries
            let left = es.isEmpty ? 0 : es.map { Double($0.window.remaining) }.reduce(0, +) / Double(es.count)
            let shown = showUsed ? 100 - left : left
            let pace = es.compactMap { $0.window.timeLeftPercent(now: now) }
            let avgPace = pace.isEmpty ? nil : Double(pace.reduce(0, +)) / Double(pace.count)
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(g.label).font(.scaled(15, weight: .medium)).foregroundStyle(MStyle.fg).lineLimit(1)
                    Spacer(minLength: 8)
                    Text("\(Int(shown.rounded()))%").font(.scaled(22, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(MStyle.fg)
                        .contentTransition(.numericText(value: shown))
                        .animation(MobileMotion.spring, value: shown)
                    Text(showUsed ? "used" : "left").font(.scaled(14)).foregroundStyle(MStyle.muted)
                    if let avgPace {
                        // Moins de quota restant que de temps restant : la consommation va plus vite que le rythme régulier.
                        Image(systemName: left < avgPace ? "arrow.up.right" : "arrow.down.right")
                            .font(.scaled(11, weight: .semibold)).foregroundStyle(MStyle.muted)
                            .accessibilityLabel(left < avgPace ? "Using faster than an even pace" : "Using slower than an even pace")
                    }
                }
                VStack(spacing: 8) {
                    ForEach(Array(es.enumerated()), id: \.element.id) { index, e in
                        Button { account_(e.pool, e.account, e.window) } label: {
                            MobileLimitBar(entry: e, now: now, showUsed: showUsed)
                                // A 44 pt touch target laid out at the bar's own height: the bars keep their spacing.
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                                .padding(.vertical, -5)
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Self.segmentLabel(index: index, account: e.name, window: e.window, showUsed: showUsed,
                                                              timeLeft: e.window.timeLeftPercent(now: now),
                                                              resetsIn: e.window.resetLabel(now: now),
                                                              credits: e.account.resetCredits?.availableCount ?? 0))
                        .accessibilityHint("Show account details")
                        .accessibilityAddTraits(.isButton)
                    }
                }
                if es.count > 1, let refill = Self.nextRefill(es.map(\.window), now: now) {
                    Text(refill).font(.scaled(13)).monospacedDigit().foregroundStyle(MStyle.muted)
                } else if es.count == 1, let reset = es.first?.window.resetLabel(now: now) {
                    Text(reset).font(.scaled(13)).monospacedDigit().foregroundStyle(MStyle.muted)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
            .contextMenu {
                Button(showUsed ? "Show percent left" : "Show percent used") { showUsed.toggle() }
            }
        }
    }

    /// Libellé d'accessibilité d'un segment (UsageLimitsPooled.tsx 320-466).
    static func segmentLabel(index: Int, account: String, window w: MobileScreensLimitWindow, showUsed: Bool,
                             timeLeft: Int?, resetsIn: String?, credits: Int) -> String {
        var parts = ["Segment \(index + 1)", account, showUsed ? "\(w.used)% used" : "\(w.remaining)% left"]
        if let timeLeft { parts.append("\(showUsed ? 100 - timeLeft : timeLeft)% of the window left") }
        if let resetsIn { parts.append(resetsIn) }
        if credits > 0 { parts.append(credits == 1 ? "1 reset credit banked" : "\(credits) reset credits banked") }
        return parts.joined(separator: ", ")
    }

    /// UsageLimitsPooled : première remise à venir, part du pool qu'elle rend (poids égal par compte).
    static func nextRefill(_ windows: [MobileScreensLimitWindow], now: Date) -> String? {
        guard !windows.isEmpty else { return nil }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let next = windows.filter { ($0.resetsAtMs ?? 0) > nowMs && $0.used > 0 }.min { ($0.resetsAtMs ?? 0) < ($1.resetsAtMs ?? 0) }
        guard let next else { return nil }
        let percent = Int((Double(next.used) / Double(windows.count)).rounded())
        return percent > 0 ? next.refillLabel(now: now, percent: percent) : nil
    }

    private func account_(_ pool: MobileScreensLimitPool, _ acc: MobileScreensLimitAccount, _ w: MobileScreensLimitWindow) {
        account = AccountTarget(pool: pool.id, account: acc.key, window: w.id)
    }
}

/// Barre d'un compte (parité Mac LimitBar) : part restante à la couleur du compte, part consommée
/// hachurée, repère du rythme régulier, nom et pourcentage dans la barre, compte à rebours à droite.
/// La barre est à sa valeur dès la première image (aucun remplissage depuis zéro à chaque visite)
/// puis glisse vers chaque nouvelle valeur.
struct MobileLimitBar: View {
    let entry: MobileScreensUsageLimits.Entry
    let now: Date
    let showUsed: Bool

    static func accent(_ pool: MobileScreensLimitPool) -> Color {
        if let c = pool.accentColor.flatMap(Color.init(providerHex:)) { return c }
        switch pool.driver {
        case "claude": return FStyle.hex(0xD97757)
        case "codex": return FStyle.hex(0x8B8B8B)
        case "antigravity": return FStyle.hex(0x4C8BF5)
        // Bots are not a vendor: a neutral gray (not Codex's), as on the Mac.
        case "fondation-bot": return FStyle.hex(0xA1A1AA)
        default: return MStyle.emerald
        }
    }

    static func countdown(_ w: MobileScreensLimitWindow, now: Date) -> String? {
        guard let r = w.resetsAtMs else { return nil }
        let s = Int(Double(r) / 1000 - now.timeIntervalSince1970)
        if s <= 0 { return "now" }
        let d = s / 86400, h = (s % 86400) / 3600, mi = (s % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(mi)m" }
        return "\(max(1, mi))m"
    }

    var body: some View {
        let w = entry.window
        let value = showUsed ? w.used : w.remaining
        let fill = Double(value) / 100
        let pace = w.timeLeftPercent(now: now).map { Double(showUsed ? 100 - $0 : $0) / 100 }
        let accent = Self.accent(entry.pool)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                shape.fill(MStyle.fg.opacity(0.05))
                MobileLimitHatch().stroke(MStyle.fg.opacity(0.08), lineWidth: 1).clipShape(shape)
                shape.fill(MStyle.screen)
                    .overlay(shape.fill(LinearGradient(colors: [accent.opacity(0.55), accent.opacity(0.38)], startPoint: .leading, endPoint: .trailing)))
                    .frame(width: width * fill)
                if let pace {
                    // The even-pace mark as two ticks on the edges: one line through the middle crossed
                    // the account name and its percent ("82|%", BT1).
                    VStack(spacing: 0) {
                        Capsule().fill(MStyle.fg.opacity(0.9)).frame(width: 2, height: 7)
                        Spacer(minLength: 0)
                        Capsule().fill(MStyle.fg.opacity(0.9)).frame(width: 2, height: 7)
                    }
                    .frame(height: 34)
                    .offset(x: min(width - 2, max(0, width * pace - 1)))
                    .accessibilityHidden(true)
                }
                HStack(spacing: 6) {
                    Text(entry.name).font(entry.pool.appearance.nameFont(size: 13, base: .medium))
                        .foregroundStyle(MStyle.fg.opacity(0.92)).lineLimit(1)
                    Text("\(value)%").font(.scaled(13, weight: .semibold)).monospacedDigit().foregroundStyle(MStyle.fg)
                        .contentTransition(.numericText(value: Double(value)))
                    Spacer(minLength: 6)
                    if let reset = Self.countdown(w, now: now) {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.clockwise").font(.scaled(9, weight: .semibold))
                            Text(reset).font(.scaled(11)).monospacedDigit()
                        }
                        .foregroundStyle(MStyle.fg.opacity(0.85))
                        .padding(.horizontal, 6).frame(height: 20)
                        .background(Capsule().fill(Color.black.opacity(0.5)))
                    }
                    Image(systemName: "chevron.right").font(.scaled(11, weight: .semibold)).foregroundStyle(MStyle.chevron)
                }
                .padding(.leading, 10).padding(.trailing, 8)
            }
            .clipShape(shape)
        }
        .frame(height: 34)
        .contentShape(shape)
        .animation(MobileMotion.spring, value: value)
    }
}

/// Hachures diagonales de la part consommée.
struct MobileLimitHatch: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        var x = -r.height
        while x < r.width {
            p.move(to: CGPoint(x: x, y: r.height))
            p.addLine(to: CGPoint(x: x + r.height, y: 0))
            x += 6
        }
        return p
    }
}

/// Écran "Account" (UsageLimitsPooled.tsx 740-872).
struct MobileScreensUsageAccountScreen: View {
    let pool: MobileScreensLimitPool
    let account: MobileScreensLimitAccount
    let windowId: String
    let environment: String
    let showUsed: Bool
    var canManage = true
    var base: URL? = nil
    @State private var revealed = false

    var body: some View {
        // Découpé en sous-vues : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                ForEach(orderedWindows) { w in windowCard(w) }
                sourceCard
                if let credits = account.resetCredits, let base {
                    MobileScreensResetCreditsCard(base: base, accountKey: account.key, credits: credits, canManage: canManage)
                }
            }
            .padding(20)
        }
        .background(MStyle.screen.ignoresSafeArea())
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var orderedWindows: [MobileScreensLimitWindow] {
        account.windows.filter { $0.id == windowId } + account.windows.filter { $0.id != windowId }
    }

    private var header: some View {
        let icon: String = revealed ? "eye.slash" : "eye"
        let a11y: String = revealed ? "Hide account email" : "Reveal account email"
        let address: String = account.email ?? account.label
        let shown: String = revealed ? address : String(repeating: "•", count: max(6, address.count))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(pool.label).font(.scaled(22, weight: .bold)).foregroundStyle(MStyle.fg)
                Spacer()
                Button { revealed.toggle() } label: {
                    Image(systemName: icon).font(.scaled(15)).foregroundStyle(MStyle.muted)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(a11y)
            }
            Text(shown)
                .font(.scaled(14)).foregroundStyle(MStyle.muted).textSelection(.enabled)
        }
    }

    private func windowCard(_ w: MobileScreensLimitWindow) -> some View {
        let value: String = showUsed ? "\(w.used)% used" : "\(w.remaining)% left"
        return VStack(alignment: .leading, spacing: 4) {
            Text(w.label).font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.fg)
            Text(value)
                .font(.scaled(30, weight: .bold)).monospacedDigit().foregroundStyle(MStyle.fg)
            if let r = w.resetLabel(now: .now) { Text(r).font(.scaled(14)).foregroundStyle(MStyle.muted) }
            if let pace = w.evenPaceLabel(now: .now, showUsed: showUsed) {
                Text(pace).font(.scaled(14)).monospacedDigit().foregroundStyle(MStyle.muted)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
    }

    static func sourceName(_ driver: String) -> String {
        switch driver {
        case "claude": "Anthropic usage API"
        case "codex": "Codex app server"
        case "antigravity": "Antigravity CLI"
        default: "Provider"
        }
    }

    private var sourceCard: some View {
        let observed: Date = Date(timeIntervalSince1970: Double(account.observedAtMs) / 1000)
        let updated: String = observed.formatted(.relative(presentation: .named))
        return VStack(alignment: .leading, spacing: 4) {
            Text("Source").font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.fg)
            Text("\(environment) · \(Self.sourceName(pool.driver))").font(.scaled(14)).foregroundStyle(MStyle.muted)
            Text("Updated \(updated)")
                .font(.scaled(14)).foregroundStyle(MStyle.muted)
        }
    }
}

// MARK: - ChatGPT shared usage

/// Sous le choix de période de l'écran Usage : un compte Codex connecté par ChatGPT partage son quota avec
/// ChatGPT ; "Manage usage" ouvre la page d'usage de ChatGPT. Comptes : "<fournisseur> on <environnement>"
/// (accountLabel de collectExternalUsageLinks), jamais l'adresse du compte.
struct MobileScreensChatGptUsageSummary: View {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.openURL) private var openURL
    @State private var hasCodex = false
    static let usageURL = URL(string: "https://chatgpt.com/#settings/Usage")!

    var body: some View {
        // VStack et non Group : un Group vide ne lance pas son .task.
        VStack(alignment: .leading, spacing: 0) {
            if hasCodex {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 12) {
                        HStack(spacing: 8) {
                            MobileProviderLogo(provider: "openai", size: 16).frame(width: 16, height: 16)
                            Text("ChatGPT shared usage").font(.scaled(14)).foregroundStyle(MStyle.fg)
                        }
                        Spacer()
                        Button { openURL(Self.usageURL) } label: {
                            Text("Manage usage").font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.primary)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(.isLink)
                    }
                    Text("Codex on \(store.shell?.environment.name ?? "this environment"). Open ChatGPT with the account you connected.")
                        .font(.scaled(12)).foregroundStyle(MStyle.muted)
                }
            }
        }
        .task(id: store.baseURL) {
            guard let (d, r) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/usage/limits")),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let report = try? JSONDecoder().decode(MobileScreensLimitsReport.self, from: d) else { hasCodex = false; return }
            hasCodex = report.pools.contains { $0.driver == "codex" && $0.accounts.contains { $0.plan != nil } }
        }
    }
}


/// Chargement des limites : la forme des cartes (fournisseur, fenêtre, barre, renouvellement) avec un
/// reflet qui balaie, au lieu d'une roue seule dans le coin.
struct MobileLimitsSkeleton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(0..<2, id: \.self) { group in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Circle().frame(width: 18, height: 18)
                        bone(width: group == 0 ? 64 : 52, height: 12)
                    }
                    .padding(.horizontal, 4)
                    ForEach(0..<(group == 0 ? 2 : 1), id: \.self) { card in
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(alignment: .center) {
                                bone(width: card == 0 ? 92 : 74, height: 12)
                                Spacer()
                                bone(width: 54, height: 20)
                            }
                            VStack(spacing: 10) {
                                ForEach(0..<(group == 0 ? 3 : 1), id: \.self) { _ in
                                    Capsule().frame(height: 8)
                                }
                            }
                            bone(width: 120, height: 10)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
                    }
                }
            }
        }
        .foregroundStyle(MStyle.overlay.opacity(0.07))
        .overlay {
            GeometryReader { geo in
                LinearGradient(colors: [.clear, MStyle.overlay.opacity(0.07), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: geo.size.width * 0.6)
                    .offset(x: phase * geo.size.width * 1.3)
                    .blendMode(.plusLighter)
            }
            .allowsHitTesting(false)
            .mask(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .opacity(reduceMotion ? 0 : 1)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { phase = 1.1 }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading limits")
    }

    private func bone(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous).frame(width: width, height: height)
    }
}
