import Foundation

/// One way to say how long something has run, on the Mac and on iOS. Plain ASCII digits with no
/// grouping separator: a localized Int interpolation turned 48 hours into "2,904m".
public enum ElapsedFormat {
    /// Live timer that ticks every second: "42s", "4m 24s", "3h 5m", "2d 4h".
    public static func timer(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        if s < 86_400 { return "\(s / 3600)h \((s % 3600) / 60)m" }
        return "\(s / 86_400)d \((s % 86_400) / 3600)h"
    }

    /// Coarse label for a row or a card that refreshes now and then: "42s", "12m", "3h 5m", "2d".
    public static func short(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86_400 {
            let m = (s % 3600) / 60
            return m == 0 ? "\(s / 3600)h" : "\(s / 3600)h \(m)m"
        }
        return "\(s / 86_400)d"
    }

    /// How long one command took, on its row: "850 ms", "100.4s". The Mac and the iPhone both read this.
    public static func exact(ms: UInt64) -> String {
        ms < 1000 ? "\(ms) ms" : String(format: "%.1fs", Double(ms) / 1000)
    }

    /// `short` between two instants in milliseconds since 1970.
    public static func short(fromMs start: Int64, to now: Date) -> String {
        short(Int((now.timeIntervalSince1970 * 1000 - Double(start)) / 1000))
    }
}
