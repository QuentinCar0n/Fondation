//! `MetricTile.swift` and `HighlightCard.swift`: deltas, value texts, comparison bars.

/// Number texts of the locale of the user, read from the platform.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartNumberLocale {
    pub decimal_separator: String,
    pub grouping_separator: String,
    pub minus_sign: String,
    /// Digits before the first separator needed to group at all: 1 in English, 2 in Spanish or
    /// Polish ("8412" but "12 412").
    pub minimum_grouping_digits: u8,
    /// Size of the groups after the first: 3, or 2 in Indian locales.
    pub secondary_group: u8,
}

/// One run of a formatted value: "7" "h", "32" "min".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChartValuePart {
    pub number: String,
    pub unit: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChartDeltaDirection {
    Up,
    Down,
    Flat,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChartDeltaTone {
    Better,
    Worse,
    Neutral,
}

/// A value against its usual level, ready to draw.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartDelta {
    pub difference: f64,
    /// None when the usual level is zero.
    pub percent: Option<f64>,
    pub direction: ChartDeltaDirection,
    pub tone: ChartDeltaTone,
    /// "+12%", "-4.9%", "0%", or empty without a percent.
    pub percent_text: String,
    /// What the label shows: `percent_text`, or "Same as" when flat.
    pub title: String,
    /// The words after the title: the label given, without its "vs " when flat ("usual" when flat
    /// and no label).
    pub subtitle: Option<String>,
    /// SF Symbol name of the arrow.
    pub symbol: String,
    /// The sentence for a screen reader.
    pub spoken: String,
}

/// Smallest change of a `Double` at 1 (`Double.ulpOfOne`).
pub(crate) const ULP: f64 = f64::EPSILON;

/// `DataDelta` and the texts of `DataDeltaLabel`. `higher_is_better` is none when neither way is
/// good. The default `flat_band` is 0.01.
#[uniffi::export]
pub fn chart_delta(
    current: f64,
    usual: f64,
    higher_is_better: Option<bool>,
    flat_band: f64,
    label: Option<String>,
) -> ChartDelta {
    let difference = current - usual;
    let percent = (usual.abs() > ULP).then(|| difference / usual.abs() * 100.0);
    let direction = if difference.abs() / usual.abs().max(ULP) < flat_band {
        ChartDeltaDirection::Flat
    } else if difference > 0.0 {
        ChartDeltaDirection::Up
    } else {
        ChartDeltaDirection::Down
    };
    let flat = direction == ChartDeltaDirection::Flat;
    let tone = match higher_is_better {
        Some(up_is_good) if !flat => {
            if (direction == ChartDeltaDirection::Up) == up_is_good {
                ChartDeltaTone::Better
            } else {
                ChartDeltaTone::Worse
            }
        }
        _ => ChartDeltaTone::Neutral,
    };
    let percent_text = match percent {
        None => String::new(),
        Some(_) if flat => "0%".to_string(),
        Some(p) => {
            let r = if p.abs() >= 10.0 {
                format!("{:.0}", p.abs())
            } else {
                format!("{:.1}", p.abs()).replace(".0", "")
            };
            format!("{}{r}%", if p > 0.0 { "+" } else { "-" })
        }
    };
    let against = match &label {
        Some(l) => l.replace("vs ", ""),
        None => "usual".to_string(),
    };
    let spoken = match percent {
        None => String::new(),
        Some(p) => {
            let n = p.abs().round() as i64;
            match direction {
                ChartDeltaDirection::Flat => format!("about the same as {against}"),
                ChartDeltaDirection::Up => format!("{n} percent higher than {against}"),
                ChartDeltaDirection::Down => format!("{n} percent lower than {against}"),
            }
        }
    };
    ChartDelta {
        difference,
        percent,
        direction,
        tone,
        title: if flat {
            "Same as".to_string()
        } else {
            percent_text.clone()
        },
        subtitle: if flat { Some(against) } else { label },
        percent_text,
        symbol: match direction {
            ChartDeltaDirection::Up => "arrow.up.right",
            ChartDeltaDirection::Down => "arrow.down.right",
            ChartDeltaDirection::Flat => "arrow.right",
        }
        .to_string(),
        spoken,
    }
}

/// `v` with a fixed count of decimals, as `NumberFormatter`: the shortest decimal text of the
/// number is rounded, a tie to the even digit. `format!` rounds the binary value, which gives 70.3
/// for 70.35.
pub(crate) fn rounded(v: f64, decimals: usize) -> String {
    let text = v.abs().to_string();
    let (whole, fraction) = text.split_once('.').unwrap_or((&text, ""));
    if !v.is_finite() || fraction.len() <= decimals {
        return format!("{v:.decimals$}");
    }
    let (kept, rest) = fraction.split_at(decimals);
    let mut digits: Vec<u8> = whole.bytes().chain(kept.bytes()).collect();
    let odd = digits.last().is_some_and(|d| d % 2 == 1);
    let up = match rest.as_bytes() {
        [b'5', tail @ ..] if tail.iter().all(|d| *d == b'0') => odd,
        [first, ..] => *first >= b'5',
        [] => false,
    };
    if up {
        let nines = digits.iter().rev().take_while(|d| **d == b'9').count();
        let at = digits.len() - nines;
        digits[at..].fill(b'0');
        match at.checked_sub(1) {
            Some(i) => digits[i] += 1,
            None => digits.insert(0, b'1'),
        }
    }
    let mut out: String = digits.into_iter().map(char::from).collect();
    if decimals > 0 {
        out.insert(out.len() - decimals, '.');
    }
    if v.is_sign_negative() {
        out.insert(0, '-');
    }
    out
}

/// A number with a fixed count of decimals in the given locale ("8,412", "81.4").
pub(crate) fn format_number(value: f64, digits: u8, locale: &ChartNumberLocale) -> String {
    if !value.is_finite() {
        return if value.is_nan() { "NaN" } else { "∞" }.to_string();
    }
    let text = rounded(value.abs(), usize::from(digits));
    let (whole, fraction) = text.split_once('.').unwrap_or((&text, ""));
    let negative = value.is_sign_negative() && text.bytes().any(|b| (b'1'..=b'9').contains(&b));
    let mut out = String::new();
    if negative {
        out.push_str(&locale.minus_sign);
    }
    let second = usize::from(locale.secondary_group.max(1));
    let grouped = whole.len() >= 3 + usize::from(locale.minimum_grouping_digits.max(1));
    for (i, digit) in whole.chars().enumerate() {
        let left = whole.len() - i;
        if grouped && i > 0 && (left == 3 || left > 3 && (left - 3).is_multiple_of(second)) {
            out.push_str(&locale.grouping_separator);
        }
        out.push(digit);
    }
    if !fraction.is_empty() {
        out.push_str(&locale.decimal_separator);
        out.push_str(fraction);
    }
    out
}

/// `DataValueFormat.integer` (0 digits) and `.decimal`: one part.
#[uniffi::export]
pub fn chart_value_parts(
    value: f64,
    digits: u8,
    unit: Option<String>,
    locale: ChartNumberLocale,
) -> Vec<ChartValuePart> {
    vec![ChartValuePart {
        number: format_number(value, digits, &locale),
        unit,
    }]
}

/// `DataValueFormat.minutes`: "7 h 32 min", or "45 min" under an hour.
#[uniffi::export]
pub fn chart_minutes_parts(minutes: f64) -> Vec<ChartValuePart> {
    let part = |n: i64, unit: &str| ChartValuePart {
        number: n.to_string(),
        unit: Some(unit.to_string()),
    };
    let m = minutes.round() as i64;
    if m >= 60 {
        vec![part(m / 60, "h"), part(m % 60, "min")]
    } else {
        vec![part(m, "min")]
    }
}

/// `DataValueFormat.spoken`: the parts as plain text.
#[uniffi::export]
pub fn chart_spoken_value(parts: Vec<ChartValuePart>) -> String {
    let words: Vec<String> = parts
        .into_iter()
        .map(|p| match p.unit {
            Some(unit) => format!("{} {unit}", p.number),
            None => p.number,
        })
        .collect();
    words.join(" ")
}

/// Widths of the two bars of a `HighlightComparison`, as fractions of the longer one.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartComparisonFractions {
    pub current: f64,
    pub usual: f64,
}

#[uniffi::export]
pub fn chart_comparison_fractions(current: f64, usual: f64) -> ChartComparisonFractions {
    let longest = current.max(usual);
    let fraction = |v: f64| {
        if longest > 0.0 {
            v.max(0.0) / longest
        } else {
            0.0
        }
    };
    ChartComparisonFractions {
        current: fraction(current),
        usual: fraction(usual),
    }
}

#[cfg(test)]
mod tests {
    use super::rounded;

    /// As `NumberFormatter`: the decimal text is rounded, a tie to the even digit.
    #[test]
    fn a_tie_of_the_text_goes_to_the_even_digit() {
        for (v, decimals, text) in [
            (70.35, 1, "70.4"),
            (70.25, 1, "70.2"),
            (0.5, 0, "0"),
            (1.5, 0, "2"),
            (9.96, 1, "10.0"),
            (99.95, 1, "100.0"),
            (0.05, 1, "0.0"),
            (0.151, 1, "0.2"),
            (12.0, 2, "12.00"),
            (-2.345, 2, "-2.34"),
            (1e21, 1, "1000000000000000000000.0"),
        ] {
            assert_eq!(rounded(v, decimals), text, "{v}");
        }
    }
}
