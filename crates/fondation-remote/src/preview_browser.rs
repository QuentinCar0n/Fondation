//! Server-owned browser tabs for the agent's `preview_*` tools (client id
//! `server-browser`).
//!
//! One headless Chromium per daemon, one CDP tab per preview tab. Tabs are listed in
//! `FondationRuntime::preview_tabs` with `headless: true` so the Mac and iPhone open the
//! `/api/preview-stream` viewer instead of loading the URL themselves.
//!
//! EXTRA Fondation: when the page asks for a person (captcha, password, 2FA code, JS dialog),
//! a `browser_intervention` card lands in the thread's timeline on every connected device. A
//! password that a manager has is approved and typed instead (`preview_login`).

use std::collections::HashMap;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use fondation_browser::page::Notice;
use fondation_browser::{Browser, INSTALL_COMMAND, Page, find_browser};
use fondation_protocol::{
    CommandEnvelope, OrchestrationCommand, PreviewTabInfo, TurnItem, TurnItemKind,
};
use parking_lot::Mutex;
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};
use crate::{preview_control, preview_login};

pub struct Session {
    pub page: Arc<Page>,
    pub thread_id: String,
    pub tab_id: String,
}

#[derive(Default)]
struct Registry {
    tabs: HashMap<String, Arc<Session>>,
}

fn registry() -> &'static Mutex<Registry> {
    static R: OnceLock<Mutex<Registry>> = OnceLock::new();
    R.get_or_init(|| Mutex::new(Registry::default()))
}

fn browser_slot() -> &'static tokio::sync::Mutex<Option<Arc<Browser>>> {
    static B: OnceLock<tokio::sync::Mutex<Option<Arc<Browser>>>> = OnceLock::new();
    B.get_or_init(|| tokio::sync::Mutex::new(None))
}

/// `unavailable` reason when the host has no browser.
pub fn unavailable_message() -> String {
    format!(
        "This server's host has no browser for previews. Run this once on the host, then try again: {INSTALL_COMMAND}"
    )
}

pub async fn ensure_browser() -> Result<Arc<Browser>, String> {
    let mut slot = browser_slot().lock().await;
    if let Some(b) = slot.as_ref() {
        // A crashed browser fails a trivial call: start a new one.
        if b.cdp
            .call(None, "Browser.getVersion", json!({}))
            .await
            .is_ok()
        {
            return Ok(Arc::clone(b));
        }
        registry().lock().tabs.clear();
    }
    let exe = find_browser().ok_or_else(unavailable_message)?;
    let b = Browser::launch(&exe).await?;
    *slot = Some(Arc::clone(&b));
    Ok(b)
}

pub fn session(tab_id: &str) -> Option<Arc<Session>> {
    registry().lock().tabs.get(tab_id).cloned()
}

fn thread_of(rt: &FondationRuntime, args: &Value) -> Result<String, String> {
    args.get("thread_id")
        .or_else(|| args.get("threadId"))
        .and_then(Value::as_str)
        .map(String::from)
        .or_else(|| {
            rt.store
                .get_shell_snapshot(rt.descriptor())
                .ok()
                .and_then(|s| s.active_threads.first().map(|t| t.id.clone()))
        })
        .ok_or_else(|| "missing thread_id".to_string())
}

/// Where an agent's `upload` may take files from: the tab's thread workspace (worktree, else
/// project root) and the daemon's asset store. Never the home folder (`~/.ssh`, ...).
pub(crate) fn upload_roots(rt: &FondationRuntime, thread_id: &str) -> Vec<std::path::PathBuf> {
    let mut roots = vec![rt.store.data_dir().join("assets")];
    if let Some(ws) = crate::worktree_setup::thread_workspace(rt, thread_id)
        && ws.exists
    {
        let path = std::path::PathBuf::from(ws.path);
        // A project rooted at `/` or the home folder would open everything again.
        let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
        if path.parent().is_some() && Some(&path) != home.as_ref() {
            roots.push(path);
        }
    }
    roots
}

/// `tabId`, else the thread's latest tab.
fn resolve_tab(rt: &FondationRuntime, args: &Value) -> Result<Arc<Session>, String> {
    if let Some(id) = args.get("tabId").and_then(Value::as_str) {
        return session(id).ok_or_else(|| {
            format!("Unknown preview tab {id}. Call preview_status, then preview_open.")
        });
    }
    let tid = thread_of(rt, args).ok();
    let tabs = rt.preview_tabs.lock().clone();
    tabs.iter()
        .rev()
        .filter(|t| t.headless && (tid.is_none() || t.thread_id == tid))
        .find_map(|t| session(&t.tab_id))
        .ok_or_else(|| {
            "No browser tab is open for this thread. Call preview_open first.".to_string()
        })
}

fn upsert_tab_info(rt: &FondationRuntime, s: &Session) {
    let st = s.page.state.lock();
    let (url, title) = preview_login::shown(&st.url, &st.title);
    let info = PreviewTabInfo {
        tab_id: s.tab_id.clone(),
        url,
        title,
        width: st.width,
        height: st.height,
        appearance: st.color_scheme.clone(),
        headless: true,
        thread_id: Some(s.thread_id.clone()),
    };
    drop(st);
    let mut tabs = rt.preview_tabs.lock();
    if let Some(t) = tabs.iter_mut().find(|t| t.tab_id == info.tab_id) {
        *t = info;
    } else {
        tabs.push(info);
    }
}

pub async fn open_tab(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    url: &str,
    width: u32,
    height: u32,
) -> Result<Arc<Session>, String> {
    let browser = ensure_browser().await?;
    let page = browser.new_page("", width, height).await?;
    let tab_id = format!("tab_{}", uuid::Uuid::now_v7().simple());
    let s = Arc::new(Session {
        page: Arc::clone(&page),
        thread_id: thread_id.into(),
        tab_id: tab_id.clone(),
    });
    registry()
        .lock()
        .tabs
        .insert(tab_id.clone(), Arc::clone(&s));
    upsert_tab_info(rt, &s);
    spawn_watcher(Arc::clone(rt), Arc::clone(&s));
    if !url.is_empty() && url != "about:blank" {
        page.navigate(url, "load", Duration::from_secs(15)).await?;
        upsert_tab_info(rt, &s);
    }
    Ok(s)
}

pub async fn close_tab(rt: &FondationRuntime, tab_id: &str) {
    let s = registry().lock().tabs.remove(tab_id);
    rt.preview_tabs.lock().retain(|t| t.tab_id != tab_id);
    preview_control::forget(tab_id);
    preview_login::forget(tab_id);
    pending_cards()
        .lock()
        .retain(|_, v| v["tab_id"].as_str() != Some(tab_id));
    if let Some(s) = s {
        let _ = s.page.close().await;
    }
}

// ── EXTRA Fondation: intervention cards ──

/// Pending interventions by request id, for `/api/preview-stream/interventions` (device notifications).
fn pending_cards() -> &'static Mutex<HashMap<String, Value>> {
    static P: OnceLock<Mutex<HashMap<String, Value>>> = OnceLock::new();
    P.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn pending_interventions() -> Vec<Value> {
    pending_cards().lock().values().cloned().collect()
}

fn track_pending(item: &TurnItem) {
    if let TurnItemKind::BrowserIntervention {
        request_id,
        tab_id,
        url,
        title,
        reasons,
        status,
    } = &item.kind
    {
        let mut p = pending_cards().lock();
        if status == "pending" {
            p.insert(
                request_id.clone(),
                json!({ "request_id": request_id, "thread_id": item.thread_id, "tab_id": tab_id, "url": url, "title": title, "reasons": reasons }),
            );
        } else {
            p.remove(request_id);
        }
    }
}

struct CardState {
    item: Option<TurnItem>,
    key: String,
}

#[allow(clippy::too_many_arguments)]
fn card_item(
    s: &Session,
    request_id: &str,
    url: &str,
    title: &str,
    reasons: Vec<String>,
    status: &str,
    ordinal: u64,
    id: Option<&str>,
) -> TurnItem {
    TurnItem {
        id: id
            .map(String::from)
            .unwrap_or_else(|| format!("itm_{}", uuid::Uuid::now_v7().simple())),
        thread_id: s.thread_id.clone(),
        run_id: "browser".into(),
        ordinal,
        created_at_ms: now_ms(),
        updated_at_ms: now_ms(),
        kind: TurnItemKind::BrowserIntervention {
            request_id: request_id.into(),
            tab_id: s.tab_id.clone(),
            url: url.into(),
            title: title.into(),
            reasons,
            status: status.into(),
        },
    }
}

fn push_card(rt: &Arc<FondationRuntime>, item: TurnItem) {
    track_pending(&item);
    let key = format!("browser_card_{}_{}", item.id, item.updated_at_ms);
    let _ = rt.dispatch(CommandEnvelope {
        idempotency_key: key,
        command: OrchestrationCommand::ProviderItemUpserted { item },
    });
}

fn update_card(
    rt: &Arc<FondationRuntime>,
    s: &Session,
    card: &mut CardState,
    reasons: Vec<String>,
    url: &str,
    title: &str,
) {
    let key = format!("{}|{url}", reasons.join(","));
    if key == card.key {
        return;
    }
    card.key = key;
    if reasons.is_empty() {
        // The page no longer needs a person: the open card resolves.
        if let Some(prev) = card.item.take()
            && let TurnItemKind::BrowserIntervention {
                request_id,
                url,
                title,
                reasons,
                ..
            } = &prev.kind
        {
            let done = card_item(
                s,
                request_id,
                url,
                title,
                reasons.clone(),
                "resolved",
                prev.ordinal,
                Some(&prev.id),
            );
            push_card(rt, done);
        }
        return;
    }
    let ordinal = match &card.item {
        Some(prev) => prev.ordinal,
        None => {
            let st = rt.store.load_orchestrator_state().unwrap_or_default();
            *st.next_ordinal.get(&s.thread_id).unwrap_or(&2)
        }
    };
    let (rid, id) = match &card.item {
        Some(prev) => match &prev.kind {
            TurnItemKind::BrowserIntervention { request_id, .. } => {
                (request_id.clone(), Some(prev.id.clone()))
            }
            _ => (format!("brw_{}", uuid::Uuid::now_v7().simple()), None),
        },
        None => (format!("brw_{}", uuid::Uuid::now_v7().simple()), None),
    };
    let item = card_item(
        s,
        &rid,
        url,
        title,
        reasons,
        "pending",
        ordinal,
        id.as_deref(),
    );
    card.item = Some(item.clone());
    tracing::info!(tab_id = %s.tab_id, thread_id = %s.thread_id, "browser_intervention_card");
    push_card(rt, item);
}

fn spawn_watcher(rt: Arc<FondationRuntime>, s: Arc<Session>) {
    let mut rx = s.page.subscribe();
    tokio::spawn(async move {
        let mut card = CardState {
            item: None,
            key: String::new(),
        };
        let mut page_reasons: Vec<String> = vec![];
        let mut dialog_open = false;
        let mut logins = preview_login::Logins::new(Arc::clone(&rt), Arc::clone(&s));
        loop {
            let n = tokio::select! {
                n = rx.recv() => match n {
                    Ok(n) => Some(n),
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                },
                _ = logins.settled() => None,
            };
            let (url, title) = {
                let st = s.page.state.lock();
                (st.url.clone(), st.title.clone())
            };
            match n {
                None => {}
                Some(Notice::Intervention(i)) => {
                    page_reasons = i.reasons;
                    if page_reasons.iter().any(|r| r == "password") {
                        logins.page_asks(&url);
                    }
                }
                Some(Notice::Dialog(d)) => {
                    dialog_open = d.is_some();
                }
                Some(Notice::Navigated { .. } | Notice::Viewport { .. }) => {
                    upsert_tab_info(&rt, &s);
                    continue;
                }
                Some(Notice::Closed) => break,
                Some(_) => continue,
            }
            let mut reasons = page_reasons.clone();
            if !logins.by_hand(&url) {
                reasons.retain(|r| r != "password");
            }
            if dialog_open {
                reasons.push("dialog".into());
            }
            upsert_tab_info(&rt, &s);
            let (url, title) = preview_login::shown(&url, &title);
            update_card(&rt, &s, &mut card, reasons, &url, &title);
        }
    });
}

// ── MCP tools ──

fn status_for(rt: &FondationRuntime, s: Option<&Session>, thread: Option<&str>) -> Value {
    let tabs: Vec<Value> = rt
        .preview_tabs
        .lock()
        .iter()
        .filter(|t| t.headless && (thread.is_none() || t.thread_id.as_deref() == thread))
        .map(|t| {
            let c = preview_control::control_of(&t.tab_id);
            let viewers = session(&t.tab_id).map(|s| s.page.viewers()).unwrap_or(0);
            json!({
                "tabId": t.tab_id,
                "url": t.url,
                "owner": owner(&c.controller),
                "ownedByCaller": c.controller == "agent",
                "visible": viewers > 0,
            })
        })
        .collect();
    let mut out = json!({
        "available": find_browser().is_some(),
        "visible": false,
        "tabId": Value::Null,
        "url": Value::Null,
        "title": Value::Null,
        "loading": false,
        "tabs": tabs,
    });
    if let Some(s) = s {
        let st = s.page.status_json();
        let c = preview_control::control_of(&s.tab_id);
        let visible = s.page.viewers() > 0;
        out["visible"] = json!(visible);
        if !visible {
            out["notVisibleReason"] = json!(
                "No device shows this tab. The user opens it from the thread's browser button on the Mac or iPhone."
            );
        }
        out["tabId"] = json!(s.tab_id);
        for k in [
            "url",
            "title",
            "loading",
            "loadError",
            "dialog",
            "fileChooser",
            "downloads",
            "viewport",
            "intervention",
        ] {
            out[k] = st[k].clone();
        }
        out["control"] = json!({ "owner": owner(&c.controller), "ownedByCaller": c.controller == "agent", "generation": c.generation });
        out["recording"] = s.page.recording_status();
    }
    if out["available"] == json!(false) {
        out["hostSetup"] = json!({ "need": "browser", "command": INSTALL_COMMAND });
    }
    out
}

fn owner(controller: &str) -> &'static str {
    match controller {
        "agent" => "agent",
        "viewer" => "human",
        _ => "unclaimed",
    }
}

fn timeout_of(args: &Value) -> Duration {
    Duration::from_millis(
        args.get("timeoutMs")
            .and_then(Value::as_u64)
            .unwrap_or(15_000)
            .clamp(1, 60_000),
    )
}

fn recordings_dir() -> std::path::PathBuf {
    std::env::temp_dir().join("fondation-recordings")
}

/// Viewport presets (subset `PREVIEW_VIEWPORT_PRESET_IDS`, CSS px portrait).
fn preset(id: &str) -> Option<(u32, u32)> {
    Some(match id {
        "iphone-se" => (375, 667),
        "iphone-xr" => (414, 896),
        "iphone-12-pro" => (390, 844),
        "iphone-14-pro-max" => (430, 932),
        "pixel-7" => (412, 915),
        "samsung-galaxy-s8-plus" => (360, 740),
        "samsung-galaxy-s20-ultra" => (412, 915),
        "ipad-mini" => (768, 1024),
        "ipad-air" => (820, 1180),
        "ipad-pro" => (1024, 1366),
        "surface-pro-7" => (912, 1368),
        "surface-duo" => (540, 720),
        "galaxy-z-fold-5" => (344, 882),
        "asus-zenbook-fold" => (853, 1280),
        "samsung-galaxy-a51-71" => (412, 914),
        "nest-hub" => (1024, 600),
        "nest-hub-max" => (1280, 800),
        _ => return None,
    })
}

/// Every `preview_*` tool and `fondation_preview_list` / `fondation_preview_close`.
pub async fn call_tool(
    rt: &Arc<FondationRuntime>,
    tool: &str,
    args: &Value,
) -> Result<Value, String> {
    preview_login::clean(run_tool(rt, tool, args).await)
}

async fn run_tool(rt: &Arc<FondationRuntime>, tool: &str, args: &Value) -> Result<Value, String> {
    match tool {
        "preview_status" | "fondation_preview_list" => {
            let thread = thread_of(rt, args).ok();
            let s = resolve_tab(rt, args).ok();
            Ok(status_for(rt, s.as_deref(), thread.as_deref()))
        }
        "preview_open" => {
            let thread = thread_of(rt, args)?;
            let url = args
                .get("url")
                .and_then(Value::as_str)
                .unwrap_or("about:blank");
            let reuse = args
                .get("reuseExistingTab")
                .and_then(Value::as_bool)
                .unwrap_or(true);
            let existing = if reuse {
                resolve_tab(rt, args).ok().filter(|s| s.thread_id == thread)
            } else {
                None
            };
            let s = match existing {
                Some(s) => {
                    preview_control::claim_for_agent(&s.tab_id)?;
                    if url != "about:blank" {
                        s.page
                            .navigate(url, "load", Duration::from_secs(15))
                            .await?;
                    }
                    s
                }
                None => {
                    let w = args.get("width").and_then(Value::as_u64).unwrap_or(1280) as u32;
                    let h = args.get("height").and_then(Value::as_u64).unwrap_or(800) as u32;
                    let s = open_tab(rt, &thread, url, w, h).await?;
                    preview_control::claim_for_agent(&s.tab_id)?;
                    s
                }
            };
            upsert_tab_info(rt, &s);
            Ok(status_for(rt, Some(&s), Some(&thread)))
        }
        "preview_navigate" => {
            let s = resolve_tab(rt, args)?;
            preview_control::claim_for_agent(&s.tab_id)?;
            let url = match (args.get("url").and_then(Value::as_str), args.get("target")) {
                (Some(u), None) => u.to_string(),
                (None, Some(t)) if t["kind"] == "url" => {
                    t["url"].as_str().unwrap_or("").to_string()
                }
                (None, Some(t)) if t["kind"] == "environment-port" => format!(
                    "{}://127.0.0.1:{}{}",
                    t["protocol"].as_str().unwrap_or("http"),
                    t["port"].as_u64().unwrap_or(80),
                    t["path"].as_str().unwrap_or("")
                ),
                _ => return Err("Provide exactly one of url or target.".into()),
            };
            let readiness = args
                .get("readiness")
                .and_then(Value::as_str)
                .unwrap_or("load");
            s.page.navigate(&url, readiness, timeout_of(args)).await?;
            upsert_tab_info(rt, &s);
            Ok(status_for(rt, Some(&s), Some(&s.thread_id)))
        }
        "preview_snapshot" => {
            let s = resolve_tab(rt, args)?;
            let mut snap = s.page.snapshot().await?;
            // The PNG also goes to the asset store so clients can show it.
            if let Some(b64) = snap["screenshot"]["data"].as_str() {
                use base64::Engine;
                if let Ok(png) = base64::engine::general_purpose::STANDARD.decode(b64)
                    && let Ok(asset) = rt.assets.put_bytes("preview.png", "image/png", &png)
                {
                    snap["screenshot"]["url"] = json!(format!("/api/assets/{}", asset.hash_blake3));
                }
            }
            snap["tabId"] = json!(s.tab_id);
            Ok(snap)
        }
        "preview_act" => {
            let s = resolve_tab(rt, args)?;
            preview_control::claim_for_agent(&s.tab_id)?;
            let action = args
                .get("action")
                .and_then(Value::as_str)
                .ok_or("Provide action.")?;
            let secret =
                match args.get("secretRef").and_then(Value::as_str) {
                    Some(r) if action == "type" => {
                        let url = preview_login::page_address(&s.page).await?;
                        Some(crate::secret_requests::consume_ref(r, Some(&url)).map_err(
                            |code| crate::secret_requests::failure_message(code).to_string(),
                        )?)
                    }
                    Some(_) => return Err("secretRef only works with action \"type\".".into()),
                    None => None,
                };
            if action == "upload" {
                s.page.set_upload_roots(upload_roots(rt, &s.thread_id));
            }
            if let Some(v) = &secret {
                preview_login::note_typed(&s.tab_id, v);
            }
            let mut r = s.page.act(action, args, secret.as_deref()).await?;
            r["tabId"] = json!(s.tab_id);
            Ok(r)
        }
        "preview_dialog" => {
            let s = resolve_tab(rt, args)?;
            preview_control::claim_for_agent(&s.tab_id)?;
            let accept = args
                .get("accept")
                .and_then(Value::as_bool)
                .ok_or("Provide accept.")?;
            s.page
                .dialog(
                    accept,
                    args.get("promptText").and_then(Value::as_str),
                    None,
                    None,
                )
                .await
        }
        "preview_evaluate" => {
            let s = resolve_tab(rt, args)?;
            preview_control::claim_for_agent(&s.tab_id)?;
            let expr = args
                .get("expression")
                .and_then(Value::as_str)
                .ok_or("Provide expression.")?;
            if expr.len() > 64_000 {
                return Err("expression is longer than 64000 characters.".into());
            }
            let v = s
                .page
                .evaluate(
                    expr,
                    args.get("awaitPromise")
                        .and_then(Value::as_bool)
                        .unwrap_or(true),
                )
                .await?;
            Ok(json!({ "tabId": s.tab_id, "value": v }))
        }
        "preview_wait_for" => {
            let s = resolve_tab(rt, args)?;
            if args.get("selector").is_none()
                && args.get("locator").is_none()
                && args.get("text").is_none()
                && args.get("urlIncludes").is_none()
            {
                return Err("Provide at least one wait condition.".into());
            }
            s.page.wait_for(args, timeout_of(args)).await
        }
        "preview_resize" => {
            let s = resolve_tab(rt, args)?;
            preview_control::claim_for_agent(&s.tab_id)?;
            let mode = args.get("mode").and_then(Value::as_str).unwrap_or(
                if args.get("width").is_some() {
                    "freeform"
                } else {
                    "fill"
                },
            );
            let (w, h) = match mode {
                "freeform" => (
                    args.get("width")
                        .and_then(Value::as_u64)
                        .ok_or("Freeform mode requires width and height.")?
                        as u32,
                    args.get("height")
                        .and_then(Value::as_u64)
                        .ok_or("Freeform mode requires width and height.")?
                        as u32,
                ),
                "preset" => {
                    let id = args
                        .get("preset")
                        .and_then(Value::as_str)
                        .ok_or("Preset mode requires a preset.")?;
                    let (pw, ph) = preset(id).ok_or_else(|| format!("Unknown preset {id}."))?;
                    if args.get("orientation").and_then(Value::as_str) == Some("landscape") {
                        (ph, pw)
                    } else {
                        (pw, ph)
                    }
                }
                _ => (1280, 800),
            };
            let v = s.page.resize(w, h).await?;
            upsert_tab_info(rt, &s);
            let setting = match mode {
                "preset" => {
                    json!({ "_tag": "preset", "width": w, "height": h, "presetId": args["preset"] })
                }
                "freeform" => json!({ "_tag": "freeform", "width": w, "height": h }),
                _ => json!({ "_tag": "fill" }),
            };
            Ok(json!({ "tabId": s.tab_id, "setting": setting, "viewport": v }))
        }
        "preview_set_appearance" => {
            let s = resolve_tab(rt, args)?;
            let scheme = args
                .get("colorScheme")
                .or_else(|| args.get("appearance"))
                .and_then(Value::as_str)
                .unwrap_or("system");
            if !["system", "light", "dark"].contains(&scheme) {
                return Err("colorScheme must be system, light, or dark.".into());
            }
            s.page.set_color_scheme(scheme).await?;
            upsert_tab_info(rt, &s);
            Ok(json!({ "tabId": s.tab_id, "colorScheme": scheme }))
        }
        "preview_recording_start" => {
            let s = resolve_tab(rt, args)?;
            let mut r = s.page.recording_start().await?;
            r["tabId"] = json!(s.tab_id);
            Ok(r)
        }
        "preview_recording_stop" => {
            let s = resolve_tab(rt, args)?;
            let mut r = s.page.recording_stop(&recordings_dir()).await?;
            r["tabId"] = json!(s.tab_id);
            Ok(r)
        }
        "fondation_preview_close" | "preview_close" => {
            let s = resolve_tab(rt, args)?;
            close_tab(rt, &s.tab_id).await;
            Ok(json!({ "closed": true, "tabId": s.tab_id }))
        }
        other => Err(format!("unknown preview tool {other}")),
    }
}

/// Tools this module answers.
pub fn handles(tool: &str) -> bool {
    matches!(
        tool,
        "preview_status"
            | "fondation_preview_list"
            | "preview_open"
            | "preview_navigate"
            | "preview_snapshot"
            | "preview_act"
            | "preview_dialog"
            | "preview_evaluate"
            | "preview_wait_for"
            | "preview_resize"
            | "preview_set_appearance"
            | "preview_recording_start"
            | "preview_recording_stop"
            | "fondation_preview_close"
            | "preview_close"
    )
}

#[cfg(test)]
mod upload_root_tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;

    /// An agent's `upload` may read the thread's workspace and the asset store, nothing else.
    #[test]
    fn upload_roots_are_the_workspace_and_assets() {
        let dir = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
        rt.dispatch(CommandEnvelope {
            idempotency_key: "p".into(),
            command: OrchestrationCommand::CreateProject {
                project_id: "prj_a".into(),
                name: "A".into(),
                root_path: project.path().display().to_string(),
            },
        })
        .unwrap();
        rt.dispatch(CommandEnvelope {
            idempotency_key: "t".into(),
            command: OrchestrationCommand::CreateThread {
                thread_id: "thr_a".into(),
                project_id: "prj_a".into(),
                title: "A".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Supervised,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        })
        .unwrap();
        let assets_dir = rt.store.data_dir().join("assets");
        assert_eq!(
            upload_roots(&rt, "thr_a"),
            vec![assets_dir.clone(), project.path().to_path_buf()]
        );
        // Unknown thread: the asset store only.
        assert_eq!(upload_roots(&rt, "thr_nope"), vec![assets_dir.clone()]);

        let inside = project.path().join("form.pdf");
        std::fs::write(&inside, b"%PDF").unwrap();
        let home_secret = dir.path().join("id.json");
        let roots = upload_roots(&rt, "thr_a");
        assert!(
            fondation_browser::page::confine_upload_paths(&[inside.display().to_string()], &roots)
                .is_ok()
        );
        assert!(
            fondation_browser::page::confine_upload_paths(
                &[home_secret.display().to_string()],
                &roots
            )
            .is_err()
        );
    }
}
