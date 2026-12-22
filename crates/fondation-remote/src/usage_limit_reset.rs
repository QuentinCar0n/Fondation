//! Usage-limit resets a provider offers: reading the offer and using one.
//!
//! `POST /api/usage/limits/reset-credit` `{ "account", "attempt_id", "credit_id"? }`
//!
//! - Codex: `codex app-server`, `account/rateLimitResetCredit/consume` on the account's
//!   `CODEX_HOME`. Codex picks the credit.
//! - Claude: `POST /api/organizations/<org>/reset_rate_limits`, what `/limit-reset` of Claude Code
//!   calls. Anthropic does not document it: an answer this module does not know is never read as
//!   a success, and an offer it cannot read shows no button.
//!
//! A reset cannot be undone, so one must never be spent twice for one tap. `attempt_id` names the
//! tap and is the idempotency key given to the provider. The client keeps it while the answer says
//! `settled: false` (a timeout, a lost answer), and takes a new one after any other answer. Only
//! one reset runs at a time.
//!
//! Once a reset went through, the limits are read again and the chats paused on that account
//! resume when their auto-resume is on, instead of waiting for the old reset time.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use axum::extract::State;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::{AuthScope, ProviderInstanceConfig};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::FondationRuntime;
use crate::usage_limit_codex_targets::{codex_targets, read_codex_profiles};
use crate::usage_limits::{
    CLAUDE_USER_AGENT, ClaudeTarget, LimitAccount, LimitsReport, ResetCredits,
    accounts_fingerprint, cache, claude_json, claude_targets, codex_open, find_binary,
    parse_rfc3339_ms, read_and_store, read_claude_credentials, read_lock,
};

pub(crate) const ANTHROPIC_API: &str = "https://api.anthropic.com";
/// Name of the reset program in Anthropic's answers and requests.
const CLAUDE_PROGRAM: &str = "cedar_ember";
const OFFER_TIMEOUT: Duration = Duration::from_secs(10);
const REDEEM_TIMEOUT: Duration = Duration::from_secs(30);

pub(crate) fn router() -> Router<Arc<FondationRuntime>> {
    Router::new().route("/api/usage/limits/reset-credit", post(api_reset_credit))
}

/// One kind of reset the account can use now.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ResetOption {
    /// The provider's id of the reset, sent back as `credit_id`.
    pub id: String,
    /// `session`, `weekly`, `fable` or `full`: the clients pick the words.
    pub kind: String,
    pub available_count: u32,
    #[serde(default)]
    pub expires_at_ms: Option<i64>,
}

// ── Answers ─────────────────────────────────────────────────────────────────────────────────────

/// What became of one attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Outcome {
    /// The limits were refilled.
    Reset,
    /// This attempt had already gone through.
    AlreadyRedeemed,
    /// No limit to refill now: nothing was used.
    NothingToReset,
    /// The account has no reset left: nothing was used.
    NoCredit,
    /// Refused before anything was used.
    Failed(&'static str),
    /// No clear answer: the same attempt can be sent again.
    Unconfirmed(&'static str),
    /// Another reset is running.
    Busy,
}

impl Outcome {
    fn code(self) -> &'static str {
        match self {
            Self::Reset => "reset",
            Self::AlreadyRedeemed => "already_redeemed",
            Self::NothingToReset => "nothing_to_reset",
            Self::NoCredit => "no_credit",
            Self::Failed(_) => "failed",
            Self::Unconfirmed(_) => "unconfirmed",
            Self::Busy => "busy",
        }
    }

    fn message(self) -> &'static str {
        match self {
            Self::Reset => "Limits refilled.",
            Self::AlreadyRedeemed => "This reset had already gone through.",
            Self::NothingToReset => "No limit to refill right now. Nothing was used.",
            Self::NoCredit => "This account has no reset left. Nothing was used.",
            Self::Failed(m) | Self::Unconfirmed(m) => m,
            Self::Busy => "Another reset is in progress. Try again in a moment.",
        }
    }

    /// Whether the attempt is over: the next tap is a new attempt.
    fn settled(self) -> bool {
        !matches!(self, Self::Unconfirmed(_) | Self::Busy)
    }

    fn status(self) -> StatusCode {
        match self {
            Self::Failed(_) => StatusCode::UNPROCESSABLE_ENTITY,
            Self::Unconfirmed(_) => StatusCode::BAD_GATEWAY,
            Self::Busy => StatusCode::CONFLICT,
            _ => StatusCode::OK,
        }
    }
}

impl IntoResponse for Outcome {
    fn into_response(self) -> Response {
        let body = json!({
            "outcome": self.code(),
            "message": self.message(),
            "settled": self.settled(),
        });
        (self.status(), Json(body)).into_response()
    }
}

// ── Claude ──────────────────────────────────────────────────────────────────────────────────────

/// Ids sent to a provider: short, and nothing that changes the meaning of a URL or a JSON body.
fn valid_id(id: &str) -> bool {
    (1..=64).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// `session`, `weekly`, `fable` or `full`: the grant's own type, else what it refills.
fn grant_kind(grant: &Value) -> &'static str {
    if grant.get("gives_back_weekly").and_then(Value::as_bool) == Some(true) {
        return "fable";
    }
    match grant.get("type").and_then(Value::as_str) {
        Some("session") => return "session",
        Some("weekly") => return "weekly",
        Some("full") => return "full",
        _ => {}
    }
    let clears: Vec<&str> = grant
        .get("clears")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    let session = clears.contains(&"five_hour");
    let other = clears.iter().any(|c| *c != "five_hour");
    match (session, other) {
        (true, false) => "session",
        (false, true) => "weekly",
        _ => "full",
    }
}

/// The resets the account can use now, from the `cedar_ember` block of the usage answer. `None`
/// when there is no offer or its shape is not the expected one.
fn claude_offer(block: &Value, now_ms: i64) -> Option<ResetCredits> {
    if block.get("eligible").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let next_id = block.get("next_grant_id").and_then(Value::as_str)?;
    let usable: Vec<(&'static str, ResetOption)> = block
        .get("grants")
        .and_then(Value::as_array)?
        .iter()
        .filter_map(|g| {
            let flag = |k: &str| g.get(k).and_then(Value::as_bool);
            let id = g.get("id")?.as_str().filter(|id| valid_id(id))?;
            let left = u32::try_from(g.get("resets_left")?.as_u64()?).ok()?;
            let expires_at_ms = match g.get("ends_at") {
                None | Some(Value::Null) => None,
                Some(v) => Some(v.as_str().and_then(parse_rfc3339_ms)?),
            };
            let live = flag("usable_now") == Some(true)
                && flag("paused") != Some(true)
                && left > 0
                && expires_at_ms.is_none_or(|e| e > now_ms);
            let kind = grant_kind(g);
            live.then(|| {
                let option = ResetOption {
                    id: id.into(),
                    kind: kind.into(),
                    available_count: left,
                    expires_at_ms,
                };
                (kind, option)
            })
        })
        .collect();
    if !usable.iter().any(|(_, o)| o.id == next_id) {
        return None;
    }
    // One choice per kind: Anthropic's next reset first, else the one that expires first.
    let options: Vec<ResetOption> = ["session", "weekly", "fable", "full"]
        .into_iter()
        .filter_map(|kind| {
            let same = || usable.iter().filter(|(k, _)| *k == kind).map(|(_, o)| o);
            let pick =
                same().min_by_key(|o| (o.id != next_id, o.expires_at_ms.unwrap_or(i64::MAX)))?;
            Some(ResetOption {
                available_count: same().map(|o| o.available_count).sum(),
                ..pick.clone()
            })
        })
        .collect();
    Some(ResetCredits {
        available_count: options.iter().map(|o| o.available_count).sum(),
        next_expires_at_ms: options.iter().filter_map(|o| o.expires_at_ms).min(),
        restores_percent: None,
        options,
    })
}

/// Asks Anthropic which resets the account can use. Any failure means no offer: the limits
/// themselves are already read.
pub(crate) async fn read_claude_offer(
    http: &reqwest::Client,
    api: &str,
    token: &str,
    now_ms: i64,
) -> Option<ResetCredits> {
    let res = http
        .get(format!(
            "{api}/api/oauth/usage?{CLAUDE_PROGRAM}=1&skip_spend=1"
        ))
        .timeout(OFFER_TIMEOUT)
        .bearer_auth(token)
        .header("anthropic-beta", "oauth-2025-04-20")
        .header("user-agent", CLAUDE_USER_AGENT)
        .send()
        .await
        .ok()
        .filter(|r| r.status().is_success())?;
    let body: Value = res.json().await.ok()?;
    claude_offer(body.get(CLAUDE_PROGRAM)?, now_ms)
}

const CLAUDE_SIGN_IN: Outcome =
    Outcome::Failed("The Claude sign-in expired. Open Claude Code to refresh it.");
const CLAUDE_UNCONFIRMED: Outcome = Outcome::Unconfirmed(
    "Claude did not confirm the reset. Check your limits in a moment, then try again.",
);

/// Uses the reset `grant` of the organization.
async fn claim_claude(
    http: &reqwest::Client,
    api: &str,
    token: &str,
    organization: &str,
    grant: &str,
    attempt: &str,
) -> Outcome {
    let sent = http
        .post(format!(
            "{api}/api/organizations/{organization}/reset_rate_limits"
        ))
        .timeout(REDEEM_TIMEOUT)
        .bearer_auth(token)
        .header("anthropic-beta", "oauth-2025-04-20")
        .header("user-agent", CLAUDE_USER_AGENT)
        .json(&json!({
            "program": CLAUDE_PROGRAM,
            "grant_id": grant,
            "request_id": attempt,
        }))
        .send()
        .await;
    let res = match sent {
        Ok(r) => r,
        Err(e) if e.is_connect() => {
            return Outcome::Failed("Could not reach Anthropic. Nothing was used.");
        }
        Err(_) => return CLAUDE_UNCONFIRMED,
    };
    match res.status().as_u16() {
        200..=299 => {}
        401 | 403 => return CLAUDE_SIGN_IN,
        429 => {
            return Outcome::Failed(
                "Anthropic is limiting resets. Nothing was used. Try again in a minute.",
            );
        }
        _ => return CLAUDE_UNCONFIRMED,
    }
    let body: Value = res.json().await.unwrap_or(Value::Null);
    match body.get("result").and_then(Value::as_str) {
        Some("reset") => Outcome::Reset,
        Some("already_used") => Outcome::AlreadyRedeemed,
        Some("not_limited") => Outcome::NothingToReset,
        Some("ineligible") => Outcome::NoCredit,
        Some("cooldown") => {
            Outcome::Failed("Claude resets are cooling down. Nothing was used. Try again later.")
        }
        _ => CLAUDE_UNCONFIRMED,
    }
}

async fn redeem_claude(
    home: &Path,
    target: &ClaudeTarget,
    credit_id: Option<&str>,
    attempt: &str,
) -> Outcome {
    let offered = || {
        crate::usage_limits::cached_pools()
            .into_iter()
            .flat_map(|p| p.accounts)
            .find(|a| a.key == target.key)
            .and_then(|a| a.reset_credits)
            .and_then(|c| c.options.into_iter().next())
            .map(|o| o.id)
    };
    let Some(grant) = credit_id.map(String::from).or_else(offered) else {
        return Outcome::NoCredit;
    };
    let organization = claude_json(home, target).and_then(|v| {
        v.get("oauthAccount")?
            .get("organizationUuid")?
            .as_str()
            .map(str::trim)
            .filter(|o| valid_id(o))
            .map(String::from)
    });
    let creds = read_claude_credentials(home, target).await;
    let (Some(organization), Some(creds)) = (organization, creds) else {
        return Outcome::Failed("Sign in to Claude Code to use a reset.");
    };
    if creds.expires_at_ms.is_some_and(|e| e < crate::now_ms()) {
        return CLAUDE_SIGN_IN;
    }
    claim_claude(
        &reqwest::Client::new(),
        ANTHROPIC_API,
        &creds.access_token,
        &organization,
        &grant,
        attempt,
    )
    .await
}

// ── Codex ───────────────────────────────────────────────────────────────────────────────────────

/// Outcome of a refused `account/rateLimitResetCredit/consume`.
fn codex_refusal(message: &str) -> Outcome {
    if message.contains("unknown variant") {
        Outcome::Failed("Update Codex to use resets. Nothing was used.")
    } else if message.contains("authentication") {
        Outcome::Failed("Sign in to Codex to use a reset.")
    } else {
        CODEX_UNCONFIRMED
    }
}

const CODEX_UNCONFIRMED: Outcome = Outcome::Unconfirmed(
    "Codex did not confirm the reset. Check your limits in a moment, then try again.",
);

async fn redeem_codex(binary: &Path, codex_home: Option<&Path>, attempt: &str) -> Outcome {
    let run = async {
        let Ok(mut rpc) = codex_open(binary, codex_home).await else {
            return Outcome::Failed("Codex could not be started. Nothing was used.");
        };
        let asked = rpc
            .request(
                "account/rateLimitResetCredit/consume",
                json!({ "idempotencyKey": attempt }),
            )
            .await;
        match asked {
            Err(message) => codex_refusal(&message),
            Ok(v) => match v.get("outcome").and_then(Value::as_str) {
                Some("reset") => Outcome::Reset,
                Some("alreadyRedeemed") => Outcome::AlreadyRedeemed,
                Some("nothingToReset") => Outcome::NothingToReset,
                Some("noCredit") => Outcome::NoCredit,
                _ => CODEX_UNCONFIRMED,
            },
        }
    };
    tokio::time::timeout(REDEEM_TIMEOUT, run)
        .await
        .unwrap_or(CODEX_UNCONFIRMED)
}

// ── Route ───────────────────────────────────────────────────────────────────────────────────────

/// Whether the caller may manage the provider accounts of this Mac (also told to the clients by
/// `GET /api/usage/limits`).
pub(crate) fn can_manage_providers() -> bool {
    std::env::var("FONDATION_PROVIDERS_MANAGE").map_or(true, |v| v != "0")
        && crate::connection_scopes::has(AuthScope::ProvidersManage)
}

/// The account behind a limits card.
#[derive(Debug, Clone, PartialEq)]
enum Target {
    Claude(ClaudeTarget),
    Codex(Option<PathBuf>),
}

fn find_target(home: &Path, configs: &[ProviderInstanceConfig], account: &str) -> Option<Target> {
    let imported = crate::settings_import::read_legacy_settings(home);
    claude_targets(home, configs, imported.as_ref())
        .into_iter()
        .find(|t| t.key == account)
        .map(Target::Claude)
        .or_else(|| {
            codex_targets(configs, read_codex_profiles(home))
                .into_iter()
                .find(|(key, ..)| key == account)
                .map(|(_, _, dir)| Target::Codex(dir))
        })
}

/// Provider instances signed in through the same folder as `target`: they share its limits.
fn instances_on(home: &Path, configs: &[ProviderInstanceConfig], target: &Target) -> Vec<String> {
    match target {
        Target::Claude(t) => claude_targets(home, configs, None)
            .into_iter()
            .filter(|o| o.config_dir == t.config_dir)
            .map(|o| o.key)
            .collect(),
        Target::Codex(dir) => configs
            .iter()
            .filter(|c| c.driver_kind == "codex")
            .filter(|c| fondation_providers::codex_home_from_args(&c.args) == *dir)
            .map(|c| c.instance_id.clone())
            // The default account runs under this id even when no instance is saved for it.
            .chain(dir.is_none().then(|| "codex-default".to_string()))
            .collect(),
    }
}

/// Whether a turn can run again: no plan window is still full (the extra-usage cap is not one).
fn limits_are_open(account: &LimitAccount) -> bool {
    account.error.is_none()
        && account
            .windows
            .iter()
            .all(|w| w.id == "monthly_spend" || w.used_percent < 100.0)
}

fn redeem_lock() -> &'static tokio::sync::Mutex<()> {
    static LOCK: std::sync::OnceLock<tokio::sync::Mutex<()>> = std::sync::OnceLock::new();
    LOCK.get_or_init(|| tokio::sync::Mutex::new(()))
}

#[derive(Debug, Deserialize)]
struct ResetCreditRequest {
    /// Key of the limits card.
    account: String,
    /// Which reset, among `reset_credits.options`.
    #[serde(default)]
    credit_id: Option<String>,
    /// Missing in the apps from before resets worked.
    #[serde(default)]
    attempt_id: Option<String>,
}

async fn api_reset_credit(
    State(rt): State<Arc<FondationRuntime>>,
    Json(req): Json<ResetCreditRequest>,
) -> Response {
    if !can_manage_providers() {
        let text = "This connection cannot manage provider accounts.";
        return (StatusCode::FORBIDDEN, text).into_response();
    }
    // An agent's shell runs on this Mac without the token: it must not spend a reset.
    if let Some(text) = crate::bots_glue::reset_redeem_refused(&rt) {
        return (StatusCode::UNAUTHORIZED, text).into_response();
    }
    let Some(attempt) = req.attempt_id.filter(|a| valid_id(a)) else {
        let text = "Update the Fondation app to use a reset.";
        return (StatusCode::BAD_REQUEST, text).into_response();
    };
    if req.credit_id.as_deref().is_some_and(|c| !valid_id(c)) {
        return (StatusCode::BAD_REQUEST, "Unknown reset.").into_response();
    }
    let home = std::env::var("HOME").map(PathBuf::from).unwrap_or_default();
    let configs = rt.store.list_provider_configs().unwrap_or_default();
    let target = if crate::usage_limits_test_config::accounts_off() {
        None
    } else {
        find_target(&home, &configs, &req.account)
    };
    let Some(target) = target else {
        return (StatusCode::NOT_FOUND, "Unknown account.").into_response();
    };
    // Finishes even when the client hangs up: a reset that went through is always followed by a
    // fresh read of the limits.
    let task = tokio::spawn(async move {
        let Ok(_running) = redeem_lock().try_lock() else {
            return Outcome::Busy;
        };
        let (provider, outcome) = match &target {
            Target::Claude(t) => (
                "claude",
                redeem_claude(&home, t, req.credit_id.as_deref(), &attempt).await,
            ),
            Target::Codex(dir) => (
                "codex",
                match find_binary(&home, "codex") {
                    Some(bin) => redeem_codex(&bin, dir.as_deref(), &attempt).await,
                    None => Outcome::Failed("Codex is not installed on this Mac."),
                },
            ),
        };
        tracing::info!(provider, outcome = outcome.code(), "usage_reset_answered");
        if !matches!(outcome, Outcome::Failed(_)) {
            let went_through = matches!(outcome, Outcome::Reset | Outcome::AlreadyRedeemed);
            let instances = instances_on(&home, &configs, &target);
            refresh_after_reset(rt, home, req.account, move |rt, account| {
                if went_through && limits_are_open(account) {
                    crate::usage_limit::resume_after_reset(rt, &instances, crate::now_ms());
                }
            });
        }
        outcome
    });
    task.await
        .unwrap_or(Outcome::Unconfirmed(
            "The reset was not confirmed. Check your limits in a moment, then try again.",
        ))
        .into_response()
}

/// Reads every account again once a reset went through, in the background: the report is served as
/// `refreshing` meanwhile, so the clients keep asking until the new figures are there. The provider
/// can answer the old figures for a moment, so an unchanged account is read again a few times.
/// `then` gets the last report read.
fn refresh_after_reset(
    rt: Arc<FondationRuntime>,
    home: PathBuf,
    account: String,
    then: impl FnOnce(&Arc<FondationRuntime>, &LimitAccount) + Send + 'static,
) {
    let find = |r: &LimitsReport, key: &str| -> Option<LimitAccount> {
        r.pools
            .iter()
            .flat_map(|p| &p.accounts)
            .find(|a| a.key == key)
            .cloned()
    };
    cache().lock().refreshing = true;
    tokio::spawn(async move {
        // A read already running may have asked before the reset: this one waits for its turn.
        let _guard = read_lock().lock().await;
        cache().lock().refreshing = true;
        let before = cache()
            .lock()
            .entry
            .as_ref()
            .and_then(|e| find(&e.report, &account));
        let mut after = None;
        for wait_secs in [0, 1, 2, 4] {
            tokio::time::sleep(Duration::from_secs(wait_secs)).await;
            let configs = rt.store.list_provider_configs().unwrap_or_default();
            let accounts = accounts_fingerprint(&home, &configs);
            let entry = read_and_store(rt.store.data_dir(), &home, &configs, accounts).await;
            after = find(&entry.report, &account);
            let fresh = after.as_ref().is_some_and(|a| {
                a.error.is_none() && before.as_ref().is_none_or(|b| b.windows != a.windows)
            });
            if fresh {
                break;
            }
        }
        cache().lock().refreshing = false;
        if let Some(a) = after {
            then(&rt, &a);
        }
    });
}

#[cfg(test)]
#[path = "usage_limit_reset_tests.rs"]
mod tests;
