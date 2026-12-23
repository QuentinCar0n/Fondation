//! CLI subcommands next to a running daemon (audit C9).
//!
//! `fondationd thread …`, `project …` and `diagnostics` used to open their own store on the data
//! directory a live daemon owns: their writes never reached the daemon's cache or its clients,
//! and the search index writer lock could refuse the store outright. When the daemon that owns
//! the directory answers (its `daemon.json` sidecar names its port), these commands go through
//! its HTTP API instead, with the daemon's API token (`<data_dir>/api-token`, SEC1); without a
//! live daemon they keep opening the store directly.
//!
//! The token goes only to the daemon of that directory ([`is_daemon_of`]): a `daemon.json` left by
//! a daemon that was killed names a port any program, of any account, may have taken since.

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

/// `environment_id` of the identity kept in `data_dir`.
fn environment_id(data_dir: &Path) -> Option<String> {
    let text = std::fs::read_to_string(data_dir.join("identity.json")).ok()?;
    let v: Value = serde_json::from_str(&text).ok()?;
    v.get("environment_id")?.as_str().map(str::to_string)
}

/// Whether what listens on loopback `port` is the daemon of `data_dir`, asked without any
/// credential: it answers `/api/health` with the identity kept in the directory. Windows also
/// wants the directory's lock held, which no other account can do in a private directory: an
/// identity is no secret, a daemon tells it to everyone.
pub async fn is_daemon_of(data_dir: &Path, port: u16) -> bool {
    #[cfg(windows)]
    if !fondation_platform::daemon::data_dir_locked(data_dir) {
        return false;
    }
    let Some(want) = environment_id(data_dir) else {
        return false;
    };
    let Some(http) = client(None, Duration::from_secs(3)) else {
        return false;
    };
    let answer = async {
        let r = http
            .get(format!("http://127.0.0.1:{port}/api/health"))
            .send()
            .await
            .ok()?;
        r.error_for_status().ok()?.json::<Value>().await.ok()
    };
    answer
        .await
        .is_some_and(|v| v["environment_id"].as_str() == Some(want.as_str()))
}

/// A client for this machine's daemon that sends `token`, if any: local writes need it (SEC1).
pub fn client(token: Option<&str>, timeout: Duration) -> Option<reqwest::Client> {
    let mut headers = reqwest::header::HeaderMap::new();
    if let Some(token) = token
        && let Ok(v) = format!("Bearer {token}").parse()
    {
        headers.insert(reqwest::header::AUTHORIZATION, v);
    }
    let builder = reqwest::Client::builder()
        .timeout(timeout)
        .default_headers(headers);
    // Windows: the system proxy settings would send 127.0.0.1 through a proxy too.
    #[cfg(windows)]
    let builder = builder.no_proxy();
    builder.build().ok()
}

/// The live daemon that owns `data_dir`: its base URL when it answers on loopback.
pub async fn live_daemon(data_dir: &Path) -> Option<Daemon> {
    let port = sidecar_port(data_dir)?;
    if !is_daemon_of(data_dir, port).await {
        return None;
    }
    let token = fondation_remote::local_guard::ensure_token(data_dir).ok();
    Some(Daemon {
        http: client(token.as_deref(), Duration::from_secs(30))?,
        base: format!("http://127.0.0.1:{port}"),
    })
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

    /// Whatever answers on the port of a stale `daemon.json` never sees the API token, and is not
    /// taken for the daemon unless it is the one of the directory.
    #[tokio::test]
    async fn the_token_goes_only_to_the_daemon_of_the_directory() {
        use std::io::{Read, Write};
        let dir = tempfile::tempdir().unwrap();
        let ours = fondation_auth::HostIdentity::load_or_create(&dir.path().join("identity.json"))
            .unwrap()
            .environment_id;
        fondation_remote::local_guard::ensure_token(dir.path()).unwrap();
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let sidecar = format!(r#"{{"pid": 1, "port": {port}}}"#);
        std::fs::write(dir.path().join(SIDECAR_FILE), sidecar).unwrap();
        let answer = std::sync::Arc::new(std::sync::Mutex::new("env_other".to_string()));
        let seen = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
        let (say, log) = (answer.clone(), seen.clone());
        std::thread::spawn(move || {
            for mut s in listener.incoming().flatten() {
                let mut buf = [0u8; 4096];
                let n = s.read(&mut buf).unwrap_or(0);
                log.lock()
                    .unwrap()
                    .push_str(&String::from_utf8_lossy(&buf[..n]).to_lowercase());
                let body = format!(r#"{{"environment_id":"{}"}}"#, say.lock().unwrap());
                let _ = write!(
                    s,
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                    body.len()
                );
            }
        });
        let asked = || seen.lock().unwrap().contains("/api/health");
        let hold = || {
            let f = std::fs::File::create(dir.path().join(fondation_platform::daemon::LOCK_FILE));
            let f = f.unwrap();
            f.try_lock().unwrap();
            f
        };
        // Another daemon's identity.
        let lock = hold();
        assert!(live_daemon(dir.path()).await.is_none());
        assert!(asked());
        drop(lock);
        // The right identity (anyone can read it from the real daemon) with nobody holding the
        // directory: on Windows it is not even asked.
        *answer.lock().unwrap() = ours;
        seen.lock().unwrap().clear();
        assert_eq!(live_daemon(dir.path()).await.is_some(), cfg!(not(windows)));
        assert_eq!(asked(), cfg!(not(windows)));
        // The daemon of the directory: asked without the token, then given it.
        let lock = hold();
        let d = live_daemon(dir.path()).await.expect("the daemon");
        assert!(!seen.lock().unwrap().contains("authorization"));
        d.get("/api/shell").await.unwrap();
        assert!(seen.lock().unwrap().contains("authorization: bearer"));
        drop(lock);
    }

    #[tokio::test]
    async fn no_live_daemon_without_a_sidecar() {
        let dir = tempfile::tempdir().unwrap();
        assert!(live_daemon(dir.path()).await.is_none());
    }
}
