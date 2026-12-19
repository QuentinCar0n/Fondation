//! [threads-A] Provider extension statuses (T3 OrchestrationV2ProviderSession.extensionStatuses,
//! set by Pi's `extension_ui_request` `setStatus` in provider-pi adapter.ts). Kept in RAM per thread,
//! like T3 keeps them on the live provider session: a daemon restart starts with none.

use std::collections::HashMap;
use std::sync::{Arc, OnceLock};

use axum::extract::Path;
use axum::routing::get;
use axum::{Json, Router};
use parking_lot::Mutex;
use serde::Serialize;

use crate::FondationRuntime;

/// T3 limits: 32 statuses, key 256 characters, text 4096 characters.
const MAX_STATUSES: usize = 32;
const MAX_KEY: usize = 256;
const MAX_TEXT: usize = 4096;

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ExtensionStatus {
    pub key: String,
    pub text: String,
}

fn table() -> &'static Mutex<HashMap<String, Vec<ExtensionStatus>>> {
    static T: OnceLock<Mutex<HashMap<String, Vec<ExtensionStatus>>>> = OnceLock::new();
    T.get_or_init(Default::default)
}

/// T3 PiAdapter setStatus: control characters become spaces, the text is trimmed; an empty text
/// removes the key; a new key past the limit is dropped.
pub fn apply(thread_id: &str, key: &str, raw_text: &str) {
    if key.trim().is_empty() || key.chars().count() > MAX_KEY {
        return;
    }
    let text: String = raw_text
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect::<String>()
        .trim()
        .chars()
        .take(MAX_TEXT)
        .collect();
    let mut t = table().lock();
    let list = t.entry(thread_id.to_string()).or_default();
    match list.iter().position(|s| s.key == key) {
        Some(i) if text.is_empty() => {
            list.remove(i);
        }
        Some(i) => list[i].text = text,
        None if text.is_empty() || list.len() >= MAX_STATUSES => {}
        None => list.push(ExtensionStatus {
            key: key.to_string(),
            text,
        }),
    }
    if list.is_empty() {
        t.remove(thread_id);
    }
}

/// Drops a deleted thread's statuses: they stayed in memory for the life of the daemon.
pub fn forget(thread_id: &str) {
    table().lock().remove(thread_id);
}

pub fn statuses(thread_id: &str) -> Vec<ExtensionStatus> {
    table().lock().get(thread_id).cloned().unwrap_or_default()
}

async fn api_statuses(Path(thread_id): Path<String>) -> Json<Vec<ExtensionStatus>> {
    Json(statuses(&thread_id))
}

pub fn extension_status_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route(
        "/api/threads/{thread_id}/extension-statuses",
        get(api_statuses),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forget_drops_a_thread() {
        apply("thr_forget", "k", "busy");
        assert_eq!(statuses("thr_forget").len(), 1);
        forget("thr_forget");
        assert!(table().lock().get("thr_forget").is_none());
    }

    #[test]
    fn set_status_adds_updates_and_clears_like_pi() {
        apply("t_ext", "build", "Indexing\u{7} 3 files ");
        apply("t_ext", "lint", "2 warnings");
        assert_eq!(
            statuses("t_ext"),
            vec![
                ExtensionStatus {
                    key: "build".into(),
                    text: "Indexing  3 files".into()
                },
                ExtensionStatus {
                    key: "lint".into(),
                    text: "2 warnings".into()
                },
            ]
        );
        apply("t_ext", "build", "Indexed");
        apply("t_ext", "lint", "");
        assert_eq!(
            statuses("t_ext"),
            vec![ExtensionStatus {
                key: "build".into(),
                text: "Indexed".into()
            }]
        );
        apply("t_ext", " ", "ignored");
        apply("t_ext", "new", "");
        assert_eq!(statuses("t_ext").len(), 1);
        assert!(statuses("t_other").is_empty());
    }
}
