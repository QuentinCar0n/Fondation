//! Dates of the wire, without a clock or a time zone.

/// Days from 1970-01-01 of a date of the Gregorian calendar.
pub(crate) fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let year_of_era = y.rem_euclid(400);
    let day_of_year = (153 * ((month + 9) % 12) + 2) / 5 + day - 1;
    era * 146_097 + year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year - 719_468
}

/// `(year, month, day)` of a number of days from 1970-01-01.
pub(crate) fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    (year, month, doy - (153 * mp + 2) / 5 + 1)
}

/// `2026-12-23` as days from 1970-01-01; none for a date that does not exist.
pub(crate) fn parse_day(s: &str) -> Option<i64> {
    let mut parts = s.split('-');
    let mut number = |len: usize| -> Option<i64> {
        let p = parts.next().filter(|p| p.len() == len)?;
        p.bytes()
            .all(|b| b.is_ascii_digit())
            .then(|| p.parse().ok())?
    };
    let (y, m, d) = (number(4)?, number(2)?, number(2)?);
    let days = days_from_civil(y, m, d);
    (parts.next().is_none() && civil_from_days(days) == (y, m, d)).then_some(days)
}

/// ISO 8601 with a zone (`2026-12-23T10:00:00.123Z`, `...+02:00`) as Unix milliseconds.
pub(crate) fn iso_ms(s: &str) -> Option<i64> {
    let (day, time) = s.split_once(['T', 't', ' '])?;
    let days = parse_day(day)?;
    let zone_at = time.find(['Z', 'z', '+', '-'])?;
    let (clock, zone) = time.split_at(zone_at);
    let two = |s: &str, max: i64| -> Option<i64> {
        (s.len() == 2 && s.bytes().all(|b| b.is_ascii_digit()))
            .then(|| s.parse().ok())?
            .filter(|n| *n <= max)
    };
    let offset_min = match zone.as_bytes()[0] {
        b'Z' | b'z' => (zone.len() == 1).then_some(0)?,
        sign => {
            let digits = zone[1..].replace(':', "");
            let minutes = two(digits.get(..2)?, 23)? * 60 + two(digits.get(2..)?, 59)?;
            if sign == b'-' { -minutes } else { minutes }
        }
    };
    let (clock, fraction) = clock.split_once('.').unwrap_or((clock, ""));
    if !fraction.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let ms: i64 = format!("{fraction:0<3}")[..3].parse().ok()?;
    let mut parts = clock.split(':');
    let (h, m, s) = (
        two(parts.next()?, 23)?,
        two(parts.next()?, 59)?,
        two(parts.next()?, 60)?,
    );
    parts
        .next()
        .is_none()
        .then_some((days * 86_400 + h * 3_600 + (m - offset_min) * 60 + s) * 1_000 + ms)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dates_go_both_ways() {
        for (days, date) in [
            (0, (1970, 1, 1)),
            (-1, (1969, 12, 31)),
            (20_445, (2025, 12, 23)),
        ] {
            assert_eq!(civil_from_days(days), date);
            assert_eq!(days_from_civil(date.0, date.1, date.2), days);
        }
        assert_eq!(parse_day("2024-02-29"), Some(days_from_civil(2024, 2, 29)));
        for bad in ["2023-02-29", "2026-13-01", "2026-1-01", "2026-01-01-", "x"] {
            assert_eq!(parse_day(bad), None, "{bad}");
        }
    }

    #[test]
    fn iso_dates_have_a_zone() {
        assert_eq!(iso_ms("1970-01-01T00:00:01Z"), Some(1_000));
        assert_eq!(iso_ms("1970-01-01T00:00:01.123456Z"), Some(1_123));
        assert_eq!(iso_ms("1970-01-01T02:00:00.5+02:00"), Some(500));
        assert_eq!(iso_ms("1969-12-31T19:00:00-0500"), Some(0));
        for bad in [
            "1970-01-01T00:00:01",
            "1970-01-01",
            "1970-01-01T25:00:00Z",
            "",
        ] {
            assert_eq!(iso_ms(bad), None, "{bad}");
        }
    }
}
