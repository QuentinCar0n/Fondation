import Charts
import FondationKit
import SwiftUI

// Onglet Usage iOS, calqué sur UsageRouteScreen de l'app T3 mobile (vue étroite) :
// Cost / Tokens / Limits, puis période 24h / 7d / 30d / 90d, résumé, graphe
// ("Daily cost", "Hourly processed tokens"...), Totals (2 colonnes), By type, By model.

struct MobileUsageScreen: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("mobile.usage.view") private var view = "cost"
    @AppStorage("mobile.usage.days") private var days = 30
    @State private var report: UsageReport?
    @State private var error: String?
    @State private var loading = false
    @AppStorage("activity.usage.agentConsent") private var agentConsent = ""
    @State private var allowClaude = true
    /// [ios-screens] UsageRouteScreen environmentMenu : l'environnement peut être désélectionné
    /// (« Select an environment to see usage. »).
    @State private var envSelected = true

    private static let periods: [(Int, String, String)] = [
        (1, "24h", "Past 24 hours"), (7, "7d", "Past 7 days"), (30, "30d", "Past 30 days"), (90, "90d", "Past 90 days"),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Usage", selection: $view) {
                        Text("Cost").tag("cost"); Text("Tokens").tag("tokens"); Text("Limits").tag("limits")
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.large)
                    content
                }
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 36)
            }
            .refreshable { await load() }
            .background(T3M.screen.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(T3M.screen, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Usage").font(.system(size: 18, weight: .bold)).foregroundStyle(T3M.fg).fixedSize()
                        .accessibilityAddTraits(.isHeader)
                }
                .withoutGlass()
                // UsageRouteScreen environmentMenu: shown once an environment exists. One daemon here,
                // so "All environments" and that environment are both selected.
                if let env = store.shell?.environment {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { envSelected = true } label: {
                                if envSelected { Label("All environments", systemImage: "checkmark") } else { Text("All environments") }
                            }
                            Button { envSelected.toggle() } label: {
                                if envSelected { Label(env.name, systemImage: "checkmark") } else { Text(env.name) }
                            }
                        } label: {
                            Image(systemName: "line.3.horizontal.decrease").font(.system(size: 17, weight: .medium))
                                .foregroundStyle(T3M.fg)
                        }
                        .accessibilityLabel("Filter usage environments")
                    }
                }
            }
            .task(id: "\(store.isConnected)-\(days)") { await load() }
        }
    }

    private var metric: String { view == "tokens" ? "tokens" : "cost" }

    private func load() async {
        guard store.isConnected else { return }
        loading = true
        defer { loading = false }
        let agents = UserDefaults.standard.string(forKey: "activity.usage.agentConsent") == "allowed"
        do {
            report = try await store.fetchUsage(days: days, includeAgents: agents)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    @ViewBuilder
    private var content: some View {
        if !store.isConnected {
            note("Connect an environment to see usage.")
        } else if view == "limits" {
            MobileScreensUsageLimits(store: store) // [ios-screens] UsageLimitsPooled
        } else {
            if agentConsent.isEmpty { usageAccessCard }
            periodPicker
            if envSelected { MobileScreensChatGptUsageSummary(store: store) } // [ios-screens] ChatGptUsageSummary.tsx
            if !envSelected {
                note("Select an environment to see usage.")
            } else if let r = report {
                summary(r)
                chartCard(r)
                totals(r)
                byType(r)
                byModel(r)
            } else if let error {
                note(error)
            } else {
                note("Scanning provider transcripts…") // [ios-screens] UsageRouteScreen.tsx:360
            }
        }
    }

    /// UsageAccessCard.tsx: asks once before reading agents' own usage records (Claude Code transcripts here).
    private var usageAccessCard: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(spacing: 6) {
                Text("Show agent usage?").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                Text("Fondation reads these from each agent, system-wide. Pick which agents to allow.")
                    .font(.system(size: 15)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    MobileProviderLogo(provider: "claude", size: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Claude Code").font(.system(size: 16)).foregroundStyle(T3M.fg)
                        // UsageAccessCard.tsx:129 : « <environnement> · <détail> » dès que plusieurs environnements existent.
                        Text(MobileEnvironmentStore.shared.saved.count > 1 ? "\(store.shell?.environment.name ?? "This environment") · Session history" : "Session history")
                            .font(.system(size: 13)).foregroundStyle(T3M.muted)
                    }
                    Spacer()
                    Toggle("Claude Code", isOn: $allowClaude).labelsHidden().accessibilityLabel("Claude Code")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                Text("Your choice is saved on this device.")
                    .font(.system(size: 13)).foregroundStyle(T3M.muted).padding(.horizontal, 16)
            }
            VStack(spacing: 10) {
                Button { answer(allowClaude) } label: {
                    Text("Allow").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 48).background(T3M.primary, in: Capsule())
                }
                .buttonStyle(.plain).disabled(!allowClaude).opacity(allowClaude ? 1 : 0.5)
                Button { answer(false) } label: {
                    Text("Don't allow").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                        .frame(maxWidth: .infinity).frame(height: 48).background(Color.white.opacity(0.1), in: Capsule())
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
        HStack(spacing: 4) {
            ForEach(Self.periods, id: \.0) { p in
                Button { days = p.0 } label: {
                    Text(p.1).font(.system(size: 14, weight: .medium))
                        .foregroundStyle(days == p.0 ? T3M.fg : T3M.muted)
                        .frame(maxWidth: .infinity).frame(height: 32)
                        .background(days == p.0 ? Color.white.opacity(0.12) : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(p.2)
                .accessibilityAddTraits(days == p.0 ? .isSelected : [])
            }
        }
        .padding(3)
        .background(T3M.groupedCard, in: Capsule())
    }

    // MARK: Résumé

    private func summary(_ r: UsageReport) -> some View {
        let sessions = Int(r.agentScan?.filesScanned ?? r.totals.threads)
        return VStack(alignment: .leading, spacing: 6) {
            Text(metric == "cost" ? Self.usd(r.totals.costUsd) : Self.compact(Self.processed(r.totals)))
                .font(.system(size: 34, weight: .semibold)).monospacedDigit().foregroundStyle(T3M.fg)
            Text("\(sessions) \(sessions == 1 ? "session" : "sessions")\(metric == "cost" ? " · API estimate" : "")")
                .font(.system(size: 13)).foregroundStyle(T3M.tertiary)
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
            Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
            if pts.isEmpty {
                Text("No activity in this window.").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    .frame(maxWidth: .infinity, minHeight: 140)
            } else {
                Chart(pts) { p in
                    AreaMark(x: .value("Period", p.id), y: .value("Value", p.value))
                        .foregroundStyle(T3.hex(0xD97757).opacity(0.14))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("Period", p.id), y: .value("Value", p.value))
                        .foregroundStyle(T3.hex(0xD97757))
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .interpolationMethod(.monotone)
                }
                .chartXAxis {
                    AxisMarks(values: [0, pts.count / 2, max(pts.count - 1, 0)]) { v in
                        AxisValueLabel {
                            if let i = v.as(Int.self), pts.indices.contains(i) {
                                Text(pts[i].label).font(.system(size: 11)).foregroundStyle(T3M.tertiary)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { v in
                        AxisGridLine().foregroundStyle(T3M.border)
                        AxisValueLabel {
                            if let d = v.as(Double.self) {
                                Text(metric == "cost" ? Self.usd(d) : Self.compact(UInt64(max(d, 0))))
                                    .font(.system(size: 11)).foregroundStyle(T3M.tertiary)
                            }
                        }
                    }
                }
                .frame(height: 180)
                .accessibilityLabel("\(title) by provider")
            }
        }
        .padding(16)
        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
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
        // T3 UsageRouteScreen totals: one detail line under each value.
        let activeDays = r.byDay.filter { $0.inputTokens + $0.outputTokens + $0.cacheReadTokens + $0.cacheWriteTokens > 0 }.count
        let observed = t.cacheReadTokens + t.inputTokens
        let cachedShare: String? = observed == 0 ? nil : {
            let pct = Double(t.cacheReadTokens) / Double(observed) * 100
            return (pct > 99.9 && t.inputTokens > 0 ? ">99.9%" : String(format: "%.1f%%", pct)) + " of observed input"
        }()
        let items: [(String, String, String?)] = [
            ("Processed tokens", Self.compact(processed), activeDays > 0 ? "\(Self.compact(processed / UInt64(activeDays))) per active day" : nil),
            ("Cache savings", Self.usd(savings), t.costUsd > 0 && savings > 0 ? String(format: "%.1fx the raw cost", savings / t.costUsd) : nil),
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
                        Text(item.0).font(.system(size: 14)).foregroundStyle(T3M.muted)
                        Text(item.1).font(.system(size: 20, weight: .medium)).monospacedDigit().foregroundStyle(T3M.fg)
                        if let detail = item.2 {
                            Text(detail).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(2)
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
            ? Self.costByType(r).map { ($0.0, $0.1, $0.2) }
            : [("Input", Double(t.inputTokens), 0.6), ("Cache read", Double(t.cacheReadTokens), 0.3),
               ("Cache write", Double(t.cacheWriteTokens), 0.72), ("Output", Double(t.outputTokens), 1.0)]
        let total = max(segments.reduce(0) { $0 + $1.1 }, 0.000_001)
        return section(metric == "cost" ? "Cost" : "Tokens") {
            VStack(alignment: .leading, spacing: 12) {
                Text("By type").font(.system(size: 14)).foregroundStyle(T3M.muted)
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        ForEach(segments, id: \.0) { s in
                            Rectangle().fill(Color.white.opacity(s.2))
                                .frame(width: max(0, geo.size.width * s.1 / total - 2))
                        }
                    }
                }
                .frame(height: 8)
                .clipShape(Capsule())
                ForEach(segments, id: \.0) { s in
                    HStack {
                        Circle().fill(Color.white.opacity(s.2)).frame(width: 8, height: 8)
                        Text(s.0).font(.system(size: 14)).foregroundStyle(T3M.muted)
                        Spacer()
                        Text(metric == "cost" ? Self.usd(s.1) : Self.compact(UInt64(s.1)))
                            .font(.system(size: 14)).monospacedDigit().foregroundStyle(T3M.fg)
                    }
                    .accessibilityElement(children: .combine)
                }
                // [ios-screens] T3 UsageRouteScreen ShareBar "By speed" : seulement en coût, avec du fast/ultrafast.
                let fast = t.fastCostUsd ?? 0, ultra = t.ultrafastCostUsd ?? 0
                if metric == "cost" && fast + ultra > 0 {
                    Divider().overlay(T3M.borderSubtle)
                    MobileScreensSpeedBar(standard: max(0, t.costUsd - fast - ultra), fast: fast, ultrafast: ultra,
                                          premium: t.speedPremiumUsd ?? 0, usd: Self.usd)
                }
            }
            .padding(16)
        }
    }

    // MARK: By model

    private func byModel(_ r: UsageReport) -> some View {
        let models = r.byModel
            .filter { $0.costUsd > 0 || $0.inputTokens + $0.outputTokens > 0 }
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
                                    Text(m.model).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(2)
                                    Spacer()
                                    Text(metric == "cost" ? (m.priceSource == "unpriced" ? "Unpriced" : Self.usd(m.costUsd)) : Self.compact(Self.tokens(m)))
                                        .font(.system(size: 16, weight: .medium)).monospacedDigit().foregroundStyle(T3M.fg)
                                }
                                HStack {
                                    Text(String(format: "%.1f%% of %@", value / total * 100, metric == "cost" ? "cost" : "tokens")).font(.system(size: 14)).monospacedDigit()
                                        .foregroundStyle(T3M.muted)
                                    Spacer()
                                    Text("\(Self.compact(Self.tokens(m))) tokens").font(.system(size: 14)).monospacedDigit()
                                        .foregroundStyle(T3M.muted)
                                }
                                GeometryReader { geo in
                                    Capsule().fill(T3.hex(0xD97757)).frame(width: max(2, geo.size.width * value / total))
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

    // MARK: Aides

    private func section<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.muted).padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            c().frame(maxWidth: .infinity, alignment: .leading)
                .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 15)).foregroundStyle(T3M.muted)
            .frame(maxWidth: .infinity).multilineTextAlignment(.center).padding(.vertical, 64)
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
        return [("Input", parts[0], 0.6), ("Cache read", parts[1], 0.3), ("Cache write", parts[2], 0.72), ("Output", parts[3], 1.0)]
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
