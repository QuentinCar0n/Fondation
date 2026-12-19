import Foundation

/// "Time format" (Mac Settings > General > Display, key `pref.timeFormat`): the clock timestamps use.
/// "locale" follows the system's 12 or 24-hour preference; "12h" and "24h" force one, in the locale's
/// own order and AM/PM words.
public enum TimestampFormat: String, Sendable, CaseIterable {
    case locale
    case twelveHour = "12h"
    case twentyFourHour = "24h"

    public static let key = "pref.timeFormat"

    public init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .locale }

    /// The choice saved on this device (system default when none, and on iPhone).
    public static var current: TimestampFormat { TimestampFormat(stored: UserDefaults.standard.string(forKey: key)) }

    /// Hour and minute skeleton: `j` is the locale's own clock.
    var hourMinute: String {
        switch self {
        case .locale: return "jmm"
        case .twelveHour: return "hmma"
        case .twentyFourHour: return "HHmm"
        }
    }

    func string(_ date: Date, template: String, locale: Locale, timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = timeZone
        f.setLocalizedDateFormatFromTemplate(template)
        return f.string(from: date)
    }

    /// "3:45 PM" or "15:45".
    public func time(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        string(date, template: hourMinute, locale: locale, timeZone: timeZone)
    }

    /// "Mon 3:45 PM" or "Mon 15:45".
    public func weekdayTime(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        string(date, template: "EEE" + hourMinute, locale: locale, timeZone: timeZone)
    }

    /// "Dec 13, 3:45 PM" or "Dec 13, 15:45".
    public func dayTime(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        string(date, template: "MMMd" + hourMinute, locale: locale, timeZone: timeZone)
    }

    /// Full date with the time, for tooltips.
    public func full(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        string(date, template: "EEEEyMMMMd" + hourMinute.replacingOccurrences(of: "mm", with: "mmss"), locale: locale, timeZone: timeZone)
    }
}
