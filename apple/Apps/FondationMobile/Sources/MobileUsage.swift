import Charts
import FondationKit
import SwiftUI

// Onglet Usage iOS, calqué sur UsageRouteScreen de l'app (vue étroite) :
// Cost / Tokens / Limits, puis période 24h / 7d / 30d / 90d, résumé, graphe
// ("Daily cost", "Hourly processed tokens"...), Totals (2 colonnes), By type, By model.

struct MobileUsageScreen: View {
    @Bindable var store: FondationStoreViewModel
    /// Pushed inside another navigation stack (Settings) instead of being a tab root.
    var embedded = false
    /// Limits par défaut (parité Mac) ; nouvelle clé pour ne pas garder l'ancien choix « cost ».
    @AppStorage("mobile.usage.tab") private var view = "limits"
    @AppStorage("mobile.usage.days") private var days = 30
    @State private var report: UsageReport?
    @State private var error: String?
    @State private var loading = false
    /// Clé (environnement, période, agents) du rapport affiché : le cache client sert la première image.
    @State private var reportKey: String?
    /// Premier balayage des journaux en cours sur le daemon (aucun rapport encore).
    @State private var scan: UsageScanProgress?
    @AppStorage("activity.usage.agentConsent") private var agentConsent = ""
    @State private var allowClaude = true
    /// [ios-screens] UsageRouteScreen environmentMenu : l'environnement peut être désélectionné
    /// (« Select an environment to see usage. »).
    @State private var envSelected = true
    /// [w4] Fournisseurs masqués par le menu « Filters ».
    @State private var hiddenProviders: Set<String> = []
    /// [ui-mode] Simple: limits only (gauge, reset, plan). Cost and token charts and filters: advanced.
    @UIModeSetting private var uiMode
    private var shownView: String { uiMode == .advanced ? view : "limits" }

    private static let periods: [MobileUsageSegments<Int>.Option] = [
        .init(value: 1, label: "24h", accessibility: "Past 24 hours"), .init(value: 7, label: "7d", accessibility: "Past 7 days"),
        .init(value: 30, label: "30d", accessibility: "Past 30 days"), .init(value: 90, label: "90d", accessibility: "Past 90 days"),
    ]
    private static let views: [MobileUsageSegments<String>.Option] = [
        .init(value: "cost", label: "Cost", accessibility: "Cost"), .init(value: "tokens", label: "Tokens", accessibility: "Tokens"),
        .init(value: "limits", label: "Limits", accessibility: "Limits"),
    ]

    /// Starts from the cached report of this environment and period, so a visit draws the totals and the
    /// chart on its first frame instead of a scanning placeholder that then jumps to the content.
    init(store: FondationStoreViewModel, embedded: Bool = false) {
        _store = Bindable(store)
        self.embedded = embedded
        let defaults = UserDefaults.standard
        let days = defaults.object(forKey: "mobile.usage.days") as? Int ?? 30
        let agents = defaults.string(forKey: "activity.usage.agentConsent") == "allowed"
        let key = MobileUsageCache.key(base: store.baseURL, days: days, agents: agents)
        if let cached = MobileUsageCache.read(key) {
            _report = State(initialValue: cached)
            _reportKey = State(initialValue: key)
        }
    }

    var body: some View {
        // Opened from Settings (hidden Usage tab, search): the settings stack already gives the bar.
        if embedded { page } else { NavigationStack { page } }
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if uiMode == .advanced {
                    MobileUsageSegments(options: Self.views, selection: $view, height: 36)
                        .accessibilityLabel("Usage")
                }
                content
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 36)
        }
        .refreshable { await load() }
        .background(MStyle.screen.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .mobileTransparentHeader()
        .toolbar {
            // Inside Settings the stack's own title already says "Usage".
            if !embedded {
                ToolbarItem(placement: .topBarLeading) {
                    MobilePageTitle(text: "Usage")
                        .accessibilityAddTraits(.isHeader)
                }
                .withoutGlass()
            }
            // UsageRouteScreen environmentMenu: shown once an environment exists. One daemon here,
            // so "All environments" and that environment are both selected.
            if let env = store.shell?.environment, uiMode == .advanced {
                ToolbarItem(placement: .topBarTrailing) {
                    // [w4] « Filters » en coût / tokens (environnements puis fournisseurs),
                    // « Filter usage environments » en Limits.
                    let filterTitle = view == "limits" ? "Filter usage environments" : "Filters"
                    Menu {
                        Section(filterTitle) {
                            Button { envSelected = true } label: {
                                if envSelected { Label("All environments", systemImage: "checkmark") } else { Text("All environments") }
                            }
                            Button { envSelected.toggle() } label: {
                                if envSelected { Label(env.name, systemImage: "checkmark") } else { Text(env.name) }
                            }
                        }
                        if view != "limits", let r = report {
                            let ids = Self.providerRows(r).map(\.id).sorted()
                            if !ids.isEmpty {
                                Section {
                                    Button { hiddenProviders = [] } label: {
                                        if hiddenProviders.isEmpty { Label("All providers", systemImage: "checkmark") } else { Text("All providers") }
                                    }
                                    ForEach(ids, id: \.self) { id in
                                        Button {
                                            if hiddenProviders.contains(id) { hiddenProviders.remove(id) } else { hiddenProviders.insert(id) }
                                        } label: {
                                            if hiddenProviders.contains(id) { Text(Self.providerLabel(id)) } else { Label(Self.providerLabel(id), systemImage: "checkmark") }
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        let customized = !envSelected || (view != "limits" && !hiddenProviders.isEmpty)
                        Image(systemName: customized ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease").font(.scaled(17, weight: .medium))
                            .foregroundStyle(MStyle.fg)
                    }
                    .accessibilityLabel(filterTitle)
                }
            }
        }
        // Reruns on reconnect too, so an error shown while offline clears once the daemon answers.
        .task(id: "\(store.baseURL.absoluteString)-\(store.isConnected)-\(days)") { await load() }
    }

    private var metric: String { view == "tokens" ? "tokens" : "cost" }

    /// At least one environment is paired. `isConnected` is not the gate: it drops during a
    /// reconnect (or after one failed shell refresh) while the daemon still serves usage, and
    /// "Connect an environment" must only show when there is truly nothing to connect to.
    static func hasEnvironment(saved: Int, hasShell: Bool, connected: Bool) -> Bool {
        saved > 0 || hasShell || connected
    }

    private var hasEnvironment: Bool {
        Self.hasEnvironment(saved: MobileEnvironmentStore.shared.saved.count, hasShell: store.shell != nil, connected: store.isConnected)
    }

    /// Première image depuis le cache de l'appareil, puis le rapport du daemon : servi tout de suite
    /// depuis son propre cache et redemandé tant qu'il se met à jour (`refreshing`), ou, au tout
    /// premier balayage (`pending`), avancement affiché jusqu'au rapport.
    private func load() async {
        guard hasEnvironment else { return }
        let agents = UserDefaults.standard.string(forKey: "activity.usage.agentConsent") == "allowed"
        let key = MobileUsageCache.key(base: store.baseURL, days: days, agents: agents)
        if reportKey != key {
            report = MobileUsageCache.read(key)
            reportKey = key
            scan = nil
            error = nil // another period's failure is not this one's
        }
        loading = true
        defer { loading = false }
        do {
            for attempt in 0..<900 {
                let r = try await store.fetchUsage(days: days, includeAgents: agents, progress: agents)
                guard reportKey == key else { return }
                if r.pending == true {
                    withAnimation(MobileMotion.snappy) { scan = r.progress }
                } else {
                    // Same totals as on screen (cache, or a refresh that found nothing new): no update.
                    if report != r {
                        // The first report replaces the scanning placeholder with a fade; later ones
                        // only roll the figures (their own content transitions).
                        if report == nil { withAnimation(MobileMotion.snappy) { report = r } } else { report = r }
                    }
                    scan = nil
                    error = nil
                    MobileUsageCache.write(r, key: key)
                }
                guard r.pending == true || r.refreshing == true, attempt < 899 else { break }
                try await Task.sleep(for: .milliseconds(r.pending == true ? 400 : 1200))
            }
        } catch is CancellationError {
        } catch {
            // A quick period switch cancels this request (URLError.cancelled, not a
            // CancellationError): its failure must not show over the new period (US2).
            guard !Task.isCancelled, reportKey == key else { return }
            self.error = FondationErrorText.describe(error)
        }
    }

    @ViewBuilder
    private var content: some View {
        if !hasEnvironment {
            note("Connect an environment to see usage.")
        } else if shownView == "limits" {
            MobileScreensUsageLimits(store: store) // [ios-screens] UsageLimitsPooled
        } else {
            if agentConsent.isEmpty { usageAccessCard }
            periodPicker
            if envSelected { MobileScreensChatGptUsageSummary(store: store) } // [ios-screens] ChatGptUsageSummary.tsx
            if !envSelected {
                note("Select an environment to see usage.")
            } else if let r = report {
                // [ios-parity2] Échec d'actualisation, derniers totaux gardés.
                if let error { Text("\(error) Showing saved totals.").font(.scaled(13)).foregroundStyle(MStyle.muted) }
                summary(r)
                chartCard(r)
                providers(r)
                if Self.processed(r.totals) > 0 { // else rows of zeros
                    totals(r)
                    byType(r)
                    byModel(r)
                }
                byConversation(r)
            } else if let error {
                errorCard(error)
            } else {
                scanningCard // [ios-screens] UsageRouteScreen.tsx:360
            }
        }
    }

    /// UsageAccessCard.tsx: asks once before reading agents' own usage records (Claude Code transcripts here).
    private var usageAccessCard: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(spacing: 6) {
                Text("Show agent usage?").font(.scaled(17, weight: .semibold)).foregroundStyle(MStyle.fg)
                Text("Fondation reads these from each agent, system-wide. Pick which agents to allow.")
                    .font(.scaled(15)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    MobileProviderLogo(provider: "claude", size: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Claude Code").font(.scaled(16)).foregroundStyle(MStyle.fg)
                        // UsageAccessCard.tsx:129 : « <environnement> · <détail> » dès que plusieurs environnements existent.
                        Text(MobileEnvironmentStore.shared.saved.count > 1 ? "\(store.shell?.environment.name ?? "This environment") · Session history" : "Session history")
                            .font(.scaled(13)).foregroundStyle(MStyle.muted)
                    }
                    Spacer()
                    Toggle("Claude Code", isOn: $allowClaude).labelsHidden().accessibilityLabel("Claude Code")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
                Text("Your choice is saved on this device.")
                    .font(.scaled(13)).foregroundStyle(MStyle.muted).padding(.horizontal, 16)
                Text("You can change this for each agent in web or desktop Settings → Providers.") // [ios-parity2] UsageAccessCard footer
                    .font(.scaled(13)).foregroundStyle(MStyle.muted).padding(.horizontal, 16)
            }
            VStack(spacing: 10) {
                Button { answer(allowClaude) } label: {
                    Text("Allow").font(.scaled(16, weight: .semibold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 48).background(MStyle.primary, in: Capsule())
                }
                .buttonStyle(.plain).disabled(!allowClaude).opacity(allowClaude ? 1 : 0.5)
                Button { answer(false) } label: {
                    Text("Don't allow").font(.scaled(16, weight: .semibold)).foregroundStyle(MStyle.fg)
                        .frame(maxWidth: .infinity).frame(height: 48).background(MStyle.overlay.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 8)
    }

    private func answer(_ allow: Bool) {
        agentConsent = allow ? "allowed" : "denied"
        Task { await load() }
    }

    private var periodPicker: some View {
        MobileUsageSegments(options: Self.periods, selection: $days, height: 32)
            .accessibilityLabel("Period")
    }

    /// Premier balayage des journaux : avancement réel (octets lus) au lieu d'une page vide.
    private var scanningCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(MStyle.muted)
                Text("Scanning provider transcripts…").font(.scaled(15)).foregroundStyle(MStyle.muted)
            }
            if let scan, scan.filesTotal > 0 {
                ProgressView(value: scan.fraction).tint(MStyle.primary)
                    .animation(MobileMotion.snappy, value: scan.fraction)
                Text("\(scan.filesDone.formatted()) of \(scan.filesTotal.formatted()) files · \(Int((scan.fraction * 100).rounded()))%")
                    .font(.scaled(13)).monospacedDigit().foregroundStyle(MStyle.muted)
                    .contentTransition(.numericText())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 24)
        .accessibilityElement(children: .combine)
    }

    // MARK: Résumé

    private func summary(_ r: UsageReport) -> some View {
        // Journaux lus ou servis par l'index : toutes les sessions de la période.
        let sessions = Int(r.agentScan.map { $0.filesScanned + $0.filesCached } ?? r.totals.threads)
        return VStack(alignment: .leading, spacing: 6) {
            let total = metric == "cost" ? Self.usd(r.totals.costUsd) : Self.compact(Self.processed(r.totals))
            Text(total)
                .font(.scaled(34, weight: .semibold)).monospacedDigit().foregroundStyle(MStyle.fg)
                .contentTransition(.numericText()).animation(MobileMotion.snappy, value: total) // [motion] chiffres qui roulent
            Text("\(sessions) \(sessions == 1 ? "session" : "sessions")\(metric == "cost" ? " · API estimate" : "")")
                .font(.scaled(13)).foregroundStyle(MStyle.tertiary)
        }
        .padding(.top, 4)
    }

    // MARK: Graphe

    private struct Point: Identifiable { let id: Int; let label: String; let value: Double }

    private func points(_ r: UsageReport) -> [Point] {
        if days == 1, let hours = r.byHour {
            return hours.enumerated().map { i, h in
                Point(id: i, label: String(h.hour.suffix(2)) + "h",
                      value: metric == "cost" ? h.costUsd : Double(h.inputTokens + h.outputTokens + h.cacheReadTokens + h.cacheWriteTokens))
            }
        }
        return r.byDay.enumerated().map { i, d in
            Point(id: i, label: String(d.day.suffix(5)),
                  value: metric == "cost" ? d.costUsd : Double(d.inputTokens + d.outputTokens + d.cacheReadTokens + d.cacheWriteTokens))
        }
    }

    private func chartCard(_ r: UsageReport) -> some View {
        let pts = points(r)
        let title = days == 1 ? (metric == "cost" ? "Hourly cost" : "Hourly processed tokens")
                              : (metric == "cost" ? "Daily cost" : "Daily processed tokens")
        return VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.fg)
            // All zeros drew a flat line at mid-height, like a real expense.
            if pts.allSatisfy({ $0.value <= 0 }) {
                Text(metric == "cost" && Self.processed(r.totals) > 0 ? "No priced usage in this period." : "No usage in this period.").font(.scaled(14)).foregroundStyle(MStyle.muted)
                    .frame(maxWidth: .infinity, minHeight: 140)
            } else {
                Chart(pts) { p in
                    AreaMark(x: .value("Period", p.id), y: .value("Value", p.value))
                        .foregroundStyle(FStyle.hex(0xD97757).opacity(0.14))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("Period", p.id), y: .value("Value", p.value))
                        .foregroundStyle(FStyle.hex(0xD97757))
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .interpolationMethod(.monotone)
                }
                .chartXAxis {
                    AxisMarks(values: [0, pts.count / 2, max(pts.count - 1, 0)]) { v in
                        AxisValueLabel {
                            if let i = v.as(Int.self), pts.indices.contains(i) {
                                Text(pts[i].label).font(.scaled(11)).foregroundStyle(MStyle.tertiary)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { v in
                        AxisGridLine().foregroundStyle(MStyle.border)
                        AxisValueLabel {
                            if let d = v.as(Double.self) {
                                Text(metric == "cost" ? Self.usd(d) : Self.compact(UInt64(max(d, 0))))
                                    .font(.scaled(11)).foregroundStyle(MStyle.tertiary)
                            }
                        }
                    }
                }
                .frame(height: 180)
                .accessibilityLabel("\(title) by provider")
            }
        }
        .padding(16)
        .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
    }

    // MARK: Totals

    private func totals(_ r: UsageReport) -> some View {
        let t = r.totals
        let savings = r.byModel.reduce(0.0) { acc, m in
            guard let rates = m.rates, rates.count == 4 else { return acc }
            return acc + Double(m.cacheReadTokens) * (rates[0] - rates[2]) / 1_000_000
        }
        let unpriced = r.byModel.filter { $0.priceSource == "unpriced" }.reduce(UInt64(0)) {
            $0 + $1.inputTokens + $1.outputTokens + $1.cacheReadTokens + $1.cacheWriteTokens
        }
        let processed = Self.processed(t)
        // UsageRouteScreen totals: one detail line under each value.
        // [ios-parity2] Moyenne par heure active sur 24h, par jour actif sinon.
        let activeDays = days == 1
            ? (r.byHour ?? []).filter { $0.inputTokens + $0.outputTokens + $0.cacheReadTokens + $0.cacheWriteTokens > 0 }.count
            : r.byDay.filter { $0.inputTokens + $0.outputTokens + $0.cacheReadTokens + $0.cacheWriteTokens > 0 }.count
        let observed = t.cacheReadTokens + t.inputTokens
        let cachedShare: String? = observed == 0 ? nil : {
            let pct = Double(t.cacheReadTokens) / Double(observed) * 100
            return (pct > 99.9 && t.inputTokens > 0 ? ">99.9%" : String(format: "%.1f%%", pct)) + " of observed input"
        }()
        let items: [(String, String, String?)] = [
            ("Processed tokens", Self.compact(processed), activeDays > 0 ? (days == 1 ? "\(Self.compact(processed / UInt64(activeDays))) per active hour"
                                                               : "\(Self.compact(processed / UInt64(activeDays))) per active day") : nil),
            ("Cache savings", Self.usd(savings), t.costUsd > 0 ? String(format: "%.1fx the raw cost", savings / t.costUsd) : "vs full input rates"),
            ("Cached input", Self.compact(t.cacheReadTokens), cachedShare),
            ("Uncached input", Self.compact(t.inputTokens), t.cacheWriteTokens > 0 ? "\(Self.compact(t.cacheWriteTokens)) tokens written to cache" : nil),
            ("Output", Self.compact(t.outputTokens), "incl. \(Self.compact(t.reasoningTokens ?? 0)) reasoning"), // [ios-screens]
            ("Unpriced", processed == 0 ? "0%" : String(format: "%.1f%%", Double(unpriced) / Double(processed) * 100), "of records, excluded from cost"),
        ]
        return section("Totals") {
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: 16) {
                ForEach(items, id: \.0) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.0).font(.scaled(14)).foregroundStyle(MStyle.muted)
                        Text(item.1).font(.scaled(20, weight: .medium)).monospacedDigit().foregroundStyle(MStyle.fg)
                        if let detail = item.2 {
                            Text(detail).font(.scaled(12)).foregroundStyle(MStyle.muted).lineLimit(2)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(16)
        }
    }

    // MARK: By type

    private func byType(_ r: UsageReport) -> some View {
        let t = r.totals
        let segments: [(String, Double, Double)] = metric == "cost"
            ? Self.costByType(r).map { ($0.0, $0.1, $0.2) }.filter { $0.0 != "Other" || $0.1 > 0 }
            : [("Input", Double(t.inputTokens), 0.6), ("Cache read", Double(t.cacheReadTokens), 0.3),
               ("Cache write", Double(t.cacheWriteTokens), 0.72)] + Self.outputSegments(t)
        let total = max(segments.reduce(0) { $0 + $1.1 }, 0.000_001)
        return section(metric == "cost" ? "Cost" : "Tokens") {
            VStack(alignment: .leading, spacing: 12) {
                Text("By type").font(.scaled(14)).foregroundStyle(MStyle.muted)
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        ForEach(segments, id: \.0) { s in
                            Rectangle().fill(MStyle.fg.opacity(s.2))
                                .frame(width: max(0, geo.size.width * s.1 / total - 2))
                        }
                    }
                }
                .frame(height: 8)
                .clipShape(Capsule())
                ForEach(segments, id: \.0) { s in
                    HStack {
                        Circle().fill(MStyle.fg.opacity(s.2)).frame(width: 8, height: 8)
                        Text(s.0).font(.scaled(14)).foregroundStyle(MStyle.muted)
                        Spacer()
                        Text(metric == "cost" ? Self.usd(s.1) : Self.compact(UInt64(s.1)))
                            .font(.scaled(14)).monospacedDigit().foregroundStyle(MStyle.fg)
                    }
                    .accessibilityElement(children: .combine)
                }
                // [ios-screens] UsageRouteScreen ShareBar "By speed" : seulement en coût, avec du fast/ultrafast.
                let fast = t.fastCostUsd ?? 0, ultra = t.ultrafastCostUsd ?? 0
                if metric == "cost" && fast + ultra > 0 {
                    Divider().overlay(MStyle.borderSubtle)
                    MobileScreensSpeedBar(standard: max(0, t.costUsd - fast - ultra), fast: fast, ultrafast: ultra,
                                          premium: t.speedPremiumUsd ?? 0, usd: Self.usd)
                }
            }
            .padding(16)
        }
    }

    // MARK: Providers

    /// [ios-parity2] Une ligne par fournisseur, part du coût ou des tokens.
    struct ProviderRow: Identifiable { let id: String; let cost: Double; let tokens: UInt64 }

    static func providerRows(_ r: UsageReport) -> [ProviderRow] {
        var acc: [String: (Double, UInt64)] = [:]
        for m in r.byModel {
            let key = m.provider.isEmpty ? m.source : m.provider
            acc[key, default: (0, 0)].0 += m.costUsd
            acc[key, default: (0, 0)].1 += m.totalTokens
        }
        return acc.map { ProviderRow(id: $0.key, cost: $0.value.0, tokens: $0.value.1) }.filter { $0.cost > 0 || $0.tokens > 0 }
    }

    static func providerLabel(_ p: String) -> String {
        switch p.lowercased() {
        case "claude", "claudeagent", "claude-code", "anthropic": "Claude Code"
        case "codex", "openai": "Codex"
        case "gemini", "google": "Gemini"
        case "fondation": "Fondation"
        default: p.prefix(1).uppercased() + p.dropFirst()
        }
    }

    @ViewBuilder
    private func providers(_ r: UsageReport) -> some View {
        let cost = metric == "cost"
        let rows = Self.providerRows(r).filter { !hiddenProviders.contains($0.id) }.sorted { cost ? $0.cost > $1.cost : $0.tokens > $1.tokens }
        let totalCost = max(rows.reduce(0) { $0 + $1.cost }, 0.000_001)
        let totalTokens = max(Double(rows.reduce(UInt64(0)) { $0 + $1.tokens }), 1)
        if !rows.isEmpty {
            section("Providers") {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { i, p in
                        let share = cost ? p.cost / totalCost : Double(p.tokens) / totalTokens
                        let pct = String(format: "%.1f%%", share * 100)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                MobileProviderLogo(provider: p.id, size: 16)
                                Text(Self.providerLabel(p.id)).font(.scaled(16)).foregroundStyle(MStyle.fg)
                                Spacer()
                                Text(cost ? Self.usd(p.cost) : Self.compact(p.tokens))
                                    .font(.scaled(16)).monospacedDigit().foregroundStyle(MStyle.fg)
                            }
                            Text(cost ? "\(pct) of cost · \(Self.compact(p.tokens)) \(p.tokens == 1 ? "token" : "tokens")"
                                      : "\(pct) of tokens · \(Self.usd(p.cost))")
                                .font(.scaled(13)).monospacedDigit().foregroundStyle(MStyle.muted)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .overlay(alignment: .top) { if i > 0 { Divider().overlay(MStyle.borderSubtle) } }
                        .accessibilityElement(children: .ignore)
                        // [w4] Nom, montant, part (« of cost » / « of tokens »), puis l'autre mesure.
                        .accessibilityLabel([Self.providerLabel(p.id), cost ? Self.usd(p.cost) : "\(Self.compact(p.tokens)) tokens",
                                             cost ? "\(pct) of cost" : "\(pct) of tokens",
                                             cost ? "\(Self.compact(p.tokens)) tokens" : Self.usd(p.cost)].joined(separator: ", "))
                    }
                }
            }
        }
    }

    // MARK: By model

    private func byModel(_ r: UsageReport) -> some View {
        let models = r.byModel
            .filter { $0.costUsd > 0 || $0.inputTokens + $0.outputTokens > 0 }
            .filter { !hiddenProviders.contains($0.provider.isEmpty ? $0.source : $0.provider) } // [w4] Filters
            .sorted { metric == "cost" ? $0.costUsd > $1.costUsd : Self.tokens($0) > Self.tokens($1) }
        let total = max(metric == "cost" ? models.reduce(0) { $0 + $1.costUsd } : Double(models.reduce(0) { $0 + Self.tokens($1) }), 0.000_001)
        return Group {
            if !models.isEmpty {
                section("By model") {
                    VStack(spacing: 14) {
                        ForEach(models) { m in
                            let value = metric == "cost" ? m.costUsd : Double(Self.tokens(m))
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(m.model).font(.scaled(16, weight: .medium)).foregroundStyle(MStyle.fg).lineLimit(2)
                                    Spacer()
                                    Text(metric == "cost" ? (m.priceSource == "unpriced" ? "Unpriced" : Self.usd(m.costUsd)) : Self.compact(Self.tokens(m)))
                                        .font(.scaled(16, weight: .medium)).monospacedDigit().foregroundStyle(MStyle.fg)
                                }
                                HStack {
                                    Text(String(format: "%.1f%% of %@", value / total * 100, metric == "cost" ? "cost" : "tokens")).font(.scaled(14)).monospacedDigit()
                                        .foregroundStyle(MStyle.muted)
                                    Spacer()
                                    Text("\(Self.compact(Self.tokens(m))) tokens").font(.scaled(14)).monospacedDigit()
                                        .foregroundStyle(MStyle.muted)
                                }
                                GeometryReader { geo in
                                    Capsule().fill(FStyle.hex(0xD97757)).frame(width: max(2, geo.size.width * value / total))
                                }
                                .frame(height: 4)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    // MARK: By chat

    /// Conversations de la période (registre d'usage du daemon) : un fil supprimé garde ses
    /// chiffres et s'affiche "Deleted conversation".
    @ViewBuilder
    private func byConversation(_ r: UsageReport) -> some View {
        let threads = Array((r.byThread ?? []).filter { $0.totalTokens > 0 || $0.costUsd > 0 }.prefix(20))
        if !threads.isEmpty {
            section("By chat") {
                VStack(spacing: 0) {
                    ForEach(Array(threads.enumerated()), id: \.element.id) { i, t in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.title).font(.scaled(16)).foregroundStyle(t.isDeleted ? MStyle.muted : MStyle.fg).lineLimit(1)
                                Text("\(t.runs) \(t.runs == 1 ? "turn" : "turns") · \(Self.compact(t.totalTokens)) tokens")
                                    .font(.scaled(13)).monospacedDigit().foregroundStyle(MStyle.muted)
                            }
                            Spacer()
                            Text(Self.usd(t.costUsd)).font(.scaled(16)).monospacedDigit().foregroundStyle(MStyle.fg)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .overlay(alignment: .top) { if i > 0 { Divider().overlay(MStyle.borderSubtle) } }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    // MARK: Aides

    private func section<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.muted).padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            c().frame(maxWidth: .infinity, alignment: .leading)
                .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
        }
    }

    /// Usage request failed with nothing cached: the real error and a way to try again.
    private func errorCard(_ message: String) -> some View {
        VStack(spacing: 12) {
            Text("Could not load usage from \(store.environmentLabel).")
                .font(.scaled(15, weight: .medium)).foregroundStyle(MStyle.fg)
            Text(message).font(.scaled(13)).foregroundStyle(MStyle.muted)
            Button {
                if !store.isConnected { store.retryConnectionNow() }
                error = nil
                Task { await load() }
            } label: {
                Text("Retry").font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.fg)
                    .padding(.horizontal, 20).frame(height: 36).background(MStyle.overlay.opacity(0.1), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.vertical, 48)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.scaled(15)).foregroundStyle(MStyle.muted)
            .frame(maxWidth: .infinity).multilineTextAlignment(.center).padding(.vertical, 64)
    }

    /// [w4] Les tokens de réflexion à part (« Thinking »), le reste en « Other output ».
    static func outputSegments(_ t: UsageTotals) -> [(String, Double, Double)] {
        let thinking = min(t.reasoningTokens ?? 0, t.outputTokens)
        guard thinking > 0 else { return [("Output", Double(t.outputTokens), 1.0)] }
        return [("Thinking", Double(thinking), 0.45), ("Other output", Double(t.outputTokens - thinking), 1.0)]
    }

    static func tokens(_ m: ModelUsage) -> UInt64 { m.inputTokens + m.outputTokens + m.cacheReadTokens + m.cacheWriteTokens }
    static func processed(_ t: UsageTotals) -> UInt64 { t.inputTokens + t.outputTokens + t.cacheReadTokens + t.cacheWriteTokens }

    static func costByType(_ r: UsageReport) -> [(String, Double, Double)] {
        var parts = [0.0, 0.0, 0.0, 0.0]
        for m in r.byModel {
            guard let rates = m.rates, rates.count == 4 else { continue }
            parts[0] += Double(m.inputTokens) * rates[0] / 1_000_000
            parts[1] += Double(m.cacheReadTokens) * rates[2] / 1_000_000
            parts[2] += Double(m.cacheWriteTokens) * rates[3] / 1_000_000
            parts[3] += Double(m.outputTokens) * rates[1] / 1_000_000
        }
        // [ios-parity2] « Other » (cost category) : coût rapporté sans tarifs pour le ventiler, sous un cent c'est de l'arrondi.
        let unsplit = r.totals.costUsd - parts.reduce(0, +)
        return [("Input", parts[0], 0.6), ("Cache read", parts[1], 0.3), ("Cache write", parts[2], 0.72), ("Output", parts[3], 1.0),
                ("Other", unsplit >= 0.005 ? unsplit : 0, 0.45)]
    }

    static func usd(_ v: Double) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = "USD"
        f.locale = Locale(identifier: "en_US")
        return f.string(from: NSNumber(value: v)) ?? String(format: "$%.2f", v)
    }

    static func compact(_ n: UInt64) -> String {
        let d = Double(n)
        func fmt(_ x: Double, _ s: String) -> String {
            let digits = x >= 100 ? 0 : (x >= 10 ? 1 : 2)
            var str = String(format: "%.\(digits)f", x)
            if str.contains(".") { while str.hasSuffix("0") { str.removeLast() }; if str.hasSuffix(".") { str.removeLast() } }
            return str + s
        }
        if d >= 1e9 { return fmt(d / 1e9, "B") }
        if d >= 1e6 { return fmt(d / 1e6, "M") }
        if d >= 1e3 { return fmt(d / 1e3, "K") }
        return "\(n)"
    }
}

/// Sélecteur à segments de l'écran Usage (iOS 26) : rail en Liquid Glass, segment choisi en pastille
/// de verre qui glisse d'un choix à l'autre. Même composant pour la vue (Cost / Tokens / Limits) et la
/// période (24h / 7d / 30d / 90d). Matériau fin avant iOS 26.
struct MobileUsageSegments<Value: Hashable>: View {
    struct Option {
        let value: Value
        let label: String
        let accessibility: String
    }

    let options: [Option]
    @Binding var selection: Value
    var height: CGFloat = 36
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { i in
                let o = options[i]
                let on = o.value == selection
                Button {
                    withAnimation(MobileMotion.spring) { selection = o.value }
                } label: {
                    Text(o.label)
                        .font(.scaled(height > 34 ? 15 : 14, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? MStyle.fg : MStyle.muted)
                        .frame(maxWidth: .infinity).frame(height: height)
                        .background {
                            if on { thumb.matchedGeometryEffect(id: "thumb", in: ns) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(o.accessibility)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(3)
        .background { track }
        .haptic(.select, trigger: selection)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var thumb: some View {
        if #available(iOS 26.0, *) {
            Capsule().fill(MStyle.fg.opacity(0.12)).glassEffect(.regular.interactive(), in: Capsule())
        } else {
            Capsule().fill(MStyle.fg.opacity(0.14))
        }
    }

    @ViewBuilder private var track: some View {
        if #available(iOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: Capsule())
        } else {
            Capsule().fill(.thinMaterial)
        }
    }
}

/// Derniers rapports Usage reçus, par environnement, période et accord agents : la page s'affiche
/// tout de suite à l'ouverture, avant la réponse du daemon (Caches/usage-reports).
enum MobileUsageCache {
    private static var dir: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("usage-reports", isDirectory: true)
    }

    static func key(base: URL, days: Int, agents: Bool) -> String {
        "\(base.host() ?? "local")-\(base.port ?? 0)-\(days)-\(agents ? "a" : "n")"
    }

    /// Reports already read or written during this launch: a visit to the tab reads no file.
    @MainActor private static var memory: [String: UsageReport] = [:]

    @MainActor static func read(_ key: String) -> UsageReport? {
        if let r = memory[key] { return r }
        guard let url = dir?.appendingPathComponent("\(key).json"), let data = try? Data(contentsOf: url),
              let r = try? JSONDecoder().decode(UsageReport.self, from: data) else { return nil }
        memory[key] = r
        return r
    }

    @MainActor static func write(_ report: UsageReport, key: String) {
        var r = report
        r.refreshing = nil
        r.progress = nil
        memory[key] = r
        guard let dir else { return }
        guard let data = try? JSONEncoder().encode(r) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent("\(key).json"), options: .atomic)
    }
}
