import Foundation

// Health section (design/health): daily Apple Health summaries the iPhone computes and syncs to the
// user's own Mac daemon (`/api/health-data`, crates/fondation-remote/src/health). Shared by the Mac and
// iOS apps. Values are never logged.

/// How a metric's days combine over a period.
public enum HealthMetricKind: Sendable {
    /// A daily total (steps, minutes, energy).
    case total
    /// A measurement (heart rate, weight).
    case measure
}

/// The page's sections, in order.
public enum HealthSection: String, CaseIterable, Identifiable, Sendable {
    case activity, heart, sleep, body, mindfulness, workouts
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .activity: "Activity"
        case .heart: "Heart"
        case .sleep: "Sleep"
        case .body: "Body Measurements"
        case .mindfulness: "Mindfulness"
        case .workouts: "Workouts"
        }
    }
    public var symbol: String {
        switch self {
        case .activity: "flame.fill"
        case .heart: "heart.fill"
        case .sleep: "bed.double.fill"
        case .body: "figure.arms.open"
        case .mindfulness: "brain.head.profile"
        case .workouts: "figure.run"
        }
    }
    public var metrics: [HealthMetric] { HealthMetric.allCases.filter { $0.section == self } }
}

/// One category, as the daemon names it.
public enum HealthMetric: String, CaseIterable, Identifiable, Codable, Sendable {
    case steps, activeEnergy, exerciseMinutes
    case restingHeartRate, hrv, walkingHeartRate, heartRate
    case sleep
    case weight, bodyFat, leanBodyMass, waist
    case mindfulMinutes
    case workouts

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .steps: "Steps"
        case .activeEnergy: "Active Energy"
        case .exerciseMinutes: "Exercise"
        case .restingHeartRate: "Resting Heart Rate"
        case .hrv: "Heart Rate Variability"
        case .walkingHeartRate: "Walking Heart Rate"
        case .heartRate: "Heart Rate"
        case .sleep: "Sleep"
        case .weight: "Weight"
        case .bodyFat: "Body Fat"
        case .leanBodyMass: "Lean Body Mass"
        case .waist: "Waist Circumference"
        case .mindfulMinutes: "Mindful Minutes"
        case .workouts: "Workouts"
        }
    }

    public var unit: String {
        switch self {
        case .steps: "steps"
        case .activeEnergy: "kcal"
        case .exerciseMinutes, .mindfulMinutes, .workouts: "min"
        case .restingHeartRate, .walkingHeartRate, .heartRate: "bpm"
        case .hrv: "ms"
        case .sleep: "hr"
        case .weight, .leanBodyMass: "kg"
        case .bodyFat: "%"
        case .waist: "cm"
        }
    }

    public var kind: HealthMetricKind {
        switch self {
        case .steps, .activeEnergy, .exerciseMinutes, .sleep, .mindfulMinutes, .workouts: .total
        default: .measure
        }
    }

    public var section: HealthSection {
        switch self {
        case .steps, .activeEnergy, .exerciseMinutes: .activity
        case .restingHeartRate, .hrv, .walkingHeartRate, .heartRate: .heart
        case .sleep: .sleep
        case .weight, .bodyFat, .leanBodyMass, .waist: .body
        case .mindfulMinutes: .mindfulness
        case .workouts: .workouts
        }
    }

    public var symbol: String {
        switch self {
        case .steps: "figure.walk"
        case .activeEnergy: "flame.fill"
        case .exerciseMinutes: "figure.run"
        case .restingHeartRate, .heartRate: "heart.fill"
        case .hrv: "waveform.path.ecg"
        case .walkingHeartRate: "figure.walk.motion"
        case .sleep: "bed.double.fill"
        case .weight: "scalemass.fill"
        case .bodyFat: "percent"
        case .leanBodyMass: "figure.strengthtraining.traditional"
        case .waist: "ruler"
        case .mindfulMinutes: "brain.head.profile"
        case .workouts: "figure.mixed.cardio"
        }
    }

    /// Categorical palette slot (dataviz reference palette): one hue per metric of a section.
    public var colorSlot: Int {
        switch self {
        case .steps: 1
        case .activeEnergy: 2
        case .exerciseMinutes: 6
        case .restingHeartRate: 8
        case .hrv: 7
        case .walkingHeartRate: 5
        case .heartRate: 8
        case .sleep: 7
        case .weight: 1
        case .bodyFat: 2
        case .leanBodyMass: 3
        case .waist: 4
        case .mindfulMinutes: 3
        case .workouts: 6
        }
    }

    /// A daily goal drawn as a line on the charts (in display units), when one is usual.
    public var goal: Double? {
        switch self {
        case .steps: 10_000
        case .exerciseMinutes: 30
        case .sleep: 8
        case .mindfulMinutes: 10
        default: nil
        }
    }

    /// Daily totals start at zero; measurements zoom on their own band.
    public var zeroBased: Bool { kind == .total }

    /// The daemon stores sleep in minutes; the page shows hours.
    public func display(_ stored: Double) -> Double {
        self == .sleep ? stored / 60 : stored
    }

    /// A value with its unit: "8,412 steps", "7 h 32 min", "61 bpm".
    public func format(_ v: Double, unit withUnit: Bool = true) -> String {
        let n = HealthFormat.number(v, decimals: decimals)
        if self == .sleep {
            let minutes = Int((v * 60).rounded())
            if minutes < 60 { return "\(minutes) min" }
            return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
        }
        return withUnit ? (unit == "%" ? "\(n)%" : "\(n) \(unit)") : n
    }

    var decimals: Int {
        switch self {
        case .weight, .leanBodyMass, .bodyFat, .waist: 1
        case .sleep: 1
        default: 0
        }
    }
}

public enum HealthFormat {
    public static func number(_ v: Double, decimals: Int = 0) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        f.minimumFractionDigits = decimals
        f.maximumFractionDigits = decimals
        return f.string(from: NSNumber(value: v)) ?? String(format: "%.\(decimals)f", v)
    }

    /// "+6%", "-12%", "0%".
    public static func percent(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        let body = abs(r) >= 10 || r == r.rounded() ? String(format: "%.0f", abs(r)) : String(format: "%.1f", abs(r))
        return r > 0 ? "+\(body)%" : r < 0 ? "-\(body)%" : "0%"
    }
}

/// One day of one metric, as stored by the daemon (sleep in minutes).
public struct HealthDaySummary: Codable, Equatable, Sendable, Identifiable {
    public var date: String
    public var value: Double
    public var min: Double?
    public var max: Double?
    public var count: Int?
    public var parts: [String: Double]?
    public var id: String { date }

    public init(date: String, value: Double, min: Double? = nil, max: Double? = nil, count: Int? = nil, parts: [String: Double]? = nil) {
        self.date = date
        self.value = value
        self.min = min
        self.max = max
        self.count = count
        self.parts = parts
    }
}

/// One read by an agent or a chat (never values).
public struct HealthRead: Codable, Equatable, Sendable, Identifiable {
    public var atMs: Int64
    public var threadId: String?
    public var tool: String
    public var categories: [String]
    public var range: String
    public var allowed: Bool
    public var id: String { "\(atMs)-\(tool)-\(categories.joined(separator: ","))" }

    public init(atMs: Int64, threadId: String?, tool: String, categories: [String], range: String, allowed: Bool) {
        self.atMs = atMs
        self.threadId = threadId
        self.tool = tool
        self.categories = categories
        self.range = range
        self.allowed = allowed
    }
}

public struct HealthCategoryState: Codable, Equatable, Sendable {
    public var id: String
    public var allowed: Bool
    public var days: [HealthDaySummary]

    public init(id: String, allowed: Bool, days: [HealthDaySummary]) {
        self.id = id
        self.allowed = allowed
        self.days = days
    }
}

/// `GET /api/health-data`.
public struct HealthSnapshot: Codable, Equatable, Sendable {
    public var version: UInt64
    public var enabled: Bool
    public var lastSyncMs: Int64
    public var device: String?
    public var categories: [HealthCategoryState]
    public var reads: [HealthRead]

    public init(version: UInt64 = 0, enabled: Bool = false, lastSyncMs: Int64 = 0, device: String? = nil,
                categories: [HealthCategoryState] = [], reads: [HealthRead] = []) {
        self.version = version
        self.enabled = enabled
        self.lastSyncMs = lastSyncMs
        self.device = device
        self.categories = categories
        self.reads = reads
    }

    public func days(_ m: HealthMetric) -> [HealthDaySummary] {
        categories.first { $0.id == m.rawValue }?.days ?? []
    }

    public func allowed(_ m: HealthMetric) -> Bool {
        categories.first { $0.id == m.rawValue }?.allowed ?? false
    }

    public var hasData: Bool { categories.contains { !$0.days.isEmpty } }
}
