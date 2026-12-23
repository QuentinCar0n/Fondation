//! Crashes, hangs and the like of this app (`CrashDiagnostics.swift`, `DiagnosticEvents.swift`):
//! one file per record, bounded. The app gives what its system reported: `ApplicationExitInfo` and
//! its own handler on Android, Windows Error Reporting and its own handler on Windows.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use chrono::DateTime;
use serde_json::{Value, json};

use super::redaction::{ReportUser, redact};
use crate::logic::fields::Fields;
use crate::logic::swift;

const MAX_CRASHES: usize = 50;
const MAX_EVENTS: usize = 100;
const MAX_DETAIL: usize = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DiagnosticKind {
    Crash,
    /// The app did not answer.
    Hang,
    CpuException,
    DiskWriteException,
    /// One day of figures.
    DailyMetrics,
}

const KINDS: [(DiagnosticKind, &str); 5] = [
    (DiagnosticKind::Crash, "crash"),
    (DiagnosticKind::Hang, "hang"),
    (DiagnosticKind::CpuException, "cpuException"),
    (DiagnosticKind::DiskWriteException, "diskWriteException"),
    (DiagnosticKind::DailyMetrics, "dailyMetrics"),
];

impl DiagnosticKind {
    pub(crate) fn wire(self) -> &'static str {
        KINDS.into_iter().find(|k| k.0 == self).map_or("", |k| k.1)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiagnosticRecord {
    /// `diagnostic_id`: the same report always has the same id.
    pub id: String,
    pub kind: DiagnosticKind,
    pub at_ms: i64,
    pub app_version: String,
    pub build: String,
    /// "SIGSEGV", "java.lang.IllegalStateException", "Hang 3.2 sec". No text of the user.
    pub summary: String,
    /// Top of the thread, the innermost first.
    pub frames: Vec<String>,
    /// The report of the system.
    pub detail: String,
    /// Who made it: `exit-info`, `wer`, `handler`, `metrickit`.
    pub source: String,
}

/// A name for a report that does not depend on the run: FNV-1a of its time in seconds and text.
#[uniffi::export]
pub fn diagnostic_id(at_ms: i64, detail: String) -> String {
    stable_id(&format!("{}|{detail}", at_ms.div_euclid(1000)))
}

fn stable_id(text: &str) -> String {
    let hash = text.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |h, b| {
        (h ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3)
    });
    format!("{hash:x}")
}

/// "2026-12-23T18:00:00Z".
pub(crate) fn iso(at_ms: i64) -> String {
    let t = DateTime::from_timestamp_millis(at_ms).unwrap_or_default();
    t.format("%Y-%m-%dT%H:%M:%SZ").to_string()
}

impl DiagnosticRecord {
    pub(crate) fn redacted(mut self, user: &ReportUser) -> Self {
        self.summary = redact(&self.summary, user);
        self.detail = redact(&self.detail, user);
        for f in &mut self.frames {
            *f = redact(f, user);
        }
        self
    }

    /// `date`: how the time is written.
    pub(crate) fn json(&self, date: Value) -> Value {
        json!({"id": self.id, "kind": self.kind.wire(), "timestamp": date,
            "appVersion": self.app_version, "build": self.build, "summary": self.summary,
            "frames": self.frames, "detail": self.detail, "source": self.source})
    }

    fn read(json: &str) -> Option<Self> {
        let o = swift::json_object(json)?;
        let f = Fields(&o);
        let kind = f.text("kind")?;
        Some(DiagnosticRecord {
            id: f.text("id")?,
            kind: KINDS.into_iter().find(|k| k.1 == kind)?.0,
            at_ms: f.int("timestamp")?,
            app_version: f.text("appVersion")?,
            build: f.text("build")?,
            summary: f.text("summary")?,
            frames: f.texts("frames")?,
            detail: f.text("detail")?,
            source: f.text("source")?,
        })
    }
}

/// The records kept on the device. Does disk I/O: off the main thread.
#[derive(uniffi::Object)]
pub struct DiagnosticRecords {
    folder: PathBuf,
    user: ReportUser,
}

fn load(folder: &Path) -> Vec<DiagnosticRecord> {
    let files = std::fs::read_dir(folder).into_iter().flatten().flatten();
    let mut all: Vec<_> = files
        .map(|f| f.path())
        .filter(|p| p.extension().is_some_and(|e| e == "json"))
        // A damaged file is skipped.
        .filter_map(|p| DiagnosticRecord::read(&std::fs::read_to_string(p).ok()?))
        .collect();
    all.sort_by(|a, b| b.at_ms.cmp(&a.at_ms).then_with(|| a.id.cmp(&b.id)));
    all
}

impl DiagnosticRecords {
    fn sub(&self, crashes: bool) -> PathBuf {
        self.folder.join(if crashes { "crashes" } else { "events" })
    }

    pub(crate) fn user(&self) -> &ReportUser {
        &self.user
    }

    pub(crate) fn sent_file(&self) -> PathBuf {
        self.folder.join("uploaded.json")
    }
}

#[uniffi::export]
impl DiagnosticRecords {
    /// `data_dir`: the folder given to `FondationClient`.
    #[uniffi::constructor]
    pub fn new(data_dir: String, user: ReportUser) -> Arc<Self> {
        Arc::new(DiagnosticRecords {
            folder: Path::new(&data_dir).join("diagnostics"),
            user,
        })
    }

    /// Adds the records not known yet, redacted, and forgets the oldest ones past 50 crashes and
    /// 100 others. How many were new.
    pub fn save(&self, records: Vec<DiagnosticRecord>) -> u32 {
        let mut added = 0;
        for r in records {
            let folder = self.sub(r.kind == DiagnosticKind::Crash);
            let path = folder.join(format!("{}.json", safe_name(&r.id)));
            if path.exists() || std::fs::create_dir_all(&folder).is_err() {
                continue;
            }
            let mut r = r.redacted(&self.user);
            if r.kind != DiagnosticKind::Crash {
                r.detail = cut(&r.detail, MAX_DETAIL);
            }
            let text = r.json(r.at_ms.into()).to_string();
            let part = path.with_extension("part");
            if std::fs::write(&part, text).is_ok() && std::fs::rename(&part, &path).is_ok() {
                added += 1;
            }
        }
        for (crashes, max) in [(true, MAX_CRASHES), (false, MAX_EVENTS)] {
            let folder = self.sub(crashes);
            for old in load(&folder).into_iter().skip(max) {
                let _ = std::fs::remove_file(folder.join(format!("{}.json", safe_name(&old.id))));
            }
        }
        added
    }

    /// The newest first.
    pub fn crashes(&self) -> Vec<DiagnosticRecord> {
        load(&self.sub(true))
    }

    pub fn events(&self) -> Vec<DiagnosticRecord> {
        load(&self.sub(false))
    }

    pub fn clear(&self) {
        for crashes in [true, false] {
            let _ = std::fs::remove_dir_all(self.sub(crashes));
        }
    }
}

/// At most `limit` bytes, the mark included, without cutting a character.
pub(crate) fn cut(text: &str, limit: usize) -> String {
    const MARK: &str = "...[cut]";
    if text.len() <= limit {
        return text.into();
    }
    let room = limit - MARK.len();
    let mut out = String::with_capacity(limit);
    for c in unicode_segmentation::UnicodeSegmentation::graphemes(text, true) {
        if out.len() + c.len() > room {
            break;
        }
        out.push_str(c);
    }
    out + MARK
}

/// A file name without separators nor dots around it.
pub(crate) fn safe_name(s: &str) -> String {
    let clean: String = s
        .chars()
        .map(|c| match c {
            '-' | '_' | '.' => c,
            c if swift::is_letter(c) || swift::is_number(c) => c,
            _ => '_',
        })
        .collect();
    match clean.trim_matches('.') {
        "" => "file".into(),
        name => name.into(),
    }
}

/// "Copy report": every crash as text. The user reads it before sharing it.
#[uniffi::export]
pub fn crash_report_text(
    crashes: Vec<DiagnosticRecord>,
    app_version: String,
    build: String,
) -> String {
    let header = format!("Fondation {app_version} ({build})");
    if crashes.is_empty() {
        return format!("{header}\nNo crashes recorded.");
    }
    let mut blocks = vec![header];
    blocks.extend(crashes.into_iter().map(|r| {
        let title = format!(
            "--- {} · {} ({}) · {} ---",
            iso(r.at_ms),
            r.app_version,
            r.build,
            r.source
        );
        let mut lines = vec![title, r.summary];
        lines.extend(r.frames.iter().map(|f| format!("  {f}")));
        lines.push(r.detail);
        lines.join("\n")
    }));
    blocks.join("\n\n")
}

/// The name of a signal, for a native crash.
#[uniffi::export]
pub fn signal_name(signal: i32) -> String {
    match signal {
        4 => "SIGILL",
        5 => "SIGTRAP",
        6 => "SIGABRT",
        8 => "SIGFPE",
        9 => "SIGKILL",
        10 => "SIGBUS",
        11 => "SIGSEGV",
        n => return format!("Signal {n}"),
    }
    .into()
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn record(id: &str, kind: DiagnosticKind, at_ms: i64) -> DiagnosticRecord {
        DiagnosticRecord {
            id: id.into(),
            kind,
            at_ms,
            app_version: "1".into(),
            build: "1".into(),
            summary: "SIGSEGV at /Users/alice/x".into(),
            frames: vec!["/Users/alice/lib +0x1".into()],
            detail: r#"{"procPath":"/Users/alice/App"}"#.into(),
            source: "handler".into(),
        }
    }
    pub(crate) fn store() -> (Arc<DiagnosticRecords>, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let user = ReportUser::default();
        (
            DiagnosticRecords::new(dir.path().to_string_lossy().into(), user),
            dir,
        )
    }

    #[test]
    fn save_deduplicates_and_keeps_the_newest() {
        let (s, dir) = store();
        let crash = |i: i64| record(&format!("r{i}"), DiagnosticKind::Crash, 1000 + i);
        assert_eq!(s.save(vec![crash(1), crash(2)]), 2);
        assert_eq!(s.save(vec![crash(2)]), 0);
        let ids: Vec<_> = s.crashes().into_iter().map(|r| r.id).collect();
        assert_eq!(ids, ["r2", "r1"]);
        s.save((3..60).map(crash).collect());
        assert_eq!(s.crashes().len(), MAX_CRASHES);
        assert_eq!(s.crashes()[0].id, "r59");
        std::fs::write(dir.path().join("diagnostics/crashes/broken.json"), "{").unwrap();
        assert_eq!(s.crashes().len(), MAX_CRASHES);
        let hang = |i: i64| record(&format!("e{i}"), DiagnosticKind::Hang, i);
        s.save((0..110).map(hang).collect());
        assert_eq!(s.events().len(), MAX_EVENTS);
        assert_eq!(s.events()[0].id, "e109");
        s.clear();
        assert!(s.crashes().is_empty() && s.events().is_empty());
    }

    #[test]
    fn records_are_redacted_before_they_are_kept() {
        let (s, dir) = store();
        s.save(vec![record("c/1", DiagnosticKind::Crash, 0)]);
        let text = std::fs::read_to_string(dir.path().join("diagnostics/crashes/c_1.json"));
        assert!(!text.unwrap().contains("alice"));
        assert_eq!(s.crashes()[0].frames, ["~/lib +0x1"]);
    }

    #[test]
    fn report_lists_every_crash() {
        let text = |list| crash_report_text(list, "0.1.0".into(), "10099".into());
        assert_eq!(
            text(vec![record("a", DiagnosticKind::Crash, 0)]),
            "Fondation 0.1.0 (10099)\n\n--- 1970-01-01T00:00:00Z · 1 (1) · handler ---\nSIGSEGV at /Users/alice/x\n  /Users/alice/lib +0x1\n{\"procPath\":\"/Users/alice/App\"}"
        );
        assert!(text(vec![]).ends_with("\nNo crashes recorded."));
        assert_eq!(signal_name(11), "SIGSEGV");
        assert_eq!(signal_name(31), "Signal 31");
    }

    /// Written from `stableID` and `safeName`: the values of FNV-1a.
    #[test]
    fn ids_and_names() {
        assert_eq!(stable_id(""), "cbf29ce484222325");
        assert_eq!(stable_id("a"), "af63dc4c8601ec8c");
        assert_eq!(diagnostic_id(1999, "x".into()), stable_id("1|x"));
        assert_eq!(safe_name("../daemon.json"), "_daemon.json");
        assert_eq!(safe_name("..."), "file");
        assert_eq!(cut("short", 64), "short");
        let c = cut(&"é".repeat(50), 21);
        assert_eq!(c, "éééééé...[cut]");
    }
}
