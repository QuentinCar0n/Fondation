import Foundation

/// The detail page's range picker: one day, then the chart ranges.
public enum HealthDetailRange: String, CaseIterable, Identifiable, Sendable {
    case day = "D", week = "W", month = "M", sixMonths = "6M", year = "Y"
    public var id: String { rawValue }

    /// The chart range behind it; the day view reads the week around it.
    public var range: HealthRange {
        switch self {
        case .day, .week: .week
        case .month: .month
        case .sixMonths: .sixMonths
        case .year: .year
        }
    }

    public init(_ r: HealthRange) {
        switch r {
        case .week: self = .week
        case .month: self = .month
        case .sixMonths: self = .sixMonths
        case .year: self = .year
        }
    }

    /// VoiceOver name.
    public var spoken: String {
        switch self {
        case .day: "One day"
        case .week: "One week"
        case .month: "One month"
        case .sixMonths: "Six months"
        case .year: "One year"
        }
    }
}

public extension HealthMetric {
    /// A short, plain explanation for the detail page. Not medical advice.
    var about: String {
        switch self {
        case .steps:
            "Steps counted by your iPhone and Apple Watch, merged so a step is never counted twice. The daily total resets at midnight."
        case .activeEnergy:
            "Energy burned by movement and exercise, above what your body uses at rest. It is an estimate from heart rate and motion."
        case .exerciseMinutes:
            "Minutes of movement at the intensity of a brisk walk or more. A common target is 30 minutes a day."
        case .restingHeartRate:
            "Your heart rate while you are calm and still, usually measured several times a day. It tends to go down as fitness improves and up with stress, illness or poor sleep."
        case .hrv:
            "The variation in time between heartbeats (SDNN). It changes a lot from day to day: the trend over weeks says more than one reading."
        case .walkingHeartRate:
            "Your average heart rate while walking during the day. Lower values over time often follow better fitness."
        case .heartRate:
            "Heart rate readings through the day: the line is the daily average, the band runs from the lowest to the highest reading."
        case .sleep:
            "Time asleep each night, from the source that recorded the most detail. Stages (deep, core, REM, awake) come from Apple Watch."
        case .weight:
            "Weigh-ins from a connected scale or entered by hand. Daily weight moves with water and meals, so watch the weekly trend."
        case .bodyFat:
            "The share of your weight that is fat, from a smart scale or entered by hand. Readings vary with hydration."
        case .leanBodyMass:
            "Your weight minus body fat, from a smart scale or computed from weight and body fat."
        case .waist:
            "Waist circumference entered in Apple Health. Measure at the same place and time of day for a fair comparison."
        case .mindfulMinutes:
            "Minutes of mindfulness sessions logged in Apple Health by mindfulness and breathing apps."
        case .workouts:
            "Minutes of recorded workouts each day, from Apple Watch and fitness apps, with the activity of each session."
        }
    }
}
