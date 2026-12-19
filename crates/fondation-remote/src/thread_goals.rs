//! Thread goals (T3 `OrchestrationV2ProviderGoal`, `/goal` control messages, iOS
//! `ThreadGoalSheet` and the "goal" floating status).
//!
//! A thread can hold one goal: an objective plus a status (`active`, `paused`, `blocked`,
//! `usage_limited`, `budget_limited`, `complete`) and optional usage (tokens, budget, time,
//! checks). T3 keeps it on the provider thread and Codex pursues it natively; Fondation keeps it
//! in the daemon kv store (`thread_goal:<thread>`) so every provider gets the same controls.
//!
//! Routes:
//! - `GET /api/threads/{id}/goal`: `{ goal, title, usage, can_clear, can_resume }` (`goal` is null
//!   when the thread has none). `title` and `usage` follow T3 `presentProviderGoal`.
//! - `POST /api/threads/{id}/goal` `{ command, objective?, status?, tokens_used?, token_budget?,
//!   time_used_seconds?, checks? }` with `command` one of `set`, `clear`, `pause`, `resume`,
//!   `update`. `set` and `resume` start a turn when the thread is idle (T3: Codex pursues the
//!   goal); `update` changes status or usage (agents, tests).
//!
//! `/api/dispatch` hands a `send_turn` / `queue_turn` whose text is a `/goal ...` control message
//! (T3 `parseGoalCommand`) to `apply_text_command` instead of sending it to the agent.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, RunState, ThreadSummary};
use serde::{Deserialize, Serialize};

use crate::{FondationRuntime, now_ms};

type ApiError = (StatusCode, String);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GoalStatus {
    Active,
    Paused,
    Blocked,
    UsageLimited,
    BudgetLimited,
    Complete,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadGoal {
    pub objective: String,
    pub status: GoalStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tokens_used: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_budget: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub time_used_seconds: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checks: Option<u32>,
    pub set_at_ms: i64,
    pub updated_at_ms: i64,
}

/// T3 `OrchestrationV2GoalCommand` plus `update` (status / usage reported by an agent).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GoalCommand {
    Show,
    Clear,
    Pause,
    Resume,
    Set(String),
}

/// T3 `parseGoalCommand`: `/goal`, `/goal edit` = show; `clear`, `pause`, `resume`; anything
/// else sets the objective. Messages with attachments are ordinary prompts.
pub fn parse_goal_command(text: &str, attachment_count: usize) -> Option<GoalCommand> {
    if attachment_count > 0 {
        return None;
    }
    let t = text.trim();
    let rest = t.strip_prefix("/goal")?;
    if !rest.is_empty() && !rest.starts_with(char::is_whitespace) {
        return None;
    }
    let arg = rest.trim();
    Some(match arg.to_lowercase().as_str() {
        "" | "edit" => GoalCommand::Show,
        "clear" => GoalCommand::Clear,
        "pause" => GoalCommand::Pause,
        "resume" => GoalCommand::Resume,
        _ => GoalCommand::Set(arg.to_string()),
    })
}

pub fn kv_key(thread_id: &str) -> String {
    format!("thread_goal:{thread_id}")
}

pub fn load(rt: &FondationRuntime, thread_id: &str) -> Option<ThreadGoal> {
    rt.store
        .get_kv(&kv_key(thread_id))
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
}

fn save(rt: &FondationRuntime, thread_id: &str, goal: &ThreadGoal) -> Result<(), ApiError> {
    let v = serde_json::to_value(goal)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    rt.store
        .put_kv(&kv_key(thread_id), &v, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

/// The thread has a turn in flight (T3 `activeThreadBusy`).
pub fn thread_busy(thread: &ThreadSummary) -> bool {
    matches!(
        thread.run_state,
        RunState::Starting { .. }
            | RunState::Running { .. }
            | RunState::AwaitingInput { .. }
            | RunState::Compacting { .. }
            | RunState::AwaitingCheckpoint { .. }
    )
}

fn format_tokens(tokens: u64) -> String {
    if tokens < 1_000 {
        return tokens.to_string();
    }
    let thousands = (tokens as f64 / 1_000.0).round() as u64;
    if thousands < 1_000 {
        return format!("{thousands}k");
    }
    let m = format!("{:.1}", tokens as f64 / 1_000_000.0);
    format!("{}m", m.strip_suffix(".0").unwrap_or(&m))
}

fn format_duration(seconds: u64) -> String {
    let minutes = seconds / 60;
    if minutes < 60 {
        return format!("{minutes}m");
    }
    let (h, m) = (minutes / 60, minutes % 60);
    if m == 0 {
        format!("{h}h")
    } else {
        format!("{h}h {m}m")
    }
}

/// T3 `presentProviderGoal`: title by status ("Goal set" when active and idle) and usage line.
pub fn present(goal: &ThreadGoal, working: bool) -> (String, Option<String>) {
    let mut usage: Vec<String> = Vec::new();
    if let Some(used) = goal.tokens_used.filter(|u| *u > 0) {
        usage.push(match goal.token_budget {
            None => format!("{} tokens", format_tokens(used)),
            Some(b) => format!("{} / {} tokens", format_tokens(used), format_tokens(b)),
        });
    }
    if let Some(s) = goal.time_used_seconds.filter(|s| *s >= 60) {
        usage.push(format_duration(s));
    }
    if let Some(c) = goal.checks.filter(|c| *c > 0) {
        usage.push(if c == 1 {
            "1 check".into()
        } else {
            format!("{c} checks")
        });
    }
    let title = match goal.status {
        GoalStatus::Active if !working => "Goal set",
        GoalStatus::Active => "Pursuing goal",
        GoalStatus::Paused => "Goal paused",
        GoalStatus::Blocked => "Goal blocked",
        GoalStatus::UsageLimited => "Goal hit a usage limit",
        GoalStatus::BudgetLimited => "Goal reached its token budget",
        GoalStatus::Complete => "Goal complete",
    };
    (
        title.to_string(),
        if usage.is_empty() {
            None
        } else {
            Some(usage.join(" · "))
        },
    )
}

/// T3 `providerGoalControls`: clear is always offered; resume waits for the thread to go idle
/// and never applies to an active or complete goal. (T3 also hides resume for Claude because
/// Claude has no native goal resume; Fondation resumes by sending a turn, so every provider can.)
pub fn controls(goal: &ThreadGoal, busy: bool) -> (bool, bool) {
    let can_clear = true;
    let can_resume =
        !busy && goal.status != GoalStatus::Active && goal.status != GoalStatus::Complete;
    (can_clear, can_resume)
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
pub struct GoalView {
    pub goal: Option<ThreadGoal>,
    pub title: Option<String>,
    pub usage: Option<String>,
    pub can_clear: bool,
    pub can_resume: bool,
}

fn thread_of(rt: &FondationRuntime, thread_id: &str) -> Result<ThreadSummary, ApiError> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    state.threads.get(thread_id).cloned().ok_or((
        StatusCode::NOT_FOUND,
        format!("thread {thread_id} not found"),
    ))
}

pub fn view(rt: &FondationRuntime, thread_id: &str) -> Result<GoalView, ApiError> {
    let thread = thread_of(rt, thread_id)?;
    let busy = thread_busy(&thread);
    Ok(match load(rt, thread_id) {
        None => GoalView {
            goal: None,
            title: None,
            usage: None,
            can_clear: false,
            can_resume: false,
        },
        Some(goal) => {
            let (title, usage) = present(&goal, busy);
            let (can_clear, can_resume) = controls(&goal, busy);
            GoalView {
                goal: Some(goal),
                title: Some(title),
                usage,
                can_clear,
                can_resume,
            }
        }
    })
}

#[derive(Debug, Default, Deserialize)]
pub struct GoalBody {
    pub command: String,
    #[serde(default)]
    pub objective: Option<String>,
    #[serde(default)]
    pub status: Option<GoalStatus>,
    #[serde(default)]
    pub tokens_used: Option<u64>,
    #[serde(default)]
    pub token_budget: Option<u64>,
    #[serde(default)]
    pub time_used_seconds: Option<u64>,
    #[serde(default)]
    pub checks: Option<u32>,
}

/// Text of the turn that starts or resumes work on a goal.
pub fn goal_turn_text(objective: &str, resume: bool) -> String {
    if resume {
        format!("Continue working toward the goal: {objective}")
    } else {
        format!("Work toward this goal until it is complete: {objective}")
    }
}

fn start_turn(rt: &Arc<FondationRuntime>, thread_id: &str, text: String) -> Result<(), ApiError> {
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("goal_turn_{}", uuid::Uuid::now_v7().simple()),
        command: OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: thread_id.into(),
            run_id: format!("run_{}", uuid::Uuid::now_v7().simple()),
            text,
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    })
    .map(|_| ())
    .map_err(|e| (StatusCode::CONFLICT, e))
}

/// Applies one goal command. Returns the new view.
pub fn apply(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    body: GoalBody,
) -> Result<GoalView, ApiError> {
    // The bots' team room is read-only: no goal there (nothing stored, no turn).
    if crate::bots_team_host::is_room_thread(rt, thread_id) {
        return Err((
            StatusCode::CONFLICT,
            crate::bots_team_host::ROOM_READ_ONLY.to_string(),
        ));
    }
    let thread = thread_of(rt, thread_id)?;
    let busy = thread_busy(&thread);
    let now = now_ms();
    match body.command.as_str() {
        "set" => {
            let objective = body.objective.unwrap_or_default().trim().to_string();
            if objective.is_empty() {
                return Err((
                    StatusCode::BAD_REQUEST,
                    "The goal needs an objective.".into(),
                ));
            }
            let goal = ThreadGoal {
                objective: objective.clone(),
                status: GoalStatus::Active,
                tokens_used: None,
                token_budget: body.token_budget,
                time_used_seconds: None,
                checks: None,
                set_at_ms: now,
                updated_at_ms: now,
            };
            save(rt, thread_id, &goal)?;
            if !busy {
                start_turn(rt, thread_id, goal_turn_text(&objective, false))?;
            }
        }
        "clear" => {
            rt.store
                .delete_kv(&kv_key(thread_id))
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        }
        "pause" => {
            let mut goal = load(rt, thread_id)
                .ok_or((StatusCode::NOT_FOUND, "This thread has no goal.".into()))?;
            if goal.status != GoalStatus::Active {
                return Err((
                    StatusCode::CONFLICT,
                    "Only an active goal can be paused.".into(),
                ));
            }
            goal.status = GoalStatus::Paused;
            goal.updated_at_ms = now;
            save(rt, thread_id, &goal)?;
        }
        "resume" => {
            let mut goal = load(rt, thread_id)
                .ok_or((StatusCode::NOT_FOUND, "This thread has no goal.".into()))?;
            let (_, can_resume) = controls(&goal, busy);
            if !can_resume {
                return Err((
                    StatusCode::CONFLICT,
                    if busy {
                        "Wait for the thread to finish before resuming the goal.".into()
                    } else {
                        "This goal cannot be resumed.".into()
                    },
                ));
            }
            goal.status = GoalStatus::Active;
            goal.updated_at_ms = now;
            save(rt, thread_id, &goal)?;
            start_turn(rt, thread_id, goal_turn_text(&goal.objective, true))?;
        }
        "update" => {
            let mut goal = load(rt, thread_id)
                .ok_or((StatusCode::NOT_FOUND, "This thread has no goal.".into()))?;
            if let Some(s) = body.status {
                goal.status = s;
            }
            if let Some(o) = body
                .objective
                .map(|o| o.trim().to_string())
                .filter(|o| !o.is_empty())
            {
                goal.objective = o;
            }
            goal.tokens_used = body.tokens_used.or(goal.tokens_used);
            goal.token_budget = body.token_budget.or(goal.token_budget);
            goal.time_used_seconds = body.time_used_seconds.or(goal.time_used_seconds);
            goal.checks = body.checks.or(goal.checks);
            goal.updated_at_ms = now;
            save(rt, thread_id, &goal)?;
        }
        other => {
            return Err((
                StatusCode::BAD_REQUEST,
                format!("unknown goal command {other}"),
            ));
        }
    }
    view(rt, thread_id)
}

/// `/goal ...` typed in the composer: applied here, never sent to the agent. `None` when the
/// text is not a goal control message.
pub fn apply_text_command(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    text: &str,
    attachment_count: usize,
) -> Option<Result<GoalView, ApiError>> {
    let cmd = parse_goal_command(text, attachment_count)?;
    let body = match cmd {
        GoalCommand::Show => return Some(view(rt, thread_id)),
        GoalCommand::Clear => GoalBody {
            command: "clear".into(),
            ..Default::default()
        },
        GoalCommand::Pause => GoalBody {
            command: "pause".into(),
            ..Default::default()
        },
        GoalCommand::Resume => GoalBody {
            command: "resume".into(),
            ..Default::default()
        },
        GoalCommand::Set(o) => GoalBody {
            command: "set".into(),
            objective: Some(o),
            ..Default::default()
        },
    };
    Some(apply(rt, thread_id, body))
}

/// The thread and text of a turn command, when the envelope sends one.
pub fn turn_text(command: &OrchestrationCommand) -> Option<(&str, &str, usize)> {
    match command {
        OrchestrationCommand::SendTurn {
            thread_id,
            text,
            attachments,
            ..
        } => Some((thread_id.as_str(), text.as_str(), attachments.len())),
        OrchestrationCommand::QueueTurn {
            thread_id,
            text,
            attachments,
            ..
        } => Some((thread_id.as_str(), text.as_str(), attachments.len())),
        _ => None,
    }
}

async fn api_get(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<GoalView>, ApiError> {
    view(&rt, &thread_id).map(Json)
}

async fn api_post(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(body): Json<GoalBody>,
) -> Result<Json<GoalView>, axum::response::Response> {
    use axum::response::IntoResponse;
    if crate::bots_team_host::is_room_thread(&rt, &thread_id) {
        return Err(crate::bots_team_host::room_read_only_response());
    }
    apply(&rt, &thread_id, body)
        .map(Json)
        .map_err(IntoResponse::into_response)
}

/// Threads whose goal is `active` (T3 thread list "Goal" status for a working thread).
pub fn active_goal_threads(rt: &FondationRuntime) -> Vec<String> {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return vec![];
    };
    let mut ids: Vec<String> = state
        .threads
        .keys()
        .filter(|id| load(rt, id).is_some_and(|g| g.status == GoalStatus::Active))
        .cloned()
        .collect();
    ids.sort();
    ids
}

async fn api_active(State(rt): State<Arc<FondationRuntime>>) -> Json<serde_json::Value> {
    Json(serde_json::json!({ "thread_ids": active_goal_threads(&rt) }))
}

pub fn thread_goals_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/threads/goals/active", get(api_active))
        .route("/api/threads/{thread_id}/goal", get(api_get).post(api_post))
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use std::path::Path;

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn thread(rt: &Arc<FondationRuntime>, dir: &Path, tid: &str) {
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("cp_{tid}"),
            command: OrchestrationCommand::CreateProject {
                project_id: format!("prj_{tid}"),
                name: "p".into(),
                root_path: dir.to_string_lossy().into(),
            },
        })
        .unwrap();
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("ct_{tid}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: tid.into(),
                project_id: format!("prj_{tid}"),
                title: "t".into(),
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
        })
        .unwrap();
    }

    fn body(command: &str) -> GoalBody {
        GoalBody {
            command: command.into(),
            ..Default::default()
        }
    }

    #[test]
    fn parses_goal_commands_like_t3() {
        assert_eq!(parse_goal_command("/goal", 0), Some(GoalCommand::Show));
        assert_eq!(
            parse_goal_command("  /goal edit ", 0),
            Some(GoalCommand::Show)
        );
        assert_eq!(
            parse_goal_command("/goal CLEAR", 0),
            Some(GoalCommand::Clear)
        );
        assert_eq!(
            parse_goal_command("/goal pause", 0),
            Some(GoalCommand::Pause)
        );
        assert_eq!(
            parse_goal_command("/goal resume", 0),
            Some(GoalCommand::Resume)
        );
        assert_eq!(
            parse_goal_command("/goal ship the release\nnow", 0),
            Some(GoalCommand::Set("ship the release\nnow".into()))
        );
        assert_eq!(parse_goal_command("/goals", 0), None);
        assert_eq!(parse_goal_command("hello /goal", 0), None);
        assert_eq!(
            parse_goal_command("/goal clear", 1),
            None,
            "attachments make it a prompt"
        );
    }

    #[test]
    fn presents_titles_and_usage_like_t3() {
        let mut g = ThreadGoal {
            objective: "x".into(),
            status: GoalStatus::Active,
            tokens_used: Some(12_400),
            token_budget: Some(200_000),
            time_used_seconds: Some(3_900),
            checks: Some(3),
            set_at_ms: 0,
            updated_at_ms: 0,
        };
        assert_eq!(
            present(&g, false),
            (
                "Goal set".into(),
                Some("12k / 200k tokens · 1h 5m · 3 checks".into())
            )
        );
        assert_eq!(present(&g, true).0, "Pursuing goal");
        g.status = GoalStatus::BudgetLimited;
        g.token_budget = None;
        g.tokens_used = Some(1_500_000);
        g.time_used_seconds = Some(30);
        g.checks = Some(1);
        assert_eq!(
            present(&g, false),
            (
                "Goal reached its token budget".into(),
                Some("1.5m tokens · 1 check".into())
            )
        );
        g.tokens_used = None;
        g.checks = None;
        assert_eq!(present(&g, false).1, None);
        assert_eq!(format_tokens(999), "999");
        assert_eq!(format_tokens(2_000_000), "2m");
    }

    #[test]
    fn resume_only_when_idle_and_not_active_or_complete() {
        let mut g = ThreadGoal {
            objective: "x".into(),
            status: GoalStatus::Paused,
            tokens_used: None,
            token_budget: None,
            time_used_seconds: None,
            checks: None,
            set_at_ms: 0,
            updated_at_ms: 0,
        };
        assert_eq!(controls(&g, false), (true, true));
        assert_eq!(controls(&g, true), (true, false));
        g.status = GoalStatus::Active;
        assert_eq!(controls(&g, false), (true, false));
        g.status = GoalStatus::Complete;
        assert_eq!(controls(&g, false), (true, false));
    }

    #[tokio::test]
    async fn set_pause_resume_update_clear_cycle() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "thr_g");
        assert_eq!(view(&rt, "thr_g").unwrap().goal, None);

        let v = apply(
            &rt,
            "thr_g",
            GoalBody {
                command: "set".into(),
                objective: Some("  Ship it  ".into()),
                ..Default::default()
            },
        )
        .unwrap();
        let g = v.goal.unwrap();
        assert_eq!(
            (g.objective.as_str(), g.status),
            ("Ship it", GoalStatus::Active)
        );
        assert!(v.can_clear && !v.can_resume);
        assert_eq!(active_goal_threads(&rt), vec!["thr_g".to_string()]);
        // Setting a goal on an idle thread starts a turn that carries the objective.
        let st = rt.store.load_orchestrator_state().unwrap();
        assert!(thread_busy(&st.threads["thr_g"]), "set starts a turn");

        // Busy thread: pause works, resume waits.
        apply(&rt, "thr_g", body("pause")).unwrap();
        assert_eq!(load(&rt, "thr_g").unwrap().status, GoalStatus::Paused);
        assert!(
            active_goal_threads(&rt).is_empty(),
            "a paused goal is not listed"
        );
        assert_eq!(
            apply(&rt, "thr_g", body("resume")).unwrap_err().0,
            StatusCode::CONFLICT
        );
        assert_eq!(
            apply(&rt, "thr_g", body("pause")).unwrap_err().0,
            StatusCode::CONFLICT
        );

        let v = apply(
            &rt,
            "thr_g",
            GoalBody {
                command: "update".into(),
                status: Some(GoalStatus::Blocked),
                tokens_used: Some(4_000),
                checks: Some(2),
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(v.title.as_deref(), Some("Goal blocked"));
        assert_eq!(v.usage.as_deref(), Some("4k tokens · 2 checks"));

        apply(&rt, "thr_g", body("clear")).unwrap();
        assert_eq!(
            view(&rt, "thr_g").unwrap(),
            GoalView {
                goal: None,
                title: None,
                usage: None,
                can_clear: false,
                can_resume: false
            }
        );
        // Clear is idempotent; pause without a goal is 404; empty objective is 400.
        apply(&rt, "thr_g", body("clear")).unwrap();
        assert_eq!(
            apply(&rt, "thr_g", body("pause")).unwrap_err().0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            apply(&rt, "thr_g", body("set")).unwrap_err().0,
            StatusCode::BAD_REQUEST
        );
        assert_eq!(
            apply(&rt, "thr_none", body("clear")).unwrap_err().0,
            StatusCode::NOT_FOUND
        );
    }

    #[tokio::test]
    async fn resume_on_idle_thread_reactivates_and_starts_a_turn() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "thr_r");
        let paused = ThreadGoal {
            objective: "Fix the flaky test".into(),
            status: GoalStatus::Paused,
            tokens_used: None,
            token_budget: None,
            time_used_seconds: None,
            checks: None,
            set_at_ms: 1,
            updated_at_ms: 1,
        };
        save(&rt, "thr_r", &paused).unwrap();
        let v = view(&rt, "thr_r").unwrap();
        assert!(v.can_resume);
        assert_eq!(v.title.as_deref(), Some("Goal paused"));
        let v = apply(&rt, "thr_r", body("resume")).unwrap();
        assert_eq!(v.goal.unwrap().status, GoalStatus::Active);
        assert_eq!(v.title.as_deref(), Some("Pursuing goal"));
        assert!(!v.can_resume);
    }

    #[tokio::test]
    async fn text_commands_and_routes() {
        use axum::body::Body;
        use axum::http::Request;
        use tower::ServiceExt;
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "thr_t");
        assert!(apply_text_command(&rt, "thr_t", "hello", 0).is_none());
        let v = apply_text_command(&rt, "thr_t", "/goal Reach 90% coverage", 0)
            .unwrap()
            .unwrap();
        assert_eq!(v.goal.unwrap().objective, "Reach 90% coverage");
        let v = apply_text_command(&rt, "thr_t", "/goal", 0)
            .unwrap()
            .unwrap();
        assert!(v.goal.is_some(), "show leaves the goal alone");

        let app = thread_goals_router().with_state(Arc::clone(&rt));
        let get = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/threads/thr_t/goal")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(get.status(), StatusCode::OK);
        let post = |b: &str| {
            Request::builder()
                .method("POST")
                .uri("/api/threads/thr_t/goal")
                .header("content-type", "application/json")
                .body(Body::from(b.to_string()))
                .unwrap()
        };
        let cleared = app
            .clone()
            .oneshot(post(r#"{"command":"clear"}"#))
            .await
            .unwrap();
        assert_eq!(cleared.status(), StatusCode::OK);
        assert!(load(&rt, "thr_t").is_none());
        let bad = app.oneshot(post(r#"{"command":"explode"}"#)).await.unwrap();
        assert_eq!(bad.status(), StatusCode::BAD_REQUEST);
    }
}
