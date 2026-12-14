//! Subscription limits read from local agent logs (parity T3 "Limits" tab, UsageLimitsPooled).
//!
//! T3 asks each provider for the account's limits. Fondation stays local: the Codex CLI writes the
//! limits its server returned into every session log (`~/.codex/sessions/**/rollout-*.jsonl`, event
//! `token_count` with `rate_limits.primary` / `rate_limits.secondary`). The newest record wins.
//! No network call, no credential read.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::FondationRuntime;

pub fn usage_limits_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/usage/limits", get(api_limits))
        .route("/api/usage/limits/reset-credit", post(api_reset_credit))
}

/// Banked resets of an account (T3 `ServerProviderResetCredits`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ResetCredits {
    pub available_count: u32,
    #[serde(default)]
    pub next_expires_at_ms: Option<i64>,
    #[serde(default)]
    pub restores_percent: Option<u32>,
}

/// Optional overlay `~/.fondation/usage-limits-extra.json` : `{ "<account key>": { "email": "...",
/// "reset_credits": {...} } }`. Fondation reads no provider credential, so the account address and
/// banked resets only appear when this local file supplies them (tests, demo machines).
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

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct LimitWindow {
    pub id: String,
    pub label: String,
    pub used_percent: f64,
    pub window_minutes: Option<u64>,
    pub resets_at_ms: Option<i64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct LimitAccount {
    pub key: String,
    pub label: String,
    pub plan: Option<String>,
    pub windows: Vec<LimitWindow>,
    pub observed_at_ms: i64,
    /// Account address when known ; clients mask it until revealed (T3 AccountInstanceLabel).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reset_credits: Option<ResetCredits>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct LimitPool {
    pub driver: String,
    pub label: String,
    pub accounts: Vec<LimitAccount>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Default)]
pub struct LimitsReport {
    pub pools: Vec<LimitPool>,
    /// T3 `canManageProviders` (scope providers:manage): false hides "Use reset" and shows "This
    /// connection cannot manage provider accounts.". `FONDATION_PROVIDERS_MANAGE=0` on the daemon turns it off.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub can_manage_providers: Option<bool>,
}

fn window_label(minutes: Option<u64>, fallback: &str) -> String {
    match minutes {
        Some(m) if m >= 7 * 24 * 60 - 60 => "Weekly limit".into(),
        Some(m) if m >= 60 && m % 60 == 0 => format!("{}-hour limit", m / 60),
        Some(m) => format!("{m}-minute limit"),
        None => fallback.into(),
    }
}

fn parse_rfc3339_ms(s: &str) -> Option<i64> {
    // "2026-12-13T08:00:00.000Z": enough for ordering and relative resets.
    let s = s.trim_end_matches('Z');
    let (date, time) = s.split_once('T')?;
    let mut d = date.split('-').map(|x| x.parse::<i64>().ok());
    let (y, mo, da) = (d.next()??, d.next()??, d.next()??);
    let mut t = time.split(':');
    let h: i64 = t.next()?.parse().ok()?;
    let mi: i64 = t.next()?.parse().ok()?;
    let sec: f64 = t.next().unwrap_or("0").parse().ok()?;
    // Days from civil (Howard Hinnant).
    let y2 = if mo <= 2 { y - 1 } else { y };
    let era = y2.div_euclid(400);
    let yoe = y2 - era * 400;
    let mp = (mo + 9) % 12;
    let doy = (153 * mp + 2) / 5 + da - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some(((days * 86_400 + h * 3600 + mi * 60) as f64 * 1000.0 + sec * 1000.0) as i64)
}

fn parse_window(id: &str, v: &Value, observed_ms: i64) -> Option<LimitWindow> {
    let used = v.get("used_percent").and_then(Value::as_f64)?;
    let minutes = v.get("window_minutes").and_then(Value::as_u64);
    let resets = v
        .get("resets_at")
        .and_then(Value::as_i64)
        .map(|s| if s > 10_000_000_000 { s } else { s * 1000 })
        .or_else(|| {
            v.get("resets_in_seconds")
                .and_then(Value::as_i64)
                .map(|s| observed_ms + s * 1000)
        });
    let fallback = if id == "primary" {
        "Session limit"
    } else {
        "Weekly limit"
    };
    Some(LimitWindow {
        id: id.into(),
        label: window_label(minutes, fallback),
        used_percent: used.clamp(0.0, 100.0),
        window_minutes: minutes,
        resets_at_ms: resets,
    })
}

/// Newest `rate_limits` record of one Codex session log, with its timestamp.
pub fn latest_codex_limits(text: &str) -> Option<(i64, Vec<LimitWindow>, Option<String>)> {
    let mut best: Option<(i64, Vec<LimitWindow>, Option<String>)> = None;
    for line in text.lines() {
        if !line.contains("rate_limits") {
            continue;
        }
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let ts = v
            .get("timestamp")
            .and_then(Value::as_str)
            .and_then(parse_rfc3339_ms)
            .unwrap_or(0);
        let payload = v.get("payload").unwrap_or(&v);
        let Some(rl) = payload
            .get("rate_limits")
            .or_else(|| payload.get("info").and_then(|i| i.get("rate_limits")))
        else {
            continue;
        };
        let mut windows = Vec::new();
        for id in ["primary", "secondary"] {
            if let Some(w) = rl.get(id).and_then(|w| parse_window(id, w, ts)) {
                windows.push(w);
            }
        }
        if windows.is_empty() {
            continue;
        }
        let plan = rl
            .get("plan_type")
            .and_then(Value::as_str)
            .map(String::from);
        if best.as_ref().is_none_or(|(t, ..)| ts >= *t) {
            best = Some((ts, windows, plan));
        }
    }
    best
}

fn collect_logs(dir: &Path, out: &mut Vec<(std::time::SystemTime, PathBuf)>, depth: usize) {
    if depth > 5 {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for e in entries.flatten() {
        let p = e.path();
        if p.is_dir() {
            collect_logs(&p, out, depth + 1);
        } else if p.extension().is_some_and(|x| x == "jsonl") {
            let m = e
                .metadata()
                .and_then(|m| m.modified())
                .unwrap_or(std::time::UNIX_EPOCH);
            out.push((m, p));
        }
    }
}

/// Newest rate limits found in one Codex sessions folder.
fn read_codex_sessions(dir: &Path) -> Option<(i64, Vec<LimitWindow>, Option<String>)> {
    let mut logs = Vec::new();
    collect_logs(dir, &mut logs, 0);
    logs.sort_by(|a, b| b.0.cmp(&a.0));
    let mut best: Option<(i64, Vec<LimitWindow>, Option<String>)> = None;
    // The newest few logs are enough: limits are account-wide.
    for (_, p) in logs.into_iter().take(12) {
        let Ok(text) = std::fs::read_to_string(&p) else {
            continue;
        };
        if let Some(found) = latest_codex_limits(&text) {
            if best.as_ref().is_none_or(|(t, ..)| found.0 > *t) {
                best = Some(found);
            }
        }
    }
    best
}

/// Other Codex profiles (one `CODEX_HOME` per ChatGPT account) listed in
/// `~/.fondation/codex-accounts.json` : `[{ "key": "codex-work", "label": "Work", "codex_home": "/path" }]`.
/// T3 pools every account of a provider in one card with one segment per account.
#[derive(Debug, Clone, Deserialize)]
struct CodexProfile {
    key: String,
    #[serde(default)]
    label: Option<String>,
    codex_home: PathBuf,
}

fn read_codex_profiles(home: &Path) -> Vec<CodexProfile> {
    std::fs::read_to_string(home.join(".fondation").join("codex-accounts.json"))
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_default()
}

fn codex_account(
    key: String,
    label: Option<String>,
    found: (i64, Vec<LimitWindow>, Option<String>),
) -> LimitAccount {
    let (ts, windows, plan) = found;
    LimitAccount {
        key,
        label: label.unwrap_or_else(|| {
            plan.clone()
                .map(|p| format!("ChatGPT {p}"))
                .unwrap_or_else(|| "Codex".into())
        }),
        plan,
        windows,
        observed_at_ms: ts,
        email: None,
        reset_credits: None,
    }
}

pub fn read_limits(home: &Path) -> LimitsReport {
    let mut accounts = Vec::new();
    if let Some(found) = read_codex_sessions(&home.join(".codex").join("sessions")) {
        accounts.push(codex_account("codex".into(), None, found));
    }
    for profile in read_codex_profiles(home) {
        if accounts.iter().any(|a: &LimitAccount| a.key == profile.key) {
            continue;
        }
        if let Some(found) = read_codex_sessions(&profile.codex_home.join("sessions")) {
            accounts.push(codex_account(profile.key, profile.label, found));
        }
    }
    let mut report = LimitsReport::default();
    if !accounts.is_empty() {
        report.pools.push(LimitPool {
            driver: "codex".into(),
            label: "Codex".into(),
            accounts,
        });
    }
    let extras = read_extras(home);
    for pool in &mut report.pools {
        for acc in &mut pool.accounts {
            if let Some(x) = extras.get(&acc.key) {
                acc.email = x.email.clone();
                acc.reset_credits = x.reset_credits.clone();
            }
        }
    }
    report
}

#[derive(Debug, Deserialize)]
pub struct ResetCreditRequest {
    pub account: String,
}

/// T3 consumeResetCredit. Fondation has no provider account API: nothing is redeemed and nothing is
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

async fn api_limits(State(_rt): State<Arc<FondationRuntime>>) -> Json<LimitsReport> {
    let home = std::env::var("HOME").map(PathBuf::from).unwrap_or_default();
    Json(
        tokio::task::spawn_blocking(move || {
            let mut r = read_limits(&home);
            r.can_manage_providers = Some(
                std::env::var("FONDATION_PROVIDERS_MANAGE")
                    .map(|v| v != "0")
                    .unwrap_or(true),
            );
            r
        })
        .await
        .unwrap_or_default(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_newest_codex_rate_limits() {
        let log = concat!(
            r#"{"timestamp":"2026-12-13T08:00:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":10.0,"window_minutes":300,"resets_in_seconds":600},"secondary":{"used_percent":40.0,"window_minutes":10080,"resets_in_seconds":86400}}}}"#,
            "\n",
            r#"{"timestamp":"2026-12-13T09:00:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":25.5,"window_minutes":300,"resets_at":1797150000},"plan_type":"plus"}}}"#,
            "\n"
        );
        let (ts, w, plan) = latest_codex_limits(log).unwrap();
        assert_eq!(ts, parse_rfc3339_ms("2026-12-13T09:00:00.000Z").unwrap());
        assert_eq!(w.len(), 1);
        assert_eq!(w[0].label, "5-hour limit");
        assert_eq!(w[0].used_percent, 25.5);
        assert_eq!(w[0].resets_at_ms, Some(1_797_150_000_000));
        assert_eq!(plan.as_deref(), Some("plus"));
    }

    #[test]
    fn labels_windows() {
        assert_eq!(window_label(Some(10080), "x"), "Weekly limit");
        assert_eq!(window_label(Some(300), "x"), "5-hour limit");
        assert_eq!(window_label(None, "Session limit"), "Session limit");
    }

    #[test]
    fn pools_extra_codex_profiles() {
        let dir =
            std::env::temp_dir().join(format!("fondation-limits-pool-{}", std::process::id()));
        let line = |pct: f64| {
            format!(
                r#"{{"timestamp":"2026-12-13T09:00:00.000Z","type":"event_msg","payload":{{"type":"token_count","rate_limits":{{"primary":{{"used_percent":{pct},"window_minutes":300,"resets_in_seconds":600}}}}}}}}"#
            )
        };
        std::fs::create_dir_all(dir.join(".codex/sessions")).unwrap();
        std::fs::write(dir.join(".codex/sessions/a.jsonl"), line(20.0)).unwrap();
        std::fs::create_dir_all(dir.join("work/sessions")).unwrap();
        std::fs::write(dir.join("work/sessions/b.jsonl"), line(70.0)).unwrap();
        std::fs::create_dir_all(dir.join(".fondation")).unwrap();
        let profiles = format!(
            r#"[{{"key":"codex-work","label":"Work","codex_home":"{}"}}]"#,
            dir.join("work").display()
        );
        std::fs::write(dir.join(".fondation/codex-accounts.json"), profiles).unwrap();
        let report = read_limits(&dir);
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(report.pools.len(), 1);
        let accounts = &report.pools[0].accounts;
        assert_eq!(accounts.len(), 2);
        assert_eq!(accounts[1].key, "codex-work");
        assert_eq!(accounts[1].label, "Work");
        assert_eq!(accounts[1].windows[0].used_percent, 70.0);
    }

    #[test]
    fn no_logs_no_pools() {
        let dir = std::env::temp_dir().join(format!("fondation-limits-{}", std::process::id()));
        assert!(read_limits(&dir).pools.is_empty());
    }
}
