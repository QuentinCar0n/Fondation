//! Live model list of a Claude CLI instance and the models its account refused.
//!
//! The CLI lists the models it offers to its account in the answer to an `initialize` control
//! request (`--input-format stream-json`): no turn, no token. The list is read behind the status
//! calls at most every [`LIVE_CATALOG_TTL`], past the cache on "Refresh models", and a failed
//! read keeps the last good list. A model the account refused in a real turn
//! (`model_not_found`) moves the default to a fallback until a success on it or a live list that
//! names it.

use std::collections::HashSet;
use std::path::Path;
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

use crate::claude_session;
use crate::model_catalog::{self, ClaudeLiveCatalog};

/// How long a live Claude model list is kept before a status call reads it again.
pub const LIVE_CATALOG_TTL: Duration = Duration::from_secs(600);
/// How long the `initialize` probe may take before the CLI is killed.
pub const LIVE_CATALOG_TIMEOUT: Duration = Duration::from_secs(15);

pub struct LiveCatalogCache {
    /// How long a probe may take ([`LIVE_CATALOG_TIMEOUT`]; shorter in tests).
    timeout: Mutex<Duration>,
    /// Last good list; a failed probe keeps it.
    catalog: Mutex<Option<ClaudeLiveCatalog>>,
    /// Start of the last probe (good or not): the TTL counts from it.
    last_try: Mutex<Option<Instant>>,
    /// Unix time (seconds) of the last good list.
    listed_at: Mutex<Option<u64>>,
    in_flight: std::sync::atomic::AtomicBool,
    /// Slugs the account refused in a real turn.
    refused: Mutex<HashSet<String>>,
}

impl Default for LiveCatalogCache {
    fn default() -> Self {
        Self {
            timeout: Mutex::new(LIVE_CATALOG_TIMEOUT),
            catalog: Default::default(),
            last_try: Default::default(),
            listed_at: Default::default(),
            in_flight: Default::default(),
            refused: Default::default(),
        }
    }
}

impl LiveCatalogCache {
    pub fn set_timeout(&self, timeout: Duration) {
        *self.timeout.lock() = timeout;
    }

    pub fn catalog(&self) -> Option<ClaudeLiveCatalog> {
        self.catalog.lock().clone()
    }

    /// `("agent", listed_at)` once a live list arrived: Settings shows "Listed live by ...".
    pub fn source(&self) -> Option<(String, Option<u64>)> {
        self.catalog.lock().as_ref()?;
        Some(("agent".to_string(), *self.listed_at.lock()))
    }

    /// Claims the probe: false when one runs or the last one is recent (unless `force`).
    fn claim(&self, force: bool) -> bool {
        use std::sync::atomic::Ordering;
        if !force
            && self
                .last_try
                .lock()
                .is_some_and(|t| t.elapsed() < LIVE_CATALOG_TTL)
        {
            return false;
        }
        if self.in_flight.swap(true, Ordering::AcqRel) {
            return false;
        }
        *self.last_try.lock() = Some(Instant::now());
        true
    }

    /// Keeps a good list (a refusal of a model it names goes) and frees the probe.
    fn finish(&self, got: Option<ClaudeLiveCatalog>) {
        if let Some(c) = got {
            self.refused
                .lock()
                .retain(|m| !c.models.iter().any(|x| &x.slug == m));
            *self.catalog.lock() = Some(c);
            *self.listed_at.lock() = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .ok()
                .map(|d| d.as_secs());
        }
        self.in_flight
            .store(false, std::sync::atomic::Ordering::Release);
    }

    pub fn refuse(&self, slug: &str) {
        self.refused.lock().insert(slug.to_string());
    }

    pub fn accept(&self, slug: &str) {
        self.refused.lock().remove(slug);
    }

    /// `configured` unless the account refused it: then its fallback, if any.
    pub fn effective_default(
        &self,
        configured: Option<String>,
        cli_version: Option<&str>,
    ) -> Option<String> {
        let configured = configured?;
        let slug = model_catalog::canonical_claude_model(&configured);
        if self.refused.lock().contains(&slug) {
            return self.fallback(&slug, cli_version).or(Some(configured));
        }
        Some(configured)
    }

    /// Model to run when the account refused `rejected`: the CLI's own default (live list) when
    /// not refused, else the first current manifest model of the same family not refused.
    pub fn fallback(&self, rejected: &str, cli_version: Option<&str>) -> Option<String> {
        let refused = self.refused.lock().clone();
        let ok = |m: &str| m != rejected && !refused.contains(m);
        let live_default = self
            .catalog
            .lock()
            .as_ref()
            .and_then(|c| c.default_slug.clone());
        if let Some(d) = live_default.filter(|d| ok(d)) {
            return Some(d);
        }
        let family = |m: &str| {
            m.strip_prefix("claude-")
                .and_then(|r| r.split('-').next())
                .map(String::from)
        };
        let want = family(rejected)?;
        model_catalog::claude_models(cli_version)
            .into_iter()
            .map(|d| d.id)
            .find(|m| ok(m) && family(m).as_deref() == Some(want.as_str()))
    }
}

/// Reads the list again behind the caller when it is older than the TTL (status calls).
pub fn refresh_behind(cache: &Arc<LiveCatalogCache>, binary: &Path, config_dir: Option<&Path>) {
    if tokio::runtime::Handle::try_current().is_err() || !cache.claim(false) {
        return;
    }
    let cache = Arc::clone(cache);
    let binary = binary.to_path_buf();
    let dir = config_dir.map(Path::to_path_buf);
    let timeout = *cache.timeout.lock();
    tokio::spawn(async move {
        let got = probe_claude_models(&binary, dir.as_deref(), timeout).await;
        cache.finish(got);
    });
}

/// Reads the list again now, past the TTL ("Refresh models"); a failure keeps the last list.
pub async fn refresh_now(cache: &LiveCatalogCache, binary: &Path, config_dir: Option<&Path>) {
    if !cache.claim(true) {
        return;
    }
    let timeout = *cache.timeout.lock();
    let got = probe_claude_models(binary, config_dir, timeout).await;
    cache.finish(got);
}

/// Asks the CLI for its model list without a turn: `initialize` control request on a
/// stream-json session, answer read, process killed. `None` on a hang, an exit or garbage.
pub async fn probe_claude_models(
    binary: &Path,
    config_dir: Option<&Path>,
    timeout: Duration,
) -> Option<ClaudeLiveCatalog> {
    let mut cmd = crate::agent_process::agent_command(binary);
    for var in claude_session::INHERITED_ENV_REMOVED {
        cmd.env_remove(var);
    }
    if let Some(dir) = config_dir {
        cmd.env("CLAUDE_CONFIG_DIR", dir);
    }
    cmd.current_dir(std::env::temp_dir())
        .args([
            "--print",
            "--verbose",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--setting-sources",
            "",
            "--strict-mcp-config",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    // Windows: in a process tree, killed whole when the probe returns or times out.
    let (mut child, _tree) = crate::agent_process::spawn_agent(&mut cmd).ok()?;
    let mut stdin = child.stdin.take()?;
    let stdout = child.stdout.take()?;
    let read = async move {
        let line = json!({"type": "control_request", "request_id": "fu-models", "request": {"subtype": "initialize"}});
        stdin.write_all(format!("{line}\n").as_bytes()).await.ok()?;
        stdin.flush().await.ok()?;
        let mut lines = BufReader::new(stdout).lines();
        while let Ok(Some(l)) = lines.next_line().await {
            let Ok(v) = serde_json::from_str::<Value>(&l) else {
                continue;
            };
            if v.get("type").and_then(Value::as_str) == Some("control_response") {
                // Stdin stays open until here: the CLI ends its session when it closes.
                drop(stdin);
                return model_catalog::parse_claude_initialize(&v);
            }
        }
        None
    };
    let got = tokio::time::timeout(timeout, read).await.ok().flatten();
    let _ = child.start_kill();
    let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
    got
}

/// An assistant line whose only text is the CLI's model error ("There's an issue with the
/// selected model (...)"): the failure row says it, not a reply.
pub fn model_error_message(val: &Value) -> bool {
    let Some(blocks) = val.pointer("/message/content").and_then(Value::as_array) else {
        return false;
    };
    let text: String = blocks
        .iter()
        .filter_map(|b| b.get("text").and_then(Value::as_str))
        .collect();
    text.trim_start()
        .to_ascii_lowercase()
        .starts_with("there's an issue with the selected model")
}

/// Notice above a turn that ran on `fallback` because the account refused `rejected`.
pub fn fallback_notice(rejected: &str, fallback: &str) -> String {
    format!(
        "Claude refused the model {rejected} for this account, so this turn used {fallback} instead. Pick another model in the model menu to stop seeing this."
    )
}
