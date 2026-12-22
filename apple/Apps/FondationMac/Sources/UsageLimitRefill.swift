import FondationKit
import SwiftUI

// Usage limits: compact window rows of the environment card, with the refill countdown
// "↻ <duration>" and the resets banked on the account. Using a reset is UsageResetCard (FondationKit),
// on the Limits tab.
// Data: GET /api/usage/limits (crates/fondation-remote/src/usage_limits.rs, `reset_credits`).

/// Daemon of the chat on screen, kept by `TimelineExtras` and `ComposerShell` (owned views that hold the
/// store) for views built without it, such as the environment card's usage block.
@MainActor
@Observable
final class MacActiveDaemon {
    static let shared = MacActiveDaemon()
    var current: URL = FondationStoreViewModel.defaultBaseURL
    static var base: URL { shared.current }
    static func track(_ store: FondationStoreViewModel) {
        if shared.current != store.baseURL { shared.current = store.baseURL }
    }
}

/// Usage-window reset label in its `refill` style: "↻ 1h 20m" (compact limit rows).
enum MacLimitRefill {
    static func label(_ w: MacLimitWindow, now: Date) -> String? {
        guard let r = w.resetsAtMs else { return nil }
        let ms = Int64(Double(r) - now.timeIntervalSince1970 * 1000)
        if ms <= 0 { return "resets now" }
        return "↻ \(WorkflowPauseText.countdown(ms))"
    }
}

/// Reads GET /api/usage/limits for the environment card and the Limits tab.
enum MacLimitsLoader {
    struct Report: Decodable {
        let pools: [MacLimitPool]
        var canManageProviders: Bool?
        /// The daemon served its cached report and reads the accounts again in the background.
        var refreshing: Bool?
        enum CodingKeys: String, CodingKey { case pools, canManageProviders = "can_manage_providers", refreshing }
    }

    /// Last report per daemon, kept for the life of the app: the Limits tab and the environment
    /// card show it at once on reopen, then refresh it silently.
    @MainActor static var memory: [URL: Report] = [:]

    /// Last report for this daemon: memory first, then the copy kept on disk by the previous launch,
    /// so the Limits tab opens filled even right after the app starts.
    @MainActor static func cached(base: URL) -> Report? {
        if let r = memory[base] { return r }
        guard let d = try? Data(contentsOf: diskURL(base)), let r = try? JSONDecoder().decode(Report.self, from: d) else { return nil }
        var shown = r
        shown.refreshing = nil
        memory[base] = shown
        return shown
    }

    private static func diskURL(_ base: URL) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let key = base.absoluteString.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return dir.appendingPathComponent("usage-limits-\(String(key)).json")
    }

    /// Loads and remembers the report; while the daemon says it is refreshing, asks again a few
    /// times (every 2 s) and calls `update` with each newer report.
    @MainActor static func loadRemembering(base: URL, fresh: Bool, update: (Report) -> Void) async -> Bool {
        guard var report = await load(base: base, fresh: fresh) else { return false }
        memory[base] = report
        update(report)
        var tries = 0
        while report.refreshing == true, tries < 10, !Task.isCancelled {
            tries += 1
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let next = await load(base: base, fresh: false) else { break }
            report = next
            memory[base] = report
            update(report)
        }
        return true
    }

    static func load(base: URL, fresh: Bool) async -> Report? {
        var comps = URLComponents(url: base.appendingPathComponent("api/usage/limits"), resolvingAgainstBaseURL: false)
        if fresh { comps?.queryItems = [URLQueryItem(name: "fresh", value: "1")] }
        guard let url = comps?.url,
              let (d, r) = try? await DaemonClient.shared.data(from: url),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let report = try? JSONDecoder().decode(Report.self, from: d) else { return nil }
        // An empty report clears the copy on disk: an old filled copy would come back at every launch.
        if report.pools.isEmpty {
            try? FileManager.default.removeItem(at: diskURL(base))
        } else {
            try? d.write(to: diskURL(base), options: .atomic)
        }
        return report
    }

    /// Card of the thread's provider: same instance first, then the same driver.
    static func pool(for providerId: String, in pools: [MacLimitPool]) -> MacLimitPool? {
        if let p = pools.first(where: { $0.instanceId == providerId }) { return p }
        let id = providerId.lowercased()
        return pools.first { id.contains($0.driver.lowercased()) }
    }
}

/// Compact rows of the environment card: "<window> <n>% left ↻ <t>" and "<n> resets · expires in <t>".
struct MacCompactLimitRows: View {
    @Environment(\.colorScheme) private var scheme
    let pool: MacLimitPool

    var body: some View {
        let acc = pool.accounts.first
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            VStack(alignment: .leading, spacing: 2) {
                ForEach(acc?.windows ?? []) { w in
                    HStack(spacing: 6) {
                        Text(w.label).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1)
                        Spacer(minLength: 6)
                        Text("\(w.remaining)% left").font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(FStyle.controlFg(scheme))
                        if let refill = MacLimitRefill.label(w, now: ctx.date) {
                            Text(refill).font(.system(size: 11)).monospacedDigit().foregroundStyle(FStyle.fgMuted(scheme))
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(UsageLimitsList.axLabel(w, timeLeft: w.timeLeftPercent(now: ctx.date), reset: w.resetLabel(now: ctx.date)))
                }
                if let credits = acc?.resetCredits, credits.availableCount > 0 {
                    Text(credits.compactSummary(nowMs: Int64(ctx.date.timeIntervalSince1970 * 1000))).font(.system(size: 11)).monospacedDigit().foregroundStyle(FStyle.fgMuted(scheme))
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 6)
        }
    }
}
