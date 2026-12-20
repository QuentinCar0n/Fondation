#if os(iOS)
import Foundation
import HealthKit

/// Reads Apple Health on the iPhone (read only) and turns it into one summary per day and
/// category, the only thing sent to the user's Mac. Raw samples never leave the phone, and no
/// value is ever logged.
@MainActor
public final class HealthCollector {
    public static let shared = HealthCollector()
    private let store = HKHealthStore()

    public init() {}

    public static var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable() && AppEntitlements.has("com.apple.developer.healthkit")
    }

    /// What HealthKit reads for each category.
    static func objectTypes(_ m: HealthMetric) -> [HKObjectType] {
        switch m {
        case .steps: [HKQuantityType(.stepCount)]
        case .activeEnergy: [HKQuantityType(.activeEnergyBurned)]
        case .exerciseMinutes: [HKQuantityType(.appleExerciseTime)]
        case .restingHeartRate: [HKQuantityType(.restingHeartRate)]
        case .hrv: [HKQuantityType(.heartRateVariabilitySDNN)]
        case .walkingHeartRate: [HKQuantityType(.walkingHeartRateAverage)]
        case .heartRate: [HKQuantityType(.heartRate)]
        case .sleep: [HKCategoryType(.sleepAnalysis)]
        case .weight: [HKQuantityType(.bodyMass)]
        case .bodyFat: [HKQuantityType(.bodyFatPercentage)]
        case .leanBodyMass: [HKQuantityType(.leanBodyMass)]
        case .waist: [HKQuantityType(.waistCircumference)]
        case .mindfulMinutes: [HKCategoryType(.mindfulSession)]
        case .workouts: [HKObjectType.workoutType()]
        }
    }

    /// The system permission sheet, one row per type, read only (nothing is ever written).
    public func requestAccess(_ metrics: [HealthMetric] = HealthMetric.allCases) async throws {
        let read = Set(metrics.flatMap(Self.objectTypes))
        try await store.requestAuthorization(toShare: [], read: read)
    }

    /// Daily summaries for the last `days` days (today included). A category the user did not
    /// allow in iOS reads as empty, which HealthKit does not distinguish from "no data".
    public func collect(days: Int = 400, metrics: [HealthMetric] = HealthMetric.allCases,
                        now: Date = Date()) async -> [HealthMetric: [HealthDaySummary]] {
        let cal = HealthMath.calendar()
        let end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)) ?? now
        let start = cal.date(byAdding: .day, value: -days, to: end) ?? now
        var out: [HealthMetric: [HealthDaySummary]] = [:]
        for m in metrics {
            let rows: [HealthDaySummary]
            switch m {
            case .steps: rows = await totals(.stepCount, .count(), start, end, cal)
            case .activeEnergy: rows = await totals(.activeEnergyBurned, .kilocalorie(), start, end, cal)
            case .exerciseMinutes: rows = await totals(.appleExerciseTime, .minute(), start, end, cal)
            case .restingHeartRate: rows = await measures(.restingHeartRate, .bpm, start, end, cal)
            case .hrv: rows = await measures(.heartRateVariabilitySDNN, .secondUnit(with: .milli), start, end, cal)
            case .walkingHeartRate: rows = await measures(.walkingHeartRateAverage, .bpm, start, end, cal)
            case .heartRate: rows = await measures(.heartRate, .bpm, start, end, cal)
            case .weight: rows = await measures(.bodyMass, .gramUnit(with: .kilo), start, end, cal)
            case .bodyFat: rows = await measures(.bodyFatPercentage, .percent(), start, end, cal, scale: 100)
            case .leanBodyMass: rows = await measures(.leanBodyMass, .gramUnit(with: .kilo), start, end, cal)
            case .waist: rows = await measures(.waistCircumference, .meterUnit(with: .centi), start, end, cal)
            case .sleep: rows = await sleep(start, end, cal)
            case .mindfulMinutes: rows = await mindful(start, end, cal)
            case .workouts: rows = await workouts(start, end, cal)
            }
            if !rows.isEmpty { out[m] = rows }
        }
        return out
    }

    // MARK: Queries

    private func interval(_ start: Date, _ end: Date) -> NSPredicate {
        HKQuery.predicateForSamples(withStart: start, end: end, options: [])
    }

    /// Daily sums (steps, energy, exercise), merged across sources by HealthKit.
    private func totals(_ id: HKQuantityTypeIdentifier, _ unit: HKUnit, _ start: Date, _ end: Date,
                        _ cal: Calendar) async -> [HealthDaySummary] {
        let type = HKQuantityType(id)
        let q = HKStatisticsCollectionQueryDescriptor(
            predicate: HKSamplePredicate.quantitySample(type: type, predicate: interval(start, end)),
            options: .cumulativeSum, anchorDate: cal.startOfDay(for: start), intervalComponents: DateComponents(day: 1))
        guard let coll = try? await q.result(for: store) else { return [] }
        var rows: [HealthDaySummary] = []
        coll.enumerateStatistics(from: start, to: end) { s, _ in
            guard let v = s.sumQuantity()?.doubleValue(for: unit), v > 0 else { return }
            rows.append(HealthDaySummary(date: HealthMath.dayKey(s.startDate, calendar: cal), value: Self.round(v)))
        }
        return rows
    }

    /// Daily average, lowest and highest (heart rate, weight, body measurements).
    private func measures(_ id: HKQuantityTypeIdentifier, _ unit: HKUnit, _ start: Date, _ end: Date,
                          _ cal: Calendar, scale: Double = 1) async -> [HealthDaySummary] {
        let type = HKQuantityType(id)
        let q = HKStatisticsCollectionQueryDescriptor(
            predicate: HKSamplePredicate.quantitySample(type: type, predicate: interval(start, end)),
            options: [.discreteAverage, .discreteMin, .discreteMax], anchorDate: cal.startOfDay(for: start),
            intervalComponents: DateComponents(day: 1))
        guard let coll = try? await q.result(for: store) else { return [] }
        var rows: [HealthDaySummary] = []
        coll.enumerateStatistics(from: start, to: end) { s, _ in
            guard let avg = s.averageQuantity()?.doubleValue(for: unit) else { return }
            let lo = s.minimumQuantity()?.doubleValue(for: unit)
            let hi = s.maximumQuantity()?.doubleValue(for: unit)
            rows.append(HealthDaySummary(date: HealthMath.dayKey(s.startDate, calendar: cal), value: Self.round(avg * scale),
                                         min: lo.map { Self.round($0 * scale) }, max: hi.map { Self.round($0 * scale) }))
        }
        return rows
    }

    private func categorySamples(_ id: HKCategoryTypeIdentifier, _ start: Date, _ end: Date) async -> [HKCategorySample] {
        let q = HKSampleQueryDescriptor(predicates: [.categorySample(type: HKCategoryType(id), predicate: interval(start, end))],
                                        sortDescriptors: [SortDescriptor(\.startDate)])
        return (try? await q.result(for: store)) ?? []
    }

    /// Nights (minutes asleep, by stage), one source per night (see `HealthSleepMath`).
    private func sleep(_ start: Date, _ end: Date, _ cal: Calendar) async -> [HealthDaySummary] {
        let segments: [HealthSleepSegment] = await categorySamples(.sleepAnalysis, start, end).compactMap { s in
            let stage: HealthSleepSegment.Stage
            switch HKCategoryValueSleepAnalysis(rawValue: s.value) {
            case .asleepDeep: stage = .deep
            case .asleepCore: stage = .core
            case .asleepREM: stage = .rem
            case .awake: stage = .awake
            case .asleepUnspecified: stage = .asleep
            case .inBed: stage = .inBed
            default: return nil
            }
            return HealthSleepSegment(start: s.startDate, end: s.endDate, stage: stage, source: s.sourceRevision.source.bundleIdentifier)
        }
        return HealthSleepMath.nights(segments, calendar: cal)
    }

    /// Minutes of mindful sessions per day.
    private func mindful(_ start: Date, _ end: Date, _ cal: Calendar) async -> [HealthDaySummary] {
        var byDay: [String: (Double, Int)] = [:]
        for s in await categorySamples(.mindfulSession, start, end) {
            let k = HealthMath.dayKey(s.startDate, calendar: cal)
            byDay[k, default: (0, 0)].0 += s.endDate.timeIntervalSince(s.startDate) / 60
            byDay[k, default: (0, 0)].1 += 1
        }
        return byDay.keys.sorted().map { HealthDaySummary(date: $0, value: Self.round(byDay[$0]!.0), count: byDay[$0]!.1) }
    }

    /// Workout minutes per day, with the minutes per activity in `parts` and the count.
    private func workouts(_ start: Date, _ end: Date, _ cal: Calendar) async -> [HealthDaySummary] {
        let q = HKSampleQueryDescriptor(predicates: [.workout(interval(start, end))], sortDescriptors: [SortDescriptor(\.startDate)])
        let all = (try? await q.result(for: store)) ?? []
        var byDay: [String: (Double, Int, [String: Double])] = [:]
        for w in all {
            let k = HealthMath.dayKey(w.startDate, calendar: cal)
            let minutes = w.duration / 60
            var e = byDay[k] ?? (0, 0, [:])
            e.0 += minutes
            e.1 += 1
            e.2[Self.activityName(w.workoutActivityType), default: 0] += minutes
            byDay[k] = e
        }
        return byDay.keys.sorted().map { k in
            let e = byDay[k]!
            return HealthDaySummary(date: k, value: Self.round(e.0), count: e.1, parts: e.2.mapValues(Self.round))
        }
    }

    static func activityName(_ t: HKWorkoutActivityType) -> String {
        switch t {
        case .running: "running"
        case .walking: "walking"
        case .cycling: "cycling"
        case .swimming: "swimming"
        case .hiking: "hiking"
        case .yoga: "yoga"
        case .traditionalStrengthTraining, .functionalStrengthTraining: "strength"
        case .highIntensityIntervalTraining: "hiit"
        case .rowing: "rowing"
        default: "other"
        }
    }

    private static func round(_ v: Double) -> Double { (v * 10).rounded() / 10 }
}

private extension HKUnit {
    static var bpm: HKUnit { .count().unitDivided(by: .minute()) }
}

extension HealthModel {
    /// The iPhone's sync: asks HealthKit once for every category, then sends the daily
    /// summaries of the last 13 months (the first time) or the last 14 days to the Mac.
    public func attachPhoneCollector(device: String) {
        phoneSync = { [weak self] in
            guard let self else { return }
            guard HealthCollector.isAvailable else {
                self.error = "Apple Health is not available in this build of Fondation."
                return
            }
            do {
                try await HealthCollector.shared.requestAccess()
                let firstSync = self.snapshot.lastSyncMs == 0
                let days = await HealthCollector.shared.collect(days: firstSync ? 400 : 14)
                // The page shows this iPhone's own data at once, Mac or not (owner review 2026-12-20).
                if firstSync || self.macUnreachable || self.client == nil {
                    self.applyLocal(firstSync ? days : await HealthCollector.shared.collect(days: 400))
                }
                guard let client = self.client else { self.macUnreachable = true; return }
                do {
                    try await client.sync(device: device, days: days)
                    self.macUnreachable = false
                } catch {
                    // The Mac is away: the summaries wait on this iPhone for the next sync.
                    self.macUnreachable = true
                }
                self.error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
#endif
