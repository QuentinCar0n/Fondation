//! Subscription limits of every signed-in account (parity "Limits" tab, UsageLimitsPooled).
//!
//! Each account is asked live:
//! - Claude: `GET https://api.anthropic.com/api/oauth/usage` with the account's OAuth access token.
//!   On macOS the token is the login Keychain item `Claude Code-credentials` (suffixed with the
//!   first 8 hex digits of sha256(CLAUDE_CONFIG_DIR) for a non default config folder), elsewhere
//!   `<config dir>/.credentials.json`. Accounts: the default folder, every Claude instance with a
//!   `CLAUDE_CONFIG_DIR` argument, and every Claude instance another desktop agent app
//!   lists with a `homePath`.
//! - Codex: `codex app-server` JSON-RPC `account/read` then `account/rateLimits/read`.
//! - Antigravity: `agy usage --json` (the Antigravity CLI reads its own Google sign-in).
//!
//! Tokens stay in memory for the length of one request: never logged, never written, never sent
//! anywhere but Anthropic. A failure becomes an error row on its account, never a failed request.
//! Every enabled Claude instance gets its own card. Instances that share a config folder are read
//! once. When two cards resolve to the same sign-in (same folder, or same account and organization
//! in their `.claude.json`, or the same token), only the first one shows bars: the others show a
//! "same account" warning instead of a silent copy of its numbers. Identities are compared as
//! hashes in memory only: never logged, never serialized.
//!
//! Results are cached (stale-while-revalidate): the last report is served at once, kept on disk
//! in the daemon data dir (`usage-limits-cache-v1.json`), and read again in the background when it
//! is older than a minute.
//!
//! Native bots get one card each (`fondation-bot`): today's spend against the bot's daily cap,
//! read from the cost ledger on every request (never cached).

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_platform::lines::LossyLines;
use fondation_providers::agent_process::{agent_command, short_output, spawn_agent};
use fondation_providers::resolve_binary;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::process::Command;

use crate::FondationRuntime;
use crate::usage_limit_codex_targets::{codex_targets, read_codex_profiles};

pub fn usage_limits_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/usage/limits", get(api_limits))
        .route("/api/usage/limits/reset-credit", post(api_reset_credit))
}

/// Banked resets of an account.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ResetCredits {
    pub available_count: u32,
    #[serde(default)]
    pub next_expires_at_ms: Option<i64>,
    #[serde(default)]
    pub restores_percent: Option<u32>,
}

/// Optional overlay `~/.fondation/usage-limits-extra.json` : `{ "<account key>": { "email": "...",
/// "reset_credits": {...} } }` (tests, demo machines).
#[derive(Debug, Clone, Deserialize, Default)]
struct AccountExtra {
    #[serde(default)]
    email: Option<String>,
    #[serde(default)]
    reset_credits: Option<ResetCredits>,
}

fn read_extras(home: &Path) -> std::collections::HashMap<String, AccountExtra> {
    std::fs::read_to_string(home.join(".fondation").join("usage-limits-extra.json"))
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_default()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LimitWindow {
    pub id: String,
    pub label: String,
    pub used_percent: f64,
    pub window_minutes: Option<u64>,
    pub resets_at_ms: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LimitAccount {
    pub key: String,
    pub label: String,
    pub plan: Option<String>,
    pub windows: Vec<LimitWindow>,
    pub observed_at_ms: i64,
    /// Account address when known ; clients mask it until revealed.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reset_credits: Option<ResetCredits>,
    /// Why the limits could not be read; windows are empty.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LimitPool {
    /// `claude`, `codex` or `antigravity`: picks the brand logo on the clients.
    pub driver: String,
    /// Unique per card (several Claude accounts give several `claude` pools).
    pub key: String,
    pub label: String,
    pub accounts: Vec<LimitAccount>,
    /// The provider instance behind the card (its color, badge and typography), when it has one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub instance_id: Option<String>,
    #[serde(flatten)]
    pub appearance: fondation_protocol::ProviderAppearance,
    /// Badge text: the instance badge label, or the initials of its name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub badge_text: Option<String>,
    /// Key of the first card read from the same sign-in (same config folder): this card shows
    /// the same numbers, and the clients say "Same account as <that card>".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub same_account_as: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct LimitsReport {
    pub pools: Vec<LimitPool>,
    /// When the accounts were last read (ms epoch). Served from the cache, it can be older than a
    /// minute while `refreshing` is true.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub observed_at_ms: Option<i64>,
    /// A read runs in the background: ask again in a moment for newer numbers.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub refreshing: bool,
    /// `canManageProviders` (scope providers:manage): false hides "Use reset" and shows "This
    /// connection cannot manage provider accounts.". `FONDATION_PROVIDERS_MANAGE=0` on the daemon turns it off.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub can_manage_providers: Option<bool>,
}

const SESSION_MINS: u64 = 300;
const WEEK_MINS: u64 = 10_080;
const MONTH_MINS: u64 = 43_200;

fn clamp_percent(v: f64) -> f64 {
    if v.is_finite() {
        v.clamp(0.0, 100.0)
    } else {
        0.0
    }
}

/// RFC 3339 with `Z` or an offset, fractional seconds allowed.
pub fn parse_rfc3339_ms(s: &str) -> Option<i64> {
    chrono::DateTime::parse_from_rfc3339(s.trim())
        .ok()
        .map(|d| d.timestamp_millis())
}

fn epoch_seconds_ms(v: &Value) -> Option<i64> {
    let s = v.as_f64().filter(|s| s.is_finite() && *s > 0.0)?;
    Some(if s > 10_000_000_000.0 {
        s as i64
    } else {
        (s * 1000.0) as i64
    })
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

fn scope_token(name: &str) -> String {
    let mut out = String::new();
    let mut last_sep = false;
    for c in name.chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c.to_ascii_lowercase());
            last_sep = false;
        } else if !last_sep {
            out.push('_');
            last_sep = true;
        }
    }
    out
}

// ── Claude ──────────────────────────────────────────────────────────────────────────────────────

/// Windows of a `/api/oauth/usage` answer.
pub fn claude_usage_windows(v: &Value) -> Vec<LimitWindow> {
    let mut out = Vec::new();
    for (id, label, mins) in [
        ("five_hour", "Session", SESSION_MINS),
        ("seven_day", "Weekly", WEEK_MINS),
    ] {
        let Some(w) = v.get(id).filter(|w| w.is_object()) else {
            continue;
        };
        let Some(used) = w.get("utilization").and_then(Value::as_f64) else {
            continue;
        };
        out.push(LimitWindow {
            id: id.into(),
            label: label.into(),
            used_percent: clamp_percent(used),
            window_minutes: Some(mins),
            resets_at_ms: w
                .get("resets_at")
                .and_then(Value::as_str)
                .and_then(parse_rfc3339_ms),
        });
    }
    let mut scoped: Vec<(String, f64, Option<i64>)> = Vec::new();
    if let Some(limits) = v.get("limits").and_then(Value::as_array) {
        for l in limits {
            if l.get("kind").and_then(Value::as_str) != Some("weekly_scoped") {
                continue;
            }
            let name = l
                .get("scope")
                .and_then(|s| s.get("model"))
                .and_then(|m| m.get("display_name"))
                .and_then(Value::as_str);
            let pct = l.get("percent").and_then(Value::as_f64);
            if let (Some(name), Some(pct)) = (name, pct) {
                let resets = l
                    .get("resets_at")
                    .and_then(Value::as_str)
                    .and_then(parse_rfc3339_ms);
                scoped.push((name.to_string(), pct, resets));
            }
        }
    } else {
        // Older answers: one object per model family.
        for (key, name) in [("seven_day_opus", "Opus"), ("seven_day_sonnet", "Sonnet")] {
            if let Some(w) = v.get(key).filter(|w| w.is_object())
                && let Some(pct) = w.get("utilization").and_then(Value::as_f64)
            {
                let resets = w
                    .get("resets_at")
                    .and_then(Value::as_str)
                    .and_then(parse_rfc3339_ms);
                scoped.push((name.to_string(), pct, resets));
            }
        }
    }
    for (name, pct, resets) in scoped {
        out.push(LimitWindow {
            id: format!("seven_day_{}", scope_token(&name)),
            label: format!("Weekly \u{00B7} {name}"),
            used_percent: clamp_percent(pct),
            window_minutes: Some(WEEK_MINS),
            resets_at_ms: resets,
        });
    }
    if let Some(pct) = claude_spend_percent(v) {
        out.push(LimitWindow {
            id: "monthly_spend".into(),
            label: "Monthly spend".into(),
            used_percent: pct,
            window_minutes: None,
            resets_at_ms: None,
        });
    }
    out
}

fn percent_of(used: Option<f64>, limit: Option<f64>) -> Option<f64> {
    let (u, l) = (used?, limit?);
    (u.is_finite() && l.is_finite() && u >= 0.0 && l > 0.0).then(|| clamp_percent(u / l * 100.0))
}

/// A spend cap in the same currency, else extra usage with a monthly limit.
fn claude_spend_percent(v: &Value) -> Option<f64> {
    if let Some(spend) = v
        .get("spend")
        .filter(|s| s.get("enabled").and_then(Value::as_bool) == Some(true))
    {
        let (used, limit) = (spend.get("used"), spend.get("limit"));
        if let (Some(u), Some(l)) = (used, limit) {
            let cur = |x: &Value| {
                x.get("currency")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .map(String::from)
            };
            let exp = |x: &Value| x.get("exponent").and_then(Value::as_i64);
            if cur(u).is_some_and(|c| !c.is_empty()) && cur(u) == cur(l) && exp(u) == exp(l) {
                let amt = |x: &Value| x.get("amount_minor").and_then(Value::as_f64);
                if let Some(p) = percent_of(amt(u), amt(l)) {
                    return Some(p);
                }
            }
        }
    }
    let extra = v.get("extra_usage")?;
    if extra.get("is_enabled").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    percent_of(
        extra.get("used_credits").and_then(Value::as_f64),
        extra.get("monthly_limit").and_then(Value::as_f64),
    )
    .or_else(|| {
        extra
            .get("utilization")
            .and_then(Value::as_f64)
            .filter(|u| u.is_finite() && *u >= 0.0)
            .map(clamp_percent)
    })
}

#[derive(Debug, Clone, PartialEq)]
struct ClaudeTarget {
    key: String,
    label: String,
    /// None: the default folder (`~/.claude`, Keychain item without suffix).
    config_dir: Option<PathBuf>,
}

/// Keychain service of a Claude Code config folder.
pub fn claude_keychain_service(config_dir: Option<&Path>) -> String {
    use sha2::{Digest, Sha256};
    match config_dir {
        None => "Claude Code-credentials".into(),
        Some(dir) => {
            let hash = Sha256::digest(dir.to_string_lossy().as_bytes());
            let hex: String = hash.iter().take(4).map(|b| format!("{b:02x}")).collect();
            format!("Claude Code-credentials-{hex}")
        }
    }
}

fn expand_home(raw: &str, home: &Path) -> PathBuf {
    let raw = raw.trim();
    if raw == "~" {
        return home.to_path_buf();
    }
    // `~/x`, also `~\x` on Windows.
    match fondation_platform::paths::strip_home_prefix(raw) {
        Some(rest) => home.join(rest),
        None => PathBuf::from(raw),
    }
}

fn normalize_dir(p: PathBuf) -> PathBuf {
    let s = p.to_string_lossy().trim_end_matches('/').to_string();
    PathBuf::from(s)
}

/// Claude cards: one per enabled daemon Claude instance (its `CLAUDE_CONFIG_DIR` argument, or the
/// default folder without one), the default folder when no instance uses it, then the Claude
/// instances another desktop agent app lists with a `homePath` whose folder no card covers yet. Two instances on the same folder
/// keep two cards; `read_limits` asks that account only once.
fn claude_targets(
    home: &Path,
    configs: &[fondation_protocol::ProviderInstanceConfig],
    legacy_settings: Option<&Value>,
) -> Vec<ClaudeTarget> {
    let mut out: Vec<ClaudeTarget> = Vec::new();
    for c in configs
        .iter()
        .filter(|c| c.driver_kind == "claude" && c.enabled)
    {
        if out.iter().any(|o| o.key == c.instance_id) {
            continue;
        }
        let config_dir = c
            .args
            .iter()
            .find_map(|a| a.strip_prefix("CLAUDE_CONFIG_DIR="))
            .filter(|raw| !raw.trim().is_empty())
            .map(|raw| normalize_dir(expand_home(raw, home)));
        let label = match c.label.trim() {
            "" => "Claude".to_string(),
            l => l.to_string(),
        };
        out.push(ClaudeTarget {
            key: c.instance_id.clone(),
            label,
            config_dir,
        });
    }
    let has_default_dir = home.join(".claude").is_dir() || home.join(".claude.json").is_file();
    if has_default_dir && !out.iter().any(|o| o.config_dir.is_none()) {
        out.push(ClaudeTarget {
            key: "claude-default".into(),
            label: "Claude".into(),
            config_dir: None,
        });
    }
    // The default account first, then the instances in their saved order.
    out.sort_by_key(|t| t.config_dir.is_some());
    if let Some(instances) = legacy_settings
        .and_then(|s| s.get("providerInstances"))
        .and_then(Value::as_object)
    {
        for (id, inst) in instances {
            if inst.get("driver").and_then(Value::as_str) != Some("claudeAgent")
                || inst.get("enabled").and_then(Value::as_bool) == Some(false)
            {
                continue;
            }
            let Some(raw) = inst
                .get("config")
                .and_then(|c| c.get("homePath"))
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
            else {
                continue;
            };
            let label = inst
                .get("displayName")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .unwrap_or("Claude")
                .to_string();
            let dir = Some(normalize_dir(expand_home(raw, home)));
            if out.iter().any(|o| o.config_dir == dir) {
                continue;
            }
            out.push(ClaudeTarget {
                key: format!("claude-{}", scope_token(id)),
                label,
                config_dir: dir,
            });
        }
    }
    out
}

/// Fields of the Claude Code credentials JSON the request needs. Never logged.
struct ClaudeCredentials {
    access_token: String,
    expires_at_ms: Option<i64>,
    subscription: Option<String>,
}

/// Who a Claude card is signed in as, as hashes only (never logged, never serialized). Two cards
/// with a matching hash read the same subscription limits.
#[derive(Debug, Clone, Default, PartialEq)]
struct ClaudeIdentity {
    /// sha256 of `oauthAccount.accountUuid` and `organizationUuid` from the folder's `.claude.json`.
    account: Option<[u8; 32]>,
    /// sha256 of the OAuth access token.
    token: Option<[u8; 32]>,
}

impl ClaudeIdentity {
    fn same_as(&self, other: &Self) -> bool {
        let eq = |a: Option<[u8; 32]>, b: Option<[u8; 32]>| matches!((a, b), (Some(a), Some(b)) if a == b);
        eq(self.account, other.account) || eq(self.token, other.token)
    }
}

fn sha256(bytes: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    Sha256::digest(bytes).into()
}

/// Hash of the signed-in account and organization of a `.claude.json`, when it names one.
fn claude_account_hash(claude_json: &Value) -> Option<[u8; 32]> {
    let o = claude_json.get("oauthAccount")?;
    let field = |k: &str| {
        o.get(k)
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or_default()
    };
    let account = field("accountUuid");
    if account.is_empty() {
        return None;
    }
    Some(sha256(
        format!("account:{account}|org:{}", field("organizationUuid")).as_bytes(),
    ))
}

pub fn parse_claude_credentials_json(text: &str) -> Option<(String, Option<i64>, Option<String>)> {
    let v: Value = serde_json::from_str(text.trim()).ok()?;
    let o = v.get("claudeAiOauth")?;
    let token = o.get("accessToken")?.as_str()?.trim();
    if token.is_empty() {
        return None;
    }
    Some((
        token.to_string(),
        o.get("expiresAt").and_then(Value::as_i64),
        o.get("subscriptionType")
            .and_then(Value::as_str)
            .map(String::from),
    ))
}

async fn read_claude_credentials(home: &Path, target: &ClaudeTarget) -> Option<ClaudeCredentials> {
    let to_creds = |(access_token, expires_at_ms, subscription)| ClaudeCredentials {
        access_token,
        expires_at_ms,
        subscription,
    };
    if cfg!(target_os = "macos") {
        let service = claude_keychain_service(target.config_dir.as_deref());
        let mut cmd = Command::new("/usr/bin/security");
        cmd.args(["find-generic-password", "-s", &service, "-w"])
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        // Up to a minute: a first read can show the macOS "allow access" prompt.
        if let Ok(Ok(out)) = tokio::time::timeout(Duration::from_secs(60), cmd.output()).await
            && out.status.success()
            && let Some(c) = std::str::from_utf8(&out.stdout)
                .ok()
                .and_then(parse_claude_credentials_json)
        {
            return Some(to_creds(c));
        }
    }
    let dir = target
        .config_dir
        .clone()
        .unwrap_or_else(|| home.join(".claude"));
    let text = tokio::fs::read_to_string(dir.join(".credentials.json"))
        .await
        .ok()?;
    parse_claude_credentials_json(&text).map(to_creds)
}

/// The folder's `.claude.json` (default: `~/.claude.json`).
fn claude_json(home: &Path, target: &ClaudeTarget) -> Option<Value> {
    let path = match &target.config_dir {
        Some(d) => d.join(".claude.json"),
        None => home.join(".claude.json"),
    };
    serde_json::from_str(&std::fs::read_to_string(path).ok()?).ok()
}

/// `oauthAccount.emailAddress` of a `.claude.json`.
fn claude_email(v: &Value) -> Option<String> {
    v.get("oauthAccount")?
        .get("emailAddress")?
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
}

fn claude_plan_label(subscription: Option<&str>) -> String {
    match subscription.map(str::to_ascii_lowercase).as_deref() {
        Some("max") => "Claude Max".into(),
        Some("pro") => "Claude Pro".into(),
        Some("team") => "Claude Team".into(),
        Some("enterprise") => "Claude Enterprise".into(),
        _ => "Claude Subscription".into(),
    }
}

const CLAUDE_USER_AGENT: &str = "claude-code/2.1.273";

async fn probe_claude(
    http: &reqwest::Client,
    home: &Path,
    target: &ClaudeTarget,
) -> (LimitAccount, ClaudeIdentity) {
    let config = claude_json(home, target);
    let mut acc = LimitAccount {
        key: target.key.clone(),
        label: target.label.clone(),
        plan: None,
        windows: Vec::new(),
        observed_at_ms: now_ms(),
        email: config.as_ref().and_then(claude_email),
        reset_credits: None,
        error: None,
    };
    let Some(creds) = read_claude_credentials(home, target).await else {
        acc.error = Some("Sign in to Claude Code to see limits.".into());
        return (acc, ClaudeIdentity::default());
    };
    // Only a folder with a token has an identity: a signed-out folder is never a duplicate.
    let identity = ClaudeIdentity {
        account: config.as_ref().and_then(claude_account_hash),
        token: Some(sha256(creds.access_token.as_bytes())),
    };
    let acc = probe_claude_usage(http, acc, creds).await;
    (acc, identity)
}

async fn probe_claude_usage(
    http: &reqwest::Client,
    mut acc: LimitAccount,
    creds: ClaudeCredentials,
) -> LimitAccount {
    acc.plan = Some(claude_plan_label(creds.subscription.as_deref()));
    if creds.expires_at_ms.is_some_and(|e| e < now_ms()) {
        acc.error = Some("The Claude sign-in expired. Open Claude Code to refresh it.".into());
        return acc;
    }
    let res = http
        .get("https://api.anthropic.com/api/oauth/usage")
        .bearer_auth(&creds.access_token)
        .header("anthropic-beta", "oauth-2025-04-20")
        .header("user-agent", CLAUDE_USER_AGENT)
        .send()
        .await;
    drop(creds);
    match res {
        Err(_) => acc.error = Some("Could not reach Anthropic to read limits.".into()),
        Ok(r) if r.status() == 401 || r.status() == 403 => {
            acc.error = Some("The Claude sign-in expired. Open Claude Code to refresh it.".into())
        }
        Ok(r) if r.status() == 429 => {
            acc.error = Some("Anthropic is limiting usage checks. Try again in a minute.".into())
        }
        Ok(r) if !r.status().is_success() => {
            acc.error = Some(format!(
                "Could not read Claude limits (HTTP {}).",
                r.status().as_u16()
            ))
        }
        Ok(r) => match r.json::<Value>().await {
            Ok(v) => {
                acc.windows = claude_usage_windows(&v);
                if acc.windows.is_empty() {
                    acc.error = Some("Claude did not return usable limits.".into());
                }
            }
            Err(_) => acc.error = Some("Claude did not return usable limits.".into()),
        },
    }
    acc
}

// ── Codex ───────────────────────────────────────────────────────────────────────────────────────

/// codexPlanLabel.
pub fn codex_plan_label(plan: &str) -> Option<String> {
    Some(
        match plan {
            "free" => "ChatGPT Free Subscription",
            "go" => "ChatGPT Go Subscription",
            "plus" => "ChatGPT Plus Subscription",
            "pro" => "ChatGPT Pro 200 Subscription",
            "prolite" => "ChatGPT Pro 100 Subscription",
            "promax" => "ChatGPT Pro 500 Subscription",
            "self_serve_business_prolite" => "ChatGPT Business Premium Subscription",
            "team" | "self_serve_business_usage_based" | "business" => {
                "ChatGPT Business Subscription"
            }
            "ent26" | "enterprise_cbp_automation" | "enterprise_cbp_usage_based" | "enterprise" => {
                "ChatGPT Enterprise Subscription"
            }
            "edu" | "edu_plus" | "edu_pro" => "ChatGPT Edu Subscription",
            "unknown" => "ChatGPT Subscription",
            _ => return None,
        }
        .into(),
    )
}

fn kind_label(mins: u64) -> &'static str {
    if mins >= MONTH_MINS {
        "Monthly"
    } else if mins >= WEEK_MINS {
        "Weekly"
    } else {
        "Session"
    }
}

/// Windows, plan and banked resets of an `account/rateLimits/read` result.
pub fn codex_rate_limits(
    result: &Value,
) -> (Vec<LimitWindow>, Option<String>, Option<ResetCredits>) {
    let snap = result
        .get("rateLimitsByLimitId")
        .and_then(|m| m.get("codex"))
        .filter(|v| v.is_object())
        .or_else(|| result.get("rateLimits"))
        .cloned()
        .unwrap_or(Value::Null);
    let plan = snap
        .get("planType")
        .and_then(Value::as_str)
        .map(String::from);
    let mut windows = Vec::new();
    let other_limit = snap
        .get("limitId")
        .and_then(Value::as_str)
        .is_some_and(|l| l != "codex");
    if !other_limit {
        let free = matches!(plan.as_deref(), Some("free") | Some("go"));
        for (id, default_mins) in [
            ("primary", if free { MONTH_MINS } else { SESSION_MINS }),
            ("secondary", WEEK_MINS),
        ] {
            let Some(w) = snap.get(id).filter(|w| w.is_object()) else {
                continue;
            };
            let Some(used) = w
                .get("usedPercent")
                .and_then(Value::as_f64)
                .filter(|u| u.is_finite())
            else {
                continue;
            };
            let mins = w
                .get("windowDurationMins")
                .and_then(Value::as_u64)
                .unwrap_or(default_mins);
            windows.push(LimitWindow {
                id: id.into(),
                label: kind_label(mins).into(),
                used_percent: clamp_percent(used),
                window_minutes: Some(mins),
                resets_at_ms: w.get("resetsAt").and_then(epoch_seconds_ms),
            });
        }
        if let Some(rem) = snap
            .get("individualLimit")
            .and_then(|i| i.get("remainingPercent"))
            .and_then(Value::as_f64)
            .filter(|r| r.is_finite())
        {
            windows.push(LimitWindow {
                id: "individual".into(),
                label: "Monthly credit limit".into(),
                used_percent: clamp_percent(100.0 - rem),
                window_minutes: None,
                resets_at_ms: snap
                    .get("individualLimit")
                    .and_then(|i| i.get("resetsAt"))
                    .and_then(epoch_seconds_ms),
            });
        }
    }
    let credits = result
        .get("rateLimitResetCredits")
        .filter(|c| c.is_object())
        .map(|c| {
            let next = c
                .get("credits")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter(|x| x.get("status").and_then(Value::as_str) == Some("available"))
                .filter_map(|x| x.get("expiresAt").and_then(epoch_seconds_ms))
                .min();
            ResetCredits {
                available_count: c
                    .get("availableCount")
                    .and_then(Value::as_i64)
                    .unwrap_or(0)
                    .max(0) as u32,
                next_expires_at_ms: next,
                restores_percent: None,
            }
        });
    (windows, plan, credits)
}

struct CodexRpc {
    stdin: tokio::process::ChildStdin,
    lines: LossyLines<BufReader<tokio::process::ChildStdout>>,
    next_id: i64,
}

impl CodexRpc {
    async fn send(&mut self, v: Value) -> std::io::Result<()> {
        let mut line = serde_json::to_vec(&v)?;
        line.push(b'\n');
        self.stdin.write_all(&line).await?;
        self.stdin.flush().await
    }

    /// `Ok(result)` or `Err(error message)`.
    async fn request(&mut self, method: &str, params: Value) -> Result<Value, String> {
        self.next_id += 1;
        let id = self.next_id;
        self.send(json!({ "id": id, "method": method, "params": params }))
            .await
            .map_err(|_| "Codex exited before it could report usage.".to_string())?;
        loop {
            let line = self
                .lines
                .next_line()
                .await
                .ok()
                .flatten()
                .ok_or_else(|| "Codex exited before it could report usage.".to_string())?;
            let Ok(m) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if m.get("id").and_then(Value::as_i64) != Some(id) {
                continue;
            }
            if let Some(e) = m.get("error") {
                return Err(e
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("error")
                    .to_string());
            }
            return Ok(m.get("result").cloned().unwrap_or(Value::Null));
        }
    }
}

async fn codex_session(
    binary: &Path,
    codex_home: Option<&Path>,
) -> Result<(Value, Option<Value>), String> {
    let mut cmd = agent_command(binary);
    cmd.arg("app-server")
        .current_dir(std::env::temp_dir())
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    if let Some(h) = codex_home {
        cmd.env("CODEX_HOME", h);
    }
    // The process, with what it started, ends when this function returns or is dropped.
    let (mut child, _tree) = spawn_agent(&mut cmd)
        .map_err(|_| "Codex could not be started to read usage.".to_string())?;
    let stdin = child
        .stdin
        .take()
        .ok_or("Codex could not be started to read usage.")?;
    let stdout = child
        .stdout
        .take()
        .ok_or("Codex could not be started to read usage.")?;
    let mut rpc = CodexRpc {
        stdin,
        lines: LossyLines::new(BufReader::new(stdout)),
        next_id: 0,
    };
    rpc.request(
        "initialize",
        json!({ "clientInfo": { "name": "fondation", "title": "Fondation", "version": env!("CARGO_PKG_VERSION") },
                "capabilities": { "experimentalApi": true } }),
    )
    .await?;
    let _ = rpc.send(json!({ "method": "initialized" })).await;
    let account = rpc.request("account/read", json!({})).await?;
    let signed_in = account.get("account").is_some_and(|a| a.is_object());
    let limits = if signed_in {
        Some(
            rpc.request("account/rateLimits/read", Value::Null)
                .await
                .map_err(|m| {
                    if m.contains("authentication") {
                        "Sign in to Codex to see limits.".to_string()
                    } else {
                        "Codex could not read usage.".to_string()
                    }
                })?,
        )
    } else {
        None
    };
    let _ = child.start_kill();
    Ok((account, limits))
}

async fn probe_codex(
    binary: &Path,
    key: String,
    label: String,
    codex_home: Option<PathBuf>,
) -> LimitAccount {
    let mut acc = LimitAccount {
        key,
        label,
        plan: None,
        windows: Vec::new(),
        observed_at_ms: now_ms(),
        email: None,
        reset_credits: None,
        error: None,
    };
    match tokio::time::timeout(
        Duration::from_secs(25),
        codex_session(binary, codex_home.as_deref()),
    )
    .await
    {
        Err(_) => acc.error = Some("Codex did not answer the usage request.".into()),
        Ok(Err(m)) => acc.error = Some(m),
        Ok(Ok((account, limits))) => {
            let a = account.get("account").cloned().unwrap_or(Value::Null);
            acc.email = a.get("email").and_then(Value::as_str).map(String::from);
            acc.plan = a
                .get("planType")
                .and_then(Value::as_str)
                .and_then(codex_plan_label);
            match limits {
                None => acc.error = Some("Sign in to Codex to see limits.".into()),
                Some(l) => {
                    let (windows, plan, credits) = codex_rate_limits(&l);
                    if acc.plan.is_none() {
                        acc.plan = plan.as_deref().and_then(codex_plan_label);
                    }
                    acc.windows = windows;
                    acc.reset_credits = credits;
                    if acc.windows.is_empty() {
                        acc.error = Some("Codex did not report limits for this account.".into());
                    }
                }
            }
        }
    }
    acc
}

// ── Antigravity ─────────────────────────────────────────────────────────────────────────────────

const AGY_MIN_VERSION: &str = "1.5.22";
const AGY_SIGN_IN: &str = "Sign in with Google to see Antigravity limits.";
const AGY_FAILED: &str = "Could not read Antigravity limits. Refresh provider status to retry.";

/// Windows of `agy usage --json`.
pub fn antigravity_usage_windows(text: &str) -> Result<Vec<LimitWindow>, String> {
    let v: Value = serde_json::from_str(text.trim()).map_err(|_| AGY_FAILED.to_string())?;
    if v.get("status").and_then(Value::as_str) != Some("SUCCESS") {
        return Err(AGY_FAILED.into());
    }
    let groups = v
        .get("command")
        .and_then(|c| c.get("data"))
        .and_then(|d| d.get("groups"))
        .and_then(Value::as_array)
        .ok_or_else(|| AGY_FAILED.to_string())?;
    let mut out = Vec::new();
    for g in groups {
        let group = g
            .get("name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Antigravity");
        for b in g
            .get("buckets")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            let Some(rem) = b
                .get("remaining_fraction")
                .and_then(Value::as_f64)
                .filter(|f| f.is_finite())
            else {
                continue;
            };
            let (wlabel, mins) = match b.get("window").and_then(Value::as_str) {
                Some("5h") => ("5-hour".to_string(), Some(SESSION_MINS)),
                Some("weekly") => ("Weekly".to_string(), Some(WEEK_MINS)),
                _ => (
                    b.get("name")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("Quota")
                        .to_string(),
                    None,
                ),
            };
            let resets = b
                .get("reset_time")
                .and_then(Value::as_str)
                .and_then(parse_rfc3339_ms)
                .filter(|ms| *ms > 0);
            out.push(LimitWindow {
                id: b
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("quota")
                    .to_string(),
                label: format!("{group} \u{00B7} {wlabel}"),
                used_percent: clamp_percent((1.0 - rem) * 100.0),
                window_minutes: mins,
                resets_at_ms: resets,
            });
        }
    }
    if out.is_empty() {
        return Err("Antigravity did not return usable quota information.".into());
    }
    Ok(out)
}

/// Active Google account of `~/.gemini/google_accounts.json`.
fn antigravity_email(home: &Path) -> Option<String> {
    let v: Value = serde_json::from_str(
        &std::fs::read_to_string(home.join(".gemini/google_accounts.json")).ok()?,
    )
    .ok()?;
    v.get("active")
        .and_then(Value::as_str)
        .filter(|s| s.contains('@'))
        .map(String::from)
}

async fn probe_antigravity(binary: &Path, home: &Path) -> LimitAccount {
    let mut acc = LimitAccount {
        key: "antigravity".into(),
        label: "Antigravity".into(),
        plan: None,
        windows: Vec::new(),
        observed_at_ms: now_ms(),
        email: antigravity_email(home),
        reset_credits: None,
        error: None,
    };
    let mut cmd = agent_command(binary);
    cmd.args(["usage", "--json"])
        .current_dir(std::env::temp_dir())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let limit = Duration::from_secs(30);
    match tokio::time::timeout(limit, short_output(&mut cmd, limit)).await {
        Err(_) | Ok(Err(_)) => acc.error = Some(AGY_FAILED.into()),
        Ok(Ok(out)) if out.status.success() => {
            match antigravity_usage_windows(&String::from_utf8_lossy(&out.stdout)) {
                Ok(w) => acc.windows = w,
                Err(m) => acc.error = Some(m),
            }
        }
        Ok(Ok(out)) => {
            let err = String::from_utf8_lossy(&out.stderr).to_ascii_lowercase();
            acc.error = Some(if err.contains("please sign in") {
                AGY_SIGN_IN.into()
            } else if err.contains("unexpected argument \"usage\"") {
                format!("Update Antigravity to {AGY_MIN_VERSION} or newer to see limits.")
            } else {
                AGY_FAILED.into()
            });
        }
    }
    acc
}

// ── Report ──────────────────────────────────────────────────────────────────────────────────────

/// One read of a Claude config folder.
struct ClaudeRead {
    config_dir: Option<PathBuf>,
    account: LimitAccount,
    identity: ClaudeIdentity,
}

/// One pool per Claude card, in card order. A card on the same sign-in as an earlier card (same
/// folder, or same account by identity) gets `same_account_as` and a warning instead of a copy of
/// the earlier card's bars.
fn claude_pools(targets: &[ClaudeTarget], reads: &[ClaudeRead]) -> Vec<LimitPool> {
    let read_of = |t: &ClaudeTarget| reads.iter().find(|r| r.config_dir == t.config_dir);
    let mut out = Vec::new();
    for (i, t) in targets.iter().enumerate() {
        let Some(read) = read_of(t) else {
            continue;
        };
        let mut acc = read.account.clone();
        acc.key = t.key.clone();
        acc.label = t.label.clone();
        let first = targets[..i].iter().find(|o| {
            o.config_dir == t.config_dir
                || read_of(o).is_some_and(|r| r.identity.same_as(&read.identity))
        });
        let same_account_as = first.map(|o| {
            acc.windows.clear();
            acc.reset_credits = None;
            acc.error = Some(if o.config_dir == t.config_dir {
                format!(
                    "Same Claude sign-in as {}: both use the same config folder. Give this instance its own CLAUDE_CONFIG_DIR and sign in there to see its limits.",
                    o.label
                )
            } else {
                format!(
                    "Signed in to the same Claude account as {}. Run claude /login in this instance's config folder to use its own account.",
                    o.label
                )
            });
            o.key.clone()
        });
        let mut p = pool("claude", &t.key, &t.label, acc);
        p.same_account_as = same_account_as;
        out.push(p);
    }
    out
}

fn pool(driver: &str, key: &str, label: &str, acc: LimitAccount) -> LimitPool {
    LimitPool {
        driver: driver.into(),
        key: key.into(),
        label: label.into(),
        accounts: vec![acc],
        instance_id: None,
        appearance: Default::default(),
        badge_text: None,
        same_account_as: None,
    }
}

pub async fn read_limits(
    home: &Path,
    configs: &[fondation_protocol::ProviderInstanceConfig],
) -> LimitsReport {
    let legacy_settings = crate::settings_import::read_legacy_settings(home);
    let claude = claude_targets(home, configs, legacy_settings.as_ref());
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .unwrap_or_default();

    // One read per config folder: instances on the same account share it.
    let mut accounts: Vec<ClaudeTarget> = Vec::new();
    for t in &claude {
        if !accounts.iter().any(|a| a.config_dir == t.config_dir) {
            accounts.push(t.clone());
        }
    }
    let claude_fut = futures_join_all(accounts.iter().map(|t| {
        let http = http.clone();
        async move {
            let (acc, identity) = probe_claude(&http, home, t).await;
            ClaudeRead {
                config_dir: t.config_dir.clone(),
                account: acc,
                identity,
            }
        }
    }));

    let codex_bin = resolve_binary("codex");
    let codex_targets = match codex_bin {
        Some(_) => codex_targets(configs, read_codex_profiles(home)),
        None => Vec::new(),
    };
    let codex_fut = futures_join_all(codex_targets.into_iter().map(|(k, l, h)| {
        let bin = codex_bin.clone();
        async move { probe_codex(bin.as_deref().unwrap_or(Path::new("codex")), k, l, h).await }
    }));

    let agy_bin = resolve_binary("agy");
    let agy_fut = async {
        match &agy_bin {
            Some(b) => Some(probe_antigravity(b, home).await),
            None => None,
        }
    };

    let (claude_res, codex_res, agy_res) = tokio::join!(claude_fut, codex_fut, agy_fut);
    let mut report = LimitsReport {
        pools: claude_pools(&claude, &claude_res),
        ..Default::default()
    };
    for acc in codex_res {
        let key = acc.key.clone();
        let label = if key == "codex" {
            "Codex".to_string()
        } else {
            acc.label.clone()
        };
        report.pools.push(pool("codex", &key, &label, acc));
    }
    if let Some(acc) = agy_res {
        report
            .pools
            .push(pool("antigravity", "antigravity", "Antigravity", acc));
    }
    let extras = read_extras(home);
    for p in &mut report.pools {
        for acc in &mut p.accounts {
            if let Some(x) = extras.get(&acc.key) {
                if x.email.is_some() {
                    acc.email = x.email.clone();
                }
                if x.reset_credits.is_some() {
                    acc.reset_credits = x.reset_credits.clone();
                }
            }
        }
    }
    report
}

/// Gives each Claude card the name, color, badge and typography of its provider instance
/// (card key = instance id; the default `~/.claude` card is `claude-default`).
pub fn apply_instance_appearance(
    report: &mut LimitsReport,
    configs: &[fondation_protocol::ProviderInstanceConfig],
) {
    for p in &mut report.pools {
        let Some(cfg) = configs.iter().find(|c| c.instance_id == p.key && c.enabled) else {
            continue;
        };
        let label = cfg.label.trim();
        if !label.is_empty() {
            p.label = label.to_string();
            for a in &mut p.accounts {
                a.label = label.to_string();
            }
        }
        p.instance_id = Some(cfg.instance_id.clone());
        p.appearance = cfg.appearance.normalized();
        p.badge_text = Some(
            p.appearance
                .badge_label
                .clone()
                .unwrap_or_else(|| fondation_protocol::provider_initials(&p.label)),
        );
    }
}

/// Pools of the last limits read, for the account list (never starts a read).
pub(crate) fn cached_pools() -> Vec<LimitPool> {
    let c = cache().lock();
    c.entry
        .as_ref()
        .map(|e| e.report.pools.clone())
        .unwrap_or_default()
}

/// Small join_all without an extra dependency: runs every future concurrently on this task.
async fn futures_join_all<F: std::future::Future>(
    futs: impl IntoIterator<Item = F>,
) -> Vec<F::Output> {
    let mut set: Vec<std::pin::Pin<Box<F>>> = futs.into_iter().map(Box::pin).collect();
    let mut out: Vec<Option<F::Output>> = (0..set.len()).map(|_| None).collect();
    std::future::poll_fn(|cx| {
        let mut pending = false;
        for (i, f) in set.iter_mut().enumerate() {
            if out[i].is_none() {
                match f.as_mut().poll(cx) {
                    std::task::Poll::Ready(v) => out[i] = Some(v),
                    std::task::Poll::Pending => pending = true,
                }
            }
        }
        if pending {
            std::task::Poll::Pending
        } else {
            std::task::Poll::Ready(())
        }
    })
    .await;
    out.into_iter()
        .map(|o| o.expect("future finished"))
        .collect()
}

#[derive(Debug, Deserialize)]
pub struct ResetCreditRequest {
    pub account: String,
}

/// consumeResetCredit. Fondation has no provider account API: nothing is redeemed and nothing is
/// charged; the client shows this answer as the status line under "Reset credits".
async fn api_reset_credit(Json(req): Json<ResetCreditRequest>) -> (StatusCode, String) {
    (
        StatusCode::NOT_IMPLEMENTED,
        format!(
            "Fondation cannot redeem resets for {} yet. Use the provider's app to redeem it.",
            req.account
        ),
    )
}

#[derive(Debug, Deserialize, Default)]
struct LimitsQuery {
    /// `fresh=1` reads now unless the last read is under 10 s old.
    #[serde(default)]
    fresh: Option<String>,
}

/// A report older than this is served as is and read again in the background.
const CACHE_TTL_MS: i64 = 60_000;
/// `fresh=1` still reuses a report this young.
const FRESH_MIN_MS: i64 = 10_000;
pub const LIMITS_CACHE_FILE: &str = "usage-limits-cache-v1.json";
/// Version 2: duplicate Claude cards carry a warning instead of copied bars.
const LIMITS_CACHE_VERSION: u32 = 2;

/// Last report, kept in memory and on disk. `accounts` names the Claude cards it was read for:
/// when the instances change, the report is read again before it is served.
#[derive(Clone, Serialize, Deserialize)]
struct CachedLimits {
    version: u32,
    accounts: String,
    observed_ms: i64,
    report: LimitsReport,
}

#[derive(Default)]
struct LimitsCache {
    loaded: bool,
    entry: Option<CachedLimits>,
    refreshing: bool,
}

fn cache() -> &'static parking_lot::Mutex<LimitsCache> {
    static CACHE: std::sync::OnceLock<parking_lot::Mutex<LimitsCache>> = std::sync::OnceLock::new();
    CACHE.get_or_init(|| parking_lot::Mutex::new(LimitsCache::default()))
}

/// Held while reading: concurrent reads share one (and one Keychain prompt).
fn read_lock() -> &'static tokio::sync::Mutex<()> {
    static LOCK: std::sync::OnceLock<tokio::sync::Mutex<()>> = std::sync::OnceLock::new();
    LOCK.get_or_init(|| tokio::sync::Mutex::new(()))
}

fn load_cached(data_dir: &Path) -> Option<CachedLimits> {
    let text = std::fs::read_to_string(data_dir.join(LIMITS_CACHE_FILE)).ok()?;
    serde_json::from_str::<CachedLimits>(&text)
        .ok()
        .filter(|c| c.version == LIMITS_CACHE_VERSION)
}

fn save_cached(data_dir: &Path, entry: &CachedLimits) {
    let Ok(bytes) = serde_json::to_vec(entry) else {
        return;
    };
    let path = data_dir.join(LIMITS_CACHE_FILE);
    let tmp = data_dir.join(format!("{LIMITS_CACHE_FILE}.tmp"));
    if std::fs::write(&tmp, bytes).is_ok() && std::fs::rename(&tmp, &path).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// Which Claude cards a report covers (keys and folders), to notice added or removed instances.
fn accounts_fingerprint(
    home: &Path,
    configs: &[fondation_protocol::ProviderInstanceConfig],
) -> String {
    let legacy_settings = crate::settings_import::read_legacy_settings(home);
    claude_targets(home, configs, legacy_settings.as_ref())
        .iter()
        .map(|t| {
            format!(
                "{}={}",
                t.key,
                t.config_dir
                    .as_deref()
                    .map(|d| d.to_string_lossy().into_owned())
                    .unwrap_or_default()
            )
        })
        .collect::<Vec<_>>()
        .join(";")
}

/// Reads every account now and stores the result. Callers hold `read_lock`.
async fn read_and_store(
    data_dir: &Path,
    home: &Path,
    configs: &[fondation_protocol::ProviderInstanceConfig],
    accounts: String,
) -> CachedLimits {
    let mut report = read_limits(home, configs).await;
    let observed_ms = now_ms();
    report.observed_at_ms = Some(observed_ms);
    let entry = CachedLimits {
        version: LIMITS_CACHE_VERSION,
        accounts,
        observed_ms,
        report,
    };
    save_cached(data_dir, &entry);
    cache().lock().entry = Some(entry.clone());
    entry
}

fn spawn_refresh(rt: Arc<FondationRuntime>, home: PathBuf) {
    {
        let mut c = cache().lock();
        if c.refreshing {
            return;
        }
        c.refreshing = true;
    }
    tokio::spawn(async move {
        let _guard = read_lock().lock().await;
        let configs = rt.store.list_provider_configs().unwrap_or_default();
        let accounts = accounts_fingerprint(&home, &configs);
        read_and_store(rt.store.data_dir(), &home, &configs, accounts).await;
        cache().lock().refreshing = false;
    });
}

/// Report to serve: the cached one at once when it covers the same cards (read again in the
/// background past a minute), else a read now.
async fn limits_report(rt: &Arc<FondationRuntime>, fresh: bool) -> LimitsReport {
    let home = std::env::var("HOME").map(PathBuf::from).unwrap_or_default();
    let data_dir = rt.store.data_dir().to_path_buf();
    let configs = rt.store.list_provider_configs().unwrap_or_default();
    let accounts = accounts_fingerprint(&home, &configs);
    let usable = |c: &LimitsCache, max_age: i64| -> Option<CachedLimits> {
        c.entry
            .as_ref()
            .filter(|e| e.accounts == accounts && now_ms() - e.observed_ms < max_age)
            .cloned()
    };
    let cached = {
        let mut c = cache().lock();
        if !c.loaded {
            c.loaded = true;
            if c.entry.is_none() {
                c.entry = load_cached(&data_dir);
            }
        }
        if fresh {
            usable(&c, FRESH_MIN_MS)
        } else {
            usable(&c, i64::MAX)
        }
    };
    if let Some(entry) = cached {
        let stale = now_ms() - entry.observed_ms >= CACHE_TTL_MS;
        if stale {
            spawn_refresh(Arc::clone(rt), home);
        }
        let mut report = entry.report;
        report.refreshing = cache().lock().refreshing;
        return report;
    }
    let _guard = read_lock().lock().await;
    // Another request may have read while this one waited.
    let max_age = if fresh { FRESH_MIN_MS } else { CACHE_TTL_MS };
    if let Some(entry) = usable(&cache().lock(), max_age) {
        return entry.report;
    }
    read_and_store(&data_dir, &home, &configs, accounts)
        .await
        .report
}

/// Error row of a native bot card whose day cannot be read.
const BOT_COST_UNREADABLE: &str = "Today's spend could not be read; the bot's turns are refused";

/// One card per native bot: today's spend against its daily cap, reset at the next local
/// midnight. Money stays in integer micro-dollars and cents until the label and the percent.
/// A cap of 0 (or below) refuses every request: the card is full.
fn native_bot_pools(
    spend: &[fondation_bots::engine_native::cost::BotSpend],
    now_ms: i64,
) -> Vec<LimitPool> {
    use fondation_bots::engine_native::cost::next_local_midnight_ms;
    let resets_at_ms = next_local_midnight_ms(now_ms);
    spend
        .iter()
        .map(|s| {
            let mut acc = LimitAccount {
                key: format!("bot-{}", s.bot_id),
                label: s.bot_name.clone(),
                plan: None,
                windows: Vec::new(),
                observed_at_ms: now_ms,
                email: None,
                reset_credits: None,
                error: None,
            };
            if s.ledger_error.is_some() {
                acc.error = Some(BOT_COST_UNREADABLE.into());
            } else {
                let micro = s.today.micro_usd;
                let cap_micro = s.limit_cents.saturating_mul(10_000);
                let used_percent = if cap_micro == 0 {
                    100.0
                } else {
                    (micro as f64 / cap_micro as f64 * 100.0).min(100.0)
                };
                acc.plan = Some(format!(
                    "{:.2} $ / {:.2} $",
                    micro as f64 / 1_000_000.0,
                    s.limit_cents as f64 / 100.0
                ));
                acc.windows.push(LimitWindow {
                    id: "cost_day".into(),
                    label: "Today".into(),
                    used_percent,
                    window_minutes: Some(1440),
                    resets_at_ms: Some(resets_at_ms),
                });
            }
            pool(
                "fondation-bot",
                &format!("bot-{}", s.bot_id),
                &s.bot_name,
                acc,
            )
        })
        .collect()
}

/// The native bot cards of the daemon's live bots (a deleted bot has no row, so no card). None
/// before the bots runtime exists.
fn bot_limit_pools(rt: &FondationRuntime, now_ms: i64) -> Vec<LimitPool> {
    let Some(bots) = rt.bots() else {
        return Vec::new();
    };
    let list = match bots.store.list_bots() {
        Ok(l) => l,
        Err(e) => {
            tracing::warn!(error = %e, "usage_limits_bot_list_failed");
            return Vec::new();
        }
    };
    let spend = fondation_bots::engine_native::cost::native_bot_spend(&bots.ledger, &list, now_ms);
    native_bot_pools(&spend, now_ms)
}

async fn api_limits(
    State(rt): State<Arc<FondationRuntime>>,
    Query(query): Query<LimitsQuery>,
) -> Json<LimitsReport> {
    let fresh = query.fresh.is_some_and(|f| f == "1" || f == "true");
    let mut report = if crate::usage_limits_test_config::accounts_off() {
        LimitsReport::default()
    } else {
        limits_report(&rt, fresh).await
    };
    // Bot cards are read live, after the (cached) account read.
    report.pools.extend(bot_limit_pools(&rt, now_ms()));
    // Names and colors follow the saved instances live (the read itself stays cached).
    apply_instance_appearance(
        &mut report,
        &rt.store.list_provider_configs().unwrap_or_default(),
    );
    report.can_manage_providers = Some(
        std::env::var("FONDATION_PROVIDERS_MANAGE")
            .map(|v| v != "0")
            .unwrap_or(true),
    );
    Json(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Codex installed by npm (`codex.cmd` on Windows) answers, also after a line that is not
    /// UTF-8.
    #[tokio::test]
    async fn an_npm_installed_codex_reports_its_limits() {
        use fondation_providers::agent_process::test_support::{Launcher, install_script_fake_as};
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("codex");
        std::fs::write(
            &bin,
            r#"#!/usr/bin/env python3
import json, sys
assert sys.argv[1:] == ["app-server"]
sys.stdout.buffer.write(b"d\xe9marrage\n"); sys.stdout.flush()
for line in sys.stdin:
    m = json.loads(line)
    if "id" in m:
        r = {"account": {"type": "chatgpt"}} if m["method"] == "account/read" else {"ok": m["method"]}
        print(json.dumps({"id": m["id"], "result": r})); sys.stdout.flush()
"#,
        )
        .unwrap();
        install_script_fake_as(&bin, Launcher::NpmShim);
        let bin = resolve_binary(&bin.display().to_string()).expect("found");
        let (_, limits) = codex_session(&bin, None).await.unwrap();
        assert_eq!(limits.unwrap()["ok"], "account/rateLimits/read");
    }

    #[cfg(windows)]
    #[test]
    fn config_dir_takes_a_windows_home_prefix() {
        let home = Path::new(r"C:\Users\Jean");
        assert_eq!(
            expand_home(r"~\.claude-work", home),
            home.join(".claude-work")
        );
    }

    // Recorded answers with fake values (shapes copied from live answers, no real account data).
    const CLAUDE_USAGE: &str = r#"{
        "five_hour": {"utilization": 12.0, "resets_at": "2026-12-14T20:00:00.123456+00:00"},
        "seven_day": {"utilization": 74.0, "utilization_precise": 73.3, "resets_at": "2026-12-16T18:00:00.323466+00:00"},
        "seven_day_opus": null,
        "extra_usage": {"is_enabled": true, "monthly_limit": null, "used_credits": 0.0, "utilization": null},
        "limits": [
            {"kind": "weekly_all", "group": "weekly", "percent": 74, "resets_at": "2026-12-16T18:00:00+00:00", "scope": null},
            {"kind": "weekly_scoped", "group": "weekly", "percent": 5, "resets_at": "2026-12-16T18:00:00+00:00",
             "scope": {"model": {"id": null, "display_name": "Fable"}, "surface": null}}
        ],
        "spend": {"used": {"amount_minor": 500, "currency": "USD", "exponent": 2},
                  "limit": {"amount_minor": 2000, "currency": "USD", "exponent": 2}, "enabled": true}
    }"#;

    #[test]
    fn parses_claude_oauth_usage() {
        let v: Value = serde_json::from_str(CLAUDE_USAGE).unwrap();
        let w = claude_usage_windows(&v);
        let ids: Vec<&str> = w.iter().map(|w| w.id.as_str()).collect();
        assert_eq!(
            ids,
            ["five_hour", "seven_day", "seven_day_fable", "monthly_spend"]
        );
        assert_eq!(w[0].label, "Session");
        assert_eq!(w[0].window_minutes, Some(300));
        assert_eq!(w[1].label, "Weekly");
        assert_eq!(w[1].used_percent, 74.0);
        assert_eq!(
            w[1].resets_at_ms,
            parse_rfc3339_ms("2026-12-16T18:00:00.323466Z")
        );
        assert_eq!(w[2].label, "Weekly \u{00B7} Fable");
        assert_eq!(w[2].used_percent, 5.0);
        assert_eq!(w[3].used_percent, 25.0);
    }

    #[test]
    fn claude_null_windows_and_old_shape() {
        let v = json!({"five_hour": null, "seven_day": {"utilization": 10.0, "resets_at": null},
                       "seven_day_opus": {"utilization": 30.0, "resets_at": "2026-12-16T18:00:00Z"}});
        let w = claude_usage_windows(&v);
        assert_eq!(w.len(), 2);
        assert_eq!(w[0].resets_at_ms, None);
        assert_eq!(w[1].label, "Weekly \u{00B7} Opus");
    }

    #[test]
    fn parses_claude_credentials_without_leaking() {
        let (tok, exp, sub) = parse_claude_credentials_json(
            r#"{"claudeAiOauth":{"accessToken":"fake-access","refreshToken":"fake-refresh","expiresAt":1797150000000,"subscriptionType":"max"}}"#,
        )
        .unwrap();
        assert_eq!(tok, "fake-access");
        assert_eq!(exp, Some(1_797_150_000_000));
        assert_eq!(sub.as_deref(), Some("max"));
        assert!(
            parse_claude_credentials_json(r#"{"claudeAiOauth":{"accessToken":"  "}}"#).is_none()
        );
        assert!(parse_claude_credentials_json("not json").is_none());
    }

    #[test]
    fn claude_keychain_service_names() {
        assert_eq!(claude_keychain_service(None), "Claude Code-credentials");
        // sha256("/tmp/claude-work")[..8]
        use sha2::{Digest, Sha256};
        let h = Sha256::digest(b"/tmp/claude-work");
        let want = format!(
            "Claude Code-credentials-{:02x}{:02x}{:02x}{:02x}",
            h[0], h[1], h[2], h[3]
        );
        assert_eq!(
            claude_keychain_service(Some(Path::new("/tmp/claude-work"))),
            want
        );
    }

    #[test]
    fn limit_cards_take_instance_name_and_color() {
        let acc = LimitAccount {
            key: "claude-work".into(),
            label: "Claude Work".into(),
            plan: None,
            windows: vec![],
            observed_at_ms: 0,
            email: None,
            reset_credits: None,
            error: None,
        };
        let mut report = LimitsReport {
            pools: vec![pool("claude", "claude-work", "Claude Work", acc)],
            ..Default::default()
        };
        let cfg = fondation_protocol::ProviderInstanceConfig {
            instance_id: "claude-work".into(),
            label: "Pro".into(),
            driver_kind: "claude".into(),
            binary_path: None,
            args: vec!["CLAUDE_CONFIG_DIR=~/.claude-work".into()],
            default_model: None,
            enabled: true,
            appearance: fondation_protocol::ProviderAppearance {
                accent_color: Some("#05980C".into()),
                font_design: Some("serif".into()),
                ..Default::default()
            },
        };
        apply_instance_appearance(&mut report, &[cfg]);
        let p = &report.pools[0];
        assert_eq!(p.label, "Pro");
        assert_eq!(p.accounts[0].label, "Pro");
        assert_eq!(p.appearance.accent_color.as_deref(), Some("#05980c"));
        assert_eq!(p.badge_text.as_deref(), Some("PR"));
        let v = serde_json::to_value(p).unwrap();
        assert_eq!(v["font_design"], "serif");
        assert_eq!(v["instance_id"], "claude-work");
    }

    #[test]
    fn claude_targets_merge_daemon_and_legacy_accounts() {
        let home =
            std::env::temp_dir().join(format!("fondation-limits-claude-{}", std::process::id()));
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        let configs = vec![fondation_protocol::ProviderInstanceConfig {
            instance_id: "claude-work".into(),
            label: "Work".into(),
            driver_kind: "claude".into(),
            binary_path: None,
            args: vec!["CLAUDE_CONFIG_DIR=~/.claude-work".into()],
            default_model: None,
            enabled: true,
            appearance: Default::default(),
        }];
        let legacy = json!({"providerInstances": {
            "claudeAgent": {"driver": "claudeAgent", "displayName": "Claude"},
            "claudeAgent_team": {"driver": "claudeAgent", "displayName": "Claude Team", "enabled": true,
                                 "config": {"homePath": "~/.claude-team"}},
            "dup": {"driver": "claudeAgent", "config": {"homePath": "~/.claude-work/"}},
            "codex": {"driver": "codex"}
        }});
        let t = claude_targets(&home, &configs, Some(&legacy));
        let _ = std::fs::remove_dir_all(&home);
        let keys: Vec<&str> = t.iter().map(|t| t.key.as_str()).collect();
        assert_eq!(
            keys,
            ["claude-default", "claude-work", "claude-claudeagent_team"]
        );
        assert_eq!(t[2].label, "Claude Team");
        assert_eq!(t[2].config_dir, Some(home.join(".claude-team")));
    }

    fn claude_cfg(
        id: &str,
        label: &str,
        args: &[&str],
        enabled: bool,
    ) -> fondation_protocol::ProviderInstanceConfig {
        fondation_protocol::ProviderInstanceConfig {
            instance_id: id.into(),
            label: label.into(),
            driver_kind: "claude".into(),
            binary_path: None,
            args: args.iter().map(|a| a.to_string()).collect(),
            default_model: None,
            enabled,
            appearance: Default::default(),
        }
    }

    #[test]
    fn claude_targets_give_every_instance_its_own_card() {
        let home =
            std::env::temp_dir().join(format!("fondation-limits-personal-{}", std::process::id()));
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        // Saved order (instance id), like the store returns it.
        let configs = vec![
            claude_cfg(
                "claude-work",
                "Claude Work",
                &["CLAUDE_CONFIG_DIR=~/.claude-work"],
                true,
            ),
            claude_cfg("claude-default", "Claude", &[], true),
            claude_cfg("claude-off", "Off", &[], false),
            claude_cfg("claude-personal", "Claude Personal", &[], true),
        ];
        let legacy = json!({"providerInstances": {
            "claudeAgent_claude_work": {"driver": "claudeAgent", "displayName": "Claude Work",
                                          "config": {"homePath": "~/.claude-work"}},
            "claudeAgent_claude_personal": {"driver": "claudeAgent", "displayName": "Claude Personal"}
        }});
        let t = claude_targets(&home, &configs, Some(&legacy));
        let _ = std::fs::remove_dir_all(&home);
        let keys: Vec<&str> = t.iter().map(|t| t.key.as_str()).collect();
        assert_eq!(keys, ["claude-default", "claude-personal", "claude-work"]);
        assert_eq!(t[1].label, "Claude Personal");
        // Same account as the default card: one read, two cards.
        assert_eq!(t[0].config_dir, None);
        assert_eq!(t[1].config_dir, None);
        let fp = accounts_fingerprint(&home, &configs);
        assert!(fp.contains("claude-personal="));
    }

    fn claude_target(key: &str, label: &str, dir: Option<&str>) -> ClaudeTarget {
        ClaudeTarget {
            key: key.into(),
            label: label.into(),
            config_dir: dir.map(PathBuf::from),
        }
    }

    fn claude_read(dir: Option<&str>, session: f64, identity: ClaudeIdentity) -> ClaudeRead {
        ClaudeRead {
            config_dir: dir.map(PathBuf::from),
            account: LimitAccount {
                key: String::new(),
                label: String::new(),
                plan: Some("Claude Max".into()),
                windows: vec![LimitWindow {
                    id: "five_hour".into(),
                    label: "Session".into(),
                    used_percent: session,
                    window_minutes: Some(SESSION_MINS),
                    resets_at_ms: None,
                }],
                observed_at_ms: 1,
                email: None,
                reset_credits: None,
                error: None,
            },
            identity,
        }
    }

    fn identity(account: Option<&str>, token: &str) -> ClaudeIdentity {
        ClaudeIdentity {
            account: account.map(|a| sha256(a.as_bytes())),
            token: Some(sha256(token.as_bytes())),
        }
    }

    #[test]
    fn claude_account_hash_needs_an_account_and_tells_orgs_apart() {
        let a = json!({"oauthAccount": {"accountUuid": "acct-1", "organizationUuid": "org-1"}});
        let b = json!({"oauthAccount": {"accountUuid": "acct-1", "organizationUuid": "org-2"}});
        let a2 = json!({"oauthAccount": {"accountUuid": " acct-1 ", "organizationUuid": "org-1"}});
        assert!(claude_account_hash(&a).is_some());
        assert_eq!(claude_account_hash(&a), claude_account_hash(&a2));
        assert_ne!(claude_account_hash(&a), claude_account_hash(&b));
        assert!(claude_account_hash(&json!({"oauthAccount": {"accountUuid": ""}})).is_none());
        assert!(claude_account_hash(&json!({})).is_none());
    }

    #[test]
    fn claude_identity_matches_on_account_or_token_only() {
        let a = identity(Some("acct-1"), "tok-a");
        assert!(a.same_as(&identity(Some("acct-1"), "tok-b")));
        assert!(a.same_as(&identity(None, "tok-a")));
        assert!(!a.same_as(&identity(Some("acct-2"), "tok-b")));
        assert!(!a.same_as(&identity(None, "tok-b")));
        // Two signed-out folders are not the same account.
        assert!(!ClaudeIdentity::default().same_as(&ClaudeIdentity::default()));
    }

    #[test]
    fn claude_cards_on_the_same_folder_warn_instead_of_copying_bars() {
        // The live setup: "Claude Personal" has no CLAUDE_CONFIG_DIR, so it reads ~/.claude too.
        let targets = [
            claude_target("claude-default", "Claude", None),
            claude_target("claude-personal", "Claude Personal", None),
            claude_target("claude-work", "Claude Work", Some("/h/.claude-work")),
        ];
        let reads = [
            claude_read(None, 54.0, identity(Some("acct-personal"), "tok-1")),
            claude_read(
                Some("/h/.claude-work"),
                7.0,
                identity(Some("acct-work"), "tok-2"),
            ),
        ];
        let pools = claude_pools(&targets, &reads);
        let keys: Vec<&str> = pools.iter().map(|p| p.key.as_str()).collect();
        assert_eq!(keys, ["claude-default", "claude-personal", "claude-work"]);
        assert_eq!(pools[0].same_account_as, None);
        assert_eq!(pools[0].accounts[0].windows[0].used_percent, 54.0);
        assert_eq!(pools[1].same_account_as.as_deref(), Some("claude-default"));
        assert!(pools[1].accounts[0].windows.is_empty());
        let warning = pools[1].accounts[0].error.as_deref().unwrap();
        assert!(warning.contains("Same Claude sign-in as Claude"));
        assert!(warning.contains("CLAUDE_CONFIG_DIR"));
        assert_eq!(pools[1].accounts[0].key, "claude-personal");
        assert_eq!(pools[2].same_account_as, None);
        assert_eq!(pools[2].accounts[0].windows[0].used_percent, 7.0);
    }

    #[test]
    fn claude_cards_in_two_folders_on_one_account_warn() {
        let targets = [
            claude_target("claude-default", "Claude", None),
            claude_target(
                "claude-personal",
                "Claude Personal",
                Some("/h/.claude-personal"),
            ),
            claude_target("claude-work", "Claude Work", Some("/h/.claude-work")),
        ];
        let reads = [
            claude_read(None, 54.0, identity(Some("acct-personal"), "tok-1")),
            // Separate folder and token, same account and organization.
            claude_read(
                Some("/h/.claude-personal"),
                54.0,
                identity(Some("acct-personal"), "tok-3"),
            ),
            claude_read(
                Some("/h/.claude-work"),
                7.0,
                identity(Some("acct-work"), "tok-2"),
            ),
        ];
        let pools = claude_pools(&targets, &reads);
        assert_eq!(pools[1].same_account_as.as_deref(), Some("claude-default"));
        assert!(pools[1].accounts[0].windows.is_empty());
        let warning = pools[1].accounts[0].error.as_deref().unwrap();
        assert!(warning.contains("same Claude account as Claude."));
        assert!(warning.contains("claude /login"));
        assert_eq!(pools[2].same_account_as, None);
        assert!(!pools[2].accounts[0].windows.is_empty());
    }

    #[test]
    fn signed_out_claude_folders_are_not_duplicates() {
        let targets = [
            claude_target("claude-a", "A", Some("/h/.claude-a")),
            claude_target("claude-b", "B", Some("/h/.claude-b")),
        ];
        let mut a = claude_read(Some("/h/.claude-a"), 0.0, ClaudeIdentity::default());
        a.account.windows.clear();
        a.account.error = Some("Sign in to Claude Code to see limits.".into());
        let mut b = claude_read(Some("/h/.claude-b"), 0.0, ClaudeIdentity::default());
        b.account.windows.clear();
        b.account.error = Some("Sign in to Claude Code to see limits.".into());
        let pools = claude_pools(&targets, &[a, b]);
        assert!(pools.iter().all(|p| p.same_account_as.is_none()));
        assert_eq!(
            pools[1].accounts[0].error.as_deref(),
            Some("Sign in to Claude Code to see limits.")
        );
    }

    #[test]
    fn limits_cache_round_trips_on_disk() {
        let dir =
            std::env::temp_dir().join(format!("fondation-limits-cache-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let acc = LimitAccount {
            key: "claude-personal".into(),
            label: "Claude Personal".into(),
            plan: Some("Claude Max".into()),
            windows: vec![LimitWindow {
                id: "session".into(),
                label: "Session".into(),
                used_percent: 12.0,
                window_minutes: Some(300),
                resets_at_ms: Some(1),
            }],
            observed_at_ms: 5,
            email: None,
            reset_credits: None,
            error: None,
        };
        let entry = CachedLimits {
            version: LIMITS_CACHE_VERSION,
            accounts: "claude-personal=".into(),
            observed_ms: 5,
            report: LimitsReport {
                pools: vec![pool("claude", "claude-personal", "Claude Personal", acc)],
                observed_at_ms: Some(5),
                ..Default::default()
            },
        };
        save_cached(&dir, &entry);
        let back = load_cached(&dir).expect("cache file");
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(back.accounts, "claude-personal=");
        assert_eq!(back.report, entry.report);
    }

    const CODEX_LIMITS: &str = r#"{
        "rateLimits": {"limitId": "codex", "planType": "plus",
            "primary": {"usedPercent": 25.5, "windowDurationMins": 300, "resetsAt": 1797150000},
            "secondary": {"usedPercent": 40.0, "windowDurationMins": 10080, "resetsAt": 1797500000}},
        "rateLimitsByLimitId": null,
        "rateLimitResetCredits": {"availableCount": 2, "credits": [
            {"status": "available", "expiresAt": 1797900000}, {"status": "available", "expiresAt": 1797800000},
            {"status": "used", "expiresAt": 1797000000}]},
        "accountId": "acct_fake"
    }"#;

    #[test]
    fn parses_codex_rate_limits() {
        let v: Value = serde_json::from_str(CODEX_LIMITS).unwrap();
        let (w, plan, credits) = codex_rate_limits(&v);
        assert_eq!(plan.as_deref(), Some("plus"));
        assert_eq!(w.len(), 2);
        assert_eq!(w[0].label, "Session");
        assert_eq!(w[0].used_percent, 25.5);
        assert_eq!(w[0].resets_at_ms, Some(1_797_150_000_000));
        assert_eq!(w[1].label, "Weekly");
        let c = credits.unwrap();
        assert_eq!(c.available_count, 2);
        assert_eq!(c.next_expires_at_ms, Some(1_797_800_000_000));
        assert_eq!(
            codex_plan_label("plus").as_deref(),
            Some("ChatGPT Plus Subscription")
        );
    }

    #[test]
    fn codex_free_plan_and_by_limit_id() {
        let v = json!({"rateLimits": {"planType": "free", "primary": {"usedPercent": 10.0}},
                       "rateLimitsByLimitId": {"codex": {"limitId": "codex", "planType": "free",
                           "primary": {"usedPercent": 60.0}, "individualLimit": {"remainingPercent": 80.0}}}});
        let (w, ..) = codex_rate_limits(&v);
        assert_eq!(w[0].label, "Monthly");
        assert_eq!(w[0].used_percent, 60.0);
        assert_eq!(w[1].label, "Monthly credit limit");
        assert_eq!(w[1].used_percent, 20.0);
        let other = json!({"rateLimits": {"limitId": "other", "primary": {"usedPercent": 1.0}}});
        assert!(codex_rate_limits(&other).0.is_empty());
    }

    const AGY_USAGE: &str = r#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
        {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","name":"Weekly","window":"weekly","remaining_fraction":0.8,"reset_time":"2026-12-19T05:28:15Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"2026-12-14T20:26:05Z"}]},
        {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":0.25},
            {"id":"3p-other","name":"Daily","window":"daily","remaining_fraction":0.5},
            {"id":"broken","window":"5h"}]}]}}}"#;

    #[test]
    fn parses_antigravity_usage() {
        let w = antigravity_usage_windows(AGY_USAGE).unwrap();
        assert_eq!(w.len(), 4);
        assert_eq!(w[0].label, "Gemini Models \u{00B7} Weekly");
        assert!((w[0].used_percent - 20.0).abs() < 1e-9);
        assert_eq!(w[0].resets_at_ms, parse_rfc3339_ms("2026-12-19T05:28:15Z"));
        assert_eq!(w[1].label, "Gemini Models \u{00B7} 5-hour");
        assert_eq!(w[1].used_percent, 0.0);
        assert_eq!(w[2].used_percent, 75.0);
        assert_eq!(w[3].label, "Claude and GPT models \u{00B7} Daily");
        assert_eq!(w[3].window_minutes, None);
        assert!(antigravity_usage_windows(r#"{"status":"ERROR"}"#).is_err());
        assert!(antigravity_usage_windows("garbage").is_err());
    }

    #[test]
    fn parses_offsets() {
        assert_eq!(
            parse_rfc3339_ms("2026-12-13T09:00:00Z"),
            parse_rfc3339_ms("2026-12-13T10:00:00+01:00")
        );
        assert_eq!(parse_rfc3339_ms("nope"), None);
    }

    #[tokio::test]
    async fn empty_home_reports_no_claude() {
        let dir =
            std::env::temp_dir().join(format!("fondation-limits-empty-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let t = claude_targets(&dir, &[], None);
        let _ = std::fs::remove_dir_all(&dir);
        assert!(t.is_empty());
    }

    // ── Native bot cards ──

    fn spend(
        id: &str,
        name: &str,
        usd: f64,
        limit: f64,
    ) -> fondation_bots::engine_native::cost::BotSpend {
        use fondation_bots::engine_native::cost::{BotSpend, DayCost, limit_cents, usd_to_micro};
        BotSpend {
            bot_id: id.into(),
            bot_name: name.into(),
            today: DayCost {
                day: "2026-12-15".into(),
                micro_usd: usd_to_micro(usd),
                ..DayCost::default()
            },
            limit_usd: limit,
            limit_cents: limit_cents(limit),
            ledger_error: None,
        }
    }

    const NOW: i64 = 1_797_364_800_000;

    #[test]
    fn native_bot_pool_shows_daily_spend() {
        let p = native_bot_pools(&[spend("b1", "Ops", 1.25, 5.0)], NOW);
        assert_eq!(p.len(), 1);
        assert_eq!(p[0].driver, "fondation-bot");
        assert_eq!(p[0].key, "bot-b1");
        assert_eq!(p[0].label, "Ops");
        let acc = &p[0].accounts[0];
        assert_eq!(acc.plan.as_deref(), Some("1.25 $ / 5.00 $"));
        assert_eq!(acc.error, None);
        let w = &acc.windows[0];
        assert_eq!((w.id.as_str(), w.label.as_str()), ("cost_day", "Today"));
        assert_eq!(w.used_percent, 25.0);
        assert_eq!(w.window_minutes, Some(1440));
        assert_eq!(
            w.resets_at_ms,
            Some(fondation_bots::engine_native::cost::next_local_midnight_ms(
                NOW
            ))
        );
        let over = native_bot_pools(&[spend("b1", "Ops", 9.0, 5.0)], NOW);
        assert_eq!(over[0].accounts[0].windows[0].used_percent, 100.0);
    }

    /// A cap of 0 (or below) refuses every request: the card is full, never a division by 0.
    #[test]
    fn zero_cap_card_is_full() {
        for limit in [0.0, -1.0, f64::NAN] {
            let p = native_bot_pools(&[spend("b1", "Ops", 0.0, limit)], NOW);
            let acc = &p[0].accounts[0];
            assert_eq!(acc.windows[0].used_percent, 100.0, "{limit}");
            assert_eq!(acc.plan.as_deref(), Some("0.00 $ / 0.00 $"), "{limit}");
        }
    }

    #[test]
    fn unreadable_day_is_an_error_card() {
        let mut s = spend("b1", "Ops", 0.0, 5.0);
        s.ledger_error = Some(fondation_bots::engine_native::cost::CostError::Unreadable);
        let p = native_bot_pools(&[s], NOW);
        let acc = &p[0].accounts[0];
        assert!(acc.windows.is_empty());
        assert_eq!(acc.plan, None);
        assert_eq!(acc.error.as_deref(), Some(BOT_COST_UNREADABLE));
    }

    /// Cards come from the live bot list: a provider bot has none, a deleted bot loses its card
    /// even though its spend stays in the ledger.
    #[tokio::test]
    async fn bot_cards_follow_the_live_native_bots() {
        use fondation_bots::engine_native::cost::{Usage, local_day};
        use fondation_bots::model::{
            Bot, BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotWorkspace, NativeVendor,
        };
        let dir = tempfile::tempdir().unwrap();
        let id = fondation_auth::HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store =
            Arc::new(fondation_store::FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(fondation_auth::AssetStore::new(dir.path().join("assets")).unwrap());
        let reg = Arc::new(fondation_providers::ProviderRegistry::default());
        let rt = FondationRuntime::new(id, store, assets, reg, 4321);
        assert!(bot_limit_pools(&rt, NOW).is_empty(), "no bots runtime yet");
        let _router = crate::bots_glue::install_with(&rt, None, Some(dir.path().join("bots")));
        let bots = rt.bots().expect("installed");
        let mk = |id: &str, engine: BotEngine| Bot {
            id: id.into(),
            name: format!("Bot {id}"),
            avatar: "B".into(),
            persona: "p".into(),
            engine,
            mode: BotMode::Supervised,
            workspace: BotWorkspace::Session,
            policy: BotPolicy::default(),
            limits: BotLimits::default(),
            home_thread_id: format!("thread_{id}"),
            status: BotStatus::Idle,
            status_reason: None,
            created_at: 1,
            updated_at: 1,
        };
        let native = BotEngine::Native {
            vendor: NativeVendor::Anthropic,
            model: "claude-opus-5-5".into(),
            secret_id: "BOT_ANTHROPIC_API_KEY".into(),
        };
        let provider = BotEngine::Provider {
            provider_instance_id: "claude".into(),
            model: "m".into(),
        };
        bots.store.create_bot(&mk("bot_n", native)).unwrap();
        bots.store.create_bot(&mk("bot_p", provider)).unwrap();
        let usage = Usage::default().billed(NativeVendor::Anthropic);
        bots.ledger
            .add("bot_n", &local_day(NOW), &usage, 2.5, NOW)
            .unwrap();
        let p = bot_limit_pools(&rt, NOW);
        assert_eq!(p.len(), 1);
        assert_eq!(
            (p[0].key.as_str(), p[0].label.as_str()),
            ("bot-bot_n", "Bot bot_n")
        );
        assert_eq!(p[0].accounts[0].windows[0].used_percent, 50.0);
        bots.store.delete_bot("bot_n").unwrap();
        assert!(bot_limit_pools(&rt, NOW).is_empty());
    }
}
