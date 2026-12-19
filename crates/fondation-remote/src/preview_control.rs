//! Who drives a preview tab (T3 `PreviewStreamControl.controller`): the agent, this viewer, another
//! viewer, or nobody. The agent's browser tools claim a tab with `agent`; a phone or desktop viewer
//! takes it with `take` ("Take control") and hands it back with `release`. Every change bumps the
//! tab's `generation` and is broadcast, so open `/api/preview-stream` viewers update at once.
//!
//! T3 rule (`previewAutomation.ts` 839-843): while a human controls a tab, agent actions fail with
//! "A human controls this browser tab. Wait until they release control."

use std::collections::HashMap;
use std::sync::OnceLock;

use axum::extract::Path;
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use tokio::sync::broadcast;

pub const HUMAN_CONTROLS: &str =
    "A human controls this browser tab. Wait until they release control.";

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct PreviewControl {
    pub tab_id: String,
    /// "agent" | "viewer" | "unclaimed"
    pub controller: String,
    /// Viewer that holds control, when `controller` is "viewer".
    #[serde(skip_serializing_if = "Option::is_none")]
    pub viewer: Option<String>,
    pub generation: u64,
}

#[derive(Debug, Deserialize)]
pub struct ControlRequest {
    /// "take" | "release" | "agent"
    pub action: String,
    #[serde(default)]
    pub viewer: Option<String>,
}

#[derive(Default)]
struct Entry {
    controller: String,
    viewer: Option<String>,
    generation: u64,
}

fn table() -> &'static Mutex<HashMap<String, Entry>> {
    static T: OnceLock<Mutex<HashMap<String, Entry>>> = OnceLock::new();
    T.get_or_init(|| Mutex::new(HashMap::new()))
}

fn channel() -> &'static broadcast::Sender<PreviewControl> {
    static C: OnceLock<broadcast::Sender<PreviewControl>> = OnceLock::new();
    C.get_or_init(|| broadcast::channel(256).0)
}

/// Every control change, for stream viewers and timeline cards.
pub fn subscribe() -> broadcast::Receiver<PreviewControl> {
    channel().subscribe()
}

pub fn control_of(tab_id: &str) -> PreviewControl {
    let t = table().lock();
    match t.get(tab_id) {
        Some(e) if !e.controller.is_empty() => PreviewControl {
            tab_id: tab_id.into(),
            controller: e.controller.clone(),
            viewer: e.viewer.clone(),
            generation: e.generation,
        },
        other => PreviewControl {
            tab_id: tab_id.into(),
            controller: "unclaimed".into(),
            viewer: None,
            generation: other.map(|e| e.generation).unwrap_or(0),
        },
    }
}

pub fn apply(tab_id: &str, req: &ControlRequest) -> Result<PreviewControl, String> {
    let changed = {
        let mut t = table().lock();
        let e = t.entry(tab_id.to_string()).or_default();
        let before = (e.controller.clone(), e.viewer.clone());
        match req.action.as_str() {
            "take" => {
                let who = req.viewer.clone().unwrap_or_else(|| "viewer".into());
                e.controller = "viewer".into();
                e.viewer = Some(who);
            }
            "release" => {
                // Only the holder (or an anonymous caller of the REST route) releases.
                if e.controller == "viewer" && req.viewer.is_some() && e.viewer != req.viewer {
                    return Err("Another viewer has control.".into());
                }
                e.controller = String::new();
                e.viewer = None;
            }
            "agent" => {
                e.controller = "agent".into();
                e.viewer = None;
            }
            other => return Err(format!("unknown control action: {other}")),
        }
        let changed = before != (e.controller.clone(), e.viewer.clone());
        if changed {
            e.generation += 1;
        }
        changed
    };
    let c = control_of(tab_id);
    if changed {
        let _ = channel().send(c.clone());
    }
    Ok(c)
}

/// Agent tools call this before acting: refuses while a viewer controls the tab, else claims it.
pub fn claim_for_agent(tab_id: &str) -> Result<PreviewControl, String> {
    let c = control_of(tab_id);
    if c.controller == "viewer" {
        return Err(HUMAN_CONTROLS.into());
    }
    if c.controller == "agent" {
        return Ok(c);
    }
    apply(
        tab_id,
        &ControlRequest {
            action: "agent".into(),
            viewer: None,
        },
    )
}

/// A viewer disconnected: control it held goes back to nobody (T3: reconnecting drops control).
pub fn viewer_gone(tab_id: &str, viewer: &str) {
    let holds = {
        let t = table().lock();
        t.get(tab_id)
            .is_some_and(|e| e.controller == "viewer" && e.viewer.as_deref() == Some(viewer))
    };
    if holds {
        let _ = apply(
            tab_id,
            &ControlRequest {
                action: "release".into(),
                viewer: Some(viewer.into()),
            },
        );
    }
}

pub fn forget(tab_id: &str) {
    table().lock().remove(tab_id);
}

async fn api_get(Path(tab_id): Path<String>) -> Json<PreviewControl> {
    Json(control_of(&tab_id))
}

async fn api_post(
    Path(tab_id): Path<String>,
    Json(req): Json<ControlRequest>,
) -> Result<Json<PreviewControl>, (StatusCode, String)> {
    apply(&tab_id, &req)
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e))
}

pub fn preview_control_router<S: Clone + Send + Sync + 'static>() -> Router<S> {
    Router::new().route("/api/preview/{tab_id}/control", get(api_get).post(api_post))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn take_release_agent() {
        assert_eq!(control_of("t_x").controller, "unclaimed");
        apply(
            "t_x",
            &ControlRequest {
                action: "agent".into(),
                viewer: None,
            },
        )
        .unwrap();
        assert_eq!(control_of("t_x").controller, "agent");
        let c = apply(
            "t_x",
            &ControlRequest {
                action: "take".into(),
                viewer: Some("phone".into()),
            },
        )
        .unwrap();
        assert_eq!(
            (c.controller.as_str(), c.viewer.as_deref()),
            ("viewer", Some("phone"))
        );
        apply(
            "t_x",
            &ControlRequest {
                action: "release".into(),
                viewer: None,
            },
        )
        .unwrap();
        assert_eq!(control_of("t_x").controller, "unclaimed");
        assert!(
            apply(
                "t_x",
                &ControlRequest {
                    action: "steal".into(),
                    viewer: None
                }
            )
            .is_err()
        );
    }

    #[test]
    fn agent_is_refused_while_a_human_controls_then_reclaims() {
        let mut rx = subscribe();
        claim_for_agent("t_h").unwrap();
        let g0 = control_of("t_h").generation;
        apply(
            "t_h",
            &ControlRequest {
                action: "take".into(),
                viewer: Some("ios:1".into()),
            },
        )
        .unwrap();
        assert_eq!(claim_for_agent("t_h").unwrap_err(), HUMAN_CONTROLS);
        // Another viewer cannot release it.
        assert!(
            apply(
                "t_h",
                &ControlRequest {
                    action: "release".into(),
                    viewer: Some("mac:2".into())
                }
            )
            .is_err()
        );
        viewer_gone("t_h", "ios:1");
        assert_eq!(control_of("t_h").controller, "unclaimed");
        assert_eq!(claim_for_agent("t_h").unwrap().controller, "agent");
        assert!(control_of("t_h").generation >= g0 + 3);
        let mut seen = vec![];
        while let Ok(c) = rx.try_recv() {
            if c.tab_id == "t_h" {
                seen.push(c.controller);
            }
        }
        assert_eq!(seen, vec!["agent", "viewer", "unclaimed", "agent"]);
    }
}
