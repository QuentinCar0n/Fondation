//! Host tuning values read as raw strings, with the parsing of the Mac's
//! `UserDefaults`, so every host reads the same keys the same way.

use std::collections::HashMap;
use std::hash::BuildHasher;

/// Host tuning values by key, as raw strings (the Mac's `UserDefaults`, a
/// config file, the command line). The parsing follows `UserDefaults`:
/// [`Tuning::bool_or`] reads like `bool(forKey:)` ("YES", "NO", "1", "0",
/// "true", "false"), [`Tuning::integer`] like `integer(forKey:)`.
pub trait Tuning {
    /// The raw value of `key`, `None` when unset.
    fn value(&self, key: &str) -> Option<&str>;

    /// Whether `key` is set at all (`object(forKey:) != nil`).
    fn contains(&self, key: &str) -> bool {
        self.value(key).is_some()
    }

    /// `key` read as a Bool, `default` when unset.
    fn bool_or(&self, key: &str, default: bool) -> bool {
        self.value(key).map_or(default, parse_bool)
    }

    /// `key` read as an integer, 0 when unset or not a number.
    fn integer(&self, key: &str) -> i64 {
        self.value(key).map_or(0, parse_integer)
    }
}

impl<S: BuildHasher> Tuning for HashMap<String, String, S> {
    fn value(&self, key: &str) -> Option<&str> {
        self.get(key).map(String::as_str)
    }
}

impl Tuning for [(&str, &str)] {
    /// The last pair with `key` wins (later arguments override earlier ones).
    fn value(&self, key: &str) -> Option<&str> {
        self.iter().rev().find(|(k, _)| *k == key).map(|(_, v)| *v)
    }
}

/// `NSString.boolValue`: leading whitespace skipped, then an optional sign
/// and zeros; true when the next character is `Y`, `y`, `T`, `t` or a digit
/// 1 to 9. Trailing characters are ignored.
pub fn parse_bool(raw: &str) -> bool {
    let mut rest = raw.trim_start();
    if let Some(stripped) = rest.strip_prefix(['+', '-']) {
        rest = stripped;
    }
    let rest = rest.trim_start_matches('0');
    matches!(rest.chars().next(), Some('Y' | 'y' | 'T' | 't' | '1'..='9'))
}

/// `NSString.integerValue`: leading whitespace skipped, an optional sign,
/// then the leading decimal digits (saturating); 0 when there are none.
pub fn parse_integer(raw: &str) -> i64 {
    let rest = raw.trim_start();
    let (negative, digits) = match rest.as_bytes().first() {
        Some(b'-') => (true, &rest[1..]),
        Some(b'+') => (false, &rest[1..]),
        _ => (false, rest),
    };
    let mut value: i64 = 0;
    for b in digits.bytes() {
        if !b.is_ascii_digit() {
            break;
        }
        let d = i64::from(b - b'0');
        value = if negative {
            value.saturating_mul(10).saturating_sub(d)
        } else {
            value.saturating_mul(10).saturating_add(d)
        };
    }
    value
}
