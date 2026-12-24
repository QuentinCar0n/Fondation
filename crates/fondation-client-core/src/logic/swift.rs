//! More Swift rules the ported code depends on: lines, folding and JSON casts.
//! Characters and trims are in [`super::swift_text`], named here as this code calls them.

use serde_json::{Map, Value};

pub(crate) use super::swift_text::{
    count, is_newline, is_number, prefix, trim as trim_spaces, trim_lines as trim, utf16_len,
};

/// `contains("\n")`: whether the text has the character "\n" on its own ("\r\n" is another one).
pub(crate) fn has_line_feed(s: &str) -> bool {
    let bytes = s.as_bytes();
    bytes
        .iter()
        .enumerate()
        .any(|(i, b)| *b == b'\n' && (i == 0 || bytes[i - 1] != b'\r'))
}

/// The one way to cut a text at its line feeds, empty parts kept: `components(separatedBy: "\n")`.
/// Foundation finds "\n" inside "\r\n" too, and the "\r" stays at the end of the line
/// (`MarkdownIncrementalTests`, the sample with Windows line ends: the whole parse uses
/// `components`, the incremental one cuts at the bytes, and both give the same blocks).
pub(crate) fn split_line_feed(s: &str) -> std::str::Split<'_, char> {
    s.split('\n')
}

/// `split(whereSeparator: \.isNewline)`: non-empty lines, any line break.
pub(crate) fn lines(s: &str) -> impl Iterator<Item = &str> {
    s.split(is_newline).filter(|l| !l.is_empty())
}

/// `Character.isLetter` (its first scalar decides).
pub(crate) fn is_letter(c: char) -> bool {
    c.is_alphabetic()
}

/// `folding(options: [.caseInsensitive, .diacriticInsensitive])`, for searches.
pub(crate) fn fold(s: &str) -> String {
    use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};
    s.nfd()
        .filter(|c| !is_combining_mark(*c))
        .collect::<String>()
        .to_lowercase()
        .nfc()
        .collect()
}

/// The composed form. Swift takes "é" and "e" with an accent for one text, in a comparison, an
/// order or a search; files made on a Mac may have the second in their name.
pub(crate) fn composed(s: &str) -> std::borrow::Cow<'_, str> {
    use unicode_normalization::{UnicodeNormalization, is_nfc};
    if s.is_ascii() || is_nfc(s) {
        s.into()
    } else {
        s.nfc().collect::<String>().into()
    }
}

/// Byte offset of a UTF-16 offset; `None` inside a pair or past the end.
pub(crate) fn utf16_to_byte(s: &str, offset: usize) -> Option<usize> {
    let mut units = 0;
    for (at, c) in s.char_indices() {
        if units == offset {
            return Some(at);
        }
        units += c.len_utf16();
    }
    (units == offset).then_some(s.len())
}

/// `(try? JSONSerialization.jsonObject(with:)) as? [String: Any]`.
pub(crate) fn json_object(raw: &str) -> Option<Map<String, Value>> {
    match serde_json::from_str(raw) {
        Ok(Value::Object(o)) => Some(o),
        _ => None,
    }
}

/// `object[key] as? String`.
pub(crate) fn str_of<'a>(o: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    o.get(key).and_then(Value::as_str)
}

/// `NSNumber as? Bool`: a JSON boolean, or exactly 0 or 1.
pub(crate) fn as_bool(v: &Value) -> Option<bool> {
    match v {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => match n.as_f64() {
            Some(0.0) => Some(false),
            Some(1.0) => Some(true),
            _ => None,
        },
        _ => None,
    }
}

/// `NSNumber as? Int`: a whole number (JSON booleans read as 0 and 1).
pub(crate) fn as_int(v: &Value) -> Option<i64> {
    match v {
        Value::Bool(b) => Some(i64::from(*b)),
        Value::Number(n) => n.as_i64().or_else(|| {
            n.as_f64()
                .filter(|f| f.fract() == 0.0 && f.abs() < 9.0e15)
                .map(|f| f as i64)
        }),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_are_cut_at_every_line_feed() {
        assert!(!has_line_feed("a\r\nb"));
        assert!(has_line_feed("a\r\nb\nc"));
        assert_eq!(
            split_line_feed("a\r\nb\nc\n").collect::<Vec<_>>(),
            ["a\r", "b", "c", ""]
        );
        assert_eq!(
            split_line_feed("a\n\nb").collect::<Vec<_>>(),
            ["a", "", "b"]
        );
        assert_eq!(split_line_feed("").collect::<Vec<_>>(), [""]);
        assert_eq!(
            lines("a\r\n\nb\u{2028}c").collect::<Vec<_>>(),
            ["a", "b", "c"]
        );
    }

    #[test]
    fn folding_drops_case_and_accents() {
        assert_eq!(fold("Éte\u{301} ÇA"), "ete ca");
    }

    #[test]
    fn utf16_offsets_convert() {
        assert_eq!(utf16_to_byte("a😀b", 3), Some(5));
        assert_eq!(utf16_to_byte("a😀b", 2), None);
        assert_eq!(utf16_to_byte("a😀b", 4), Some(6));
        assert_eq!(utf16_to_byte("a", 2), None);
        assert_eq!(utf16_len("a😀b"), 4);
    }
}
