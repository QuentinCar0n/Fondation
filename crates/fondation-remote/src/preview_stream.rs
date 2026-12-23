//! `/api/preview-stream`: the server browser streamed to a phone or Mac. Protocol:
//!
//! - `GET /api/preview-stream/ws?threadId&tabId&maxWidth&maxHeight[&interactive=false][&paused=true][&viewer=]`
//!   Binary messages are JPEG frames; the client answers each with `{"type":"ack"}`. Text messages:
//!   `frameCapSupported`, `viewport`, `control`, `fileChooser`/`fileChooserClosed`,
//!   `selectMenu`/`selectMenuClosed`, `download`, `popup`, `probe`, `unavailable`, `hostSetup`.
//!   Close codes: 4404 tab gone, 4500 browser unavailable.
//! - `POST /api/preview-stream/upload?threadId&tabId&chooser=` multipart `file` parts (empty cancels).
//! - `GET /api/preview-stream/download?threadId&tabId&id=`.
//!
//! The route sits on the daemon router, so Fondation Connect carries it like every other route.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use axum::Router;
use axum::body::Body;
use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Multipart, Query};
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use fondation_browser::page::{Frame, Notice};
use serde_json::{Value, json};

use crate::preview_browser::{self, Session};
use crate::preview_control::{self, ControlRequest, PreviewControl};

pub const CLOSE_GONE: u16 = 4404;
pub const CLOSE_UNAVAILABLE: u16 = 4500;

fn controller_for(c: &PreviewControl, me: &str) -> &'static str {
    match c.controller.as_str() {
        "agent" => "agent",
        "viewer" if c.viewer.as_deref() == Some(me) => "you",
        "viewer" => "another-viewer",
        _ => "unclaimed",
    }
}

fn control_message(s: &Session, me: &str, interactive: bool) -> String {
    let c = preview_control::control_of(&s.tab_id);
    let dialog = s.page.state.lock().dialog.clone();
    json!({
        "type": "control",
        "canOperate": interactive,
        "controller": controller_for(&c, me),
        "generation": c.generation,
        "dialog": dialog,
    })
    .to_string()
}

async fn ws_route(ws: WebSocketUpgrade, Query(q): Query<HashMap<String, String>>) -> Response {
    let mut cfg = ws.max_message_size(16 << 20);
    cfg = cfg.max_frame_size(16 << 20);
    cfg.on_upgrade(move |socket| serve(socket, q))
}

async fn close_with(mut socket: WebSocket, code: u16, reason: String) {
    let _ = socket
        .send(Message::Close(Some(CloseFrame {
            code,
            reason: reason.chars().take(120).collect::<String>().into(),
        })))
        .await;
}

async fn serve(mut socket: WebSocket, q: HashMap<String, String>) {
    let tab_id = q.get("tabId").cloned().unwrap_or_default();
    let max_w = q
        .get("maxWidth")
        .and_then(|v| v.parse().ok())
        .unwrap_or(1280u32)
        .clamp(64, 3840);
    let max_h = q
        .get("maxHeight")
        .and_then(|v| v.parse().ok())
        .unwrap_or(1280u32)
        .clamp(64, 3840);
    let interactive = q.get("interactive").map(String::as_str) != Some("false");
    let mut paused = q.get("paused").map(String::as_str) == Some("true");
    let me = q
        .get("viewer")
        .cloned()
        .unwrap_or_else(|| format!("viewer_{}", uuid::Uuid::new_v4().simple()));

    let Some(s) = preview_browser::session(&tab_id) else {
        if fondation_browser::find_browser().is_none() {
            let reason = preview_browser::unavailable_message();
            let _ = socket
                .send(Message::Text(
                    json!({ "type": "unavailable", "message": reason })
                        .to_string()
                        .into(),
                ))
                .await;
            close_with(socket, CLOSE_UNAVAILABLE, reason).await;
        } else {
            close_with(socket, CLOSE_GONE, "tab gone".into()).await;
        }
        return;
    };

    let mut notices = s.page.subscribe();
    let mut controls = preview_control::subscribe();
    s.page.attach_viewer(max_w, max_h).await;

    let mut send_text = Vec::new();
    send_text.push(json!({ "type": "frameCapSupported" }).to_string());
    {
        let st = s.page.state.lock();
        send_text.push(
            json!({ "type": "viewport", "width": st.width, "height": st.height }).to_string(),
        );
        if let Some(fc) = &st.file_chooser {
            send_text.push(json!({ "type": "fileChooser", "id": fc.id, "multiple": fc.multiple, "accept": fc.accept }).to_string());
        }
    }
    send_text.push(control_message(&s, &me, interactive));
    for t in send_text {
        if socket.send(Message::Text(t.into())).await.is_err() {
            s.page.detach_viewer().await;
            return;
        }
    }

    let mut awaiting_ack = false;
    let mut pending: Option<Frame> = s.page.last_frame();
    let mut offered_menu: Option<String> = None;

    // First picture right away.
    if !paused
        && let Some(f) = pending.take()
        && socket
            .send(Message::Binary(f.jpeg.as_ref().clone().into()))
            .await
            .is_ok()
    {
        awaiting_ack = true;
    }

    loop {
        tokio::select! {
            msg = socket.recv() => {
                let Some(Ok(msg)) = msg else { break };
                let text = match msg {
                    Message::Text(t) => t.to_string(),
                    Message::Close(_) => break,
                    _ => continue,
                };
                let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
                let kind = v["type"].as_str().unwrap_or("");
                match kind {
                    "ack" => {
                        awaiting_ack = false;
                        if !paused
                            && let Some(f) = pending.take() {
                                if socket.send(Message::Binary(f.jpeg.as_ref().clone().into())).await.is_err() { break }
                                awaiting_ack = true;
                            }
                        continue;
                    }
                    "pause" => { paused = true; continue; }
                    "resume" => {
                        paused = false;
                        let f = pending.take().or_else(|| s.page.last_frame());
                        if let Some(f) = f {
                            if socket.send(Message::Binary(f.jpeg.as_ref().clone().into())).await.is_err() { break }
                            awaiting_ack = true;
                        }
                        continue;
                    }
                    "frameCap" => {
                        let w = v["maxWidth"].as_u64().unwrap_or(max_w as u64) as u32;
                        let h = v["maxHeight"].as_u64().unwrap_or(max_h as u64) as u32;
                        s.page.set_frame_cap(w.clamp(64, 3840), h.clamp(64, 3840)).await;
                        continue;
                    }
                    // EXTRA Fondation: the panel's size in CSS points and its backing scale. The tab
                    // fills the panel like a real browser pane (no fixed 1280 viewport scaled down,
                    // no scrollbars from a page wider than the panel) and frames come at device pixels.
                    "viewerSize" if interactive => {
                        let w = v["width"].as_f64().unwrap_or(0.0).round() as u32;
                        let h = v["height"].as_f64().unwrap_or(0.0).round() as u32;
                        let scale = v["deviceScaleFactor"].as_f64().unwrap_or(1.0);
                        if w >= 64 && h >= 64 {
                            let _ = s.page.fit_viewer(w, h, scale).await;
                        }
                        continue;
                    }
                    _ => {}
                }
                if !interactive {
                    continue;
                }
                let c = preview_control::control_of(&s.tab_id);
                if kind == "takeControl" {
                    if controller_for(&c, &me) != "another-viewer" {
                        let _ = preview_control::apply(&s.tab_id, &ControlRequest { action: "take".into(), viewer: Some(me.clone()) });
                    }
                    continue;
                }
                // Page input needs control.
                if controller_for(&c, &me) != "you" {
                    continue;
                }
                let reply = handle_input(&s, kind, &v, &mut offered_menu).await;
                if let Some(r) = reply
                    && socket.send(Message::Text(r.into())).await.is_err() { break }
            }
            n = notices.recv() => {
                let n = match n {
                    Ok(n) => n,
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                };
                let out: Option<Message> = match n {
                    Notice::Frame(f) => {
                        if paused || awaiting_ack {
                            pending = Some(f);
                            None
                        } else {
                            awaiting_ack = true;
                            Some(Message::Binary(f.jpeg.as_ref().clone().into()))
                        }
                    }
                    Notice::Viewport { width, height } => Some(Message::Text(json!({ "type": "viewport", "width": width, "height": height, "deviceScaleFactor": s.page.device_scale_factor() }).to_string().into())),
                    Notice::Dialog(_) => Some(Message::Text(control_message(&s, &me, interactive).into())),
                    Notice::FileChooser(Some(fc)) => Some(Message::Text(json!({ "type": "fileChooser", "id": fc.id, "multiple": fc.multiple, "accept": fc.accept }).to_string().into())),
                    Notice::FileChooser(None) => Some(Message::Text(json!({ "type": "fileChooserClosed", "id": "*" }).to_string().into())),
                    Notice::SelectMenu(Some(m)) => {
                        // Only the controlling viewer gets the menu.
                        let c = preview_control::control_of(&s.tab_id);
                        if controller_for(&c, &me) == "you" {
                            offered_menu = Some(m.id.clone());
                            Some(Message::Text(json!({ "type": "selectMenu", "id": m.id, "options": m.options, "selectedIndex": m.selected_index, "x": m.x, "y": m.y, "width": m.width, "height": m.height }).to_string().into()))
                        } else { None }
                    }
                    Notice::SelectMenu(None) => offered_menu.take().map(|id| Message::Text(json!({ "type": "selectMenuClosed", "id": id }).to_string().into())),
                    Notice::Download(d) => Some(Message::Text(download_message(&d).to_string().into())),
                    Notice::Popup { target_id, .. } => Some(Message::Text(json!({ "type": "popup", "tabId": target_id }).to_string().into())),
                    Notice::Closed => {
                        let _ = socket.send(Message::Close(Some(CloseFrame { code: CLOSE_GONE, reason: "tab closed".into() }))).await;
                        break;
                    }
                    Notice::Navigated { .. } | Notice::Intervention(_) => None,
                };
                if let Some(m) = out
                    && socket.send(m).await.is_err() { break }
            }
            c = controls.recv() => {
                match c {
                    Ok(c) if c.tab_id == s.tab_id => {
                        if socket.send(Message::Text(control_message(&s, &me, interactive).into())).await.is_err() { break }
                    }
                    Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                    Err(_) => break,
                }
            }
        }
    }
    preview_control::viewer_gone(&s.tab_id, &me);
    s.page.detach_viewer().await;
}

async fn handle_input(
    s: &Session,
    kind: &str,
    v: &Value,
    offered_menu: &mut Option<String>,
) -> Option<String> {
    let p = &s.page;
    let f = |k: &str| v[k].as_f64().unwrap_or(0.0);
    let i = |k: &str| v[k].as_i64().unwrap_or(0);
    let res: Result<Option<String>, String> = async {
        match kind {
            "releaseControl" => {
                preview_control::apply(
                    &s.tab_id,
                    &ControlRequest {
                        action: "release".into(),
                        viewer: None,
                    },
                )?;
                Ok(None)
            }
            "mouse" => {
                let t = match v["action"].as_str() {
                    Some("down") => "mousePressed",
                    Some("up") => "mouseReleased",
                    _ => "mouseMoved",
                };
                p.mouse(
                    t,
                    f("x"),
                    f("y"),
                    v["button"].as_str().unwrap_or("none"),
                    i("buttons"),
                    i("clickCount"),
                    i("modifiers"),
                )
                .await?;
                Ok(None)
            }
            "wheel" => {
                p.wheel(f("x"), f("y"), f("deltaX"), f("deltaY"), i("modifiers"))
                    .await?;
                Ok(None)
            }
            "key" => {
                p.key(
                    v["action"].as_str() == Some("down"),
                    v["key"].as_str().unwrap_or(""),
                    v["code"].as_str().unwrap_or(""),
                    v["keyCode"].as_i64(),
                    v["text"].as_str(),
                    i("modifiers"),
                )
                .await?;
                Ok(None)
            }
            "text" => {
                p.insert_text(v["text"].as_str().unwrap_or("")).await?;
                Ok(None)
            }
            "dialog" => {
                p.dialog(
                    v["accept"].as_bool().unwrap_or(false),
                    v["promptText"].as_str(),
                    v["username"].as_str(),
                    v["password"].as_str(),
                )
                .await?;
                Ok(None)
            }
            "viewport" => {
                let st = &v["setting"];
                let (w, h) = match st["_tag"].as_str() {
                    Some("fill") => (
                        v["width"].as_u64().unwrap_or(1280) as u32,
                        v["height"].as_u64().unwrap_or(800) as u32,
                    ),
                    _ => (
                        st["width"].as_u64().unwrap_or(1280) as u32,
                        st["height"].as_u64().unwrap_or(800) as u32,
                    ),
                };
                p.resize(w, h).await?;
                Ok(None)
            }
            "resize" => {
                p.resize(
                    v["width"].as_u64().unwrap_or(1280) as u32,
                    v["height"].as_u64().unwrap_or(800) as u32,
                )
                .await?;
                Ok(None)
            }
            "navigate" => {
                p.navigate(
                    v["url"].as_str().unwrap_or(""),
                    "none",
                    std::time::Duration::from_secs(1),
                )
                .await?;
                Ok(None)
            }
            "history" => {
                p.history(v["delta"].as_i64().unwrap_or(-1)).await?;
                Ok(None)
            }
            "reload" => {
                p.reload(v["ignoreCache"].as_bool().unwrap_or(false))
                    .await?;
                Ok(None)
            }
            "stopLoading" => {
                p.stop_loading().await?;
                Ok(None)
            }
            "probe" => {
                let editable = p.probe(f("x"), f("y")).await.unwrap_or(false);
                Ok(Some(
                    json!({ "type": "probe", "x": f("x"), "y": f("y"), "editable": editable })
                        .to_string(),
                ))
            }
            "selectMenu" => {
                let id = v["id"].as_str().unwrap_or("");
                if offered_menu.as_deref() == Some(id) {
                    *offered_menu = None;
                    p.answer_select(id, i("index")).await?;
                }
                Ok(None)
            }
            _ => Ok(None),
        }
    }
    .await;
    match res {
        Ok(r) => r,
        Err(e) => {
            tracing::debug!(error = %e, kind, "preview_stream_input_failed");
            None
        }
    }
}

/// Where an uploaded file goes in `dir`: under its own name, which must stay in that folder.
fn upload_path(dir: &Path, name: &str) -> Result<PathBuf, ()> {
    let name = name.replace(['/', '\\'], "_");
    let name = if name.is_empty() { "file" } else { &name };
    let plain = fondation_platform::drive_path::is_plain_name(name);
    plain.then(|| dir.join(name)).ok_or(())
}

async fn upload_route(Query(q): Query<HashMap<String, String>>, mut form: Multipart) -> Response {
    let tab_id = q.get("tabId").cloned().unwrap_or_default();
    let Some(s) = preview_browser::session(&tab_id) else {
        return (StatusCode::NOT_FOUND, "This tab is gone.").into_response();
    };
    let chooser = q.get("chooser").cloned().unwrap_or_default();
    let open = s
        .page
        .state
        .lock()
        .file_chooser
        .as_ref()
        .map(|f| f.id.clone());
    if open.as_deref() != Some(chooser.as_str()) {
        return (StatusCode::CONFLICT, "The page's file picker is closed.").into_response();
    }
    let dir = match tempfile::Builder::new()
        .prefix("fondation-upload-")
        .tempdir()
    {
        Ok(d) => d.keep(),
        Err(e) => return (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    };
    let mut paths = Vec::new();
    while let Ok(Some(field)) = form.next_field().await {
        if field.name() != Some("file") {
            continue;
        }
        let name = field.file_name().unwrap_or("file").to_string();
        let Ok(path) = upload_path(&dir, &name) else {
            return (StatusCode::BAD_REQUEST, "This file name cannot be used.").into_response();
        };
        let Ok(bytes) = field.bytes().await else {
            return (StatusCode::BAD_REQUEST, "The upload was refused.").into_response();
        };
        if std::fs::write(&path, &bytes).is_err() {
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                "Could not store the file.",
            )
                .into_response();
        }
        paths.push(path.display().to_string());
    }
    let res = if paths.is_empty() {
        s.page.cancel_file_chooser().await
    } else {
        s.page.upload(&paths, None).await
    };
    match res {
        Ok(()) => StatusCode::NO_CONTENT.into_response(),
        Err(e) => (StatusCode::BAD_REQUEST, e).into_response(),
    }
}

/// `download` notice for viewers. `url` lets a viewer say where the file came from
/// .
fn download_message(d: &fondation_browser::page::DownloadInfo) -> Value {
    json!({ "type": "download", "id": d.id, "fileName": d.file_name, "sizeBytes": d.size_bytes, "url": d.url })
}

async fn download_route(Query(q): Query<HashMap<String, String>>) -> Response {
    let tab_id = q.get("tabId").cloned().unwrap_or_default();
    let id = q.get("id").cloned().unwrap_or_default();
    let Some(s) = preview_browser::session(&tab_id) else {
        return (StatusCode::NOT_FOUND, "This tab is gone.").into_response();
    };
    let d = s
        .page
        .state
        .lock()
        .downloads
        .iter()
        .find(|d| d.id == id)
        .cloned();
    let Some(d) = d else {
        return (StatusCode::NOT_FOUND, "Unknown download.").into_response();
    };
    match std::fs::read(&d.path) {
        Ok(bytes) => Response::builder()
            .header(header::CONTENT_TYPE, "application/octet-stream")
            .header(
                header::CONTENT_DISPOSITION,
                format!("attachment; filename=\"{}\"", d.file_name.replace('"', "")),
            )
            .body(Body::from(bytes))
            .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response()),
        Err(_) => (StatusCode::NOT_FOUND, "The file is gone.").into_response(),
    }
}

pub fn preview_stream_router<S: Clone + Send + Sync + 'static>() -> Router<S> {
    Router::new()
        .route("/api/preview-stream/ws", get(ws_route))
        .route("/api/preview-stream/upload", post(upload_route))
        .route("/api/preview-stream/download", get(download_route))
        .route(
            "/api/preview-stream/interventions",
            // Long polled (`?wait=` + `If-None-Match`, see `long_poll`); sorted so the `ETag`
            // does not depend on the map's order.
            get(
                |headers: axum::http::HeaderMap,
                 axum::extract::Query(wait): axum::extract::Query<crate::long_poll::WaitQuery>| async move {
                    crate::long_poll::respond(&headers, &wait, || {
                        let mut list = preview_browser::pending_interventions();
                        list.sort_by(|a, b| a["request_id"].as_str().cmp(&b["request_id"].as_str()));
                        list
                    })
                    .await
                },
            ),
        )
}

#[cfg(test)]
mod tests {
    use super::*;

    /// An uploaded file stays in its temporary folder: `C:api-token` would land in the daemon's
    /// current folder, its data folder.
    #[test]
    fn an_uploaded_file_stays_in_its_folder() {
        let dir = tempfile::tempdir().unwrap();
        let at = |name: &str| upload_path(dir.path(), name);
        assert_eq!(at("photo 1.png"), Ok(dir.path().join("photo 1.png")));
        assert_eq!(at("a/b\\c"), Ok(dir.path().join("a_b_c")));
        assert_eq!(at(""), Ok(dir.path().join("file")));
        assert!(at("..").is_err());
        #[cfg(windows)]
        for name in ["C:api-token", "C:x", "x:stream", "NUL"] {
            assert!(at(name).is_err(), "{name}");
        }
    }

    #[test]
    fn download_notice_names_its_source() {
        let d = fondation_browser::page::DownloadInfo {
            id: "dl1".into(),
            file_name: "report.pdf".into(),
            path: "/tmp/x/report.pdf".into(),
            size_bytes: 42,
            url: "https://example.com/files/report.pdf".into(),
            completed_at: "2026-12-14T10:00:00Z".into(),
        };
        let m = download_message(&d);
        assert_eq!(m["type"], "download");
        assert_eq!(m["fileName"], "report.pdf");
        assert_eq!(m["url"], "https://example.com/files/report.pdf");
        // The local path stays on the server.
        assert!(m.get("path").is_none());
    }
}
