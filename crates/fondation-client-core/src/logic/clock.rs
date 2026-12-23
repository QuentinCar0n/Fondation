//! The clock of the user, passed in: the time, the zone and how hours are written.

use super::dates::civil_from_days;

const DAY_S: i64 = 86_400;

/// Now, for a rule that names a time of the day.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct LocalClock {
    pub now_ms: i64,
    /// Offset of the zone of the user from UTC, now. The night a clock changes, a time after the
    /// change is one hour off.
    pub utc_offset_min: i32,
    /// "23:00", else "11:00 PM".
    pub hour24: bool,
}

impl LocalClock {
    fn local_s(self, ms: i64) -> i64 {
        ms.div_euclid(1000) + i64::from(self.utc_offset_min) * 60
    }

    /// Days from 1970-01-01 of the local date of an instant.
    pub(crate) fn day(self, ms: i64) -> i64 {
        self.local_s(ms).div_euclid(DAY_S)
    }

    pub(crate) fn today(self) -> i64 {
        self.day(self.now_ms)
    }

    /// Start of a local day.
    pub(crate) fn start_ms(self, day: i64) -> i64 {
        (day * DAY_S - i64::from(self.utc_offset_min) * 60) * 1000
    }

    /// 0 to 23.
    pub(crate) fn hour(self, ms: i64) -> usize {
        (self.local_s(ms).rem_euclid(DAY_S) / 3600) as usize
    }

    /// "23:05" or "11:05 PM".
    pub(crate) fn time(self, ms: i64) -> String {
        let s = self.local_s(ms).rem_euclid(DAY_S);
        self.written(s / 3600, s % 3600 / 60)
    }

    /// "10:00" or "10:00 AM".
    pub(crate) fn hour_text(self, hour: usize) -> String {
        self.written(hour as i64, 0)
    }

    fn written(self, h: i64, m: i64) -> String {
        if self.hour24 {
            return format!("{h:02}:{m:02}");
        }
        let half = if h < 12 { "AM" } else { "PM" };
        format!("{}:{m:02} {half}", (h + 11) % 12 + 1)
    }

    /// "Dec 18".
    pub(crate) fn month_day(self, ms: i64) -> String {
        let (_, month, day) = civil_from_days(self.day(ms));
        format!("{} {day}", MONTHS[(month - 1) as usize])
    }

    /// "Dec 18, 2026".
    pub(crate) fn date(self, ms: i64) -> String {
        let (year, ..) = civil_from_days(self.day(ms));
        format!("{}, {year}", self.month_day(ms))
    }

    /// "Mon".
    pub(crate) fn weekday(self, ms: i64) -> &'static str {
        // 1970-01-01 was a Thursday.
        WEEKDAYS[(self.day(ms) + 4).rem_euclid(7) as usize]
    }

    /// Whole minutes from now, rounded up.
    pub(crate) fn minutes_until(self, ms: i64) -> i64 {
        -(self.now_ms - ms).div_euclid(60_000)
    }
}

const MONTHS: [&str; 12] = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];
const WEEKDAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];

/// A UTC clock at a date, for the tests of the areas.
#[cfg(test)]
pub(crate) fn utc(year: i64, month: i64, day: i64, hour: i64, minute: i64) -> LocalClock {
    LocalClock {
        now_ms: (super::dates::days_from_civil(year, month, day) * DAY_S
            + hour * 3600
            + minute * 60)
            * 1000,
        utc_offset_min: 0,
        hour24: true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn times_follow_the_zone_and_the_style() {
        let c = utc(2026, 12, 23, 23, 5);
        assert_eq!((c.time(c.now_ms).as_str(), c.hour(c.now_ms)), ("23:05", 23));
        assert_eq!(
            (c.weekday(c.now_ms), c.date(c.now_ms).as_str()),
            ("Wed", "Dec 23, 2026")
        );
        let paris = LocalClock {
            utc_offset_min: 60,
            hour24: false,
            ..c
        };
        assert_eq!(paris.time(c.now_ms), "12:05 AM");
        assert_eq!(paris.month_day(c.now_ms), "Dec 24");
        assert_eq!(paris.today(), c.today() + 1);
        assert_eq!(paris.start_ms(paris.today()), c.now_ms - 5 * 60_000);
        assert_eq!(
            (paris.hour_text(0), paris.hour_text(12)),
            ("12:00 AM".into(), "12:00 PM".into())
        );
        assert_eq!(c.minutes_until(c.now_ms + 1), 1);
        assert_eq!(c.minutes_until(c.now_ms), 0);
        assert_eq!(c.minutes_until(c.now_ms - 59_999), 0);
        assert_eq!(c.minutes_until(c.now_ms + 60_001), 2);
    }
}
