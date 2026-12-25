//! Finds a secret typed in a tab in the forms a page, an address or a log can give it.

use std::borrow::Cow;

use fondation_bots::engine_native::redact::{REDACTED, Redactor};
use fondation_runtime::secrets::SecretValue;
use serde_json::Value;

pub(crate) const MASK: &str = "••••";
/// How many times a text can be encoded again and still be read. A page can be long.
const MAX_LAYERS: usize = 6;
const MAX_ESCAPES: usize = 1 << MAX_LAYERS;

/// One typed secret. In memory only.
pub(crate) struct Typed {
    value: SecretValue,
    /// The base64 forms, also inside a longer encoded text.
    encoded: Redactor,
}

impl Typed {
    pub fn new(value: &str) -> Self {
        Self {
            value: SecretValue::new(value.into()),
            encoded: Redactor::new([value]),
        }
    }

    pub fn is(&self, value: &str) -> bool {
        self.value.expose() == value
    }

    /// Where the secret that starts at `at` ends, in any mix of the forms of [`ends`].
    fn end(&self, text: &[u8], at: usize) -> Option<usize> {
        let mut here = vec![at];
        for c in self.value.expose().chars() {
            let mut next = Vec::new();
            for &i in &here {
                ends(text, i, c, &mut next);
            }
            next.sort_unstable();
            next.dedup();
            if next.is_empty() {
                return None;
            }
            here = next;
        }
        here.pop()
    }

    fn hide<'a>(&self, text: &'a str) -> Cow<'a, str> {
        let bytes = text.as_bytes();
        let (mut out, mut kept, mut i) = (String::new(), 0, 0);
        while i < bytes.len() {
            match text.is_char_boundary(i).then(|| self.end(bytes, i)) {
                Some(Some(end)) => {
                    out.push_str(&text[kept..i]);
                    out.push_str(MASK);
                    (kept, i) = (end, end);
                }
                _ => i += 1,
            }
        }
        let text = if kept == 0 {
            Cow::Borrowed(text)
        } else {
            out.push_str(&text[kept..]);
            Cow::Owned(out)
        };
        match self.encoded.redact(&text) {
            Cow::Owned(hidden) => Cow::Owned(hidden.replace(REDACTED, MASK)),
            Cow::Borrowed(_) => text,
        }
    }
}

/// Adds to `out` every place where `c`, written at `at`, can end: as it is, in an address
/// (`%2B`, `%252B`, `+` for a space), in JSON (`\"`, `\u002b`) or in HTML (`&amp;`, `&#43;`).
fn ends(text: &[u8], at: usize, c: char, out: &mut Vec<usize>) {
    let Some(rest) = text.get(at..) else { return };
    let mut utf8 = [0; 4];
    let utf8 = c.encode_utf8(&mut utf8).as_bytes();
    if rest.starts_with(utf8) {
        out.push(at + utf8.len());
    }
    match rest.first() {
        Some(b'+') if c == ' ' => out.push(at + 1),
        Some(b'%') => {
            if let [byte] = utf8 {
                // A space can be a `+` that was encoded again.
                let same = |b: u8| b == *byte || (c == ' ' && b == b'+');
                out.extend(
                    percent(text, at)
                        .filter(|(b, _)| same(*b))
                        .map(|(_, end)| end),
                );
            } else {
                out.extend(all(utf8, at, |i, b| {
                    percent(text, i).find(|(found, _)| *found == b)
                }));
            }
        }
        Some(b'\\') => {
            let run = rest
                .iter()
                .take(MAX_ESCAPES)
                .take_while(|b| **b == b'\\')
                .count();
            if c == '\\' {
                out.extend((1..=run).map(|n| at + n));
            } else if matches!(c, '"' | '/') && rest.get(run) == Some(&(c as u8)) {
                out.push(at + run + 1);
            }
            let mut utf16 = [0; 2];
            out.extend(all(c.encode_utf16(&mut utf16), at, |i, u| {
                json_unit(text, i).filter(|(found, _)| *found == u)
            }));
        }
        Some(b'&') => {
            if let Some((found, end)) = entity(rest)
                && found == c
            {
                out.push(at + end);
            }
        }
        _ => {}
    }
}

/// The end of `units` written one after the other from `at`.
fn all<U: Copy, F>(
    units: &[U],
    at: usize,
    read: impl Fn(usize, U) -> Option<(F, usize)>,
) -> Option<usize> {
    units
        .iter()
        .try_fold(at, |i, u| read(i, *u).map(|(_, end)| end))
}

/// The byte written `%2B`, then what it is when the address was encoded more than once
/// (`%252B` is `%`, then `+`), each with its end.
fn percent(text: &[u8], at: usize) -> impl Iterator<Item = (u8, usize)> {
    let read = |i: usize| Some((number(text, i, 2)? as u8, i + 2));
    let first = (text.get(at) == Some(&b'%'))
        .then(|| read(at + 1))
        .flatten();
    std::iter::successors(first, move |(byte, end)| {
        (*byte == b'%').then(|| read(*end)).flatten()
    })
    .take(MAX_LAYERS)
}

/// `\u002b`, also inside a JSON text that is itself in a JSON text.
fn json_unit(text: &[u8], at: usize) -> Option<(u16, usize)> {
    let run = text
        .get(at..)?
        .iter()
        .take(MAX_ESCAPES)
        .take_while(|b| **b == b'\\')
        .count();
    let i = at + run;
    if run == 0 || text.get(i) != Some(&b'u') {
        return None;
    }
    Some((number(text, i + 1, 4)? as u16, i + 5))
}

/// `&amp;`, `&#38;` or `&#x26;` at the start of `rest`.
fn entity(rest: &[u8]) -> Option<(char, usize)> {
    let end = rest.iter().take(12).position(|b| *b == b';')?;
    let name = std::str::from_utf8(&rest[1..end]).ok()?;
    let c = match name {
        "amp" => '&',
        "lt" => '<',
        "gt" => '>',
        "quot" => '"',
        "apos" => '\'',
        _ => {
            let digits = name.strip_prefix('#')?;
            let code = match digits.strip_prefix(['x', 'X']) {
                Some(hex) => u32::from_str_radix(hex, 16),
                None => digits.parse(),
            };
            char::from_u32(code.ok()?)?
        }
    };
    Some((c, end + 1))
}

/// `len` hexadecimal digits.
fn number(text: &[u8], at: usize, len: usize) -> Option<u32> {
    let digits = text.get(at..at + len)?;
    digits
        .iter()
        .try_fold(0, |n, d| Some(n * 16 + (*d as char).to_digit(16)?))
}

/// `text` with every form of the typed secrets hidden.
pub(crate) fn hide<'a>(typed: &[&Typed], text: &'a str) -> Cow<'a, str> {
    let mut out = Cow::Borrowed(text);
    for t in typed {
        if let Cow::Owned(hidden) = t.hide(&out) {
            out = Cow::Owned(hidden);
        }
    }
    out
}

/// Hides the typed secrets in every text of `v`.
pub(crate) fn hide_in(typed: &[&Typed], v: &mut Value) {
    match v {
        Value::String(s) => {
            if let Cow::Owned(hidden) = hide(typed, s) {
                *s = hidden;
            }
        }
        Value::Array(a) => a.iter_mut().for_each(|x| hide_in(typed, x)),
        Value::Object(o) => {
            o.values_mut().for_each(|x| hide_in(typed, x));
            let names: Vec<(String, String)> = o
                .keys()
                .filter_map(|k| match hide(typed, k) {
                    Cow::Owned(hidden) => Some((k.clone(), hidden)),
                    Cow::Borrowed(_) => None,
                })
                .collect();
            for (old, hidden) in names {
                let Some(x) = o.remove(&old) else { continue };
                let mut name = hidden.clone();
                let mut n = 2;
                while o.contains_key(&name) {
                    name = format!("{hidden} ({n})");
                    n += 1;
                }
                o.insert(name, x);
            }
        }
        _ => {}
    }
}

/// An address for a card, the tab list and the stored events: a part that holds a typed secret
/// is cut, with everything after it.
pub(crate) fn address(typed: &[&Typed], url: &str) -> String {
    let clear = |part: &str| matches!(hide(typed, part), Cow::Borrowed(_));
    if clear(url) {
        return url.to_string();
    }
    let page = url.split(['?', '#']).next().unwrap_or_default();
    if clear(page) {
        return page.to_string();
    }
    reqwest::Url::parse(url)
        .map(|u| u.origin())
        .ok()
        .filter(|o| o.is_tuple())
        .map(|o| o.ascii_serialization())
        .filter(|site| clear(site))
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine as _;
    use base64::engine::general_purpose::STANDARD;
    use serde_json::json;

    const SECRET: &str = "fake+p*ss~ &%é\"\\<w>/'9";

    fn hidden(text: &str) -> String {
        hide(&[&Typed::new(SECRET)], text).into_owned()
    }

    /// What a browser sends for a form with the GET method.
    fn form(text: &str) -> String {
        let url = reqwest::Url::parse_with_params("https://a.test/", [("k", text)]).unwrap();
        url.query().unwrap()["k=".len()..].to_string()
    }

    #[test]
    fn every_way_to_write_a_secret_in_an_address_is_hidden() {
        let every_byte: String = SECRET.bytes().map(|b| format!("%{b:02x}")).collect();
        let component = form(SECRET).replace('+', "%20");
        for written in [
            form(SECRET),
            form(SECRET).to_lowercase(),
            every_byte,
            component.replace("%2A", "*").replace("%7E", "~"),
            form(&form(SECRET)),
            form(&form(&form(SECRET))),
        ] {
            assert_eq!(
                hidden(&format!("https://a.test/in?user=q&pass={written}&ok=1")),
                "https://a.test/in?user=q&pass=••••&ok=1",
                "{written}"
            );
        }
    }

    #[test]
    fn a_secret_that_looks_encoded_is_hidden_too() {
        for secret in [
            "fake%2Bpass",
            "fake%25pass%",
            "100%2525 fake",
            "\\u0041\\\\fake",
        ] {
            let typed = Typed::new(secret);
            for written in [secret.to_string(), form(secret), form(&form(secret))] {
                assert_eq!(hide(&[&typed], &format!("p={written}&o")), "p=••••&o");
            }
            let in_json = serde_json::to_string(secret).unwrap();
            assert_eq!(hide(&[&typed], &in_json), "\"••••\"");
        }
    }

    #[test]
    fn a_secret_in_json_html_or_base64_is_hidden() {
        let in_json = serde_json::to_string(&json!({ "pass": SECRET })).unwrap();
        assert_eq!(hidden(&in_json), r#"{"pass":"••••"}"#);
        let twice = serde_json::to_string(&in_json).unwrap();
        assert_eq!(hidden(&twice), r#""{\"pass\":\"••••\"}""#);
        let units: String = SECRET
            .encode_utf16()
            .map(|u| format!("\\u{u:04x}"))
            .collect();
        assert_eq!(hidden(&format!("\"{units}\"")), "\"••••\"");
        for (quote, tick) in [("&quot;", "&#39;"), ("&#34;", "&#x27;")] {
            let html = SECRET
                .replace('&', "&amp;")
                .replace('<', "&lt;")
                .replace('>', "&gt;")
                .replace('"', quote)
                .replace('\'', tick);
            assert_eq!(hidden(&format!("<b>{html}</b>")), "<b>••••</b>");
        }
        let basic = STANDARD.encode(format!("quill:{SECRET}"));
        let out = hidden(&format!("Authorization: Basic {basic}"));
        let whole = STANDARD.encode(SECRET);
        assert!(out.contains(MASK) && !out.contains(&basic), "{out}");
        assert!(!out.contains(&whole[4..16]), "{out}");
    }

    #[test]
    fn other_text_stays_as_it_is() {
        let secret = Typed::new("1234");
        for text in ["a+b%20c 123 4", "%31%32%3", "\\u0031\\u0032", "é&amp;é", ""] {
            assert!(matches!(hide(&[&secret], text), Cow::Borrowed(t) if t == text));
        }
        assert_eq!(hide(&[&secret], "é12345é"), "é••••5é");
        assert_eq!(hide(&[], "1234"), "1234");
    }

    #[test]
    fn a_long_text_of_escapes_is_read_in_time() {
        let typed = Typed::new("fake%\\pass");
        let start = std::time::Instant::now();
        for piece in ["%25", "\\", "25", "&#", "fake%"] {
            let text = piece.repeat(1_000_000 / piece.len());
            assert!(matches!(hide(&[&typed], &text), Cow::Borrowed(_)));
        }
        assert!(start.elapsed() < std::time::Duration::from_secs(20));
    }

    #[test]
    fn names_in_an_object_are_hidden_and_none_is_lost() {
        let mut v = json!({ "fake-key-1": 1, "%66ake-key-1": [ "x fake-key-1" ], "n": 2 });
        hide_in(&[&Typed::new("fake-key-1")], &mut v);
        let text = v.to_string();
        assert!(!text.contains("ake-key-1"), "{text}");
        assert_eq!(v.as_object().unwrap().len(), 3);
        assert_eq!(v["n"], 2);
    }

    #[test]
    fn an_address_loses_the_part_with_the_secret() {
        let typed = Typed::new(SECRET);
        let at = |url: &str| address(&[&typed], url);
        let same = "https://a.test/in?user=q#top";
        assert_eq!(at(same), same);
        assert_eq!(
            at(&format!("https://a.test/in?user=q&pass={}", form(SECRET))),
            "https://a.test/in"
        );
        assert_eq!(
            at(&format!("https://a.test/in?user=q#pass={}", form(SECRET))),
            "https://a.test/in"
        );
        let path = form(SECRET).replace('+', "%20");
        assert_eq!(
            at(&format!("https://a.test:8443/reset/{path}/x?user=q")),
            "https://a.test:8443"
        );
        assert_eq!(
            at(&format!("https://quill:{path}@a.test/in")),
            "https://a.test"
        );
        assert_eq!(at(&format!("data:text/html,{path}")), "");
    }
}
