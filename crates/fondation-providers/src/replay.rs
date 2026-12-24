//! Deterministic replay adapter: CI, benchmarks and interactive full-card testing.

use std::collections::HashMap;

use async_trait::async_trait;
use fondation_protocol::{
    InteractionMode, ModelDescriptor, ProviderCapabilities, RuntimeMode, TodoEntry, TurnItem,
    TurnItemKind,
};
use parking_lot::Mutex;
use tokio::sync::{mpsc, oneshot};

use super::*;

#[path = "replay_coordinate.rs"]
mod coordinate;
#[path = "replay_plan.rs"]
mod plan;

/// Demande de démonstration à deux questions : un choix multiple d'au moins deux options et un
/// choix simple avec descriptions, refusable.
/// Body of the replay agent's `/fail json` failure: a provider API error envelope.
pub fn replay_json_failure() -> String {
    serde_json::json!({
        "type": "error",
        "error": {
            "type": "overloaded_error",
            "message": "Replay agent: the provider is overloaded. Try again in a moment.",
            "details": {
                "request_id": "req_replay_0001",
                "retry_after_seconds": 30,
                "region": "replay-local",
                "hint": "This is the full error body the provider returned, kept for diagnosis."
            }
        }
    })
    .to_string()
}

pub fn replay_question_form(request_id: String) -> TurnItemKind {
    use fondation_protocol::{UserInputOption, UserInputQuestion};
    let opt = |label: &str, description: Option<&str>| UserInputOption {
        label: label.into(),
        description: description.map(Into::into),
        ..Default::default()
    };
    TurnItemKind::UserInputRequest {
        request_id,
        prompt: "Préparer la version".into(),
        options: vec![],
        answer: None,
        answer_attachments: vec![],
        multi_select: false,
        questions: vec![
            UserInputQuestion {
                id: "platforms".into(),
                header: "Plateformes".into(),
                question: "Quelles plateformes livrer dans cette version ?".into(),
                options: vec![opt("iOS", None), opt("macOS", None), opt("Web", None)],
                multi_select: true,
                min_selections: Some(2),
                required: Some(true),
                ..Default::default()
            },
            UserInputQuestion {
                id: "channel".into(),
                header: "Canal".into(),
                question: "Par quel canal publier ?".into(),
                options: vec![
                    opt(
                        "TestFlight (Recommandé)",
                        Some("Testeurs internes, sans revue."),
                    ),
                    opt("App Store", Some("Revue Apple, publication publique.")),
                ],
                allow_custom_answer: Some(false),
                ..Default::default()
            },
        ],
        answers: Default::default(),
        dismissible: true,
    }
}

/// One simple choice, sent the way Claude Code and Codex do: in `questions`, with no `options`.
fn replay_question_one(request_id: String) -> TurnItemKind {
    use fondation_protocol::{UserInputOption, UserInputQuestion};
    let question = "Quel transport privilégier sur réseau mobile ?";
    TurnItemKind::UserInputRequest {
        request_id,
        prompt: question.into(),
        options: vec![],
        answer: None,
        answer_attachments: vec![],
        multi_select: false,
        questions: vec![UserInputQuestion {
            id: "transport".into(),
            header: "Transport".into(),
            question: question.into(),
            options: ["QUIC 0-RTT", "WebSocket"]
                .map(|label| UserInputOption {
                    label: label.into(),
                    ..Default::default()
                })
                .to_vec(),
            ..Default::default()
        }],
        answers: Default::default(),
        dismissible: true,
    }
}

/// Visible text of the turn Fondation sends to resume a turn a daemon restart interrupted
/// (fondation-remote restart_resume.rs). The replay agent recognizes it.
pub const RESUME_AFTER_RESTART_TEXT: &str =
    "Continue where you left off. Fondation restarted while you were working.";

/// `/longturn N` (seconds, default 20, at most 600) of a replay prompt.
pub(crate) fn replay_long_turn_secs(lower: &str) -> Option<u64> {
    let rest = lower.split("/longturn").nth(1)?;
    let n = rest
        .split_whitespace()
        .next()
        .and_then(|w| w.parse::<u64>().ok())
        .unwrap_or(20);
    Some(n.clamp(1, 600))
}

pub struct ReplayAdapter {
    id: String,
    /// Second scripted agent for handoff tests (`replay-alt`, "Test Agent B"): another label, driver
    /// and model, so a thread can really change provider without a paid agent.
    alt: bool,
    #[allow(clippy::type_complexity)]
    pending_resolvers: Mutex<HashMap<String, oneshot::Sender<(bool, Option<String>)>>>,
    /// Stop signal of the `/longturn` in progress, by thread. `cancel_turn` ends it at once, the
    /// way a real provider process exits on Stop: without it the stopped turn kept streaming
    /// for its whole length and its late completion turned the stopped thread into a completed
    /// one long after the user pressed Stop.
    stops: StopSignals,
}

type StopSignals = Mutex<HashMap<String, std::sync::Arc<tokio::sync::Notify>>>;

/// Unregisters a turn's stop signal when the turn ends, unless a newer turn of the same thread
/// replaced it.
struct StopGuard<'a> {
    stops: &'a StopSignals,
    thread_id: String,
    signal: std::sync::Arc<tokio::sync::Notify>,
}

impl<'a> StopGuard<'a> {
    fn register(stops: &'a StopSignals, thread_id: &str) -> Self {
        let signal = std::sync::Arc::new(tokio::sync::Notify::new());
        stops.lock().insert(thread_id.into(), signal.clone());
        Self {
            stops,
            thread_id: thread_id.into(),
            signal,
        }
    }

    /// Waits `ms`; false when the turn was stopped meanwhile (or before).
    async fn pause(&self, ms: u64) -> bool {
        tokio::select! {
            _ = tokio::time::sleep(std::time::Duration::from_millis(ms)) => true,
            _ = self.signal.notified() => false,
        }
    }
}

impl Drop for StopGuard<'_> {
    fn drop(&mut self) {
        let mut stops = self.stops.lock();
        if stops
            .get(&self.thread_id)
            .is_some_and(|s| std::sync::Arc::ptr_eq(s, &self.signal))
        {
            stops.remove(&self.thread_id);
        }
    }
}

impl ReplayAdapter {
    pub fn new(id: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            alt: false,
            pending_resolvers: Mutex::new(HashMap::new()),
            stops: Mutex::new(HashMap::new()),
        }
    }

    /// The "Test Agent B" variant: driver `replay-alt`, model `replay-alt-v1`. Test configuration only.
    pub fn new_alt(id: impl Into<String>) -> Self {
        Self {
            alt: true,
            ..Self::new(id)
        }
    }
}

/// [wave19] The replay agent's generic `select` descriptors; it records the chosen values.
pub(crate) fn replay_select_options() -> Vec<fondation_protocol::ModelSelectDescriptor> {
    use fondation_protocol::{ModelSelectChoice, ModelSelectDescriptor};
    let choice = |id: &str, label: &str| ModelSelectChoice {
        id: id.into(),
        label: label.into(),
    };
    vec![
        ModelSelectDescriptor {
            id: "verbosity".into(),
            label: Some("Verbosity".into()),
            choices: vec![
                choice("low", "Low"),
                choice("medium", "Medium"),
                choice("high", "High"),
            ],
            default: Some("medium".into()),
        },
        ModelSelectDescriptor {
            id: "replay_tone".into(),
            label: None,
            choices: vec![choice("plain", "Plain"), choice("friendly", "Friendly")],
            default: None,
        },
    ]
}

#[async_trait]
impl ProviderAdapter for ReplayAdapter {
    /// Test stand-in: `FONDATION_TEST_CHATGPT_SHARING=1` (or `=<account>`) reports a ChatGPT-plan login.
    fn subscription_sharing(&self) -> Option<Option<String>> {
        let v = std::env::var("FONDATION_TEST_CHATGPT_SHARING")
            .ok()
            .filter(|v| !v.is_empty() && v != "0")?;
        Some(if v == "1" { None } else { Some(v) })
    }
    fn instance_id(&self) -> &str {
        &self.id
    }
    fn label(&self) -> &str {
        if self.alt {
            "Test Agent B"
        } else {
            "Replay (Deterministic)"
        }
    }
    fn driver_kind(&self) -> &str {
        if self.alt { "replay-alt" } else { "replay" }
    }
    fn default_model(&self) -> Option<String> {
        Some(
            if self.alt {
                "replay-alt-v1"
            } else {
                "replay-v1"
            }
            .into(),
        )
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        vec![ModelDescriptor {
            id: if self.alt {
                "replay-alt-v1"
            } else {
                "replay-v1"
            }
            .into(),
            label: if self.alt {
                "Test Agent B v1"
            } else {
                "Replay v1 (Local)"
            }
            .into(),
            context_window: 200_000,
            supports_reasoning: true,
            // The replay agent accepts every option and records it in its reasoning card.
            supports_fast_mode: true,
            agents: vec!["build".into(), "plan".into()],
            // [wave19] Generic `select` descriptors: one with a label,
            // one without (the choice screen is then titled "Option", the fallback).
            options: replay_select_options(),
            ..Default::default()
        }]
    }
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_resume_session: true,
            can_fork_natively: true,
            can_steer_mid_turn: true,
            can_stream_reasoning: true,
            can_inject_mcp: true,
            mcp_unchecked: false,
            supported_runtime_modes: vec![
                RuntimeMode::Supervised,
                RuntimeMode::AutoAcceptEdits,
                RuntimeMode::Auto,
                RuntimeMode::FullAccess,
            ],
            has_native_plan_mode: true,
            supports_subagents: true,
            supports_background_compaction: true,
            can_rollback_conversation: true,
            reports_usage_limits: true,
            provider_enforced_policy: true,
        }
    }
    async fn health_check(&self) -> (bool, Option<String>) {
        (true, Some("1.0.0-builtin".into()))
    }
    async fn run_turn(
        &self,
        req: TurnRequest,
        tx: mpsc::Sender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        let now = now_ms();
        let _ = tx
            .send(ProviderEvent::TurnStarted {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
            })
            .await;

        let lower = req.text.trim().to_lowercase();

        // `/burst N`: N item events at once, then the completion (backpressure tests).
        if let Some(n) = lower
            .split("/burst")
            .nth(1)
            .and_then(|r| r.split_whitespace().next()?.parse::<usize>().ok())
        {
            for i in 0..n {
                let _ = tx
                    .send(ProviderEvent::ItemUpserted(TurnItem {
                        id: format!("itm_burst_{i}"),
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now,
                        updated_at_ms: now,
                        kind: TurnItemKind::AssistantMessage {
                            text: format!("{i}"),
                            streaming: false,
                        },
                    }))
                    .await;
            }
            let _ = tx
                .send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                })
                .await;
            return Ok(());
        }

        // `/longturn N`: a turn with a native session that works N seconds, one streamed line per
        // half second. Restart tests stop the daemon in the middle of it. Stop ends it at once,
        // with no completion (a stopped process reports nothing more).
        if let Some(secs) = replay_long_turn_secs(&lower) {
            let stop = StopGuard::register(&self.stops, &req.thread_id);
            let session_id = format!("replay_sess_{}", req.thread_id);
            let _ = tx
                .send(ProviderEvent::SessionBound {
                    thread_id: req.thread_id.clone(),
                    session_id,
                })
                .await;
            let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
            let mut text = String::new();
            for step in 1..=secs * 2 {
                if !stop.pause(500).await {
                    return Ok(());
                }
                text.push_str(&format!("Step {step} done.\n"));
                let _ = tx
                    .send(ProviderEvent::ItemUpserted(TurnItem {
                        id: msg_id.clone(),
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now,
                        updated_at_ms: now_ms(),
                        kind: TurnItemKind::AssistantMessage {
                            text: text.clone(),
                            streaming: step < secs * 2,
                        },
                    }))
                    .await;
            }
            let _ = tx
                .send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                })
                .await;
            return Ok(());
        }
        // The turn Fondation sends after a restart: says which session it resumed and whether
        // the "do not redo" instruction came with it.
        if req.text == RESUME_AFTER_RESTART_TEXT {
            let instructed = req
                .handoff_context
                .as_deref()
                .is_some_and(|h| h.contains("before repeating a command"));
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now,
                    updated_at_ms: now,
                    kind: TurnItemKind::AssistantMessage {
                        text: format!(
                            "Resumed session {} after the restart{}.",
                            req.provider_session_id.as_deref().unwrap_or("(new)"),
                            if instructed {
                                ", with the restart instructions"
                            } else {
                                ""
                            }
                        ),
                        streaming: false,
                    },
                }))
                .await;
            let _ = tx
                .send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                })
                .await;
            return Ok(());
        }

        // Review guide prompt: answer with a deterministic tour built from the checkout's diff.
        if review_guide_replay::is_review_guide_prompt(&req.text) {
            let (cwd, prompt) = (req.cwd.clone(), req.text.clone());
            let slow = review_guide_replay::prompt_preferences(&prompt)
                .is_some_and(|p| p.contains("/slow"));
            tokio::time::sleep(std::time::Duration::from_millis(if slow {
                20_000
            } else {
                1_500
            }))
            .await;
            let answer = tokio::task::spawn_blocking(move || {
                review_guide_replay::replay_review_guide(&cwd, &prompt)
            })
            .await
            .unwrap_or_else(|e| Err(e.to_string()));
            match answer {
                Ok(text) => {
                    let _ = tx
                        .send(ProviderEvent::ItemUpserted(TurnItem {
                            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                            thread_id: req.thread_id.clone(),
                            run_id: req.run_id.clone(),
                            ordinal: 0,
                            created_at_ms: now_ms(),
                            updated_at_ms: now_ms(),
                            kind: TurnItemKind::AssistantMessage {
                                text,
                                streaming: false,
                            },
                        }))
                        .await;
                    let _ = tx
                        .send(ProviderEvent::TurnCompleted {
                            thread_id: req.thread_id,
                            run_id: req.run_id,
                        })
                        .await;
                }
                Err(message) => {
                    let _ = tx
                        .send(ProviderEvent::TurnFailed {
                            thread_id: req.thread_id,
                            run_id: req.run_id,
                            code: "replay_failure".into(),
                            message,
                            detail: None,
                        })
                        .await;
                }
            }
            return Ok(());
        }

        // Reasoning card
        let _ = tx
            .send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now,
                updated_at_ms: now,
                kind: TurnItemKind::Reasoning {
                    text: format!(
                        "Analyzing request on `{}` in {:?} / {:?} mode.{}",
                        req.cwd.display(),
                        req.runtime_mode,
                        req.interaction_mode,
                        replay_options_note(req.model_options.as_ref())
                    ),
                    duration_ms: Some(18),
                    collapsed: true,
                },
            }))
            .await;

        // `/coordinate` (#12): a coordinator chat starts one sub-agent per following line
        // through its `fondation-agents` MCP server, then ends its turn (replay_coordinate.rs).
        if lower.contains("/coordinate") {
            let tasks = coordinate::tasks(&req.text);
            let text = match coordinate::start_all(&req.session_mcp.servers, &tasks).await {
                Ok(ids) => format!("Started {} sub-agents: {}.", ids.len(), tasks.join("; ")),
                Err(e) => format!("Could not start sub-agents: {e}"),
            };
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 1,
                    updated_at_ms: now + 1,
                    kind: TurnItemKind::AssistantMessage {
                        text,
                        streaming: false,
                    },
                }))
                .await;
            let _ = tx
                .send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                })
                .await;
            return Ok(());
        }
        // `/verifyaccount`: the provider asks the user to verify their account.
        if lower.contains("/verifyaccount") {
            let _ = tx.send(ProviderEvent::TurnFailed {
                thread_id: req.thread_id,
                run_id: req.run_id,
                code: "provider_verification".into(),
                message: "This account needs verification before it can continue: https://accounts.google.com/signin/continue".into(),
                detail: None,
            }).await;
            return Ok(());
        }
        // `/fail`: the turn fails with a provider error (row "Failed" + error line in the thread list).
        if lower.contains("/fail") {
            // `/fail json`: the raw JSON body a provider API returns; the thread banner shows its nested
            // message and "Show full error".
            let message = if lower.contains("/fail json") {
                replay_json_failure()
            } else {
                "Replay agent: simulated provider failure (rate limited)".into()
            };
            let _ = tx.send(ProviderEvent::TurnFailed {
                thread_id: req.thread_id,
                run_id: req.run_id,
                code: "replay_failure".into(),
                message,
                detail: Some(
                    "Exit code: 1\nstderr (last lines):\nAPI Error: 429 rate_limit_error (simulated by the replay agent)"
                        .into(),
                ),
            }).await;
            return Ok(());
        }
        // [threads-B] `/usagelimit chatgpt` / `/usagelimit workspace`: the ChatGPT plan sharing limits
        // reports as provider failures (UsageLimitRecoveryCard "ChatGPT usage limit reached").
        if lower.contains("/usagelimit chatgpt") || lower.contains("/usagelimit workspace") {
            let workspace = lower.contains("/usagelimit workspace");
            let _ = tx
                .send(ProviderEvent::TurnFailed {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                    code: if workspace {
                        "subscription_sharing_workplace_individual_usage_limit_exceeded".into()
                    } else {
                        "subscription_sharing_usage_limit_exceeded".into()
                    },
                    message: "Usage limit reached for your ChatGPT plan in other apps.".into(),
                    detail: None,
                })
                .await;
            return Ok(());
        }
        // `/usagelimit`: the turn works 6 s (time to queue follow-ups), then hits a usage limit that resets
        // in 5 minutes.
        if lower.contains("/usagelimit") {
            let keep = tx.clone();
            let (thread_id, run_id) = (req.thread_id.clone(), req.run_id.clone());
            tokio::spawn(async move {
                tokio::time::sleep(std::time::Duration::from_secs(6)).await;
                let reset_at_ms = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_millis() as i64)
                    .unwrap_or(0)
                    + 300_000;
                let _ = keep
                    .send(ProviderEvent::UsageLimited {
                        thread_id,
                        run_id,
                        reset_at_ms,
                    })
                    .await;
            });
            return Ok(());
        }
        // [threads-B] `/subagent native`: a provider-managed subagent card (no child thread in Fondation),
        // Thread-subagent-group "Provider-managed agent".
        if lower.contains("/subagent native") {
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::Subagent {
                        subagent_id: format!("sub_{}", uuid::Uuid::now_v7().simple()),
                        role: "Explore".into(),
                        child_thread_id: None,
                        status: "completed".into(),
                        title: None,
                        started_at_ms: None,
                        ended_at_ms: None,
                        pending_request_kind: None,
                    },
                }))
                .await;
        }
        // [threads-A] `/pistatus <key> <text>`: test stand-in for a Pi extension's setStatus, one
        // line per `/pistatus` (each line of the prompt); no text clears the key.
        for line in req.text.lines() {
            let Some(rest) = line.trim().strip_prefix("/pistatus") else {
                continue;
            };
            let rest = rest.trim();
            let (key, text) = rest.split_once(' ').unwrap_or((rest, ""));
            if !key.is_empty() {
                let _ = tx
                    .send(ProviderEvent::ExtensionStatus {
                        thread_id: req.thread_id.clone(),
                        key: key.to_string(),
                        text: text.trim().to_string(),
                    })
                    .await;
            }
        }
        // `/todo burst` and `/todo clear`: a plan in a long turn, or emptied (replay_plan.rs). `/hang`
        // after them keeps the turn running.
        if lower.contains("/todo burst") || lower.contains("/todo clear") {
            plan::play(&req, &tx, lower.contains("/todo clear")).await;
        }
        // `/hang`: the turn never ends, so the thread stays "Working" (Working shelf).
        // [threads-B] `/hang /workflow`: the workflow block is sent first, then the turn hangs.
        if lower.contains("/hang") && !lower.contains("/workflow") {
            let keep = tx.clone();
            tokio::spawn(async move {
                let _keep = keep;
                std::future::pending::<()>().await;
            });
            return Ok(());
        }

        // Special interactive card triggers for 1-to-1 verification
        if lower.contains("/approve") {
            let req_id = format!("apr_{}", uuid::Uuid::now_v7().simple());
            let (rtx, rrx) = oneshot::channel();
            self.pending_resolvers.lock().insert(req_id.clone(), rtx);
            let _ = tx
                .send(ProviderEvent::RequestOpened {
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    item: TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now + 1,
                        updated_at_ms: now + 1,
                        kind: TurnItemKind::ApprovalRequest {
                            request_id: req_id.clone(),
                            title: "Exécuter la commande shell".into(),
                            // [threads-B2] `/approve long` (or `long1`): command past 100 000 shown characters,
                            // cut in the middle by the card (PendingApprovalCard "… N characters in the middle").
                            command: Some(if lower.contains("/approve long") {
                                let total: usize = if lower.contains("/approve long1") {
                                    100_001
                                } else {
                                    100_250
                                };
                                let head = "echo START ";
                                let tail = " END-OF-COMMAND";
                                format!(
                                    "{head}{}{tail}",
                                    "x".repeat(total - head.len() - tail.len())
                                )
                            } else {
                                "git push origin main".into()
                            }),
                            hook_digest: Some("b3a1f90c7d2e4411".into()),
                            subagent_name: None,
                            decision: None,
                            preview_path: None,
                            preview_target: None,
                        },
                    },
                })
                .await;
            // `/approve expire`: nobody answers in time (bench C8), without the 5 minute wait.
            let wait_s = if lower.contains("/approve expire") {
                5
            } else {
                300
            };
            let outcome = tokio::time::timeout(std::time::Duration::from_secs(wait_s), rrx).await;
            let note = match outcome {
                Ok(Ok((true, _))) => "Commande approuvée et exécutée.",
                Ok(Ok((false, _))) => "Commande refusée par l'utilisateur.",
                _ => "Délai d'approbation expiré.",
            };
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now_ms(),
                    updated_at_ms: now_ms(),
                    kind: TurnItemKind::AssistantMessage {
                        text: note.into(),
                        streaming: false,
                    },
                }))
                .await;
            let _ = tx
                .send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                })
                .await;
            return Ok(());
        }

        if lower.contains("/question") {
            let req_id = format!("ask_{}", uuid::Uuid::now_v7().simple());
            let (rtx, rrx) = oneshot::channel();
            self.pending_resolvers.lock().insert(req_id.clone(), rtx);
            let _ = tx
                .send(ProviderEvent::RequestOpened {
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    item: TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now + 1,
                        updated_at_ms: now + 1,
                        kind: if lower.contains("/question form") {
                            // Plusieurs questions d'un coup.
                            replay_question_form(req_id)
                        } else if lower.contains("/question one") {
                            replay_question_one(req_id)
                        } else if lower.contains("/question multi") {
                            // Question à choix multiples.
                            TurnItemKind::UserInputRequest {
                                request_id: req_id,
                                prompt: "Quelles plateformes livrer dans cette version ?".into(),
                                options: vec!["iOS".into(), "macOS".into(), "Web".into()],
                                answer: None,
                                answer_attachments: vec![],
                                multi_select: true,
                                questions: vec![],
                                answers: Default::default(),
                                dismissible: false,
                            }
                        } else {
                            TurnItemKind::UserInputRequest {
                                request_id: req_id,
                                prompt: "Quel transport privilégier sur réseau mobile ?".into(),
                                options: vec![
                                    "QUIC 0-RTT (Recommandé)".into(),
                                    "WebSocket binaire zstd".into(),
                                ],
                                answer: None,
                                answer_attachments: vec![],
                                multi_select: false,
                                questions: vec![],
                                answers: Default::default(),
                                dismissible: false,
                            }
                        },
                    },
                })
                .await;
            let ans = tokio::time::timeout(std::time::Duration::from_secs(300), rrx)
                .await
                .ok()
                .and_then(|r| r.ok())
                .and_then(|(_, t)| t)
                .unwrap_or_else(|| "QUIC 0-RTT".into());
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now_ms(),
                    updated_at_ms: now_ms(),
                    kind: TurnItemKind::AssistantMessage {
                        text: if ans.contains('\n') {
                            format!("Réponses enregistrées :\n\n{ans}")
                        } else {
                            format!("Choix enregistré : **{ans}**.")
                        },
                        streaming: false,
                    },
                }))
                .await;
            let _ = tx
                .send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                })
                .await;
            return Ok(());
        }

        if lower.contains("/plan") || req.interaction_mode == InteractionMode::Plan {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 1,
                updated_at_ms: now + 1,
                kind: TurnItemKind::ProposedPlan {
                    title: "Plan d'exécution Fondation".into(),
                    markdown: "1. Vérifier le statut Git et les tests Rust\n2. Appliquer la modification ciblée\n3. Capturer un checkpoint et valider sur macOS/iOS".into(),
                    approved: None,
                },
            })).await;
        }

        if lower.contains("/html") {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::HtmlVisual {
                    title: "Latence moyenne Fondation".into(),
                    // `/html broken`: a render with no document.
                    html: if lower.contains("/html broken") { String::new() } else { "<div style='font-family:-apple-system;padding:12px;color:#ECEBE8;background:#171715;border-radius:10px'><strong>Cold start:</strong> 29.9 ms · <strong>RSS:</strong> 10.9 MiB</div>".into() },
                    height_px: 72,
                    artifact: None,
                },
            })).await;
        }

        // `/createdthread` and `/sidechat`: a tool created another thread (`thread_created`,
        // "Created thread · <title>" + "Open chat"). The daemon creates the target thread.
        if lower.contains("/createdthread") || lower.contains("/sidechat") {
            let side_chat = lower.contains("/sidechat");
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::CreatedThread {
                        target_thread_id: format!("thr_{}", uuid::Uuid::now_v7().simple()),
                        title: Some(if side_chat {
                            "Side chat".into()
                        } else {
                            "Investigate flaky test".into()
                        }),
                        side_chat,
                        environment_id: None,
                    },
                }))
                .await;
        }

        // `/linkedthread <environment_id> <thread_id>`: a tool started a thread on a linked environment
        // .
        if let Some(rest) = req.text.split("/linkedthread").nth(1) {
            let mut words = rest.split_whitespace();
            if let (Some(env), Some(thread)) = (words.next(), words.next()) {
                let _ = tx
                    .send(ProviderEvent::ItemUpserted(TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now + 2,
                        updated_at_ms: now + 2,
                        kind: TurnItemKind::CreatedThread {
                            target_thread_id: thread.into(),
                            title: Some("Run integration tests".into()),
                            side_chat: false,
                            environment_id: Some(env.into()),
                        },
                    }))
                    .await;
            }
        }

        // `/image`: an answer with a Markdown image that needs no server (data URL), so the media
        // menu (Copy URL / Save image) stays checkable whatever daemon runs.
        if lower.contains("/image") {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::AssistantMessage {
                    text: format!("Here is the chart:\n\n![Latency chart](data:image/png;base64,{REPLAY_CHART_PNG_B64})\n"),
                    streaming: false,
                },
            })).await;
            // Final answer of the turn, so the image is not folded into the work log.
            let _ = tx
                .send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                })
                .await;
            return Ok(());
        }

        // `/mcpsignin <server>`: an MCP server of the turn needs a sign-in (system notice with
        // `mcpSignIn`, row "<server> needs a sign-in" that opens the sign-in sheet). Message format of the
        // clients: "<server>\n<summary>".
        if lower.contains("/mcpsignin") {
            let server = req
                .text
                .split_whitespace()
                .skip_while(|w| !w.to_lowercase().starts_with("/mcpsignin"))
                .nth(1)
                .unwrap_or("docs")
                .to_string();
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::SystemNotice {
                        level: "mcp_sign_in".into(),
                        message: format!("{server}\n{server} needs a sign-in"),
                    },
                }))
                .await;
        }

        // `/linkrequest` (and `/linkrequest url`): the agent asks the user to link a machine
        // .
        if lower.contains("/linkrequest") {
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::LinkRequest {
                        request_id: format!("req_{}", uuid::Uuid::now_v7().simple()),
                        hint: "I need to run the integration tests on your build machine.".into(),
                        approved: None,
                        url: lower
                            .contains("/linkrequest url")
                            .then(|| "https://build-box.tailnet.ts.net".into()),
                    },
                }))
                .await;
        }

        // `/mcpapp`: an MCP tool call that returns an app document: the app can ask
        // for full screen or close itself ("The <server> app was closed" + "Show app").
        if lower.contains("/mcpapp") {
            let html = "<!doctype html><html><body style='margin:0;font-family:-apple-system;background:#171715;color:#ECEBE8'>\
<div style='padding:12px'><strong>Build times</strong><p>main 4m 12s · feature 3m 58s</p>\
<button id='fs' onclick=\"window.parent.postMessage({jsonrpc:'2.0',id:2,method:'ui/request-display-mode',params:{mode:'fullscreen'}},'*')\">Full screen</button> \
<button id='close' onclick=\"window.parent.postMessage({jsonrpc:'2.0',method:'ui/notifications/request-teardown',params:{}},'*')\">Close app</button> \
<button id='link' onclick=\"window.parent.postMessage({jsonrpc:'2.0',id:3,method:'ui/open-link',params:{url:'https://example.com/builds'}},'*')\">Open report</button> \
<button id='save' onclick=\"window.parent.postMessage({jsonrpc:'2.0',id:4,method:'ui/download-file',params:{contents:[{type:'resource',resource:{uri:'file:///build-times.csv',mimeType:'text/csv',text:'branch,seconds\\nmain,252\\nfeature,238\\n'}}]}},'*')\">Save CSV</button> \
<button id='leave' onclick=\"location.href='https://example.com/'\">Leave page</button>\
</div></body></html>";
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::DynamicTool {
                        name: "show_build_times".into(),
                        summary: "Build times chart".into(),
                        status: "completed".into(),
                        server: Some("charts".into()),
                        app_html: Some(html.into()),
                    },
                }))
                .await;
        }

        // `/feedbackrequest`: the agent asks to send a feedback report:
        // report fields and an outline of the recent turns for "Include the conversation".
        if lower.contains("/feedbackrequest") {
            use fondation_protocol::{FeedbackPreview, FeedbackTrace, FeedbackTraceEntry};
            let entry = |turn: u32,
                         t: &str,
                         tool: Option<&str>,
                         outcome: Option<&str>,
                         ms: Option<u64>,
                         len: Option<u32>,
                         text: Option<&str>| {
                FeedbackTraceEntry {
                    entry_type: t.into(),
                    turn,
                    tool: tool.map(String::from),
                    outcome: outcome.map(String::from),
                    duration_ms: ms,
                    length: len,
                    text: text.map(String::from),
                }
            };
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::FeedbackRequest {
                        request_id: format!("fbr_{}", uuid::Uuid::now_v7().simple()),
                        prompt: "The file search tool ignores .gitignore.".into(),
                        response: None,
                        preview: Some(FeedbackPreview {
                            kind: "bug".into(),
                            subject: "File search tool".into(),
                            expected: "Results skip files listed in .gitignore.".into(),
                            actual: "Results include build output under target/.".into(),
                            workaround: "Filtered the paths by hand.".into(),
                        }),
                        trace: Some(FeedbackTrace {
                            turns: 2,
                            text_turns: 1,
                            truncated: false,
                            entries: vec![
                                entry(1, "user", None, None, None, Some(15), None),
                                entry(
                                    1,
                                    "tool",
                                    Some("file_search"),
                                    Some("ok"),
                                    Some(1200),
                                    None,
                                    None,
                                ),
                                entry(
                                    2,
                                    "agent",
                                    None,
                                    None,
                                    None,
                                    Some(35),
                                    Some("Found it in target/ and in config/."),
                                ),
                            ],
                        }),
                    },
                }))
                .await;
        }

        // `/handoff` (and `/handoff none`): the agent asks to move the thread to another machine
        // ; `none` = this machine has no linked machines.
        if lower.contains("/handoff") {
            let candidates = if lower.contains("/handoff none") {
                vec![]
            } else {
                vec![
                    fondation_protocol::HandoffCandidate {
                        environment_id: "env_build_box".into(),
                        label: "Build box".into(),
                        linked: true,
                        has_project: true,
                        can_clone: false,
                        reason: None,
                    },
                    fondation_protocol::HandoffCandidate {
                        environment_id: "env_studio".into(),
                        label: "Studio Mac".into(),
                        linked: false,
                        has_project: true,
                        can_clone: false,
                        reason: None,
                    },
                ]
            };
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::HandoffRequest {
                        request_id: format!("req_{}", uuid::Uuid::now_v7().simple()),
                        target_env_id: String::new(),
                        status: "pending".into(),
                        candidates,
                    },
                }))
                .await;
        }

        // `/workflow`: opening block of a scripted workflow: phases, members
        // that open their thread, and the script behind "Show full script".
        if lower.contains("/workflow") {
            let member = |title: &str, status: &str, progress: Option<&str>| {
                fondation_protocol::WorkflowMember {
                    id: format!("wfm_{}", uuid::Uuid::now_v7().simple()),
                    title: title.into(),
                    status: status.into(),
                    progress: progress.map(String::from),
                    child_thread_id: Some(format!("thr_{}", uuid::Uuid::now_v7().simple())),
                }
            };
            let script = (1..=24)
                .map(|i| format!("step {i}: agent(\"phase-{}\", brief_{i})", (i - 1) / 8 + 1))
                .collect::<Vec<_>>()
                .join("\n");
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::WorkflowOpening {
                        workflow: fondation_protocol::WorkflowOpening {
                            title: "Release notes".into(),
                            description: Some(
                                "Collect the merged changes, then write the notes.".into(),
                            ),
                            agents: Some("3 agents".into()),
                            phases: vec![
                                fondation_protocol::WorkflowPhase {
                                    title: "Research".into(),
                                    members: vec![
                                        member(
                                            "Scan merged PRs",
                                            "completed",
                                            Some("Found 12 merged pull requests"),
                                        ),
                                        member(
                                            "Read changelog",
                                            "running",
                                            Some("Reading CHANGELOG.md"),
                                        ),
                                    ],
                                },
                                fondation_protocol::WorkflowPhase {
                                    title: "Write".into(),
                                    members: vec![member("Draft notes", "pending", None)],
                                },
                                // A phase whose agents have not started yet.
                                fondation_protocol::WorkflowPhase {
                                    title: "Publish".into(),
                                    members: vec![],
                                },
                            ],
                            unphased_members: vec![],
                            script,
                        },
                    },
                }))
                .await;
        }

        if lower.contains("/hang") {
            let keep = tx.clone();
            tokio::spawn(async move {
                let _keep = keep;
                std::future::pending::<()>().await;
            });
            return Ok(());
        }

        if lower.contains("/todo")
            && !lower.contains("/todo burst")
            && !lower.contains("/todo clear")
        {
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::TodoList {
                        items: vec![
                            TodoEntry {
                                title: "Compiler le workspace Rust".into(),
                                status: "done".into(),
                            },
                            TodoEntry {
                                title: "Connecter le flux WebSocket temps réel".into(),
                                status: "done".into(),
                            },
                            TodoEntry {
                                title: "Valider macOS & iOS Simulator".into(),
                                status: "in_progress".into(),
                            },
                        ],
                    },
                }))
                .await;
        }

        let cmd_id = format!("cmd_{}", uuid::Uuid::now_v7().simple());
        // `/toolfail` : la commande échoue (exit 101, "tool call failed") ; `/bigoutput` : sortie plus
        // grande que le tampon du daemon (début perdu, "Earlier output not shown").
        let tool_fails = lower.contains("/toolfail");
        let big_output = lower.contains("/bigoutput");
        let _ = tx
            .send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 3,
                updated_at_ms: now + 3,
                kind: TurnItemKind::CommandExecution {
                    command_id: cmd_id.clone(),
                    command: if big_output {
                        "cargo build -vv".into()
                    } else {
                        "cargo test -p fondation-protocol".into()
                    },
                    cwd: Some(req.cwd.display().to_string()),
                    exit_code: Some(if tool_fails { 101 } else { 0 }),
                    duration_ms: Some(12),
                    background: false,
                },
            }))
            .await;
        let data: Vec<u8> = if tool_fails {
            b"running 2 tests\ntest tests::wire_frame_roundtrip_and_compression ... FAILED\ntest result: FAILED. 1 passed; 1 failed\nerror: test failed, to rerun pass `-p fondation-protocol --lib`\n".to_vec()
        } else if big_output {
            (0..24_000)
                .map(|i| format!("   Compiling crate-{i:05} v0.1.0 (verbose build line padding)\n"))
                .collect::<String>()
                .into_bytes()
        } else {
            b"running 2 tests\ntest tests::capability_clamp_never_emulates_unsupported_mode ... ok\ntest tests::wire_frame_roundtrip_and_compression ... ok\ntest result: ok. 2 passed; 0 failed\n".to_vec()
        };
        let _ = tx
            .send(ProviderEvent::CommandOutput {
                command_id: cmd_id,
                data,
            })
            .await;
        // `/filechange` : ajoute une modification de fichier (carte outil dépliable, "Open diff").
        if lower.contains("/filechange") {
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 4,
                    updated_at_ms: now + 4,
                    kind: TurnItemKind::FileChange {
                        path: "src/lib.rs".into(),
                        added: 12,
                        removed: 3,
                        status: "modified".into(),
                    },
                }))
                .await;
        }

        let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        // `/echo <markdown>` rejoue mot pour mot la réponse donnée (fixtures de parité visuelle).
        let trimmed = req.text.trim_start();
        // FONDATION_REPLAY_FIXTURES=<fichier JSON {prompt: réponse}> pour des réponses scriptées.
        let fixture = std::env::var("FONDATION_REPLAY_FIXTURES")
            .ok()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .and_then(|raw| {
                serde_json::from_str::<std::collections::HashMap<String, String>>(&raw).ok()
            })
            .and_then(|m| m.get(req.text.trim()).cloned());
        let reply = if let Some(f) = fixture {
            f
        } else if let Some(rest) = trimmed.strip_prefix("/echo") {
            rest.trim_start_matches([' ', '\n']).to_string()
        } else {
            format!(
                "[Replay] Exécuté sur `{}` ({:?}) pour : « {} ».\n\nToutes les assertions déterministes sont validées par `fondationd`.",
                req.cwd.display(),
                req.runtime_mode,
                req.text
            )
        };
        // FONDATION_REPLAY_STREAM_CHARS=<n> (opt-in, perf benches): stream the reply in
        // n-char chunks like a real provider (same item id, `streaming: true`), pausing
        // FONDATION_REPLAY_STREAM_DELAY_MS (default 0) between chunks.
        let stream_chars = std::env::var("FONDATION_REPLAY_STREAM_CHARS")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .filter(|n| *n > 0);
        if let Some(step) = stream_chars {
            let delay = std::env::var("FONDATION_REPLAY_STREAM_DELAY_MS")
                .ok()
                .and_then(|v| v.parse::<u64>().ok())
                .unwrap_or(0);
            let chars: Vec<(usize, char)> = reply.char_indices().collect();
            let mut shown = step;
            while shown < chars.len() {
                let end = chars[shown].0;
                let _ = tx
                    .send(ProviderEvent::ItemUpserted(TurnItem {
                        id: msg_id.clone(),
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now + 4,
                        updated_at_ms: now_ms(),
                        kind: TurnItemKind::AssistantMessage {
                            text: reply[..end].to_string(),
                            streaming: true,
                        },
                    }))
                    .await;
                if delay > 0 {
                    tokio::time::sleep(std::time::Duration::from_millis(delay)).await;
                }
                shown += step;
            }
        }
        let _ = tx
            .send(ProviderEvent::ItemUpserted(TurnItem {
                id: msg_id,
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 4,
                updated_at_ms: if stream_chars.is_some() {
                    now_ms().max(now + 4)
                } else {
                    now + 4
                },
                kind: TurnItemKind::AssistantMessage {
                    text: reply,
                    streaming: false,
                },
            }))
            .await;
        // `/tokens`: the turn reports usage like a real provider (usage ledger tests).
        if lower.contains("/tokens") {
            let _ = tx
                .send(ProviderEvent::TurnUsage {
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    usage: TurnUsage {
                        input_tokens: 1_200,
                        output_tokens: 340,
                        cache_read_tokens: 8_000,
                        cache_write_tokens: 500,
                        reasoning_tokens: 0,
                        cost_usd: 0.0,
                        model: Some("claude-sonnet-4-5".into()),
                    },
                })
                .await;
        }

        let _ = tx
            .send(ProviderEvent::TurnCompleted {
                thread_id: req.thread_id,
                run_id: req.run_id,
            })
            .await;
        Ok(())
    }

    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError> {
        // `notify_one` keeps a permit, so a Stop that lands between two steps is not lost.
        if let Some(signal) = self.stops.lock().get(thread_id) {
            signal.notify_one();
        }
        Ok(())
    }

    async fn resolve_request(
        &self,
        _thread_id: &str,
        request_id: &str,
        approved: bool,
        text: Option<String>,
    ) -> Result<(), ProviderError> {
        if let Some(tx) = self.pending_resolvers.lock().remove(request_id) {
            let _ = tx.send((approved, text));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn slow_consumer_backpressures_without_loss() {
        let adapter = std::sync::Arc::new(ReplayAdapter::new("replay"));
        let (tx, mut rx) = mpsc::channel(8);
        let req = TurnRequest {
            thread_id: "thr_burst".into(),
            run_id: "run_burst".into(),
            cwd: std::env::temp_dir(),
            text: "/burst 1000".into(),
            model_id: None,
            provider_session_id: None,
            runtime_mode: Default::default(),
            interaction_mode: Default::default(),
            mcp_endpoint_url: None,
            session_mcp: Default::default(),
            handoff_context: None,
            memory_context: None,
            model_options: None,
            env: vec![],
            lost_session_replay: None,
        };
        let a = std::sync::Arc::clone(&adapter);
        let turn = tokio::spawn(async move { a.run_turn(req, tx).await });
        let mut seen = Vec::new();
        let mut events = 0usize;
        while let Some(ev) = rx.recv().await {
            events += 1;
            if events.is_multiple_of(100) {
                tokio::time::sleep(std::time::Duration::from_millis(1)).await;
            }
            if let ProviderEvent::ItemUpserted(item) = ev
                && let TurnItemKind::AssistantMessage { text, .. } = item.kind
            {
                seen.push(text.parse::<usize>().unwrap());
            }
        }
        turn.await.unwrap().unwrap();
        assert_eq!(seen.len(), 1000, "no event lost");
        assert!(seen.windows(2).all(|w| w[0] + 1 == w[1]), "order kept");
    }
}
