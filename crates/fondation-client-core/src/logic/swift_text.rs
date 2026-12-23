//! Text rules of Swift that the ported code depends on: `Character` is a grapheme cluster, and
//! `CharacterSet.whitespaces` is not `char::is_whitespace`.

use unicode_segmentation::{GraphemeCursor, UnicodeSegmentation};

/// `CharacterSet.whitespaces`: spaces and tab, no line end (the set of CoreFoundation, which holds
/// U+200B too).
pub(crate) fn is_space(c: char) -> bool {
    matches!(
        c,
        ' ' | '\t' | '\u{A0}' | '\u{1680}' | '\u{2000}'
            ..='\u{200B}' | '\u{202F}' | '\u{205F}' | '\u{3000}'
    )
}

/// `CharacterSet.newlines`.
pub(crate) fn is_newline(c: char) -> bool {
    matches!(c, '\n'..='\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `trimmingCharacters(in: .whitespaces)`.
pub(crate) fn trim(s: &str) -> &str {
    s.trim_matches(is_space)
}

/// `trimmingCharacters(in: .whitespacesAndNewlines)`.
pub(crate) fn trim_lines(s: &str) -> &str {
    s.trim_matches(|c| is_space(c) || is_newline(c))
}

/// Whether byte `at` of `s` starts a `Character`.
fn is_boundary(s: &str, at: usize) -> bool {
    if at == 0 || at >= s.len() {
        return true;
    }
    if !s.is_char_boundary(at) {
        return false;
    }
    let b = s.as_bytes();
    if b[at].is_ascii() && b[at - 1].is_ascii() {
        return !(b[at] == b'\n' && b[at - 1] == b'\r');
    }
    GraphemeCursor::new(at, s.len(), true)
        .is_boundary(s, 0)
        .unwrap_or(true)
}

/// `hasPrefix`: `p` must end where a `Character` ends, so the keycap emoji of `#` does not start
/// with `#`.
pub(crate) fn has_prefix(s: &str, p: &str) -> bool {
    s.starts_with(p) && is_boundary(s, p.len())
}

/// `hasSuffix`.
pub(crate) fn has_suffix(s: &str, p: &str) -> bool {
    s.ends_with(p) && is_boundary(s, s.len() - p.len())
}

/// Leading `Character`s of `s` equal to the ASCII `c`, in bytes.
pub(crate) fn leading_run(s: &str, c: char) -> usize {
    let n = s.len() - s.trim_start_matches(c).len();
    if n > 0 && !is_boundary(s, n) {
        n - 1
    } else {
        n
    }
}

/// `count`: number of `Character`s.
pub(crate) fn count(s: &str) -> usize {
    if s.is_ascii() {
        let crlf = s.as_bytes().windows(2).filter(|w| w == b"\r\n").count();
        s.len() - crlf
    } else {
        s.graphemes(true).count()
    }
}

/// `count > n`, without walking a long text to its end.
pub(crate) fn longer_than(s: &str, n: usize) -> bool {
    s.len() > n && s.graphemes(true).nth(n).is_some()
}

/// `prefix(n)`: the first `n` `Character`s.
pub(crate) fn prefix(s: &str, n: usize) -> &str {
    match s.grapheme_indices(true).nth(n) {
        Some((at, _)) => &s[..at],
        None => s,
    }
}

/// `split(whereSeparator: \.isWhitespace).joined(separator: " ")`.
pub(crate) fn collapse(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for word in s.split_whitespace() {
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(word);
    }
    out
}

/// `NSString.length`.
pub(crate) fn utf16_len(s: &str) -> u32 {
    if s.is_ascii() {
        s.len() as u32
    } else {
        s.chars().map(|c| c.len_utf16() as u32).sum()
    }
}

/// `NSString.lastPathComponent`.
pub(crate) fn last_path_component(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        return if path.is_empty() { "" } else { "/" };
    }
    trimmed.rsplit('/').next().unwrap_or(trimmed)
}

/// `NSString.pathExtension`: nothing for a name that is only an extension (`.env`), nor when the
/// extension holds a space.
pub(crate) fn path_extension(path: &str) -> &str {
    match last_path_component(path).rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() && !ext.contains(' ') => ext,
        _ => "",
    }
}

/// `Character.isNumber`: any character with a numeric value, Chinese numerals too.
pub(crate) fn is_number(c: char) -> bool {
    c.is_numeric() || is_han_number(c)
}

/// Letters of Unicode category Lo with a numeric value (DerivedNumericType).
fn is_han_number(c: char) -> bool {
    HAN_NUMBERS.contains(c)
}

const HAN_NUMBERS: &str = "\u{3405}\u{3483}\u{382a}\u{3b4d}\u{4e00}\u{4e03}\u{4e07}\u{4e09}\u{4e5d}\
\u{4e8c}\u{4e94}\u{4e96}\u{4ebf}\u{4ec0}\u{4edf}\u{4ee8}\u{4f0d}\u{4f70}\u{5104}\u{5146}\u{5169}\
\u{516b}\u{516d}\u{5341}\u{5343}\u{5344}\u{5345}\u{534c}\u{53c1}\u{53c2}\u{53c3}\u{53c4}\u{56db}\
\u{58f1}\u{58f9}\u{5e7a}\u{5efe}\u{5eff}\u{5f0c}\u{5f0d}\u{5f0e}\u{5f10}\u{62fe}\u{634c}\u{67d2}\
\u{6f06}\u{7396}\u{767e}\u{8086}\u{842c}\u{8cae}\u{8cb3}\u{8d30}\u{9621}\u{9646}\u{964c}\u{9678}\
\u{96f6}\u{f96b}\u{f973}\u{f978}\u{f9b2}\u{f9d1}\u{f9d3}\u{f9fd}";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prefixes_end_on_a_character() {
        assert!(has_prefix("# Title", "#"));
        assert!(!has_prefix("#\u{FE0F}\u{20E3} Title", "#"));
        assert!(has_suffix("a|", "|"));
        assert_eq!(leading_run("##\u{FE0F}\u{20E3}", '#'), 1);
        assert_eq!(leading_run("## x", '#'), 2);
    }

    #[test]
    fn counts_are_characters_and_offsets_are_utf16() {
        let family = "👨‍👩‍👧";
        assert_eq!(count(family), 1);
        assert_eq!(utf16_len(family), 8);
        assert_eq!(count("a\r\nb"), 3);
        assert_eq!(prefix("éa👨‍👩‍👧b", 3), "éa👨‍👩‍👧");
        assert!(longer_than("abcd", 3) && !longer_than("abc", 3));
    }

    #[test]
    fn trims_like_character_set() {
        assert_eq!(trim("\u{A0} a\r"), "a\r");
        assert_eq!(trim_lines(" \r\n a \u{2028}"), "a");
    }

    #[test]
    fn paths_like_ns_string() {
        assert_eq!(last_path_component("a/b/"), "b");
        assert_eq!(last_path_component("/"), "/");
        assert_eq!(path_extension("a/b.tar.gz"), "gz");
        assert_eq!(path_extension(".env"), "");
    }

    #[test]
    fn numbers_include_chinese_numerals() {
        assert!(is_number('7') && is_number('⅚') && is_number('万') && !is_number('a'));
    }
}
