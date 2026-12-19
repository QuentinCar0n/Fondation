import Foundation

// Highlights and "today" numbers of the Health summary, computed from the daily summaries.
// Sentences compare the person with their own usual level (the four weeks before), in plain words,
// never against a population and never as advice.

/// One highlight: a sentence and the numbers that prove it.
public struct HealthInsight: Identifiable, Equatable, Sendable {
    public var metric: HealthMetric
    public var sentence: String
    /// This period against the usual one (display units), when the insight is a comparison.
    public var current: Double?
    public var usual: Double?
    public var currentLabel: String
    public var usualLabel: String
    /// Daily values for a sparkline, when the insight is a trend.
    public var trend: [Double]
    public var id: String { metric.rawValue }

    /// The sentence for display: no-break spaces inside numbers with units ("7 h 27 min", "57 bpm"),
    /// so a line never breaks between a number and its unit.
    public var displaySentence: String { HealthInsights.keepUnits(sentence) }
}

/// A metric's latest value against its usual level, for the summary cards.
public struct HealthLatest: Equatable, Sendable {
    public var value: Double
    public var date: Date
    /// Average of the 30 days before the latest day (display units), nil under 5 days.
    public var usual: Double?
}

public enum HealthInsights {
    /// Highlights in a fixed order (sleep, steps, resting heart rate, workouts, weight), only when
    /// there is enough data, at most `limit`.
    public static func build(_ s: HealthSnapshot, today: Date, limit: Int = 4,
                             calendar: Calendar = HealthMath.calendar()) -> [HealthInsight] {
        let list = [sleep(s, today, calendar), steps(s, today, calendar), restingHeart(s, today, calendar),
                    workouts(s, today, calendar), weight(s, today, calendar)]
        return Array(list.compactMap { $0 }.prefix(limit))
    }

    /// Average of a metric over `days` days ending `endOffset` days before today, with the count.
    static func average(_ s: HealthSnapshot, _ m: HealthMetric, today: Date, days: Int, endOffset: Int,
                        _ cal: Calendar) -> (value: Double, count: Int)? {
        let end = cal.date(byAdding: .day, value: -endOffset, to: cal.startOfDay(for: today)) ?? today
        let start = cal.date(byAdding: .day, value: -(days - 1), to: end) ?? end
        let pts = HealthMath.days(s.days(m), metric: m, from: start, to: end, calendar: cal)
        guard !pts.isEmpty else { return nil }
        return (pts.map(\.value).reduce(0, +) / Double(pts.count), pts.count)
    }

    /// No-break spaces between a number and its unit, and between "h" and the minutes after it.
    public static func keepUnits(_ s: String) -> String {
        var out = s.replacingOccurrences(of: #"(\d) (h|min|bpm|kg|steps|ms|kcal|sessions)\b"#, with: "$1\u{00A0}$2", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\bh (\d)"#, with: "h\u{00A0}$1", options: .regularExpression)
        return out
    }

    /// "40 min", "1 h 5 min".
    public static func duration(minutes: Double) -> String {
        let m = Int(abs(minutes).rounded())
        return m >= 60 ? "\(m / 60) h\(m % 60 == 0 ? "" : " \(m % 60) min")" : "\(m) min"
    }

    static func sleep(_ s: HealthSnapshot, _ today: Date, _ cal: Calendar) -> HealthInsight? {
        guard let week = average(s, .sleep, today: today, days: 7, endOffset: 0, cal), week.count >= 3,
              let usual = average(s, .sleep, today: today, days: 28, endOffset: 7, cal), usual.count >= 7 else { return nil }
        let diff = (week.value - usual.value) * 60
        let sentence = abs(diff) < 15
            ? "Your sleep this week is close to your usual \(HealthMetric.sleep.format(usual.value))."
            : "You slept \(duration(minutes: diff)) \(diff > 0 ? "more" : "less") than usual each night this week."
        return HealthInsight(metric: .sleep, sentence: sentence, current: week.value, usual: usual.value,
                             currentLabel: "This week", usualLabel: "Usual", trend: [])
    }

    static func steps(_ s: HealthSnapshot, _ today: Date, _ cal: Calendar) -> HealthInsight? {
        guard let week = average(s, .steps, today: today, days: 7, endOffset: 0, cal), week.count >= 3,
              let usual = average(s, .steps, today: today, days: 28, endOffset: 7, cal), usual.count >= 7, usual.value > 0 else { return nil }
        let pct = (week.value - usual.value) / usual.value * 100
        let sentence = abs(pct) < 5
            ? "You are walking about as much as usual this week."
            : "You walked \(Int(abs(pct).rounded()))% \(pct > 0 ? "more" : "less") than usual this week."
        return HealthInsight(metric: .steps, sentence: sentence, current: week.value, usual: usual.value,
                             currentLabel: "Daily average this week", usualLabel: "Usual", trend: [])
    }

    static func restingHeart(_ s: HealthSnapshot, _ today: Date, _ cal: Calendar) -> HealthInsight? {
        guard let now = average(s, .restingHeartRate, today: today, days: 7, endOffset: 0, cal), now.count >= 3,
              let before = average(s, .restingHeartRate, today: today, days: 7, endOffset: 28, cal), before.count >= 3 else { return nil }
        let diff = now.value - before.value
        let unit = HealthMetric.restingHeartRate
        let sentence = abs(diff) < 1
            ? "Your resting heart rate is steady at \(unit.format(now.value))."
            : "Your resting heart rate is trending \(diff < 0 ? "down" : "up"): \(unit.format(now.value)) this week, \(unit.format(before.value, unit: false)) a month ago."
        let start = cal.date(byAdding: .day, value: -34, to: cal.startOfDay(for: today)) ?? today
        let trend = HealthMath.days(s.days(.restingHeartRate), metric: .restingHeartRate, from: start, to: today, calendar: cal).map(\.value)
        return HealthInsight(metric: .restingHeartRate, sentence: sentence, current: nil, usual: nil,
                             currentLabel: "", usualLabel: "", trend: trend)
    }

    static func workouts(_ s: HealthSnapshot, _ today: Date, _ cal: Calendar) -> HealthInsight? {
        func sessions(days: Int, endOffset: Int) -> Int {
            let end = cal.date(byAdding: .day, value: -endOffset, to: cal.startOfDay(for: today)) ?? today
            let start = cal.date(byAdding: .day, value: -(days - 1), to: end) ?? end
            return HealthMath.days(s.days(.workouts), metric: .workouts, from: start, to: end, calendar: cal).count
        }
        let week = sessions(days: 7, endOffset: 0)
        let usual = Double(sessions(days: 28, endOffset: 7)) / 4
        guard week + Int(usual.rounded()) > 0, !s.days(.workouts).isEmpty else { return nil }
        let times = week == 1 ? "once" : week == 2 ? "twice" : "\(week) times"
        let more = Double(week) - usual
        let tail = abs(more) < 0.75 ? ", as usual" : more > 0 ? ", more than your usual \(HealthFormat.number(usual, decimals: usual.rounded() == usual ? 0 : 1))" : ", less than your usual \(HealthFormat.number(usual, decimals: usual.rounded() == usual ? 0 : 1))"
        return HealthInsight(metric: .workouts, sentence: "You worked out \(times) this week\(tail).", current: Double(week), usual: usual,
                             currentLabel: "This week", usualLabel: "Usual week", trend: [])
    }

    static func weight(_ s: HealthSnapshot, _ today: Date, _ cal: Calendar) -> HealthInsight? {
        guard let now = average(s, .weight, today: today, days: 14, endOffset: 0, cal), now.count >= 3,
              let before = average(s, .weight, today: today, days: 14, endOffset: 90, cal), before.count >= 3 else { return nil }
        let diff = now.value - before.value
        guard abs(diff) >= 0.3 else { return nil }
        let start = cal.date(byAdding: .day, value: -104, to: cal.startOfDay(for: today)) ?? today
        let trend = HealthMath.days(s.days(.weight), metric: .weight, from: start, to: today, calendar: cal).map(\.value)
        return HealthInsight(metric: .weight, sentence: "Your weight is \(diff < 0 ? "down" : "up") \(HealthMetric.weight.format(abs(diff))) over the last 3 months.",
                             current: nil, usual: nil, currentLabel: "", usualLabel: "", trend: trend)
    }

    /// The latest day of a metric and its usual level (the 30 days before it).
    public static func latest(_ s: HealthSnapshot, _ m: HealthMetric, today: Date,
                              calendar cal: Calendar = HealthMath.calendar()) -> HealthLatest? {
        let all = HealthMath.days(s.days(m), metric: m, from: .distantPast, to: today, calendar: cal)
        guard let last = all.last else { return nil }
        let from = cal.date(byAdding: .day, value: -30, to: last.date) ?? last.date
        let before = all.filter { $0.date >= from && $0.date < last.date }
        let usual = before.count >= 5 ? before.map(\.value).reduce(0, +) / Double(before.count) : nil
        return HealthLatest(value: last.value, date: last.date, usual: usual)
    }

    /// Today's value of a daily total (display units), nil when nothing was recorded today.
    public static func today(_ s: HealthSnapshot, _ m: HealthMetric, today: Date,
                             calendar cal: Calendar = HealthMath.calendar()) -> Double? {
        HealthMath.days(s.days(m), metric: m, from: today, to: today, calendar: cal).first?.value
    }
}
