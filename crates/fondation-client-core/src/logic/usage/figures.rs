//! How the usage pages write their figures (`ActivityPages.swift`, `UsageExtras.swift`): always in
//! the English of the United States, whatever the device.

use crate::logic::plan::grouped;

/// Three digits and a unit: `522K`, `2.01B`, `40.4B`; below a thousand the number itself.
#[uniffi::export]
pub fn usage_compact(tokens: u64) -> String {
    let n = tokens as f64;
    let (v, unit) = match tokens {
        1_000_000_000.. => (n / 1e9, "B"),
        1_000_000.. => (n / 1e6, "M"),
        1_000.. => (n / 1e3, "K"),
        _ => return tokens.to_string(),
    };
    let decimals = if v >= 100.0 {
        0
    } else if v >= 10.0 {
        1
    } else {
        2
    };
    let mut text = format!("{v:.decimals$}");
    if text.contains('.') {
        text.truncate(text.trim_end_matches('0').trim_end_matches('.').len());
    }
    text + unit
}

/// `$15,668.94`.
#[uniffi::export]
pub fn usage_dollars(amount: f64) -> String {
    let text = format!("{:.2}", amount.abs());
    let (whole, cents) = text.split_once('.').unwrap_or((&text, "00"));
    let zero = text.bytes().all(|b| matches!(b, b'0' | b'.'));
    let sign = if amount < 0.0 && !zero { "-" } else { "" };
    match whole.parse::<i64>() {
        Ok(whole) => format!("{sign}${}.{cents}", grouped(whole)),
        Err(_) => format!("{sign}${text}"),
    }
}

/// A part of a whole, 0 to 1: `<0.1%`, `4.2%`, `37%`.
pub(super) fn percent(part: f64) -> String {
    if part > 0.0 && part < 0.001 {
        "<0.1%".into()
    } else if part >= 0.1 {
        format!("{:.0}%", part * 100.0)
    } else {
        format!("{:.1}%", part * 100.0)
    }
}

/// `ByteCountFormatter`, style of a file: `512 bytes`, `12 KB`, `12.4 MB`, `1.25 GB`.
pub(super) fn file_size(bytes: u64) -> String {
    let n = bytes as f64;
    let (v, decimals, unit) = match bytes {
        0 => return "Zero KB".into(),
        1 => return "1 byte".into(),
        2..1_000 => return format!("{bytes} bytes"),
        1_000..1_000_000 => (n / 1e3, 0, "KB"),
        1_000_000..1_000_000_000 => (n / 1e6, 1, "MB"),
        _ => (n / 1e9, 2, "GB"),
    };
    let mut text = format!("{v:.decimals$}");
    if text.contains('.') {
        text.truncate(text.trim_end_matches('0').trim_end_matches('.').len());
    }
    format!("{text} {unit}")
}

/// `String.capitalized`: the first letter of each word in upper case, the others in lower case.
pub(crate) fn capitalized(s: &str) -> String {
    let mut inside = false;
    s.chars()
        .flat_map(|c| {
            let first = c.is_alphabetic() && !inside;
            inside = c.is_alphabetic() || inside && (c.is_numeric() || c == '\'');
            if first {
                c.to_uppercase().collect::<Vec<_>>()
            } else {
                c.to_lowercase().collect()
            }
        })
        .collect()
}
