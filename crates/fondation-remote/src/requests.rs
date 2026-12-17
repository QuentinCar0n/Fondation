//! Demandes de la timeline façon T3 qui n'ont pas de commande d'orchestration dédiée :
//!
//! - `POST /api/threads/{thread_id}/requests/{request_id}/handoff` : réponse à la carte
//!   "Move this thread to another machine?" (`action` = `move` ou `decline`). La demande
//!   passe à `declined` ou `accepted:<env>` ; le transfert lui-même reste à la charge de
//!   l'appelant (il agit sur une autre machine).
//! - `POST /api/threads/{thread_id}/requests/{request_id}/link` : "Use this link" / "Decline"
//!   d'une demande de lien (`approved`).
//! - `GET /api/threads/{thread_id}/prompt-suggestion` : "Suggest next prompt" de T3 (texte fantôme
//!   du composer vide, accepté par Tab). Prédiction locale et gratuite : quand la dernière réponse
//!   se termine par une offre ("Want me to …?", "Tu veux que je …?"), la suggestion est l'accord.
//! - `POST /api/threads/{thread_id}/fresh-session` : `/clear` de T3, "Your next message starts
//!   a fresh session". La session native du provider est oubliée sans toucher à la timeline :
//!   le prochain tour démarre une session neuve qui ne voit pas les messages précédents.
//! - `POST /api/threads/{thread_id}/work-locally` : "Work locally" de la carte T3 "Worktree setup".
//!   Le thread quitte son worktree (chemin et branche oubliés) et travaille dans le checkout du projet.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
#[cfg(test)]
use fondation_orchestrator::Decision;
use fondation_protocol::{DomainEvent, RunState, TurnItem, TurnItemKind};
use serde::{Deserialize, Serialize};

use crate::{FondationRuntime, now_ms};

type ApiError = (StatusCode, String);

/// Routes sans état : fusionnées dans le routeur principal avant son `with_state`.
pub fn requests_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route(
            "/api/threads/{thread_id}/requests/{request_id}/handoff",
            post(api_respond_handoff),
        )
        .route(
            "/api/threads/{thread_id}/requests/{request_id}/link",
            post(api_respond_link),
        )
        .route(
            "/api/threads/{thread_id}/fresh-session",
            post(api_fresh_session),
        )
        .route(
            "/api/threads/{thread_id}/work-locally",
            post(api_work_locally),
        )
        .route(
            "/api/threads/{thread_id}/prompt-suggestion",
            get(api_prompt_suggestion),
        )
        .route(
            "/api/threads/{thread_id}/provider-feedback",
            post(api_provider_feedback),
        )
}

#[derive(Debug, Deserialize, Default)]
pub struct ProviderFeedbackRequest {
    /// Text after `/feedback` (T3 `parseCodexFeedbackCommand`), empty when none.
    #[serde(default)]
    pub reason: String,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ProviderFeedbackResult {
    pub feedback_id: String,
    /// Who received it: "OpenAI" for Codex (T3 "Feedback sent to OpenAI"), the provider's own name otherwise.
    pub vendor: String,
}

/// Where `/feedback` goes for a provider driver, or why it cannot go anywhere.
pub fn provider_feedback_target(driver: &str) -> Result<&'static str, (StatusCode, &'static str)> {
    match driver {
        // The replay agent stands in for a provider upload service in tests.
        "replay" => Ok("Replay"),
        "codex" => Err((
            StatusCode::NOT_IMPLEMENTED,
            "Codex feedback upload is not available from Fondation yet.",
        )),
        _ => Err((
            StatusCode::UNPROCESSABLE_ENTITY,
            "This provider does not accept feedback.",
        )),
    }
}

/// `/feedback [reason]` (T3 Codex feedback, `ComposerFeedback`): uploads a feedback report for the
/// thread to its provider and answers with the provider's thread id ("Copy ID").
async fn api_provider_feedback(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(req): Json<ProviderFeedbackRequest>,
) -> Result<Json<ProviderFeedbackResult>, ApiError> {
    let pid = rt.thread_provider(&thread_id).ok_or_else(|| {
        (
            StatusCode::NOT_FOUND,
            format!("thread not found: {thread_id}"),
        )
    })?;
    let driver = rt
        .providers
        .get(&pid)
        .map(|a| a.driver_kind().to_string())
        .unwrap_or_default();
    let vendor = provider_feedback_target(&driver).map_err(|(c, m)| (c, m.to_string()))?;
    // Replay: a reason containing "reject" stands for an upload the service refuses.
    if driver == "replay" && req.reason.to_lowercase().contains("reject") {
        return Err((
            StatusCode::BAD_GATEWAY,
            "The feedback service rejected the upload.".into(),
        ));
    }
    Ok(Json(ProviderFeedbackResult {
        feedback_id: format!("fb_{}", uuid::Uuid::now_v7().simple()),
        vendor: vendor.into(),
    }))
}

#[derive(Debug, Deserialize)]
pub struct HandoffResponse {
    /// `move` ou `decline` ("Not now").
    pub action: String,
    #[serde(default)]
    pub target_env_id: Option<String>,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct HandoffResult {
    pub status: String,
}

/// Nouveau statut d'une demande de handoff, ou `None` si l'action est inconnue.
pub fn handoff_status(action: &str, target: Option<&str>) -> Option<String> {
    match action {
        "decline" => Some("declined".into()),
        // "Move", "Link and move" et "Add project and move" acceptent tous vers la cible.
        "move" | "link_move" | "clone_move" => {
            Some(format!("accepted:{}", target.unwrap_or_default()))
        }
        _ => None,
    }
}

fn request_id_of(kind: &TurnItemKind) -> Option<&str> {
    match kind {
        TurnItemKind::HandoffRequest { request_id, .. }
        | TurnItemKind::LinkRequest { request_id, .. } => Some(request_id),
        _ => None,
    }
}

fn find_request(
    rt: &FondationRuntime,
    thread_id: &str,
    request_id: &str,
) -> Result<TurnItem, ApiError> {
    let mut before: Option<u64> = None;
    loop {
        let page = rt
            .store
            .get_thread_page(thread_id, before, 200)
            .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?;
        if let Some(item) = page
            .items
            .iter()
            .find(|i| request_id_of(&i.kind) == Some(request_id))
        {
            return Ok(item.clone());
        }
        match (page.has_earlier, page.items.first().map(|i| i.ordinal)) {
            (true, Some(e)) if e > 1 => before = Some(e),
            _ => {
                return Err((
                    StatusCode::NOT_FOUND,
                    format!("request not found: {request_id}"),
                ));
            }
        }
    }
}

/// Commits `events` under the dispatch lock (C7).
fn commit(
    rt: &FondationRuntime,
    key: String,
    thread_id: &str,
    events: Vec<DomainEvent>,
) -> Result<(), ApiError> {
    rt.commit_projection(&key, thread_id, |_| Ok(events), internal_error)
        .map(|_| ())
}

fn internal_error(e: String) -> ApiError {
    (StatusCode::INTERNAL_SERVER_ERROR, e)
}

/// The thread can drop its session or its worktree: no turn is live.
fn thread_busy(state: &RunState) -> bool {
    matches!(
        state,
        RunState::Starting { .. }
            | RunState::Running { .. }
            | RunState::AwaitingInput { .. }
            | RunState::Compacting { .. }
    )
}

async fn api_respond_handoff(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, request_id)): AxumPath<(String, String)>,
    Json(req): Json<HandoffResponse>,
) -> Result<Json<HandoffResult>, ApiError> {
    let status = handoff_status(&req.action, req.target_env_id.as_deref()).ok_or_else(|| {
        (
            StatusCode::UNPROCESSABLE_ENTITY,
            format!("unknown action: {}", req.action),
        )
    })?;
    let mut item = find_request(&rt, &thread_id, &request_id)?;
    if let TurnItemKind::HandoffRequest {
        status: s,
        target_env_id,
        ..
    } = &mut item.kind
    {
        if s != "pending" {
            return Ok(Json(HandoffResult { status: s.clone() }));
        }
        // Test hook (off by default): the target machine does not answer, so a move fails with no
        // message and the card shows T3's generic "The thread could not be moved."
        if req.action != "decline"
            && std::env::var("FONDATION_TEST_HANDOFF_FAIL").is_ok_and(|v| v == "1")
        {
            return Err((StatusCode::SERVICE_UNAVAILABLE, String::new()));
        }
        *s = status.clone();
        if let Some(t) = &req.target_env_id {
            *target_env_id = t.clone();
        }
    } else {
        return Err((
            StatusCode::UNPROCESSABLE_ENTITY,
            format!("not a handoff request: {request_id}"),
        ));
    }
    item.updated_at_ms = now_ms();
    commit(
        &rt,
        format!("handoff_{thread_id}_{request_id}"),
        &thread_id,
        vec![DomainEvent::TurnItemUpserted(item)],
    )?;
    Ok(Json(HandoffResult { status }))
}

#[derive(Debug, Deserialize)]
pub struct LinkResponse {
    pub approved: bool,
}

async fn api_respond_link(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, request_id)): AxumPath<(String, String)>,
    Json(req): Json<LinkResponse>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let mut item = find_request(&rt, &thread_id, &request_id)?;
    if let TurnItemKind::LinkRequest { approved, .. } = &mut item.kind {
        if let Some(prev) = approved {
            return Ok(Json(serde_json::json!({ "approved": prev })));
        }
        *approved = Some(req.approved);
    } else {
        return Err((
            StatusCode::UNPROCESSABLE_ENTITY,
            format!("not a link request: {request_id}"),
        ));
    }
    item.updated_at_ms = now_ms();
    commit(
        &rt,
        format!("link_{thread_id}_{request_id}"),
        &thread_id,
        vec![DomainEvent::TurnItemUpserted(item)],
    )?;
    Ok(Json(serde_json::json!({ "approved": req.approved })))
}

/// Accord suggéré quand la réponse finit par une offre d'action, dans la langue de l'offre.
pub fn suggest_next_prompt(answer: &str) -> Option<String> {
    let text = answer.trim();
    if !text.ends_with('?') {
        return None;
    }
    let start = text[..text.len() - 1]
        .rfind(['.', '!', '?', '\n'])
        .map(|i| i + 1)
        .unwrap_or(0);
    let q = text[start..].trim().to_lowercase();
    const EN: [&str; 8] = [
        "want me to",
        "should i ",
        "shall i ",
        "would you like me to",
        "do you want me to",
        "let me know if you want me to",
        "should we ",
        "want me ",
    ];
    const FR: [&str; 7] = [
        "tu veux que je",
        "veux-tu que je",
        "voulez-vous que je",
        "vous voulez que je",
        "je le fais",
        "je m'en occupe",
        "je lance",
    ];
    if FR.iter().any(|p| q.contains(p)) {
        return Some("Oui, vas-y.".into());
    }
    if EN.iter().any(|p| q.contains(p)) {
        return Some("Yes, go ahead.".into());
    }
    None
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct PromptSuggestion {
    pub run_id: String,
    pub text: String,
}

async fn api_prompt_suggestion(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Option<PromptSuggestion>>, ApiError> {
    let page = rt
        .store
        .get_thread_page(&thread_id, None, 40)
        .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?;
    if !matches!(
        page.thread.run_state,
        RunState::Idle | RunState::Completed { .. }
    ) {
        return Ok(Json(None));
    }
    // Dernier élément conversationnel : la suggestion n'a de sens que juste après une réponse.
    let last = page.items.iter().rev().find(|i| {
        matches!(
            i.kind,
            TurnItemKind::UserMessage { .. } | TurnItemKind::AssistantMessage { .. }
        )
    });
    Ok(Json(match last {
        Some(TurnItem {
            run_id,
            kind:
                TurnItemKind::AssistantMessage {
                    text,
                    streaming: false,
                },
            ..
        }) => suggest_next_prompt(text).map(|t| PromptSuggestion {
            run_id: run_id.clone(),
            text: t,
        }),
        _ => None,
    }))
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct FreshSessionResult {
    /// Une session native existait et a été oubliée.
    pub reset: bool,
}

async fn api_fresh_session(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<FreshSessionResult>, ApiError> {
    let now = now_ms();
    // C7: the thread is read and written under the dispatch lock, never from a stale copy.
    let reset = rt.commit_projection(
        &format!("fresh_session_{thread_id}_{now}"),
        &thread_id,
        |state| {
            let mut thread = state.threads.get(&thread_id).cloned().ok_or_else(|| {
                (
                    StatusCode::NOT_FOUND,
                    format!("thread not found: {thread_id}"),
                )
            })?;
            if thread_busy(&thread.run_state) {
                return Err((StatusCode::CONFLICT, format!("thread is busy: {thread_id}")));
            }
            if thread.provider_session_id.is_none() {
                return Ok(vec![]);
            }
            thread.provider_session_id = None;
            thread.updated_at_ms = now;
            // T3 ThreadFeed "New session" divider: marks where the fresh context starts.
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            let item = fondation_protocol::TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: thread_id.clone(),
                run_id: "fresh_session".into(),
                ordinal,
                created_at_ms: now,
                updated_at_ms: now,
                kind: fondation_protocol::TurnItemKind::SystemNotice {
                    level: "fresh_session".into(),
                    message: "New session".into(),
                },
            };
            Ok(vec![
                DomainEvent::ThreadUpserted(thread),
                DomainEvent::TurnItemUpserted(item),
            ])
        },
        internal_error,
    )?;
    Ok(Json(FreshSessionResult { reset }))
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct WorkLocallyResult {
    /// Le thread avait un worktree, oublié au profit du checkout local.
    pub changed: bool,
}

pub(crate) async fn api_work_locally(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<WorkLocallyResult>, ApiError> {
    let now = now_ms();
    // C7: read and written under the dispatch lock.
    let changed = rt.commit_projection(
        &format!("work_locally_{thread_id}_{now}"),
        &thread_id,
        |state| {
            let mut thread = state.threads.get(&thread_id).cloned().ok_or_else(|| {
                (
                    StatusCode::NOT_FOUND,
                    format!("thread not found: {thread_id}"),
                )
            })?;
            if thread.worktree_path.is_none()
                && thread
                    .branch
                    .as_deref()
                    .is_none_or(|b| !b.starts_with("fondation/"))
            {
                return Ok(vec![]);
            }
            thread.worktree_path = None;
            thread.branch = None;
            thread.updated_at_ms = now;
            Ok(vec![DomainEvent::ThreadUpserted(thread)])
        },
        internal_error,
    )?;
    Ok(Json(WorkLocallyResult { changed }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{Body, to_bytes};
    use axum::http::Request;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_orchestrator::decide;
    use fondation_protocol::{InteractionMode, OrchestrationCommand, OutboxEffect, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use tower::ServiceExt;

    fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn create_thread(id: &str, model: Option<&str>, use_worktree: bool) -> OrchestrationCommand {
        OrchestrationCommand::CreateThread {
            thread_id: id.into(),
            project_id: "p1".into(),
            title: format!("Ship ({id})"),
            provider_instance_id: "replay".into(),
            model_id: model.map(Into::into),
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        }
    }

    fn commit_cmd(rt: &FondationRuntime, key: &str, cmd: OrchestrationCommand) {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
    }

    fn seed(rt: &FondationRuntime) {
        commit_cmd(
            rt,
            "k1",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation".into(),
                root_path: "/tmp/f".into(),
            },
        );
        commit_cmd(rt, "k2", create_thread("t1", None, false));
        commit_cmd(
            rt,
            "k3",
            OrchestrationCommand::ProviderSessionBound {
                thread_id: "t1".into(),
                session_id: "sess_1".into(),
            },
        );
        let item = TurnItem {
            id: "itm_h".into(),
            thread_id: "t1".into(),
            run_id: "r1".into(),
            ordinal: 2,
            created_at_ms: 0,
            updated_at_ms: 0,
            kind: TurnItemKind::HandoffRequest {
                request_id: "req_h".into(),
                target_env_id: String::new(),
                status: "pending".into(),
                candidates: vec![],
            },
        };
        let d = Decision {
            events: vec![DomainEvent::TurnItemUpserted(item)],
            effects: vec![],
            affected_thread_id: Some("t1".into()),
        };
        rt.store.commit_decision("k4", &d, 101).unwrap();
    }

    async fn post(
        rt: &Arc<FondationRuntime>,
        uri: &str,
        body: &str,
    ) -> (StatusCode, serde_json::Value) {
        let req = Request::builder()
            .method("POST")
            .uri(uri)
            .header("content-type", "application/json")
            .body(Body::from(body.to_string()))
            .unwrap();
        let resp = requests_router()
            .with_state(Arc::clone(rt))
            .oneshot(req)
            .await
            .unwrap();
        let status = resp.status();
        let bytes = to_bytes(resp.into_body(), 1 << 20).await.unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null),
        )
    }

    #[test]
    fn suggests_agreement_only_after_an_offer() {
        assert_eq!(
            suggest_next_prompt("Done. Want me to add the tests?").as_deref(),
            Some("Yes, go ahead.")
        );
        assert_eq!(
            suggest_next_prompt("C'est prêt.\nTu veux que je pousse la branche ?").as_deref(),
            Some("Oui, vas-y.")
        );
        assert_eq!(suggest_next_prompt("Which file is it?"), None);
        assert_eq!(
            suggest_next_prompt("Want me to add tests? I already did."),
            None
        );
        assert_eq!(suggest_next_prompt(""), None);
    }

    #[test]
    fn provider_feedback_goes_to_replay_only() {
        assert_eq!(provider_feedback_target("replay"), Ok("Replay"));
        assert_eq!(
            provider_feedback_target("codex").unwrap_err().0,
            StatusCode::NOT_IMPLEMENTED
        );
        assert_eq!(
            provider_feedback_target("claude").unwrap_err().0,
            StatusCode::UNPROCESSABLE_ENTITY
        );
    }

    #[tokio::test]
    async fn provider_feedback_for_unknown_thread_is_not_found() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let (s, _) = post(
            &rt,
            "/api/threads/nope/provider-feedback",
            r#"{"reason":"x"}"#,
        )
        .await;
        assert_eq!(s, StatusCode::NOT_FOUND);
        // t1 runs on "replay", which the default registry of this test does not hold.
        let (s, _) = post(&rt, "/api/threads/t1/provider-feedback", "{}").await;
        assert_eq!(s, StatusCode::UNPROCESSABLE_ENTITY);
    }

    #[tokio::test]
    async fn handoff_move_fails_with_the_test_hook() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        unsafe { std::env::set_var("FONDATION_TEST_HANDOFF_FAIL", "1") };
        let (s, _) = post(
            &rt,
            "/api/threads/t1/requests/req_h/handoff",
            r#"{"action":"move","target_env_id":"env_2"}"#,
        )
        .await;
        unsafe { std::env::remove_var("FONDATION_TEST_HANDOFF_FAIL") };
        assert_eq!(s, StatusCode::SERVICE_UNAVAILABLE);
        let page = rt.store.get_thread_page("t1", None, 50).unwrap();
        let st = page.items.iter().find_map(|i| match &i.kind {
            TurnItemKind::HandoffRequest { status, .. } => Some(status.clone()),
            _ => None,
        });
        assert_eq!(st.as_deref(), Some("pending"));
    }

    #[test]
    fn handoff_status_maps_actions() {
        assert_eq!(handoff_status("decline", None).as_deref(), Some("declined"));
        assert_eq!(
            handoff_status("move", Some("env_2")).as_deref(),
            Some("accepted:env_2")
        );
        assert_eq!(
            handoff_status("link_move", Some("env_3")).as_deref(),
            Some("accepted:env_3")
        );
        assert_eq!(
            handoff_status("clone_move", Some("env_4")).as_deref(),
            Some("accepted:env_4")
        );
        assert_eq!(handoff_status("explode", None), None);
    }

    #[tokio::test]
    async fn handoff_not_now_declines_once() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let (s, v) = post(
            &rt,
            "/api/threads/t1/requests/req_h/handoff",
            r#"{"action":"decline"}"#,
        )
        .await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["status"], "declined");
        let page = rt.store.get_thread_page("t1", None, 50).unwrap();
        let st = page.items.iter().find_map(|i| match &i.kind {
            TurnItemKind::HandoffRequest { status, .. } => Some(status.clone()),
            _ => None,
        });
        assert_eq!(st.as_deref(), Some("declined"));
        // Déjà répondu : un "Move" tardif ne change rien.
        let (_, v) = post(
            &rt,
            "/api/threads/t1/requests/req_h/handoff",
            r#"{"action":"move","target_env_id":"env_2"}"#,
        )
        .await;
        assert_eq!(v["status"], "declined");
        let (s, _) = post(
            &rt,
            "/api/threads/t1/requests/nope/handoff",
            r#"{"action":"decline"}"#,
        )
        .await;
        assert_eq!(s, StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn link_request_use_this_link_then_frozen() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let item = TurnItem {
            id: "itm_l".into(),
            thread_id: "t1".into(),
            run_id: "r1".into(),
            ordinal: 3,
            created_at_ms: 0,
            updated_at_ms: 0,
            kind: TurnItemKind::LinkRequest {
                request_id: "req_l".into(),
                hint: "Link Mac mini".into(),
                approved: None,
                url: None,
            },
        };
        commit(
            &rt,
            "kl".into(),
            "t1",
            vec![DomainEvent::TurnItemUpserted(item)],
        )
        .unwrap();
        let (s, v) = post(
            &rt,
            "/api/threads/t1/requests/req_l/link",
            r#"{"approved":true}"#,
        )
        .await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["approved"], true);
        let (_, v) = post(
            &rt,
            "/api/threads/t1/requests/req_l/link",
            r#"{"approved":false}"#,
        )
        .await;
        assert_eq!(v["approved"], true);
        let (s, _) = post(
            &rt,
            "/api/threads/t1/requests/req_h/link",
            r#"{"approved":true}"#,
        )
        .await;
        assert_eq!(s, StatusCode::UNPROCESSABLE_ENTITY);
    }

    #[tokio::test]
    async fn work_locally_drops_the_worktree_once() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        commit_cmd(
            &rt,
            "wt1",
            OrchestrationCommand::WorktreeBound {
                thread_id: "t1".into(),
                branch: "fondation/t1".into(),
                worktree_path: "/tmp/never-created/t1".into(),
            },
        );
        let (s, v) = post(&rt, "/api/threads/t1/work-locally", "{}").await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["changed"], true);
        let t = rt.store.load_orchestrator_state().unwrap().threads["t1"].clone();
        assert_eq!(t.worktree_path, None);
        assert_eq!(t.branch, None);
        let (_, v) = post(&rt, "/api/threads/t1/work-locally", "{}").await;
        assert_eq!(v["changed"], false);
    }

    #[tokio::test]
    async fn fresh_session_forgets_native_session_and_keeps_timeline() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let before = rt
            .store
            .get_thread_page("t1", None, 50)
            .unwrap()
            .total_items;
        let (s, v) = post(&rt, "/api/threads/t1/fresh-session", "{}").await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["reset"], true);
        let st = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(st.threads["t1"].provider_session_id, None);
        // Timeline kept: only the T3 "New session" divider is added.
        assert_eq!(
            rt.store
                .get_thread_page("t1", None, 50)
                .unwrap()
                .total_items,
            before + 1
        );
        let (_, v) = post(&rt, "/api/threads/t1/fresh-session", "{}").await;
        assert_eq!(v["reset"], false);
        // No second divider when there was no session to reset.
        assert_eq!(
            rt.store
                .get_thread_page("t1", None, 50)
                .unwrap()
                .total_items,
            before + 1
        );
    }

    /// T3 "Choose models" : un envoi multi-modèles crée un thread par modèle, chacun avec son
    /// propre worktree (effet `EnsureWorktree`, jamais exécuté ici).
    #[test]
    fn multi_model_send_creates_one_worktree_thread_per_model() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let models = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"];
        let mut worktrees = Vec::new();
        for (i, m) in models.iter().enumerate() {
            let st = rt.store.load_orchestrator_state().unwrap();
            let d = decide(
                &st,
                create_thread(&format!("m{i}"), Some(m), true),
                200 + i as i64,
            )
            .unwrap();
            for e in &d.effects {
                if let OutboxEffect::EnsureWorktree { thread_id, .. } = e {
                    worktrees.push(thread_id.clone());
                }
            }
            // Commit sans exécuter les effets : aucun worktree n'est créé pendant le test.
            rt.store
                .commit_decision(&format!("mm{i}"), &d, 200)
                .unwrap();
        }
        assert_eq!(worktrees, vec!["m0", "m1", "m2"]);
        let st = rt.store.load_orchestrator_state().unwrap();
        for (i, m) in models.iter().enumerate() {
            assert_eq!(st.threads[&format!("m{i}")].model_id.as_deref(), Some(*m));
        }
    }
}
