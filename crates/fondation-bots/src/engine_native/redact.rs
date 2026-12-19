//! Masking of the turn's API key in everything the native engine shows (a [`Redactor`] masks
//! the secrets it is built with; a native turn builds it with its vendor key only, the other
//! vault entries are not loaded):
//! tool results, `TurnItem`s, command output, the journal, `TurnOutcome` and provider error
//! bodies. Every place that turns native-engine data into text for the model, the thread, the
//! journal or a log passes it through a [`Redactor`] first.
//!
//! A secret is caught as written, base64-encoded (standard and URL-safe alphabets, at each of the
//! three byte alignments, so inside a longer encoded blob too) and percent-encoded (upper and
//! lower case hex). Up to two line-break bytes (`\n`, `\r`) may sit between any two characters
//! of a match, so a key wrapped by `fold` or MIME base64 is still caught. [`StreamRedactor`]
//! holds back a possible start of a secret between chunks so a key split across reads is caught.
//!
//! Masking is a safety net, not a security boundary: a model that can run a shell can still
//! print the key in a form this filter does not know (hex, `rev`, spaced out). The mode, the
//! policy and the approval cards are the boundary; the key is kept out of the shell's
//! environment and out of every tool result.

use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD};
use std::borrow::Cow;

pub const REDACTED: &str = "[redacted]";

/// Encoded fragments shorter than this are not used (too many false matches); the raw secret
/// is always used.
const MIN_FRAGMENT: usize = 8;

/// Line-break bytes allowed in a row inside one match.
const MAX_BREAK_RUN: usize = 2;

/// The secrets to mask and their encoded forms. `Debug` never prints them.
#[derive(Clone, Default)]
pub struct Redactor {
    /// Longest first, without duplicates, none empty.
    patterns: Vec<Vec<u8>>,
}

impl std::fmt::Debug for Redactor {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Redactor({} patterns)", self.patterns.len())
    }
}

enum Hit {
    /// A whole pattern ends at this index.
    Full(usize),
    /// The input ended inside a possible match.
    Partial,
    None,
}

impl Redactor {
    /// Empty secrets are ignored.
    pub fn new<I, S>(secrets: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<str>,
    {
        let mut patterns: Vec<Vec<u8>> = Vec::new();
        for secret in secrets {
            let secret = secret.as_ref().as_bytes();
            if secret.is_empty() {
                continue;
            }
            patterns.push(secret.to_vec());
            for upper in [true, false] {
                patterns.push(percent_encode(secret, upper));
            }
            for k in 0..3 {
                for fragment in base64_fragments(secret, k) {
                    if fragment.len() >= MIN_FRAGMENT {
                        patterns.push(fragment);
                    }
                }
            }
        }
        patterns.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
        patterns.dedup();
        Self { patterns }
    }

    pub fn is_empty(&self) -> bool {
        self.patterns.is_empty()
    }

    pub fn redact<'a>(&self, text: &'a str) -> Cow<'a, str> {
        let (out, _, changed) = self.scan(text.as_bytes(), true);
        if !changed {
            return Cow::Borrowed(text);
        }
        // Matches start and end on character boundaries and the replacement is ASCII.
        Cow::Owned(
            String::from_utf8(out)
                .unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned()),
        )
    }

    /// True when `bytes` holds a secret in any of its forms.
    pub fn contains(&self, bytes: &[u8]) -> bool {
        self.scan(bytes, true).2
    }

    /// Masks every string of a JSON value, object keys included (tool inputs and results,
    /// items, error bodies). Two keys that mask to the same text are kept apart with a ` (2)`,
    /// ` (3)`... suffix.
    pub fn redact_json(&self, value: &mut serde_json::Value) {
        match value {
            serde_json::Value::String(s) => {
                if let Cow::Owned(masked) = self.redact(s) {
                    *s = masked;
                }
            }
            serde_json::Value::Array(items) => items.iter_mut().for_each(|v| self.redact_json(v)),
            serde_json::Value::Object(map) => {
                let old = std::mem::take(map);
                for (key, mut v) in old {
                    self.redact_json(&mut v);
                    let masked = self.redact(&key).into_owned();
                    let mut unique = masked.clone();
                    let mut n = 2;
                    while map.contains_key(&unique) {
                        unique = format!("{masked} ({n})");
                        n += 1;
                    }
                    map.insert(unique, v);
                }
            }
            _ => {}
        }
    }

    pub fn stream(&self) -> StreamRedactor<'_> {
        StreamRedactor {
            redactor: self,
            pending: Vec::new(),
        }
    }

    /// Masks `buf`. Unless `last`, stops at the first possible start of a secret that runs to
    /// the end of `buf` and returns how many bytes it consumed. Third value: any match.
    fn scan(&self, buf: &[u8], last: bool) -> (Vec<u8>, usize, bool) {
        let mut out = Vec::with_capacity(buf.len());
        let mut changed = false;
        let mut i = 0;
        while i < buf.len() {
            let mut best: Option<usize> = None;
            let mut partial = false;
            for p in &self.patterns {
                match hit_at(buf, i, p) {
                    Hit::Full(end) => best = Some(best.map_or(end, |b| b.max(end))),
                    Hit::Partial => partial = true,
                    Hit::None => {}
                }
            }
            if partial && !last {
                return (out, i, changed);
            }
            match best {
                Some(end) => {
                    out.extend_from_slice(REDACTED.as_bytes());
                    changed = true;
                    i = end;
                }
                None => {
                    out.push(buf[i]);
                    i += 1;
                }
            }
        }
        (out, buf.len(), changed)
    }
}

fn is_break(b: u8) -> bool {
    b == b'\n' || b == b'\r'
}

/// Matches `pat` at `buf[i..]`, allowing up to [`MAX_BREAK_RUN`] line-break bytes between two
/// pattern bytes (never before the first one).
fn hit_at(buf: &[u8], i: usize, pat: &[u8]) -> Hit {
    let (mut j, mut k) = (i, 0);
    while k < pat.len() {
        let Some(&b) = buf.get(j) else {
            return Hit::Partial;
        };
        if b == pat[k] {
            j += 1;
            k += 1;
            continue;
        }
        if k == 0 || !is_break(b) {
            return Hit::None;
        }
        let mut run = 0;
        while run < MAX_BREAK_RUN && buf.get(j).is_some_and(|&c| is_break(c)) {
            j += 1;
            run += 1;
        }
        match buf.get(j) {
            None => return Hit::Partial,
            Some(&c) if c == pat[k] => {}
            Some(_) => return Hit::None,
        }
    }
    Hit::Full(j)
}

/// Percent-encoding of every byte outside the URL unreserved set.
fn percent_encode(secret: &[u8], upper: bool) -> Vec<u8> {
    let mut out = String::with_capacity(secret.len() * 3);
    for &b in secret {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
            out.push(b as char);
        } else if upper {
            out.push_str(&format!("%{b:02X}"));
        } else {
            out.push_str(&format!("%{b:02x}"));
        }
    }
    out.into_bytes()
}

/// The base64 characters that only `secret` determines when it starts `k` bytes into the
/// encoded data (standard and URL-safe alphabets).
fn base64_fragments(secret: &[u8], k: usize) -> [Vec<u8>; 2] {
    let mut data = vec![0u8; k];
    data.extend_from_slice(secret);
    let start = (8 * k).div_ceil(6);
    let end = 8 * (k + secret.len()) / 6;
    [STANDARD_NO_PAD, URL_SAFE_NO_PAD].map(|engine| {
        let enc = engine.encode(&data).into_bytes();
        enc.get(start..end).map(<[u8]>::to_vec).unwrap_or_default()
    })
}

/// Masks a byte stream chunk by chunk: bytes that may start a secret are held until the next
/// chunk decides them. The held part is at most a few times the longest pattern.
pub struct StreamRedactor<'r> {
    redactor: &'r Redactor,
    pending: Vec<u8>,
}

impl StreamRedactor<'_> {
    /// Returns the bytes now safe to show.
    pub fn push(&mut self, chunk: &[u8]) -> Vec<u8> {
        self.pending.extend_from_slice(chunk);
        let (out, consumed, _) = self.redactor.scan(&self.pending, false);
        self.pending.drain(..consumed);
        out
    }

    /// The held bytes, masked, at the end of the stream.
    pub fn finish(self) -> Vec<u8> {
        self.redactor.scan(&self.pending, true).0
    }
}

/// Masks every occurrence of `secret` (in any form [`Redactor`] knows). An empty secret leaves
/// the text unchanged.
pub fn redact<'a>(text: &'a str, secret: &str) -> Cow<'a, str> {
    let r = Redactor::new([secret]);
    match r.redact(text) {
        Cow::Borrowed(_) => Cow::Borrowed(text),
        Cow::Owned(s) => Cow::Owned(s),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};

    const KEY: &str = "sk-ant-api03-Zx9_Qw7+Lm2/Pa5=Tr8-0123456789abcdef";

    #[test]
    fn redact_replaces_every_occurrence() {
        assert_eq!(
            redact("a sk-test-123 b sk-test-123", "sk-test-123"),
            "a [redacted] b [redacted]"
        );
        assert_eq!(redact("rien", ""), "rien");
        assert!(matches!(redact("rien", "sk-test-123"), Cow::Borrowed(_)));
    }

    #[test]
    fn redact_catches_a_key_split_across_lines() {
        let r = Redactor::new([KEY]);
        let (a, b) = KEY.split_at(20);
        for sep in ["\n", "\r\n", "\n\n"] {
            let text = format!("x {a}{sep}{b} y");
            assert_eq!(r.redact(&text), "x [redacted] y", "{sep:?}");
        }
        // Wrapped every 5 characters, as `fold -w 5` would.
        let folded: Vec<String> = KEY
            .as_bytes()
            .chunks(5)
            .map(|c| String::from_utf8(c.to_vec()).unwrap())
            .collect();
        assert_eq!(r.redact(&folded.join("\n")), REDACTED);
        // Line breaks only: a space in the middle is not a split key.
        assert!(r.redact(&format!("{a} {b}")).contains(a));
    }

    #[test]
    fn redact_catches_base64_at_every_alignment() {
        let r = Redactor::new([KEY]);
        for prefix in ["", "a", "ab", "abc", "Authorization: Bearer "] {
            let raw = format!("{prefix}{KEY} trailing");
            for encoded in [STANDARD.encode(&raw), URL_SAFE_NO_PAD.encode(&raw)] {
                let out = r.redact(&encoded);
                assert!(out.contains(REDACTED), "{prefix:?} {encoded}");
                // No 12-character window of the key's encoding survives.
                let whole = STANDARD.encode(KEY);
                for w in whole.as_bytes().windows(12).step_by(4).take(8) {
                    assert!(!out.contains(std::str::from_utf8(w).unwrap()), "{prefix:?}");
                }
            }
        }
        // MIME-wrapped base64 (76 characters per line, CRLF).
        let wrapped: Vec<String> = STANDARD
            .encode(format!("token={KEY}"))
            .as_bytes()
            .chunks(76)
            .map(|c| String::from_utf8(c.to_vec()).unwrap())
            .collect();
        assert!(r.redact(&wrapped.join("\r\n")).contains(REDACTED));
    }

    #[test]
    fn redact_catches_url_encoding() {
        let r = Redactor::new([KEY]);
        let encode = |hex: fn(u8) -> String| -> String {
            KEY.bytes()
                .map(|b| match b {
                    b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                        (b as char).to_string()
                    }
                    _ => hex(b),
                })
                .collect()
        };
        let upper = encode(|b| format!("%{b:02X}"));
        let lower = encode(|b| format!("%{b:02x}"));
        assert_ne!(upper, KEY);
        assert_eq!(
            r.redact(&format!("?key={upper}&x=1")),
            "?key=[redacted]&x=1"
        );
        assert_eq!(r.redact(&format!("?key={lower}")), "?key=[redacted]");
    }

    #[test]
    fn stream_catches_a_key_split_across_chunks() {
        let r = Redactor::new([KEY]);
        let text = format!("before {KEY} middle {KEY} after\n");
        for cut in 1..text.len() {
            let mut s = r.stream();
            let mut out = s.push(&text.as_bytes()[..cut]);
            out.extend(s.push(&text.as_bytes()[cut..]));
            out.extend(s.finish());
            assert_eq!(
                String::from_utf8(out).unwrap(),
                "before [redacted] middle [redacted] after\n",
                "cut at {cut}"
            );
        }
        // One byte at a time, with the key split across lines too.
        let (a, b) = KEY.split_at(9);
        let text = format!("{a}\n{b}!");
        let mut s = r.stream();
        let mut out = Vec::new();
        for byte in text.as_bytes() {
            out.extend(s.push(std::slice::from_ref(byte)));
        }
        out.extend(s.finish());
        assert_eq!(String::from_utf8(out).unwrap(), "[redacted]!");
    }

    #[test]
    fn stream_holds_back_only_a_possible_key_prefix() {
        let r = Redactor::new([KEY]);
        let mut s = r.stream();
        assert_eq!(s.push(b"hello world\n"), b"hello world\n");
        // The start of the key is held until it is decided.
        assert_eq!(s.push(b"x sk-ant"), b"x ");
        assert_eq!(s.push(b"-nope"), b"sk-ant-nope");
        assert_eq!(s.finish(), b"");
        // A run of line breaks never holds more than a few bytes.
        let mut s = r.stream();
        let out = s.push(format!("s{}", "\n".repeat(1000)).as_bytes());
        assert!(out.len() >= 999);
    }

    #[test]
    fn redact_json_masks_every_string() {
        let r = Redactor::new([KEY]);
        let mut v = serde_json::json!({
            "error": {"message": format!("invalid x-api-key: {KEY}")},
            "list": [KEY, 3, {"k": format!("Bearer {KEY}")}],
        });
        r.redact_json(&mut v);
        let text = v.to_string();
        assert!(!text.contains(KEY));
        assert_eq!(v["list"][0], REDACTED);
    }

    #[test]
    fn redact_json_masks_object_keys() {
        let r = Redactor::new(["sk-test-123"]);
        let mut v = serde_json::json!({"sk-test-123": "x", "nested": {"id sk-test-123": 1}});
        r.redact_json(&mut v);
        assert_eq!(v["[redacted]"], "x");
        assert_eq!(v["nested"]["id [redacted]"], 1);
        assert!(!v.to_string().contains("sk-test-123"));
        // Keys that mask alike are both kept.
        let mut v = serde_json::json!({"a sk-test-123": 1, "a [redacted]": 2});
        r.redact_json(&mut v);
        let obj = v.as_object().unwrap();
        assert_eq!(obj.len(), 2);
        assert!(obj.contains_key("a [redacted]") && obj.contains_key("a [redacted] (2)"));
    }

    #[test]
    fn several_secrets_and_debug_never_shows_them() {
        let r = Redactor::new([KEY, "ghp_other_secret_value", ""]);
        assert_eq!(
            r.redact(&format!("{KEY} ghp_other_secret_value")),
            "[redacted] [redacted]"
        );
        assert!(r.contains(format!("x{KEY}x").as_bytes()));
        assert!(!r.contains(b"nothing here"));
        assert!(!format!("{r:?}").contains("sk-ant"));
    }
}
