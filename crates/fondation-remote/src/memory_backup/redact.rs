//! Secret masking applied to every byte the conversation backup writes (Markdown, JSON export,
//! MEMORY.md, notes) and to git error text before it reaches the state or the logs.
//!
//! Two layers:
//! - known patterns (provider keys, GitHub and cloud tokens, PEM blocks, JWTs, `Authorization`
//!   headers, `password=` style assignments, credentials inside URLs, `op://` references);
//! - literal values the daemon knows are secret (values typed in a `request_secret` card that are
//!   still in RAM, tokens in the daemon environment), replaced wherever they appear.

use std::sync::OnceLock;

use regex::{Captures, Regex};

pub const MASK: &str = "[REDACTED]";

struct Rule {
    re: Regex,
    /// Capture group kept in front of the mask (a header or key name), 0 = mask the whole match.
    keep: usize,
}

fn rules() -> &'static [Rule] {
    static R: OnceLock<Vec<Rule>> = OnceLock::new();
    R.get_or_init(|| {
        let r = |p: &str, keep: usize| Rule { re: Regex::new(p).expect("redaction pattern"), keep };
        vec![
            // PEM private keys (RSA, EC, OPENSSH, PGP...), whole block.
            r(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----", 0),
            // Authorization / Proxy-Authorization / X-Api-Key headers: keep the name.
            r(r"(?i)((?:proxy-)?authorization\s*[:=]\s*)(?:(?:bearer|basic|token|bot)\s+)?[^\s,;'`]+", 1),
            r(r"(?i)((?:x-api-key|x-auth-token|api-key|x-goog-api-key)\s*:\s*)[^\s,;'`]+", 1),
            r(r"(?i)(\bbearer\s+)[A-Za-z0-9._~+/=-]{8,}", 1),
            // Provider and platform keys.
            r(r"\bsk-(?:ant-|proj-|svcacct-|or-v1-)?[A-Za-z0-9_-]{16,}", 0),
            r(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}", 0),
            r(r"\bgithub_pat_[A-Za-z0-9_]{20,}", 0),
            r(r"\bglpat-[A-Za-z0-9_-]{20,}", 0),
            r(r"\b(?:AKIA|ASIA|AGPA|AIDA|AROA)[0-9A-Z]{16}\b", 0),
            r(r"\bAIza[0-9A-Za-z_-]{35}", 0),
            r(r"\bxox[abposr]-[A-Za-z0-9-]{10,}", 0),
            r(r"\b(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,}", 0),
            r(r"\bnpm_[A-Za-z0-9]{36}\b", 0),
            r(r"\bxai-[A-Za-z0-9]{20,}", 0),
            r(r"\bhf_[A-Za-z0-9]{30,}", 0),
            r(r"\bops_[A-Za-z0-9_-]{20,}", 0),
            // JSON Web Tokens.
            r(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}", 0),
            // Credentials inside a URL: scheme://user:password@host.
            r(r"([a-zA-Z][a-zA-Z0-9+.-]*://)[^\s/:@]+:[^\s/@]+@", 1),
            // 1Password secret references and Fondation secret files are paths to secrets.
            r(r"\bop://[^\s'`]+", 0),
            r(r"[^\s'`]*/secret-files?/[^\s'`]+", 0),
            // key = value / key: value for well known secret names (env files, YAML, JSON, CLI).
            r(
                r#"(?i)((?:^|[^A-Za-z0-9])(?:[A-Za-z0-9_]*(?:password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|client[_-]?secret)[A-Za-z0-9_]*)"?\s*[:=]\s*)("[^"\n]{3,}"|'[^'\n]{3,}'|[^\s"',;]{3,})"#,
                1,
            ),
        ]
    })
}

/// Masks every known pattern and every literal in `known` (values shorter than 6 characters are
/// ignored: masking them would shred ordinary text).
pub fn redact(text: &str, known: &[String]) -> String {
    let mut out = text.to_string();
    for k in known {
        let k = k.trim();
        if k.len() >= 6 && out.contains(k) {
            out = out.replace(k, MASK);
        }
    }
    for rule in rules() {
        if !rule.re.is_match(&out) {
            continue;
        }
        out = rule
            .re
            .replace_all(&out, |c: &Captures| {
                if rule.keep == 0 {
                    MASK.to_string()
                } else {
                    let kept = c.get(rule.keep).map_or("", |m| m.as_str());
                    // Already masked: leave it as is.
                    if c[0][kept.len()..].trim_matches(|ch| ch == '"' || ch == '\'') == MASK {
                        return c[0].to_string();
                    }
                    format!("{kept}{MASK}")
                }
            })
            .into_owned();
    }
    out
}

/// Masks every string leaf of a JSON value (keys stay readable).
pub fn redact_json(v: &mut serde_json::Value, known: &[String]) {
    match v {
        serde_json::Value::String(s) => *s = redact(s, known),
        serde_json::Value::Array(a) => a.iter_mut().for_each(|x| redact_json(x, known)),
        serde_json::Value::Object(o) => o.values_mut().for_each(|x| redact_json(x, known)),
        _ => {}
    }
}

/// Literal secrets of the daemon process environment (provider keys, GitHub tokens).
pub fn env_secrets() -> Vec<String> {
    std::env::vars()
        .filter(|(k, v)| {
            let k = k.to_ascii_uppercase();
            v.len() >= 8
                && (k.ends_with("_TOKEN")
                    || k.ends_with("_API_KEY")
                    || k.ends_with("_SECRET")
                    || k.ends_with("_PASSWORD")
                    || k == "GH_TOKEN"
                    || k == "GITHUB_TOKEN")
        })
        .map(|(_, v)| v)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn r(s: &str) -> String {
        redact(s, &[])
    }

    #[test]
    fn real_world_patterns_are_masked() {
        let cases = [
            (
                "export OPENAI_API_KEY=sk-proj-abcDEF1234567890abcdef1234",
                "sk-proj-abc",
            ),
            (
                "key sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWx-yz012345",
                "sk-ant-api03",
            ),
            (
                "token ghp_1234567890abcdefghijABCDEFGHIJ123456 used",
                "ghp_1234567890",
            ),
            (
                "github_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz",
                "github_pat_11",
            ),
            ("aws AKIAIOSFODNN7EXAMPLE here", "AKIAIOSFODNN7EXAMPLE"),
            ("slack xoxb-123456789012-abcdefghijkl", "xoxb-1234"),
            (
                "google AIzaSyA1234567890abcdefghijklmnopqrstuv",
                "AIzaSyA12",
            ),
            ("stripe sk_live_51Habcdefghijklmnop", "sk_live_51H"),
            (
                "curl -H 'Authorization: Bearer abc.def-ghi_jkl123' https://x",
                "abc.def-ghi",
            ),
            ("Authorization: Basic dXNlcjpwYXNzd29yZA==", "dXNlcjpw"),
            (
                "git clone https://alice:hunter2pass@github.com/a/b.git",
                "hunter2pass",
            ),
            ("DB_PASSWORD=correct-horse-battery", "correct-horse"),
            ("password: \"s3cr3t-value\"", "s3cr3t-value"),
            ("{\"client_secret\": \"abcd1234efgh\"}", "abcd1234efgh"),
            (
                "jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N",
                "eyJhbGci",
            ),
            ("op://Private/GitHub/token", "op://Private"),
            (
                "read /Users/q/Library/Application Support/Fondation/secret-files/abc123 now",
                "secret-files/abc",
            ),
            ("npm_abcdefghijklmnopqrstuvwxyz0123456789", "npm_abcdef"),
        ];
        for (input, leaked) in cases {
            let out = r(input);
            assert!(!out.contains(leaked), "{input:?} -> {out:?}");
            assert!(out.contains(MASK), "{input:?} -> {out:?}");
        }
    }

    #[test]
    fn pem_block_is_masked_whole() {
        let pem = "before\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmU\nAAAA\n-----END OPENSSH PRIVATE KEY-----\nafter";
        let out = r(pem);
        assert_eq!(out, format!("before\n{MASK}\nafter"));
    }

    #[test]
    fn header_name_and_key_name_stay_readable() {
        assert_eq!(
            r("Authorization: Bearer abcdefghijkl"),
            format!("Authorization: {MASK}")
        );
        assert_eq!(r("API_KEY=abcdef123456"), format!("API_KEY={MASK}"));
        assert_eq!(
            r("https://u:p4ssw0rd@host/x"),
            format!("https://{MASK}host/x")
        );
    }

    #[test]
    fn known_literals_are_masked_anywhere() {
        let out = redact("the code is Tr0ub4dor&3 ok", &["Tr0ub4dor&3".into()]);
        assert_eq!(out, format!("the code is {MASK} ok"));
        // Short literals are ignored.
        assert_eq!(redact("abc def", &["abc".into()]), "abc def");
    }

    #[test]
    fn ordinary_prose_is_untouched() {
        for s in [
            "Run cargo test --workspace and fix the token parser.",
            "The password field is empty in the form.",
            "Use `secret_get` to read it, never print it.",
            "https://github.com/QuentinCar0n/fondation/pull/12",
        ] {
            assert_eq!(r(s), s);
        }
    }

    #[test]
    fn redaction_is_idempotent() {
        let once = r("token=ghp_1234567890abcdefghijABCDEFGHIJ123456");
        assert_eq!(r(&once), once);
    }

    #[test]
    fn json_leaves_are_masked() {
        let mut v = serde_json::json!({"text": "AKIAIOSFODNN7EXAMPLE", "n": 1, "a": ["ok"]});
        redact_json(&mut v, &[]);
        assert_eq!(v["text"], MASK);
        assert_eq!(v["a"][0], "ok");
    }
}
