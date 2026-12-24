//! Secret cards in a chat: the standard approval card, and a question when several items could
//! be the one. The card carries names; the value never enters the timeline.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use async_trait::async_trait;
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, DomainEvent, OrchestrationCommand, RunState,
    SECRET_APPROVAL_PREFIX, TurnItem, TurnItemKind, USER_INPUT_CLOSED, USER_INPUT_DISMISSED,
    UserInputAnswer, UserInputOption, UserInputQuestion,
};
use parking_lot::Mutex;
use tokio::sync::{broadcast, oneshot};

use super::broker::{Approver, Pick, Reply, SecretCard};
use super::site::Site;
use super::types::{Ask, Destination, Requester, WantedField};
use crate::thread::no_project::NO_PROJECT_ID;
use crate::{CoreRuntime, now_ms};

const QUESTION: &str = "item";
const NONE_OF_THESE: &str = "none";

struct Answer {
    approved: bool,
    text: Option<String>,
    answers: BTreeMap<String, UserInputAnswer>,
}

static WAITING: LazyLock<Mutex<HashMap<String, oneshot::Sender<Answer>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Hands the user's answer to the waiting request. True when `request_id` is a secret card, also
/// one nobody waits for any more: such an answer never reaches the provider.
pub fn resolve_card(
    request_id: &str,
    approved: bool,
    text: Option<&str>,
    answers: &BTreeMap<String, UserInputAnswer>,
) -> bool {
    if !request_id.starts_with(SECRET_APPROVAL_PREFIX) {
        return false;
    }
    if let Some(tx) = WAITING.lock().remove(request_id) {
        let _ = tx.send(Answer {
            approved,
            text: text.map(String::from),
            answers: answers.clone(),
        });
    }
    true
}

/// The turn a new card belongs to (or the standalone run) and its position.
pub(crate) fn card_place(rt: &CoreRuntime, thread_id: &str) -> (String, u64) {
    let st = rt.store.load_orchestrator_state().unwrap_or_default();
    let ordinal = *st.next_ordinal.get(thread_id).unwrap_or(&2);
    // Inside a live turn (also one already waiting on another card) the card belongs to that run.
    // Outside any turn it is a standalone card (B11): shown and counted, the run state untouched,
    // so the thread can still take messages and a checkpoint never wipes it.
    let run_id = match st.threads.get(thread_id).map(|t| &t.run_state) {
        Some(RunState::Running { run_id, .. })
        | Some(RunState::Starting { run_id, .. })
        | Some(RunState::AwaitingInput { run_id, .. }) => run_id.clone(),
        _ => fondation_orchestrator::STANDALONE_REQUEST_RUN_ID.to_string(),
    };
    (run_id, ordinal)
}

/// Who a chat asks for: the bot or automation the assembly names, else the chat's project. A
/// chat without a project stands for itself.
pub fn requester_of(rt: &CoreRuntime, thread_id: &str) -> Requester {
    if let Some(r) = rt.secrets.identity(thread_id) {
        return r;
    }
    let of_thread = || Requester {
        key: format!("thread:{thread_id}"),
        title: "an agent in this chat".into(),
    };
    let Ok(page) = rt.store.get_thread_page(thread_id, None, 1) else {
        return of_thread();
    };
    let project = page.thread.project_id;
    if project.is_empty() || project == NO_PROJECT_ID {
        return of_thread();
    }
    let name = rt
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|s| s.projects.get(&project).map(|p| p.name.clone()))
        .unwrap_or_else(|| "this project".into());
    Requester {
        key: format!("project:{project}"),
        title: format!("an agent in {name}"),
    }
}

/// A request made from a chat, with its requester, session and turn filled in.
pub fn thread_ask(
    rt: &CoreRuntime,
    thread_id: &str,
    names: Vec<String>,
    site: Option<Site>,
    fields: Vec<WantedField>,
    destination: Destination,
    timeout: Duration,
) -> Ask {
    let (run, _) = card_place(rt, thread_id);
    Ask {
        requester: requester_of(rt, thread_id),
        session: thread_id.to_string(),
        run: (run != fondation_orchestrator::STANDALONE_REQUEST_RUN_ID).then_some(run),
        names,
        reason: String::new(),
        site,
        item: None,
        fields,
        destination,
        timeout,
    }
}

/// Shows the cards of a request in the chat it comes from.
pub struct ThreadApprover {
    pub rt: Arc<CoreRuntime>,
    pub thread_id: String,
    /// The card belongs to no turn: it stays open when the turn that caused it ends. For a request
    /// that no tool call waits for.
    pub standalone: bool,
}

impl ThreadApprover {
    /// Opens the card and waits. `None`: no answer in time, or the card closed with its turn.
    async fn ask(
        &self,
        card: &SecretCard,
        kind: TurnItemKind,
        timeout: Duration,
    ) -> Option<Answer> {
        let request_id = card.request_id.clone();
        let (mut run_id, ordinal) = card_place(&self.rt, &self.thread_id);
        if self.standalone {
            run_id = fondation_orchestrator::STANDALONE_REQUEST_RUN_ID.into();
        }
        let now = now_ms();
        let events = self.rt.events_tx.subscribe();
        let (tx, rx) = oneshot::channel();
        WAITING.lock().insert(request_id.clone(), tx);
        if let Err(e) = self.rt.dispatch(CommandEnvelope {
            idempotency_key: format!("req_{request_id}"),
            command: OrchestrationCommand::ProviderRequestOpened {
                thread_id: self.thread_id.clone(),
                run_id: run_id.clone(),
                item: TurnItem {
                    id: format!("itm_{request_id}"),
                    thread_id: self.thread_id.clone(),
                    run_id,
                    ordinal,
                    created_at_ms: now,
                    updated_at_ms: now,
                    kind,
                },
            },
        }) {
            WAITING.lock().remove(&request_id);
            tracing::warn!(error = %e, "secret_card_open_failed");
            return None;
        }
        tracing::info!(request_id = %request_id, kind = card.kind, "secret_card_opened");
        let mut open = OpenCard {
            approver: self,
            card,
            waits: true,
        };
        tokio::select! {
            biased;
            answer = rx => {
                open.waits = false;
                // Closed with its turn, or by Stop: nobody answered.
                answer.ok().filter(|a| a.text.as_deref() != Some(USER_INPUT_CLOSED))
            }
            _ = closed_with_its_turn(events, request_id) => {
                open.waits = false;
                None
            }
            _ = tokio::time::sleep(timeout) => None,
        }
    }

    /// Closes a card nobody answered: it can no longer allow anything.
    fn expire(&self, card: &SecretCard) {
        let (thread_id, request_id) = (self.thread_id.clone(), card.request_id.clone());
        let command = if card.kind == "choose" {
            OrchestrationCommand::RespondUserInput {
                thread_id,
                request_id,
                answer: USER_INPUT_CLOSED.into(),
                attachments: vec![],
                answers: BTreeMap::new(),
            }
        } else {
            OrchestrationCommand::RespondApproval {
                thread_id,
                request_id,
                decision: ApprovalDecision::Deny {
                    feedback: Some("timeout".into()),
                },
            }
        };
        if let Err(e) = self.rt.dispatch(CommandEnvelope {
            idempotency_key: format!("secret_close_{}", card.request_id),
            command,
        }) {
            tracing::warn!(error = %e, "secret_card_close_failed");
        }
    }
}

/// A card on screen. It closes without an answer when its time is over, and also when the caller
/// is gone: nobody would use the answer.
struct OpenCard<'a> {
    approver: &'a ThreadApprover,
    card: &'a SecretCard,
    waits: bool,
}

impl Drop for OpenCard<'_> {
    fn drop(&mut self) {
        WAITING.lock().remove(&self.card.request_id);
        if self.waits {
            self.approver.expire(self.card);
        }
    }
}

/// Ends once the card is closed and the answer had time to arrive on its own channel: the turn
/// that asked was stopped or its process ended.
async fn closed_with_its_turn(
    mut events: broadcast::Receiver<(u64, DomainEvent)>,
    request_id: String,
) {
    loop {
        match events.recv().await {
            Ok((_, DomainEvent::TurnItemUpserted(item))) => {
                let closed = match &item.kind {
                    TurnItemKind::ApprovalRequest {
                        request_id: id,
                        decision: Some(_),
                        ..
                    } => id == &request_id,
                    TurnItemKind::UserInputRequest {
                        request_id: id,
                        answer: Some(_),
                        ..
                    } => id == &request_id,
                    _ => false,
                };
                if closed {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    return;
                }
            }
            Ok(_) | Err(broadcast::error::RecvError::Lagged(_)) => {}
            Err(broadcast::error::RecvError::Closed) => return,
        }
    }
}

fn question(card: &SecretCard) -> UserInputQuestion {
    let mut options: Vec<UserInputOption> = card
        .items
        .iter()
        .enumerate()
        .map(|(i, item)| UserInputOption {
            label: item.title.clone(),
            description: Some(
                [
                    Some(item.source_title.clone()),
                    item.vault.as_ref().map(|v| format!("vault {v}")),
                    item.account.clone(),
                    item.site.clone(),
                ]
                .into_iter()
                .flatten()
                .collect::<Vec<_>>()
                .join(", "),
            ),
            value: Some(i.to_string()),
            preview: None,
        })
        .collect();
    options.push(UserInputOption {
        label: "None of these".into(),
        description: Some("Type the value instead".into()),
        value: Some(NONE_OF_THESE.into()),
        preview: None,
    });
    UserInputQuestion {
        id: QUESTION.into(),
        header: "Password manager".into(),
        question: format!("{}\n\n{}", card.title, card.detail.replace('\n', "  \n")),
        options,
        multi_select: false,
        min_selections: None,
        // No free text: a password typed there would stay in the chat.
        allow_custom_answer: Some(false),
        initial_answer: None,
        required: Some(true),
    }
}

#[async_trait]
impl Approver for ThreadApprover {
    async fn approve(&self, card: &SecretCard, timeout: Duration) -> Reply {
        let kind = TurnItemKind::ApprovalRequest {
            request_id: card.request_id.clone(),
            title: card.title.clone(),
            command: Some(card.detail.clone()),
            hook_digest: None,
            subagent_name: Some(card.requester.title.clone()),
            decision: None,
            preview_path: None,
            preview_target: None,
        };
        match self.ask(card, kind, timeout).await {
            Some(a) => Reply::Decision(ApprovalDecision::from_resolution(
                a.approved,
                a.text.as_deref(),
            )),
            None => Reply::NoAnswer,
        }
    }

    /// The same timeline item: its `request_id` says that it unlocks and allows no secret.
    async fn unlock(&self, card: &SecretCard, timeout: Duration) -> Reply {
        self.approve(card, timeout).await
    }

    async fn choose(&self, card: &SecretCard, timeout: Duration) -> Pick {
        let kind = TurnItemKind::UserInputRequest {
            request_id: card.request_id.clone(),
            prompt: card.title.clone(),
            options: vec![],
            answer: None,
            answer_attachments: vec![],
            multi_select: false,
            questions: vec![question(card)],
            answers: Default::default(),
            dismissible: true,
        };
        let Some(a) = self.ask(card, kind, timeout).await else {
            return Pick::NoAnswer;
        };
        if !a.approved || a.text.as_deref() == Some(USER_INPUT_DISMISSED) {
            return Pick::Refused;
        }
        let picked = match a.answers.get(QUESTION) {
            Some(UserInputAnswer::Text(t)) => Some(t.as_str()),
            Some(UserInputAnswer::Choices(c)) => c.first().map(String::as_str),
            None => None,
        };
        match picked {
            Some(NONE_OF_THESE) => Pick::NoneOfThese,
            Some(i) => i.parse().map_or(Pick::Refused, Pick::Item),
            None => Pick::Refused,
        }
    }
}
