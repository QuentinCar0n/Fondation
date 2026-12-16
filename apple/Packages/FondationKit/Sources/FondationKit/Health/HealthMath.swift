import Foundation

/// The chart ranges of the Health page.
public enum HealthRange: String, CaseIterable, Identifiable, Sendable {
    case week = "1W", month = "1M", sixMonths = "6M", year = "1Y"
    public var id: String { rawValue }

    public var days: Int {
        switch self {
        case .week: 7
        case .month: 30
        case .sixMonths: 182
        case .year: 365
        }
    }

    /// Days up to a month, weeks up to six months, months for a year.
    public var bucket: HealthBucket {
        switch self {
        case .week, .month: .day
        case .sixMonths: .week
        case .year: .month
        }
    }

    /// "previous week", "previous 30 days"...
    public var previousLabel: String {
        switch self {
        case .week: "previous week"
        case .month: "previous 30 days"
        case .sixMonths: "previous 6 months"
        case .year: "previous year"
        }
    }

    /// What the daemon's summary and context routes take.
    public var wire: String {
        switch self {
        case .week: "7d"
        case .month: "30d"
        case .sixMonths: "6m"
        case .year: "1y"
        }
    }
}

public enum HealthBucket: Sendable {
    case day, week, month
}

/// One chart point, in display units (sleep in hours). `parts` holds sleep stages in hours.
public struct HealthPoint: Identifiable, Equatable, Sendable {
    public var date: Date
    public var value: Double
    public var low: Double?
    public var high: Double?
    /// Days with data in the bucket.
    public var days: Int
    public var parts: [String: Double]
    public var id: Date { date }

    public init(date: Date, value: Double, low: Double? = nil, high: Double? = nil, days: Int = 1, parts: [String: Double] = [:]) {
        self.date = date
        self.value = value
        self.low = low
        self.high = high
        self.days = days
        self.parts = parts
    }
}

/// Statistics of a period, in display units.
public struct HealthStats: Equatable, Sendable {
    public var daysWithData: Int = 0
    public var average: Double?
    public var low: Double?
    public var high: Double?
    public var total: Double?
    public var latest: HealthPoint?

    public init(daysWithData: Int = 0, average: Double? = nil, low: Double? = nil, high: Double? = nil, total: Double? = nil, latest: HealthPoint? = nil) {
        self.daysWithData = daysWithData
        self.average = average
        self.low = low
        self.high = high
        self.total = total
        self.latest = latest
    }
}

/// A period against the one just before it.
public struct HealthComparison: Equatable, Sendable {
    public var current: HealthStats
    public var previous: HealthStats
    /// Percent change of the average, nil without both periods.
    public var changePercent: Double?
}

public enum HealthMath {
    /// Gregorian calendar in the given time zone (the phone's for its own days).
    public static func calendar(_ tz: TimeZone = .current) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        c.firstWeekday = 2 // Monday, as the daemon's weeks.
        return c
    }

    public static func dayKey(_ d: Date, calendar: Calendar = calendar()) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public static func date(_ key: String, calendar: Calendar = calendar()) -> Date? {
        let p = key.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))
    }

    /// First day of a range ending on `today` (both included).
    public static func start(of range: HealthRange, today: Date, calendar: Calendar = calendar()) -> Date {
        let t = calendar.startOfDay(for: today)
        return calendar.date(byAdding: .day, value: -(range.days - 1), to: t) ?? t
    }

    static func bucketStart(_ d: Date, _ b: HealthBucket, calendar: Calendar) -> Date {
        switch b {
        case .day: return calendar.startOfDay(for: d)
        case .week:
            return calendar.dateInterval(of: .weekOfYear, for: d)?.start ?? calendar.startOfDay(for: d)
        case .month:
            return calendar.dateInterval(of: .month, for: d)?.start ?? calendar.startOfDay(for: d)
        }
    }

    /// Days between `from` and `to` (inclusive), in display units, oldest first.
    public static func days(_ all: [HealthDaySummary], metric: HealthMetric, from: Date, to: Date,
                            calendar: Calendar = calendar()) -> [HealthPoint] {
        let lo = calendar.startOfDay(for: from), hi = calendar.startOfDay(for: to)
        return all.compactMap { d -> HealthPoint? in
            guard let day = date(d.date, calendar: calendar), day >= lo, day <= hi else { return nil }
            let parts = (d.parts ?? [:]).mapValues { metric.display($0) }
            return HealthPoint(date: day, value: metric.display(d.value),
                               low: d.min.map(metric.display), high: d.max.map(metric.display), parts: parts)
        }
        .sorted { $0.date < $1.date }
    }

    /// The chart series of a range: days, or averages per week or month (an average day, not a total).
    public static func series(_ all: [HealthDaySummary], metric: HealthMetric, range: HealthRange, today: Date,
                              calendar: Calendar = calendar()) -> [HealthPoint] {
        let points = days(all, metric: metric, from: start(of: range, today: today, calendar: calendar), to: today, calendar: calendar)
        guard range.bucket != .day else { return points }
        var groups: [Date: [HealthPoint]] = [:]
        for p in points { groups[bucketStart(p.date, range.bucket, calendar: calendar), default: []].append(p) }
        return groups.keys.sorted().map { key in
            let g = groups[key] ?? []
            let n = Double(g.count)
            var parts: [String: Double] = [:]
            for p in g { for (k, v) in p.parts { parts[k, default: 0] += v / n } }
            return HealthPoint(date: key, value: g.map(\.value).reduce(0, +) / n,
                               low: g.map { $0.low ?? $0.value }.min(), high: g.map { $0.high ?? $0.value }.max(),
                               days: g.count, parts: parts)
        }
    }

    public static func stats(_ points: [HealthPoint], metric: HealthMetric) -> HealthStats {
        guard !points.isEmpty else { return HealthStats() }
        let values = points.map(\.value)
        let sum = values.reduce(0, +)
        let low: Double, high: Double
        switch metric.kind {
        case .total:
            low = values.min() ?? 0
            high = values.max() ?? 0
        case .measure:
            low = points.map { $0.low ?? $0.value }.min() ?? 0
            high = points.map { $0.high ?? $0.value }.max() ?? 0
        }
        return HealthStats(daysWithData: points.count, average: sum / Double(points.count), low: low, high: high,
                           total: metric.kind == .total ? sum : nil, latest: points.max { $0.date < $1.date })
    }

    /// A range against the range of the same length just before it (daily values, not buckets).
    public static func compare(_ all: [HealthDaySummary], metric: HealthMetric, range: HealthRange, today: Date,
                               calendar: Calendar = calendar()) -> HealthComparison {
        let from = start(of: range, today: today, calendar: calendar)
        let prevTo = calendar.date(byAdding: .day, value: -1, to: from) ?? from
        let prevFrom = calendar.date(byAdding: .day, value: -(range.days - 1), to: prevTo) ?? prevTo
        let cur = stats(days(all, metric: metric, from: from, to: today, calendar: calendar), metric: metric)
        let prev = stats(days(all, metric: metric, from: prevFrom, to: prevTo, calendar: calendar), metric: metric)
        var change: Double?
        if let a = cur.average, let b = prev.average, abs(b) > .ulpOfOne { change = (a - b) / b * 100 }
        return HealthComparison(current: cur, previous: prev, changePercent: change)
    }

    /// The y-axis band: from zero for daily totals (and their goal), else the data padded by 15 %.
    public static func yDomain(_ points: [HealthPoint], metric: HealthMetric) -> ClosedRange<Double> {
        let highs = points.map { $0.high ?? $0.value } + (metric.goal.map { [$0] } ?? [])
        let lows = points.map { $0.low ?? $0.value }
        guard let top = highs.max(), let bottom = lows.min() else { return 0...1 }
        if metric.zeroBased { return 0...max(top * 1.1, 1) }
        let span = max(top - bottom, max(abs(top) * 0.02, 1))
        return max(0, bottom - span * 0.15)...(top + span * 0.15)
    }

    /// The point nearest to a date (scrubbing).
    public static func nearest(_ points: [HealthPoint], to d: Date) -> HealthPoint? {
        points.min { abs($0.date.timeIntervalSince(d)) < abs($1.date.timeIntervalSince(d)) }
    }
}

// MARK: - Sleep nights

/// One HealthKit sleep sample, reduced to what the nightly summary needs.
public struct HealthSleepSegment: Sendable, Equatable {
    public enum Stage: String, Sendable {
        case deep, core, rem, awake, asleep, inBed
    }
    public var start: Date
    public var end: Date
    public var stage: Stage
    public var source: String

    public init(start: Date, end: Date, stage: Stage, source: String) {
        self.start = start
        self.end = end
        self.stage = stage
        self.source = source
    }
}

public enum HealthSleepMath {
    /// Nightly summaries (minutes): a night belongs to the day its sleep ends (the wake-up day).
    /// Several sources (watch, phone) record the same night: the source with the most staged sleep
    /// that night wins, so nothing is counted twice. `value` is time asleep (deep + core + rem +
    /// unstaged asleep); `inBed` alone never counts.
    public static func nights(_ segments: [HealthSleepSegment], calendar: Calendar = HealthMath.calendar()) -> [HealthDaySummary] {
        // night -> source -> stage -> minutes. A source's segments form one session while gaps stay
        // under 3 hours; the whole session goes to the day it ends, so a night across midnight is
        // never split in two.
        var table: [String: [String: [String: Double]]] = [:]
        let bySource = Dictionary(grouping: segments.filter { $0.end > $0.start }, by: \.source)
        for (source, list) in bySource {
            var session: [HealthSleepSegment] = []
            func flush() {
                guard let last = session.map(\.end).max() else { return }
                let key = HealthMath.dayKey(last, calendar: calendar)
                for s in session {
                    table[key, default: [:]][source, default: [:]][s.stage.rawValue, default: 0] += s.end.timeIntervalSince(s.start) / 60
                }
                session = []
            }
            for s in list.sorted(by: { $0.start < $1.start }) {
                if let end = session.map(\.end).max(), s.start.timeIntervalSince(end) > 3 * 3600 { flush() }
                session.append(s)
            }
            flush()
        }
        let asleepStages = ["deep", "core", "rem", "asleep"]
        return table.keys.sorted().compactMap { key in
            let bySource = table[key] ?? [:]
            func staged(_ m: [String: Double]) -> Double { ["deep", "core", "rem"].reduce(0) { $0 + (m[$1] ?? 0) } }
            func asleep(_ m: [String: Double]) -> Double { asleepStages.reduce(0) { $0 + (m[$1] ?? 0) } }
            guard let best = bySource.values.max(by: { (staged($0), asleep($0)) < (staged($1), asleep($1)) }) else { return nil }
            let total = asleep(best)
            guard total > 0 else { return nil }
            var parts: [String: Double] = [:]
            for k in ["deep", "core", "rem", "awake"] { if let v = best[k], v > 0 { parts[k] = (v * 10).rounded() / 10 } }
            // Unstaged sleep (older watches, phone only) shows as core.
            if let a = best["asleep"], a > 0 { parts["core", default: 0] += (a * 10).rounded() / 10 }
            return HealthDaySummary(date: key, value: (total * 10).rounded() / 10, parts: parts)
        }
    }
}
