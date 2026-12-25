//! JSON-RPC 2.0 over a child's stdio, one JSON object per line.
//!
//! The host sends requests (`initialize`, `ui.render`, `action.invoke`, `event`, `state`,
//! `shutdown`) and answers the extension's own requests (`kv.get`, `kv.put`, `timeline.emit`,
//! `approval.request`, `secret.request`) through its [`HostHandle`], so kv keys stay under
//! `ext/{id}/`. `secret.request` waits for the user: it is answered later, from its own task.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::time::Duration;

use fondation_ext_api::HostHandle;
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{ChildStdin, ChildStdout};
use tokio::sync::oneshot;
use tokio::task::JoinSet;

/// How long the host waits for an answer from the extension.
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(5);

type Pending = Mutex<HashMap<u64, oneshot::Sender<Result<Value, String>>>>;

pub struct RpcClient {
    stdin: tokio::sync::Mutex<ChildStdin>,
    pending: Arc<Pending>,
    next_id: AtomicU64,
    /// Requests of the extension that wait for the user.
    asking: Arc<AtomicUsize>,
}

impl RpcClient {
    /// Starts the reader task on `stdout`. Requests from the extension go to `host`.
    pub fn start(stdin: ChildStdin, stdout: ChildStdout, host: HostHandle) -> Arc<Self> {
        let client = Arc::new(Self {
            stdin: tokio::sync::Mutex::new(stdin),
            pending: Arc::new(Mutex::new(HashMap::new())),
            next_id: AtomicU64::new(1),
            asking: Arc::default(),
        });
        let asking = Arc::clone(&client.asking);
        let reader = Arc::downgrade(&client);
        let pending = Arc::clone(&client.pending);
        tokio::spawn(async move {
            let mut lines = BufReader::new(stdout).lines();
            // Dropped with the process: a request that waits for the user ends with it.
            let mut asks = JoinSet::new();
            while let Ok(Some(line)) = lines.next_line().await {
                let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                    tracing::debug!(extension = host.ext_id(), "extension_rpc_bad_line");
                    continue;
                };
                if msg["method"] == "secret.request" {
                    let Some(id) = msg.get("id").cloned() else {
                        continue;
                    };
                    let asked = host.request_secret(msg["params"].clone());
                    let writer = reader.clone();
                    let asking = Arc::clone(&asking);
                    asking.fetch_add(1, Ordering::SeqCst);
                    asks.spawn(async move {
                        let reply = reply(id, asked.await);
                        if let Some(c) = writer.upgrade() {
                            let _ = c.write(&reply).await;
                        }
                        asking.fetch_sub(1, Ordering::SeqCst);
                    });
                    while asks.try_join_next().is_some() {}
                    continue;
                }
                if msg.get("method").is_some() {
                    let reply = answer(&host, &msg);
                    if let (Some(reply), Some(c)) = (reply, reader.upgrade()) {
                        let _ = c.write(&reply).await;
                    }
                    continue;
                }
                let Some(id) = msg.get("id").and_then(Value::as_u64) else {
                    continue;
                };
                if let Some(tx) = pending.lock().remove(&id) {
                    let out = match msg.get("error") {
                        Some(e) => Err(e["message"].as_str().unwrap_or("error").to_string()),
                        None => Ok(msg.get("result").cloned().unwrap_or(Value::Null)),
                    };
                    let _ = tx.send(out);
                }
            }
            // The extension closed its output (exited): every waiting call fails now.
            for (_, tx) in pending.lock().drain() {
                let _ = tx.send(Err("extension exited".into()));
            }
        });
        client
    }

    /// Whether a request of the extension waits for the user: its process is not idle.
    pub fn asks_the_user(&self) -> bool {
        self.asking.load(Ordering::SeqCst) > 0
    }

    async fn write(&self, v: &Value) -> std::io::Result<()> {
        let mut line = v.to_string();
        line.push('\n');
        let mut w = self.stdin.lock().await;
        w.write_all(line.as_bytes()).await?;
        w.flush().await
    }

    /// Sends a request and waits up to [`REQUEST_TIMEOUT`] for its answer.
    pub async fn call(&self, method: &str, params: Value) -> Result<Value, String> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().insert(id, tx);
        let msg = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        if let Err(e) = self.write(&msg).await {
            self.pending.lock().remove(&id);
            return Err(format!("extension input closed: {e}"));
        }
        match tokio::time::timeout(REQUEST_TIMEOUT, rx).await {
            Ok(Ok(out)) => out,
            Ok(Err(_)) => Err("extension exited".into()),
            Err(_) => {
                self.pending.lock().remove(&id);
                Err(format!("{method} timed out"))
            }
        }
    }
}

/// The host's answer to one request of the extension (`None` for a notification).
fn answer(host: &HostHandle, msg: &Value) -> Option<Value> {
    let id = msg.get("id")?.clone();
    let p = msg.get("params").cloned().unwrap_or(Value::Null);
    let key = p["key"].as_str().unwrap_or("");
    let out: Result<Value, String> = match msg["method"].as_str().unwrap_or("") {
        "kv.get" => host.kv_get(key).map(|v| v.unwrap_or(Value::Null)),
        "kv.put" => host.kv_put(key, &p["value"]).map(|()| Value::Null),
        "timeline.emit" => host
            .emit_timeline_item(p["thread_id"].as_str().unwrap_or(""), &p["item"])
            .map(|()| Value::Null),
        "approval.request" => host
            .request_approval(
                p["title"].as_str().unwrap_or(""),
                p["detail"].as_str().unwrap_or(""),
            )
            .map(Value::String),
        other => Err(format!("unknown host method {other}")),
    };
    Some(reply(id, out))
}

fn reply(id: Value, out: Result<Value, String>) -> Value {
    match out {
        Ok(result) => json!({"jsonrpc": "2.0", "id": id, "result": result}),
        Err(message) => {
            json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32000, "message": message}})
        }
    }
}
