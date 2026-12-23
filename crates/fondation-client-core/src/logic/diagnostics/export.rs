//! "Export diagnostics" (`DiagnosticsExport.swift`): one zip the user reads and shares. Everything
//! in it is redacted.

use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use std::sync::Arc;

use serde_json::{Value, json};

use super::client_log::ClientLogEntry;
use super::records::{DiagnosticRecords, iso, safe_name};
use super::redaction::redact;
use super::sharing::ReportApp;
use super::zip::zip;
use crate::client::FondationClient;
use crate::logic::calls::DaemonCalls;
use crate::logic::drivers::job;

const TAIL_BYTES: u64 = 256 * 1024;

const README: &str = "Fondation diagnostics export

This zip holds the crash, hang and performance reports of this device, the recent failures \
the app logged (operation and error kind only), the end of the relay connection log, and \
when available the Fondation server's panic reports and the end of its logs.

It never holds your messages, threads, files or credentials. Paths under your home folder \
are shown as ~, your user name and e-mail addresses are replaced, and anything that looks \
like a token is removed. Read it before you share it.";

/// A text added under `logs/`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReportAttachment {
    /// `support-summary.txt`, `daemon-diagnostics.json`, `fondationd.log`.
    pub name: String,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiagnosticsExport {
    /// "Fondation-diagnostics-2026-12-23T18-00-00Z.zip".
    pub file_name: String,
    /// The app writes it in its cache and opens the share sheet.
    pub zip: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiagnosticsExportOptions {
    pub app: ReportApp,
    /// The setting `diagnostics.shareCrashReports`.
    pub shares_crash_reports: bool,
    /// This build has an upload address.
    pub upload_configured: bool,
    pub now_ms: i64,
}

fn files(
    records: &DiagnosticRecords,
    log: &[ClientLogEntry],
    attachments: Vec<ReportAttachment>,
    o: &DiagnosticsExportOptions,
) -> Vec<(String, Vec<u8>)> {
    let pretty = |v: &Value| serde_json::to_vec_pretty(v).unwrap_or_default();
    let (crashes, events) = (records.crashes(), records.events());
    let names: Vec<_> = attachments.iter().map(|a| safe_name(&a.name)).collect();
    let manifest = json!({"generatedAt": iso(o.now_ms), "platform": o.app.platform,
        "osVersion": o.app.os_version, "appVersion": o.app.app_version, "build": o.app.build,
        "shareCrashReports": o.shares_crash_reports, "uploadConfigured": o.upload_configured,
        "crashCount": crashes.len(), "eventCount": events.len(), "clientLogCount": log.len(),
        "attachments": names});
    let mut out = vec![("manifest.json".to_string(), pretty(&manifest))];
    for (folder, list) in [("crashes", crashes), ("events", events)] {
        out.extend(list.into_iter().map(|r| {
            let r = r.redacted(records.user());
            let name = format!("{folder}/{}.json", safe_name(&r.id));
            (name, pretty(&r.json(iso(r.at_ms).into())))
        }));
    }
    let log: Vec<_> = log.iter().map(ClientLogEntry::json).collect();
    out.push(("client-log.json".into(), pretty(&log.into())));
    for (a, name) in attachments.into_iter().zip(names) {
        let text = redact(&a.text, records.user());
        out.push((format!("logs/{name}"), text.into_bytes()));
    }
    out.push(("README.txt".into(), README.into()));
    out
}

/// Reads the disk: off the main thread. `None`: too large for a zip.
#[uniffi::export]
pub fn export_diagnostics(
    records: Arc<DiagnosticRecords>,
    log: Vec<ClientLogEntry>,
    attachments: Vec<ReportAttachment>,
    options: DiagnosticsExportOptions,
) -> Option<DiagnosticsExport> {
    let name = format!(
        "Fondation-diagnostics-{}",
        iso(options.now_ms).replace(':', "-")
    );
    let files: Vec<_> = files(&records, &log, attachments, &options)
        .into_iter()
        .map(|(path, data)| (format!("{name}/{path}"), data))
        .collect();
    Some(DiagnosticsExport {
        zip: zip(&files)?,
        file_name: format!("{name}.zip"),
    })
}

/// The last 256 KiB of a log, from the start of a line. `None`: it cannot be read.
#[uniffi::export]
pub fn log_tail(path: String) -> Option<String> {
    tail(Path::new(&path), TAIL_BYTES)
}

fn tail(path: &Path, max: u64) -> Option<String> {
    let mut f = std::fs::File::open(path).ok()?;
    let size = f.metadata().ok()?.len();
    let start = size.saturating_sub(max);
    f.seek(SeekFrom::Start(start)).ok()?;
    let mut data = vec![];
    f.take(max).read_to_end(&mut data).ok()?;
    let text = String::from_utf8_lossy(&data);
    Some(match text.split_once('\n') {
        Some((_, rest)) if start > 0 => rest.into(),
        _ => text.into(),
    })
}

#[uniffi::export]
impl FondationClient {
    /// The panics and the end of the logs of the machine, already redacted there. `None`: no
    /// answer, or an older machine.
    pub async fn machine_diagnostics(self: Arc<Self>) -> Option<ReportAttachment> {
        let path = "/api/diagnostics/export".to_string();
        let answer = job(
            &self,
            |c| async move { c.call("GET", path, None, 10_000).await },
        )
        .await?;
        (answer.status == 200).then(|| ReportAttachment {
            name: "daemon-diagnostics.json".into(),
            text: answer.body,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::super::client_log::ClientLogCategory;
    use super::super::records::DiagnosticKind;
    use super::super::records::tests::{record, store};
    use super::*;
    use crate::logic::files::{ArchiveContent, ArchiveFile};

    fn options() -> DiagnosticsExportOptions {
        DiagnosticsExportOptions {
            app: ReportApp {
                platform: "windows".into(),
                os_version: "10.0.26100".into(),
                app_version: "1".into(),
                build: "1".into(),
            },
            shares_crash_reports: false,
            upload_configured: false,
            now_ms: 0,
        }
    }

    #[test]
    fn the_zip_holds_redacted_reports_and_logs() {
        let (s, _dir) = store();
        s.save(vec![record("c/1", DiagnosticKind::Crash, 0)]);
        let log = vec![ClientLogEntry {
            at_ms: 0,
            category: ClientLogCategory::Network,
            is_error: true,
            operation: "GET /api/x".into(),
            detail: "HTTP 500".into(),
        }];
        let attachment = ReportAttachment {
            name: "../daemon.json".into(),
            text: "token=abc /Users/alice/y".into(),
        };
        let out = export_diagnostics(s, log, vec![attachment], options()).unwrap();
        assert_eq!(
            out.file_name,
            "Fondation-diagnostics-1970-01-01T00-00-00Z.zip"
        );
        // Read back by the reader of the file previews.
        let zip = ArchiveFile::open(out.zip, false).unwrap();
        let read = |name: &str| {
            let path = format!("Fondation-diagnostics-1970-01-01T00-00-00Z/{name}");
            match zip.open_entry(path) {
                ArchiveContent::Text { text } => text,
                other => panic!("{name}: {other:?}"),
            }
        };
        assert!(read("README.txt").starts_with("Fondation diagnostics export\n\nThis zip holds"));
        assert_eq!(read("logs/_daemon.json"), "token=[redacted] ~/y");
        assert!(!read("crashes/c_1.json").contains("alice"));
        let manifest: Value = serde_json::from_str(&read("manifest.json")).unwrap();
        assert_eq!(
            (&manifest["crashCount"], &manifest["clientLogCount"]),
            (&json!(1), &json!(1))
        );
        assert_eq!(manifest["attachments"], json!(["_daemon.json"]));
        assert!(read("client-log.json").contains(r#""category": "network""#));
    }

    /// Another reader, when there is one.
    #[test]
    #[ignore = "needs python3"]
    fn python_reads_the_zip() {
        let (s, dir) = store();
        let out = export_diagnostics(s, vec![], vec![], options()).unwrap();
        let path = dir.path().join("a.zip");
        std::fs::write(&path, out.zip).unwrap();
        let status = std::process::Command::new("python3")
            .args(["-I", "-m", "zipfile", "-t"])
            .arg(path)
            .status();
        assert!(status.unwrap().success());
    }

    #[test]
    fn tail_starts_at_a_line() {
        let dir = tempfile::tempdir().unwrap();
        let f = dir.path().join("a.log");
        let text: String = (0..100).map(|i| format!("line {i}\n")).collect();
        std::fs::write(&f, &text).unwrap();
        let t = tail(&f, 40).unwrap();
        assert!(t.starts_with("line ") && t.ends_with("line 99\n") && t.len() < 40);
        assert_eq!(tail(&f, 1 << 20).unwrap(), text);
        assert_eq!(tail(&dir.path().join("none"), 40), None);
    }
}
