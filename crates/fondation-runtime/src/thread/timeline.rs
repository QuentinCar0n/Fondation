//! Actions de la timeline : "Edit from here" (retour au checkpoint qui précède un
//! message utilisateur, troncature de la conversation à partir de ce message, avec ou sans
//! restauration des fichiers).
//!
//! Le fork depuis une réponse passe par la commande existante `fork_thread` (`up_to_ordinal`).
//! Dans les deux cas la session native du provider est oubliée : le tour suivant repart d'une
//! session neuve, à laquelle on rejoue la conversation conservée (`take_replay_context`).

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::{
    AssetRef, CommandEnvelope, OrchestrationCommand, QueuedSender, TurnItem, TurnItemKind,
};
use fondation_store::FondationStore;
use serde::{Deserialize, Serialize};

use crate::{CoreRuntime, now_ms};

type ApiError = (StatusCode, String);

/// Taille maximale de la conversation rejouée à une session neuve (on garde la fin).
const REPLAY_CONTEXT_MAX_CHARS: usize = 24_000;

pub fn timeline_router(rt: Arc<CoreRuntime>) -> Router {
    Router::new()
        .route(
            "/api/threads/{thread_id}/edit-from-here",
            post(api_edit_from_here),
        )
        .with_state(rt)
}

#[derive(Debug, Deserialize)]
pub struct EditFromHereRequest {
    /// Ordinal du message utilisateur à réécrire.
    pub ordinal: u64,
    /// `true` : restaure aussi les fichiers au checkpoint précédent.
    #[serde(default)]
    pub revert_files: bool,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct EditFromHereResponse {
    /// Checkpoint capturé juste avant ce message (fin du tour précédent), s'il existe.
    pub checkpoint_id: Option<String>,
    /// Texte du message utilisateur, à remettre dans le composer.
    pub text: Option<String>,
    /// Pièces jointes du message, à remettre dans le composer.
    pub attachments: Vec<AssetRef>,
    /// Les fichiers ont été restaurés.
    pub reverted: bool,
    /// La timeline a été tronquée à partir de ce message (inclus).
    pub truncated: bool,
    /// Nombre d'éléments retirés de la timeline.
    pub removed_items: u64,
}

/// Dernier checkpoint réel (git_ref != "none") dont l'ordinal précède `ordinal`.
pub fn checkpoint_before(items: &[TurnItem], ordinal: u64) -> Option<String> {
    items
        .iter()
        .filter(|i| i.ordinal < ordinal)
        .filter_map(|i| match &i.kind {
            TurnItemKind::Checkpoint {
                checkpoint_id,
                git_ref,
                ..
            } if git_ref != "none" => Some((i.ordinal, checkpoint_id.clone())),
            _ => None,
        })
        .max_by_key(|(o, _)| *o)
        .map(|(_, id)| id)
}

/// Clé kv qui signale qu'une session neuve doit recevoir la conversation conservée.
pub fn context_replay_key(thread_id: &str) -> String {
    format!("context_replay:{thread_id}")
}

/// Marque `thread_id` : son prochain tour (session neuve) recevra la conversation conservée.
pub fn mark_context_replay(store: &FondationStore, thread_id: &str) {
    let _ = store.put_kv(
        &context_replay_key(thread_id),
        &serde_json::json!(true),
        now_ms(),
    );
}

/// Who sent a message the person did not type, as the agent reads it. No name: a title is text of
/// another chat.
pub fn author(sender: &QueuedSender) -> &'static str {
    match sender.attribution.as_str() {
        "agent" => "the agent of another chat",
        "automation" => "an automation",
        "guest" => "a guest of this chat",
        _ => "Fondation",
    }
}

/// Texte rejoué à une session neuve : messages utilisateur et réponses, hors tour `run_id`.
pub fn build_replay_context(items: &[TurnItem], run_id: &str) -> Option<String> {
    let mut lines: Vec<String> = Vec::new();
    for i in items.iter().filter(|i| i.run_id != run_id) {
        match &i.kind {
            TurnItemKind::UserMessage { text, sender, .. } if !text.trim().is_empty() => {
                let by = sender
                    .as_ref()
                    .map_or("User".into(), |s| format!("Message from {}", author(s)));
                lines.push(format!("{by}: {}", text.trim()));
            }
            TurnItemKind::AssistantMessage { text, .. } if !text.trim().is_empty() => {
                lines.push(format!("Assistant: {}", text.trim()));
            }
            _ => {}
        }
    }
    if lines.is_empty() {
        return None;
    }
    let mut body = lines.join("\n\n");
    if body.chars().count() > REPLAY_CONTEXT_MAX_CHARS {
        let skip = body.chars().count() - REPLAY_CONTEXT_MAX_CHARS;
        body = format!("[…]\n{}", body.chars().skip(skip).collect::<String>());
    }
    Some(format!(
        "Conversation so far in this thread (replayed because the session was rewound or forked):\n\n{body}\n\n---\nNew message:"
    ))
}

/// Marks `thread_id` after a provider switch: its next turn (fresh session on the new provider)
/// gets the handoff note and the conversation so far. The mark holds the note.
pub fn mark_handoff_replay(store: &FondationStore, thread_id: &str, summary: &str) {
    let _ = store.put_kv(
        &context_replay_key(thread_id),
        &serde_json::json!(summary),
        now_ms(),
    );
}

/// Si `thread_id` est marqué (troncature ou fork), consomme la marque et renvoie la
/// conversation conservée à donner à la session neuve. A provider switch mark (its handoff note)
/// gives the handoff context instead.
pub fn take_replay_context(
    store: &FondationStore,
    thread_id: &str,
    run_id: &str,
) -> Option<String> {
    let key = context_replay_key(thread_id);
    let mark = store.get_kv(&key).ok().flatten()?;
    let _ = store.delete_kv(&key);
    let items = load_all_items(store, thread_id).ok()?;
    match mark.as_str() {
        Some(summary) => Some(build_handoff_context(&items, run_id, summary)),
        None => build_replay_context(&items, run_id),
    }
}

/// Reason line of the conversation replayed to the new provider after a switch.
const REPLAY_REASON_HANDOFF: &str =
    "(handed off from the previous provider: its session does not carry over)";

/// Most files listed in a handoff context.
const HANDOFF_MAX_FILES: usize = 40;

/// Context given to the fresh session of the provider a thread switched to (ContextHandoff:
/// summary, conversation, files changed): the handoff note, then the conversation so far without
/// the current run, then the files the thread changed. Never empty: the note stays.
pub fn build_handoff_context(items: &[TurnItem], run_id: &str, summary: &str) -> String {
    let mut out = summary.trim().to_string();
    if let Some(conv) = build_replay_context(items, run_id) {
        out.push_str("\n\n");
        out.push_str(&conv.replacen(REPLAY_REASON_REWOUND, REPLAY_REASON_HANDOFF, 1));
        // The "New message:" footer of the replay closes the context.
        return insert_files_before_footer(out, items, run_id);
    }
    let files = changed_files(items, run_id);
    if !files.is_empty() {
        out.push_str("\n\nFiles changed in this thread so far:\n");
        out.push_str(&files);
    }
    out.push_str("\n\n---\nNew message:");
    out
}

fn changed_files(items: &[TurnItem], run_id: &str) -> String {
    let mut seen: Vec<&str> = Vec::new();
    for i in items.iter().filter(|i| i.run_id != run_id) {
        if let TurnItemKind::FileChange { path, .. } = &i.kind
            && !path.is_empty()
            && !seen.contains(&path.as_str())
        {
            seen.push(path);
        }
    }
    let extra = seen.len().saturating_sub(HANDOFF_MAX_FILES);
    let mut lines: Vec<String> = seen
        .iter()
        .take(HANDOFF_MAX_FILES)
        .map(|p| format!("- {p}"))
        .collect();
    if extra > 0 {
        lines.push(format!("- … and {extra} more"));
    }
    lines.join("\n")
}

fn insert_files_before_footer(text: String, items: &[TurnItem], run_id: &str) -> String {
    let files = changed_files(items, run_id);
    const FOOTER: &str = "\n\n---\nNew message:";
    match (files.is_empty(), text.strip_suffix(FOOTER)) {
        (false, Some(head)) => {
            format!("{head}\n\nFiles changed in this thread so far:\n{files}{FOOTER}")
        }
        _ => text,
    }
}

/// Handoff context of a turn that switched provider: consumes the replay mark (the switch set
/// it) and gives the new provider the note plus the conversation so far.
pub fn take_handoff_context(
    store: &FondationStore,
    thread_id: &str,
    run_id: &str,
    summary: &str,
) -> String {
    let _ = store.delete_kv(&context_replay_key(thread_id));
    match load_all_items(store, thread_id) {
        Ok(items) => build_handoff_context(&items, run_id, summary),
        Err(_) => summary.to_string(),
    }
}

/// Reason line of [`build_replay_context`], swapped by [`lost_session_context`].
const REPLAY_REASON_REWOUND: &str = "(replayed because the session was rewound or forked)";

/// Conversation of `thread_id` for a fresh session that replaces a lost native session (its
/// transcript is gone, or it was made under another account), without the current run.
pub fn lost_session_context(
    store: &FondationStore,
    thread_id: &str,
    run_id: &str,
) -> Option<String> {
    let _ = store.delete_kv(&context_replay_key(thread_id));
    lost_session_context_for(store, thread_id, run_id)
}

/// Same text as [`lost_session_context`], without consuming the replay mark: built while a turn
/// runs, when the provider refuses to resume a session that looked resumable.
pub fn lost_session_context_for(
    store: &FondationStore,
    thread_id: &str,
    run_id: &str,
) -> Option<String> {
    let items = load_all_items(store, thread_id).ok()?;
    build_replay_context(&items, run_id).map(|c| {
        c.replacen(
            REPLAY_REASON_REWOUND,
            "(replayed because the previous agent session could not be resumed)",
            1,
        )
    })
}

pub fn load_all_items(store: &FondationStore, thread_id: &str) -> Result<Vec<TurnItem>, String> {
    // One query, oldest first (C12: pages of 200 prepended one by one were quadratic).
    store.load_items(thread_id, None).map_err(|e| e.to_string())
}

/// Charge toute la timeline jusqu'à `ordinal` inclus (pages de 200, du plus récent au plus ancien).
fn load_items_up_to(
    rt: &CoreRuntime,
    thread_id: &str,
    ordinal: u64,
) -> Result<Vec<TurnItem>, ApiError> {
    rt.store
        .get_thread_page(thread_id, None, 1)
        .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?;
    rt.store
        .load_items(thread_id, Some(ordinal))
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

/// Traduit une erreur de l'orchestrateur en statut HTTP.
fn dispatch_error(e: String) -> ApiError {
    let status = if e.starts_with("thread is busy") {
        StatusCode::CONFLICT
    } else if e.starts_with("thread not found") {
        StatusCode::NOT_FOUND
    } else if e.starts_with("invalid ordinal") {
        StatusCode::UNPROCESSABLE_ENTITY
    } else {
        StatusCode::BAD_REQUEST
    };
    (status, e)
}

async fn api_edit_from_here(
    State(rt): State<Arc<CoreRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(req): Json<EditFromHereRequest>,
) -> Result<Json<EditFromHereResponse>, ApiError> {
    let items = load_items_up_to(&rt, &thread_id, req.ordinal)?;
    if req.ordinal < 2 {
        return Err((
            StatusCode::UNPROCESSABLE_ENTITY,
            format!("invalid ordinal {}: not a user message", req.ordinal),
        ));
    }
    let total_before = rt
        .store
        .get_thread_page(&thread_id, None, 1)
        .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?;
    let last_ordinal = total_before.items.last().map(|i| i.ordinal).unwrap_or(0);

    let (item_id, text, attachments) = match items.iter().find(|i| i.ordinal == req.ordinal) {
        Some(TurnItem {
            id,
            kind: TurnItemKind::UserMessage {
                text, attachments, ..
            },
            ..
        }) => (id.clone(), text.clone(), attachments.clone()),
        Some(_) => {
            return Err((
                StatusCode::UNPROCESSABLE_ENTITY,
                format!("invalid ordinal {}: not a user message", req.ordinal),
            ));
        }
        // Rien à cet ordinal ni après : déjà tronqué, rejouer la requête ne change rien.
        None if req.ordinal > last_ordinal => {
            return Ok(Json(EditFromHereResponse {
                checkpoint_id: checkpoint_before(&items, req.ordinal),
                text: None,
                attachments: vec![],
                reverted: false,
                truncated: false,
                removed_items: 0,
            }));
        }
        None => {
            return Err((
                StatusCode::UNPROCESSABLE_ENTITY,
                format!("invalid ordinal {}: no timeline item", req.ordinal),
            ));
        }
    };
    let checkpoint_id = checkpoint_before(&items, req.ordinal);

    // 1. Tronque (refusé si un tour est en cours) et oublie la session provider.
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("edit_here_trunc_{thread_id}_{item_id}"),
        command: OrchestrationCommand::TruncateThread {
            thread_id: thread_id.clone(),
            from_ordinal: req.ordinal,
        },
    })
    .map_err(dispatch_error)?;
    let total_after = rt
        .store
        .get_thread_page(&thread_id, None, 1)
        .map(|p| p.total_items)
        .unwrap_or(total_before.total_items);
    mark_context_replay(&rt.store, &thread_id);

    // 2. Restaure les fichiers au checkpoint qui précède le message si demandé.
    let mut reverted = false;
    if req.revert_files
        && let Some(cp) = &checkpoint_id
    {
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("edit_here_{thread_id}_{}_{}", req.ordinal, now_ms()),
            command: OrchestrationCommand::RollbackCheckpoint {
                thread_id: thread_id.clone(),
                checkpoint_id: cp.clone(),
                provider_can_rollback: true,
            },
        })
        .map_err(dispatch_error)?;
        reverted = true;
    }
    Ok(Json(EditFromHereResponse {
        checkpoint_id,
        text: Some(text),
        attachments,
        reverted,
        truncated: true,
        removed_items: total_before.total_items.saturating_sub(total_after),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{Body, to_bytes};
    use axum::http::Request;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use tower::ServiceExt;

    fn item(ordinal: u64, kind: TurnItemKind) -> TurnItem {
        TurnItem {
            id: format!("itm_{ordinal}"),
            thread_id: "thr".into(),
            run_id: "run".into(),
            ordinal,
            created_at_ms: 0,
            updated_at_ms: 0,
            kind,
        }
    }

    fn cp(ordinal: u64, id: &str, git_ref: &str) -> TurnItem {
        item(
            ordinal,
            TurnItemKind::Checkpoint {
                checkpoint_id: id.into(),
                git_ref: git_ref.into(),
                added: 0,
                removed: 0,
            },
        )
    }

    #[test]
    fn picks_latest_real_checkpoint_before_ordinal() {
        let items = vec![
            cp(2, "cp_a", "abc"),
            cp(4, "cp_b", "def"),
            cp(5, "cp_none", "none"),
            cp(8, "cp_after", "ghi"),
        ];
        assert_eq!(checkpoint_before(&items, 7).as_deref(), Some("cp_b"));
        assert_eq!(checkpoint_before(&items, 3).as_deref(), Some("cp_a"));
        assert_eq!(checkpoint_before(&items, 2), None);
        assert_eq!(checkpoint_before(&[], 10), None);
    }

    use fondation_orchestrator::{Decision, decide};
    use fondation_protocol::{DomainEvent, InteractionMode, RuntimeMode};

    fn runtime(dir: &std::path::Path) -> Arc<CoreRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        Arc::new(CoreRuntime::new(
            id,
            store,
            assets,
            Arc::new(ProviderRegistry::default()),
            0,
        ))
    }

    /// Commit direct (sans effets) d'une commande, comme le ferait `dispatch`.
    fn commit(rt: &CoreRuntime, key: &str, cmd: OrchestrationCommand) {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
    }

    /// Thread `t1` : 1 ThreadCreated, 2 user "first", 3 assistant, 4 checkpoint cp_a,
    /// 5 user "second", 6 assistant, 7 checkpoint cp_b. Session native `sess_1`.
    fn seed(rt: &CoreRuntime) {
        commit(
            rt,
            "k1",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation".into(),
                root_path: "/tmp/f".into(),
            },
        );
        commit(
            rt,
            "k2",
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "Edit".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        );
        commit(
            rt,
            "k3",
            OrchestrationCommand::ProviderSessionBound {
                thread_id: "t1".into(),
                session_id: "sess_1".into(),
            },
        );
        let user = |t: &str| TurnItemKind::UserMessage {
            text: t.into(),
            attachments: vec![],
            is_steer: false,
            sender: None,
        };
        let asst = |t: &str| TurnItemKind::AssistantMessage {
            text: t.into(),
            streaming: false,
        };
        let mut items = vec![
            item(2, user("first")),
            item(3, asst("answer one")),
            cp(4, "cp_a", "ref_a"),
            item(5, user("second")),
            item(6, asst("answer two")),
            cp(7, "cp_b", "ref_b"),
        ];
        for i in &mut items {
            i.thread_id = "t1".into();
            i.run_id = if i.ordinal < 5 {
                "r1".into()
            } else {
                "r2".into()
            };
        }
        let d = Decision {
            events: items
                .into_iter()
                .map(DomainEvent::TurnItemUpserted)
                .collect(),
            effects: vec![],
            affected_thread_id: Some("t1".into()),
        };
        rt.store.commit_decision("k4", &d, 101).unwrap();
    }

    async fn post_edit(rt: &Arc<CoreRuntime>, body: &str) -> (StatusCode, serde_json::Value) {
        let req = Request::builder()
            .method("POST")
            .uri("/api/threads/t1/edit-from-here")
            .header("content-type", "application/json")
            .body(Body::from(body.to_string()))
            .unwrap();
        let resp = timeline_router(Arc::clone(rt)).oneshot(req).await.unwrap();
        let status = resp.status();
        let bytes = to_bytes(resp.into_body(), 1 << 20).await.unwrap();
        let json = serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null);
        (status, json)
    }

    fn ordinals(rt: &CoreRuntime) -> Vec<u64> {
        rt.store
            .get_thread_page("t1", None, 200)
            .unwrap()
            .items
            .iter()
            .map(|i| i.ordinal)
            .collect()
    }

    #[tokio::test]
    async fn edit_from_here_truncates_resets_session_and_is_idempotent() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        assert_eq!(ordinals(&rt), vec![1, 2, 3, 4, 5, 6, 7]);

        let (status, json) = post_edit(&rt, r#"{"ordinal":5,"revert_files":false}"#).await;
        assert_eq!(status, StatusCode::OK, "{json}");
        assert_eq!(json["text"], "second");
        assert_eq!(json["checkpoint_id"], "cp_a");
        assert_eq!(json["truncated"], true);
        assert_eq!(json["removed_items"], 3);
        assert_eq!(json["reverted"], false);
        // Le message édité et tout ce qui suit ont disparu.
        assert_eq!(ordinals(&rt), vec![1, 2, 3, 4]);
        let st = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(st.threads["t1"].provider_session_id, None);
        assert_eq!(st.next_ordinal["t1"], 5);

        // Le prochain tour (session neuve) reçoit la conversation conservée, une seule fois.
        let ctx = take_replay_context(&rt.store, "t1", "r_next").expect("replay context");
        assert!(ctx.contains("User: first") && ctx.contains("Assistant: answer one"));
        assert!(!ctx.contains("second") && !ctx.contains("answer two"));
        assert_eq!(take_replay_context(&rt.store, "t1", "r_next"), None);

        // Idempotent : rejouer la même requête ne retire rien de plus.
        let (status, json) = post_edit(&rt, r#"{"ordinal":5,"revert_files":false}"#).await;
        assert_eq!(status, StatusCode::OK, "{json}");
        assert_eq!(json["truncated"], false);
        assert_eq!(json["removed_items"], 0);
        assert_eq!(ordinals(&rt), vec![1, 2, 3, 4]);
    }

    #[tokio::test]
    async fn edit_from_here_with_revert_files_rolls_back_to_previous_checkpoint() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let (status, json) = post_edit(&rt, r#"{"ordinal":5,"revert_files":true}"#).await;
        assert_eq!(status, StatusCode::OK, "{json}");
        assert_eq!(json["reverted"], true);
        assert_eq!(json["checkpoint_id"], "cp_a");
        assert_eq!(ordinals(&rt), vec![1, 2, 3, 4]);

        // Premier message : pas de checkpoint avant, rien à restaurer, tout est tronqué.
        let (status, json) = post_edit(&rt, r#"{"ordinal":2,"revert_files":true}"#).await;
        assert_eq!(status, StatusCode::OK, "{json}");
        assert_eq!(json["reverted"], false);
        assert_eq!(json["checkpoint_id"], serde_json::Value::Null);
        assert_eq!(json["text"], "first");
        assert_eq!(ordinals(&rt), vec![1]);
    }

    #[tokio::test]
    async fn edit_from_here_rejects_invalid_ordinal() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        for body in [
            r#"{"ordinal":3}"#, // réponse assistant
            r#"{"ordinal":4}"#, // checkpoint
            r#"{"ordinal":1}"#, // ThreadCreated
            r#"{"ordinal":0}"#,
        ] {
            let (status, _) = post_edit(&rt, body).await;
            assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{body}");
        }
        assert_eq!(ordinals(&rt), vec![1, 2, 3, 4, 5, 6, 7]);
    }

    #[tokio::test]
    async fn edit_from_here_refuses_thread_with_turn_in_progress() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        // Tour en cours (commit direct : aucun provider n'est lancé).
        commit(
            &rt,
            "k_send",
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r3".into(),
                text: "third".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        );
        let (status, _) = post_edit(&rt, r#"{"ordinal":5,"revert_files":true}"#).await;
        assert_eq!(status, StatusCode::CONFLICT);
        assert_eq!(ordinals(&rt), vec![1, 2, 3, 4, 5, 6, 7, 8]);
        let st = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(
            st.threads["t1"].provider_session_id.as_deref(),
            Some("sess_1")
        );
    }

    #[test]
    fn replay_context_skips_current_run_and_keeps_tail() {
        let mut a = item(
            2,
            TurnItemKind::UserMessage {
                text: "old".into(),
                attachments: vec![],
                is_steer: false,
                sender: None,
            },
        );
        a.run_id = "r1".into();
        let mut b = item(
            3,
            TurnItemKind::UserMessage {
                text: "current".into(),
                attachments: vec![],
                is_steer: false,
                sender: None,
            },
        );
        b.run_id = "r2".into();
        let ctx = build_replay_context(&[a.clone(), b.clone()], "r2").unwrap();
        assert!(ctx.contains("User: old") && !ctx.contains("current"));
        // `lost_session_context` rewrites this reason line.
        assert!(ctx.contains(REPLAY_REASON_REWOUND));
        assert_eq!(build_replay_context(&[b], "r2"), None);
        // A message the person did not type says so, without the title of the other chat.
        let mut c = a.clone();
        if let TurnItemKind::UserMessage { sender, .. } = &mut c.kind {
            *sender = Some(QueuedSender {
                attribution: "agent".into(),
                label: Some("Alpha".into()),
                thread_id: Some("t2".into()),
                task_id: None,
            });
        }
        let ctx = build_replay_context(&[c], "r2").unwrap();
        assert!(ctx.contains("Message from the agent of another chat: old"));
        assert!(!ctx.contains("User:") && !ctx.contains("Alpha"));
        a.kind = TurnItemKind::AssistantMessage {
            text: "x".repeat(REPLAY_CONTEXT_MAX_CHARS * 2),
            streaming: false,
        };
        let long = build_replay_context(&[a], "r2").unwrap();
        assert!(long.chars().count() < REPLAY_CONTEXT_MAX_CHARS + 300);
    }

    #[test]
    fn lost_session_context_for_keeps_the_replay_mark() {
        // Built while a turn runs (CLI refused `--resume`): the rewind/fork mark stays for the
        // path that owns it; only `lost_session_context` consumes it.
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(&dir.path().join("db")).unwrap();
        mark_context_replay(&store, "thr_x");
        assert_eq!(lost_session_context_for(&store, "thr_x", "r1"), None);
        let mark = store.get_kv(&context_replay_key("thr_x")).unwrap();
        assert!(mark.is_some());
        assert_eq!(lost_session_context(&store, "thr_x", "r1"), None);
        let mark = store.get_kv(&context_replay_key("thr_x")).unwrap();
        assert!(mark.is_none());
    }

    #[tokio::test]
    async fn unknown_thread_is_404() {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = Arc::new(CoreRuntime::new(
            id,
            store,
            assets,
            Arc::new(ProviderRegistry::default()),
            0,
        ));
        let req = Request::builder()
            .method("POST")
            .uri("/api/threads/thr_missing/edit-from-here")
            .header("content-type", "application/json")
            .body(Body::from(r#"{"ordinal":3,"revert_files":true}"#))
            .unwrap();
        let resp = timeline_router(rt).oneshot(req).await.unwrap();
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
        let _ = to_bytes(resp.into_body(), 1 << 16).await.unwrap();
    }
}
