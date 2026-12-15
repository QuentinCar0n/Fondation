import Foundation

/// Synthetic health data for demos and screenshots (`FONDATION_HEALTH_DEMO=1`). Deterministic, so
/// two runs draw the same charts; never mixed with real data, and the page marks it "Sample data".
public enum HealthSampleData {
    /// A small seeded generator (SplitMix64).
    struct Rng {
        var state: UInt64
        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return Double(z >> 11) / Double(1 << 53)
        }
        mutating func around(_ mid: Double, _ spread: Double) -> Double { mid + (next() * 2 - 1) * spread }
    }

    /// Daily summaries (as the phone would send them, sleep in minutes) for `days` days to `today`.
    public static func days(today: Date = Date(), days count: Int = 400, calendar: Calendar = HealthMath.calendar()) -> [HealthMetric: [HealthDaySummary]] {
        var rng = Rng(state: 42)
        var out: [HealthMetric: [HealthDaySummary]] = [:]
        let t = calendar.startOfDay(for: today)
        for i in stride(from: count - 1, through: 0, by: -1) {
            guard let d = calendar.date(byAdding: .day, value: -i, to: t) else { continue }
            let key = HealthMath.dayKey(d, calendar: calendar)
            let weekday = calendar.component(.weekday, from: d)
            let weekend = weekday == 1 || weekday == 7
            // Slow trends over the year: fitter, lighter.
            let progress = Double(count - i) / Double(count)
            let season = sin(Double(i) / 58)
            func add(_ m: HealthMetric, _ v: Double, min: Double? = nil, max: Double? = nil, count: Int? = nil, parts: [String: Double]? = nil) {
                out[m, default: []].append(HealthDaySummary(date: key, value: (v * 10).rounded() / 10,
                                                            min: min.map { ($0 * 10).rounded() / 10 },
                                                            max: max.map { ($0 * 10).rounded() / 10 }, count: count, parts: parts))
            }
            let steps = max(1800, rng.around(weekend ? 10_400 : 8_200, 2_600) + progress * 1_400 + season * 600)
            add(.steps, steps.rounded())
            add(.activeEnergy, (steps * 0.047 + rng.around(120, 60)).rounded())
            add(.exerciseMinutes, max(0, rng.around(weekend ? 44 : 27, 18) + progress * 6).rounded())
            let rhr = 62 - progress * 4 + rng.around(0, 2.2) + season * 0.8
            add(.restingHeartRate, rhr.rounded(), min: (rhr - 4).rounded(), max: (rhr + 3).rounded())
            add(.hrv, max(18, rng.around(46 + progress * 7, 9)).rounded())
            add(.walkingHeartRate, (rng.around(104, 5) - progress * 3).rounded())
            let hr = rng.around(74, 4)
            add(.heartRate, hr.rounded(), min: (rhr - 3).rounded(), max: (hr + rng.around(58, 18)).rounded())
            // A few nights without the watch.
            if rng.next() > 0.06 {
                let asleep = rng.around(weekend ? 465 : 425, 45)
                let deep = asleep * rng.around(0.16, 0.03), rem = asleep * rng.around(0.22, 0.04)
                add(.sleep, asleep, parts: ["deep": deep, "rem": rem, "core": asleep - deep - rem, "awake": rng.around(24, 12)])
            }
            // Body: a weigh-in most mornings, waist every couple of weeks.
            if rng.next() > 0.3 {
                let w = 81.6 - progress * 3.1 + rng.around(0, 0.45)
                add(.weight, w)
                add(.bodyFat, 21.8 - progress * 2.2 + rng.around(0, 0.35))
                add(.leanBodyMass, w * (1 - (21.8 - progress * 2.2) / 100))
            }
            if i % 14 == 3 { add(.waist, 88.5 - progress * 3 + rng.around(0, 0.4)) }
            if rng.next() > 0.45 { add(.mindfulMinutes, rng.around(11, 6).rounded()) }
            if rng.next() > (weekend ? 0.35 : 0.6) {
                let kinds = ["Running", "Cycling", "Strength", "Yoga"]
                let kind = kinds[Int(rng.next() * Double(kinds.count)) % kinds.count]
                let minutes = rng.around(kind == "Cycling" ? 55 : 38, 12).rounded()
                add(.workouts, minutes, count: 1, parts: [kind: minutes])
            }
        }
        return out
    }

    /// A full page state built from `days`, as the daemon would serve it.
    public static func snapshot(today: Date = Date()) -> HealthSnapshot {
        let all = days(today: today)
        let reads: [HealthRead] = [
            HealthRead(atMs: Int64(today.timeIntervalSince1970 * 1000) - 25 * 60_000, threadId: "thr_demo1", tool: "health_summary",
                       categories: ["sleep"], range: "30d", allowed: true),
            HealthRead(atMs: Int64(today.timeIntervalSince1970 * 1000) - 3 * 3_600_000, threadId: "thr_demo2", tool: "health_summary",
                       categories: ["steps", "exerciseMinutes"], range: "7d", allowed: true),
            HealthRead(atMs: Int64(today.timeIntervalSince1970 * 1000) - 27 * 3_600_000, threadId: "thr_demo3", tool: "health_summary",
                       categories: ["weight"], range: "1y", allowed: false),
        ]
        return HealthSnapshot(
            version: 1, enabled: true, lastSyncMs: Int64(today.timeIntervalSince1970 * 1000) - 4 * 60_000, device: "iPhone",
            categories: HealthMetric.allCases.map { m in
                HealthCategoryState(id: m.rawValue, allowed: m.section != .body, days: all[m] ?? [])
            },
            reads: reads
        )
    }
}
