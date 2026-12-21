//! [threads-B] `orchestration.getNativeChildWork` (NativeChildWorkSheet "Subagent work"): a
//! read-only view of what the subagents started by a thread did. Each subagent card of the thread is
//! one child: its role, the prompt it was given (first user message of its child thread) and its steps
//! (the child thread's items). A card without a child thread (a provider-managed agent) has no
//! transcript (`steps: null`).

use std::sync::Arc;

use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use fondation_protocol::{TurnItem, TurnItemKind};
use serde::Serialize;

use crate::CoreRuntime;

/// Most steps sent per child; older ones are cut and `truncated` is set ("Earlier steps are not shown.").
pub const MAX_STEPS: usize = 40;

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct NativeToolCall {
    pub name: String,
    pub input: String,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct NativeStep {
    pub index: usize,
    /// Item type in upper snake case.
    #[serde(rename = "type")]
    pub kind: String,
    /// `DONE`, `RUNNING`, `FAILED`... or null when the item has no status.
    pub status: Option<String>,
    pub text: Option<String>,
    pub tool_calls: Vec<NativeToolCall>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct NativeChildWork {
    pub conversation_id: String,
    pub role: String,
    pub prompt: String,
    pub truncated: bool,
    pub steps: Option<Vec<NativeStep>>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct NativeChildWorkResult {
    pub children: Vec<NativeChildWork>,
}

fn step_of(index: usize, item: &TurnItem) -> Option<NativeStep> {
    let (kind, status, text, tool_calls) = match &item.kind {
        TurnItemKind::UserMessage { .. } => return None,
        TurnItemKind::AssistantMessage { text, streaming } => (
            "ASSISTANT_MESSAGE",
            Some(if *streaming { "RUNNING" } else { "DONE" }),
            Some(text.clone()),
            vec![],
        ),
        TurnItemKind::Reasoning { text, .. } => {
            ("REASONING", Some("DONE"), Some(text.clone()), vec![])
        }
        TurnItemKind::CommandExecution {
            command, exit_code, ..
        } => (
            "COMMAND_EXECUTION",
            Some(match exit_code {
                None => "RUNNING",
                Some(0) => "DONE",
                Some(_) => "FAILED",
            }),
            None,
            vec![NativeToolCall {
                name: "shell".into(),
                input: command.clone(),
            }],
        ),
        TurnItemKind::FileChange { .. } => ("FILE_CHANGE", Some("DONE"), None, vec![]),
        TurnItemKind::Error { message, .. } => {
            ("ERROR", Some("FAILED"), Some(message.clone()), vec![])
        }
        _ => return None,
    };
    Some(NativeStep {
        index,
        kind: kind.into(),
        status: status.map(String::from),
        text,
        tool_calls,
    })
}

/// Children of a thread from its items; `child_items` reads a child thread's items (None when it
/// does not exist).
pub fn build(
    items: &[TurnItem],
    child_items: impl Fn(&str) -> Option<Vec<TurnItem>>,
) -> NativeChildWorkResult {
    let mut children = Vec::new();
    for item in items {
        let TurnItemKind::Subagent {
            subagent_id,
            role,
            child_thread_id,
            ..
        } = &item.kind
        else {
            continue;
        };
        let child = child_thread_id.as_deref().and_then(&child_items);
        let prompt = child
            .as_ref()
            .and_then(|its| {
                its.iter().find_map(|i| match &i.kind {
                    TurnItemKind::UserMessage { text, .. } => Some(text.clone()),
                    _ => None,
                })
            })
            .unwrap_or_default();
        let (steps, truncated) = match child {
            None => (None, false),
            Some(its) => {
                let all: Vec<NativeStep> = its
                    .iter()
                    .enumerate()
                    .filter_map(|(i, it)| step_of(i, it))
                    .collect();
                let cut = all.len().saturating_sub(MAX_STEPS);
                (Some(all[cut..].to_vec()), cut > 0)
            }
        };
        children.push(NativeChildWork {
            conversation_id: child_thread_id
                .clone()
                .unwrap_or_else(|| subagent_id.clone()),
            role: role.clone(),
            prompt,
            truncated,
            steps,
        });
    }
    NativeChildWorkResult { children }
}

pub async fn api_native_child_work(
    State(rt): State<Arc<CoreRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<NativeChildWorkResult>, (StatusCode, String)> {
    rt.store
        .get_thread_page(&thread_id, None, 1)
        .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?;
    // Every item (C13: a page is capped at 200).
    let items = rt
        .store
        .load_items(&thread_id, None)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let store = rt.store.clone();
    Ok(Json(build(&items, |id| store.load_items(id, None).ok())))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(thread: &str, kind: TurnItemKind) -> TurnItem {
        TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: thread.into(),
            run_id: "run_1".into(),
            ordinal: 0,
            created_at_ms: 1,
            updated_at_ms: 1,
            kind,
        }
    }

    fn sub(child: Option<&str>, role: &str) -> TurnItem {
        item(
            "thr_parent",
            TurnItemKind::Subagent {
                subagent_id: "sub_1".into(),
                role: role.into(),
                child_thread_id: child.map(String::from),
                status: "running".into(),
                title: None,
                started_at_ms: None,
                ended_at_ms: None,
                pending_request_kind: None,
            },
        )
    }

    #[test]
    fn provider_managed_agent_has_no_transcript() {
        let r = build(&[sub(None, "Explore")], |_| None);
        assert_eq!(r.children.len(), 1);
        assert_eq!(r.children[0].role, "Explore");
        assert_eq!(r.children[0].steps, None);
        assert_eq!(r.children[0].conversation_id, "sub_1");
    }

    #[test]
    fn child_thread_gives_prompt_and_steps() {
        let child = vec![
            item(
                "thr_c",
                TurnItemKind::UserMessage {
                    text: "Scan the logs".into(),
                    attachments: vec![],
                    is_steer: false,
                    sender: None,
                },
            ),
            item(
                "thr_c",
                TurnItemKind::AssistantMessage {
                    text: "Found 3 errors".into(),
                    streaming: false,
                },
            ),
        ];
        let r = build(&[sub(Some("thr_c"), "Reviewer")], |id| {
            (id == "thr_c").then(|| child.clone())
        });
        let c = &r.children[0];
        assert_eq!(c.prompt, "Scan the logs");
        let steps = c.steps.as_ref().unwrap();
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].kind, "ASSISTANT_MESSAGE");
        assert_eq!(steps[0].status.as_deref(), Some("DONE"));
        assert!(!c.truncated);
    }

    #[test]
    fn long_transcripts_are_cut() {
        let child: Vec<TurnItem> = (0..MAX_STEPS + 5)
            .map(|i| {
                item(
                    "thr_c",
                    TurnItemKind::AssistantMessage {
                        text: format!("step {i}"),
                        streaming: false,
                    },
                )
            })
            .collect();
        let r = build(&[sub(Some("thr_c"), "Worker")], |_| Some(child.clone()));
        assert!(r.children[0].truncated);
        assert_eq!(r.children[0].steps.as_ref().unwrap().len(), MAX_STEPS);
    }

    #[test]
    fn thread_without_subagents_has_no_children() {
        let r = build(
            &[item(
                "thr_parent",
                TurnItemKind::AssistantMessage {
                    text: "hi".into(),
                    streaming: false,
                },
            )],
            |_| None,
        );
        assert!(r.children.is_empty());
    }
}
