//! Tracing and OpenTelemetry export.
//!
//! A `tracing` layer records every closed span of the daemon to
//! `<data_dir>/logs/server.trace.ndjson` (one JSON object per line, rotated at 10 MB), with the
//! warnings and errors logged inside it. Settings > Diagnostics reads that file back
//! (`GET /api/diagnostics/traces`): failures, slow spans, span logs and top span names.
//!
//! When an OTLP HTTP endpoint is set (Settings, `FONDATION_OTLP_{TRACES,METRICS,LOGS}_URL`, or the
//! standard `OTEL_EXPORTER_OTLP_*_ENDPOINT`), the same spans, logs and span counters are sent as
//! OTLP/HTTP JSON. Endpoints are read at start: "Restart the server to apply".
//!
//! Privacy: only allow-listed span fields are kept (route templates, never paths with ids),
//! messages are scrubbed of anything that looks like a token, and no request or response body
//! is ever recorded. No health data reaches a span.

use std::collections::{BTreeMap, HashMap};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::extract::{MatchedPath, Request, State};
use axum::http::StatusCode;
use axum::middleware::Next;
use axum::response::Response;
use axum::routing::{get, post, put};
use axum::{Json, Router};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tracing::field::{Field, Visit};
use tracing::span::{Attributes, Id, Record};
use tracing::{Event, Level, Subscriber};
use tracing_subscriber::layer::{Context, Layer};
use tracing_subscriber::registry::LookupSpan;

use crate::CoreRuntime;

pub const TRACE_FILE: &str = "server.trace.ndjson";
pub const SLOW_SPAN_THRESHOLD_MS: u64 = 1000;
const MAX_TRACE_FILE_BYTES: u64 = 10 * 1024 * 1024;
const SETTINGS_FILE: &str = "observability.json";
const MAX_FIELD_LEN: usize = 200;
const MAX_MESSAGE_LEN: usize = 2000;

/// Span and event fields that may leave the process. Everything else is dropped.
const ALLOWED_FIELDS: &[&str] = &[
    "method",
    "route",
    "status",
    "server",
    "provider",
    "signal",
    "outcome",
    "kind",
    "duration_ms",
    "count",
    "error_kind",
];

// ── Settings ──

/// `ObservabilitySettings`: empty string = export off.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ObservabilitySettings {
    #[serde(default)]
    pub otlp_traces_url: String,
    #[serde(default)]
    pub otlp_metrics_url: String,
    #[serde(default)]
    pub otlp_logs_url: String,
}

pub fn load_settings(data_dir: &Path) -> ObservabilitySettings {
    std::fs::read(data_dir.join(SETTINGS_FILE))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

pub fn save_settings(data_dir: &Path, s: &ObservabilitySettings) -> std::io::Result<()> {
    std::fs::create_dir_all(data_dir)?;
    std::fs::write(
        data_dir.join(SETTINGS_FILE),
        serde_json::to_vec_pretty(s).unwrap_or_default(),
    )
}

/// One OTLP endpoint as it runs: where it came from, and the variable that set it.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct Endpoint {
    pub url: Option<String>,
    /// "environment" | "settings"
    pub source: Option<&'static str>,
    pub variable: Option<&'static str>,
}

#[derive(Clone, Copy)]
pub enum Signal {
    Traces,
    Metrics,
    Logs,
}

impl Signal {
    fn vars(self) -> [&'static str; 2] {
        match self {
            Signal::Traces => [
                "FONDATION_OTLP_TRACES_URL",
                "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT",
            ],
            Signal::Metrics => [
                "FONDATION_OTLP_METRICS_URL",
                "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT",
            ],
            Signal::Logs => [
                "FONDATION_OTLP_LOGS_URL",
                "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT",
            ],
        }
    }
    fn parse(s: &str) -> Option<Self> {
        match s {
            "traces" => Some(Signal::Traces),
            "metrics" => Some(Signal::Metrics),
            "logs" => Some(Signal::Logs),
            _ => None,
        }
    }
    fn empty_payload(self) -> Value {
        match self {
            Signal::Traces => json!({ "resourceSpans": [] }),
            Signal::Metrics => json!({ "resourceMetrics": [] }),
            Signal::Logs => json!({ "resourceLogs": [] }),
        }
    }
}

/// Environment variables win over settings.
pub fn resolve_endpoint(
    signal: Signal,
    settings: &ObservabilitySettings,
    env: &dyn Fn(&str) -> Option<String>,
) -> Endpoint {
    for var in signal.vars() {
        if let Some(v) = env(var)
            .map(|v| v.trim().to_string())
            .filter(|v| !v.is_empty())
        {
            return Endpoint {
                url: Some(v),
                source: Some("environment"),
                variable: Some(var),
            };
        }
    }
    let s = match signal {
        Signal::Traces => &settings.otlp_traces_url,
        Signal::Metrics => &settings.otlp_metrics_url,
        Signal::Logs => &settings.otlp_logs_url,
    }
    .trim();
    if s.is_empty() {
        Endpoint::default()
    } else {
        Endpoint {
            url: Some(s.to_string()),
            source: Some("settings"),
            variable: None,
        }
    }
}

fn valid_endpoint(url: &str) -> bool {
    let u = url.trim();
    u.is_empty()
        || reqwest::Url::parse(u)
            .is_ok_and(|p| matches!(p.scheme(), "http" | "https") && p.host_str().is_some())
}

/// OTLP headers from `FONDATION_OTLP_HEADERS` or `OTEL_EXPORTER_OTLP_HEADERS` ("k=v,k2=v2").
fn otlp_headers(env: &dyn Fn(&str) -> Option<String>) -> Vec<(String, String)> {
    let raw = env("FONDATION_OTLP_HEADERS")
        .or_else(|| env("OTEL_EXPORTER_OTLP_HEADERS"))
        .unwrap_or_default();
    raw.split(',')
        .filter_map(|kv| kv.split_once('='))
        .map(|(k, v)| (k.trim().to_string(), v.trim().to_string()))
        .filter(|(k, _)| !k.is_empty())
        .collect()
}

// ── What runs ──

#[derive(Debug, Clone)]
pub struct Running {
    pub logs_dir: PathBuf,
    pub trace_path: PathBuf,
    pub traces: Endpoint,
    pub metrics: Endpoint,
    pub logs: Endpoint,
}

static RUNNING: OnceLock<Running> = OnceLock::new();

/// The daemon's logs folder: `<data_dir>/logs`; on Windows `fondation_platform::paths::logs_dir`,
/// where `fondationd` also writes its plain log.
fn logs_dir_of(data_dir: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        fondation_platform::paths::logs_dir(data_dir)
    }
    #[cfg(not(windows))]
    {
        data_dir.join("logs")
    }
}

/// Builds the recording layer for `fondationd` and starts its writer/exporter thread.
pub fn install(data_dir: &Path) -> TraceLayer {
    let env = |k: &str| std::env::var(k).ok();
    let settings = load_settings(data_dir);
    let logs_dir = logs_dir_of(data_dir);
    let running = Running {
        trace_path: logs_dir.join(TRACE_FILE),
        logs_dir,
        traces: resolve_endpoint(Signal::Traces, &settings, &env),
        metrics: resolve_endpoint(Signal::Metrics, &settings, &env),
        logs: resolve_endpoint(Signal::Logs, &settings, &env),
    };
    let (layer, _handle) = TraceLayer::start(running.clone(), otlp_headers(&env));
    let _ = RUNNING.set(running);
    layer
}

// ── Records ──

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LogRecord {
    pub level: String,
    pub message: String,
    pub time_unix_nano: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SpanRecord {
    #[serde(rename = "type")]
    pub kind: String,
    pub name: String,
    pub trace_id: String,
    pub span_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_span_id: Option<String>,
    pub start_unix_nano: u64,
    pub end_unix_nano: u64,
    pub duration_ms: f64,
    #[serde(default)]
    pub attributes: BTreeMap<String, String>,
    /// "ok" | "error"
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cause: Option<String>,
    #[serde(default)]
    pub logs: Vec<LogRecord>,
}

/// A warning or error logged outside any span.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct LooseLog {
    #[serde(rename = "type")]
    kind: String,
    span_name: String,
    #[serde(flatten)]
    log: LogRecord,
}

enum Msg {
    Span(SpanRecord),
    Log(LooseLog),
    Flush(std::sync::mpsc::Sender<()>),
}

struct SpanState {
    name: String,
    trace_id: [u8; 16],
    span_id: [u8; 8],
    parent: Option<[u8; 8]>,
    start: SystemTime,
    started: Instant,
    attrs: BTreeMap<String, String>,
    error: Option<String>,
    logs: Vec<LogRecord>,
}

/// Records closed spans; see the module docs.
pub struct TraceLayer {
    tx: tokio::sync::mpsc::Sender<Msg>,
}

/// Lets tests wait until everything recorded so far is written and exported.
#[derive(Clone)]
pub struct TraceHandle {
    tx: tokio::sync::mpsc::Sender<Msg>,
}

impl TraceHandle {
    pub fn flush(&self) {
        let (ack_tx, ack_rx) = std::sync::mpsc::channel();
        if self.tx.blocking_send(Msg::Flush(ack_tx)).is_ok() {
            let _ = ack_rx.recv_timeout(Duration::from_secs(10));
        }
    }
}

impl TraceLayer {
    pub fn start(running: Running, headers: Vec<(String, String)>) -> (Self, TraceHandle) {
        let (tx, rx) = tokio::sync::mpsc::channel(8192);
        let _ = std::thread::Builder::new()
            .name("fondation-trace".into())
            .spawn(move || {
                let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                else {
                    return;
                };
                rt.block_on(writer_loop(running, headers, rx));
            });
        (Self { tx: tx.clone() }, TraceHandle { tx })
    }
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unix_nano(t: SystemTime) -> u64 {
    t.duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0)
}

struct FieldVisitor<'a> {
    attrs: &'a mut BTreeMap<String, String>,
    message: Option<String>,
}

impl Visit for FieldVisitor<'_> {
    fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
        self.put(field, format!("{value:?}"));
    }
    fn record_str(&mut self, field: &Field, value: &str) {
        self.put(field, value.to_string());
    }
}

impl FieldVisitor<'_> {
    fn put(&mut self, field: &Field, value: String) {
        if field.name() == "message" {
            self.message = Some(value);
        } else if ALLOWED_FIELDS.contains(&field.name()) {
            let mut v = scrub(&value);
            truncate_on_char(&mut v, MAX_FIELD_LEN);
            self.attrs.insert(field.name().to_string(), v);
        }
    }
}

impl<S> Layer<S> for TraceLayer
where
    S: Subscriber + for<'a> LookupSpan<'a>,
{
    fn on_new_span(&self, attrs: &Attributes<'_>, id: &Id, ctx: Context<'_, S>) {
        let Some(span) = ctx.span(id) else { return };
        if !span.metadata().target().starts_with("fondation") {
            return;
        }
        let parent = span.parent().and_then(|p| {
            p.extensions()
                .get::<SpanState>()
                .map(|s| (s.trace_id, s.span_id))
        });
        let mut trace_id = [0u8; 16];
        match parent {
            Some((t, _)) => trace_id = t,
            None => rand::rngs::OsRng.fill_bytes(&mut trace_id),
        }
        let mut span_id = [0u8; 8];
        rand::rngs::OsRng.fill_bytes(&mut span_id);
        let mut map = BTreeMap::new();
        attrs.record(&mut FieldVisitor {
            attrs: &mut map,
            message: None,
        });
        span.extensions_mut().insert(SpanState {
            name: span.metadata().name().to_string(),
            trace_id,
            span_id,
            parent: parent.map(|p| p.1),
            start: SystemTime::now(),
            started: Instant::now(),
            attrs: map,
            error: None,
            logs: Vec::new(),
        });
    }

    fn on_record(&self, id: &Id, values: &Record<'_>, ctx: Context<'_, S>) {
        let Some(span) = ctx.span(id) else { return };
        let mut ext = span.extensions_mut();
        if let Some(st) = ext.get_mut::<SpanState>() {
            values.record(&mut FieldVisitor {
                attrs: &mut st.attrs,
                message: None,
            });
        }
    }

    fn on_event(&self, event: &Event<'_>, ctx: Context<'_, S>) {
        let level = *event.metadata().level();
        if level > Level::WARN || !event.metadata().target().starts_with("fondation") {
            return;
        }
        let mut fields = BTreeMap::new();
        let mut v = FieldVisitor {
            attrs: &mut fields,
            message: None,
        };
        event.record(&mut v);
        let mut message = scrub(v.message.as_deref().unwrap_or(event.metadata().name()));
        for (k, val) in &fields {
            message.push_str(&format!(" {k}={val}"));
        }
        truncate_on_char(&mut message, MAX_MESSAGE_LEN);
        let rec = LogRecord {
            level: level.as_str().to_string(),
            message: message.clone(),
            time_unix_nano: unix_nano(SystemTime::now()),
        };
        if let Some(span) = ctx.event_span(event) {
            let mut ext = span.extensions_mut();
            if let Some(st) = ext.get_mut::<SpanState>() {
                if level == Level::ERROR && st.error.is_none() {
                    st.error = Some(message);
                }
                st.logs.push(rec);
                return;
            }
        }
        let _ = self.tx.try_send(Msg::Log(LooseLog {
            kind: "log".into(),
            span_name: "fondationd".into(),
            log: rec,
        }));
    }

    fn on_close(&self, id: Id, ctx: Context<'_, S>) {
        let Some(span) = ctx.span(&id) else { return };
        let Some(st) = span.extensions_mut().remove::<SpanState>() else {
            return;
        };
        let duration = st.started.elapsed();
        let start = unix_nano(st.start);
        let rec = SpanRecord {
            kind: "span".into(),
            name: st.name,
            trace_id: hex(&st.trace_id),
            span_id: hex(&st.span_id),
            parent_span_id: st.parent.map(|p| hex(&p)),
            start_unix_nano: start,
            end_unix_nano: start + duration.as_nanos() as u64,
            duration_ms: duration.as_secs_f64() * 1000.0,
            attributes: st.attrs,
            status: if st.error.is_some() {
                "error".into()
            } else {
                "ok".into()
            },
            cause: st.error,
            logs: st.logs,
        };
        let _ = self.tx.try_send(Msg::Span(rec));
    }
}

/// Removes anything that looks like a credential: bearer tokens, `key=value` secrets and
/// long opaque strings.
/// Cuts `s` to at most `max` bytes on a character boundary. `String::truncate` panics inside a
/// multi-byte character, and this runs in the log layer of every thread: a long French or emoji
/// message must never take a request (or the daemon's main task) down with it.
fn truncate_on_char(s: &mut String, max: usize) {
    if s.len() > max {
        let cut = s.floor_char_boundary(max);
        s.truncate(cut);
    }
}

pub fn scrub(s: &str) -> String {
    const KEYS: &[&str] = &[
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
    let mut out: Vec<String> = Vec::new();
    let mut redact_next = false;
    for word in s.split(' ') {
        if redact_next && !word.is_empty() {
            out.push("[redacted]".into());
            redact_next = false;
            continue;
        }
        if word.eq_ignore_ascii_case("bearer") || word.eq_ignore_ascii_case("basic") {
            out.push(word.to_string());
            redact_next = true;
            continue;
        }
        let bare = word
            .trim_end_matches([':', '='])
            .trim_matches('"')
            .to_ascii_lowercase();
        if word.len() > bare.len()
            && (word.ends_with(':') || word.ends_with('='))
            && KEYS.contains(&bare.as_str())
        {
            out.push(word.to_string());
            redact_next = true;
            continue;
        }
        let mut w = word.to_string();
        // key=value and key: value pairs, also inside query strings.
        let parts: Vec<String> = w
            .split('&')
            .map(|p| match p.split_once('=').or_else(|| p.split_once(':')) {
                Some((k, v)) if !v.is_empty() => {
                    let key = k
                        .rsplit(['?', '"', '{', ','])
                        .next()
                        .unwrap_or(k)
                        .trim_matches('"')
                        .to_ascii_lowercase();
                    if KEYS
                        .iter()
                        .any(|s| key == *s || key.ends_with(&format!("_{s}")))
                    {
                        let sep = if p[k.len()..].starts_with('=') {
                            "="
                        } else {
                            ":"
                        };
                        format!("{k}{sep}[redacted]")
                    } else {
                        p.to_string()
                    }
                }
                _ => p.to_string(),
            })
            .collect();
        w = parts.join("&");
        let opaque = w.len() >= 32
            && w.chars().all(|c| {
                c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.' | '/' | '+' | '=')
            })
            && w.chars().any(|c| c.is_ascii_digit())
            && w.chars().any(|c| c.is_ascii_alphabetic())
            && !w.contains('/');
        out.push(if opaque { "[redacted]".into() } else { w });
    }
    out.join(" ")
}

// ── Writer and exporter ──

async fn writer_loop(
    running: Running,
    headers: Vec<(String, String)>,
    mut rx: tokio::sync::mpsc::Receiver<Msg>,
) {
    let _ = std::fs::create_dir_all(&running.logs_dir);
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap_or_default();
    let mut spans: Vec<SpanRecord> = Vec::new();
    #[allow(clippy::type_complexity)]
    let mut logs: Vec<(String, LogRecord, Option<(String, String)>)> = Vec::new();
    let mut counts: HashMap<String, (u64, u64)> = HashMap::new();
    let started = unix_nano(SystemTime::now());
    let mut tick = tokio::time::interval(Duration::from_secs(2));
    let mut metrics_tick = tokio::time::interval(Duration::from_secs(10));
    loop {
        tokio::select! {
            msg = rx.recv() => {
                let Some(msg) = msg else { break };
                match msg {
                    Msg::Span(s) => {
                        append_line(&running.trace_path, &s);
                        let c = counts.entry(s.name.clone()).or_default();
                        c.0 += 1;
                        if s.status == "error" { c.1 += 1; }
                        if running.logs.url.is_some() {
                            for l in &s.logs {
                                logs.push((s.name.clone(), l.clone(), Some((s.trace_id.clone(), s.span_id.clone()))));
                            }
                        }
                        if running.traces.url.is_some() { spans.push(s); }
                        if spans.len() >= 256 { export_spans(&http, &running, &headers, &mut spans).await; }
                    }
                    Msg::Log(l) => {
                        append_line(&running.trace_path, &l);
                        if running.logs.url.is_some() { logs.push((l.span_name, l.log, None)); }
                    }
                    Msg::Flush(ack) => {
                        export_spans(&http, &running, &headers, &mut spans).await;
                        export_logs(&http, &running, &headers, &mut logs).await;
                        export_metrics(&http, &running, &headers, &counts, started).await;
                        let _ = ack.send(());
                    }
                }
            }
            _ = tick.tick() => {
                export_spans(&http, &running, &headers, &mut spans).await;
                export_logs(&http, &running, &headers, &mut logs).await;
            }
            _ = metrics_tick.tick() => {
                export_metrics(&http, &running, &headers, &counts, started).await;
            }
        }
    }
}

fn append_line<T: Serialize>(path: &Path, rec: &T) {
    if std::fs::metadata(path).is_ok_and(|m| m.len() > MAX_TRACE_FILE_BYTES) {
        let _ = std::fs::rename(path, rotated(path));
    }
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        && let Ok(mut line) = serde_json::to_vec(rec)
    {
        line.push(b'\n');
        let _ = f.write_all(&line);
    }
}

fn rotated(path: &Path) -> PathBuf {
    let mut p = path.as_os_str().to_owned();
    p.push(".1");
    PathBuf::from(p)
}

fn resource() -> Value {
    json!({ "attributes": [
        { "key": "service.name", "value": { "stringValue": "fondationd" } },
        { "key": "service.version", "value": { "stringValue": env!("CARGO_PKG_VERSION") } }
    ]})
}

fn kv(attrs: &BTreeMap<String, String>) -> Vec<Value> {
    attrs
        .iter()
        .map(|(k, v)| json!({ "key": k, "value": { "stringValue": v } }))
        .collect()
}

fn severity(level: &str) -> u8 {
    match level {
        "ERROR" => 17,
        "WARN" => 13,
        "INFO" => 9,
        _ => 5,
    }
}

async fn post_otlp(
    http: &reqwest::Client,
    url: &str,
    headers: &[(String, String)],
    body: &Value,
) -> bool {
    let mut req = http
        .post(url)
        .header("Content-Type", "application/json")
        .json(body);
    for (k, v) in headers {
        req = req.header(k.as_str(), v.as_str());
    }
    match req.send().await {
        Ok(r) if r.status().is_success() => true,
        Ok(r) => {
            tracing::debug!(status = r.status().as_u16(), "otlp_export_rejected");
            false
        }
        Err(_) => {
            tracing::debug!("otlp_export_unreachable");
            false
        }
    }
}

async fn export_spans(
    http: &reqwest::Client,
    r: &Running,
    h: &[(String, String)],
    spans: &mut Vec<SpanRecord>,
) {
    let Some(url) = &r.traces.url else {
        spans.clear();
        return;
    };
    if spans.is_empty() {
        return;
    }
    let batch: Vec<Value> = spans
        .drain(..)
        .map(|s| {
            let mut v = json!({
                "traceId": s.trace_id, "spanId": s.span_id, "name": s.name, "kind": 2,
                "startTimeUnixNano": s.start_unix_nano.to_string(),
                "endTimeUnixNano": s.end_unix_nano.to_string(),
                "attributes": kv(&s.attributes),
                "status": if s.status == "error" { json!({ "code": 2, "message": s.cause.clone().unwrap_or_default() }) } else { json!({ "code": 1 }) },
                "events": s.logs.iter().map(|l| json!({
                    "timeUnixNano": l.time_unix_nano.to_string(), "name": "log",
                    "attributes": [
                        { "key": "level", "value": { "stringValue": l.level } },
                        { "key": "message", "value": { "stringValue": l.message } }
                    ]
                })).collect::<Vec<_>>(),
            });
            if let Some(p) = &s.parent_span_id {
                v["parentSpanId"] = json!(p);
            }
            v
        })
        .collect();
    let body = json!({ "resourceSpans": [{ "resource": resource(), "scopeSpans": [{ "scope": { "name": "fondationd" }, "spans": batch }] }] });
    post_otlp(http, url, h, &body).await;
}

#[allow(clippy::type_complexity)]
async fn export_logs(
    http: &reqwest::Client,
    r: &Running,
    h: &[(String, String)],
    logs: &mut Vec<(String, LogRecord, Option<(String, String)>)>,
) {
    let Some(url) = &r.logs.url else {
        logs.clear();
        return;
    };
    if logs.is_empty() {
        return;
    }
    let records: Vec<Value> = logs
        .drain(..)
        .map(|(span, l, ids)| {
            let mut v = json!({
                "timeUnixNano": l.time_unix_nano.to_string(),
                "severityNumber": severity(&l.level), "severityText": l.level,
                "body": { "stringValue": l.message },
                "attributes": [{ "key": "span.name", "value": { "stringValue": span } }],
            });
            if let Some((t, s)) = ids {
                v["traceId"] = json!(t);
                v["spanId"] = json!(s);
            }
            v
        })
        .collect();
    let body = json!({ "resourceLogs": [{ "resource": resource(), "scopeLogs": [{ "scope": { "name": "fondationd" }, "logRecords": records }] }] });
    post_otlp(http, url, h, &body).await;
}

async fn export_metrics(
    http: &reqwest::Client,
    r: &Running,
    h: &[(String, String)],
    counts: &HashMap<String, (u64, u64)>,
    started: u64,
) {
    let Some(url) = &r.metrics.url else { return };
    if counts.is_empty() {
        return;
    }
    let now = unix_nano(SystemTime::now()).to_string();
    let points = |pick: fn(&(u64, u64)) -> u64| -> Vec<Value> {
        counts
            .iter()
            .map(|(name, c)| {
                json!({
                    "attributes": [{ "key": "span.name", "value": { "stringValue": name } }],
                    "startTimeUnixNano": started.to_string(), "timeUnixNano": now,
                    "asInt": pick(c).to_string(),
                })
            })
            .collect()
    };
    let sum = |name: &str, desc: &str, pts: Vec<Value>| {
        json!({
            "name": name, "description": desc, "unit": "1",
            "sum": { "aggregationTemporality": 2, "isMonotonic": true, "dataPoints": pts }
        })
    };
    let body = json!({ "resourceMetrics": [{ "resource": resource(), "scopeMetrics": [{
        "scope": { "name": "fondationd" },
        "metrics": [
            sum("fondation.spans", "Spans recorded by the daemon", points(|c| c.0)),
            sum("fondation.span_failures", "Spans that ended with an error", points(|c| c.1)),
        ]
    }]}]});
    post_otlp(http, url, h, &body).await;
}

// ── Diagnostics ──

fn iso(nanos: u64) -> String {
    chrono::DateTime::<chrono::Utc>::from_timestamp_nanos(nanos.min(i64::MAX as u64) as i64)
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

pub fn read_diagnostics(trace_path: &Path, slow_ms: u64) -> Value {
    let paths = [rotated(trace_path), trace_path.to_path_buf()];
    let mut scanned = Vec::new();
    let mut lines: Vec<String> = Vec::new();
    let mut read_failed = false;
    for p in &paths {
        match std::fs::read_to_string(p) {
            Ok(s) => {
                scanned.push(p.display().to_string());
                lines.extend(s.lines().map(String::from));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => read_failed = true,
        }
    }
    let read_at = iso(unix_nano(SystemTime::now()));
    if scanned.is_empty() {
        let (kind, message) = if read_failed {
            (
                "trace-file-read-failed",
                "The trace file could not be read.",
            )
        } else {
            (
                "trace-file-not-found",
                "No trace file yet. The daemon writes one once it records a span.",
            )
        };
        return json!({
            "trace_file_path": trace_path.display().to_string(), "scanned_file_paths": [], "read_at": read_at,
            "record_count": 0, "parse_error_count": 0, "first_span_at": null, "last_span_at": null,
            "failure_count": 0, "interruption_count": 0, "slow_span_threshold_ms": slow_ms, "slow_span_count": 0,
            "log_level_counts": {}, "top_spans_by_count": [], "slowest_spans": [], "common_failures": [],
            "latest_failures": [], "latest_warning_and_error_logs": [], "partial_failure": null,
            "error": { "kind": kind, "message": message },
        });
    }
    let mut parse_errors = 0u64;
    let mut spans: Vec<SpanRecord> = Vec::new();
    let mut loose: Vec<LooseLog> = Vec::new();
    for l in lines.iter().filter(|l| !l.trim().is_empty()) {
        match serde_json::from_str::<Value>(l) {
            Ok(v) if v["type"] == "span" => match serde_json::from_value::<SpanRecord>(v) {
                Ok(s) => spans.push(s),
                Err(_) => parse_errors += 1,
            },
            Ok(v) if v["type"] == "log" => match serde_json::from_value::<LooseLog>(v) {
                Ok(s) => loose.push(s),
                Err(_) => parse_errors += 1,
            },
            _ => parse_errors += 1,
        }
    }
    let first = spans.iter().map(|s| s.end_unix_nano).min();
    let last = spans.iter().map(|s| s.end_unix_nano).max();
    let failures: Vec<&SpanRecord> = spans.iter().filter(|s| s.status == "error").collect();
    let interruptions = failures
        .iter()
        .filter(|s| {
            s.cause
                .as_deref()
                .is_some_and(|c| c.contains("interrupt") || c.contains("cancel"))
        })
        .count();
    let slow_count = spans
        .iter()
        .filter(|s| s.duration_ms >= slow_ms as f64)
        .count();

    let mut by_name: BTreeMap<&str, (u64, u64, f64, f64)> = BTreeMap::new();
    for s in &spans {
        let e = by_name.entry(&s.name).or_default();
        e.0 += 1;
        if s.status == "error" {
            e.1 += 1;
        }
        e.2 += s.duration_ms;
        e.3 = e.3.max(s.duration_ms);
    }
    let mut top: Vec<_> = by_name.into_iter().collect();
    top.sort_by(|a, b| b.1.0.cmp(&a.1.0).then(a.0.cmp(b.0)));
    let top: Vec<Value> = top
        .into_iter()
        .take(10)
        .map(|(n, (c, f, t, m))| {
            json!({
                "name": n, "count": c, "failure_count": f, "total_duration_ms": t,
                "average_duration_ms": t / c as f64, "max_duration_ms": m,
            })
        })
        .collect();

    let mut slowest: Vec<&SpanRecord> = spans.iter().collect();
    slowest.sort_by(|a, b| b.duration_ms.total_cmp(&a.duration_ms));
    let slowest: Vec<Value> = slowest
        .into_iter()
        .take(10)
        .map(|s| json!({ "name": s.name, "duration_ms": s.duration_ms, "ended_at": iso(s.end_unix_nano), "trace_id": s.trace_id, "span_id": s.span_id }))
        .collect();

    let mut groups: BTreeMap<(String, String), (u64, &SpanRecord)> = BTreeMap::new();
    for s in &failures {
        let key = (
            s.name.clone(),
            s.cause.clone().unwrap_or_else(|| "Failure".into()),
        );
        let e = groups.entry(key).or_insert((0, s));
        e.0 += 1;
        if s.end_unix_nano > e.1.end_unix_nano {
            e.1 = s;
        }
    }
    let mut common: Vec<_> = groups.into_iter().filter(|(_, (c, _))| *c > 1).collect();
    common.sort_by_key(|c| std::cmp::Reverse(c.1.0));
    let common: Vec<Value> = common
        .into_iter()
        .take(10)
        .map(|((name, cause), (c, s))| json!({ "name": name, "cause": cause, "count": c, "last_seen_at": iso(s.end_unix_nano), "trace_id": s.trace_id, "span_id": s.span_id }))
        .collect();

    let mut latest: Vec<&&SpanRecord> = failures.iter().collect();
    latest.sort_by_key(|s| std::cmp::Reverse(s.end_unix_nano));
    let latest: Vec<Value> = latest
        .into_iter()
        .take(10)
        .map(|s| json!({ "name": s.name, "cause": s.cause.clone().unwrap_or_else(|| "Failure".into()), "duration_ms": s.duration_ms, "ended_at": iso(s.end_unix_nano), "trace_id": s.trace_id, "span_id": s.span_id }))
        .collect();

    let mut level_counts: BTreeMap<String, u64> = BTreeMap::new();
    let mut logs: Vec<(u64, Value)> = Vec::new();
    for s in &spans {
        for l in &s.logs {
            *level_counts.entry(l.level.clone()).or_default() += 1;
            logs.push((l.time_unix_nano, json!({ "span_name": s.name, "level": l.level, "message": l.message, "seen_at": iso(l.time_unix_nano), "trace_id": s.trace_id, "span_id": s.span_id })));
        }
    }
    for l in &loose {
        *level_counts.entry(l.log.level.clone()).or_default() += 1;
        logs.push((l.log.time_unix_nano, json!({ "span_name": l.span_name, "level": l.log.level, "message": l.log.message, "seen_at": iso(l.log.time_unix_nano), "trace_id": "", "span_id": "" })));
    }
    logs.sort_by_key(|l| std::cmp::Reverse(l.0));
    let logs: Vec<Value> = logs.into_iter().take(20).map(|(_, v)| v).collect();

    json!({
        "trace_file_path": trace_path.display().to_string(),
        "scanned_file_paths": scanned,
        "read_at": read_at,
        "record_count": spans.len(),
        "parse_error_count": parse_errors,
        "first_span_at": first.map(iso),
        "last_span_at": last.map(iso),
        "failure_count": failures.len(),
        "interruption_count": interruptions,
        "slow_span_threshold_ms": slow_ms,
        "slow_span_count": slow_count,
        "log_level_counts": level_counts,
        "top_spans_by_count": top,
        "slowest_spans": slowest,
        "common_failures": common,
        "latest_failures": latest,
        "latest_warning_and_error_logs": logs,
        "partial_failure": if read_failed { Some(true) } else { None },
        "error": null,
    })
}

// ── HTTP ──

/// Wraps every request in an `http.request` span named by its route template (never the path,
/// which can carry ids), so the trace file and OTLP export see the daemon's real work.
pub async fn trace_http(req: Request, next: Next) -> Response {
    let route = req
        .extensions()
        .get::<MatchedPath>()
        .map(|p| p.as_str().to_string())
        .unwrap_or_else(|| "unmatched".into());
    let span = tracing::info_span!("http.request", method = %req.method(), route = %route, status = tracing::field::Empty);
    let fut = next.run(req);
    let res = tracing::Instrument::instrument(fut, span.clone()).await;
    let status = res.status().as_u16();
    span.record("status", status);
    if status >= 500 {
        span.in_scope(|| tracing::error!("HTTP {status}"));
    }
    res
}

fn current(rt: &CoreRuntime) -> Running {
    RUNNING.get().cloned().unwrap_or_else(|| {
        let dir = rt.store.data_dir();
        Running {
            logs_dir: dir.join("logs"),
            trace_path: dir.join("logs").join(TRACE_FILE),
            traces: Endpoint::default(),
            metrics: Endpoint::default(),
            logs: Endpoint::default(),
        }
    })
}

pub fn observability_router(rt: Arc<CoreRuntime>) -> Router {
    Router::new()
        .route("/api/observability", get(api_get))
        .route("/api/observability/settings", put(api_put_settings))
        .route("/api/observability/check", post(api_check))
        .route("/api/diagnostics/traces", get(api_traces))
        // Panics and log tails, redacted, for the apps' "Export diagnostics" (OPS2).
        .route(
            "/api/diagnostics/export",
            get(crate::server::panic_guard::store::api_export),
        )
        .with_state(rt)
}

async fn api_get(State(rt): State<Arc<CoreRuntime>>) -> Json<Value> {
    let r = current(&rt);
    let settings = load_settings(rt.store.data_dir());
    let ep = |e: &Endpoint| json!({ "url": e.url, "source": e.source, "variable": e.variable, "enabled": e.url.is_some() });
    Json(json!({
        "logs_directory_path": r.logs_dir.display().to_string(),
        "trace_file_path": r.trace_path.display().to_string(),
        "local_tracing_enabled": RUNNING.get().is_some(),
        "slow_span_threshold_ms": SLOW_SPAN_THRESHOLD_MS,
        "traces": ep(&r.traces),
        "metrics": ep(&r.metrics),
        "logs": ep(&r.logs),
        "settings": settings,
    }))
}

async fn api_put_settings(
    State(rt): State<Arc<CoreRuntime>>,
    Json(s): Json<ObservabilitySettings>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    let s = ObservabilitySettings {
        otlp_traces_url: s.otlp_traces_url.trim().to_string(),
        otlp_metrics_url: s.otlp_metrics_url.trim().to_string(),
        otlp_logs_url: s.otlp_logs_url.trim().to_string(),
    };
    for u in [&s.otlp_traces_url, &s.otlp_metrics_url, &s.otlp_logs_url] {
        if !valid_endpoint(u) {
            return Err((
                StatusCode::BAD_REQUEST,
                Json(
                    json!({ "detail": "Enter an HTTP or HTTPS endpoint, or leave empty to disable export." }),
                ),
            ));
        }
    }
    save_settings(rt.store.data_dir(), &s).map_err(|_| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "detail": "Could not save the settings." })),
        )
    })?;
    tracing::info!("observability_settings_saved");
    Ok(Json(
        json!({ "saved": true, "restart_required": true, "settings": s }),
    ))
}

#[derive(Deserialize)]
struct CheckInput {
    signal: String,
    url: String,
}

/// "Test": posts an empty OTLP payload and reports Accepted / Rejected / Unreachable.
async fn api_check(Json(i): Json<CheckInput>) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    let Some(signal) = Signal::parse(&i.signal) else {
        return Err((
            StatusCode::BAD_REQUEST,
            Json(json!({ "detail": "Unknown signal." })),
        ));
    };
    if i.url.trim().is_empty() || !valid_endpoint(&i.url) {
        return Err((
            StatusCode::BAD_REQUEST,
            Json(
                json!({ "detail": "Enter an HTTP or HTTPS endpoint, or leave empty to disable export." }),
            ),
        ));
    }
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(5))
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .unwrap_or_default();
    let env = |k: &str| std::env::var(k).ok();
    let t0 = Instant::now();
    let mut req = http
        .post(i.url.trim())
        .header("Content-Type", "application/json")
        .json(&signal.empty_payload());
    for (k, v) in otlp_headers(&env) {
        req = req.header(k, v);
    }
    let out = match req.send().await {
        Ok(r) if r.status().is_success() => {
            json!({ "_tag": "Accepted", "latency_ms": t0.elapsed().as_secs_f64() * 1000.0 })
        }
        Ok(r) => json!({ "_tag": "Rejected", "status": r.status().as_u16() }),
        Err(e) => json!({ "_tag": "Unreachable", "timed_out": e.is_timeout() }),
    };
    Ok(Json(out))
}

async fn api_traces(State(rt): State<Arc<CoreRuntime>>) -> Json<Value> {
    let path = current(&rt).trace_path;
    let v = tokio::task::spawn_blocking(move || read_diagnostics(&path, SLOW_SPAN_THRESHOLD_MS))
        .await
        .unwrap_or_else(|_| json!({}));
    Json(v)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn truncate_on_char_never_splits_a_character() {
        // 'é' is two bytes: byte 199 falls inside one (regression for a log-layer panic).
        let mut s = format!("a{}", "é".repeat(300));
        truncate_on_char(&mut s, MAX_FIELD_LEN);
        assert!(s.len() <= MAX_FIELD_LEN);
        assert!(s.starts_with('a') && s.ends_with('é'));
        let mut emoji = "\u{1F680}".repeat(1000);
        truncate_on_char(&mut emoji, MAX_MESSAGE_LEN);
        assert_eq!(emoji.len(), MAX_MESSAGE_LEN);
        let mut short = String::from("ok");
        truncate_on_char(&mut short, 10);
        assert_eq!(short, "ok");
    }

    #[test]
    fn scrub_removes_credentials() {
        let s = scrub(
            "sign-in failed: Bearer abc.def code=XYZ123 client_secret=shh token: t0k user=bob",
        );
        assert!(!s.contains("abc.def"));
        assert!(!s.contains("XYZ123"));
        assert!(!s.contains("shh"));
        assert!(!s.contains("t0k"));
        assert!(s.contains("user=bob"));
        assert!(s.contains("code=[redacted]"));
        let s = scrub("callback http://127.0.0.1:33418/callback?code=abc&state=def");
        assert!(!s.contains("abc") && !s.contains("def"), "{s}");
        let s = scrub("opaque eyJhbGciOiJIUzI1NiJ9xxxxxxxxxxxx1234567890abc done");
        assert_eq!(s, "opaque [redacted] done");
    }

    #[test]
    fn environment_wins_over_settings() {
        let settings = ObservabilitySettings {
            otlp_traces_url: "http://127.0.0.1:1/v1/traces".into(),
            ..Default::default()
        };
        let none = |_: &str| None;
        let e = resolve_endpoint(Signal::Traces, &settings, &none);
        assert_eq!(e.source, Some("settings"));
        let env = |k: &str| {
            (k == "FONDATION_OTLP_TRACES_URL").then(|| "http://127.0.0.1:2/v1/traces".to_string())
        };
        let e = resolve_endpoint(Signal::Traces, &settings, &env);
        assert_eq!(e.source, Some("environment"));
        assert_eq!(e.variable, Some("FONDATION_OTLP_TRACES_URL"));
        assert_eq!(
            resolve_endpoint(Signal::Logs, &settings, &none),
            Endpoint::default()
        );
        assert!(valid_endpoint(""));
        assert!(valid_endpoint("https://otel.example.com/v1/traces"));
        assert!(!valid_endpoint("otel.example.com"));
    }

    #[test]
    fn spans_are_recorded_and_summarized() {
        use tracing_subscriber::layer::SubscriberExt;
        let dir = tempfile::tempdir().unwrap();
        let running = Running {
            logs_dir: dir.path().join("logs"),
            trace_path: dir.path().join("logs").join(TRACE_FILE),
            traces: Endpoint::default(),
            metrics: Endpoint::default(),
            logs: Endpoint::default(),
        };
        let (layer, handle) = TraceLayer::start(running.clone(), vec![]);
        let sub = tracing_subscriber::registry().with(layer);
        tracing::subscriber::with_default(sub, || {
            for _ in 0..3 {
                let s = tracing::info_span!(target: "fondation_remote::test", "http.request", route = "/api/x", secret_field = "nope");
                let _g = s.enter();
                let child = tracing::info_span!(target: "fondation_remote::test", "store.read");
                let _c = child.enter();
            }
            let s = tracing::info_span!(target: "fondation_remote::test", "mcp_oauth.sign_in_start", server = "docs");
            s.in_scope(|| {
                tracing::warn!(target: "fondation_remote::test", "slow discovery");
                tracing::error!(target: "fondation_remote::test", "token refused Bearer abcdef");
            });
            tracing::warn!(target: "fondation_remote::test", "outside any span");
            // Not a daemon span: ignored.
            let _ = tracing::info_span!(target: "hyper::client", "connect").entered();
        });
        handle.flush();
        let raw = std::fs::read_to_string(&running.trace_path).unwrap();
        assert!(!raw.contains("nope"), "unlisted field leaked");
        assert!(!raw.contains("abcdef"), "token leaked");
        assert!(!raw.contains("hyper"));
        let d = read_diagnostics(&running.trace_path, 1000);
        assert_eq!(d["record_count"], 7);
        assert_eq!(d["failure_count"], 1);
        assert_eq!(d["top_spans_by_count"][0]["count"], 3);
        assert_eq!(d["latest_failures"][0]["name"], "mcp_oauth.sign_in_start");
        assert_eq!(
            d["latest_failures"][0]["cause"],
            "token refused Bearer [redacted]"
        );
        assert_eq!(d["log_level_counts"]["WARN"], 2);
        assert_eq!(d["log_level_counts"]["ERROR"], 1);
        assert_eq!(
            d["latest_warning_and_error_logs"].as_array().unwrap().len(),
            3
        );
        // Children share their parent's trace id.
        let spans: Vec<SpanRecord> = raw
            .lines()
            .filter_map(|l| serde_json::from_str(l).ok())
            .collect();
        let child = spans.iter().find(|s| s.name == "store.read").unwrap();
        let parent = spans
            .iter()
            .find(|s| Some(&s.span_id) == child.parent_span_id.as_ref())
            .unwrap();
        assert_eq!(child.trace_id, parent.trace_id);
        assert_eq!(
            read_diagnostics(&dir.path().join("none.ndjson"), 1000)["error"]["kind"],
            "trace-file-not-found"
        );
    }

    /// Windows: the trace file sits in the same logs folder as the daemon's plain log.
    #[cfg(windows)]
    #[test]
    fn windows_logs_folder_follows_the_platform_rule() {
        let default = fondation_platform::paths::default_data_dir().unwrap();
        assert_eq!(
            logs_dir_of(&default),
            fondation_platform::paths::logs_dir(&default)
        );
        assert!(logs_dir_of(&default).ends_with(r"Fondation\logs"));
        let tmp = tempfile::tempdir().unwrap();
        assert_eq!(logs_dir_of(tmp.path()), tmp.path().join("logs"));
    }
}
