//! CLI subcommands next to a running daemon (audit C9).
//!
//! `fondationd thread …`, `project …` and `diagnostics` used to open their own store on the data
//! directory a live daemon owns: their writes never reached the daemon's cache or its clients,
//! and the search index writer lock could refuse the store outright. When the daemon that owns
//! the directory answers (its `daemon.json` sidecar names its port), these commands go through
//! its HTTP API instead, with the daemon's API token (`<data_dir>/api-token`, SEC1); without a
//! live daemon they keep opening the store directly.

use std::path::Path;
use std::time::Duration;

use fondation_protocol::CommandEnvelope;
use serde_json::Value;

use crate::data_dir_lock::SIDECAR_FILE;

/// Port of the daemon named by the sidecar of `data_dir`, if any.
pub fn sidecar_port(data_dir: &Path) -> Option<u16> {
    let text = std::fs::read_to_string(data_dir.join(SIDECAR_FILE)).ok()?;
    let v: Value = serde_json::from_str(&text).ok()?;
    v.get("port")?.as_u64().and_then(|p| u16::try_from(p).ok())
}

/// A client that sends the API token of `data_dir`: local writes need it (SEC1).
fn client(data_dir: &Path) -> Option<reqwest::Client> {
    let mut headers = reqwest::header::HeaderMap::new();
    if let Ok(token) = fondation_remote::local_guard::ensure_token(data_dir)
        && let Ok(v) = format!("Bearer {token}").parse()
    {
        headers.insert(reqwest::header::AUTHORIZATION, v);
    }
    let builder = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .default_headers(headers);
    // Windows: the system proxy settings would send 127.0.0.1 through a proxy too.
    #[cfg(windows)]
    let builder = builder.no_proxy();
    builder.build().ok()
}

/// The live daemon that owns `data_dir`: its base URL when it answers on loopback.
pub async fn live_daemon(data_dir: &Path) -> Option<Daemon> {
    let port = sidecar_port(data_dir)?;
    let http = client(data_dir)?;
    let base = format!("http://127.0.0.1:{port}");
    let ok = http
        .get(format!("{base}/api/health"))
        .timeout(Duration::from_secs(3))
        .send()
        .await
        .is_ok_and(|r| r.status().is_success());
    ok.then_some(Daemon { http, base })
}

pub struct Daemon {
    http: reqwest::Client,
    base: String,
}

impl Daemon {
    async fn read(&self, r: reqwest::RequestBuilder) -> Result<Value, String> {
        let r = r
            .send()
            .await
            .map_err(|e| format!("daemon unreachable: {e}"))?;
        let status = r.status();
        let text = r.text().await.map_err(|e| e.to_string())?;
        if !status.is_success() {
            // The daemon's refusal, as `dispatch_or_exit` prints it.
            let message = serde_json::from_str::<Value>(&text)
                .ok()
                .and_then(|v| {
                    v.get("message")
                        .or_else(|| v.get("error"))
                        .and_then(Value::as_str)
                        .map(str::to_string)
                })
                .unwrap_or(text);
            return Err(message);
        }
        if text.trim().is_empty() {
            return Ok(Value::Null);
        }
        serde_json::from_str(&text).map_err(|e| e.to_string())
    }

    pub async fn get(&self, path: &str) -> Result<Value, String> {
        self.read(self.http.get(format!("{}{path}", self.base)))
            .await
    }

    pub async fn post(&self, path: &str, body: &Value) -> Result<Value, String> {
        self.read(self.http.post(format!("{}{path}", self.base)).json(body))
            .await
    }

    pub async fn dispatch(&self, envelope: &CommandEnvelope) -> Result<Value, String> {
        let body = serde_json::to_value(envelope).map_err(|e| e.to_string())?;
        self.post("/api/dispatch", &body).await
    }
}

/// `path?q=<query>&limit=20` with the query encoded.
pub fn search_path(query: &str) -> String {
    let mut q = String::new();
    for b in query.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                q.push(b as char)
            }
            _ => q.push_str(&format!("%{b:02X}")),
        }
    }
    format!("/api/search?q={q}&limit=20")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sidecar_port_reads_the_daemon_file() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(sidecar_port(dir.path()), None);
        std::fs::write(dir.path().join(SIDECAR_FILE), r#"{"pid": 1, "port": 7480}"#).unwrap();
        assert_eq!(sidecar_port(dir.path()), Some(7480));
        std::fs::write(dir.path().join(SIDECAR_FILE), "garbage").unwrap();
        assert_eq!(sidecar_port(dir.path()), None);
    }

    #[test]
    fn search_query_is_encoded() {
        assert_eq!(
            search_path("quinn 0-RTT&x"),
            "/api/search?q=quinn%200-RTT%26x&limit=20"
        );
    }

    #[tokio::test]
    async fn no_live_daemon_without_a_sidecar() {
        let dir = tempfile::tempdir().unwrap();
        assert!(live_daemon(dir.path()).await.is_none());
    }
}
