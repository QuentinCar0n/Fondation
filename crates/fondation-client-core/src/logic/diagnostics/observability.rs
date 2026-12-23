//! Settings > Diagnostics of the machine: its traces, where it exports them, and its processes
//! (`FondationAPI+Observability.swift`, `FondationAPI+SettingsExtras.swift`).

use std::sync::Arc;

use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

use crate::client::FondationClient;
use crate::logic::calls::{Answer, DaemonCalls};
use crate::logic::drivers::job;
use crate::logic::fields::Fields;
use crate::logic::swift;

const TIMEOUT_MS: u64 = 20_000;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct OtlpEndpoint {
    pub url: Option<String>,
    /// `environment`: set by `variable` on the machine, not here. Else `settings`.
    pub source: Option<String>,
    pub variable: Option<String>,
    pub enabled: bool,
}

/// Empty: not set.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct OtlpSettings {
    pub otlp_traces_url: String,
    pub otlp_metrics_url: String,
    pub otlp_logs_url: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct Observability {
    pub logs_directory_path: String,
    pub trace_file_path: String,
    pub local_tracing_enabled: bool,
    pub slow_span_threshold_ms: i64,
    pub traces: OtlpEndpoint,
    pub metrics: OtlpEndpoint,
    pub logs: OtlpEndpoint,
    pub settings: OtlpSettings,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct TraceSpan {
    pub name: String,
    pub count: i64,
    pub failure_count: i64,
    pub average_duration_ms: f64,
    pub max_duration_ms: f64,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct TraceFailure {
    pub name: String,
    pub cause: String,
    pub duration_ms: Option<f64>,
    pub ended_at: Option<String>,
    pub count: Option<i64>,
    pub last_seen_at: Option<String>,
    pub trace_id: String,
    pub span_id: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct SlowSpan {
    pub name: String,
    pub duration_ms: f64,
    pub ended_at: String,
    pub trace_id: String,
    pub span_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct TraceLogEvent {
    pub span_name: String,
    pub level: String,
    pub message: String,
    pub seen_at: String,
    pub trace_id: String,
    pub span_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct TraceReadError {
    pub kind: String,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct TraceDiagnostics {
    pub trace_file_path: String,
    pub record_count: i64,
    pub parse_error_count: i64,
    pub failure_count: i64,
    pub slow_span_threshold_ms: i64,
    pub slow_span_count: i64,
    pub log_level_counts: std::collections::HashMap<String, i64>,
    pub top_spans_by_count: Vec<TraceSpan>,
    pub slowest_spans: Vec<SlowSpan>,
    pub common_failures: Vec<TraceFailure>,
    pub latest_failures: Vec<TraceFailure>,
    pub latest_warning_and_error_logs: Vec<TraceLogEvent>,
    pub error: Option<TraceReadError>,
}

/// The result of "Test".
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum OtlpCheck {
    Accepted { latency_ms: f64 },
    Rejected { status: u16 },
    Unreachable { timed_out: bool },
    Invalid { detail: String },
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct MachineProcess {
    pub pid: u32,
    pub ppid: u32,
    pub cpu: f64,
    pub rss_kb: u64,
    pub elapsed: String,
    pub command: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct MachineProcesses {
    pub server_pid: u32,
    pub processes: Vec<MachineProcess>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct ResourceSample {
    pub t_ms: i64,
    pub cpu: f64,
    pub rss_kb: u64,
    pub processes: i64,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct ResourceHistory {
    pub interval_secs: i64,
    pub window_secs: i64,
    pub samples: Vec<ResourceSample>,
}

fn save_error(a: &Answer) -> Option<String> {
    if a.status == 200 {
        return None;
    }
    let o = swift::json_object(&a.body).unwrap_or_default();
    let detail = Fields(&o).text("detail");
    Some(detail.unwrap_or("Could not save the settings.".into()))
}

fn signal_error(a: Answer) -> Option<String> {
    match a.status {
        200 => None,
        0 => Some("Could not confirm signal".into()),
        _ => Some(a.body),
    }
}

fn check(a: &Answer) -> OtlpCheck {
    let Some(o) = swift::json_object(&a.body).filter(|_| a.status != 0) else {
        return OtlpCheck::Unreachable { timed_out: false };
    };
    let f = Fields(&o);
    if a.status != 200 {
        return OtlpCheck::Invalid {
            detail: f.text("detail").unwrap_or_default(),
        };
    }
    match f.text("_tag").as_deref() {
        Some("Accepted") => OtlpCheck::Accepted {
            latency_ms: f.number("latency_ms").unwrap_or(0.0),
        },
        Some("Rejected") => OtlpCheck::Rejected {
            status: f.int("status").and_then(|s| s.try_into().ok()).unwrap_or(0),
        },
        _ => OtlpCheck::Unreachable {
            timed_out: f.flag("timed_out").unwrap_or(false),
        },
    }
}

async fn get<T: DeserializeOwned>(
    client: &Arc<FondationClient>,
    path: impl Into<String>,
) -> Option<T> {
    let path = path.into();
    let ask = job(client, |c| async move {
        c.call("GET", path, None, TIMEOUT_MS).await
    });
    let a = ask.await.filter(|a| a.status == 200)?;
    serde_json::from_str(&a.body).ok()
}

async fn send(
    client: &Arc<FondationClient>,
    method: &'static str,
    path: impl Into<String>,
    body: Value,
) -> Answer {
    let (path, body) = (path.into(), Some(body.to_string()));
    let ask = job(client, |c| async move {
        c.call(method, path, body, TIMEOUT_MS).await
    });
    ask.await.unwrap_or_default()
}

/// `None`: no answer, or an older machine.
#[uniffi::export]
impl FondationClient {
    pub async fn observability(self: Arc<Self>) -> Option<Observability> {
        get(&self, "/api/observability").await
    }

    pub async fn trace_diagnostics(self: Arc<Self>) -> Option<TraceDiagnostics> {
        get(&self, "/api/diagnostics/traces").await
    }

    pub async fn machine_processes(self: Arc<Self>) -> Option<MachineProcesses> {
        get(&self, "/api/diagnostics/processes").await
    }

    pub async fn resource_history(self: Arc<Self>, window_secs: u32) -> Option<ResourceHistory> {
        let path = format!("/api/diagnostics/resources?window_secs={window_secs}");
        get(&self, path).await
    }

    /// `signal`: `SIGINT` or `SIGKILL`, to a process under the service. The error, or none.
    pub async fn signal_process(self: Arc<Self>, pid: u32, signal: String) -> Option<String> {
        let path = format!("/api/diagnostics/processes/{pid}/signal");
        signal_error(send(&self, "POST", path, json!({"signal": signal})).await)
    }

    /// The error to show, or none.
    pub async fn save_otlp_settings(self: Arc<Self>, settings: OtlpSettings) -> Option<String> {
        let body = json!({"otlp_traces_url": settings.otlp_traces_url,
            "otlp_metrics_url": settings.otlp_metrics_url,
            "otlp_logs_url": settings.otlp_logs_url});
        save_error(&send(&self, "PUT", "/api/observability/settings", body).await)
    }

    /// `signal`: `traces`, `metrics` or `logs`.
    pub async fn check_otlp(self: Arc<Self>, signal: String, url: String) -> OtlpCheck {
        let body = json!({"signal": signal, "url": url});
        check(&send(&self, "POST", "/api/observability/check", body).await)
    }
}

/// Written from `FondationAPI+Observability.swift`.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_check_has_four_results() {
        let c = |s, b: &str| check(&Answer::new(s, b));
        assert_eq!(
            c(200, r#"{"_tag":"Accepted","latency_ms":12.5}"#),
            OtlpCheck::Accepted { latency_ms: 12.5 }
        );
        assert_eq!(
            c(200, r#"{"_tag":"Rejected","status":404}"#),
            OtlpCheck::Rejected { status: 404 }
        );
        let unreachable = |timed_out| OtlpCheck::Unreachable { timed_out };
        assert_eq!(
            c(200, r#"{"_tag":"Unreachable","timed_out":true}"#),
            unreachable(true)
        );
        assert_eq!(c(0, ""), unreachable(false));
        assert_eq!(c(502, "<html>"), unreachable(false));
        assert_eq!(
            c(400, r#"{"detail":"Not a URL"}"#),
            OtlpCheck::Invalid {
                detail: "Not a URL".into()
            }
        );
    }

    #[test]
    fn settings_and_signal_errors() {
        let e = |s, b: &str| save_error(&Answer::new(s, b));
        assert_eq!(e(200, ""), None);
        assert_eq!(e(400, r#"{"detail":"Bad"}"#).as_deref(), Some("Bad"));
        assert_eq!(e(0, "").as_deref(), Some("Could not save the settings."));
        let g = |s, b: &str| signal_error(Answer::new(s, b));
        assert_eq!(g(200, "ok"), None);
        assert_eq!(g(403, "Not a child").as_deref(), Some("Not a child"));
        assert_eq!(g(0, "").as_deref(), Some("Could not confirm signal"));
    }
}
