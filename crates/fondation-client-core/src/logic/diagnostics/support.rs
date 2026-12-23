//! Where help is and who to write to, and the summary of a report (`FondationSupport.swift`).
//! Nothing is sent from here: the user decides.

use super::records::iso;
use crate::logic::percent;
use crate::logic::swift;

/// OWNER: replace these three before shipping, here and in `FondationSupport.swift`. While one ends
/// in `.invalid`, the apps hide what depends on it: no dead link, no lost mail.
const EMAIL: &str = "support@fondation-support.invalid";
const SUPPORT_URL: &str = "https://fondation-support.invalid/support";
const HELP_URL: &str = "https://fondation-support.invalid/help";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SupportUrls {
    /// None: hide "Report a problem" by mail and "Contact support".
    pub email: Option<String>,
    pub support: Option<String>,
    pub help: Option<String>,
}

fn email_works(email: &str) -> bool {
    let e = swift::trim_spaces(email).to_lowercase();
    e.contains('@') && !e.ends_with(".invalid")
}

fn url_works(url: &str) -> bool {
    let host = reqwest::Url::parse(url)
        .ok()
        .and_then(|u| u.host_str().map(str::to_lowercase));
    host.is_some_and(|h| !h.is_empty() && !h.ends_with(".invalid"))
}

#[uniffi::export]
pub fn support_urls() -> SupportUrls {
    let url = |u: &str| url_works(u).then(|| u.to_string());
    SupportUrls {
        email: email_works(EMAIL).then(|| EMAIL.into()),
        support: url(SUPPORT_URL),
        help: url(HELP_URL),
    }
}

/// The mail of "Report a problem".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProblemReportMail {
    pub subject: String,
    pub body: String,
    /// For a mail app that takes no attachment. None while there is no address.
    pub mailto: Option<String>,
}

const BODY: &str = "What happened:\n\n\nWhat you expected:\n\n\nSteps to reproduce (if you know them):\n\n\nThe attached diagnostics file was made on this device. Tokens, keys, passwords, email addresses and your user name were removed. Open it before sending if you want.";

fn mailto(subject: &str, body: &str, to: &str) -> Option<String> {
    if !email_works(to) {
        return None;
    }
    // Some mail apps read "+" as a space, so it is escaped too.
    let encode = |s: &str| percent::encode(s, "!$'()*,-./:;?@_~");
    Some(format!(
        "mailto:{to}?subject={}&body={}",
        encode(subject),
        encode(body)
    ))
}

/// `platform`: "Android", "Windows".
#[uniffi::export]
pub fn problem_report_mail(platform: String, version: String) -> ProblemReportMail {
    let subject = format!("Fondation problem report ({platform} {version})");
    ProblemReportMail {
        mailto: mailto(&subject, BODY, EMAIL),
        subject,
        body: BODY.into(),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SupportSection {
    pub title: String,
    pub lines: Vec<String>,
}

/// `support-summary.txt`, for `export_diagnostics`, which redacts it.
#[uniffi::export]
pub fn support_summary(platform: String, now_ms: i64, sections: Vec<SupportSection>) -> String {
    let mut out = format!(
        "Fondation support summary\nplatform: {platform}\ncreated: {}\n",
        iso(now_ms)
    );
    for s in sections {
        let lines = if s.lines.is_empty() {
            "(empty)".into()
        } else {
            s.lines.join("\n")
        };
        out += &format!("\n## {}\n{lines}\n", s.title);
    }
    out
}

/// `key: value`; a value that is not known says so.
#[uniffi::export]
pub fn support_line(key: String, value: Option<String>) -> String {
    format!("{key}: {}", value.unwrap_or("unknown".into()))
}

/// The state of the machine's service, of `GET /api/diagnostics`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SupportHealth {
    pub rss_kb: u64,
    pub db_size_bytes: u64,
    pub total_events: u64,
    pub total_threads: u64,
    pub active_threads: u64,
    pub settled_threads: u64,
    pub open_terminals: u64,
    pub active_schedules: u64,
    pub uptime_secs: u64,
}

#[uniffi::export]
pub fn support_service_lines(
    connected: bool,
    health: Option<SupportHealth>,
    last_error: Option<String>,
) -> Vec<String> {
    let mut out = vec![format!(
        "connected: {}",
        if connected { "yes" } else { "no" }
    )];
    match health {
        Some(h) => out.extend([
            format!("memory: {} MiB resident", h.rss_kb / 1024),
            format!(
                "database: {} KiB, {} events",
                h.db_size_bytes / 1024,
                h.total_events
            ),
            format!(
                "threads: {} total, {} active, {} settled",
                h.total_threads, h.active_threads, h.settled_threads
            ),
            format!("terminals: {}", h.open_terminals),
            format!("schedules: {}", h.active_schedules),
            format!("uptime: {} min", h.uptime_secs / 60),
        ]),
        None => out.push("health report: not available".into()),
    }
    out.extend(
        last_error
            .filter(|e| !e.is_empty())
            .map(|e| format!("last error: {e}")),
    );
    out
}

/// An agent program the machine found.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SupportProvider {
    pub label: String,
    pub driver_kind: String,
    pub available: bool,
    /// What signs it in.
    pub auth_required: Option<String>,
    pub version: Option<String>,
}

#[uniffi::export]
pub fn support_provider_lines(providers: Vec<SupportProvider>) -> Vec<String> {
    if providers.is_empty() {
        return vec!["none reported".into()];
    }
    providers
        .into_iter()
        .map(|p| {
            let state = match p.auth_required {
                _ if p.available => "ready".into(),
                Some(how) => format!("needs sign in ({how})"),
                None => "not available".into(),
            };
            let version = p.version.map(|v| format!(", version {v}"));
            format!(
                "{} [{}]: {state}{}",
                p.label,
                p.driver_kind,
                version.unwrap_or_default()
            )
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn placeholders_are_not_configured() {
        assert!(!email_works(EMAIL) && !url_works(HELP_URL) && !url_works(SUPPORT_URL));
        assert!(email_works("help@example.com") && url_works("https://example.com/help"));
        assert!(!email_works("not-an-address"));
        let none = support_urls();
        assert!(none.email.is_none() && none.help.is_none() && none.support.is_none());
    }

    #[test]
    fn mailto_needs_a_real_address_and_encodes_the_body() {
        assert_eq!(mailto("s", "b", "x@y.invalid"), None);
        let s = mailto("Problem (macOS 1.0)", "a+b & c", "help@example.com").unwrap();
        assert!(s.starts_with("mailto:help@example.com?"));
        assert!(s.contains("subject=Problem%20(macOS%201.0)"));
        assert!(s.contains("a%2Bb") && s.contains("%26"));
        let m = problem_report_mail("Windows".into(), "1.2".into());
        assert_eq!(m.subject, "Fondation problem report (Windows 1.2)");
        assert_eq!(m.mailto, None);
    }

    #[test]
    fn summary_text() {
        let section = |title: &str, lines: Vec<String>| SupportSection {
            title: title.into(),
            lines,
        };
        let app = vec![
            support_line("version".into(), Some("1.2.3".into())),
            support_line("build".into(), None),
        ];
        let text = support_summary(
            "Android".into(),
            0,
            vec![section("App", app), section("Empty", vec![])],
        );
        assert_eq!(
            text,
            "Fondation support summary\nplatform: Android\ncreated: 1970-01-01T00:00:00Z\n\n## App\nversion: 1.2.3\nbuild: unknown\n\n## Empty\n(empty)\n"
        );
    }

    #[test]
    fn service_and_provider_lines() {
        assert_eq!(
            support_service_lines(false, None, Some("refused".into())),
            [
                "connected: no",
                "health report: not available",
                "last error: refused"
            ]
        );
        assert_eq!(support_provider_lines(vec![]), ["none reported"]);
        let p = |available, auth: Option<&str>| SupportProvider {
            label: "Claude Code".into(),
            driver_kind: "claude".into(),
            available,
            auth_required: auth.map(Into::into),
            version: available.then(|| "2.1.0".into()),
        };
        assert_eq!(
            support_provider_lines(vec![p(true, None), p(false, Some("oauth")), p(false, None)]),
            [
                "Claude Code [claude]: ready, version 2.1.0",
                "Claude Code [claude]: needs sign in (oauth)",
                "Claude Code [claude]: not available"
            ]
        );
    }
}
