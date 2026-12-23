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
/// and double-quoted values, and cuts the text to `MAX_MESSAGE_CHARS`. The home folder is
/// `HOME`, `USERPROFILE` on Windows (as for the log tails).
pub fn redact(s: &str) -> String {
    redact_with_home(s, home_for_logs().as_deref(), MAX_MESSAGE_CHARS)
}

/// Runs inside the panic hook: total, no slicing that can panic.
pub fn redact_with_home(s: &str, home: Option<&str>, max_chars: usize) -> String {
    let mut out = s.to_string();
    if let Some(h) = home.filter(|h| h.len() > 1) {
        // Windows paths ignore case; the exact profile goes first, so a name with a space
        // (`C:\Users\Jean Dupont`) is hidden whole.
        #[cfg(windows)]
        {
            out = replace_ignore_ascii_case(&out, h, "~");
        }
        #[cfg(not(windows))]
        {
            out = out.replace(h, "~");
        }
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

/// Where a profile name ends: a path separator, a quote, a colon, a parenthesis, a space.
#[cfg(any(windows, test))]
pub(super) fn ends_a_name(c: char) -> bool {
    matches!(c, '\\' | '/' | '"' | '\'' | ':' | ')') || c.is_whitespace()
}

/// Characters a Windows account name may hold besides letters, digits, `_` and `-`.
#[cfg(any(windows, test))]
const NAME_PUNCTUATION: &str = "!#$%&'().@^{}~`";

/// Whether a name goes on after a match: a letter, a digit, `_` or `-`, or another character
/// legal in a Windows account name ([`NAME_PUNCTUATION`]) followed directly by a letter or a
/// digit (`Jean.Dupont`, `Jean&Marie`, `Jean@corp`). Anything else ends it: a space, a comma, a
/// bracket, a final full stop.
#[cfg(any(windows, test))]
pub(super) fn name_goes_on(after: &str) -> bool {
    let mut it = after.chars();
    match it.next() {
        Some(c) if c.is_alphanumeric() || c == '_' || c == '-' => true,
        Some(c) if NAME_PUNCTUATION.contains(c) => it.next().is_some_and(char::is_alphanumeric),
        _ => false,
    }
}

/// `needle` replaced by `with` wherever it appears as a whole name, ASCII case ignored: a
/// match is skipped only when the name goes on after it ([`name_goes_on`]: `C:\Users\Jean` is
/// not replaced inside `C:\Users\Jeanne`).
#[cfg(any(windows, test))]
fn replace_ignore_ascii_case(s: &str, needle: &str, with: &str) -> String {
    let (b, n) = (s.as_bytes(), needle.as_bytes());
    if n.is_empty() {
        return s.to_string();
    }
    let mut out = String::with_capacity(s.len());
    let (mut copied, mut i) = (0, 0);
    while i + n.len() <= b.len() {
        // `needle` is a whole `&str`: a match starts and ends on character boundaries.
        if b.get(i..i + n.len())
            .is_some_and(|w| w.eq_ignore_ascii_case(n))
            && s.get(i + n.len()..)
                .is_some_and(|after| !name_goes_on(after))
            && let Some(before) = s.get(copied..i)
        {
            out.push_str(before);
            out.push_str(with);
            i += n.len();
            copied = i;
        } else {
            i += 1;
        }
    }
    out.push_str(s.get(copied..).unwrap_or_default());
    out
}

/// Windows: `C:\Users\<name>` (any drive, any case) becomes `~` wherever it appears. Total: it
/// only cuts at ASCII bytes and reads through `get`, so any text (`C:\Users\D:\Users\x`,
/// multi-byte names) goes through.
#[cfg(any(windows, test))]
fn redact_windows_profiles(s: &str) -> String {
    const PREFIX: &[u8] = br":\users\";
    let b = s.as_bytes();
    let mut out = String::with_capacity(s.len());
    let mut copied = 0;
    let mut i = 1;
    while i + PREFIX.len() <= b.len() {
        // A drive letter just before `:\Users\`, not inside what was already replaced.
        let drive = i - 1;
        let hit = drive >= copied
            && b.get(drive).is_some_and(u8::is_ascii_alphabetic)
            && b.get(i..i + PREFIX.len())
                .is_some_and(|w| w.eq_ignore_ascii_case(PREFIX));
        if !hit {
            i += 1;
            continue;
        }
        let name_start = i + PREFIX.len();
        let rest = s.get(name_start..).unwrap_or_default();
        let mut end = rest.find(ends_a_name).unwrap_or(rest.len());
        // `C:\Users\D:\Users\...`: the letter before `:\Users\` is the next drive, left to the
        // next match. Any other colon (`C:\Users\Jean:x`) ends the name whole.
        if end >= 1
            && rest
                .as_bytes()
                .get(end - 1)
                .is_some_and(u8::is_ascii_alphabetic)
            && rest
                .as_bytes()
                .get(end..end + PREFIX.len())
                .is_some_and(|w| w.eq_ignore_ascii_case(PREFIX))
        {
            end -= 1;
        }
        out.push_str(s.get(copied..drive).unwrap_or_default());
        out.push('~');
        copied = name_start + end;
        i = copied + 1;
    }
    out.push_str(s.get(copied..).unwrap_or_default());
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

    /// The panic hook runs this: odd text must not panic (it did on `C:\Users\D:\Users\x`).
    #[test]
    fn windows_profiles_redaction_is_total() {
        assert_eq!(redact_windows_profiles(r"C:\Users\D:\Users\x"), "~~");
        assert_eq!(redact_windows_profiles(r"a C:\Users\Zoé\y"), r"a ~\y");
        assert_eq!(
            redact_windows_profiles(r"é:\Users\Zoé\y and Ω C:\USERS\Ünïcødé"),
            r"é:\Users\Zoé\y and Ω ~"
        );
        // Without the exact profile, a name with a space keeps its second word.
        assert_eq!(
            redact_windows_profiles(r"C:\Users\Jean Dupont\x"),
            r"~ Dupont\x"
        );
        for s in [
            "",
            ":",
            r":\users\",
            r"C:\Users\",
            r"C:\Users\:",
            r"C:\Users\C:\Users\C:\Users\",
            r"éC:\Users\é:\Users\é",
            r"\\C:\Users\\D:\Users\\",
        ] {
            let _ = redact_windows_profiles(s);
            let _ = redact_with_home(s, Some(r"C:\Users\Jean Dupont"), 2000);
        }
    }

    #[test]
    fn the_exact_profile_goes_first_whatever_its_case() {
        let home = r"C:\Users\Jean Dupont";
        assert_eq!(
            replace_ignore_ascii_case(
                r"open c:\users\JEAN DUPONT\x and C:\Users\Jean Dupont",
                home,
                "~"
            ),
            r"open ~\x and ~"
        );
        assert_eq!(replace_ignore_ascii_case("Zoé zoé", "ZOé", "~"), "~ ~");
        assert_eq!(replace_ignore_ascii_case("abc", "", "~"), "abc");
        assert_eq!(replace_ignore_ascii_case("é", "éé", "~"), "é");
        // A longer name that only starts with the profile's is not cut.
        let jean = r"C:\Users\Jean";
        assert_eq!(
            replace_ignore_ascii_case(r"C:\Users\Jeanne\x C:\Users\jean\y", jean, "~"),
            r"C:\Users\Jeanne\x ~\y"
        );
        assert_eq!(
            replace_ignore_ascii_case(r"C:\Users\Jean: C:\Users\Jean", jean, "~"),
            "~: ~"
        );
    }

    /// The exact profile is skipped only where the name goes on; a comma, a semicolon, a
    /// closing bracket or a final full stop end it.
    #[test]
    fn the_exact_profile_ends_at_punctuation() {
        let home = r"C:\Users\Jean Dupont";
        assert_eq!(
            replace_ignore_ascii_case(
                r"in C:\Users\Jean Dupont, C:\Users\Jean Dupont; [C:\Users\Jean Dupont] {C:\Users\Jean Dupont} at C:\Users\Jean Dupont.",
                home,
                "~"
            ),
            "in ~, ~; [~] {~} at ~."
        );
        for goes_on in ["x", "é", "2", "_x", "-x", ".x", ".2"] {
            let s = format!("{home}{goes_on}");
            assert_eq!(replace_ignore_ascii_case(&s, home, "~"), s, "{s}");
        }
        // Other names that only start with the profile's: `&`, `@`, `}` and the rest of the
        // characters an account name may hold, followed by a letter or a digit.
        let jean = r"C:\Users\Jean";
        for other in [
            r"C:\Users\Jean&Marie\x",
            r"C:\Users\Jean@corp\x",
            r"C:\Users\Jean}x",
        ] {
            assert_eq!(
                replace_ignore_ascii_case(other, jean, "~"),
                other,
                "{other}"
            );
        }
        for c in "!#$%&'().@^{}~`".chars() {
            let s = format!("{jean}{c}x");
            assert_eq!(replace_ignore_ascii_case(&s, jean, "~"), s, "{s}");
        }
        // A name with a space, ended by `,` `;` `]` `)` `}` and a final full stop.
        assert_eq!(
            replace_ignore_ascii_case(
                &format!("{home}, {home}; [{home}] ({home}) {{{home}}} {home}."),
                home,
                "~"
            ),
            "~, ~; [~] (~) {~} ~."
        );
        assert_eq!(
            replace_ignore_ascii_case(&format!("{home}.\n{home}..x"), home, "~"),
            "~.\n~..x"
        );
    }

    /// The whole name goes before a colon; only `X:\Users\` after it is a next drive.
    #[test]
    fn windows_profile_names_go_whole_before_a_colon() {
        assert_eq!(redact_windows_profiles(r"C:\Users\Jean:x"), "~:x");
        assert_eq!(redact_windows_profiles(r"C:\Users\Jean: boom"), "~: boom");
        assert_eq!(
            redact_windows_profiles(r"C:\Users\JeanD:\Users\Zoé\y"),
            r"~~\y"
        );
        assert_eq!(redact_windows_profiles(r"C:\Users\D:\x"), r"~:\x");
        assert_eq!(redact_windows_profiles(r"C:\Users\D:\Users\x"), "~~");
    }

    /// The current profile `C:\Users\Jean` does not stop inside `C:\Users\Jeanne`.
    #[cfg(windows)]
    #[test]
    fn windows_current_profile_is_a_whole_name() {
        assert_eq!(
            redact_with_home(
                r"open C:\Users\Jeanne\x and C:\Users\Jean\y",
                Some(r"C:\Users\Jean"),
                2000
            ),
            r"open ~\x and ~\y"
        );
    }

    /// Windows: panic records and log tails hide the current profile exactly (`USERPROFILE`),
    /// a name with a space included.
    #[cfg(windows)]
    #[test]
    fn windows_redaction_uses_the_current_profile() {
        let profile = std::env::var("USERPROFILE").unwrap();
        let s = redact(&format!(
            "open {}\\AppData\\x failed",
            profile.to_ascii_uppercase()
        ));
        assert_eq!(s, r"open ~\AppData\x failed");
        let s = redact_with_home(
            r"read C:\Users\Jean Dupont\notes.txt",
            Some(r"C:\Users\Jean Dupont"),
            2000,
        );
        assert_eq!(s, r"read ~\notes.txt");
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
