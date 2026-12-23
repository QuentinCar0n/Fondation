//! More Swift rules the ported code depends on: lines, folding and JSON casts.
//! Characters and trims are in [`super::swift_text`], named here as this code calls them.

use serde_json::{Map, Value};

pub(crate) use super::swift_text::{
    count, is_newline, is_number, prefix, trim as trim_spaces, trim_lines as trim, utf16_len,
};

/// Whether the text has the character "\n" on its own ("\r\n" is another character).
pub(crate) fn has_line_feed(s: &str) -> bool {
    s.contains('\n') && split_line_feed(s).nth(1).is_some()
}

/// `components(separatedBy: "\n")` over characters: "\r\n" does not split, empty parts stay.
pub(crate) fn split_line_feed(s: &str) -> impl Iterator<Item = &str> {
    let bytes = s.as_bytes();
    s.split('\n')
        // A "\n" preceded by "\r" belongs to one character: such parts are joined again below.
        .scan((0usize, 0usize), move |(start, at), part| {
            let end = *at + part.len();
            *at = end + 1;
            if end < bytes.len() && end > 0 && bytes[end - 1] == b'\r' {
                return Some(None);
            }
            let whole = &s[*start..end];
            *start = end + 1;
            Some(Some(whole))
        })
        .flatten()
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
    fn carriage_return_line_feed_is_one_character() {
        assert!(!has_line_feed("a\r\nb"));
        assert!(has_line_feed("a\r\nb\nc"));
        assert_eq!(
            split_line_feed("a\r\nb\nc\n").collect::<Vec<_>>(),
            ["a\r\nb", "c", ""]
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
