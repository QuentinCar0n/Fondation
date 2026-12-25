//! Reading a widget's sources on the Mac, and applying its actions.

use std::time::Duration;

use serde_json::{Map, Value, json};

use super::commands;
use super::spec::Widget;

const HTTP_TIMEOUT: Duration = Duration::from_secs(10);
const HTTP_MAX_BYTES: usize = 512 * 1024;
const COMMAND_MAX_BYTES: usize = 256 * 1024;
const COMMAND_DEFAULT_TIMEOUT: u64 = 20;
const COMMAND_MAX_TIMEOUT: u64 = 60;

/// Daemon data the `fondation` source kind reads (filled by the caller from the runtime).
#[derive(Debug, Clone, Default)]
pub struct FondationData {
    pub threads: Value,
    pub usage: Value,
}

/// `pointer`, then `pluck`, then `limit`, as the spec says.
pub fn shape(mut v: Value, source: &Value) -> Result<Value, String> {
    if let Some(p) = source.get("pointer").and_then(Value::as_str)
        && !p.is_empty()
    {
        v = v
            .pointer(p)
            .cloned()
            .ok_or_else(|| format!("pointer {p} found nothing"))?;
    }
    if let Some(field) = source.get("pluck").and_then(Value::as_str)
        && let Value::Array(items) = &v
    {
        v = Value::Array(
            items
                .iter()
                .map(|it| numeric(it.get(field).cloned().unwrap_or(Value::Null)))
                .collect(),
        );
    }
    if let Some(n) = source.get("limit").and_then(Value::as_u64)
        && let Value::Array(items) = &mut v
    {
        items.truncate(n as usize);
    }
    Ok(v)
}

/// "1.25" becomes 1.25; anything else stays.
fn numeric(v: Value) -> Value {
    if let Value::String(s) = &v
        && let Ok(f) = s.trim().parse::<f64>()
        && let Some(n) = serde_json::Number::from_f64(f)
    {
        return Value::Number(n);
    }
    v
}

/// Stdout or a body: JSON when it parses, else trimmed text.
pub fn parse_output(text: &str) -> Value {
    let t = text.trim();
    serde_json::from_str(t).unwrap_or_else(|_| Value::String(t.to_string()))
}

pub(super) fn expand_home(p: &str) -> String {
    match (p.strip_prefix("~"), std::env::var("HOME")) {
        (Some(rest), Ok(home)) => format!("{home}{rest}"),
        _ => p.to_string(),
    }
}

/// Runs `sh -c command` with a timeout; stdout, or an error with the first line of stderr.
pub async fn run_command(
    command: &str,
    cwd: Option<&str>,
    timeout_s: u64,
) -> Result<String, String> {
    let mut cmd = tokio::process::Command::new("/bin/sh");
    cmd.arg("-c")
        .arg(command)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let dir = cwd.map(expand_home).or_else(|| std::env::var("HOME").ok());
    if let Some(d) = dir.filter(|d| std::path::Path::new(d).is_dir()) {
        cmd.current_dir(d);
    }
    let child = cmd.spawn().map_err(|e| format!("could not start: {e}"))?;
    let out = tokio::time::timeout(
        Duration::from_secs(timeout_s.clamp(1, COMMAND_MAX_TIMEOUT)),
        child.wait_with_output(),
    )
    .await
    .map_err(|_| format!("timed out after {timeout_s} s"))?
    .map_err(|e| e.to_string())?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        let line = err.lines().find(|l| !l.trim().is_empty()).unwrap_or("");
        return Err(format!(
            "exit {}: {}",
            out.status.code().unwrap_or(-1),
            line.chars().take(200).collect::<String>()
        ));
    }
    if out.stdout.len() > COMMAND_MAX_BYTES {
        return Err(format!("more than {COMMAND_MAX_BYTES} bytes of output"));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

async fn http_get(source: &Value) -> Result<Value, String> {
    let url = source.get("url").and_then(Value::as_str).unwrap_or("");
    let client = reqwest::Client::builder()
        .timeout(HTTP_TIMEOUT)
        .user_agent("Fondation-Widgets/1")
        .build()
        .map_err(|e| e.to_string())?;
    let mut req = client.get(url);
    if let Some(h) = source.get("headers").and_then(Value::as_object) {
        for (k, v) in h {
            if let Some(v) = v.as_str() {
                req = req.header(k, v);
            }
        }
    }
    let resp = req.send().await.map_err(|e| e.without_url().to_string())?;
    let status = resp.status();
    if !status.is_success() {
        return Err(format!("HTTP {}", status.as_u16()));
    }
    let bytes = resp.bytes().await.map_err(|e| e.to_string())?;
    if bytes.len() > HTTP_MAX_BYTES {
        return Err(format!("more than {HTTP_MAX_BYTES} bytes"));
    }
    Ok(parse_output(&String::from_utf8_lossy(&bytes)))
}

/// Reads one source.
pub async fn read_source(source: &Value, fondation: &FondationData) -> Result<Value, String> {
    match source.get("kind").and_then(Value::as_str).unwrap_or("") {
        "static" => Ok(source.get("value").cloned().unwrap_or(Value::Null)),
        "http" => shape(http_get(source).await?, source),
        "command" => {
            let command = source.get("command").and_then(Value::as_str).unwrap_or("");
            let timeout = source
                .get("timeoutSeconds")
                .and_then(Value::as_u64)
                .unwrap_or(COMMAND_DEFAULT_TIMEOUT);
            let cwd = source.get("cwd").and_then(Value::as_str);
            let out = run_command(command, cwd, timeout).await?;
            shape(parse_output(&out), source)
        }
        "fondation" => match source.get("query").and_then(Value::as_str) {
            Some("threads") => Ok(fondation.threads.clone()),
            Some("usage") => Ok(fondation.usage.clone()),
            _ => Err("unknown fondation query".into()),
        },
        other => Err(format!("unknown source kind {other}")),
    }
}

/// Reads every source; a failing one keeps its previous value and records its error.
pub async fn resolve_all(w: &mut Widget, fondation: &FondationData, now_ms: i64) {
    let reads = w.sources.iter().map(|(name, src)| {
        let name = name.clone();
        let src = src.clone();
        let refusal = (src.get("kind").and_then(Value::as_str) == Some("command"))
            .then(|| {
                let command = src.get("command").and_then(Value::as_str).unwrap_or("");
                commands::refusal(w, command, src.get("cwd").and_then(Value::as_str))
            })
            .flatten();
        async move {
            match refusal {
                Some(why) => (name, Err(why)),
                None => (name, read_source(&src, fondation).await),
            }
        }
    });
    let results = futures_util::future::join_all(reads).await;
    let mut data = Map::new();
    let mut errors = Map::new();
    for (name, r) in results {
        match r {
            Ok(v) => {
                data.insert(name, v);
            }
            Err(e) => {
                if let Some(old) = w.resolved.data.get(&name) {
                    data.insert(name.clone(), old.clone());
                }
                errors.insert(name, Value::String(e));
            }
        }
    }
    w.resolved.data = data;
    w.resolved.errors = errors;
    w.resolved.updated_at_ms = now_ms;
}

/// What a tapped action asks of the caller after the state changed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum After {
    Nothing,
    Refresh,
    Command {
        command: String,
        cwd: Option<String>,
        refresh: bool,
    },
}

fn truthy(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_f64().is_some_and(|f| f != 0.0),
        Some(Value::String(s)) => !s.is_empty(),
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::Object(o)) => !o.is_empty(),
    }
}

/// Applies an action's state change. `initial` is the state the widget was saved with (for reset).
pub fn apply_action(
    state: &mut Map<String, Value>,
    initial: &Map<String, Value>,
    action: &Value,
) -> Result<After, String> {
    let key = action.get("key").and_then(Value::as_str).map(String::from);
    match action.get("kind").and_then(Value::as_str).unwrap_or("") {
        "set" => {
            let k = key.ok_or("set needs key")?;
            state.insert(k, action.get("value").cloned().unwrap_or(Value::Null));
        }
        "toggle" => {
            let k = key.ok_or("toggle needs key")?;
            let on = truthy(state.get(&k));
            state.insert(k, Value::Bool(!on));
        }
        "increment" => {
            let k = key.ok_or("increment needs key")?;
            let by = action.get("by").and_then(Value::as_f64).unwrap_or(1.0);
            let cur = state.get(&k).and_then(Value::as_f64).unwrap_or(0.0);
            let mut next = cur + by;
            if let Some(lo) = action.get("min").and_then(Value::as_f64) {
                next = next.max(lo);
            }
            if let Some(hi) = action.get("max").and_then(Value::as_f64) {
                next = next.min(hi);
            }
            state.insert(k, number(next));
        }
        "page" => {
            let list = action
                .get("list")
                .and_then(Value::as_str)
                .ok_or("page needs list")?;
            let by = action.get("by").and_then(Value::as_i64).unwrap_or(1);
            let k = format!("page.{list}");
            let cur = state.get(&k).and_then(Value::as_i64).unwrap_or(0);
            // The phone wraps the page by the item count; here it only never goes below 0.
            state.insert(k, json!((cur + by).max(0)));
        }
        "reset" => {
            *state = initial.clone();
        }
        "refresh" => return Ok(After::Refresh),
        "command" => {
            return Ok(After::Command {
                command: action
                    .get("command")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                cwd: action.get("cwd").and_then(Value::as_str).map(String::from),
                refresh: action.get("refresh").and_then(Value::as_bool) != Some(false),
            });
        }
        "open" => {}
        other => return Err(format!("unknown action kind {other}")),
    }
    Ok(After::Nothing)
}

fn number(f: f64) -> Value {
    if f.fract() == 0.0 && f.abs() < 9.0e15 {
        json!(f as i64)
    } else {
        serde_json::Number::from_f64(f).map_or(Value::Null, Value::Number)
    }
}
