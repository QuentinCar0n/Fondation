import FondationKit
import SwiftUI

// [ios-screens] Onglet Limits de l'écran Usage, parité T3 iOS (features/usage/UsageLimitsPooled.tsx) :
// carte par fournisseur (icône, nom, compte), ligne par fenêtre ("<n>% left" ou "<n>% used"), barre avec la
// marque du temps restant de la fenêtre, "Resets in …", libellé d'accessibilité complet, "Show account details"
// vers l'écran Account ("Hide account email" / "Reveal account email", "Source").
// Données : GET /api/usage/limits (crates/fondation-remote/src/usage_limits.rs, journaux locaux de Codex).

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

struct MobileScreensLimitAccount: Decodable, Identifiable, Equatable {
    let key: String
    let label: String
    let plan: String?
    let windows: [MobileScreensLimitWindow]
    let observedAtMs: Int64
    var email: String? = nil
    var resetCredits: MobileScreensResetCredits? = nil
    var id: String { key }
    enum CodingKeys: String, CodingKey {
        case key, label, plan, windows, email, observedAtMs = "observed_at_ms", resetCredits = "reset_credits"
    }
}

/// T3 ServerProviderResetCredits (resets mis de côté sur le compte).
struct MobileScreensResetCredits: Decodable, Equatable {
    let availableCount: Int
    let nextExpiresAtMs: Int64?
    let restoresPercent: Int?
    enum CodingKeys: String, CodingKey {
        case availableCount = "available_count", nextExpiresAtMs = "next_expires_at_ms", restoresPercent = "restores_percent"
    }

    /// resetCreditChoices de T3 (forme non compacte).
    func summary(now: Date) -> String {
        if availableCount == 0 { return "No reset credits banked" }
        let noun = availableCount == 1 ? "reset credit" : "reset credits"
        if let e = nextExpiresAtMs {
            let s = max(0, Int(Double(e) / 1000 - now.timeIntervalSince1970))
            let d = s / 86400, h = (s % 86400) / 3600
            let left = d > 0 ? "\(d)d \(h)h" : "\(max(1, h))h"
            return "\(availableCount) \(noun) banked · next expires in \(left)"
        }
        return "\(availableCount) \(noun) banked"
    }
}

/// T3 AccountInstanceLabel : "· <libellé>", masqué "••••••@••••••" si c'est une adresse, touché pour révéler.
struct MobileScreensAccountLabel: View {
    let value: String
    @State private var revealed = false

    var body: some View {
        if value.contains("@") {
            Button { revealed.toggle() } label: {
                Text("· \(revealed ? value : "••••••@••••••")").font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(revealed ? "Hide account label" : "Reveal account label")
        } else {
            Text("· \(value)").font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
        }
    }
}

/// T3 ResetCredits : ligne de résumé, bouton "Use reset", alerte "Use a reset credit?", ligne d'état.
struct MobileScreensResetCreditsCard: View {
    let base: URL
    let accountKey: String
    let credits: MobileScreensResetCredits
    /// T3 canManageProviders (UsageLimitsSection.tsx:328).
    var canManage = true
    @State private var confirming = false
    @State private var busy = false
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Reset credits").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
            if let p = credits.restoresPercent {
                Text("Restores \(p)% of the pool").font(.system(size: 14)).foregroundStyle(T3M.muted)
            }
            HStack(spacing: 12) {
                Text(credits.summary(now: .now)).font(.system(size: 12)).monospacedDigit().foregroundStyle(T3M.muted)
                if credits.availableCount > 0 && canManage {
                    Button { confirming = true } label: {
                        Text(busy ? "Using…" : "Use reset").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .background(T3M.fg.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
            if !canManage {
                Text("This connection cannot manage provider accounts.").font(.system(size: 12)).foregroundStyle(T3M.tertiary)
            }
            if let status { Text(status).font(.system(size: 14)).foregroundStyle(T3M.fg) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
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
        let result = try? await URLSession.shared.data(for: req)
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
    let driver: String
    let label: String
    let accounts: [MobileScreensLimitAccount]
    var id: String { driver }
}

private struct MobileScreensLimitsReport: Decodable {
    let pools: [MobileScreensLimitPool]
    var canManageProviders: Bool? = nil
    enum CodingKeys: String, CodingKey { case pools, canManageProviders = "can_manage_providers" }
}

struct MobileScreensUsageLimits: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.usage.limitsShowUsed") private var showUsed = false
    @State private var pools: [MobileScreensLimitPool]?
    @State private var error: String?
    @State private var account: AccountTarget?
    @State private var canManage = true

    struct AccountTarget: Identifiable, Hashable {
        let pool: String, account: String, window: String
        var id: String { "\(pool)|\(account)|\(window)" }
    }

    var body: some View {
        VStack(spacing: 16) {
            if let pools, pools.isEmpty {
                Text("No provider on the selected environments reports subscription limits.")
                    .font(.system(size: 16)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                    .padding(.vertical, 48)
            } else if let pools {
                ForEach(pools) { pool in poolCard(pool) }
            } else if let error {
                Text(error).font(.system(size: 14)).foregroundStyle(T3M.muted)
            } else {
                ProgressView().tint(T3M.muted).padding(.vertical, 48)
            }
        }
        .task(id: store.baseURL) { await load() }
        .navigationDestination(item: $account) { t in
            if let pool = pools?.first(where: { $0.driver == t.pool }), let acc = pool.accounts.first(where: { $0.key == t.account }) {
                MobileScreensUsageAccountScreen(pool: pool, account: acc, windowId: t.window, environment: store.shell?.environment.name ?? "This environment", showUsed: showUsed,
                                                canManage: canManage, base: store.baseURL)
            }
        }
    }

    private func load() async {
        do {
            let (d, r) = try await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/usage/limits"))
            guard (r as? HTTPURLResponse)?.statusCode == 200 else { pools = []; return }
            let report = try JSONDecoder().decode(MobileScreensLimitsReport.self, from: d)
            canManage = report.canManageProviders ?? true
            pools = report.pools
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func poolCard(_ pool: MobileScreensLimitPool) -> some View {
        let acc = pool.accounts.first
        let accountName = acc?.label
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle").font(.system(size: 16)).foregroundStyle(T3M.fg)
                    .frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 0) {
                    Text(pool.label).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg)
                    HStack(spacing: 4) {
                        if let accountName, accountName != pool.label {
                            Text(accountName).font(.system(size: 14)).foregroundStyle(T3M.muted).lineLimit(1)
                        }
                        if let email = acc?.email { MobileScreensAccountLabel(value: email) }
                    }
                }
                Spacer(minLength: 0)
            }
            if pool.accounts.count > 1, let acc {
                // T3 UsageLimitsPooled : plusieurs comptes, une barre par fenêtre, un segment par compte.
                ForEach(acc.windows) { w in pooledRow(windowId: w.id, label: w.label, pool: pool) }
            } else if let acc {
                ForEach(acc.windows) { w in
                    windowRow(w, pool: pool, account: acc)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func windowRow(_ w: MobileScreensLimitWindow, pool: MobileScreensLimitPool, account: MobileScreensLimitAccount) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let quota = showUsed ? "\(w.used)% used" : "\(w.remaining)% left"
            let timeLeft = w.timeLeftPercent(now: ctx.date)
            let reset = w.resetLabel(now: ctx.date)
            let accountLabel = [pool.label, account.label == pool.label ? nil : account.label].compactMap { $0 }.joined(separator: ", ")
            Button { account_(pool, account, w) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(w.label).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg)
                        Spacer(minLength: 0)
                        Text(quota).font(.system(size: 16, weight: .medium)).monospacedDigit().foregroundStyle(T3M.fg)
                        Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(T3M.chevron)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(T3.hex(0x262626))
                            Capsule().fill(T3M.emerald)
                                .frame(width: geo.size.width * CGFloat(showUsed ? w.used : w.remaining) / 100)
                            if let timeLeft {
                                let pct = showUsed ? 100 - timeLeft : timeLeft
                                Rectangle().fill(T3M.fg).frame(width: 2, height: 14)
                                    .offset(x: geo.size.width * CGFloat(pct) / 100 - 1)
                            }
                        }
                    }
                    .frame(height: 10)
                    if let reset {
                        Text(reset).font(.system(size: 14)).monospacedDigit().foregroundStyle(T3M.muted)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([accountLabel, w.label, quota,
                                 timeLeft.map { "\(showUsed ? 100 - $0 : $0)% of the window left" }, reset]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Show account details")
            .accessibilityAddTraits(.isButton)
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

    private func pooledRow(windowId: String, label: String, pool: MobileScreensLimitPool) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let members = pool.accounts.map { acc in (acc, acc.windows.first(where: { $0.id == windowId })) }
            let present = members.compactMap(\.1)
            let remaining = present.isEmpty ? 0 : present.map(\.remaining).reduce(0, +) / present.count
            let quota = showUsed ? "\(100 - remaining)% used" : "\(remaining)% left"
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(label).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg)
                    Spacer(minLength: 0)
                    Text(quota).font(.system(size: 16, weight: .medium)).monospacedDigit().foregroundStyle(T3M.fg)
                }
                HStack(spacing: 4) {
                    ForEach(Array(members.enumerated()), id: \.element.0.key) { index, member in
                        if let w = member.1 {
                            let timeLeft = w.timeLeftPercent(now: ctx.date)
                            let resetsIn = w.resetLabel(now: ctx.date)
                            Button { account_(pool, member.0, w) } label: {
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        RoundedRectangle(cornerRadius: 6).fill(T3.hex(0x262626))
                                        RoundedRectangle(cornerRadius: 6).fill(T3M.emerald)
                                            .frame(width: geo.size.width * CGFloat(showUsed ? w.used : w.remaining) / 100)
                                        if let timeLeft {
                                            let pct = showUsed ? 100 - timeLeft : timeLeft
                                            Rectangle().fill(T3M.fg).frame(width: 2, height: 20)
                                                .offset(x: geo.size.width * CGFloat(pct) / 100 - 1)
                                        }
                                    }
                                }
                                .frame(height: 28)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Self.segmentLabel(index: index, account: member.0.label, window: w, showUsed: showUsed,
                                                                  timeLeft: timeLeft, resetsIn: resetsIn,
                                                                  credits: member.0.resetCredits?.availableCount ?? 0))
                            .accessibilityHint("Show account details")
                            .accessibilityAddTraits(.isButton)
                        } else {
                            Color.clear.frame(height: 28)
                        }
                    }
                }
            }
            .contextMenu {
                Button(showUsed ? "Show percent left" : "Show percent used") { showUsed.toggle() }
            }
        }
    }

    private func account_(_ pool: MobileScreensLimitPool, _ acc: MobileScreensLimitAccount, _ w: MobileScreensLimitWindow) {
        account = AccountTarget(pool: pool.driver, account: acc.key, window: w.id)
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
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var orderedWindows: [MobileScreensLimitWindow] {
        account.windows.filter { $0.id == windowId } + account.windows.filter { $0.id != windowId }
    }

    private var header: some View {
        let icon: String = revealed ? "eye.slash" : "eye"
        let a11y: String = revealed ? "Hide account email" : "Reveal account email"
        let shown: String = revealed ? account.label : String(repeating: "•", count: max(6, account.label.count))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(pool.label).font(.system(size: 22, weight: .bold)).foregroundStyle(T3M.fg)
                Spacer()
                Button { revealed.toggle() } label: {
                    Image(systemName: icon).font(.system(size: 15)).foregroundStyle(T3M.muted)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(a11y)
            }
            Text(shown)
                .font(.system(size: 14)).foregroundStyle(T3M.muted).textSelection(.enabled)
        }
    }

    private func windowCard(_ w: MobileScreensLimitWindow) -> some View {
        let value: String = showUsed ? "\(w.used)% used" : "\(w.remaining)% left"
        return VStack(alignment: .leading, spacing: 4) {
            Text(w.label).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
            Text(value)
                .font(.system(size: 30, weight: .bold)).monospacedDigit().foregroundStyle(T3M.fg)
            if let r = w.resetLabel(now: .now) { Text(r).font(.system(size: 14)).foregroundStyle(T3M.muted) }
            if let tl = w.timeLeftPercent(now: .now) {
                Text("\(tl)% of the window left").font(.system(size: 14)).foregroundStyle(T3M.muted)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var sourceCard: some View {
        let observed: Date = Date(timeIntervalSince1970: Double(account.observedAtMs) / 1000)
        let updated: String = observed.formatted(.relative(presentation: .named))
        return VStack(alignment: .leading, spacing: 4) {
            Text("Source").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
            Text("\(environment) · Codex session logs").font(.system(size: 14)).foregroundStyle(T3M.muted)
            Text("Updated \(updated)")
                .font(.system(size: 14)).foregroundStyle(T3M.muted)
        }
    }
}

// MARK: - ChatGPT shared usage (T3 features/usage/ChatGptUsageSummary.tsx)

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
                            Image(systemName: "sparkle").font(.system(size: 14)).foregroundStyle(T3M.fg).frame(width: 16, height: 16)
                            Text("ChatGPT shared usage").font(.system(size: 14)).foregroundStyle(T3M.fg)
                        }
                        Spacer()
                        Button { openURL(Self.usageURL) } label: {
                            Text("Manage usage").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.primary)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(.isLink)
                    }
                    Text("Codex on \(store.shell?.environment.name ?? "this environment"). Open ChatGPT with the account you connected.")
                        .font(.system(size: 12)).foregroundStyle(T3M.muted)
                }
            }
        }
        .task(id: store.baseURL) {
            guard let (d, r) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/usage/limits")),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let report = try? JSONDecoder().decode(MobileScreensLimitsReport.self, from: d) else { hasCodex = false; return }
            hasCodex = report.pools.contains { $0.driver == "codex" && $0.accounts.contains { $0.plan != nil } }
        }
    }
}
