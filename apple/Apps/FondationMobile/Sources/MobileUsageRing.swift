import FondationKit
import SwiftUI

// Usage ring of the chats list header (iPhone home and iPad sidebar) and the "Usage" page it opens.
// Data: GET /api/usage/limits (crates/fondation-remote/src/usage_limits.rs), the endpoint the Mac and
// the Usage tab's Limits screen already use. The last answer per environment is cached on the device
// (same file as MobileScreensUsageLimits), so the ring and the page draw at once while reconnecting.
// Rules (most constrained window, colour thresholds, texts): FondationKit/UsageRingMath.swift.

/// Shared state of the ring and the page: last limits of the selected environment.
@MainActor @Observable
final class MobileUsageStore {
    static let shared = MobileUsageStore()

    /// Provider cards (native bot spend cards left out). Nil until something was read or cached.
    private(set) var pools: [MobileScreensLimitPool]?
    /// When the daemon last read the accounts.
    private(set) var observedAt: Date?
    /// Message of the last failed refresh (cleared by the next success).
    private(set) var failure: String?
    private(set) var loading = false
    private var base: URL?

    private struct Report: Decodable {
        let pools: [MobileScreensLimitPool]
        var observedAtMs: Int64? = nil
        enum CodingKeys: String, CodingKey { case pools, observedAtMs = "observed_at_ms" }
    }

    private struct RequestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Selects the environment; a new one starts from its cached values.
    func attach(_ base: URL) {
        guard base != self.base else { return }
        self.base = base
        failure = nil
        #if DEBUG
        if Self.applyFixture() { return }
        #endif
        let file = MobileScreensUsageLimits.cacheURL(for: base)
        if let d = try? Data(contentsOf: file), let r = try? JSONDecoder().decode(Report.self, from: d) {
            pools = Self.providers(r.pools)
            let modified = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date
            observedAt = r.observedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? modified
        } else {
            pools = nil
            observedAt = nil
        }
    }

    /// Reads the limits; `fresh` asks the daemon to read the accounts again (pull to refresh).
    func refresh(_ base: URL, fresh: Bool = false) async {
        attach(base)
        #if DEBUG
        if Self.fixtureMode != nil { return }
        #endif
        loading = true
        defer { loading = false }
        var url = base.appendingPathComponent("api/usage/limits")
        if fresh, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.queryItems = [URLQueryItem(name: "fresh", value: "1")]
            url = c.url ?? url
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = fresh ? 45 : 20
        do {
            let (d, r) = try await DaemonClient.shared.data(for: request)
            let status = (r as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                throw RequestError(message: String(data: d, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)")
            }
            let report = try JSONDecoder().decode(Report.self, from: d)
            guard self.base == base else { return }
            try? d.write(to: MobileScreensUsageLimits.cacheURL(for: base), options: .atomic)
            withAnimation(MobileMotion.snappy) {
                pools = Self.providers(report.pools)
                observedAt = report.observedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date()
                failure = nil
            }
        } catch {
            guard self.base == base, !(error is CancellationError) else { return }
            if (error as? URLError)?.code == .cancelled { return }
            failure = FondationErrorText.describe(error)
        }
    }

    private static func providers(_ pools: [MobileScreensLimitPool]) -> [MobileScreensLimitPool] {
        pools.filter { $0.driver != "fondation-bot" }
    }

    // MARK: Ring

    struct Ring: Equatable {
        let usedPercent: Double
        let account: String
        let window: String
        let level: UsageRingMath.Level
    }

    /// Most constrained window across every provider account; nil when none reports a window.
    func ring(now: Date) -> Ring? {
        guard let pools else { return nil }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        var byId: [String: (MobileScreensLimitPool, MobileScreensLimitAccount, MobileScreensLimitWindow)] = [:]
        var candidates: [UsageRingMath.Candidate] = []
        for p in pools {
            for a in p.accounts {
                for w in a.windows {
                    let id = "\(p.id)/\(a.key)/\(w.id)"
                    byId[id] = (p, a, w)
                    candidates.append(.init(id: id, usedPercent: w.usedPercent, resetsAtMs: w.resetsAtMs))
                }
            }
        }
        guard let best = UsageRingMath.mostConstrained(candidates, nowMs: nowMs), let (p, a, w) = byId[best.id] else { return nil }
        let used = UsageRingMath.effectiveUsed(w.usedPercent, resetsAtMs: w.resetsAtMs, nowMs: nowMs)
        return Ring(usedPercent: used, account: Self.accountName(p, a), window: Self.spokenWindow(w),
                    level: UsageRingMath.level(usedPercent: used))
    }

    static func accountName(_ p: MobileScreensLimitPool, _ a: MobileScreensLimitAccount) -> String {
        p.accounts.count > 1 ? a.label : p.label
    }

    /// "5-hour", "weekly", "weekly Opus": the window as said in the ring's VoiceOver label.
    static func spokenWindow(_ w: MobileScreensLimitWindow) -> String {
        if w.windowMinutes == 300 { return "5-hour" }
        let s = w.label.replacingOccurrences(of: " · ", with: " ")
        return s.prefix(1).lowercased() + s.dropFirst()
    }

    // MARK: Debug fixture (simulator captures): -FONDATION_USAGE_FIXTURE 1 | calm | offline | empty | extreme

    #if DEBUG
    static var fixtureMode: String? { UserDefaults.standard.string(forKey: "FONDATION_USAGE_FIXTURE") }

    /// Fixture answer of GET /api/usage/limits, also served to the Limits screen.
    static func fixtureData() -> Data? {
        guard let mode = fixtureMode else { return nil }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func w(_ id: String, _ label: String, _ used: Double, _ mins: Int, _ resetIn: Int64) -> String {
            #"{"id":"\#(id)","label":"\#(label)","used_percent":\#(mode == "calm" ? (used * 0.55).rounded() : used),"window_minutes":\#(mins),"resets_at_ms":\#(now + resetIn * 60_000)}"#
        }
        if mode == "extreme" {
            // US2: a limit reached, one past 100 %, a reset already passed, a reset far away, a long name.
            return Data("""
            {"observed_at_ms": \(now), "pools": [
              {"driver":"claude","key":"claude-personal","label":"Claude","accounts":[
                {"key":"a","label":"Claude","plan":"Max 20x","observed_at_ms":\(now),"windows":[\(w("five_hour", "Session", 100, 300, 12)),
                  \(w("seven_day", "Weekly", 137.4, 10080, -5))]},
                {"key":"b","label":"A very long account name that does not fit on one line","observed_at_ms":\(now),
                  "windows":[\(w("five_hour", "Session", 0, 300, 299)), \(w("seven_day", "Weekly", 99.6, 10080, 999 * 1440))]}]}
            ]}
            """.utf8)
        }
        let json = mode == "empty" ? #"{"pools":[]}"# : """
        {"observed_at_ms": \(now - 4 * 60_000), "pools": [
          {"driver":"claude","key":"claude-personal","label":"Claude","accounts":[{"key":"a","label":"Claude","plan":"Max 20x",
            "email":"me@example.com","observed_at_ms":\(now),"windows":[\(w("five_hour", "Session", 34, 300, 134)),
            \(w("seven_day", "Weekly", 58, 10080, 3 * 1440 + 200)), \(w("seven_day_opus", "Weekly · Opus", 21, 10080, 3 * 1440 + 200))]}]},
          {"driver":"claude","key":"claude-team","label":"Claude Team","accent_color":"#C2410C","accounts":[{"key":"b","label":"Claude Team",
            "plan":"Team","email":"work@example.com","observed_at_ms":\(now),"windows":[\(w("five_hour", "Session", 62, 300, 47)),
            \(w("seven_day", "Weekly", 83, 10080, 5 * 1440))]}]},
          {"driver":"claude","key":"claude-work","label":"Claude Work","accounts":[{"key":"c","label":"Claude Work",
            "observed_at_ms":\(now),"windows":[],"error":"Sign in to Claude Code to see limits."}]},
          {"driver":"codex","key":"codex","label":"Codex","accounts":[{"key":"d","label":"Codex","plan":"Pro",
            "email":"me@example.com","observed_at_ms":\(now),"windows":[\(w("primary", "Session", 12, 300, 260)),
            \(w("secondary", "Weekly", 37, 10080, 6 * 1440))]}]}
        ]}
        """
        return Data(json.utf8)
    }

    private static func applyFixture() -> Bool {
        guard let mode = fixtureMode, let data = fixtureData() else { return false }
        let store = shared
        guard let r = try? JSONDecoder().decode(Report.self, from: data) else { return false }
        store.pools = providers(r.pools)
        store.observedAt = r.observedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date()
        store.failure = mode == "offline" ? "The request timed out." : nil
        return true
    }
    #endif
}

// MARK: - Toolbar ring

/// Ring glyph: share used of the most constrained limit, theme accent, orange from 80 %, red from 95 %.
struct MobileUsageRingGlyph: View {
    let ring: MobileUsageStore.Ring?

    static func tint(_ level: UsageRingMath.Level) -> Color {
        switch level {
        case .normal: MStyle.primary
        case .warning: .orange
        case .critical: MStyle.danger
        }
    }

    var body: some View {
        let used = ring?.usedPercent ?? 0
        let tint = ring.map { Self.tint($0.level) } ?? MStyle.muted
        ZStack {
            Circle().stroke(MStyle.fg.opacity(0.2), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: used / 100)
                .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if let ring {
                Text("\(Int(ring.usedPercent.rounded()))")
                    .font(.scaled(8.5, weight: .bold, design: .rounded)).monospacedDigit()
                    .minimumScaleFactor(0.6).lineLimit(1)
                    .foregroundStyle(MStyle.fg)
                    .contentTransition(.numericText(value: ring.usedPercent))
            }
        }
        .padding(1.25)
        .frame(width: 22, height: 22)
        .animation(MobileMotion.pick(MobileMotion.reduced, .spring(duration: 0.5)), value: used)
    }
}

/// Header button: the ring, opens the Usage page. Refreshes every two minutes while connected.
struct MobileUsageRingButton: View {
    @Bindable var store: FondationStoreViewModel
    @State private var usage = MobileUsageStore.shared

    var body: some View {
        let ring = usage.ring(now: .now)
        // Fixed-size label: a TimelineView around the button would report a flexible width and push
        // the header buttons into the overflow menu.
        Button { MobileScreens.push(.usage) } label: {
            TimelineView(.periodic(from: .now, by: 60)) { ctx in
                MobileUsageRingGlyph(ring: usage.ring(now: ctx.date))
            }
            .frame(width: 22, height: 22)
        }
        .accessibilityLabel(UsageRingMath.accessibilityLabel(usedPercent: ring?.usedPercent, account: ring?.account,
                                                             window: ring?.window))
        .accessibilityHint("Opens usage limits.")
        .task(id: "\(store.baseURL.absoluteString)-\(store.isConnected)") {
            usage.attach(store.baseURL)
            guard store.isConnected else { return }
            while !Task.isCancelled {
                await usage.refresh(store.baseURL)
                try? await Task.sleep(for: .seconds(120))
            }
        }
    }
}

// MARK: - Usage page

/// "Usage": one section per provider account, one row per limit window, pull to refresh.
struct MobileUsagePage: View {
    @Bindable var store: FondationStoreViewModel
    @State private var usage = MobileUsageStore.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            List { content(now: ctx.date) }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .refreshable { await usage.refresh(store.baseURL, fresh: true) }
        }
        .background(MStyle.screen.ignoresSafeArea())
        .navigationTitle("Usage")
        .navigationBarTitleDisplayMode(.large)
        .task(id: "\(store.baseURL.absoluteString)-\(store.isConnected)") {
            usage.attach(store.baseURL)
            if store.isConnected { await usage.refresh(store.baseURL) }
        }
    }

    private var machine: String { store.environmentLabel }
    private var offline: Bool {
        #if DEBUG
        if let mode = MobileUsageStore.fixtureMode { return mode == "offline" }
        #endif
        return !store.isConnected
    }

    @ViewBuilder private func content(now: Date) -> some View {
        if let pools = usage.pools {
            if offline || usage.failure != nil { staleNotice }
            if pools.isEmpty {
                stateRow("No limits reported", systemImage: "gauge.with.dots.needle.0percent",
                         text: "No provider on \(machine) reports subscription limits.")
            } else {
                ForEach(pools) { pool in poolSection(pool, now: now) }
                if let at = usage.observedAt {
                    Section {} footer: {
                        Text("Updated \(Self.clock(at, now: now)) · \(machine)")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        } else if offline || usage.failure != nil {
            stateRow("\(machine) unreachable", systemImage: "wifi.slash",
                     text: usage.failure ?? "Limits appear once \(machine) answers. Pull down to try again.")
        } else {
            HStack { Spacer(); ProgressView(); Spacer() }
                .padding(.vertical, 40)
                .listRowBackground(Color.clear)
        }
    }

    private var staleNotice: some View {
        let when = usage.observedAt.map { " from \(Self.clock($0, now: .now))" } ?? ""
        let title = offline ? "\(machine) unreachable" : "Couldn't refresh"
        return Section {
            Label {
                Text("\(title): showing last known values\(when)")
                    .font(.subheadline).foregroundStyle(MStyle.fg)
            } icon: {
                Image(systemName: offline ? "wifi.slash" : "exclamationmark.arrow.triangle.2.circlepath")
                    .foregroundStyle(.orange)
            }
            .listRowBackground(MStyle.groupedCard)
        }
    }

    private func stateRow(_ title: String, systemImage: String, text: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(text)
        }
        .listRowBackground(Color.clear)
    }

    private func poolSection(_ pool: MobileScreensLimitPool, now: Date) -> some View {
        let accent = MobileLimitBar.accent(pool)
        return Section {
            ForEach(pool.accounts) { acc in
                if pool.accounts.count > 1 {
                    Text(acc.label).font(.subheadline.weight(.semibold)).foregroundStyle(MStyle.fg)
                        .listRowBackground(MStyle.groupedCard)
                }
                if acc.windows.isEmpty {
                    issueRow(acc.error)
                }
                ForEach(acc.windows) { w in windowRow(w, accent: accent, now: now) }
                if let plan = acc.plan, !plan.isEmpty {
                    LabeledContent("Plan") { Text(plan).foregroundStyle(MStyle.muted) }
                        .foregroundStyle(MStyle.fg).listRowBackground(MStyle.groupedCard)
                }
                if let email = acc.email, !email.isEmpty {
                    LabeledContent("Account") { MobileUsageEmail(value: email) }
                        .foregroundStyle(MStyle.fg).listRowBackground(MStyle.groupedCard)
                }
            }
        } header: {
            HStack(spacing: 8) {
                MobileProviderLogo(provider: pool.driver, size: 18).frame(width: 18, height: 18).accessibilityHidden(true)
                Text(pool.label).font(pool.appearance.nameFont(size: 17, base: .semibold)).foregroundStyle(MStyle.fg)
                Circle().fill(accent).frame(width: 7, height: 7).accessibilityHidden(true)
            }
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
        }
    }

    private func issueRow(_ message: String?) -> some View {
        let issue = UsageRingMath.issue(for: message)
        return VStack(alignment: .leading, spacing: 3) {
            Text(issue.title).font(.body).foregroundStyle(MStyle.fg)
            if let message, !message.isEmpty, message != issue.title {
                Text(message).font(.footnote).foregroundStyle(MStyle.muted)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .listRowBackground(MStyle.groupedCard)
    }

    private func windowRow(_ w: MobileScreensLimitWindow, accent: Color, now: Date) -> some View {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let used = UsageRingMath.effectiveUsed(w.usedPercent, resetsAtMs: w.resetsAtMs, nowMs: nowMs)
        let level = UsageRingMath.level(usedPercent: used)
        let tint = level == .normal ? accent : MobileUsageRingGlyph.tint(level)
        let span = UsageRingMath.spanLabel(minutes: w.windowMinutes)
        let reset = Self.resetText(w.resetsAtMs, now: now)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(w.label).font(.body).foregroundStyle(MStyle.fg)
                    if let span { Text(span).font(.caption).foregroundStyle(MStyle.muted) }
                }
                Spacer(minLength: 8)
                Text("\(Int(used.rounded()))%").font(.body.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(level == .normal ? MStyle.fg : tint)
                    .contentTransition(.numericText(value: used))
                Text("used").font(.footnote).foregroundStyle(MStyle.muted)
            }
            ProgressView(value: used, total: 100).tint(tint)
            if let reset { Text(reset).font(.footnote).monospacedDigit().foregroundStyle(MStyle.muted) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([w.label, span, "\(Int(used.rounded()))% used", reset].compactMap { $0 }.joined(separator: ", "))
        .listRowBackground(MStyle.groupedCard)
    }

    /// "Resets in 2h 14m · 18:00" (weekday added past today).
    static func resetText(_ resetsAtMs: Int64?, now: Date) -> String? {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        guard let r = resetsAtMs, let cd = UsageRingMath.countdown(resetsAtMs: r, nowMs: nowMs) else { return nil }
        if cd == "now" { return "Resetting now" }
        return "Resets in \(cd) · \(clock(Date(timeIntervalSince1970: Double(r) / 1000), now: now))"
    }

    /// "10:02" today, "Tue 10:02" otherwise.
    static func clock(_ date: Date, now: Date) -> String {
        MobileDateText.exact(date, now: now)
    }
}

/// Account address, masked until touched (as on the Usage tab's account screen).
private struct MobileUsageEmail: View {
    let value: String
    @State private var revealed = false
    var body: some View {
        Button { revealed.toggle() } label: {
            Text(revealed ? value : "••••••@••••••").foregroundStyle(MStyle.muted).lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(revealed ? value : "Account email hidden")
        .accessibilityHint(revealed ? "Hides the account email." : "Reveals the account email.")
    }
}
