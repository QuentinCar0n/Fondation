import Foundation

public enum Format {
    /// Base 1024. Values under 1024 print as an integer with "B".
    public static func bytes(_ value: UInt64, locale: Locale = .current) -> String {
        if value < 1024 { return "\(value) B" }
        let units = ["KB", "MB", "GB", "TB"]
        let (scaled, index) = scale(Double(value) / 1024, base: 1024, units: units.count, decimalsBelow: 10)
        return "\(number(scaled, decimalsBelow: 10, locale: locale)) \(units[index])"
    }

    /// Base 1000, never below KB/s or Kb/s.
    public static func rate(_ bytesPerSec: Double, unit: RateUnit, locale: Locale = .current) -> String {
        let units = unit == .bytes ? ["KB/s", "MB/s", "GB/s"] : ["Kb/s", "Mb/s", "Gb/s"]
        let raw = bytesPerSec.isFinite ? max(0, bytesPerSec) : 0
        let start = (unit == .bytes ? raw : raw * 8) / 1000
        if start == 0 { return "0 \(units[0])" }
        let (scaled, index) = scale(start, base: 1000, units: units.count, decimalsBelow: 100)
        // One decimal below 100 so a bit rate such as 12.3 Kb/s keeps its precision.
        return "\(number(scaled, decimalsBelow: 100, locale: locale)) \(units[index])"
    }

    public static func percent(_ fraction: Double) -> String {
        let clamped = fraction.isNaN ? 0 : min(1, max(0, fraction))
        return "\(Int((clamped * 100).rounded()))%"
    }

    /// One decimal: "12.4%". From 99.95 % it prints "100%" (no "100.0%", wider than the slot).
    public static func percentTenths(_ fraction: Double) -> String {
        let clamped = fraction.isNaN ? 0 : min(1, max(0, fraction))
        let tenths = (clamped * 1000).rounded() / 10
        if tenths >= 100 { return "100%" }
        return String(format: "%.1f%%", tenths)
    }

    /// One decimal, for the dropdown and the precise menu bar: "61.3°".
    public static func temperatureTenths(_ c: Double, unit: TempUnit) -> String {
        let v = unit == .celsius ? c : c * 9 / 5 + 32
        guard v.isFinite, abs(v) < 1e6 else { return "--°" }
        return String(format: "%.1f°", v)
    }

    public static func temperature(_ c: Double, unit: TempUnit) -> String {
        let v = unit == .celsius ? c : c * 9 / 5 + 32
        guard v.isFinite, abs(v) < 1e6 else { return "--°" }
        return "\(Int(v.rounded()))°"
    }

    /// A clock: "338 MHz" under 1 GHz, else GHz with `decimals` digits ("3.85 GHz", "1.2 GHz"); "--" when not finite.
    public static func clock(_ mhz: Double, decimals: Int = 2) -> String {
        guard mhz.isFinite, mhz >= 0 else { return "--" }
        if mhz.rounded() < 1000 { return "\(Int(mhz.rounded())) MHz" }
        return String(format: "%.\(max(0, decimals))f GHz", mhz / 1000)
    }

    /// An operation rate: whole under 1,000 ("340"), then k and M with one decimal under 10 ("1.2k", "12k", "3.4M").
    public static func ops(_ perSecond: Double) -> String {
        let v = perSecond.isFinite ? max(0, perSecond) : 0
        if v.rounded() < 1000 { return "\(Int(v.rounded()))" }
        var scaled = v / 1000, unit = "k"
        func shown(_ x: Double) -> Double { (x * 10).rounded() / 10 < 10 ? (x * 10).rounded() / 10 : x.rounded() }
        if shown(scaled) >= 1000 {
            scaled /= 1000
            unit = "M"
        }
        let s = shown(scaled)
        return s < 10 ? String(format: "%.1f%@", s, unit) : "\(Int(s))\(unit)"
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let total = wholeSeconds(seconds)
        let (d, h, m) = (total / 86_400, total % 86_400 / 3600, total % 3600 / 60)
        var parts: [String] = []
        if d > 0 { parts.append("\(d)d") }
        if d > 0 || h > 0 { parts.append("\(h)h") }
        if d > 0 || h > 0 || m > 0 { parts.append("\(m)m") }
        return parts.isEmpty ? "0m" : parts.joined(separator: " ")
    }

    /// "1 day, 7 hours", "3 hours, 5 minutes", "12 minutes": the two largest units, zero parts dropped.
    public static func uptime(_ seconds: TimeInterval) -> String {
        let total = wholeSeconds(seconds)
        let (d, h, m) = (total / 86_400, total % 86_400 / 3600, total % 3600 / 60)
        func unit(_ n: Int, _ name: String) -> String { "\(n) \(name)\(n == 1 ? "" : "s")" }
        if d > 0 { return h > 0 ? "\(unit(d, "day")), \(unit(h, "hour"))" : unit(d, "day") }
        if h > 0 { return m > 0 ? "\(unit(h, "hour")), \(unit(m, "minute"))" : unit(h, "hour") }
        return unit(m, "minute")
    }

    /// Non-finite or absurd (over about 30,000 years) counts as 0, so `Int` never traps.
    private static func wholeSeconds(_ s: TimeInterval) -> Int {
        guard s.isFinite, s > 0, s < 1e12 else { return 0 }
        return Int(s)
    }

    /// Picks the unit after rounding to the precision the number is shown with, so 999.6 KB/s
    /// becomes "1.0 MB/s" rather than "1000 KB/s" (wider than the reserved width).
    private static func scale(_ start: Double, base: Double, units: Int, decimalsBelow limit: Double) -> (Double, Int) {
        var scaled = start, index = 0
        func shown(_ v: Double) -> Double {
            let tenths = (v * 10).rounded() / 10
            return tenths < limit ? tenths : v.rounded()
        }
        while shown(scaled) >= base, index < units - 1 {
            scaled /= base
            index += 1
        }
        return (scaled, index)
    }

    private static func number(_ v: Double, decimalsBelow limit: Double, locale: Locale) -> String {
        // Decided on the rounded value: 99.96 shows as "100", not "100.0".
        let digits = (v * 10).rounded() / 10 < limit ? 1 : 0
        return v.formatted(.number.precision(.fractionLength(digits)).locale(locale).grouping(.never))
    }
}
