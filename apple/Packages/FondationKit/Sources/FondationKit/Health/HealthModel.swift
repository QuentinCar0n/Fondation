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
    @ObservationIgnored private var baseURL: URL?

    public init(demo: Bool = HealthModel.demoRequested) {
        self.demo = demo
        if demo {
            snapshot = HealthSampleData.snapshot()
            loaded = true
        }
    }

    public var client: HealthClient? { baseURL.map(HealthClient.init(baseURL:)) }
    public var today: Date { Date() }

    public func load(_ base: URL?) async {
        guard !demo else { return }
        if let base { baseURL = base }
        guard let client else { return }
        loading = !loaded
        defer { loading = false }
        do {
            let s = try await client.state()
            if s != snapshot { snapshot = s }
            loaded = true
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply(_ op: @escaping (HealthClient) async throws -> HealthSnapshot) async {
        guard let client else { return }
        do {
            snapshot = try await op(client)
            error = nil
        } catch {
            self.error = error.localizedDescription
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
