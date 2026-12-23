import Darwin

public enum Clock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Monotonic nanoseconds that keep counting while the Mac sleeps.
    public static func nowNanos() -> UInt64 {
        let ticks = mach_continuous_time()
        let (numer, denom) = (UInt64(timebase.numer), UInt64(timebase.denom))
        let (whole, rem) = (ticks / denom, ticks % denom)
        return whole * numer + rem * numer / denom
    }
}
