//! Echo: the test extension of the tier B host.
//!
//! JSON-RPC 2.0, one JSON object per line on stdin and stdout. It renders a text and a Ping
//! button, counts pings in its kv (`ext/dev.fondation.echo/pings`) and exercises the host
//! methods. `ECHO_CRASH=1` exits right after starting; `ECHO_ALLOC_MB=<n>` holds n MB.

use std::io::{BufRead, BufReader, Write};

use serde_json::{Value, json};

const ID: &str = "dev.fondation.echo";

struct Echo {
    out: std::io::Stdout,
    input: Box<dyn Iterator<Item = std::io::Result<String>>>,
    next_id: u64,
    pings: u64,
    /// The last approval answer the host sent (`event` `approval.resolved`).
    last_approval: Value,
}

impl Echo {
    fn send(&mut self, v: &Value) {
        let mut out = self.out.lock();
        let _ = writeln!(out, "{v}");
        let _ = out.flush();
    }

    /// Calls a host method and waits for its answer. Host requests that arrive meanwhile are
    /// not expected (the host sends one request at a time per caller).
    fn call(&mut self, method: &str, params: Value) -> Result<Value, String> {
        self.next_id += 1;
        let id = format!("e{}", self.next_id);
        self.send(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}));
        while let Some(Ok(line)) = self.input.next() {
            let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if msg["id"] == json!(id) && msg.get("method").is_none() {
                if let Some(e) = msg.get("error") {
                    return Err(e["message"].as_str().unwrap_or("error").to_string());
                }
                return Ok(msg["result"].clone());
            }
        }
        Err("host closed".into())
    }

    fn render(&self) -> Value {
        json!({
            "type": "stack",
            "axis": "vertical",
            "children": [
                {"type": "text", "text": "hello from echo"},
                {"type": "text", "text": format!("{} pings", self.pings), "style": "caption"},
                {"type": "button", "title": "Ping", "action": {"id": "ping"}},
            ],
        })
    }

    fn invoke(&mut self, action: &str) -> Result<Value, String> {
        match action {
            "ping" => {
                self.pings += 1;
                let key = format!("ext/{ID}/pings");
                self.call("kv.put", json!({"key": key, "value": self.pings}))?;
                Ok(json!({"pings": self.pings}))
            }
            "kv_probe" => {
                let inside = format!("ext/{ID}/probe");
                let put = self.call("kv.put", json!({"key": inside, "value": "ok"}));
                let got = self.call("kv.get", json!({"key": inside}));
                let outside = self.call(
                    "kv.put",
                    json!({"key": "core/ext/x/enabled", "value": true}),
                );
                Ok(json!({
                    "inside_put": put.is_ok(),
                    "inside_get": got.unwrap_or(Value::Null),
                    "outside_refused": outside.is_err(),
                }))
            }
            "approve" => {
                let id = self.call(
                    "approval.request",
                    json!({"title": "Echo wants to ping", "detail": "A test approval."}),
                )?;
                Ok(json!({"request_id": id}))
            }
            // The answer comes once the user decided; it names a file, never the value.
            "secret" => self.call(
                "secret.request",
                json!({"label": "Echo token", "reason": "A test secret."}),
            ),
            other => Err(format!("unknown action {other}")),
        }
    }

    fn handle(&mut self, msg: Value) -> Option<bool> {
        let method = msg.get("method")?.as_str()?.to_string();
        let id = msg.get("id").cloned();
        let params = msg.get("params").cloned().unwrap_or(Value::Null);
        let result: Result<Value, String> = match method.as_str() {
            "initialize" => Ok(json!({"name": "Echo"})),
            "ui.render" => Ok(self.render()),
            "action.invoke" => {
                let action = params["action_id"].as_str().unwrap_or("").to_string();
                self.invoke(&action)
            }
            "state" => Ok(json!({"pings": self.pings, "last_approval": self.last_approval})),
            "event" => {
                if params["event"]["type"] == "approval.resolved" {
                    self.last_approval = params["event"].clone();
                }
                Ok(Value::Null)
            }
            "shutdown" => {
                if let Some(id) = id {
                    self.send(&json!({"jsonrpc": "2.0", "id": id, "result": null}));
                }
                return Some(false);
            }
            other => Err(format!("unknown method {other}")),
        };
        if let Some(id) = id {
            let reply = match result {
                Ok(r) => json!({"jsonrpc": "2.0", "id": id, "result": r}),
                Err(e) => {
                    json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": e}})
                }
            };
            self.send(&reply);
        }
        Some(true)
    }
}

fn main() {
    if std::env::var("ECHO_CRASH").as_deref() == Ok("1") {
        std::process::exit(3);
    }
    // Held for the life of the process, every page touched so it counts as resident.
    let _ballast: Vec<u8> = std::env::var("ECHO_ALLOC_MB")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .map(|mb| vec![1u8; mb << 20])
        .unwrap_or_default();
    let stdin = std::io::stdin();
    let mut echo = Echo {
        out: std::io::stdout(),
        input: Box::new(BufReader::new(stdin).lines()),
        next_id: 0,
        pings: 0,
        last_approval: Value::Null,
    };
    while let Some(Ok(line)) = echo.input.next() {
        let Ok(msg) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if echo.handle(msg) == Some(false) {
            break;
        }
    }
}
