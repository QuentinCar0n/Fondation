//! `/api/bots` HTTP routes (SPEC section 7) and the `fondation-computer` MCP route.

use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Weak};
use std::time::Duration;

use axum::Json;
use axum::Router;
use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Path as AxPath, Query, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use fondation_store::StoreError;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::BotsRuntime;
use crate::channels::api::channel_routes;
use crate::channels::{ChannelKind, InboxSink};
use crate::coded::Coded;
use crate::computer::mcp::mcp_routes;
use crate::computer::{CONTROL_STATUS, HelperRequest, HelperStatus};
use crate::engine_native::cost::MAX_COST_USD_PER_DAY;
use crate::engine_native::{EngineRefusal, check_native_engine};
use crate::error::BotsError;
use crate::error_codes as codes;
use crate::inbox::{InboxEntry, InboxOrigin, InboxSource, NewInboxEntry, PushOutcome};
use crate::model::{
    Bot, BotEngine, BotLimits, BotPatch, BotPolicy, BotStatus, BotWorkspace, NewBot,
};
use crate::paths::valid_bot_id;
use crate::store::BotStore;
use crate::supervisor::{BotSupervisor, PauseReason};
use crate::templates::template_defaults;
use fondation_usage::scan::load_model_prices;

const MAX_NAME_CHARS: usize = 64;
pub(crate) const MEMORY_MAX_BYTES: usize = 1024 * 1024;
const DEFAULT_JOURNAL_LIMIT: u32 = 50;
const DEFAULT_SCREEN_WAIT_MS: u64 = 1500;
const MAX_SCREEN_WAIT_MS: u64 = 5000;
const ENGINE_UNAVAILABLE: &str = "Engine not available yet";
/// `error` of `GET /api/bots/{id}/cost` when today's stored spend cannot be read (the bot's
/// native turns are refused until it can).
const COST_UNREADABLE: &str = "Today's spend could not be read";

pub(crate) type ApiErr = (StatusCode, Json<Value>);
pub(crate) type ApiResult<T> = Result<T, ApiErr>;

/// A refusal with its stable code (`error_codes`, contract `docs/bots/error-codes.json`).
pub(crate) fn refuse(status: StatusCode, code: &str, msg: impl Into<String>) -> ApiErr {
    debug_assert!(
        codes::is_contract(code, status.as_u16()),
        "{code} {status} is not in docs/bots/error-codes.json"
    );
    (status, Json(codes::body(code, &msg.into())))
}

/// A refusal whose code follows its status (`bad_request`, `not_found`, `conflict`...). A
/// status the contract has no generic code for is sent as the contract's (400 or 500).
pub(crate) fn api_err(status: StatusCode, msg: impl Into<String>) -> ApiErr {
    let (code, sent) = codes::generic(status.as_u16());
    debug_assert_eq!(status.as_u16(), sent, "api_err status outside the contract");
    let sent = StatusCode::from_u16(sent).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    refuse(sent, code, msg)
}

pub(crate) fn bad(msg: impl Into<String>) -> ApiErr {
    api_err(StatusCode::BAD_REQUEST, msg)
}

pub(crate) fn not_found() -> ApiErr {
    api_err(StatusCode::NOT_FOUND, "Not found")
}

/// Maps a store failure to a status: unknown row 404, invalid input 400, duplicate key 409.
pub(crate) fn store_err(e: BotsError) -> ApiErr {
    let sqlite = match &e {
        BotsError::Sqlite(s) | BotsError::Store(StoreError::Sqlite(s)) => Some(s),
        _ => None,
    };
    if let Some(rusqlite::Error::SqliteFailure(f, _)) = sqlite
        && f.code == rusqlite::ErrorCode::ConstraintViolation
    {
        return api_err(StatusCode::CONFLICT, "Bot already exists");
    }
    match e {
        BotsError::NotFound(_) => not_found(),
        BotsError::Invalid(m) => bad(m),
        other => {
            tracing::warn!(error = %other, "bot_api_store_failed");
            api_err(StatusCode::INTERNAL_SERVER_ERROR, "Internal error")
        }
    }
}

pub(crate) fn internal(msg: &'static str, e: impl std::fmt::Display) -> ApiErr {
    tracing::warn!(error = %e, "{}", msg);
    api_err(StatusCode::INTERNAL_SERVER_ERROR, "Internal error")
}

fn check_id(id: &str) -> ApiResult<()> {
    if valid_bot_id(id) {
        Ok(())
    } else {
        Err(refuse(
            StatusCode::BAD_REQUEST,
            codes::INVALID_BOT_ID,
            "Invalid bot id",
        ))
    }
}

pub(crate) fn load_bot(rt: &BotsRuntime, id: &str) -> ApiResult<Bot> {
    check_id(id)?;
    rt.store
        .get_bot(id)
        .map_err(store_err)?
        .ok_or_else(not_found)
}

fn engine_kind(e: &BotEngine) -> &'static str {
    match e {
        BotEngine::Provider { .. } => "provider",
        BotEngine::Native { .. } => "native",
    }
}

fn check_engine(rt: &BotsRuntime, e: &BotEngine) -> ApiResult<()> {
    if !rt.engines.contains_key(engine_kind(e)) {
        return Err(refuse(
            StatusCode::BAD_REQUEST,
            codes::ENGINE_UNAVAILABLE,
            ENGINE_UNAVAILABLE,
        ));
    }
    // The native engine's own turn checks (`check_native_engine`) with the user's prices now,
    // so a bad engine fails here, not at the first turn. The turn checks again (prices change).
    // The message never repeats the model or `secretId`.
    if let BotEngine::Native {
        vendor,
        model,
        secret_id,
    } = e
    {
        let prices = load_model_prices(rt.store.fondation());
        if let Err(refusal) = check_native_engine(*vendor, model, secret_id, &prices) {
            let lead = match refusal {
                EngineRefusal::InvalidSecretId => "Invalid secretId",
                EngineRefusal::ModelVendorMismatch | EngineRefusal::UnpricedModel => {
                    "Invalid model"
                }
            };
            return Err(refuse(
                StatusCode::BAD_REQUEST,
                refusal.code(),
                format!("{lead}: {}", refusal.detail(*vendor)),
            ));
        }
    }
    Ok(())
}

fn check_name(name: &str) -> ApiResult<String> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > MAX_NAME_CHARS {
        return Err(bad("Name must be 1 to 64 characters"));
    }
    Ok(name.to_string())
}

/// The daily cost cap is a finite number of dollars from 0 to [`MAX_COST_USD_PER_DAY`] (the
/// apps' maximum). A huge value would saturate `limit_cents` and leave no cap at all.
fn check_limits(limits: &BotLimits) -> ApiResult<()> {
    let usd = limits.max_cost_usd_per_day;
    if !usd.is_finite() || !(0.0..=MAX_COST_USD_PER_DAY).contains(&usd) {
        return Err(bad("The daily cost limit must be from $0 to $1000"));
    }
    Ok(())
}

/// `~` and `~/x` become absolute under the home folder; anything else must be absolute.
fn normalize_folders(policy: &mut BotPolicy) -> ApiResult<()> {
    let home = dirs::home_dir();
    for f in &mut policy.allowed_folders {
        let raw = f.trim();
        let expanded: PathBuf = if raw == "~" || raw.starts_with("~/") {
            let home = home
                .as_ref()
                .ok_or_else(|| bad("Home folder is not available"))?;
            match raw.trim_start_matches('~').trim_start_matches('/') {
                "" => home.clone(),
                rest => home.join(rest),
            }
        } else {
            PathBuf::from(raw)
        };
        if !expanded.is_absolute() || expanded.components().any(|c| c == Component::ParentDir) {
            return Err(bad("Allowed folders must be absolute paths"));
        }
        *f = expanded.to_string_lossy().into_owned();
    }
    Ok(())
}

fn now_ms(rt: &BotsRuntime) -> i64 {
    rt.supervisor.now_ms()
}

fn publish_updated(rt: &BotsRuntime, bot: &Bot) {
    rt.host.publish(crate::host::BotEvent::Updated {
        bot_id: bot.id.clone(),
        status: bot.status,
        status_reason: bot.status_reason.clone(),
    });
}

/// A bot with its pending count and `screenHolder`: the id of the bot driving the screen now
/// (the same for every bot of the list), or null.
fn bot_json(rt: &BotsRuntime, bot: &Bot) -> ApiResult<Value> {
    let pending = rt.store.pending(&bot.id).map_err(store_err)?.len();
    let mut v = serde_json::to_value(bot).map_err(|e| internal("bot_api_encode_failed", e))?;
    v["pending"] = json!(pending);
    v["screenHolder"] = json!(rt.supervisor.screen_holder());
    Ok(v)
}

async fn list_bots(State(rt): State<BotsRuntime>) -> ApiResult<Json<Value>> {
    let bots = rt.store.list_bots().map_err(store_err)?;
    let out = bots
        .iter()
        .map(|b| bot_json(&rt, b))
        .collect::<ApiResult<Vec<_>>>()?;
    Ok(Json(Value::Array(out)))
}

async fn create_bot(
    State(rt): State<BotsRuntime>,
    Coded(Json(new)): Coded<Json<NewBot>>,
) -> ApiResult<(StatusCode, Json<Bot>)> {
    let name = check_name(&new.name)?;
    check_engine(&rt, &new.engine)?;
    let defaults = template_defaults(new.template);
    let mut policy = new.policy.unwrap_or_else(|| BotPolicy {
        allowed_apps: defaults.allowed_apps,
        ..BotPolicy::default()
    });
    normalize_folders(&mut policy)?;
    let limits = new.limits.unwrap_or_default();
    check_limits(&limits)?;
    let id = format!("bot_{}", uuid::Uuid::now_v7().simple());
    let now = now_ms(&rt);
    let mut bot = Bot {
        id: id.clone(),
        name,
        avatar: new.avatar,
        persona: new.persona.unwrap_or(defaults.persona),
        engine: new.engine,
        mode: new.mode.unwrap_or(defaults.mode),
        workspace: BotWorkspace::Session,
        policy,
        limits,
        home_thread_id: String::new(),
        status: BotStatus::Idle,
        status_reason: None,
        created_at: now,
        updated_at: now,
    };
    rt.paths
        .ensure(&id)
        .map_err(|e| internal("bot_folder_create_failed", e))?;
    let memory = rt.paths.memory(&id);
    if !memory.exists() {
        write_private(&memory, b"").map_err(|e| internal("bot_memory_create_failed", e))?;
    }
    bot.home_thread_id = rt
        .host
        .create_home_thread(&bot, &rt.paths.work(&id))
        .map_err(|e| internal("bot_home_thread_failed", e))?;
    if let Err(e) = rt.store.create_bot(&bot) {
        let _ = rt.host.archive_thread(&bot.home_thread_id);
        return Err(store_err(e));
    }
    crate::proactive::apply_template(&rt.store, &id, new.template, now);
    rt.supervisor.notify(&id);
    publish_updated(&rt, &bot);
    tracing::info!(bot_id = %id, "bot_created");
    Ok((StatusCode::CREATED, Json(bot)))
}

async fn get_bot(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Json<Value>> {
    let bot = load_bot(&rt, &id)?;
    let pending = rt.store.pending(&id).map_err(store_err)?;
    let active = rt.supervisor.active_turn(&id).map(|t| {
        json!({
            "inboxId": t.inbox_id,
            "actions": t.actions.load(std::sync::atomic::Ordering::SeqCst),
        })
    });
    Ok(Json(json!({
        "bot": bot,
        "pending": pending,
        "active": active,
        "screenHolder": rt.supervisor.screen_holder(),
    })))
}

/// Serializes the workspace check and the write of `PATCH /api/bots/{id}`.
static WORKSPACE_ASSIGN: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

async fn patch_bot(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Json(patch)): Coded<Json<BotPatch>>,
) -> ApiResult<Json<Bot>> {
    let mut bot = load_bot(&rt, &id)?;
    let mut thread_changed = false;
    if let Some(n) = &patch.name {
        bot.name = check_name(n)?;
    }
    if let Some(a) = patch.avatar {
        bot.avatar = a;
    }
    if let Some(p) = patch.persona {
        bot.persona = p;
    }
    if let Some(e) = patch.engine {
        check_engine(&rt, &e)?;
        thread_changed |= e != bot.engine;
        bot.engine = e;
    }
    if let Some(m) = patch.mode {
        thread_changed |= m != bot.mode;
        bot.mode = m;
    }
    // Held from the check to the write: two bots never take one VM at once (P4).
    let _assign = WORKSPACE_ASSIGN.lock().await;
    if let Some(w) = patch.workspace {
        // One VM is the workspace of one bot at most (P4).
        let bots = rt.store.list_bots().map_err(store_err)?;
        if let Err(e) = crate::vm::check_workspace_assignment(&bots, &id, &w) {
            return Err(refuse(e.http_status(), e.code(), e.message()));
        }
        bot.workspace = w;
    }
    if let Some(mut p) = patch.policy {
        normalize_folders(&mut p)?;
        bot.policy = p;
    }
    if let Some(l) = patch.limits {
        check_limits(&l)?;
        bot.limits = l;
    }
    bot.updated_at = now_ms(&rt);
    rt.store.update_bot(&bot).map_err(store_err)?;
    if thread_changed
        && let Err(e) = rt
            .host
            .set_thread_engine(&bot.home_thread_id, bot.mode, &bot.engine)
    {
        return Err(internal("bot_thread_engine_failed", e));
    }
    publish_updated(&rt, &bot);
    Ok(Json(bot))
}

/// Today's spend of a bot (local day of the Mac). Money is summed in integer micro-dollars and
/// turned into dollars only here. `limitUsd` is the cap as the native engine applies it (whole
/// cents). A provider bot spends nothing on this ledger: 0, with its cap. A day that cannot be
/// read gives `usd: null` and `error`.
async fn get_cost(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Json<Value>> {
    use crate::engine_native::cost::{DayCost, limit_cents, local_day};
    let bot = load_bot(&rt, &id)?;
    let day = local_day(now_ms(&rt));
    let limit_usd = limit_cents(bot.limits.max_cost_usd_per_day) as f64 / 100.0;
    let read = match bot.engine {
        BotEngine::Native { .. } => rt.ledger.get(&bot.id, &day).map_err(|_| ()),
        BotEngine::Provider { .. } => Ok(DayCost::default()),
    };
    Ok(Json(match read {
        Ok(d) => json!({
            "day": day,
            "usd": d.usd(),
            "limitUsd": limit_usd,
            "inputTokens": d.input_tokens,
            "outputTokens": d.output_tokens,
            "requests": d.requests,
        }),
        Err(()) => json!({
            "day": day,
            "usd": null,
            "limitUsd": limit_usd,
            "inputTokens": 0,
            "outputTokens": 0,
            "requests": 0,
            "error": COST_UNREADABLE,
        }),
    }))
}

async fn delete_bot(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<StatusCode> {
    let bot = load_bot(&rt, &id)?;
    // Channels first: no poll pushes a new entry from here on, no reply leaves, and the
    // Telegram token leaves the vault.
    rt.channels.remove_bot(&id).await;
    rt.supervisor.remove_bot(&id);
    let now = now_ms(&rt);
    // A store failure leaves the bot listed: its channels must not stay in the removed state
    // (every channel route would answer `not_found` until the next start).
    if let Err(e) = rt.store.fail_pending(&id, now) {
        rt.channels.restore_bot(&id).await;
        return Err(store_err(e));
    }
    if let Err(e) = rt.host.archive_thread(&bot.home_thread_id) {
        tracing::warn!(bot_id = %id, error = %e, "bot_thread_archive_failed");
    }
    if let Err(e) = rt.store.delete_bot(&id) {
        rt.channels.restore_bot(&id).await;
        return Err(store_err(e));
    }
    rt.ledger.forget_bot(&id);
    rt.screens.remove(&id);
    // Out of every other bot's reachable list and of the room members.
    rt.team.forget_bot(&id).await;
    crate::proactive::forget_bot(&rt.store, &id);
    // Captures and card previews go with the bot (I8). `work/` stays: it is the root of the
    // archived project, and MEMORY.md is the user's.
    match std::fs::remove_dir_all(rt.paths.journal_dir(&id)) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => tracing::warn!(bot_id = %id, error = %e, "bot_journal_remove_failed"),
    }
    rt.host
        .publish(crate::host::BotEvent::Deleted { bot_id: id.clone() });
    tracing::info!(bot_id = %id, "bot_deleted");
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct InboxPost {
    body: String,
    source: Option<InboxSource>,
    source_ref: Option<String>,
    coalesce_key: Option<String>,
}

async fn post_inbox(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Json(p)): Coded<Json<InboxPost>>,
) -> ApiResult<(StatusCode, Json<Value>)> {
    load_bot(&rt, &id)?;
    if p.body.trim().is_empty() {
        return Err(bad("Body is empty"));
    }
    // Only the channel hub writes channel entries: their reply goes to `sourceRef`, which a
    // client must not choose.
    if p.source
        .as_ref()
        .is_some_and(|s| ChannelKind::from_source(s).is_some())
    {
        return Err(bad(CHANNEL_SOURCE_REFUSED));
    }
    let out = push_and_wake(
        &rt.store,
        &rt.supervisor,
        NewInboxEntry {
            bot_id: id.clone(),
            source: p.source.unwrap_or(InboxSource::App),
            source_ref: p.source_ref,
            coalesce_key: p.coalesce_key,
            body: p.body,
            origin: InboxOrigin::Local,
        },
        now_ms(&rt),
    )
    .map_err(store_err)?;
    let kind = match &out {
        PushOutcome::Created(_) => "created",
        PushOutcome::Coalesced(_) => "coalesced",
        PushOutcome::Duplicate(_) => "duplicate",
    };
    Ok((
        StatusCode::ACCEPTED,
        Json(json!({ "entry": out.entry(), "outcome": kind })),
    ))
}

/// The inbox write of `POST /api/bots/{id}/inbox`: the entry is committed to the store, then
/// the supervisor is woken.
fn push_and_wake(
    store: &BotStore,
    supervisor: &BotSupervisor,
    new: NewInboxEntry,
    now: i64,
) -> Result<PushOutcome, BotsError> {
    let bot_id = new.bot_id.clone();
    let out = store.push_inbox(new, now)?;
    supervisor.notify(&bot_id);
    Ok(out)
}

/// Refusal of a `POST /api/bots/{id}/inbox` whose source is a channel.
const CHANNEL_SOURCE_REFUSED: &str = "Telegram and iMessage entries come from their channel only.";

/// Fixed texts of [`enqueue`]: never the body, a sender or a store message.
const ENQUEUE_NO_BOT: &str = "This bot does not exist.";
const ENQUEUE_EMPTY: &str = "Body is empty";
const ENQUEUE_FAILED: &str = "The message could not be saved.";

fn enqueue_with(
    store: &BotStore,
    supervisor: &BotSupervisor,
    bot_id: &str,
    source: InboxSource,
    source_ref: Option<String>,
    body: String,
) -> Result<InboxEntry, String> {
    match store.get_bot(bot_id) {
        Ok(Some(_)) => {}
        Ok(None) => return Err(ENQUEUE_NO_BOT.to_string()),
        Err(e) => {
            tracing::warn!(bot_id, error = %e, "bot_enqueue_failed");
            return Err(ENQUEUE_FAILED.to_string());
        }
    }
    if body.trim().is_empty() {
        return Err(ENQUEUE_EMPTY.to_string());
    }
    let new = NewInboxEntry {
        bot_id: bot_id.to_string(),
        source,
        source_ref,
        coalesce_key: None,
        body,
        origin: InboxOrigin::Local,
    };
    match push_and_wake(store, supervisor, new, supervisor.now_ms()) {
        Ok(out) => Ok(out.entry().clone()),
        Err(e) => {
            tracing::warn!(bot_id, error = %e, "bot_enqueue_failed");
            Err(ENQUEUE_FAILED.to_string())
        }
    }
}

/// Queues an entry for `bot_id` as `POST /api/bots/{id}/inbox` does (stored, then the
/// supervisor woken). For the channels: the error is fixed text.
pub async fn enqueue(
    rt: &BotsRuntime,
    bot_id: &str,
    source: InboxSource,
    source_ref: Option<String>,
    body: String,
) -> Result<InboxEntry, String> {
    enqueue_with(&rt.store, &rt.supervisor, bot_id, source, source_ref, body)
}

/// The channels' [`InboxSink`]: [`enqueue`] on the bot store and supervisor. Holds the
/// supervisor weakly: the supervisor holds the channel hub (its reply hook), which holds this
/// sink.
pub struct RuntimeInboxSink {
    store: Arc<BotStore>,
    supervisor: Weak<BotSupervisor>,
}

impl RuntimeInboxSink {
    pub fn new(rt: &BotsRuntime) -> Self {
        Self::from_parts(rt.store.clone(), &rt.supervisor)
    }

    /// The sink before the [`BotsRuntime`] exists (it holds the channel hub built with it).
    pub fn from_parts(store: Arc<BotStore>, supervisor: &Arc<BotSupervisor>) -> Self {
        Self {
            store,
            supervisor: Arc::downgrade(supervisor),
        }
    }
}

#[async_trait::async_trait]
impl InboxSink for RuntimeInboxSink {
    async fn push(
        &self,
        bot_id: &str,
        source: InboxSource,
        source_ref: String,
        body: String,
    ) -> Result<(), String> {
        let Some(supervisor) = self.supervisor.upgrade() else {
            return Err(ENQUEUE_FAILED.to_string());
        };
        enqueue_with(
            &self.store,
            &supervisor,
            bot_id,
            source,
            Some(source_ref),
            body,
        )
        .map(|_| ())
    }
}

/// Bot id a scheduled task's options aim at (`{"destination":{"kind":"bot","botId":...}}`,
/// KV `schedule.<id>.options`, written by fondation-remote's `schedule_options`).
pub(crate) fn schedule_bot_id(options: &Value) -> Option<&str> {
    let d = options.get("destination")?;
    (d.get("kind")?.as_str()? == "bot")
        .then(|| d.get("botId")?.as_str())
        .flatten()
}

/// `GET /api/bots/{id}/schedules`: the scheduled tasks whose destination is this bot.
async fn get_schedules(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Json<Vec<fondation_protocol::ScheduledTask>>> {
    load_bot(&rt, &id)?;
    let fs = rt.store.fondation();
    let tasks = fs
        .list_scheduled_tasks()
        .map_err(|e| internal("bot_schedules_list_failed", e))?;
    let mut out = Vec::new();
    for t in tasks {
        let options = fs
            .get_kv(&format!("schedule.{}.options", t.id))
            .map_err(|e| internal("bot_schedules_options_failed", e))?;
        if options.as_ref().and_then(schedule_bot_id) == Some(id.as_str()) {
            out.push(t);
        }
    }
    Ok(Json(out))
}

async fn pause_bot(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<StatusCode> {
    load_bot(&rt, &id)?;
    rt.supervisor.pause(&id, PauseReason::User).await;
    Ok(StatusCode::NO_CONTENT)
}

async fn resume_bot(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<StatusCode> {
    load_bot(&rt, &id)?;
    rt.supervisor.resume(&id).await;
    Ok(StatusCode::NO_CONTENT)
}

async fn stop_all(State(rt): State<BotsRuntime>) -> ApiResult<StatusCode> {
    rt.supervisor
        .stop_all()
        .await
        .map_err(|e| internal("bot_stop_all_failed", e))?;
    Ok(StatusCode::NO_CONTENT)
}

async fn resume_all(State(rt): State<BotsRuntime>) -> ApiResult<StatusCode> {
    rt.supervisor
        .resume_all()
        .await
        .map_err(|e| internal("bot_resume_all_failed", e))?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct JournalQuery {
    before: Option<i64>,
    limit: Option<u32>,
    inbox: Option<String>,
}

async fn get_journal(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Query(q)): Coded<Query<JournalQuery>>,
) -> ApiResult<Json<Value>> {
    load_bot(&rt, &id)?;
    let page = rt
        .store
        .journal_page(
            &id,
            q.before,
            q.limit.unwrap_or(DEFAULT_JOURNAL_LIMIT),
            q.inbox.as_deref(),
        )
        .map_err(store_err)?;
    Ok(Json(json!(page)))
}

fn jpeg_response(bytes: Vec<u8>) -> Response {
    (
        [
            (header::CONTENT_TYPE, "image/jpeg"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        bytes,
    )
        .into_response()
}

/// True when `path` is inside `dir` with no `..` component.
fn inside(dir: &Path, path: &Path) -> bool {
    path.starts_with(dir) && !path.components().any(|c| c == Component::ParentDir)
}

async fn get_thumb(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(entry)): Coded<AxPath<String>>,
) -> ApiResult<Response> {
    let e = rt
        .store
        .journal_entry(&entry)
        .map_err(store_err)?
        .ok_or_else(not_found)?;
    let path = PathBuf::from(e.thumb_path.ok_or_else(not_found)?);
    if !valid_bot_id(&e.bot_id) || !inside(&rt.paths.journal_dir(&e.bot_id), &path) {
        return Err(not_found());
    }
    let bytes = tokio::fs::read(&path).await.map_err(|_| not_found())?;
    Ok(jpeg_response(bytes))
}

async fn get_card_preview(
    State(rt): State<BotsRuntime>,
    Coded(AxPath((id, request_id))): Coded<AxPath<(String, String)>>,
) -> ApiResult<Response> {
    check_id(&id)?;
    let safe = !request_id.is_empty()
        && request_id.len() <= 128
        && request_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    if !safe {
        return Err(bad("Invalid request id"));
    }
    let path = rt
        .paths
        .journal_dir(&id)
        .join(format!("card_{request_id}.jpg"));
    let bytes = tokio::fs::read(&path).await.map_err(|_| not_found())?;
    Ok(jpeg_response(bytes))
}

#[derive(Deserialize)]
struct ScreenQuery {
    since: Option<String>,
    #[serde(rename = "waitMs")]
    wait_ms: Option<u64>,
}

async fn get_screen(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Query(q)): Coded<Query<ScreenQuery>>,
    headers: HeaderMap,
) -> ApiResult<Response> {
    load_bot(&rt, &id)?;
    let since = q.since.or_else(|| {
        headers
            .get(header::IF_NONE_MATCH)
            .and_then(|v| v.to_str().ok())
            .map(|s| s.trim_matches('"').to_string())
    });
    let wait = Duration::from_millis(
        q.wait_ms
            .unwrap_or(DEFAULT_SCREEN_WAIT_MS)
            .min(MAX_SCREEN_WAIT_MS),
    );
    Ok(match rt.screens.next(&id, since.as_deref(), wait).await {
        Some((jpeg, tag)) => (
            [
                (header::CONTENT_TYPE, "image/jpeg".to_string()),
                (header::ETAG, format!("\"{tag}\"")),
                (header::CACHE_CONTROL, "no-store".to_string()),
            ],
            jpeg.as_ref().clone(),
        )
            .into_response(),
        None => StatusCode::NOT_MODIFIED.into_response(),
    })
}

/// `ETag` of MEMORY.md: the quoted sha256 hex of its bytes (a missing file reads as empty).
pub(crate) fn memory_etag(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(bytes);
    let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    format!("\"{hex}\"")
}

pub(crate) async fn read_memory(rt: &BotsRuntime, id: &str) -> ApiResult<String> {
    match tokio::fs::read_to_string(rt.paths.memory(id)).await {
        Ok(t) => Ok(t),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(String::new()),
        Err(e) => Err(internal("bot_memory_read_failed", e)),
    }
}

async fn get_memory(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Response> {
    load_bot(&rt, &id)?;
    let text = read_memory(&rt, &id).await?;
    Ok((
        [
            (
                header::CONTENT_TYPE,
                "text/markdown; charset=utf-8".to_string(),
            ),
            (header::ETAG, memory_etag(text.as_bytes())),
        ],
        text,
    )
        .into_response())
}

/// Writes MEMORY.md. With `If-Match` (the `ETag` of a `GET`), the write happens only while the
/// file still has that content: the bot may have written it since (409, nothing written).
/// Without `If-Match` the write is unconditional.
async fn put_memory(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    headers: HeaderMap,
    Coded(body): Coded<Bytes>,
) -> ApiResult<StatusCode> {
    load_bot(&rt, &id)?;
    if body.len() > MEMORY_MAX_BYTES {
        return Err(api_err(
            StatusCode::PAYLOAD_TOO_LARGE,
            "Memory is too large",
        ));
    }
    if std::str::from_utf8(&body).is_err() {
        return Err(bad("Memory must be UTF-8 text"));
    }
    if let Some(expected) = headers.get(header::IF_MATCH) {
        let current = read_memory(&rt, &id).await?;
        let expected = expected.to_str().unwrap_or_default().trim();
        if expected != memory_etag(current.as_bytes()) {
            return Err(api_err(
                StatusCode::CONFLICT,
                "MEMORY.md changed since you opened it",
            ));
        }
    }
    write_bot_file(&rt, &id, rt.paths.memory(&id), body.to_vec()).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// Writes a file of the bot folder (MEMORY.md, USER.md) atomically, private to the user.
pub(crate) async fn write_bot_file(
    rt: &BotsRuntime,
    id: &str,
    path: PathBuf,
    body: Vec<u8>,
) -> ApiResult<()> {
    rt.paths
        .ensure(id)
        .map_err(|e| internal("bot_folder_create_failed", e))?;
    // One temporary file per write: two concurrent PUTs never interleave in one file.
    let tmp = path.with_extension(format!("md.{}.tmp", uuid::Uuid::new_v4().simple()));
    let write = {
        let (tmp, path) = (tmp.clone(), path.clone());
        tokio::task::spawn_blocking(move || {
            write_private(&tmp, &body)?;
            std::fs::rename(&tmp, &path)
        })
    };
    let written = write.await.map_err(std::io::Error::other).and_then(|r| r);
    if let Err(e) = written {
        let _ = std::fs::remove_file(&tmp);
        return Err(internal("bot_memory_write_failed", e));
    }
    Ok(())
}

/// Writes a file only the user can read (0600 on Unix, M15; an owner-only ACL through a
/// temporary file and a rename on Windows), replacing any content.
pub(crate) fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::io::Write;
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        opts.mode(0o600);
        let mut f = opts.open(path)?;
        // `mode` applies to a new file only.
        f.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        f.write_all(bytes)?;
        f.sync_all()
    }
    #[cfg(not(unix))]
    {
        fondation_platform::secret_file::write_private(path, bytes)
    }
}

fn control_request(tool: &str, args: Value) -> HelperRequest {
    HelperRequest {
        id: uuid::Uuid::new_v4().to_string(),
        token: String::new(),
        tool: tool.to_string(),
        args,
        workspace: BotWorkspace::Session,
    }
}

/// Global bot state from the supervisor: the stop switch and the screen holder.
async fn bots_state(State(rt): State<BotsRuntime>) -> Json<Value> {
    Json(json!({
        "stopped": rt.supervisor.is_stopped(),
        "screenHolder": rt.supervisor.screen_holder(),
    }))
}

async fn helper_status(State(rt): State<BotsRuntime>) -> Json<Value> {
    let status = rt
        .helper
        .call(control_request(CONTROL_STATUS, json!({})))
        .await
        .ok()
        .and_then(|r| r.result)
        .and_then(|v| serde_json::from_value::<HelperStatus>(v).ok());
    Json(match status {
        Some(s) => {
            let mut v = json!({
                "running": s.running,
                "accessibility": s.accessibility,
                "screenRecording": s.screen_recording,
                "version": s.version,
            });
            if let Some(im) = s.input_monitoring {
                v["inputMonitoring"] = json!(im);
            }
            v
        }
        None => json!({ "running": false }),
    })
}

/// Permissions screen self test: Finder accessibility tree, then one capture.
async fn helper_test(State(rt): State<BotsRuntime>) -> Json<Value> {
    let ax = rt
        .helper
        .call(control_request(
            "ax_tree",
            json!({ "app": "com.apple.finder" }),
        ))
        .await;
    let (ax_ok, nodes) = match &ax {
        Ok(r) => (true, count_nodes(r.result.as_ref())),
        Err(_) => (false, 0),
    };
    let shot = rt
        .helper
        .call(control_request("screenshot", json!({})))
        .await;
    let (shot_ok, width) = match &shot {
        Ok(r) => (
            r.screenshot_jpeg_b64.is_some(),
            r.result
                .as_ref()
                .and_then(|v| v["width"].as_u64())
                .unwrap_or(0),
        ),
        Err(_) => (false, 0),
    };
    Json(json!({
        "axOk": ax_ok,
        "nodes": nodes,
        "screenshotOk": shot_ok,
        "width": width,
    }))
}

fn count_nodes(result: Option<&Value>) -> u64 {
    match result.map(|v| &v["nodes"]) {
        Some(Value::Array(a)) => a.len() as u64,
        Some(Value::Number(n)) => n.as_u64().unwrap_or(0),
        _ => 0,
    }
}

/// Variable d'environnement qui monte la route de banc (`POST /api/bots/{id}/bench-turn`),
/// lue une fois quand le routeur est construit. Seule la valeur exacte `1` la monte.
pub const BENCH_ENV: &str = "FONDATION_BOTS_BENCH";
/// La route de banc existe dans ce binaire : build debug, ou release avec la feature `bench`.
/// Une build release ordinaire ne la contient pas, quelle que soit la variable.
pub const BENCH_COMPILED: bool = cfg!(any(debug_assertions, feature = "bench"));
#[cfg(any(debug_assertions, feature = "bench"))]
const BENCH_DEFAULT_SECS: u64 = 600;
#[cfg(any(debug_assertions, feature = "bench"))]
const BENCH_MAX_SECS: u64 = 3600;

/// Valeur de `FONDATION_BOTS_BENCH` qui demande la route : exactement `1`.
fn bench_requested(value: Option<&str>) -> bool {
    value == Some("1")
}

/// Banc de latence (`scripts/perf/bench_bots.mjs`) : ouvre pour `secs` secondes (600 par
/// défaut, 3600 au plus) un tour sans moteur et rend de quoi appeler `/mcp/computer` pendant
/// ce tour : le fil maison et son jeton porteur. 409 quand le bot a déjà un tour, est en pause
/// ou sous le stop global.
#[cfg(any(debug_assertions, feature = "bench"))]
async fn bench_turn(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(body): Coded<Bytes>,
) -> ApiResult<Json<Value>> {
    let bot = load_bot(&rt, &id)?;
    let secs = if body.iter().all(u8::is_ascii_whitespace) {
        None
    } else {
        let v: Value = serde_json::from_slice(&body).map_err(|_| bad("Invalid JSON body"))?;
        match v.get("secs") {
            None | Some(Value::Null) => None,
            Some(s) => Some(
                s.as_u64()
                    .ok_or_else(|| bad("secs must be a whole number"))?,
            ),
        }
    };
    let secs = secs.unwrap_or(BENCH_DEFAULT_SECS).clamp(1, BENCH_MAX_SECS);
    let turn = rt
        .supervisor
        .open_bench_turn(&bot, Duration::from_secs(secs))
        .map_err(|m| api_err(StatusCode::CONFLICT, m))?;
    tracing::info!(bot_id = %bot.id, secs, "bot_bench_turn_opened");
    Ok(Json(json!({
        "botId": bot.id,
        "threadId": bot.home_thread_id,
        "inboxId": turn.inbox_id,
        "secs": secs,
        "mcpPath": format!("/mcp/computer/{}", bot.home_thread_id),
        "mcpToken": rt.mcp_tokens.token_for(&bot.home_thread_id),
    })))
}

/// All `/api/bots` routes (`/api/bots/vms` included) plus `POST /mcp/computer/{thread_id}`.
/// La route de banc s'y ajoute seulement si le binaire la contient (`BENCH_COMPILED`) et que le
/// démon tourne avec `FONDATION_BOTS_BENCH=1`.
pub fn bots_router(rt: BotsRuntime) -> Router {
    let bench = bench_requested(std::env::var(BENCH_ENV).ok().as_deref());
    if bench && BENCH_COMPILED {
        tracing::warn!("bots_bench_route_enabled");
    } else if bench {
        tracing::warn!("bots_bench_route_not_compiled");
    }
    // VM workspaces (P4): `/api/bots/vms`, on the supervisor's VM service.
    let vms = rt.supervisor.vms();
    bots_router_with(rt, bench).merge(crate::vm::vm_router(vms))
}

/// `bots_router`, la route de banc montée selon `bench` (sans effet hors `BENCH_COMPILED`).
pub(crate) fn bots_router_with(rt: BotsRuntime, bench: bool) -> Router {
    let routes = Router::new();
    #[cfg(any(debug_assertions, feature = "bench"))]
    let routes = if bench {
        routes.route("/api/bots/{id}/bench-turn", post(bench_turn))
    } else {
        routes
    };
    #[cfg(not(any(debug_assertions, feature = "bench")))]
    let _ = bench;
    routes
        .route("/api/bots", get(list_bots).post(create_bot))
        .route("/api/bots/state", get(bots_state))
        .route("/api/bots/stop-all", post(stop_all))
        .route("/api/bots/resume-all", post(resume_all))
        .route("/api/bots/helper", get(helper_status))
        .route("/api/bots/helper/test", post(helper_test))
        .route("/api/bots/journal/{entry}/thumb", get(get_thumb))
        .route(
            "/api/bots/{id}",
            get(get_bot).patch(patch_bot).delete(delete_bot),
        )
        .route("/api/bots/{id}/inbox", post(post_inbox))
        .route("/api/bots/{id}/schedules", get(get_schedules))
        .route("/api/bots/{id}/cost", get(get_cost))
        .route("/api/bots/{id}/pause", post(pause_bot))
        .route("/api/bots/{id}/resume", post(resume_bot))
        .route("/api/bots/{id}/journal", get(get_journal))
        .route("/api/bots/{id}/screen", get(get_screen))
        .route(
            "/api/bots/{id}/memory",
            get(get_memory)
                .put(put_memory)
                .layer(DefaultBodyLimit::max(MEMORY_MAX_BYTES)),
        )
        .route(
            "/api/bots/{id}/cards/{request_id}/preview",
            get(get_card_preview),
        )
        .merge(channel_routes())
        .merge(crate::proactive::api::routes())
        .merge(mcp_routes())
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::computer::{HelperError, HelperResponse};
    use crate::inbox::{InboxSource, NewInboxEntry};
    use crate::journal::{JournalDecision, JournalEntry, JournalOutcome};
    use crate::model::BotMode;
    use crate::test_support::{FakeHelper, TestRuntime, runtime, test_bot};
    use axum::body::Body;
    use axum::http::Request;
    use serde_json::json;
    use tower::ServiceExt;

    const BOT: &str = "bot_a";
    const THREAD: &str = "thread_a";

    fn rig() -> (tempfile::TempDir, TestRuntime) {
        let dir = tempfile::tempdir().unwrap();
        let t = runtime(dir.path());
        t.rt.store.create_bot(&test_bot(BOT, THREAD)).unwrap();
        t.rt.paths.ensure(BOT).unwrap();
        (dir, t)
    }

    async fn send(t: &TestRuntime, req: Request<Body>) -> (StatusCode, HeaderMap, Vec<u8>) {
        let resp = bots_router(t.rt.clone()).oneshot(req).await.unwrap();
        let (status, headers) = (resp.status(), resp.headers().clone());
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        (status, headers, bytes.to_vec())
    }

    fn as_json(bytes: &[u8]) -> Value {
        serde_json::from_slice(bytes).unwrap_or(Value::Null)
    }

    async fn call(
        t: &TestRuntime,
        method: &str,
        uri: &str,
        body: Option<Value>,
    ) -> (StatusCode, Value) {
        let mut req = Request::builder().method(method).uri(uri);
        let body = match body {
            Some(b) => {
                req = req.header(header::CONTENT_TYPE, "application/json");
                Body::from(b.to_string())
            }
            None => Body::empty(),
        };
        let (s, _, b) = send(t, req.body(body).unwrap()).await;
        (s, as_json(&b))
    }

    fn new_bot_body(template: &str) -> Value {
        json!({
            "name": "Scout",
            "avatar": "S",
            "engine": {"kind": "provider", "providerInstanceId": "claude", "model": "m"},
            "template": template,
        })
    }

    fn native_bot(id: &str, thread: &str) -> Bot {
        let mut b = test_bot(id, thread);
        b.engine = BotEngine::Native {
            vendor: crate::model::NativeVendor::Anthropic,
            model: "claude-opus-5-5".into(),
            secret_id: "BOT_ANTHROPIC_API_KEY".into(),
        };
        b
    }

    #[tokio::test]
    async fn cost_route_reports_today() {
        use crate::engine_native::cost::{Usage, local_day};
        let (_d, t) = rig();
        t.rt.store
            .create_bot(&native_bot("bot_n", "thread_n"))
            .unwrap();
        let today = local_day(t.rt.supervisor.now_ms());
        let usage = Usage {
            input: 1200,
            output: 300,
            ..Default::default()
        }
        .billed(crate::model::NativeVendor::Anthropic);
        t.rt.ledger.add("bot_n", &today, &usage, 0.5, 1).unwrap();
        // Another day is not today's spend.
        t.rt.ledger
            .add("bot_n", "2000-01-01", &usage, 3.0, 1)
            .unwrap();
        let (s, v) = call(&t, "GET", "/api/bots/bot_n/cost", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(
            v,
            json!({
                "day": today,
                "usd": 0.5,
                "limitUsd": 5.0,
                "inputTokens": 1200,
                "outputTokens": 300,
                "requests": 1,
            })
        );
        // A provider bot spends nothing on this ledger; its cap is still shown.
        let (s, v) = call(&t, "GET", &format!("/api/bots/{BOT}/cost"), None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(
            (v["usd"].as_f64(), v["limitUsd"].as_f64()),
            (Some(0.0), Some(5.0))
        );
        assert_eq!(v["requests"], 0);
        let (s, _) = call(&t, "GET", "/api/bots/bot_zz/cost", None).await;
        assert_eq!(s, StatusCode::NOT_FOUND);
        let (s, _) = call(&t, "GET", "/api/bots/..%2Fx/cost", None).await;
        assert_eq!(s, StatusCode::BAD_REQUEST);
    }

    /// T13 m-h: deleting a bot purges its cost rows (every day), never another bot's.
    #[tokio::test]
    async fn delete_purges_the_bot_cost_rows() {
        use crate::engine_native::cost::{Usage, cost_key};
        let (_d, t) = rig();
        for id in ["bot_n", "bot_n_2"] {
            t.rt.store
                .create_bot(&native_bot(id, &format!("thread_{id}")))
                .unwrap();
        }
        let usage = Usage::default().billed(crate::model::NativeVendor::Anthropic);
        for day in ["2026-12-14", "2026-12-15"] {
            t.rt.ledger.add("bot_n", day, &usage, 0.5, 1).unwrap();
        }
        t.rt.ledger
            .add("bot_n_2", "2026-12-15", &usage, 0.5, 1)
            .unwrap();
        let (s, _) = call(&t, "DELETE", "/api/bots/bot_n", None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
        let fs = t.rt.store.fondation();
        assert!(fs.list_kv_prefix("bots.cost.bot_n.").unwrap().is_empty());
        assert_eq!(t.rt.ledger.get("bot_n", "2026-12-15").unwrap().micro_usd, 0);
        assert!(
            fs.get_kv(&cost_key("bot_n_2", "2026-12-15"))
                .unwrap()
                .is_some()
        );
    }

    #[tokio::test]
    async fn cost_route_says_when_today_cannot_be_read() {
        use crate::engine_native::cost::{cost_key, local_day};
        let (_d, t) = rig();
        t.rt.store
            .create_bot(&native_bot("bot_n", "thread_n"))
            .unwrap();
        let today = local_day(t.rt.supervisor.now_ms());
        t.rt.store
            .fondation()
            .put_kv(&cost_key("bot_n", &today), &json!({"broken": true}), 1)
            .unwrap();
        let (s, v) = call(&t, "GET", "/api/bots/bot_n/cost", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["error"], COST_UNREADABLE);
        assert_eq!(v["usd"], json!(null));
        assert_eq!(v["limitUsd"], 5.0);
    }

    #[tokio::test]
    async fn create_from_template_creates_home_thread_and_folder() {
        let (_d, t) = rig();
        let (s, v) = call(&t, "POST", "/api/bots", Some(new_bot_body("assistant"))).await;
        assert_eq!(s, StatusCode::CREATED);
        let id = v["id"].as_str().unwrap().to_string();
        assert!(valid_bot_id(&id));
        assert_eq!(v["mode"], "auto");
        assert_eq!(v["status"], "idle");
        assert_eq!(v["policy"]["allowedApps"][0], "com.apple.Safari");
        assert!(v["persona"].as_str().unwrap().contains("assistant"));
        let created = t.host.created.lock().clone();
        assert_eq!(created.len(), 1);
        assert_eq!(created[0].0, id);
        assert_eq!(created[0].1, t.rt.paths.work(&id));
        assert!(t.rt.paths.work(&id).is_dir());
        assert_eq!(std::fs::read_to_string(t.rt.paths.memory(&id)).unwrap(), "");
        let stored = t.rt.store.get_bot(&id).unwrap().unwrap();
        assert_eq!(stored.home_thread_id, v["homeThreadId"].as_str().unwrap());
        assert_eq!(stored.mode, BotMode::Auto);
    }

    #[tokio::test]
    async fn create_keeps_body_values_over_template() {
        let (_d, t) = rig();
        let mut body = new_bot_body("assistant");
        body["mode"] = json!("full_access");
        body["persona"] = json!("mine");
        body["policy"] = json!({"allowedApps": ["x.y"]});
        let (s, v) = call(&t, "POST", "/api/bots", Some(body)).await;
        assert_eq!(s, StatusCode::CREATED);
        assert_eq!(v["mode"], "full_access");
        assert_eq!(v["persona"], "mine");
        assert_eq!(v["policy"]["allowedApps"], json!(["x.y"]));
    }

    #[tokio::test]
    async fn create_rejects_empty_name() {
        let (_d, t) = rig();
        for name in ["", "   ", &"x".repeat(65)] {
            let mut body = new_bot_body("empty");
            body["name"] = json!(name);
            let (s, _) = call(&t, "POST", "/api/bots", Some(body)).await;
            assert_eq!(s, StatusCode::BAD_REQUEST, "name {name:?}");
        }
        let mut ok = new_bot_body("empty");
        ok["name"] = json!("x".repeat(64));
        assert_eq!(
            call(&t, "POST", "/api/bots", Some(ok)).await.0,
            StatusCode::CREATED
        );
        assert!(t.host.created.lock().len() == 1);
    }

    #[tokio::test]
    async fn create_rejects_native_engine_in_p1() {
        let (_d, t) = rig();
        let mut body = new_bot_body("empty");
        body["engine"] =
            json!({"kind": "native", "vendor": "anthropic", "model": "m", "secretId": "s"});
        let (s, v) = call(&t, "POST", "/api/bots", Some(body)).await;
        assert_eq!(s, StatusCode::BAD_REQUEST);
        assert_eq!(v["error"], "Engine not available yet");
        assert_eq!(v["code"], codes::ENGINE_UNAVAILABLE);
        assert!(t.host.created.lock().is_empty());
    }

    /// Review T13: one shared check (`check_native_engine`) refuses, with its code, another
    /// vendor's fixed key name, a model of another vendor and an unpriced model, on create and
    /// on patch. A custom `BOT_` name stays allowed.
    #[tokio::test]
    async fn native_engine_refusals_carry_their_code() {
        let (_d, mut t) = rig();
        t.rt.engines
            .insert("native", crate::test_support::FakeEngine::new());
        let cases = [
            (
                "xai",
                "grok-4.7",
                "BOT_ANTHROPIC_API_KEY",
                codes::INVALID_SECRET_ID,
            ),
            (
                "openai",
                "gpt-6.2-sol",
                "BOT_XAI_API_KEY",
                codes::INVALID_SECRET_ID,
            ),
            (
                "anthropic",
                "claude-opus-5-5",
                "BOT_OPENAI_API_KEY",
                codes::INVALID_SECRET_ID,
            ),
            (
                "xai",
                "claude-opus-5-5",
                "BOT_XAI_API_KEY",
                codes::MODEL_VENDOR_MISMATCH,
            ),
            (
                "anthropic",
                "my-model-9",
                "BOT_ANTHROPIC_API_KEY",
                codes::UNPRICED_MODEL,
            ),
        ];
        for (vendor, model, secret, code) in cases {
            let engine =
                json!({"kind": "native", "vendor": vendor, "model": model, "secretId": secret});
            let mut body = new_bot_body("empty");
            body["engine"] = engine.clone();
            let (s, v) = call(&t, "POST", "/api/bots", Some(body)).await;
            assert_eq!(
                (s, v["code"].as_str()),
                (StatusCode::BAD_REQUEST, Some(code)),
                "{v}"
            );
            assert!(!v["error"].as_str().unwrap().contains(model), "{v}");
            let (s, v) = call(
                &t,
                "PATCH",
                &format!("/api/bots/{BOT}"),
                Some(json!({ "engine": engine })),
            )
            .await;
            assert_eq!(
                (s, v["code"].as_str()),
                (StatusCode::BAD_REQUEST, Some(code)),
                "{v}"
            );
        }
        assert!(t.host.created.lock().is_empty());
        let mut body = new_bot_body("empty");
        body["engine"] = json!({"kind": "native", "vendor": "xai", "model": "grok-4.7",
                                "secretId": "BOT_MY_XAI_KEY"});
        let (s, v) = call(&t, "POST", "/api/bots", Some(body)).await;
        assert_eq!(s, StatusCode::CREATED, "{v}");
        // Codes of the generic refusals.
        let (s, v) = call(&t, "GET", "/api/bots/bot_zz", None).await;
        assert_eq!(
            (s, v["code"].as_str()),
            (StatusCode::NOT_FOUND, Some(codes::NOT_FOUND))
        );
        let (s, v) = call(&t, "GET", "/api/bots/..%2Fx", None).await;
        assert_eq!(
            (s, v["code"].as_str()),
            (StatusCode::BAD_REQUEST, Some(codes::INVALID_BOT_ID))
        );
        let mut body = new_bot_body("empty");
        body["name"] = json!("");
        let (s, v) = call(&t, "POST", "/api/bots", Some(body)).await;
        assert_eq!(
            (s, v["code"].as_str()),
            (StatusCode::BAD_REQUEST, Some(codes::BAD_REQUEST))
        );
    }

    #[tokio::test]
    async fn native_secret_id_is_checked_on_create_and_patch() {
        let (_d, mut t) = rig();
        t.rt.engines
            .insert("native", crate::test_support::FakeEngine::new());
        const PASTED: &str = "sk-ant-pasted-key-0099";
        for bad_id in ["", "  ", "s", "GITHUB_TOKEN", "BOT_", "bot_lower", PASTED] {
            let mut body = new_bot_body("empty");
            body["engine"] = json!({"kind": "native", "vendor": "anthropic",
                                    "model": "claude-opus-5-5", "secretId": bad_id});
            let (s, v) = call(&t, "POST", "/api/bots", Some(body)).await;
            assert_eq!(s, StatusCode::BAD_REQUEST, "{bad_id:?}");
            let shown = v.to_string();
            assert!(shown.contains("BOT_ANTHROPIC_API_KEY"), "{shown}");
            assert!(!shown.contains(PASTED), "{shown}");
        }
        assert!(t.host.created.lock().is_empty());
        for good in ["BOT_ANTHROPIC_API_KEY", "BOT_WORK_2"] {
            let mut body = new_bot_body("empty");
            body["engine"] = json!({"kind": "native", "vendor": "anthropic",
                                    "model": "claude-opus-5-5", "secretId": good});
            let (s, v) = call(&t, "POST", "/api/bots", Some(body)).await;
            assert_eq!(s, StatusCode::CREATED, "{good}: {v}");
        }
        let (s, v) = call(
            &t,
            "PATCH",
            &format!("/api/bots/{BOT}"),
            Some(
                json!({"engine": {"kind":"native","vendor":"xai","model":"grok-4.7",
                                    "secretId": PASTED}}),
            ),
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST);
        assert!(!v.to_string().contains(PASTED), "{v}");
        assert!(v.to_string().contains("BOT_XAI_API_KEY"), "{v}");
        let (s, v) = call(
            &t,
            "PATCH",
            &format!("/api/bots/{BOT}"),
            Some(
                json!({"engine": {"kind":"native","vendor":"xai","model":"grok-4.7",
                                    "secretId": "BOT_XAI_API_KEY"}}),
            ),
        )
        .await;
        assert_eq!(s, StatusCode::OK, "{v}");
    }

    // Unix only: /tmp/x is not an absolute path on Windows.
    #[cfg(unix)]
    #[tokio::test]
    async fn create_normalizes_and_validates_allowed_folders() {
        let (_d, t) = rig();
        let mut body = new_bot_body("empty");
        body["policy"] = json!({"allowedFolders": ["~/Docs", "/tmp/x", "~"]});
        let (s, v) = call(&t, "POST", "/api/bots", Some(body)).await;
        assert_eq!(s, StatusCode::CREATED);
        let home = dirs::home_dir().unwrap();
        assert_eq!(
            v["policy"]["allowedFolders"],
            json!([
                home.join("Docs").to_string_lossy(),
                "/tmp/x",
                home.to_string_lossy()
            ])
        );
        let mut bad = new_bot_body("empty");
        bad["policy"] = json!({"allowedFolders": ["relative/dir"]});
        assert_eq!(
            call(&t, "POST", "/api/bots", Some(bad)).await.0,
            StatusCode::BAD_REQUEST
        );
        let (s, _) = call(
            &t,
            "PATCH",
            &format!("/api/bots/{BOT}"),
            Some(json!({"policy": {"allowedFolders": ["../up"]}})),
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST);
        let (s, v) = call(
            &t,
            "PATCH",
            &format!("/api/bots/{BOT}"),
            Some(json!({"policy": {"allowedFolders": ["~/Work"]}})),
        )
        .await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(
            v["policy"]["allowedFolders"][0],
            home.join("Work").to_string_lossy().as_ref()
        );
    }

    #[test]
    fn duplicate_bot_id_maps_to_409() {
        let dir = tempfile::tempdir().unwrap();
        let t = runtime(dir.path());
        t.rt.store.create_bot(&test_bot(BOT, THREAD)).unwrap();
        let err =
            t.rt.store
                .create_bot(&test_bot(BOT, "thread_b"))
                .unwrap_err();
        assert_eq!(store_err(err).0, StatusCode::CONFLICT);
        assert_eq!(
            store_err(BotsError::NotFound("x".into())).0,
            StatusCode::NOT_FOUND
        );
    }

    #[tokio::test]
    async fn list_and_detail_report_pending_and_active() {
        let (_d, t) = rig();
        t.rt.store
            .push_inbox(
                NewInboxEntry {
                    bot_id: BOT.into(),
                    source: InboxSource::App,
                    source_ref: None,
                    coalesce_key: None,
                    body: "hello".into(),
                    origin: InboxOrigin::Local,
                },
                5,
            )
            .unwrap();
        let (s, v) = call(&t, "GET", "/api/bots", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v[0]["id"], BOT);
        assert_eq!(v[0]["pending"], 1);
        let (s, v) = call(&t, "GET", &format!("/api/bots/{BOT}"), None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["bot"]["id"], BOT);
        assert_eq!(v["pending"][0]["body"], "hello");
        assert!(v["active"].is_null());
        assert_eq!(
            call(&t, "GET", "/api/bots/bot_missing", None).await.0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            call(&t, "GET", "/api/bots/not-a-bot", None).await.0,
            StatusCode::BAD_REQUEST
        );
    }

    #[tokio::test]
    async fn patch_mode_updates_thread_runtime_mode() {
        let (_d, t) = rig();
        let (s, v) = call(
            &t,
            "PATCH",
            &format!("/api/bots/{BOT}"),
            Some(json!({"mode": "auto", "name": "Renamed"})),
        )
        .await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["mode"], "auto");
        assert_eq!(v["name"], "Renamed");
        let updates = t.host.engine_updates.lock().clone();
        assert_eq!(updates.len(), 1);
        assert_eq!(
            (updates[0].0.as_str(), updates[0].1),
            (THREAD, BotMode::Auto)
        );
        // A name-only patch leaves the thread alone.
        call(
            &t,
            "PATCH",
            &format!("/api/bots/{BOT}"),
            Some(json!({"name": "Again"})),
        )
        .await;
        assert_eq!(t.host.engine_updates.lock().len(), 1);
        // A native engine is refused.
        let (s, _) = call(
            &t,
            "PATCH",
            &format!("/api/bots/{BOT}"),
            Some(json!({"engine": {"kind":"native","vendor":"xai","model":"m","secretId":"s"}})),
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST);
        let (s, _) = call(
            &t,
            "PATCH",
            "/api/bots/bot_missing",
            Some(json!({"name": "x"})),
        )
        .await;
        assert_eq!(s, StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn inbox_post_queues_and_wakes_supervisor() {
        let (_d, t) = rig();
        let uri = format!("/api/bots/{BOT}/inbox");
        let (s, v) = call(
            &t,
            "POST",
            &uri,
            Some(json!({"body": "do it", "coalesceKey": "k"})),
        )
        .await;
        assert_eq!(s, StatusCode::ACCEPTED);
        assert_eq!(v["outcome"], "created");
        assert_eq!(v["entry"]["source"], "app");
        assert_eq!(v["entry"]["state"], "pending");
        let (_, v2) = call(
            &t,
            "POST",
            &uri,
            Some(json!({"body": "newer", "coalesceKey": "k"})),
        )
        .await;
        assert_eq!(v2["outcome"], "coalesced");
        assert_eq!(v2["entry"]["id"], v["entry"]["id"]);
        let (_, v3) = call(
            &t,
            "POST",
            &uri,
            Some(json!({"body": "r", "sourceRef": "ref1"})),
        )
        .await;
        assert_eq!(v3["outcome"], "created");
        let (_, v4) = call(
            &t,
            "POST",
            &uri,
            Some(json!({"body": "r", "sourceRef": "ref1"})),
        )
        .await;
        assert_eq!(v4["outcome"], "duplicate");
        assert_eq!(t.rt.store.pending(BOT).unwrap().len(), 2);
        assert_eq!(
            call(&t, "POST", &uri, Some(json!({"body": "  "}))).await.0,
            StatusCode::BAD_REQUEST
        );
        assert_eq!(
            call(
                &t,
                "POST",
                "/api/bots/bot_none/inbox",
                Some(json!({"body": "x"}))
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
    }

    #[tokio::test]
    async fn enqueue_and_the_runtime_sink_store_then_wake() {
        let (_d, t) = rig();
        let e = enqueue(
            &t.rt,
            BOT,
            InboxSource::Telegram,
            Some("7".into()),
            "hello".into(),
        )
        .await
        .unwrap();
        assert_eq!(e.source, InboxSource::Telegram);
        assert_eq!(e.source_ref.as_deref(), Some("7"));
        assert_eq!(e.origin, InboxOrigin::Local);
        assert_eq!(t.rt.store.get_inbox(&e.id).unwrap().unwrap().body, "hello");
        assert_eq!(
            enqueue(&t.rt, "bot_none", InboxSource::Telegram, None, "x".into())
                .await
                .unwrap_err(),
            ENQUEUE_NO_BOT
        );
        assert_eq!(
            enqueue(&t.rt, BOT, InboxSource::Telegram, None, " ".into())
                .await
                .unwrap_err(),
            ENQUEUE_EMPTY
        );
        let sink = RuntimeInboxSink::new(&t.rt);
        sink.push(
            BOT,
            InboxSource::Imessage,
            "+33612345678".into(),
            "hi".into(),
        )
        .await
        .unwrap();
        let pending = t.rt.store.pending(BOT).unwrap();
        assert_eq!(pending.len(), 2);
        assert_eq!(pending[1].source, InboxSource::Imessage);
        assert_eq!(pending[1].source_ref.as_deref(), Some("+33612345678"));
        // Started, the supervisor runs the queued entries.
        t.rt.supervisor.start();
        t.rt.supervisor.notify(BOT);
        for _ in 0..500 {
            if t.rt.store.pending(BOT).unwrap().is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(t.rt.store.pending(BOT).unwrap().is_empty());
    }

    #[tokio::test]
    async fn list_and_detail_show_the_screen_holder() {
        let (_d, t) = rig();
        let (_, v) = call(&t, "GET", "/api/bots", None).await;
        assert!(v[0]["screenHolder"].is_null(), "{v}");
        let gate = std::sync::Arc::new(tokio::sync::Notify::new());
        t.engine
            .script(vec![crate::test_support::FakeStep::Gate(gate.clone())]);
        t.rt.supervisor.start();
        let uri = format!("/api/bots/{BOT}/inbox");
        call(&t, "POST", &uri, Some(json!({"body": "go"}))).await;
        let mut turn = None;
        for _ in 0..250 {
            turn = t.rt.supervisor.active_turn(BOT);
            if turn.is_some() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        t.rt.supervisor.take_screen(&turn.expect("turn")).unwrap();
        let (_, v) = call(&t, "GET", "/api/bots", None).await;
        assert_eq!(v[0]["screenHolder"], BOT, "{v}");
        let (_, v) = call(&t, "GET", &format!("/api/bots/{BOT}"), None).await;
        assert_eq!(v["screenHolder"], BOT, "{v}");
        gate.notify_one();
    }

    /// The authority on the global stop and the screen, for clients: the supervisor, not the
    /// `bots.stopped` storage key.
    #[tokio::test]
    async fn state_reports_the_stop_switch_and_the_screen_holder() {
        let (_d, t) = rig();
        let (s, v) = call(&t, "GET", "/api/bots/state", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v, json!({"stopped": false, "screenHolder": null}));
        call(&t, "POST", "/api/bots/stop-all", None).await;
        let (_, v) = call(&t, "GET", "/api/bots/state", None).await;
        assert_eq!(v["stopped"], true, "{v}");
        call(&t, "POST", "/api/bots/resume-all", None).await;
        let gate = std::sync::Arc::new(tokio::sync::Notify::new());
        t.engine
            .script(vec![crate::test_support::FakeStep::Gate(gate.clone())]);
        t.rt.supervisor.start();
        let uri = format!("/api/bots/{BOT}/inbox");
        call(&t, "POST", &uri, Some(json!({"body": "go"}))).await;
        let mut turn = None;
        for _ in 0..250 {
            turn = t.rt.supervisor.active_turn(BOT);
            if turn.is_some() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        t.rt.supervisor.take_screen(&turn.expect("turn")).unwrap();
        let (_, v) = call(&t, "GET", "/api/bots/state", None).await;
        assert_eq!(v, json!({"stopped": false, "screenHolder": BOT}));
        // The list keeps its array shape.
        let (_, v) = call(&t, "GET", "/api/bots", None).await;
        assert!(v.is_array(), "{v}");
        gate.notify_one();
    }

    #[tokio::test]
    async fn inbox_post_starts_a_turn() {
        let (_d, t) = rig();
        t.rt.supervisor.start();
        let uri = format!("/api/bots/{BOT}/inbox");
        call(&t, "POST", &uri, Some(json!({"body": "go"}))).await;
        for _ in 0..100 {
            if !t.engine.bodies().is_empty() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(t.engine.bodies(), ["go".to_string()]);
    }

    #[tokio::test]
    async fn delete_archives_thread_cancels_turn_and_fails_pending() {
        let (_d, t) = rig();
        t.rt.screens.set(BOT, vec![1]);
        t.rt.store
            .push_inbox(
                NewInboxEntry {
                    bot_id: BOT.into(),
                    source: InboxSource::App,
                    source_ref: None,
                    coalesce_key: None,
                    body: "x".into(),
                    origin: InboxOrigin::Local,
                },
                5,
            )
            .unwrap();
        let (s, _) = call(&t, "DELETE", &format!("/api/bots/{BOT}"), None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
        assert!(t.rt.store.get_bot(BOT).unwrap().is_none());
        assert_eq!(t.host.archived.lock().as_slice(), [THREAD.to_string()]);
        assert!(t.rt.screens.latest(BOT).is_none());
        assert!(t.rt.paths.bot_dir(BOT).is_dir(), "the folder stays");
        // Other clients drop the bot on this live event.
        assert!(
            t.host.events.lock().iter().any(|e| matches!(
                e,
                crate::host::BotEvent::Deleted { bot_id } if bot_id == BOT
            )),
            "bot.deleted published"
        );
        assert_eq!(
            call(&t, "DELETE", &format!("/api/bots/{BOT}"), None)
                .await
                .0,
            StatusCode::NOT_FOUND
        );
    }

    /// I8: deleting a bot removes its captures (`journal/`), keeps `work/` (the archived
    /// project's root) and MEMORY.md.
    #[tokio::test]
    async fn delete_removes_the_journal_folder_and_keeps_work() {
        let (_d, t) = rig();
        let journal = t.rt.paths.journal_dir(BOT);
        std::fs::write(journal.join("card_botreq_1.jpg"), b"x").unwrap();
        std::fs::write(journal.join("jrn_1.jpg"), b"x").unwrap();
        let kept = t.rt.paths.work(BOT).join("notes.txt");
        std::fs::write(&kept, b"x").unwrap();
        std::fs::write(t.rt.paths.memory(BOT), b"m").unwrap();
        let (s, _) = call(&t, "DELETE", &format!("/api/bots/{BOT}"), None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
        assert!(!journal.exists());
        assert!(kept.exists());
        assert!(t.rt.paths.memory(BOT).exists());
    }

    /// The daily cost cap is checked here too: a huge value would saturate to no cap at all.
    #[tokio::test]
    async fn cost_cap_must_be_between_0_and_1000_dollars() {
        let (_d, t) = rig();
        let uri = format!("/api/bots/{BOT}");
        let limits = |usd: Value| json!({"limits": {"maxTurnSecs": 1800, "maxActionsPerTurn": 300, "maxCostUsdPerDay": usd}});
        for usd in [json!(1e300), json!(-1.0), json!(1000.01)] {
            let (s, v) = call(&t, "PATCH", &uri, Some(limits(usd.clone()))).await;
            assert_eq!(s, StatusCode::BAD_REQUEST, "{usd} {v}");
            assert_eq!(v["code"], "bad_request", "{v}");
            assert_eq!(
                t.rt.store.get_bot(BOT).unwrap().unwrap().limits,
                BotLimits::default()
            );
            let mut body = new_bot_body("assistant");
            body["limits"] = limits(usd.clone())["limits"].clone();
            let (s, _) = call(&t, "POST", "/api/bots", Some(body)).await;
            assert_eq!(s, StatusCode::BAD_REQUEST, "{usd}");
        }
        for usd in [0.0, 0.01, 1000.0] {
            let (s, v) = call(&t, "PATCH", &uri, Some(limits(json!(usd)))).await;
            assert_eq!(s, StatusCode::OK, "{usd} {v}");
        }
    }

    /// P4: a bot may work in a VM, but one VM is the workspace of one bot at most.
    #[tokio::test]
    async fn patch_workspace_to_used_vm_is_refused() {
        let (_d, t) = rig();
        let mut b = test_bot("bot_b", "thread_b");
        b.workspace = BotWorkspace::Vm {
            vm_id: "vm_1".into(),
        };
        t.rt.store.create_bot(&b).unwrap();
        let uri = format!("/api/bots/{BOT}");
        let vm1 = json!({"workspace": {"kind": "vm", "vmId": "vm_1"}});
        let (s, v) = call(&t, "PATCH", &uri, Some(vm1)).await;
        assert_eq!(s, StatusCode::CONFLICT, "{v}");
        assert_eq!(v["code"], "vm_in_use");
        assert_eq!(
            t.rt.store.get_bot(BOT).unwrap().unwrap().workspace,
            BotWorkspace::Session
        );
        // The bot that owns the VM may keep it; another VM is free.
        let (s, _) = call(
            &t,
            "PATCH",
            "/api/bots/bot_b",
            Some(json!({"workspace": {"kind": "vm", "vmId": "vm_1"}})),
        )
        .await;
        assert_eq!(s, StatusCode::OK);
        let vm2 = json!({"workspace": {"kind": "vm", "vmId": "vm_2"}});
        let (s, v) = call(&t, "PATCH", &uri, Some(vm2)).await;
        assert_eq!(s, StatusCode::OK, "{v}");
        assert_eq!(v["workspace"], json!({"kind": "vm", "vmId": "vm_2"}));
        let bad = json!({"workspace": {"kind": "vm", "vmId": "../x"}});
        let (s, v) = call(&t, "PATCH", &uri, Some(bad)).await;
        assert_eq!(
            (s, v["code"].as_str()),
            (StatusCode::BAD_REQUEST, Some("bad_request"))
        );
        let session = json!({"workspace": {"kind": "session"}});
        assert_eq!(
            call(&t, "PATCH", &uri, Some(session)).await.0,
            StatusCode::OK
        );
    }

    /// M15 and Task 12: MEMORY.md is private, and concurrent writes each use their own
    /// temporary file, so the result is one of the bodies whole and no temporary file stays.
    #[tokio::test]
    async fn memory_writes_are_private_and_never_interleave() {
        let (_d, t) = rig();
        let uri = format!("/api/bots/{BOT}/memory");
        let bodies: Vec<String> = (0..8).map(|i| format!("{i}").repeat(64 * 1024)).collect();
        let puts = bodies.iter().map(|b| {
            let req = Request::builder()
                .method("PUT")
                .uri(&uri)
                .body(Body::from(b.clone()))
                .unwrap();
            send(&t, req)
        });
        for (s, _, _) in futures_util::future::join_all(puts).await {
            assert_eq!(s, StatusCode::NO_CONTENT);
        }
        let text = std::fs::read_to_string(t.rt.paths.memory(BOT)).unwrap();
        assert!(bodies.contains(&text), "one whole body");
        let left: Vec<_> = std::fs::read_dir(t.rt.paths.bot_dir(BOT))
            .unwrap()
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
            .collect();
        assert!(left.is_empty(), "{left:?}");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(t.rt.paths.memory(BOT))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
    }

    #[tokio::test]
    async fn pause_resume_and_global_stop_routes() {
        let (_d, t) = rig();
        for p in ["pause", "resume"] {
            let (s, _) = call(&t, "POST", &format!("/api/bots/{BOT}/{p}"), None).await;
            assert_eq!(s, StatusCode::NO_CONTENT, "{p}");
        }
        assert_eq!(
            call(&t, "POST", "/api/bots/bot_none/pause", None).await.0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            call(&t, "POST", "/api/bots/bad/resume", None).await.0,
            StatusCode::BAD_REQUEST
        );
    }

    #[tokio::test]
    async fn stop_all_and_resume_all_routes() {
        let (_d, t) = rig();
        let (s, _) = call(&t, "POST", "/api/bots/stop-all", None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
        assert!(t.rt.store.stopped());
        assert!(t.rt.supervisor.is_stopped());
        let (s, _) = call(&t, "POST", "/api/bots/resume-all", None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
        assert!(!t.rt.store.stopped());
    }

    /// P4: a global stop fails every pending `bot` entry (no chain resumes after Resume);
    /// entries from the user stay queued.
    #[tokio::test]
    async fn stop_all_fails_pending_bot_entries() {
        let (_d, t) = rig();
        let push = |source: InboxSource, source_ref: Option<&str>| {
            t.rt.store
                .push_inbox(
                    NewInboxEntry {
                        bot_id: BOT.into(),
                        source,
                        source_ref: source_ref.map(str::to_string),
                        coalesce_key: None,
                        body: "x".into(),
                        origin: crate::inbox::InboxOrigin::Local,
                    },
                    1,
                )
                .unwrap()
                .entry()
                .clone()
        };
        let from_bot = push(InboxSource::Bot, Some("bot_other"));
        let from_app = push(InboxSource::App, None);
        let (s, _) = call(&t, "POST", "/api/bots/stop-all", None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
        let pending = t.rt.store.pending(BOT).unwrap();
        assert!(pending.iter().all(|e| e.source != InboxSource::Bot));
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].id, from_app.id);
        assert_eq!(
            t.rt.store.get_inbox(&from_bot.id).unwrap().unwrap().state,
            crate::inbox::InboxState::Failed
        );
    }

    fn entry(id: &str, at: i64, inbox: &str, thumb: Option<String>) -> JournalEntry {
        JournalEntry {
            id: id.into(),
            bot_id: BOT.into(),
            inbox_id: inbox.into(),
            tool: "click".into(),
            target: json!({}),
            decision: JournalDecision::Auto,
            outcome: JournalOutcome::Ok,
            duration_ms: 3,
            thumb_path: thumb,
            created_at: at,
        }
    }

    #[tokio::test]
    async fn journal_pages_with_before_and_limit() {
        let (_d, t) = rig();
        for (i, inbox) in [(1, "inb_1"), (2, "inb_1"), (3, "inb_2"), (4, "inb_2")] {
            t.rt.store
                .append_journal(&entry(&format!("j{i}"), i * 10, inbox, None))
                .unwrap();
        }
        let base = format!("/api/bots/{BOT}/journal");
        let (s, v) = call(&t, "GET", &format!("{base}?limit=2"), None).await;
        assert_eq!(s, StatusCode::OK);
        let ids: Vec<_> = v
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["id"].clone())
            .collect();
        assert_eq!(ids, [json!("j4"), json!("j3")]);
        let (_, v) = call(&t, "GET", &format!("{base}?limit=2&before=30"), None).await;
        let ids: Vec<_> = v
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["id"].clone())
            .collect();
        assert_eq!(ids, [json!("j2"), json!("j1")]);
        let (_, v) = call(&t, "GET", &format!("{base}?inbox=inb_2"), None).await;
        assert_eq!(v.as_array().unwrap().len(), 2);
        let (_, v) = call(&t, "GET", &base, None).await;
        assert_eq!(v.as_array().unwrap().len(), 4);
        assert_eq!(
            call(&t, "GET", "/api/bots/bot_none/journal", None).await.0,
            StatusCode::NOT_FOUND
        );
    }

    #[tokio::test]
    async fn thumb_serves_jpeg_and_404_after_purge() {
        let (_d, t) = rig();
        let path = t.rt.paths.journal_dir(BOT).join("t1.jpg");
        std::fs::write(&path, b"jpegbytes").unwrap();
        t.rt.store
            .append_journal(&entry(
                "j1",
                10,
                "inb_1",
                Some(path.to_string_lossy().into()),
            ))
            .unwrap();
        let req = Request::get("/api/bots/journal/j1/thumb")
            .body(Body::empty())
            .unwrap();
        let (s, h, b) = send(&t, req).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(h[header::CONTENT_TYPE], "image/jpeg");
        assert_eq!(h[header::CACHE_CONTROL], "no-store");
        assert_eq!(b, b"jpegbytes");
        // Purged: file gone.
        std::fs::remove_file(&path).unwrap();
        assert_eq!(
            call(&t, "GET", "/api/bots/journal/j1/thumb", None).await.0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            call(&t, "GET", "/api/bots/journal/nope/thumb", None)
                .await
                .0,
            StatusCode::NOT_FOUND
        );
        // A row pointing outside the bot folder is never served.
        let outside = _d.path().join("secret.txt");
        std::fs::write(&outside, b"s").unwrap();
        t.rt.store
            .append_journal(&entry(
                "j2",
                11,
                "inb_1",
                Some(outside.to_string_lossy().into()),
            ))
            .unwrap();
        assert_eq!(
            call(&t, "GET", "/api/bots/journal/j2/thumb", None).await.0,
            StatusCode::NOT_FOUND
        );
    }

    #[tokio::test]
    async fn card_preview_serves_saved_capture() {
        let (_d, t) = rig();
        let uri = format!("/api/bots/{BOT}/cards/req_1/preview");
        assert_eq!(call(&t, "GET", &uri, None).await.0, StatusCode::NOT_FOUND);
        let path = t.rt.paths.journal_dir(BOT).join("card_req_1.jpg");
        std::fs::write(&path, b"card").unwrap();
        let (s, h, b) = send(&t, Request::get(&uri).body(Body::empty()).unwrap()).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(h[header::CONTENT_TYPE], "image/jpeg");
        assert_eq!(h[header::CACHE_CONTROL], "no-store");
        assert_eq!(b, b"card");
        std::fs::remove_file(&path).unwrap();
        assert_eq!(call(&t, "GET", &uri, None).await.0, StatusCode::NOT_FOUND);
        assert_eq!(
            call(
                &t,
                "GET",
                &format!("/api/bots/{BOT}/cards/a.b/preview"),
                None
            )
            .await
            .0,
            StatusCode::BAD_REQUEST
        );
    }

    #[tokio::test]
    async fn screen_long_poll_returns_304_without_change_and_200_with_etag() {
        let (_d, t) = rig();
        t.rt.screens.set(BOT, vec![0xff, 0xd8]);
        let uri = format!("/api/bots/{BOT}/screen");
        let (s, h, b) = send(&t, Request::get(&uri).body(Body::empty()).unwrap()).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(h[header::CONTENT_TYPE], "image/jpeg");
        assert_eq!(h[header::CACHE_CONTROL], "no-store");
        assert_eq!(b, vec![0xff, 0xd8]);
        let etag = h[header::ETAG].to_str().unwrap().to_string();
        let tag = etag.trim_matches('"').to_string();
        let (s, _, _) = send(
            &t,
            Request::get(format!("{uri}?since={tag}&waitMs=30"))
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(s, StatusCode::NOT_MODIFIED);
        let (s, _, _) = send(
            &t,
            Request::get(&uri)
                .header(header::IF_NONE_MATCH, &etag)
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(s, StatusCode::NOT_MODIFIED);
        let slots = t.rt.screens.clone();
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
            slots.set(BOT, vec![9]);
        });
        let (s, h, b) = send(
            &t,
            Request::get(format!("{uri}?since={tag}&waitMs=3000"))
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(b, vec![9]);
        assert_ne!(h[header::ETAG].to_str().unwrap(), etag);
        assert_eq!(
            call(&t, "GET", "/api/bots/bot_none/screen?waitMs=10", None)
                .await
                .0,
            StatusCode::NOT_FOUND
        );
        assert!(t.rt.screens.latest("bot_none").is_none());
        assert_eq!(
            call(&t, "GET", "/api/bots/x/screen", None).await.0,
            StatusCode::BAD_REQUEST
        );
    }

    #[tokio::test]
    async fn memory_round_trip() {
        let (_d, t) = rig();
        let uri = format!("/api/bots/{BOT}/memory");
        let (s, h, b) = send(&t, Request::get(&uri).body(Body::empty()).unwrap()).await;
        assert_eq!(s, StatusCode::OK);
        assert!(
            h[header::CONTENT_TYPE]
                .to_str()
                .unwrap()
                .starts_with("text/markdown")
        );
        assert!(b.is_empty());
        let put = Request::put(&uri)
            .body(Body::from("# Notes\nhello"))
            .unwrap();
        assert_eq!(send(&t, put).await.0, StatusCode::NO_CONTENT);
        let (_, _, b) = send(&t, Request::get(&uri).body(Body::empty()).unwrap()).await;
        assert_eq!(b, b"# Notes\nhello");
        assert_eq!(
            std::fs::read_to_string(t.rt.paths.memory(BOT)).unwrap(),
            "# Notes\nhello"
        );
        let bad = Request::put(&uri)
            .body(Body::from(vec![0xff, 0xfe]))
            .unwrap();
        assert_eq!(send(&t, bad).await.0, StatusCode::BAD_REQUEST);
    }

    /// `GET` gives the content hash as `ETag`; a `PUT` with `If-Match` writes only when
    /// MEMORY.md is still that content (the bot may have written it meanwhile). Without
    /// `If-Match` the `PUT` stays unconditional.
    #[tokio::test]
    async fn memory_put_checks_if_match() {
        let (_d, t) = rig();
        let uri = format!("/api/bots/{BOT}/memory");
        let get = || Request::get(&uri).body(Body::empty()).unwrap();
        let put = |text: &str, tag: Option<&str>| {
            let mut r = Request::put(&uri);
            if let Some(tag) = tag {
                r = r.header(header::IF_MATCH, tag);
            }
            r.body(Body::from(text.to_string())).unwrap()
        };
        let etag = |h: &axum::http::HeaderMap| h[header::ETAG].to_str().unwrap().to_string();
        // Empty memory: the hash of no content, quoted.
        let (_, h, _) = send(&t, get()).await;
        let empty = etag(&h);
        assert_eq!(
            empty,
            "\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\""
        );
        // A match writes.
        assert_eq!(
            send(&t, put("mine", Some(&empty))).await.0,
            StatusCode::NO_CONTENT
        );
        let (_, h, b) = send(&t, get()).await;
        assert_eq!(b, b"mine");
        let opened = etag(&h);
        assert_ne!(opened, empty);
        // The bot writes during a turn: the user's save is refused, nothing written.
        std::fs::write(t.rt.paths.memory(BOT), "mine\nbot lesson").unwrap();
        let (s, _, b) = send(&t, put("user edit", Some(&opened))).await;
        assert_eq!(s, StatusCode::CONFLICT);
        assert_eq!(
            as_json(&b),
            json!({"error": "MEMORY.md changed since you opened it", "code": "conflict"})
        );
        assert_eq!(
            std::fs::read_to_string(t.rt.paths.memory(BOT)).unwrap(),
            "mine\nbot lesson"
        );
        // No If-Match: unconditional, as before.
        assert_eq!(
            send(&t, put("overwrite", None)).await.0,
            StatusCode::NO_CONTENT
        );
        assert_eq!(
            std::fs::read_to_string(t.rt.paths.memory(BOT)).unwrap(),
            "overwrite"
        );
    }

    /// Rejections of axum's extractors (bad JSON, wrong field type, no content type, bad
    /// query, body over the limit) carry a contract code and status like every other refusal.
    #[tokio::test]
    async fn extractor_rejections_carry_a_code() {
        let (_d, t) = rig();
        let code_of = |b: &[u8]| as_json(b)["code"].as_str().map(str::to_string);
        let post = |body: &'static str, json: bool| {
            let mut r = Request::post("/api/bots");
            if json {
                r = r.header(header::CONTENT_TYPE, "application/json");
            }
            r.body(Body::from(body)).unwrap()
        };
        for (req, what) in [
            (post("{not json echo-me-1", true), "syntax"),
            (post(r#"{"name": ["echo-me-2"]}"#, true), "wrong type"),
            (
                post(r#"{"template": "echo-me-3"}"#, true),
                "unknown variant",
            ),
            (post("{}", false), "no content type"),
        ] {
            let (status, _, body) = send(&t, req).await;
            assert_eq!(status, StatusCode::BAD_REQUEST, "{what}");
            assert_eq!(
                code_of(&body).as_deref(),
                Some(codes::BAD_REQUEST),
                "{what}"
            );
            let error = as_json(&body)["error"].as_str().unwrap().to_string();
            assert!(!error.is_empty(), "{what}");
            // Ruling T14: a fixed text, never a piece of the body.
            assert!(!error.contains("echo-me"), "{what}: {error}");
        }
        let error_of = |b: &[u8]| as_json(b)["error"].as_str().unwrap_or_default().to_string();
        for query in [
            "limit=echo-me-4",
            "before=echo-me-5",
            "limit=1&limit=echo-me-6",
        ] {
            let bad_query = Request::get(format!("/api/bots/{BOT}/journal?{query}"))
                .body(Body::empty())
                .unwrap();
            let (status, _, body) = send(&t, bad_query).await;
            assert_eq!(status, StatusCode::BAD_REQUEST, "{query}");
            assert_eq!(
                code_of(&body).as_deref(),
                Some(codes::BAD_REQUEST),
                "{query}"
            );
            // A fixed text, never axum's (which names the field and the parse error).
            assert_eq!(error_of(&body), "The request could not be read", "{query}");
        }
        let mut over = b"echo-me-7 ".repeat(1024 * 1024 / 10 + 1);
        over.truncate(1024 * 1024 + 1);
        let big = Request::put(format!("/api/bots/{BOT}/memory"))
            .body(Body::from(over))
            .unwrap();
        let (status, _, body) = send(&t, big).await;
        assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE);
        assert_eq!(code_of(&body).as_deref(), Some(codes::TOO_LARGE));
        assert_eq!(error_of(&body), "The body is too large");
        let mut over_json = br#"{"name": ""#.to_vec();
        // Past axum's default limit (2 MiB) for the JSON routes.
        over_json.extend(b"echo-me-8 ".repeat(2 * 1024 * 1024 / 10 + 1));
        over_json.extend(br#""}"#);
        let big_json = Request::post("/api/bots")
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(over_json))
            .unwrap();
        let (status, _, body) = send(&t, big_json).await;
        assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE);
        assert_eq!(code_of(&body).as_deref(), Some(codes::TOO_LARGE));
        assert!(!error_of(&body).contains("echo-me"));
    }

    #[tokio::test]
    async fn memory_put_over_1mib_is_413() {
        let (_d, t) = rig();
        let uri = format!("/api/bots/{BOT}/memory");
        let big = Request::put(&uri)
            .body(Body::from(vec![b'a'; 1024 * 1024 + 1]))
            .unwrap();
        assert_eq!(send(&t, big).await.0, StatusCode::PAYLOAD_TOO_LARGE);
        let exact = Request::put(&uri)
            .body(Body::from(vec![b'a'; 1024 * 1024]))
            .unwrap();
        assert_eq!(send(&t, exact).await.0, StatusCode::NO_CONTENT);
    }

    #[tokio::test]
    async fn helper_status_reports_permissions() {
        let (_d, t) = rig();
        t.helper.set_status(json!({
            "running": true, "accessibility": true, "screenRecording": false, "version": "1.2"
        }));
        let (s, v) = call(&t, "GET", "/api/bots/helper", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(
            v,
            json!({"running": true, "accessibility": true, "screenRecording": false, "version": "1.2"})
        );
        t.helper
            .push_reply("status", Err(HelperError::HelperUnavailable("down".into())));
        let (s, v) = call(&t, "GET", "/api/bots/helper", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v, json!({"running": false}));
    }

    #[tokio::test]
    async fn helper_status_passes_input_monitoring_through() {
        let (_d, t) = rig();
        t.helper.set_status(json!({
            "running": true, "accessibility": true, "screenRecording": true,
            "inputMonitoring": false, "version": "1.3"
        }));
        let (s, v) = call(&t, "GET", "/api/bots/helper", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(
            v,
            json!({
                "running": true, "accessibility": true, "screenRecording": true,
                "inputMonitoring": false, "version": "1.3"
            })
        );
    }

    #[tokio::test]
    async fn helper_self_test_reads_finder_tree_and_captures() {
        let (_d, t) = rig();
        t.helper.push_reply(
            "ax_tree",
            Ok(FakeHelper::ok_response(
                "",
                json!({"nodes": [{"id": "1"}, {"id": "2"}]}),
            )),
        );
        t.helper.push_reply(
            "screenshot",
            Ok(HelperResponse {
                screenshot_jpeg_b64: Some("AAAA".into()),
                ..FakeHelper::ok_response("", json!({"width": 1280, "height": 800}))
            }),
        );
        let (s, v) = call(&t, "POST", "/api/bots/helper/test", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(
            v,
            json!({"axOk": true, "nodes": 2, "screenshotOk": true, "width": 1280})
        );
        assert_eq!(
            t.helper.calls_for("ax_tree")[0].args,
            json!({"app": "com.apple.finder"})
        );
        assert_eq!(t.helper.calls_for("screenshot").len(), 1);
        // Missing permissions show as failures, not as an HTTP error.
        t.helper.push_reply(
            "ax_tree",
            Err(HelperError::PermissionMissing("accessibility".into())),
        );
        t.helper.push_reply(
            "screenshot",
            Err(HelperError::PermissionMissing("screen".into())),
        );
        let (s, v) = call(&t, "POST", "/api/bots/helper/test", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["axOk"], false);
        assert_eq!(v["screenshotOk"], false);
        assert_eq!(v["nodes"], 0);
    }

    /// Seule la valeur exacte `1` demande la route de banc.
    #[test]
    fn bench_requested_needs_exactly_1() {
        assert!(bench_requested(Some("1")));
        for v in [
            None,
            Some(""),
            Some("0"),
            Some(" 1"),
            Some("1 "),
            Some("true"),
            Some("yes"),
        ] {
            assert!(!bench_requested(v), "{v:?}");
        }
    }

    async fn bench_call(
        t: &TestRuntime,
        bench: bool,
        uri: &str,
        body: Value,
    ) -> (StatusCode, Value) {
        let req = Request::builder()
            .method("POST")
            .uri(uri)
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(body.to_string()))
            .unwrap();
        let resp = bots_router_with(t.rt.clone(), bench)
            .oneshot(req)
            .await
            .unwrap();
        let status = resp.status();
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        (status, as_json(&bytes))
    }

    /// Route non demandée (variable absente ou différente de `1`) : 404, aucun tour ouvert.
    #[tokio::test]
    async fn bench_turn_route_is_hidden_without_env() {
        let (_d, t) = rig();
        let (s, _) = bench_call(
            &t,
            false,
            &format!("/api/bots/{BOT}/bench-turn"),
            json!({ "secs": 1 }),
        )
        .await;
        assert_eq!(s, StatusCode::NOT_FOUND);
        assert!(t.rt.supervisor.active_turn(BOT).is_none());
    }

    /// La route n'existe que dans une build debug ou avec la feature `bench` : une build release
    /// ordinaire répond 404 même quand la route est demandée
    /// (`cargo test --release -p fondation-bots --lib bench` le vérifie).
    #[tokio::test]
    async fn bench_route_exists_only_when_compiled_in() {
        assert_eq!(
            BENCH_COMPILED,
            cfg!(debug_assertions) || cfg!(feature = "bench")
        );
        let (_d, t) = rig();
        let (s, _) = bench_call(
            &t,
            true,
            &format!("/api/bots/{BOT}/bench-turn"),
            json!({ "secs": 1 }),
        )
        .await;
        if BENCH_COMPILED {
            assert_eq!(s, StatusCode::OK);
        } else {
            assert_eq!(s, StatusCode::NOT_FOUND);
            assert!(t.rt.supervisor.active_turn(BOT).is_none());
        }
    }

    /// Avec la route montée : un tour sans moteur s'ouvre pour `secs`, le jeton rendu ouvre
    /// `/mcp/computer` du fil maison (appel journalisé sous l'id du tour de banc), un second
    /// tour est refusé (409), puis le tour se ferme seul et le bot revient au repos.
    #[cfg(any(debug_assertions, feature = "bench"))]
    #[tokio::test]
    #[cfg_attr(
        windows,
        ignore = "computer use is Mac only: on Windows the MCP route answers unsupported_on_platform"
    )]
    async fn bench_turn_opens_an_engineless_turn_for_secs() {
        let (_d, t) = rig();
        let (s, _) = bench_call(&t, true, "/api/bots/bot_missing/bench-turn", json!({})).await;
        assert_eq!(s, StatusCode::NOT_FOUND);
        let (s, _) = bench_call(
            &t,
            true,
            &format!("/api/bots/{BOT}/bench-turn"),
            json!({ "secs": "x" }),
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST);

        let (s, v) = bench_call(
            &t,
            true,
            &format!("/api/bots/{BOT}/bench-turn"),
            json!({ "secs": 1 }),
        )
        .await;
        assert_eq!(s, StatusCode::OK, "{v}");
        assert_eq!(v["threadId"], THREAD);
        assert_eq!(v["secs"], 1);
        assert_eq!(v["mcpPath"], format!("/mcp/computer/{THREAD}"));
        let token = v["mcpToken"].as_str().unwrap().to_string();
        assert!(t.rt.mcp_tokens.verify(THREAD, &token));
        let turn = t.rt.supervisor.active_turn(BOT).expect("bench turn");
        assert_eq!(v["inboxId"], turn.inbox_id.as_str());
        assert!(turn.inbox_id.starts_with("bench_"));

        let (s, _) = bench_call(&t, true, &format!("/api/bots/{BOT}/bench-turn"), json!({})).await;
        assert_eq!(s, StatusCode::CONFLICT);

        let req = Request::builder()
            .method("POST")
            .uri(format!("/mcp/computer/{THREAD}"))
            .header(header::CONTENT_TYPE, "application/json")
            .header(header::AUTHORIZATION, format!("Bearer {token}"))
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                    "params": { "name": "app_list", "arguments": {} },
                })
                .to_string(),
            ))
            .unwrap();
        let (s, _, b) = send(&t, req).await;
        assert_eq!(s, StatusCode::OK);
        let rpc = as_json(&b);
        assert_eq!(rpc["result"]["isError"], false, "{rpc}");
        let page = t.rt.store.journal_page(BOT, None, 10, None).unwrap();
        assert_eq!(page.len(), 1);
        assert_eq!(page[0].inbox_id, turn.inbox_id);

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while t.rt.supervisor.active_turn(BOT).is_some() {
            assert!(
                tokio::time::Instant::now() < deadline,
                "bench turn never closed"
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(turn.cancel.is_cancelled());
        let bot = t.rt.store.get_bot(BOT).unwrap().unwrap();
        assert_eq!(bot.status, BotStatus::Idle);
        assert_eq!(t.rt.supervisor.screen_holder(), None);
    }

    #[tokio::test]
    async fn mcp_route_is_mounted() {
        let (_d, t) = rig();
        let (s, _) = call(&t, "POST", "/mcp/computer/thread_a", Some(json!({}))).await;
        assert_eq!(s, StatusCode::UNAUTHORIZED);
    }

    fn schedule(id: &str, title: &str) -> fondation_protocol::ScheduledTask {
        fondation_protocol::ScheduledTask {
            id: id.into(),
            project_id: "p1".into(),
            title: title.into(),
            prompt: "Run the tests".into(),
            provider_instance_id: "claude".into(),
            runtime_mode: fondation_protocol::RuntimeMode::Auto,
            interval_secs: 3600,
            cron_expr: None,
            enabled: true,
            webhook_token: String::new(),
            last_run_at_ms: None,
            last_thread_id: None,
            run_count: 0,
        }
    }

    #[tokio::test]
    async fn bot_schedules_route_lists_targeting_tasks() {
        let (_d, t) = rig();
        let fs = t.rt.store.fondation();
        for (id, options) in [
            (
                "s_bot",
                json!({ "destination": { "kind": "bot", "botId": BOT } }),
            ),
            (
                "s_other",
                json!({ "destination": { "kind": "bot", "botId": "bot_b" } }),
            ),
            ("s_thread", json!({ "threadMode": "continue" })),
            ("s_none", Value::Null),
        ] {
            fs.upsert_scheduled_task(&schedule(id, id), 1).unwrap();
            if !options.is_null() {
                fs.put_kv(&format!("schedule.{id}.options"), &options, 1)
                    .unwrap();
            }
        }
        let (s, v) = call(&t, "GET", &format!("/api/bots/{BOT}/schedules"), None).await;
        assert_eq!(s, StatusCode::OK);
        let ids: Vec<&str> = v
            .as_array()
            .unwrap()
            .iter()
            .map(|x| x["id"].as_str().unwrap())
            .collect();
        assert_eq!(ids, vec!["s_bot"]);
        assert_eq!(v[0]["title"], "s_bot");
        assert_eq!(v[0]["interval_secs"], 3600);
        assert_eq!(
            call(&t, "GET", "/api/bots/bot_missing/schedules", None)
                .await
                .0,
            StatusCode::NOT_FOUND
        );
    }
}
