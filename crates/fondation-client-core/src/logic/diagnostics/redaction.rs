//! Redaction of every text that leaves the device in a report (`DiagnosticsRedaction.swift`), with
//! the rules of the daemon's own (`observability::scrub`), plus what only a client has.

use std::net::{Ipv4Addr, Ipv6Addr};
use std::sync::LazyLock;

use regex::{Regex, RegexBuilder, escape};

use crate::logic::swift;

const SECRET_KEYS: [&str; 14] = [
    "token",
    "access_token",
    "refresh_token",
    "code",
    "code_verifier",
    "client_secret",
    "secret",
    "password",
    "authorization",
    "api_key",
    "apikey",
    "key",
    "state",
    "cookie",
];

/// Who uses the device.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ReportUser {
    /// Home folder; empty on a phone.
    pub home: String,
    /// Name of the session; empty on a phone.
    pub name: String,
}

/// Every rule, in order.
#[uniffi::export]
pub fn redact_report_text(text: String, user: ReportUser) -> String {
    redact(&text, &user)
}

pub(crate) fn redact(text: &str, user: &ReportUser) -> String {
    let s = redact_emails(text);
    let s = redact_addresses(&s);
    let s = redact_paths(&s, user);
    scrub_secrets(&s)
}

fn rule(pattern: &'static str) -> Regex {
    Regex::new(pattern).expect("a constant pattern")
}

fn redact_emails(text: &str) -> String {
    static EMAIL: LazyLock<Regex> =
        LazyLock::new(|| rule(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"));
    EMAIL.replace_all(text, "<email>").into_owned()
}

/// Every IPv4 and IPv6 address but the loopback ones, which are the same everywhere.
fn redact_addresses(text: &str) -> String {
    static V4: LazyLock<Regex> = LazyLock::new(|| rule(r"[\w.]+"));
    static V6: LazyLock<Regex> = LazyLock::new(|| rule(r"[\w:.]*:[\w:.]*(?:%\w+)?"));
    let v4 = |word: &str| word.parse::<Ipv4Addr>().is_ok_and(|ip| !ip.is_loopback());
    let s = V6.replace_all(text, |m: &regex::Captures| {
        let word = &m[0];
        // The end of a sentence is not part of it.
        let bare = word.trim_end_matches('.');
        let address = bare.split('%').next().unwrap_or(bare);
        match address.parse::<Ipv6Addr>() {
            // "::" names nothing.
            Ok(ip) if !ip.is_loopback() && !ip.is_unspecified() => {
                format!("<ip>{}", &word[bare.len()..])
            }
            _ => word.to_string(),
        }
    });
    V4.replace_all(&s, |m: &regex::Captures| {
        if v4(&m[0]) {
            "<ip>".to_string()
        } else {
            m[0].to_string()
        }
    })
    .into_owned()
}

fn redact_paths(text: &str, user: &ReportUser) -> String {
    static HOMES: LazyLock<Regex> = LazyLock::new(|| rule(r#"/(?:Users|home)/[^/\s"'<>:]+"#));
    /// `C:\Users\alice`, also as JSON writes it.
    static WINDOWS: LazyLock<Regex> =
        LazyLock::new(|| rule(r#"(?i)\b[a-z]:(\\\\|\\|/)users(\\\\|\\|/)[^\\/\s"'<>:]+"#));
    static CONTAINERS: LazyLock<Regex> = LazyLock::new(|| {
        rule(
            r"(?:/private)?/var/mobile/Containers/(?:Data|Bundle|Shared)/(?:Application|AppGroup)/[0-9A-Fa-f-]{36}",
        )
    });
    static SIMULATORS: LazyLock<Regex> =
        LazyLock::new(|| rule(r"/Library/Developer/CoreSimulator/Devices/[0-9A-Fa-f-]{36}"));
    let mut s = text.to_string();
    if !matches!(user.home.as_str(), "" | "/" | "\\") {
        s = s.replace(&user.home, "~");
        // A Windows path in a JSON text.
        s = s.replace(&user.home.replace('\\', "\\\\"), "~");
    }
    let s = HOMES.replace_all(&s, "~");
    let s = WINDOWS.replace_all(&s, "~");
    let s = CONTAINERS.replace_all(&s, "<container>");
    let s = SIMULATORS.replace_all(&s, "/Library/Developer/CoreSimulator/Devices/<id>");
    let name = swift::trim_spaces(&user.name);
    // A short or common name would eat normal words.
    let common = matches!(
        name.to_lowercase().as_str(),
        "root" | "admin" | "user" | "mobile"
    );
    if swift::count(name) < 3 || common {
        return s.into_owned();
    }
    RegexBuilder::new(&format!(r"\b{}\b", escape(name)))
        .case_insensitive(true)
        .build()
        .map_or(s.to_string(), |re| {
            re.replace_all(&s, "<user>").into_owned()
        })
}

/// Removes what looks like a credential.
fn scrub_secrets(text: &str) -> String {
    text.split('\n')
        .map(scrub_line)
        .collect::<Vec<_>>()
        .join("\n")
}

fn scrub_line(line: &str) -> String {
    const REDACTED: &str = "[redacted]";
    let mut out: Vec<String> = vec![];
    let mut next_is_secret = false;
    for word in line.split(' ') {
        if next_is_secret && !word.is_empty() {
            next_is_secret = false;
            out.push(REDACTED.into());
            continue;
        }
        let lower = word.to_lowercase();
        let bare = lower.trim_matches([':', '=']).trim_matches('"');
        let names_a_secret = word.ends_with([':', '=']) && SECRET_KEYS.contains(&bare);
        if matches!(lower.as_str(), "bearer" | "basic") || names_a_secret {
            next_is_secret = true;
            out.push(word.into());
            continue;
        }
        let word = word
            .split('&')
            .map(scrub_pair)
            .collect::<Vec<_>>()
            .join("&");
        out.push(if is_opaque(&word) {
            REDACTED.into()
        } else {
            word
        });
    }
    out.join(" ")
}

/// `key=value` or `key:value`: the value of a secret key goes.
fn scrub_pair(pair: &str) -> String {
    // `=` first: `http://host:1/cb?code=x` is cut at `code=`.
    let Some(at) = pair.find('=').or_else(|| pair.find(':')) else {
        return pair.into();
    };
    let (key, value) = (&pair[..at], &pair[at + 1..]);
    let name = key.split(['?', '"', '{', ',']).rfind(|p| !p.is_empty());
    let name = name.unwrap_or(key).trim_matches('"').to_lowercase();
    let secret = SECRET_KEYS
        .iter()
        .any(|k| name == *k || name.strip_suffix(k).is_some_and(|n| n.ends_with('_')));
    if secret && !value.is_empty() {
        format!("{key}{}[redacted]", &pair[at..=at])
    } else {
        pair.into()
    }
}

/// A long run of letters and digits: a token.
fn is_opaque(word: &str) -> bool {
    word.len() >= 32
        && word
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.+=".contains(&b))
        && word.bytes().any(|b| b.is_ascii_digit())
        && word.bytes().any(|b| b.is_ascii_alphabetic())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn with(text: &str, home: &str, name: &str) -> String {
        let user = ReportUser {
            home: home.into(),
            name: name.into(),
        };
        redact(text, &user)
    }

    #[test]
    fn home_paths_user_names_and_emails_are_hidden() {
        let s = with(
            "open /Users/alice/Projects/x.swift for alice (alice@example.com), other /Users/bob/y",
            "/Users/alice",
            "alice",
        );
        assert_eq!(s, "open ~/Projects/x.swift for <user> (<email>), other ~/y");
    }

    #[test]
    fn windows_homes_are_hidden() {
        let s = with(
            r#"at C:\Users\Alice\app and {"p":"C:\\Users\\Alice\\app"} or D:/users/bob/x"#,
            r"C:\Users\Alice",
            "Alice",
        );
        assert_eq!(s, r#"at ~\app and {"p":"~\\app"} or ~/x"#);
        let s = with(r"C:\Users\Bob Smith\x and c:\users\carol\y", "", "");
        assert_eq!(s, r"~ Smith\x and ~\y");
    }

    #[test]
    fn ip_addresses_are_hidden_loopback_kept() {
        let s = with(
            "mac 192.168.1.42:4319 relay 2001:db8::8a2e:370:7334 link fe80::1%en0 full 2001:0db8:0000:0000:0000:ff00:0042:8329 local 127.0.0.1:4319 ::1 at 12:30:45 v1.2.3",
            "/nowhere",
            "x",
        );
        assert_eq!(
            s,
            "mac <ip>:4319 relay <ip> link <ip> full <ip> local 127.0.0.1:4319 ::1 at 12:30:45 v1.2.3"
        );
        assert_eq!(with("[2001:db8::1]:80 a::b.", "", ""), "[<ip>]:80 <ip>.");
        assert_eq!(with("std::vec 1.2.3.4.5", "", ""), "std::vec 1.2.3.4.5");
    }

    #[test]
    fn ios_containers_are_hidden() {
        let s = with(
            "/private/var/mobile/Containers/Data/Application/0A1B2C3D-0A1B-0A1B-0A1B-0A1B2C3D4E5F/Library/Caches/x",
            "/nowhere",
            "mobile",
        );
        assert_eq!(s, "<container>/Library/Caches/x");
    }

    #[test]
    fn secrets_are_scrubbed_like_the_daemon() {
        assert_eq!(
            scrub_secrets(
                "sign-in failed: Bearer abc.def code=XYZ123 client_secret=shh token: t0k user=bob"
            ),
            "sign-in failed: Bearer [redacted] code=[redacted] client_secret=[redacted] token: [redacted] user=bob"
        );
        assert!(
            scrub_secrets("callback http://127.0.0.1:33418/callback?code=abc&state=def")
                .contains("code=[redacted]&state=[redacted]")
        );
        assert_eq!(
            scrub_secrets("opaque eyJhbGciOiJIUzI1NiJ9xxxxxxxxxxxx1234567890abc done"),
            "opaque [redacted] done"
        );
        assert_eq!(
            scrub_secrets(r#"{"api_key":"x"}"#),
            r#"{"api_key":[redacted]"#
        );
        assert_eq!(
            scrub_secrets("monkey=1 my_token=2"),
            "monkey=1 my_token=[redacted]"
        );
    }
}
