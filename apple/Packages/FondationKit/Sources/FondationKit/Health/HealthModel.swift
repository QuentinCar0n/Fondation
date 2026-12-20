import Foundation
import Observation

/// What the Health page shows: the daemon's state, or sample data in demo mode.
@Observable @MainActor
public final class HealthModel {
    public static let shared = HealthModel()

    public var snapshot = HealthSnapshot()
    public var loaded = false
    public var loading = false
    public var error: String?
    /// Synthetic data (`FONDATION_HEALTH_DEMO=1` in the environment, or the launch argument
    /// `-FONDATION_HEALTH_DEMO 1`): no daemon calls, a "Sample data" badge.
    public var demo: Bool
    nonisolated public static var demoRequested: Bool {
        ProcessInfo.processInfo.environment["FONDATION_HEALTH_DEMO"] == "1"
            || UserDefaults.standard.string(forKey: "FONDATION_HEALTH_DEMO") == "1"
    }
    /// The phone's collector, set by the iOS app: connects Apple Health and syncs now.
    public var phoneSync: (@MainActor () async -> Void)?
    public var syncing = false
    /// The Mac did not answer (or none is paired): the page shows the last known state with a
    /// quiet "Updated" note, never a full-page error (owner review 2026-12-20).
    public var macUnreachable = false
    /// When `snapshot` was last confirmed, by the Mac or by Apple Health on this iPhone.
    public var updatedAtMs: Int64?
    @ObservationIgnored private var baseURL: URL?
    /// The cached copy of the last snapshot (the iOS app passes a file; nil keeps nothing).
    @ObservationIgnored public var cacheURL: URL?

    public init(demo: Bool = HealthModel.demoRequested, cacheURL: URL? = nil) {
        self.demo = demo
        self.cacheURL = cacheURL
        if demo {
            snapshot = HealthSampleData.snapshot()
            loaded = true
        } else {
            restoreCache()
        }
    }

    private struct Cached: Codable {
        var snapshot: HealthSnapshot
        var updatedAtMs: Int64
    }

    /// Sets the cache file once and restores it (the iOS app, before the page first renders).
    public func configureCache(_ url: URL) {
        guard cacheURL == nil, !demo else { return }
        cacheURL = url
        if !loaded { restoreCache() }
    }

    /// Restores the last snapshot from `cacheURL`: the page renders at once, Mac or not.
    public func restoreCache() {
        guard let cacheURL, let data = try? Data(contentsOf: cacheURL),
              let c = try? JSONDecoder().decode(Cached.self, from: data) else { return }
        snapshot = c.snapshot
        updatedAtMs = c.updatedAtMs
        loaded = true
    }

    private func saveCache() {
        guard let cacheURL, !demo else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        updatedAtMs = now
        if let data = try? JSONEncoder().encode(Cached(snapshot: snapshot, updatedAtMs: now)) {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: [.atomic, .completeFileProtection])
        }
    }

    /// Daily summaries read on this iPhone: they show at once, before (or without) the Mac.
    public func applyLocal(_ days: [HealthMetric: [HealthDaySummary]]) {
        for (m, list) in days {
            if let i = snapshot.categories.firstIndex(where: { $0.id == m.rawValue }) {
                snapshot.categories[i].days = list
            } else {
                snapshot.categories.append(HealthCategoryState(id: m.rawValue, allowed: false, days: list))
            }
        }
        loaded = true
        saveCache()
    }

    public var client: HealthClient? { baseURL.map(HealthClient.init(baseURL:)) }
    public var today: Date { Date() }

    public func load(_ base: URL?) async {
        guard !demo else { return }
        if let base { baseURL = base }
        guard let client else {
            // No Mac: what this iPhone knows (the cache, or the opt-in) instead of a spinner.
            macUnreachable = true
            loaded = true
            return
        }
        loading = !loaded
        defer { loading = false }
        do {
            let s = try await client.state()
            if s != snapshot { snapshot = s }
            loaded = true
            error = nil
            macUnreachable = false
            saveCache()
        } catch {
            // The Mac is away: keep the last state, say when it was updated.
            macUnreachable = true
            loaded = true
            self.error = nil
        }
    }

    private func apply(_ op: @escaping (HealthClient) async throws -> HealthSnapshot) async {
        guard let client else { macUnreachable = true; saveCache(); return }
        do {
            snapshot = try await op(client)
            error = nil
            macUnreachable = false
            saveCache()
        } catch {
            // Kept on this iPhone; the Mac gets it with the next sync.
            macUnreachable = true
            saveCache()
        }
    }

    /// Opt-in: turns Health on with the categories agents may read, then asks the phone to sync.
    public func turnOn(allowing allowed: Set<HealthMetric>) async {
        let access = Dictionary(uniqueKeysWithValues: HealthMetric.allCases.map { ($0, allowed.contains($0)) })
        if demo {
            snapshot.enabled = true
            for i in snapshot.categories.indices {
                snapshot.categories[i].allowed = HealthMetric(rawValue: snapshot.categories[i].id).map(allowed.contains) ?? false
            }
            return
        }
        // On here first: the page works on this iPhone alone, the Mac learns it when it answers.
        snapshot.enabled = true
        for m in HealthMetric.allCases {
            if let i = snapshot.categories.firstIndex(where: { $0.id == m.rawValue }) {
                snapshot.categories[i].allowed = allowed.contains(m)
            } else {
                snapshot.categories.append(HealthCategoryState(id: m.rawValue, allowed: allowed.contains(m), days: []))
            }
        }
        await apply { try await $0.setEnabled(true, access: access) }
        await syncNow()
    }

    public func turnOff() async {
        if demo { snapshot.enabled = false; return }
        await apply { try await $0.setEnabled(false) }
    }

    public func setAccess(_ m: HealthMetric, _ allowed: Bool) async {
        if let i = snapshot.categories.firstIndex(where: { $0.id == m.rawValue }) {
            snapshot.categories[i].allowed = allowed
        } else {
            snapshot.categories.append(HealthCategoryState(id: m.rawValue, allowed: allowed, days: []))
        }
        guard !demo else { return }
        await apply { try await $0.setAccess(m, allowed) }
    }

    public func deleteData() async {
        if demo {
            for i in snapshot.categories.indices { snapshot.categories[i].days = [] }
            snapshot.reads = []
            snapshot.lastSyncMs = 0
            return
        }
        await apply { try await $0.deleteData() }
    }

    public func syncNow() async {
        guard let phoneSync, !syncing else { return }
        syncing = true
        defer { syncing = false }
        await phoneSync()
        await load(nil)
    }

    /// The context attached to a chat: the daemon's text (allowed categories only, logged there).
    public func context(range: HealthRange, metric: HealthMetric? = nil) async -> String? {
        if demo { return Self.localContext(snapshot, range: range, metric: metric, today: today) }
        guard let client else { return nil }
        do { return try await client.context(range: range, metric: metric) } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// The same text, computed here (demo mode and previews).
    nonisolated public static func localContext(_ s: HealthSnapshot, range: HealthRange, metric: HealthMetric?, today: Date) -> String {
        let metrics = (metric.map { [$0] } ?? HealthMetric.allCases).filter { s.allowed($0) }
        var lines = ["Health summary from Apple Health (sample data), last \(range.days) days. Daily summaries, read only."]
        for m in metrics {
            let c = HealthMath.compare(s.days(m), metric: m, range: range, today: today)
            guard let avg = c.current.average else { continue }
            var line = "- \(m.title): average \(m.format(avg)), low \(m.format(c.current.low ?? avg)), high \(m.format(c.current.high ?? avg))"
            if let p = c.changePercent { line += ", \(HealthFormat.percent(p)) vs \(range.previousLabel)" }
            lines.append(line + ", \(c.current.daysWithData)/\(range.days) days with data")
        }
        return lines.joined(separator: "\n")
    }

    /// The message of a chat started from Health: the prompt, then the attached summary.
    nonisolated public static func chatMessage(prompt: String, context: String) -> String {
        """
        \(prompt)

        <health_summary source="Fondation Health" note="Daily summaries the user shared from Apple Health. Not medical advice; suggest a clinician for medical concerns.">
        \(context)
        </health_summary>
        """
    }
}

/// A suggested question on the Home tab.
public struct HealthPrompt: Identifiable, Sendable {
    public var id: String { title }
    public var title: String
    public var detail: String
    public var symbol: String
    public var colorSlot: Int
    public var range: HealthRange
    /// Card background in HealthCards.xcassets (FondationKit resources), 768 x 512 JPEG.
    public var art: String

    public static let all: [HealthPrompt] = [
        HealthPrompt(title: "Health summary", detail: "Summarize my health over the last month", symbol: "text.page.fill", colorSlot: 1, range: .month, art: "health-card-health-summary"),
        HealthPrompt(title: "Fitness plan", detail: "Create a realistic weekly fitness plan based on my health data", symbol: "figure.run", colorSlot: 6, range: .month, art: "health-card-fitness-plan"),
        HealthPrompt(title: "Sleep check-in", detail: "How has my sleep been, and what could improve it?", symbol: "moon.stars.fill", colorSlot: 7, range: .month, art: "health-card-sleep-checkin"),
        HealthPrompt(title: "Heart trends", detail: "Explain my resting heart rate and HRV trends", symbol: "heart.text.square.fill", colorSlot: 8, range: .sixMonths, art: "health-card-heart-trends"),
        HealthPrompt(title: "Metabolic health", detail: "What do my activity and body measurements say about my metabolic health?", symbol: "flame.fill", colorSlot: 2, range: .sixMonths, art: "health-card-metabolic-health"),
        HealthPrompt(title: "Doctor visit", detail: "Prepare questions for my next checkup from my recent data", symbol: "stethoscope", colorSlot: 3, range: .sixMonths, art: "health-card-doctor-visit"),
    ]
}
