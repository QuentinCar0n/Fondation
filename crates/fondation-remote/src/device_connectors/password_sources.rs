//! Password managers of the Passwords connector, besides the Fondation vault.
//!
//! - **OnePass** (the user's own manager, `/Applications/OnePass.app`): it ships a stdio MCP
//!   server, `Contents/Helpers/onepass-mcp --socket <container>/.onepass/mcp.sock`, a relay to
//!   the app. When the source is on, the daemon gives that server to every agent session
//!   (`session_mcp`, same command and args). OnePass identifies its client by code signature
//!   (the first ancestor of the relay that is not a launcher) and asks the user to pair an
//!   unknown signed client; every secret use is approved in OnePass (Touch ID or Face ID).
//!   The daemon launches the relay itself only for "Test": Fondation (`fondationd`) is then the
//!   client OnePass asks to pair ("Approve in OnePass").
//! - **1Password**: the official `op` CLI with the desktop app integration (biometric unlock in
//!   1Password). Agents get `onepassword_list` (names only) and `onepassword_get` (per-use
//!   approval in Fondation, value delivered like a vault secret, never in the transcript).
//!
//! `request_secret` looks in both through `secret_sources`.
//!
//! Nothing read from either manager is stored or logged: probes keep counts only.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::OnceLock;
use std::time::Duration;

use fondation_runtime::secrets::{ItemKind, SavedItem, SourceFailure};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;

pub const VAULT: &str = "vault";
pub const ONEPASS: &str = "onepass";
pub const ONEPASSWORD: &str = "onepassword";
/// MCP server name of OnePass as agents see it (`mcp__onepass__list_items`), as in its own
/// `onepass-mcp install` and the user's `~/.claude.json`.
pub const ONEPASS_SERVER_NAME: &str = "onepass";

const ONEPASS_APP: &str = "/Applications/OnePass.app";
const ONEPASS_HELPER: &str = "/Applications/OnePass.app/Contents/Helpers/onepass-mcp";
const PROBE_TIMEOUT: Duration = Duration::from_secs(20);
const OP_TIMEOUT: Duration = Duration::from_secs(60);
const OP_STATUS_TIMEOUT: Duration = Duration::from_secs(8);

/// Session note when OnePass is given to an agent.
pub const ONEPASS_NOTE: &str = "OnePass (the user's password manager) is available through the `onepass` MCP tools. Prefer run_with_secrets or fill_template so values never enter the conversation; never print, echo or commit a secret value. Every secret use is approved by the user in OnePass.";

/// Last known state of a source. Counts only, never a name or a value.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Probe {
    pub at_ms: i64,
    /// connected | approve | locked | not_installed | cli_missing | integration_off |
    /// installing | error | unchecked
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub items: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vaults: Option<u64>,
    /// Vaults the user has, when the manager says so. `vaults` counts those Fondation sees.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vaults_total: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

impl Probe {
    pub fn new(status: &str, message: Option<String>) -> Self {
        Self {
            at_ms: crate::now_ms(),
            status: status.into(),
            items: None,
            vaults: None,
            vaults_total: None,
            message,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SourceState {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub probe: Option<Probe>,
}

/// Persisted state of the two external sources (`device_connectors.password_sources`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Sources {
    #[serde(default)]
    pub onepass: SourceState,
    #[serde(default)]
    pub onepassword: SourceState,
}

impl Sources {
    pub fn get(&self, id: &str) -> Option<&SourceState> {
        match id {
            ONEPASS => Some(&self.onepass),
            ONEPASSWORD => Some(&self.onepassword),
            _ => None,
        }
    }
    pub fn get_mut(&mut self, id: &str) -> Option<&mut SourceState> {
        match id {
            ONEPASS => Some(&mut self.onepass),
            ONEPASSWORD => Some(&mut self.onepassword),
            _ => None,
        }
    }
}

fn home() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/"))
}

// ── OnePass ──

/// Command line of the OnePass MCP relay.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OnePassLaunch {
    pub command: PathBuf,
    pub args: Vec<String>,
}

impl OnePassLaunch {
    pub fn installed(&self) -> bool {
        self.command.is_file()
    }
}

/// The relay as the user configured it for Claude Code (`~/.claude.json` `mcpServers.onepass`),
/// or OnePass's helper with no argument: the helper finds its own app's socket, so Fondation never
/// names OnePass's container. `FONDATION_ONEPASS_MCP` / `FONDATION_ONEPASS_SOCKET` override (tests).
pub fn onepass_launch() -> OnePassLaunch {
    static CACHED: OnceLock<OnePassLaunch> = OnceLock::new();
    if let Some(cmd) = std::env::var_os("FONDATION_ONEPASS_MCP") {
        let socket = std::env::var("FONDATION_ONEPASS_SOCKET").unwrap_or_default();
        return OnePassLaunch {
            command: PathBuf::from(cmd),
            args: vec!["--socket".into(), socket],
        };
    }
    CACHED
        .get_or_init(|| {
            let home = home();
            std::fs::read(home.join(".claude.json"))
                .ok()
                .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
                .and_then(|v| launch_from_claude_config(&v))
                .unwrap_or_else(|| OnePassLaunch {
                    command: PathBuf::from(ONEPASS_HELPER),
                    args: Vec::new(),
                })
        })
        .clone()
}

/// Brings the installed OnePass to the front, where the user unlocks it.
pub async fn open_onepass() {
    if cfg!(target_os = "macos") {
        let opened = tokio::process::Command::new("/usr/bin/open")
            .args(["-a", ONEPASS_APP])
            .status()
            .await;
        if !opened.is_ok_and(|s| s.success()) {
            tracing::warn!("onepass_open_failed");
        }
    }
}

/// `mcpServers.onepass` of a Claude config, only when it runs OnePass's own relay.
pub fn launch_from_claude_config(v: &Value) -> Option<OnePassLaunch> {
    let e = v.pointer("/mcpServers/onepass")?;
    let command = e.get("command")?.as_str()?;
    if !command.ends_with("/onepass-mcp") {
        return None;
    }
    let args: Vec<String> = e
        .get("args")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|x| x.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();
    Some(OnePassLaunch {
        command: PathBuf::from(command),
        args,
    })
}

/// The `onepass` stdio server for an agent session.
pub fn onepass_session_server(launch: &OnePassLaunch) -> fondation_providers::SessionMcpServer {
    fondation_providers::SessionMcpServer {
        name: ONEPASS_SERVER_NAME.into(),
        stdio: Some(fondation_providers::SessionMcpStdio {
            command: launch.command.display().to_string(),
            args: launch.args.clone(),
        }),
        ..Default::default()
    }
}

/// Status of a OnePass tool error text (OnePass messages never carry a value).
fn classify_onepass_error(text: &str) -> &'static str {
    let t = text.to_lowercase();
    if t.contains("not paired") || t.contains("lease expired") {
        "approve"
    } else if t.contains("locked or not running") || t.contains("locked") {
        "locked"
    } else {
        "error"
    }
}

fn short(text: &str) -> String {
    let line = text
        .lines()
        .rev()
        .find(|l| !l.trim().is_empty())
        .unwrap_or("")
        .trim();
    line.chars().take(200).collect()
}

/// The JSON of an OnePass tool result (`{"untrusted_vault_data": [...]}`).
fn onepass_json(result: &Value) -> Option<Value> {
    serde_json::from_str(result.pointer("/content/0/text")?.as_str()?).ok()
}

/// "No items": an empty list in words.
fn says_none(result: &Value) -> bool {
    result
        .pointer("/content/0/text")
        .and_then(Value::as_str)
        .is_some_and(|t| t.trim().to_lowercase().starts_with("no "))
}

/// Entries of an OnePass tool result.
fn onepass_entries(v: &Value) -> Option<&Vec<Value>> {
    match v.get("untrusted_vault_data").unwrap_or(v) {
        Value::Array(a) => Some(a),
        Value::Object(o) => o.values().find_map(Value::as_array),
        _ => None,
    }
}

/// An item of OnePass's `list_items`. Its fields are not documented: a site, a kind or a vault
/// name is used when it is there, and an item without a site is only ever proposed.
pub fn onepass_item(v: &Value) -> Option<SavedItem> {
    let text = |keys: &[&str]| {
        keys.iter()
            .find_map(|k| v.get(k).and_then(Value::as_str))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
    };
    let title = text(&["title", "name"])?;
    let sites = ["url", "website", "domain", "urls", "websites", "domains"]
        .iter()
        .filter_map(|k| v.get(k))
        .flat_map(|x| match x {
            Value::Array(a) => a.iter().collect(),
            one => vec![one],
        })
        .filter_map(|x| x.as_str().or_else(|| x["href"].as_str()))
        .map(String::from)
        .collect();
    let kind = match text(&["type", "kind", "category"])
        .unwrap_or_default()
        .to_lowercase()
        .replace([' ', '-'], "_")
        .as_str()
    {
        "login" => ItemKind::Login,
        "password" => ItemKind::Password,
        "api_credential" | "api_key" | "token" => ItemKind::Token,
        _ => ItemKind::Other,
    };
    Some(SavedItem {
        id: text(&["id", "item_id"]).unwrap_or_else(|| title.clone()),
        title,
        vault: text(&["vault", "vault_name"])
            .or_else(|| v.pointer("/vault/name")?.as_str().map(String::from)),
        account: text(&["username"]),
        sites,
        kind,
    })
}

/// What OnePass lets Fondation see. The items stay in memory for the request that looks.
pub struct OnePassView {
    pub probe: Probe,
    pub items: Vec<Value>,
}

impl From<Probe> for OnePassView {
    fn from(probe: Probe) -> Self {
        Self {
            probe,
            items: vec![],
        }
    }
}

/// Connects to OnePass the way an agent does and counts vaults and items (metadata only).
/// The first run makes OnePass ask the user to pair Fondation.
pub async fn probe_onepass(launch: &OnePassLaunch) -> Probe {
    look_in_onepass(launch).await.probe
}

/// The same, with the names of the items.
pub async fn look_in_onepass(launch: &OnePassLaunch) -> OnePassView {
    if !launch.installed() {
        return Probe::new(
            "not_installed",
            Some("OnePass is not installed in /Applications.".into()),
        )
        .into();
    }
    match tokio::time::timeout(PROBE_TIMEOUT, onepass_session(launch)).await {
        Ok(p) => p,
        Err(_) => Probe::new(
            "approve",
            Some("No answer from OnePass. Look for the pairing prompt in OnePass on this Mac, approve Fondation, then press Test again.".into()),
        )
        .into(),
    }
}

async fn onepass_session(launch: &OnePassLaunch) -> OnePassView {
    let mut child = match Command::new(&launch.command)
        .args(&launch.args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(c) => c,
        Err(e) => {
            return Probe::new("error", Some(format!("Could not start onepass-mcp: {e}"))).into();
        }
    };
    let (Some(mut stdin), Some(stdout), Some(stderr)) =
        (child.stdin.take(), child.stdout.take(), child.stderr.take())
    else {
        return Probe::new("error", Some("onepass-mcp has no pipes.".into())).into();
    };
    let mut lines = BufReader::new(stdout).lines();
    let mut errs = BufReader::new(stderr).lines();
    let init = json!({
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {
            "protocolVersion": "2025-03-26",
            "capabilities": {},
            "clientInfo": { "name": "fondation", "version": env!("CARGO_PKG_VERSION") }
        }
    });
    if !send_line(&mut stdin, &init).await || answer(&mut lines, 1).await.is_none() {
        return relay_gone(&mut errs).await.into();
    }
    send_line(
        &mut stdin,
        &json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }),
    )
    .await;
    let call = |id: u64, name: &str| json!({ "jsonrpc": "2.0", "id": id, "method": "tools/call", "params": { "name": name, "arguments": {} } });
    let mut seen = OnePassView::from(Probe::new("connected", None));
    for (id, tool) in [(2u64, "list_vaults"), (3, "list_items")] {
        if !send_line(&mut stdin, &call(id, tool)).await {
            return relay_gone(&mut errs).await.into();
        }
        let Some(resp) = answer(&mut lines, id).await else {
            return relay_gone(&mut errs).await.into();
        };
        let result = resp.get("result").cloned().unwrap_or(Value::Null);
        if let Some(err) = resp.get("error") {
            let text = err
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("error");
            return Probe::new(classify_onepass_error(text), Some(short(text))).into();
        }
        if result.get("isError").and_then(Value::as_bool) == Some(true) {
            let text = result
                .pointer("/content/0/text")
                .and_then(Value::as_str)
                .unwrap_or("error");
            return Probe::new(classify_onepass_error(text), Some(short(text))).into();
        }
        let data = onepass_json(&result).unwrap_or(Value::Null);
        let entries = onepass_entries(&data);
        if tool == "list_items" && entries.is_none() && !says_none(&result) {
            let text = "OnePass gave no list of items.".to_string();
            return Probe::new("error", Some(text)).into();
        }
        let n = entries.map(|a| a.len() as u64);
        if tool == "list_vaults" {
            seen.probe.vaults = n;
            // Only OnePass knows how many vaults it did not expose.
            seen.probe.vaults_total = data.get("total_vaults").and_then(Value::as_u64);
        } else {
            seen.probe.items = n;
            seen.items = entries.cloned().unwrap_or_default();
        }
    }
    drop(child);
    seen
}

async fn send_line(stdin: &mut tokio::process::ChildStdin, v: &Value) -> bool {
    let mut b = serde_json::to_vec(v).unwrap_or_default();
    b.push(b'\n');
    stdin.write_all(&b).await.is_ok() && stdin.flush().await.is_ok()
}

/// Reads until the response `id`; `None` when the relay ends first.
async fn answer(
    lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    id: u64,
) -> Option<Value> {
    while let Ok(Some(l)) = lines.next_line().await {
        if let Ok(v) = serde_json::from_str::<Value>(&l)
            && v.get("id").and_then(Value::as_u64) == Some(id)
        {
            return Some(v);
        }
    }
    None
}

/// The relay ended: its last stderr line says why (never a value).
async fn relay_gone(errs: &mut tokio::io::Lines<BufReader<tokio::process::ChildStderr>>) -> Probe {
    let mut last = String::new();
    while let Ok(Ok(Some(l))) =
        tokio::time::timeout(Duration::from_millis(500), errs.next_line()).await
    {
        last = l;
    }
    let msg = short(&last);
    if msg.is_empty() {
        return Probe::new("locked", Some("OnePass is locked or not running.".into()));
    }
    Probe::new(classify_onepass_error(&msg), Some(msg))
}

// ── 1Password ──

/// The `op` CLI: `FONDATION_OP_PATH`, Homebrew, then `PATH`.
pub fn find_op() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("FONDATION_OP_PATH") {
        let p = PathBuf::from(p);
        return p.is_file().then_some(p);
    }
    let mut cands = vec![
        PathBuf::from("/opt/homebrew/bin/op"),
        PathBuf::from("/usr/local/bin/op"),
    ];
    if let Some(path) = std::env::var_os("PATH") {
        cands.extend(std::env::split_paths(&path).map(|d| d.join("op")));
    }
    cands.into_iter().find(|p| p.is_file())
}

pub fn find_brew() -> Option<PathBuf> {
    ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        .into_iter()
        .map(PathBuf::from)
        .find(|p| p.is_file())
}

/// `[ERROR] 2026/12/14 10:00:00 account is not signed in` -> `account is not signed in`.
fn op_error(stderr: &[u8]) -> String {
    let s = String::from_utf8_lossy(stderr);
    let line = short(&s);
    let line = line
        .strip_prefix("[ERROR]")
        .map(str::trim)
        .unwrap_or(&line)
        .to_string();
    // Drop the date and time op puts first.
    let mut parts = line.splitn(3, ' ');
    match (parts.next(), parts.next(), parts.next()) {
        (Some(d), Some(t), Some(rest)) if d.contains('/') && t.contains(':') => rest.to_string(),
        _ => line,
    }
}

async fn run_op(op: &Path, args: &[&str], timeout: Duration) -> Result<Vec<u8>, String> {
    run_op_as(op, None, args, timeout).await
}

/// `account`: another account than the default one of `op`.
async fn run_op_as(
    op: &Path,
    account: Option<&str>,
    args: &[&str],
    timeout: Duration,
) -> Result<Vec<u8>, String> {
    let fut = Command::new(op)
        .args(args)
        .envs(account.map(|a| ("OP_ACCOUNT", a)))
        .env("PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .output();
    match tokio::time::timeout(timeout, fut).await {
        Err(_) => Err(
            "1Password did not answer in time (an unlock prompt may be waiting in 1Password)."
                .into(),
        ),
        Ok(Err(e)) => Err(format!("Could not run op: {e}")),
        Ok(Ok(out)) if out.status.success() => Ok(out.stdout),
        Ok(Ok(out)) => Err(op_error(&out.stderr)),
    }
}

/// The accounts of the 1Password app. One entry without a name when `op` has a single one.
async fn op_accounts(op: &Path) -> Vec<Option<String>> {
    let args = ["account", "list", "--format", "json"];
    let list = run_op(op, &args, OP_STATUS_TIMEOUT).await.ok();
    let ids: Vec<_> = list
        .and_then(|out| serde_json::from_slice::<Vec<Value>>(&out).ok())
        .into_iter()
        .flatten()
        .filter_map(|a| a["account_uuid"].as_str().map(String::from))
        .collect();
    if ids.len() < 2 {
        return vec![None];
    }
    ids.into_iter().map(Some).collect()
}

/// The account of each item of the last searches, when there are several accounts. Item ids are
/// unique in 1Password.
fn item_accounts() -> &'static Mutex<HashMap<String, String>> {
    static ACCOUNTS: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    ACCOUNTS.get_or_init(Mutex::default)
}

fn account_of(item: &str) -> Option<String> {
    item_accounts().lock().get(item).cloned()
}

/// A list of `op` from every account. An account that is locked may have what is looked for; one
/// that fails in another way does not hide the others.
async fn op_list(op: &Path, args: &[&str]) -> Result<Vec<Value>, String> {
    let (mut out, mut worked, mut failed) = (Vec::new(), false, None);
    for account in op_accounts(op).await {
        let list = run_op_as(op, account.as_deref(), args, OP_TIMEOUT)
            .await
            .and_then(|json| {
                serde_json::from_slice::<Vec<Value>>(&json)
                    .map_err(|_| "Unreadable answer from op.".to_string())
            });
        match list {
            Ok(list) => {
                if let Some(account) = account {
                    let ids = list.iter().filter_map(|i| i["id"].as_str());
                    let owned = ids.map(|id| (id.to_string(), account.clone()));
                    item_accounts().lock().extend(owned);
                }
                worked = true;
                out.extend(list);
            }
            Err(e) if signin_status(&e) == "locked" => return Err(e),
            Err(e) => failed = failed.or(Some(e)),
        }
    }
    match failed {
        Some(e) if !worked => Err(e),
        _ => Ok(out),
    }
}

/// Status without any unlock prompt: is the CLI there, is the app integration on.
pub async fn onepassword_status(op: Option<&Path>) -> Probe {
    let Some(op) = op else {
        return Probe::new(
            "cli_missing",
            Some("Install the 1Password CLI (op), then turn on the app integration.".into()),
        );
    };
    match run_op(
        op,
        &["account", "list", "--format", "json"],
        OP_STATUS_TIMEOUT,
    )
    .await
    {
        Ok(out) => {
            let n = serde_json::from_slice::<Value>(&out)
                .ok()
                .and_then(|v| v.as_array().map(|a| a.len()))
                .unwrap_or(0);
            if n == 0 {
                Probe::new(
                    "integration_off",
                    Some("Open 1Password > Settings > Developer and turn on \"Integrate with 1Password CLI\".".into()),
                )
            } else {
                let mut p = Probe::new(
                    "connected",
                    Some(format!(
                        "{n} account{} through the 1Password app. 1Password asks you to unlock on first use.",
                        if n == 1 { "" } else { "s" }
                    )),
                );
                p.vaults = None;
                p
            }
        }
        Err(e) => Probe::new("error", Some(e)),
    }
}

/// "Test": counts vaults and items (may show the 1Password unlock prompt).
pub async fn onepassword_test(op: Option<&Path>) -> Probe {
    let status = onepassword_status(op).await;
    let Some(op) = op.filter(|_| status.status == "connected") else {
        return status;
    };
    let vaults = match op_list(op, &["vault", "list", "--format", "json"]).await {
        Ok(list) => Some(list.len() as u64),
        Err(e) => return Probe::new(signin_status(&e), Some(e)),
    };
    let items = match op_list(op, &["item", "list", "--format", "json"]).await {
        Ok(list) => Some(list.len() as u64),
        Err(e) => return Probe::new(signin_status(&e), Some(e)),
    };
    let mut p = Probe::new(
        "connected",
        Some("Signed in through the 1Password app.".into()),
    );
    p.vaults = vaults;
    p.items = items;
    p
}

pub fn signin_status(err: &str) -> &'static str {
    let e = err.to_lowercase();
    if e.contains("integration") || e.contains("no accounts configured") {
        "integration_off"
    } else if e.contains("not signed in")
        || e.contains("authorization")
        || e.contains("dismissed")
        || e.contains("did not answer")
    {
        "locked"
    } else {
        "error"
    }
}

/// Every item 1Password lets `op` see (in one vault, or in all), without its fields.
pub async fn onepassword_items(
    op: &Path,
    vault: Option<&str>,
) -> Result<Vec<SavedItem>, SourceFailure> {
    let mut args = vec!["item", "list", "--format", "json"];
    if let Some(v) = vault {
        args.extend(["--vault", v]);
    }
    let list = op_list(op, &args)
        .await
        .map_err(|e| SourceFailure::new(signin_status(&e), e))?;
    let text = |i: &Value, at: &str| i.pointer(at).and_then(Value::as_str).map(String::from);
    Ok(list
        .iter()
        .filter_map(|i| {
            Some(SavedItem {
                id: text(i, "/id")?,
                title: text(i, "/title")?,
                vault: text(i, "/vault/name"),
                account: text(i, "/additional_information").filter(|_| i["category"] == "LOGIN"),
                sites: i["urls"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|u| u["href"].as_str().map(String::from))
                    .collect(),
                kind: match i["category"].as_str().unwrap_or("") {
                    "LOGIN" => ItemKind::Login,
                    "PASSWORD" => ItemKind::Password,
                    "API_CREDENTIAL" => ItemKind::Token,
                    _ => ItemKind::Other,
                },
            })
        })
        .collect())
}

/// The one item with this id or title, from its metadata: what the approval card names.
pub async fn onepassword_find(
    op: &Path,
    wanted: &str,
    vault: Option<&str>,
) -> Result<SavedItem, String> {
    let mut items = onepassword_items(op, vault).await.map_err(|e| e.message)?;
    if let Some(i) = items.iter().position(|i| i.id == wanted) {
        return Ok(items.swap_remove(i));
    }
    let title = wanted.to_lowercase();
    items.retain(|i| i.title.trim().to_lowercase() == title);
    match items.len() {
        0 => Err(format!(
            "No 1Password item is named {wanted:?}. Call onepassword_list for the names."
        )),
        1 => Ok(items.remove(0)),
        _ => Err(format!(
            "Several 1Password items are named {wanted:?}. Ask again with item set to an id from onepassword_list."
        )),
    }
}

/// One item, to find its fields. Only after the user approved its use.
pub async fn onepassword_item(op: &Path, id: &str) -> Result<Value, SourceFailure> {
    let args = ["item", "get", id, "--format", "json"];
    let out = run_op_as(op, account_of(id).as_deref(), &args, OP_TIMEOUT)
        .await
        .map_err(|e| SourceFailure::new(signin_status(&e), e))?;
    serde_json::from_slice(&out)
        .map_err(|_| SourceFailure::new("error", "Unreadable answer from op."))
}

/// `onepassword_list`: item names (id, title, vault, category), never fields or values.
pub async fn onepassword_list(op: &Path, vault: Option<&str>) -> Result<Value, String> {
    let mut args = vec!["item", "list", "--format", "json"];
    if let Some(v) = vault {
        args.extend(["--vault", v]);
    }
    let items: Vec<Value> = op_list(op, &args)
        .await?
        .iter()
        .map(|i| {
            json!({
                "id": i.get("id").and_then(Value::as_str).unwrap_or(""),
                "name": i.get("title").and_then(Value::as_str).unwrap_or(""),
                "vault": i.pointer("/vault/name").and_then(Value::as_str).unwrap_or(""),
                "category": i.get("category").and_then(Value::as_str).unwrap_or("").to_lowercase(),
            })
        })
        .collect();
    Ok(json!({ "count": items.len(), "items": items }))
}

/// Secret reference of `field` in an item (`op item get` JSON without values): by label, id or
/// purpose (`password`, `username`), with ids so names with `/` still work.
pub fn field_reference(item: &Value, field: &str) -> Option<(String, String)> {
    let vault = item.pointer("/vault/id")?.as_str()?;
    let item_id = item.get("id")?.as_str()?;
    let want = field.trim().to_lowercase();
    let fields = item.get("fields")?.as_array()?;
    let f = fields
        .iter()
        .find(|f| {
            f.get("label")
                .and_then(Value::as_str)
                .map(str::to_lowercase)
                .as_deref()
                == Some(&want)
        })
        .or_else(|| {
            fields.iter().find(|f| {
                f.get("id")
                    .and_then(Value::as_str)
                    .map(str::to_lowercase)
                    .as_deref()
                    == Some(&want)
            })
        })
        .or_else(|| {
            fields.iter().find(|f| {
                f.get("purpose")
                    .and_then(Value::as_str)
                    .map(str::to_lowercase)
                    .as_deref()
                    == Some(&want)
            })
        })?;
    let fid = f.get("id")?.as_str()?;
    let label = f
        .get("label")
        .and_then(Value::as_str)
        .unwrap_or(fid)
        .to_string();
    let reference = match f.pointer("/section/id").and_then(Value::as_str) {
        Some(s) if !s.is_empty() && s != "add more" => format!("op://{vault}/{item_id}/{s}/{fid}"),
        _ => format!("op://{vault}/{item_id}/{fid}"),
    };
    Some((label, reference))
}

/// Field labels of an item, for an error message (never values).
fn field_labels(item: &Value) -> Vec<String> {
    item.get("fields")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|f| f.get("label").and_then(Value::as_str))
                .filter(|l| !l.is_empty())
                .take(20)
                .map(String::from)
                .collect()
        })
        .unwrap_or_default()
}

/// The reference of `field` in an item. Only after the user approved its use.
pub async fn onepassword_resolve(
    op: &Path,
    item: &str,
    field: &str,
    vault: Option<&str>,
) -> Result<String, String> {
    let mut args = vec!["item", "get", item, "--format", "json"];
    if let Some(v) = vault {
        args.extend(["--vault", v]);
    }
    let out = run_op_as(op, account_of(item).as_deref(), &args, OP_TIMEOUT).await?;
    let v: Value =
        serde_json::from_slice(&out).map_err(|_| "Unreadable answer from op.".to_string())?;
    let title = v.get("title").and_then(Value::as_str).unwrap_or(item);
    let (_, reference) = field_reference(&v, field).ok_or_else(|| {
        format!(
            "No field {field:?} in {title:?}. Fields: {}.",
            field_labels(&v).join(", ")
        )
    })?;
    Ok(reference)
}

/// The value behind a reference. Never logged; the caller delivers it as a file or a secretRef.
pub async fn onepassword_read(op: &Path, reference: &str) -> Result<String, String> {
    // op://<vault>/<item>/...
    let account = reference.split('/').nth(3).and_then(account_of);
    let args = ["read", "--no-newline", reference];
    let out = run_op_as(op, account.as_deref(), &args, OP_TIMEOUT).await?;
    String::from_utf8(out).map_err(|_| "The field is not text.".to_string())
}

/// `brew install --cask 1password-cli`, after the user confirmed it in the app.
pub async fn install_op_cli() -> Result<(), String> {
    let brew = find_brew().ok_or_else(|| {
        "Homebrew is not installed. Install the 1Password CLI from https://developer.1password.com/docs/cli/get-started/".to_string()
    })?;
    let fut = Command::new(brew)
        .args(["install", "--cask", "1password-cli"])
        .env(
            "PATH",
            "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        )
        .env("HOMEBREW_NO_AUTO_UPDATE", "1")
        .env("NONINTERACTIVE", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .output();
    match tokio::time::timeout(Duration::from_secs(600), fut).await {
        Err(_) => Err("brew took too long.".into()),
        Ok(Err(e)) => Err(format!("Could not run brew: {e}")),
        Ok(Ok(o)) if o.status.success() => Ok(()),
        Ok(Ok(o)) => Err(short(&String::from_utf8_lossy(&o.stderr))),
    }
}

/// Wire text of a status for the apps.
pub fn status_label(status: &str) -> &'static str {
    match status {
        "connected" => "Connected",
        "approve" => "Approve in OnePass",
        "locked" => "Locked",
        "not_installed" => "Not installed",
        "cli_missing" => "CLI not installed",
        "integration_off" => "App integration off",
        "installing" => "Installing…",
        "unchecked" => "Not checked",
        "off" => "Off",
        "setup" => "Set up",
        _ => "Error",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_config_entry_is_reused_only_for_onepass_relay() {
        let v = json!({ "mcpServers": { "onepass": {
            "type": "stdio",
            "command": "/Applications/OnePass.app/Contents/Helpers/onepass-mcp",
            "args": ["--socket", "/x/mcp.sock"]
        }}});
        let l = launch_from_claude_config(&v).unwrap();
        assert_eq!(l.args, vec!["--socket", "/x/mcp.sock"]);
        let other = json!({ "mcpServers": { "onepass": { "command": "/bin/sh", "args": [] }}});
        assert!(launch_from_claude_config(&other).is_none());
        let s = onepass_session_server(&l);
        assert_eq!(s.name, "onepass");
        assert_eq!(s.stdio.unwrap().args[1], "/x/mcp.sock");
    }

    #[test]
    fn onepass_errors_map_to_statuses() {
        assert_eq!(
            classify_onepass_error("client not paired: run onepass clients pair --surface mcp"),
            "approve"
        );
        assert_eq!(
            classify_onepass_error(
                "lease expired: approve the renewal on your Mac or iPhone, then call again"
            ),
            "approve"
        );
        assert_eq!(
            classify_onepass_error("OnePass is locked or not running. Unlock it, then try again."),
            "locked"
        );
        assert_eq!(
            classify_onepass_error("stored data failed verification"),
            "error"
        );
    }

    #[test]
    fn counts_untrusted_vault_data() {
        let r = json!({ "content": [{ "type": "text", "text": "{\"notice\":\"n\",\"untrusted_vault_data\":[{},{},{}]}" }] });
        assert_eq!(
            onepass_entries(&onepass_json(&r).unwrap()).unwrap().len(),
            3
        );
    }

    #[test]
    fn op_error_drops_prefix_and_date() {
        assert_eq!(
            op_error(b"[ERROR] 2026/12/14 10:00:00 account is not signed in\n"),
            "account is not signed in"
        );
        assert_eq!(op_error(b"plain failure"), "plain failure");
    }

    #[test]
    fn field_reference_by_label_purpose_and_section() {
        let item = json!({
            "id": "itm1", "title": "GitHub", "vault": { "id": "v1", "name": "Private" },
            "fields": [
                { "id": "username", "label": "username", "purpose": "USERNAME" },
                { "id": "password", "label": "password", "purpose": "PASSWORD" },
                { "id": "f9", "label": "API token", "section": { "id": "sec1", "label": "Dev" } }
            ]
        });
        assert_eq!(
            field_reference(&item, "password").unwrap().1,
            "op://v1/itm1/password"
        );
        assert_eq!(
            field_reference(&item, "API Token").unwrap().1,
            "op://v1/itm1/sec1/f9"
        );
        assert!(field_reference(&item, "pin").is_none());
        assert_eq!(field_labels(&item).len(), 3);
    }

    #[tokio::test]
    async fn missing_tools_report_their_status() {
        let l = OnePassLaunch {
            command: "/nonexistent/onepass-mcp".into(),
            args: vec![],
        };
        assert_eq!(probe_onepass(&l).await.status, "not_installed");
        assert_eq!(onepassword_status(None).await.status, "cli_missing");
    }

    /// A fake relay that answers like OnePass for an unpaired client.
    #[cfg(unix)]
    #[tokio::test]
    async fn probe_reads_counts_and_pairing_refusal() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let write = |name: &str, body: &str| {
            let p = dir.path().join(name);
            std::fs::write(&p, body).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
            p
        };
        let ok = write(
            "ok.sh",
            r#"#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"id":1'*) echo '{"jsonrpc":"2.0","id":1,"result":{}}' ;;
    *list_vaults*) echo '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"{\"untrusted_vault_data\":[{\"id\":\"a\"}]}"}]}}' ;;
    *list_items*) echo '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"{\"notice\":\"x\",\"untrusted_vault_data\":[{},{}]}"}]}}' ;;
  esac
done
"#,
        );
        let p = probe_onepass(&OnePassLaunch {
            command: ok,
            args: vec![],
        })
        .await;
        assert_eq!(
            (p.status.as_str(), p.vaults, p.items),
            ("connected", Some(1), Some(2))
        );
        let unpaired = write(
            "unpaired.sh",
            r#"#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"id":1'*) echo '{"jsonrpc":"2.0","id":1,"result":{}}' ;;
    *list_vaults*) echo '{"jsonrpc":"2.0","id":2,"result":{"isError":true,"content":[{"type":"text","text":"client not paired: run onepass clients pair --surface mcp"}]}}' ;;
  esac
done
"#,
        );
        let p = probe_onepass(&OnePassLaunch {
            command: unpaired,
            args: vec![],
        })
        .await;
        assert_eq!(p.status, "approve");
        let away = write(
            "away.sh",
            "#!/bin/sh\necho 'onepass-mcp: OnePass is locked or not running.' >&2\nexit 1\n",
        );
        let p = probe_onepass(&OnePassLaunch {
            command: away,
            args: vec![],
        })
        .await;
        assert_eq!(p.status, "locked");
    }
}
