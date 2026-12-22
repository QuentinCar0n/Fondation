//! Local, bounded, anonymised record of the daemon's own panics (audit OPS2), and the
//! `GET /api/diagnostics/export` answer the apps put in their "Export diagnostics" zip.
//!
//! Each panic is one JSON file under `<data_dir>/diagnostics/panics/`, newest `MAX_RECORDS`
//! kept. A record holds the version, the source location, the thread name and the panic text
//! passed through [`redact`]: credentials scrubbed (`observability::scrub`), paths under a home
//! folder shown as `~`, e-mail addresses and every double-quoted value replaced (a quoted value
//! is where a payload would quote user data). No thread content, no request, no backtrace.
//!
//! Nothing here sends anything: the apps upload only when the user turned on "Share crash
//! reports", and the daemon's records reach them through the export endpoint.

use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use axum::Json;
use axum::extract::State;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::CoreRuntime;
use crate::server::observability::scrub;

/// Under the data directory.
pub const PANICS_DIR: &str = "diagnostics/panics";
pub const MAX_RECORDS: usize = 20;
const MAX_MESSAGE_CHARS: usize = 300;
/// Tail of each daemon log in the export.
pub const LOG_TAIL_BYTES: u64 = 128 * 1024;
/// The launchd and app-child logs next to the data (`fondationd service install`, the Mac app).
pub const LOG_FILES: &[&str] = &["fondationd.log", "fondationd.err.log"];

static STORE_DIR: OnceLock<PathBuf> = OnceLock::new();
static SEQ: AtomicU64 = AtomicU64::new(0);

/// Where the panic hook writes. Call once at start, before `install_hook`.
pub fn set_data_dir(data_dir: &Path) {
    let _ = STORE_DIR.set(data_dir.join(PANICS_DIR));
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PanicRecord {
    pub id: String,
    pub timestamp_ms: u64,
    pub version: String,
    pub os: String,
    pub arch: String,
    /// `crates/x/src/y.rs:12` (a source path of the build, never the user's).
    pub location: String,
    pub thread: String,
    /// The panic text, redacted.
    pub message: String,
}

/// Called by the panic hook. Never panics: every failure is ignored (we are already panicking).
pub fn record(location: &str, thread: &str, payload: &str) {
    let Some(dir) = STORE_DIR.get() else { return };
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let rec = PanicRecord {
        id: format!("{now}-{}", SEQ.fetch_add(1, Ordering::Relaxed)),
        timestamp_ms: now,
        version: env!("CARGO_PKG_VERSION").to_string(),
        os: std::env::consts::OS.to_string(),
        arch: std::env::consts::ARCH.to_string(),
        location: redact(location),
        thread: redact(thread),
        message: redact(payload),
    };
    let _ = write_record(dir, &rec);
}

/// Writes `rec` and keeps the newest `MAX_RECORDS`.
pub fn write_record(dir: &Path, rec: &PanicRecord) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    let body = serde_json::to_vec_pretty(rec).map_err(std::io::Error::other)?;
    let path = dir.join(format!("{}.json", rec.id));
    std::fs::write(&path, body)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
    }
    #[cfg(windows)]
    let _ = fondation_platform::secret_file::restrict(&path);
    for old in load(dir).into_iter().skip(MAX_RECORDS) {
        let _ = std::fs::remove_file(dir.join(format!("{}.json", old.id)));
    }
    Ok(())
}

/// Stored records, newest first. Unreadable files are skipped.
pub fn load(dir: &Path) -> Vec<PanicRecord> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut out: Vec<PanicRecord> = entries
        .flatten()
        .filter(|e| e.path().extension().is_some_and(|x| x == "json"))
        .filter_map(|e| std::fs::read(e.path()).ok())
        .filter_map(|b| serde_json::from_slice(&b).ok())
        .collect();
    out.sort_by(|a, b| {
        b.timestamp_ms
            .cmp(&a.timestamp_ms)
            .then_with(|| b.id.cmp(&a.id))
    });
    out
}

// ── Redaction ──

/// Scrubs credentials (same rules as the trace file), then hides home paths, e-mail addresses
/// and double-quoted values, and cuts the text to `MAX_MESSAGE_CHARS`.
pub fn redact(s: &str) -> String {
    redact_with_home(s, std::env::var("HOME").ok().as_deref(), MAX_MESSAGE_CHARS)
}

pub fn redact_with_home(s: &str, home: Option<&str>, max_chars: usize) -> String {
    let mut out = s.to_string();
    if let Some(h) = home.filter(|h| h.len() > 1) {
        out = out.replace(h, "~");
    }
    out = redact_home_prefix(&out, "/Users/");
    out = redact_home_prefix(&out, "/home/");
    #[cfg(windows)]
    {
        out = redact_windows_profiles(&out);
    }
    out = redact_quoted(&out);
    out = out
        .split('\n')
        .map(|line| {
            scrub(line)
                .split(' ')
                .map(|w| if looks_like_email(w) { "<email>" } else { w })
                .collect::<Vec<_>>()
                .join(" ")
        })
        .collect::<Vec<_>>()
        .join("\n");
    if out.chars().count() > max_chars {
        out = out.chars().take(max_chars).collect::<String>() + "…";
    }
    out
}

/// `/Users/<name>` becomes `~` wherever it appears.
fn redact_home_prefix(s: &str, prefix: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(i) = rest.find(prefix) {
        out.push_str(&rest[..i]);
        let after = &rest[i + prefix.len()..];
        let end = after
            .find(|c: char| c == '/' || c.is_whitespace() || matches!(c, '"' | '\'' | ':' | ')'))
            .unwrap_or(after.len());
        out.push('~');
        rest = &after[end..];
    }
    out.push_str(rest);
    out
}

/// Windows: `C:\Users\<name>` (any drive, any case) becomes `~` wherever it appears.
#[cfg(windows)]
fn redact_windows_profiles(s: &str) -> String {
    const PREFIX: &str = r":\users\";
    let lower = s.to_ascii_lowercase();
    let mut out = String::with_capacity(s.len());
    let mut pos = 0;
    while let Some(i) = lower[pos..].find(PREFIX).map(|i| pos + i) {
        // A drive letter just before `:\Users\`.
        let drive = i
            .checked_sub(1)
            .filter(|&d| s.as_bytes()[d].is_ascii_alphabetic());
        let Some(d) = drive else {
            out.push_str(&s[pos..i + PREFIX.len()]);
            pos = i + PREFIX.len();
            continue;
        };
        out.push_str(&s[pos..d]);
        let after = &s[i + PREFIX.len()..];
        let end = after
            .find(|c: char| matches!(c, '\\' | '/' | '"' | '\'' | ':' | ')') || c.is_whitespace())
            .unwrap_or(after.len());
        out.push('~');
        pos = i + PREFIX.len() + end;
    }
    out.push_str(&s[pos..]);
    out
}

/// `"anything"` becomes `"…"`.
fn redact_quoted(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut inside = false;
    for c in s.chars() {
        if c == '"' {
            if inside {
                out.push('…');
            }
            out.push('"');
            inside = !inside;
        } else if !inside {
            out.push(c);
        }
    }
    out
}

fn looks_like_email(w: &str) -> bool {
    let w = w.trim_matches(|c: char| !c.is_alphanumeric());
    match w.split_once('@') {
        Some((user, domain)) => {
            !user.is_empty()
                && domain.contains('.')
                && !domain.starts_with('.')
                && !domain.ends_with('.')
        }
        None => false,
    }
}

// ── Export ──

/// The last `max` bytes of a log, from a line start, redacted line by line (no length cut per
/// line beyond the trace file's own limits). None when the file is missing.
pub fn log_tail(path: &Path, max: u64) -> Option<String> {
    let mut f = std::fs::File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    let start = len.saturating_sub(max);
    f.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = Vec::new();
    f.take(max).read_to_end(&mut buf).ok()?;
    let mut text = String::from_utf8_lossy(&buf).into_owned();
    if start > 0
        && let Some(nl) = text.find('\n')
    {
        text = text[nl + 1..].to_string();
    }
    let home = home_for_logs();
    Some(
        text.lines()
            .map(|l| redact_with_home(l, home.as_deref(), 2000))
            .collect::<Vec<_>>()
            .join("\n"),
    )
}

/// The home folder log tails hide: `HOME`, `USERPROFILE` on Windows.
fn home_for_logs() -> Option<String> {
    #[cfg(windows)]
    {
        std::env::var("USERPROFILE").ok()
    }
    #[cfg(not(windows))]
    {
        std::env::var("HOME").ok()
    }
}

/// Where the daemon's plain logs are: the data directory, the logs folder on Windows (the
/// daemon writes them there itself, `fondation_platform::paths::logs_dir`).
fn plain_logs_dir(data_dir: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        fondation_platform::paths::logs_dir(data_dir)
    }
    #[cfg(not(windows))]
    {
        data_dir.to_path_buf()
    }
}

/// Everything the export endpoint answers, from a data directory.
pub fn export_value(data_dir: &Path) -> Value {
    let panics = load(&data_dir.join(PANICS_DIR));
    let mut logs = serde_json::Map::new();
    let logs_dir = plain_logs_dir(data_dir);
    for name in LOG_FILES {
        if let Some(t) = log_tail(&logs_dir.join(name), LOG_TAIL_BYTES) {
            logs.insert((*name).to_string(), Value::String(t));
        }
    }
    json!({
        "schema": 1,
        "version": env!("CARGO_PKG_VERSION"),
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "panics": panics,
        "log_tails": logs,
    })
}

/// `GET /api/diagnostics/export`: the daemon's panics and log tails, redacted.
pub async fn api_export(State(rt): State<Arc<CoreRuntime>>) -> Json<Value> {
    let dir = rt.store.data_dir().to_path_buf();
    let v = tokio::task::spawn_blocking(move || export_value(&dir))
        .await
        .unwrap_or_else(|_| json!({}));
    Json(v)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redaction_hides_home_quotes_emails_and_tokens() {
        let s = redact_with_home(
            "open /Users/alice/Projects/x.txt failed for bob@example.com: \"my secret thread\" token=abc123 at /home/carl/y",
            Some("/Users/alice"),
            1000,
        );
        assert!(!s.contains("alice"), "{s}");
        assert!(!s.contains("carl"), "{s}");
        assert!(!s.contains("bob@example.com"), "{s}");
        assert!(!s.contains("my secret thread"), "{s}");
        assert!(!s.contains("abc123"), "{s}");
        assert!(s.contains("~/Projects/x.txt"), "{s}");
        assert!(s.contains("\"…\""), "{s}");
        assert!(s.contains("<email>"), "{s}");
    }

    #[test]
    fn redaction_cuts_long_text_on_a_character() {
        let s = redact_with_home(&"é".repeat(500), None, 10);
        assert_eq!(s.chars().count(), 11);
        assert!(s.ends_with('…'));
    }

    #[test]
    fn store_is_bounded_and_newest_first() {
        let dir = tempfile::tempdir().unwrap();
        for i in 0..(MAX_RECORDS as u64 + 5) {
            let rec = PanicRecord {
                id: format!("{:05}", i),
                timestamp_ms: 1000 + i,
                version: "0".into(),
                os: "macos".into(),
                arch: "aarch64".into(),
                location: "src/a.rs:1".into(),
                thread: "main".into(),
                message: "boom".into(),
            };
            write_record(dir.path(), &rec).unwrap();
        }
        let all = load(dir.path());
        assert_eq!(all.len(), MAX_RECORDS);
        assert_eq!(all[0].timestamp_ms, 1000 + MAX_RECORDS as u64 + 4);
    }

    #[test]
    fn log_tail_starts_at_a_line_and_is_redacted() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("fondationd.log");
        let mut text = String::new();
        for i in 0..200 {
            text.push_str(&format!("line {i} Bearer sekret{i}\n"));
        }
        std::fs::write(&p, text).unwrap();
        let tail = log_tail(&p, 256).unwrap();
        assert!(tail.starts_with("line "), "{tail}");
        assert!(tail.contains("line 199"));
        assert!(!tail.contains("sekret"));
        assert!(log_tail(&dir.path().join("none.log"), 10).is_none());
    }

    #[test]
    fn export_value_lists_panics_and_logs() {
        let dir = tempfile::tempdir().unwrap();
        let logs = plain_logs_dir(dir.path());
        std::fs::create_dir_all(&logs).unwrap();
        std::fs::write(logs.join("fondationd.log"), "hello\n").unwrap();
        let rec = PanicRecord {
            id: "1".into(),
            timestamp_ms: 1,
            version: "0".into(),
            os: "macos".into(),
            arch: "aarch64".into(),
            location: "src/a.rs:1".into(),
            thread: "main".into(),
            message: "boom".into(),
        };
        write_record(&dir.path().join(PANICS_DIR), &rec).unwrap();
        let v = export_value(dir.path());
        assert_eq!(v["panics"][0]["message"], "boom");
        assert_eq!(v["log_tails"]["fondationd.log"], "hello");
        assert!(v["log_tails"].get("fondationd.err.log").is_none());
    }

    /// Windows: the log tails come from the logs folder, and hide the profile folders.
    #[cfg(windows)]
    #[test]
    fn windows_log_tails_come_from_the_logs_folder_and_hide_profiles() {
        let dir = tempfile::tempdir().unwrap();
        let logs = dir.path().join("logs");
        std::fs::create_dir_all(&logs).unwrap();
        let profile = std::env::var("USERPROFILE").unwrap();
        std::fs::write(
            logs.join("fondationd.err.log"),
            format!(
                "open {profile}\\AppData\\x failed\nread c:\\USERS\\Jean\\notes.txt and D:\\Users\\Zoé\\y\nkept C:\\Windows\\z\n"
            ),
        )
        .unwrap();
        // Not read from the data directory itself any more.
        std::fs::write(dir.path().join("fondationd.log"), "stale\n").unwrap();
        let v = export_value(dir.path());
        assert!(v["log_tails"].get("fondationd.log").is_none(), "{v}");
        let tail = v["log_tails"]["fondationd.err.log"].as_str().unwrap();
        assert!(tail.contains(r"open ~\AppData\x failed"), "{tail}");
        assert!(tail.contains(r"read ~\notes.txt and ~\y"), "{tail}");
        assert!(tail.contains(r"kept C:\Windows\z"), "{tail}");
        assert!(!tail.contains("Jean") && !tail.contains("Zoé"), "{tail}");
        if let Some(name) = std::path::Path::new(&profile).file_name() {
            assert!(!tail.contains(&*name.to_string_lossy()), "{tail}");
        }
    }
}
