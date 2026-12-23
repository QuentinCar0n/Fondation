//! "Share crash reports" (`DiagnosticsSharing.swift`): off unless the user turns it on, and only to
//! the address the build names. No id of the device, no account, no text of a thread.

use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};

use super::records::{DiagnosticRecord, DiagnosticRecords, cut, iso};
use crate::client::FondationClient;
use crate::logic::swift;

const BATCH: usize = 25;
const TIMEOUT: Duration = Duration::from_secs(30);
/// What the account service takes for one report.
const MAX_SUMMARY: usize = 1024;
const MAX_DETAIL: usize = 64 * 1024;
const MAX_FRAMES: usize = 32;
const MAX_FRAME: usize = 256;
const SENT_KEPT: usize = 1000;

/// The address of a build, when it can be used: https, or http on this machine for a test. None:
/// nothing is ever sent, and the switch says that sharing is not available in this build.
#[uniffi::export]
pub fn diagnostics_upload_url(configured: Option<String>) -> Option<String> {
    let text = configured?;
    let text = swift::trim(&text);
    let url = reqwest::Url::parse(text).ok()?;
    let host = url.host_str().filter(|h| !h.is_empty())?;
    let local = matches!(host, "127.0.0.1" | "localhost" | "[::1]");
    match url.scheme() {
        "https" => Some(text.into()),
        "http" if local => Some(text.into()),
        _ => None,
    }
}

/// The app that made the records.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReportApp {
    /// `android` or `windows`.
    pub platform: String,
    /// "15.0.0".
    pub os_version: String,
    pub app_version: String,
    pub build: String,
}

fn report(r: &DiagnosticRecord) -> Value {
    let frames: Vec<_> = r
        .frames
        .iter()
        .take(MAX_FRAMES)
        .map(|f| cut(f, MAX_FRAME))
        .collect();
    json!({"id": r.id, "kind": r.kind.wire(), "timestamp": iso(r.at_ms),
        "appVersion": r.app_version, "build": r.build, "summary": cut(&r.summary, MAX_SUMMARY),
        "frames": frames, "detail": cut(&r.detail, MAX_DETAIL)})
}

fn payload(app: &ReportApp, reports: &[Value]) -> String {
    json!({"schema": 1, "platform": app.platform, "osVersion": app.os_version,
        "appVersion": app.app_version, "build": app.build, "reports": reports})
    .to_string()
}

/// What the server said.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Verdict {
    Taken,
    /// It will refuse the same reports again: they are dropped, or they would block the others.
    Refused,
    /// Later: at the next launch.
    Wait,
}

fn verdict(status: u16, body: &str) -> Verdict {
    match status {
        200..300 => Verdict::Taken,
        // The service does not know Android and Windows yet. Keep the reports until it does.
        400 if body.contains("Unknown platform.") => Verdict::Wait,
        400 | 413 | 415 | 422 => Verdict::Refused,
        _ => Verdict::Wait,
    }
}

/// Sends what was not sent. How many reports were taken.
async fn upload<F: Future<Output = Verdict>>(
    records: &DiagnosticRecords,
    app: &ReportApp,
    send: impl Fn(String) -> F,
) -> u32 {
    let file = records.sent_file();
    let mut sent: BTreeSet<String> = std::fs::read_to_string(&file)
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_default();
    let mut waiting: Vec<DiagnosticRecord> = records.crashes();
    waiting.extend(records.events());
    waiting.retain(|r| !sent.contains(&r.id));
    let mut taken = 0;
    for batch in waiting.chunks(BATCH) {
        let reports: Vec<_> = batch
            .iter()
            .map(|r| report(&r.clone().redacted(records.user())))
            .collect();
        match send(payload(app, &reports)).await {
            Verdict::Taken => taken += batch.len() as u32,
            Verdict::Refused => {}
            Verdict::Wait => break,
        }
        sent.extend(batch.iter().map(|r| r.id.clone()));
        let kept: Vec<_> = sent
            .iter()
            .skip(sent.len().saturating_sub(SENT_KEPT))
            .collect();
        if let Ok(text) = serde_json::to_string(&kept) {
            let _ = std::fs::write(&file, text);
        }
    }
    taken
}

#[uniffi::export]
impl FondationClient {
    /// Sends the records not sent yet. Call it 5 s after the launch, after new records, and when
    /// the user turns the switch on: only with the setting `diagnostics.shareCrashReports` on, one
    /// call at a time. `url`: of `diagnostics_upload_url`. How many were taken.
    ///
    /// This does not go to the machine, and carries no credential nor cookie.
    pub async fn upload_diagnostics(
        &self,
        records: Arc<DiagnosticRecords>,
        app: ReportApp,
        url: String,
    ) -> u32 {
        let Some(url) = diagnostics_upload_url(Some(url)) else {
            return 0;
        };
        let work = async move {
            let client = reqwest::Client::builder().timeout(TIMEOUT).build();
            let Ok(client) = client else { return Ok(0) };
            let send = |body: String| {
                let call = client
                    .post(&url)
                    .header("Content-Type", "application/json")
                    .body(body);
                async move {
                    match call.send().await {
                        Ok(r) => {
                            let status = r.status().as_u16();
                            verdict(status, &r.text().await.unwrap_or_default())
                        }
                        Err(_) => Verdict::Wait,
                    }
                }
            };
            Ok(upload(&records, &app, send).await)
        };
        self.run(work).await.unwrap_or(0)
    }
}

#[cfg(test)]
mod tests {
    use super::super::records::DiagnosticKind;
    use super::super::records::tests::{record, store};
    use super::*;
    use std::sync::Mutex;

    fn app() -> ReportApp {
        ReportApp {
            platform: "android".into(),
            os_version: "15.0.0".into(),
            app_version: "1".into(),
            build: "2".into(),
        }
    }

    #[test]
    fn only_https_or_loopback_urls_are_accepted() {
        let ok = |u: &str| diagnostics_upload_url(Some(u.into())).is_some();
        assert!(ok("https://diag.example.com/v1/reports"));
        assert!(ok("http://127.0.0.1:8080/r") && ok("http://[::1]:1/r"));
        for bad in ["http://diag.example.com/r", "", "file:///etc/passwd"] {
            assert!(!ok(bad), "{bad}");
        }
        assert_eq!(diagnostics_upload_url(None), None);
    }

    #[tokio::test]
    async fn pending_reports_are_sent_once_in_batches() {
        let (s, _dir) = store();
        let mut all: Vec<_> = (0..30)
            .map(|i| record(&format!("c{i}"), DiagnosticKind::Crash, i))
            .collect();
        all.push(record("e1", DiagnosticKind::Hang, 0));
        s.save(all);
        let bodies = Mutex::new(vec![]);
        let send = |b: String| {
            bodies.lock().unwrap().push(b);
            async { Verdict::Taken }
        };
        assert_eq!(upload(&s, &app(), send).await, 31);
        assert_eq!(upload(&s, &app(), send).await, 0);
        let bodies = bodies.lock().unwrap();
        assert_eq!(bodies.len(), 2);
        assert!(!bodies[0].contains("alice"));
        let first: Value = serde_json::from_str(&bodies[0]).unwrap();
        assert_eq!(
            (&first["schema"], &first["platform"]),
            (&json!(1), &json!("android"))
        );
        assert_eq!(first["reports"].as_array().unwrap().len(), BATCH);
        assert_eq!(first["reports"][0]["timestamp"], "1970-01-01T00:00:00Z");
    }

    #[tokio::test]
    async fn a_refusal_for_good_drops_the_batch_and_the_others_keep_it() {
        let (s, _dir) = store();
        s.save(vec![record("e1", DiagnosticKind::Hang, 0)]);
        for (status, body) in [(0, ""), (429, ""), (404, ""), (400, "Unknown platform.")] {
            let answer = verdict(status, body);
            assert_eq!(answer, Verdict::Wait);
            assert_eq!(upload(&s, &app(), |_| async { answer }).await, 0);
        }
        assert_eq!(upload(&s, &app(), |_| async { verdict(413, "") }).await, 0);
        // Dropped: nothing is left.
        assert_eq!(upload(&s, &app(), |_| async { Verdict::Taken }).await, 0);
    }

    #[test]
    fn reports_stay_within_the_server_limits() {
        let huge = "é".repeat(100_000);
        let r = DiagnosticRecord {
            summary: huge.clone(),
            frames: vec![huge.clone(); 50],
            detail: huge,
            ..record("c", DiagnosticKind::Crash, 0)
        };
        let v = report(&r);
        let len = |v: &Value| v.as_str().unwrap().len();
        assert!(len(&v["detail"]) <= MAX_DETAIL && len(&v["summary"]) <= MAX_SUMMARY);
        let frames = v["frames"].as_array().unwrap();
        assert_eq!(frames.len(), MAX_FRAMES);
        assert!(frames.iter().all(|f| len(f) <= MAX_FRAME));
        assert!(v["detail"].as_str().unwrap().ends_with("...[cut]"));
    }
}
