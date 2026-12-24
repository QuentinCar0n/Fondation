//! Artifacts (#30, #31): a page an agent shows as one card, with a stable id, a state and
//! versions. Contract: docs/specs/2026-12-23-artifacts-and-media.md.
//!
//! The card is the `html_visual` item the apps already draw, with an `ArtifactCard` next to the
//! page. `html_render` with a known `artifact_id` writes that item again (same item id, same
//! place in the timeline). Versions are files outside the timeline (`store.rs`).
//!
//! - `GET /api/artifacts/{id}`: state and version list.
//! - `GET /api/artifacts/{id}/versions/{n}`: one version. The page is a field of a JSON answer,
//!   never `text/html`: opened from the daemon's address it would share its origin.

mod compose;
mod store;
#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use axum::extract::{Path as AxumPath, State};
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use fondation_mcp::visual_tools::KINDS;
use fondation_protocol::{TurnItem, TurnItemKind, artifact_state};
use parking_lot::Mutex;
use serde_json::{Value, json};

use crate::mcp_bridge::html_visual::{self, MIN_HEIGHT, check, height_arg, remote_refs};
use crate::{FondationRuntime, now_ms, provider_item_envelope};
use compose::{DESIGN_FONDATION, DESIGN_OWN, compose, placeholder};
use store::{ArtifactStore, Index};

const SWEEP_EVERY: Duration = Duration::from_secs(6 * 3600);
const STOPPED: &str = "The agent stopped before it finished.";
const REFUSED: &str = "The new version could not be shown.";
const TEXT_MAX: usize = 200;

/// Artifacts announced and not finished: id, then thread. Read at each turn end, so that the
/// store is only opened when there is something to close.
static PENDING: LazyLock<Mutex<HashMap<String, String>>> = LazyLock::new(Default::default);
/// One writer at a time: a version number and an index are read, then written.
static WRITER: Mutex<()> = Mutex::new(());

fn store_of(rt: &FondationRuntime) -> ArtifactStore {
    ArtifactStore::new(rt.store.data_dir())
}

fn text_arg(args: &Value, key: &str) -> Option<String> {
    let s = args.get(key)?.as_str()?.trim();
    (!s.is_empty()).then(|| s.chars().take(TEXT_MAX).collect())
}

fn thread_arg(rt: &FondationRuntime, args: &Value) -> Result<String, String> {
    args.get("thread_id")
        .and_then(Value::as_str)
        .map(String::from)
        .or_else(|| {
            let shell = rt.store.get_shell_snapshot(rt.descriptor()).ok()?;
            shell.active_threads.first().map(|t| t.id.clone())
        })
        .ok_or_else(|| "no active thread for this tool".to_string())
}

/// The last card of `artifact_id` in a thread.
fn card_item(rt: &FondationRuntime, thread_id: &str, artifact_id: &str) -> Option<TurnItem> {
    let items = rt.store.load_items(thread_id, None).ok()?;
    items.into_iter().rev().find(|i| {
        matches!(&i.kind, TurnItemKind::HtmlVisual { artifact: Some(a), .. } if a.id == artifact_id)
    })
}

/// The artifact an agent of `thread_id` names. A fork holds a copy of the card: its first update
/// gets a copy of the artifact, so the two chats never write to the same one.
fn find(
    rt: &FondationRuntime,
    store: &ArtifactStore,
    id: &str,
    thread_id: &str,
    for_update: bool,
) -> Result<Index, String> {
    let missing = || format!("artifact_not_found: {id} is not an artifact of this chat");
    let index = store.load(id).ok_or_else(missing)?;
    if index.thread_id == thread_id {
        return Ok(index);
    }
    let item = card_item(rt, thread_id, id).ok_or_else(missing)?;
    if for_update {
        store.copy(&index, thread_id, &item.id)
    } else {
        Ok(index)
    }
}

/// `html_render`: a new artifact, a new version, or a state.
pub(crate) fn render(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let thread_id = thread_arg(rt, args)?;
    let store = store_of(rt);
    let _writer = WRITER.lock();
    let known = match text_arg(args, "artifact_id") {
        Some(id) => Some(find(rt, &store, &id, &thread_id, true)?),
        None => None,
    };
    let html = args.get("html").and_then(Value::as_str);
    let title = text_arg(args, "title");
    if known.is_none() && html.is_none() && title.is_none() {
        return Err("html_render needs html, or a title to announce a page".into());
    }
    let report = html.map(|h| check(h, height_arg(args)));
    let refused = report.as_ref().filter(|r| !r.errors.is_empty()).map(|r| {
        format!(
            "html_render refused: {} (run html_preview to check a page)",
            r.errors.join("; ")
        )
    });
    if let (Some(reason), None) = (&refused, &known) {
        return Err(reason.clone());
    }

    let now = now_ms();
    let mut index = known.unwrap_or_else(|| Index {
        id: store::new_id(),
        thread_id: thread_id.clone(),
        item_id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        title: "Visual".into(),
        kind: "page".into(),
        design: DESIGN_FONDATION.into(),
        state: artifact_state::CREATING.into(),
        error: None,
        current: 0,
        versions: Vec::new(),
        updated_at_ms: now,
    });
    index.updated_at_ms = now;
    if refused.is_none() {
        if let Some(t) = title {
            index.title = t;
        }
        if let Some(k) = args.get("kind").and_then(Value::as_str) {
            index.kind = KINDS
                .iter()
                .find(|n| **n == k)
                .unwrap_or(&"page")
                .to_string();
        }
        match args.get("design").and_then(Value::as_str) {
            Some(DESIGN_OWN) => index.design = DESIGN_OWN.into(),
            Some(_) => index.design = DESIGN_FONDATION.into(),
            None => {}
        }
    }
    let mut warnings = Vec::new();
    if refused.is_some() {
        index.state = artifact_state::FAILED.into();
        index.error = Some(REFUSED.into());
    } else if let (Some(html), Some(report)) = (html, report) {
        warnings = report.warnings;
        let same = store.html(&index.id, index.current).as_deref() == Some(html);
        if !same {
            let note = text_arg(args, "note");
            store.add_version(&mut index, html, report.content_height, note, now)?;
        }
        index.state = artifact_state::READY.into();
        index.error = None;
    } else if let Some(reason) = text_arg(args, "failed_reason") {
        index.state = artifact_state::FAILED.into();
        index.error = Some(reason);
    } else {
        index.state = if index.current == 0 {
            artifact_state::CREATING.into()
        } else {
            artifact_state::UPDATING.into()
        };
        index.error = None;
    }
    publish(rt, &store, &mut index)?;
    if let Some(reason) = refused {
        return Err(reason);
    }
    let height = index.version(index.current).map(|v| v.height_px);
    Ok(json!({
        "rendered": index.state == artifact_state::READY,
        "artifact_id": index.id,
        "version": index.current,
        "state": index.state,
        "contentHeight": height,
        "warnings": warnings,
    }))
}

/// An `html_*` tool or `media_send` of a native bot, in its home thread.
pub(crate) fn show_for_bot(
    rt: Result<Arc<FondationRuntime>, String>,
    thread_id: &str,
    tool: &str,
    mut args: Value,
) -> fondation_bots::host::ShowFuture {
    if let Some(o) = args.as_object_mut() {
        o.insert("thread_id".into(), json!(thread_id));
    }
    let tool = tool.to_string();
    Box::pin(async move {
        let rt = rt?;
        let out = match tool.as_str() {
            t if html_visual::handles(t) => html_visual::call_tool(&rt, t, &args).await,
            "media_send" => crate::media_send::call_tool(&rt, &args).await,
            _ => Err(format!("{tool}: not available")),
        };
        out.map(|v| v.to_string())
    })
}

/// Saves the index, then writes the card: the same item, or a new one when the person removed it
/// ("Edit from here").
fn publish(
    rt: &Arc<FondationRuntime>,
    store: &ArtifactStore,
    index: &mut Index,
) -> Result<(), String> {
    let now = now_ms();
    let page = index
        .version(index.current)
        .and_then(|v| Some((store.html(&index.id, v.version)?, v.height_px)));
    let (html, height_px) = match page {
        Some((html, height)) => (compose(&html, &index.design), height),
        None => (placeholder(&index.state), MIN_HEIGHT),
    };
    let old = rt
        .store
        .get_item(&index.item_id)
        .map_err(|e| format!("timeline_read_failed: {e}"))?
        .filter(|i| i.thread_id == index.thread_id);
    let mut item = old.unwrap_or_else(|| {
        index.item_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        TurnItem {
            id: index.item_id.clone(),
            thread_id: index.thread_id.clone(),
            run_id: "html_render".into(),
            ordinal: rt.next_ordinal(&index.thread_id),
            created_at_ms: now,
            updated_at_ms: now,
            kind: TurnItemKind::Unknown,
        }
    });
    item.updated_at_ms = now;
    item.kind = TurnItemKind::HtmlVisual {
        title: index.title.clone(),
        html,
        height_px,
        artifact: Some(index.card()),
    };
    store.save(index)?;
    rt.dispatch(provider_item_envelope(item))?;
    let mut pending = PENDING.lock();
    if index.pending() {
        pending.insert(index.id.clone(), index.thread_id.clone());
    } else {
        pending.remove(&index.id);
    }
    Ok(())
}

/// `html_read`: the source of a version, as the agent wrote it.
pub(crate) fn read(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let id = text_arg(args, "artifact_id").ok_or("missing artifact_id")?;
    let store = store_of(rt);
    let index = find(rt, &store, &id, &thread_arg(rt, args)?, false)?;
    let n = args
        .get("version")
        .and_then(Value::as_u64)
        .map_or(index.current, |v| u32::try_from(v).unwrap_or(0));
    let html = match index.version(n) {
        Some(v) => store.html(&id, v.version),
        None if n == 0 => None,
        None => return Err(format!("version_not_found: {n}")),
    };
    let mut out = describe(&index);
    out["read_version"] = json!(n);
    out["html"] = json!(html);
    Ok(out)
}

fn describe(index: &Index) -> Value {
    json!({
        "id": index.id,
        "thread_id": index.thread_id,
        "title": index.title,
        "kind": index.kind,
        "design": index.design,
        "state": index.state,
        "error": index.error,
        "version": index.current,
        "versions": index.versions,
        "updated_at_ms": index.updated_at_ms,
    })
}

// ── Turn end, boot and retention ──

/// The turn of a thread ended: what it announced and never finished says so.
pub(crate) fn settle_thread(rt: &Arc<FondationRuntime>, thread_id: &str) {
    let ids: Vec<String> = PENDING
        .lock()
        .iter()
        .filter(|(_, t)| *t == thread_id)
        .map(|(id, _)| id.clone())
        .collect();
    for id in ids {
        settle(rt, &id);
    }
}

fn settle(rt: &Arc<FondationRuntime>, id: &str) {
    let _writer = WRITER.lock();
    let store = store_of(rt);
    let Some(mut index) = store.load(id).filter(Index::pending) else {
        PENDING.lock().remove(id);
        return;
    };
    index.state = artifact_state::FAILED.into();
    index.error = Some(STOPPED.into());
    index.updated_at_ms = now_ms();
    if let Err(e) = publish(rt, &store, &mut index) {
        tracing::warn!(artifact_id = %id, error = %e, "artifact_settle_failed");
    }
}

/// Deletes the artifacts (and the sent files) no chat shows any more, then brings the store under its limit.
fn sweep(rt: &FondationRuntime) {
    let store = store_of(rt);
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return;
    };
    let db = rt.store.data_dir().join("state.sqlite");
    for index in store.all() {
        if state.threads.contains_key(&index.thread_id) {
            continue;
        }
        // A fork of the deleted chat may still show it.
        match crate::mcp_tools_attachments::find_references(&db, &index.id) {
            Ok(refs) if refs.is_empty() => store.delete(&index.id),
            Ok(_) => {}
            Err(e) => {
                tracing::warn!(artifact_id = %index.id, error = %e, "artifact_sweep_skipped");
            }
        }
    }
    crate::media_send::sweep(rt);
    let _writer = WRITER.lock();
    store.trim_total(store::MAX_TOTAL_BYTES);
}

/// Closes what a previous daemon left unfinished, then sweeps now and every [`SWEEP_EVERY`].
fn spawn_sweep(rt: &Arc<FondationRuntime>) {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return;
    };
    let rt = Arc::clone(rt);
    let boot = now_ms();
    handle.spawn(async move {
        let first = Arc::clone(&rt);
        let _ = tokio::task::spawn_blocking(move || {
            for index in store_of(&first).all() {
                if index.pending() && index.updated_at_ms < boot {
                    settle(&first, &index.id);
                }
            }
        })
        .await;
        loop {
            let pass = Arc::clone(&rt);
            let _ = tokio::task::spawn_blocking(move || sweep(&pass)).await;
            if rt
                .until_shutdown(tokio::time::sleep(SWEEP_EVERY))
                .await
                .is_none()
            {
                break;
            }
        }
    });
}

// ── Routes ──

pub(crate) fn artifacts_router(rt: Arc<FondationRuntime>) -> Router {
    spawn_sweep(&rt);
    Router::new()
        .route("/api/artifacts/{id}", get(api_artifact))
        .route("/api/artifacts/{id}/versions/{version}", get(api_version))
        .with_state(rt)
}

fn not_found() -> Response {
    (
        StatusCode::NOT_FOUND,
        Json(json!({ "error": "This version is no longer kept.", "reason": "not-found" })),
    )
        .into_response()
}

fn answer(body: Value) -> Response {
    (
        [
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
            (header::CACHE_CONTROL, "private, no-cache"),
        ],
        Json(body),
    )
        .into_response()
}

async fn api_artifact(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    match store_of(&rt).load(&id) {
        Some(index) => answer(describe(&index)),
        None => not_found(),
    }
}

async fn api_version(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((id, version)): AxumPath<(String, u32)>,
) -> Response {
    let store = store_of(&rt);
    let page = store.load(&id).and_then(|index| {
        let v = index.version(version)?.clone();
        Some((store.html(&id, version)?, v, index))
    });
    let Some((html, v, index)) = page else {
        return not_found();
    };
    answer(json!({
        "id": index.id,
        "version": v.version,
        "title": v.title,
        "kind": index.kind,
        "height_px": v.height_px,
        "created_at_ms": v.created_at_ms,
        "note": v.note,
        "html": compose(&html, &index.design),
    }))
}
