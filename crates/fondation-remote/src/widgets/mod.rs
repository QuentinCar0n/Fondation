//! Custom Home Screen widgets ("Make your own widgets", like the Claude iOS app's beta).
//!
//! An agent in any thread writes a widget as declarative JSON (`spec.rs`, `spec.md`) through the
//! `fondation-widgets` MCP server (`mcp.rs`); the user can also add one from the templates gallery.
//! The daemon keeps every widget in `widgets.json` of its data dir, reads each widget's sources on
//! the Mac every `refreshMinutes`, applies button actions, and serves it all to the apps:
//!
//! - `GET  /api/widgets`: `{ version, widgets }` (with `resolved` data);
//! - `POST /api/widgets`: create from a spec; `GET|PUT|DELETE /api/widgets/{id}`;
//! - `POST /api/widgets/{id}/refresh`: read the sources now;
//! - `POST /api/widgets/{id}/actions/{action}`: a button tap;
//! - `GET  /api/widgets/templates`, `POST /api/widgets/templates/{template}`: the gallery;
//! - `GET  /api/widgets/spec`: the format, as agents read it.
//!
//! The phone pulls this list, caches it in its App Group and draws it with WidgetKit; the widget
//! extension also pulls it at each timeline reload, so it stays fresh with the app closed.

#[cfg(test)]
mod command_tests;
pub mod commands;
pub mod mcp;
pub mod resolve;
pub mod spec;
pub mod templates;
#[cfg(test)]
mod tests;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};
use commands::{Key, Use};
use resolve::{After, FondationData};
use spec::Widget;

pub use spec::validate;

/// At most this many saved widgets.
pub const MAX_WIDGETS: usize = 50;
const TICK: Duration = Duration::from_secs(30);

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Saved {
    #[serde(default)]
    version: u64,
    #[serde(default)]
    widgets: Vec<Widget>,
}

/// Who saves a widget.
#[derive(Debug, Clone, Copy)]
pub enum Saver<'a> {
    /// The person, in the app.
    Person,
    /// The agent of a chat. `free`: the chat is in Full access, nothing needs a yes.
    Agent { thread_id: &'a str, free: bool },
}

/// Widgets of one data dir.
pub struct WidgetStore {
    path: PathBuf,
    inner: Mutex<Saved>,
    /// By chat: the commands that got a yes since the daemon started.
    yes: Mutex<HashMap<String, HashSet<Key>>>,
}

impl WidgetStore {
    pub fn open(data_dir: &Path) -> Self {
        let path = data_dir.join("widgets.json");
        let mut saved = std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice::<Saved>(&b).ok())
            .unwrap_or_default();
        saved.widgets.iter_mut().for_each(commands::adopt);
        Self {
            path,
            inner: Mutex::new(saved),
            yes: Mutex::default(),
        }
    }

    /// The commands of `w` that an agent of this chat needs a yes for.
    pub fn unanswered(&self, w: &Widget, thread_id: &str) -> Vec<Use> {
        let old = self.get(&w.id);
        let yes = self.yes.lock();
        let yes = yes.get(thread_id);
        commands::unanswered(w, old.as_ref(), |k| yes.is_some_and(|y| y.contains(k)))
    }

    /// The person said yes to these commands in this chat.
    pub fn say_yes(&self, thread_id: &str, list: Vec<Use>) {
        let mut yes = self.yes.lock();
        let of_chat = yes.entry(thread_id.to_string()).or_default();
        of_chat.extend(list.into_iter().map(|u| u.key));
    }

    fn persist(&self, saved: &Saved) {
        let Ok(bytes) = serde_json::to_vec_pretty(saved) else {
            return;
        };
        let tmp = self.path.with_extension("json.tmp");
        if std::fs::write(&tmp, bytes).is_ok() {
            let _ = std::fs::rename(&tmp, &self.path);
        }
    }

    pub fn version(&self) -> u64 {
        self.inner.lock().version
    }

    pub fn list(&self) -> Vec<Widget> {
        self.inner.lock().widgets.clone()
    }

    pub fn get(&self, id: &str) -> Option<Widget> {
        self.inner
            .lock()
            .widgets
            .iter()
            .find(|w| w.id == id)
            .cloned()
    }

    /// Creates or replaces a widget after validation. Returns the saved copy. An agent's save
    /// with a command that has no yes is refused.
    pub fn save(&self, mut w: Widget, now: i64, saver: Saver<'_>) -> Result<Widget, Vec<String>> {
        w.name = w.name.trim().to_string();
        // Resolved data is the daemon's: never taken from the caller.
        w.resolved = spec::Resolved::default();
        let errors = validate(&w);
        if !errors.is_empty() {
            return Err(errors);
        }
        let asks = matches!(saver, Saver::Agent { free: false, .. });
        let yes = match saver {
            Saver::Agent { thread_id, .. } => {
                self.yes.lock().get(thread_id).cloned().unwrap_or_default()
            }
            Saver::Person => HashSet::new(),
        };
        let mut saved = self.inner.lock();
        let existing = (!w.id.is_empty())
            .then(|| saved.widgets.iter().position(|x| x.id == w.id))
            .flatten();
        let old = existing.map(|i| saved.widgets[i].clone());
        if asks && !commands::unanswered(&w, old.as_ref(), |k| yes.contains(k)).is_empty() {
            return Err(vec![
                "the saved widget changed during this call: call widget_save again".into(),
            ]);
        }
        let (by, thread_id) = match saver {
            Saver::Person => (commands::PERSON, None),
            Saver::Agent { thread_id, .. } => (commands::AGENT, Some(thread_id)),
        };
        commands::record(&mut w, old.as_ref(), by, thread_id, now);
        match existing {
            Some(i) => {
                let old = saved.widgets[i].clone();
                w.created_at_ms = old.created_at_ms;
                w.carry_live_state(&old);
                // Data of sources that did not change stays until the next read.
                for (k, v) in &old.resolved.data {
                    if w.sources.get(k).is_some() && w.sources.get(k) == old.sources.get(k) {
                        w.resolved.data.insert(k.clone(), v.clone());
                    }
                }
                if w.sources == old.sources {
                    w.resolved.updated_at_ms = old.resolved.updated_at_ms;
                }
                w.updated_at_ms = now;
                saved.widgets[i] = w.clone();
            }
            None => {
                if saved.widgets.len() >= MAX_WIDGETS {
                    return Err(vec![format!(
                        "at most {MAX_WIDGETS} widgets: delete one first"
                    )]);
                }
                if w.id.is_empty() || saved.widgets.iter().any(|x| x.id == w.id) {
                    w.id = new_id();
                }
                w.created_at_ms = now;
                w.updated_at_ms = now;
                w.live_state.clear();
                saved.widgets.push(w.clone());
            }
        }
        saved.version += 1;
        self.persist(&saved);
        Ok(w)
    }

    /// Changes a saved widget in place (state, resolved data), without validation.
    pub fn update(&self, id: &str, f: impl FnOnce(&mut Widget)) -> Option<Widget> {
        let mut saved = self.inner.lock();
        let w = saved.widgets.iter_mut().find(|w| w.id == id)?;
        f(w);
        let out = w.clone();
        saved.version += 1;
        self.persist(&saved);
        Some(out)
    }

    pub fn delete(&self, id: &str) -> bool {
        let mut saved = self.inner.lock();
        let before = saved.widgets.len();
        saved.widgets.retain(|w| w.id != id);
        let removed = saved.widgets.len() != before;
        if removed {
            saved.version += 1;
            self.persist(&saved);
        }
        removed
    }
}

fn new_id() -> String {
    format!("wgt_{:016x}", rand::random::<u64>())
}

/// The store of a data dir (one per daemon, several in tests).
pub fn shared(data_dir: &Path) -> Arc<WidgetStore> {
    static ALL: OnceLock<Mutex<HashMap<PathBuf, Arc<WidgetStore>>>> = OnceLock::new();
    ALL.get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .entry(data_dir.to_path_buf())
        .or_insert_with(|| Arc::new(WidgetStore::open(data_dir)))
        .clone()
}

fn store_of(rt: &FondationRuntime) -> Arc<WidgetStore> {
    shared(rt.store.data_dir())
}

// ── Daemon data for the `fondation` source kind ──

fn thread_state(t: &fondation_protocol::ThreadSummary) -> Option<&'static str> {
    use fondation_protocol::RunState;
    if t.pending_approvals > 0 || matches!(t.run_state, RunState::AwaitingInput { .. }) {
        return Some("Waiting");
    }
    match &t.run_state {
        RunState::Starting { .. }
        | RunState::Running { .. }
        | RunState::Compacting { .. }
        | RunState::AwaitingCheckpoint { .. } => Some("Running"),
        RunState::Failed { .. } => Some("Failed"),
        RunState::PausedUsageLimit { .. } => Some("Paused"),
        _ => None,
    }
}

fn fondation_data(rt: &FondationRuntime) -> FondationData {
    let threads = rt
        .store
        .get_shell_snapshot(rt.descriptor())
        .map(|shell| {
            let mut items = Vec::new();
            let (mut running, mut waiting, mut failed) = (0, 0, 0);
            for t in shell.active_threads.iter().filter(|t| !t.is_side_chat) {
                let Some(state) = thread_state(t) else {
                    continue;
                };
                match state {
                    "Waiting" => waiting += 1,
                    "Failed" => failed += 1,
                    _ => running += 1,
                }
                // Waiting first: they need the user.
                let item = json!({
                    "title": if t.title.trim().is_empty() { "Thread" } else { t.title.as_str() },
                    "state": state,
                    "url": format!("fondation://thread/{}", t.id),
                });
                if state == "Waiting" {
                    items.insert(0, item);
                } else {
                    items.push(item);
                }
            }
            json!({ "running": running, "waiting": waiting, "failed": failed, "total": running + waiting + failed, "items": items })
        })
        .unwrap_or_else(|_| json!({ "running": 0, "waiting": 0, "failed": 0, "total": 0, "items": [] }));
    FondationData {
        threads,
        usage: Value::Null,
    }
}

/// The daemon's own usage limits report, only when a widget reads it.
async fn usage_report(rt: &FondationRuntime) -> Value {
    let url = format!("http://127.0.0.1:{}/api/usage/limits", rt.http_port);
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .build();
    let Ok(client) = client else {
        return Value::Null;
    };
    let mut req = client.get(url);
    if let Ok(token) = crate::local_guard::ensure_token(rt.store.data_dir()) {
        req = req.bearer_auth(token);
    }
    match req.send().await {
        Ok(r) => r.json::<Value>().await.unwrap_or(Value::Null),
        Err(_) => Value::Null,
    }
}

/// Reads a widget's sources now and saves the result.
pub async fn refresh(rt: &FondationRuntime, id: &str) -> Option<Widget> {
    let store = store_of(rt);
    let mut w = store.get(id)?;
    let mut data = fondation_data(rt);
    if w.sources
        .values()
        .any(|s| s.get("query").and_then(Value::as_str) == Some("usage"))
    {
        data.usage = usage_report(rt).await;
    }
    resolve::resolve_all(&mut w, &data, now_ms()).await;
    let resolved = w.resolved.clone();
    store.update(id, |x| x.resolved = resolved)
}

/// Applies a button tap: the state change, then a refresh or a command when the action asks.
pub async fn run_action(rt: &FondationRuntime, id: &str, name: &str) -> Result<Widget, String> {
    let store = store_of(rt);
    let w = store.get(id).ok_or("no such widget")?;
    let action = w
        .actions
        .get(name)
        .cloned()
        .ok_or_else(|| format!("no action {name}"))?;
    let mut state = w.effective_state();
    let after = resolve::apply_action(&mut state, &w.state, &action)?;
    let initial = w.state.clone();
    let updated = store
        .update(id, |x| {
            x.live_state = state
                .into_iter()
                .filter(|(k, v)| initial.get(k) != Some(v))
                .collect();
        })
        .ok_or("no such widget")?;
    match after {
        After::Nothing => Ok(updated),
        After::Refresh => refresh(rt, id).await.ok_or_else(|| "no such widget".into()),
        After::Command {
            command,
            cwd,
            refresh: again,
        } => {
            if let Some(why) = commands::refusal(&updated, &command, cwd.as_deref()) {
                return Err(why);
            }
            resolve::run_command(&command, cwd.as_deref(), 30).await?;
            if again {
                refresh(rt, id).await.ok_or_else(|| "no such widget".into())
            } else {
                Ok(updated)
            }
        }
    }
}

/// Saves a spec and reads its sources at once (so the caller sees errors of its sources).
pub async fn save_and_resolve(
    rt: &FondationRuntime,
    w: Widget,
    saver: Saver<'_>,
) -> Result<Widget, Vec<String>> {
    let saved = store_of(rt).save(w, now_ms(), saver)?;
    if saved.sources.is_empty() {
        return Ok(saved);
    }
    Ok(refresh(rt, &saved.id).await.unwrap_or(saved))
}

/// Installs a template as a new widget; its sample data is dropped and its sources read for real.
pub async fn install_template(rt: &FondationRuntime, template: &str) -> Result<Widget, String> {
    let t = templates::find(template).ok_or_else(|| format!("no template {template}"))?;
    let mut w = t.widget;
    w.id = String::new();
    save_and_resolve(rt, w, Saver::Person)
        .await
        .map_err(|e| e.join("; "))
}

/// Widgets whose sources are due, every 30 s.
pub fn spawn_ticker(rt: Arc<FondationRuntime>) {
    tokio::spawn(async move {
        loop {
            if rt.until_shutdown(tokio::time::sleep(TICK)).await.is_none() {
                break;
            }
            let now = now_ms();
            let due: Vec<String> = store_of(&rt)
                .list()
                .into_iter()
                .filter(|w| !w.sources.is_empty())
                .filter(|w| now - w.resolved.updated_at_ms >= i64::from(w.refresh_minutes) * 60_000)
                .map(|w| w.id)
                .collect();
            for id in due {
                refresh(&rt, &id).await;
            }
        }
    });
}

// ── HTTP ──

fn errors_response(errors: Vec<String>) -> Response {
    (
        StatusCode::UNPROCESSABLE_ENTITY,
        Json(json!({ "error": "invalid widget", "errors": errors })),
    )
        .into_response()
}

fn not_found() -> Response {
    (
        StatusCode::NOT_FOUND,
        Json(json!({ "error": "no such widget" })),
    )
        .into_response()
}

async fn api_list(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    let store = store_of(&rt);
    Json(json!({ "version": store.version(), "widgets": store.list() }))
}

async fn api_create(State(rt): State<Arc<FondationRuntime>>, Json(body): Json<Value>) -> Response {
    let spec = body.get("widget").cloned().unwrap_or(body);
    let mut w = match Widget::from_value(spec) {
        Ok(w) => w,
        Err(e) => return errors_response(vec![e]),
    };
    w.id = String::new();
    match save_and_resolve(&rt, w, Saver::Person).await {
        Ok(w) => (StatusCode::CREATED, Json(json!(w))).into_response(),
        Err(e) => errors_response(e),
    }
}

async fn api_get(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    match store_of(&rt).get(&id) {
        Some(w) => Json(json!(w)).into_response(),
        None => not_found(),
    }
}

async fn api_put(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
    Json(body): Json<Value>,
) -> Response {
    let Some(old) = store_of(&rt).get(&id) else {
        return not_found();
    };
    let spec = body.get("widget").cloned().unwrap_or(body);
    let mut w = match Widget::from_value(spec) {
        Ok(w) => w,
        Err(e) => return errors_response(vec![e]),
    };
    w.id = id;
    if w.thread_id.is_none() {
        w.thread_id = old.thread_id;
    }
    match save_and_resolve(&rt, w, Saver::Person).await {
        Ok(w) => Json(json!(w)).into_response(),
        Err(e) => errors_response(e),
    }
}

async fn api_delete(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if store_of(&rt).delete(&id) {
        Json(json!({ "deleted": id })).into_response()
    } else {
        not_found()
    }
}

async fn api_refresh(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    match refresh(&rt, &id).await {
        Some(w) => Json(json!(w)).into_response(),
        None => not_found(),
    }
}

async fn api_action(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((id, action)): AxumPath<(String, String)>,
) -> Response {
    match run_action(&rt, &id, &action).await {
        Ok(w) => Json(json!(w)).into_response(),
        Err(e) if e == "no such widget" => not_found(),
        Err(e) => (StatusCode::BAD_REQUEST, Json(json!({ "error": e }))).into_response(),
    }
}

async fn api_templates() -> Json<Value> {
    let list: Vec<Value> = templates::all().iter().map(templates::to_json).collect();
    Json(json!({ "templates": list }))
}

async fn api_install(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(template): AxumPath<String>,
) -> Response {
    match install_template(&rt, &template).await {
        Ok(w) => (StatusCode::CREATED, Json(json!(w))).into_response(),
        Err(e) => (StatusCode::BAD_REQUEST, Json(json!({ "error": e }))).into_response(),
    }
}

async fn api_spec() -> Json<Value> {
    Json(json!({ "version": 1, "text": spec::SPEC_TEXT }))
}

pub fn widgets_router(rt: Arc<FondationRuntime>) -> Router {
    spawn_ticker(Arc::clone(&rt));
    Router::new()
        .route("/api/widgets", get(api_list).post(api_create))
        .route("/api/widgets/spec", get(api_spec))
        .route("/api/widgets/templates", get(api_templates))
        .route("/api/widgets/templates/{template}", post(api_install))
        .route(
            "/api/widgets/{id}",
            get(api_get).put(api_put).delete(api_delete),
        )
        .route("/api/widgets/{id}/refresh", post(api_refresh))
        .route("/api/widgets/{id}/actions/{action}", post(api_action))
        .route(
            "/mcp/widgets/{thread_id}",
            post(mcp::handle).get(mcp::no_stream).delete(mcp::no_stream),
        )
        .with_state(rt)
}
