//! What the person said, as far as the turn in progress of a chat goes: the main chat's agent acts
//! in other chats on these words only (#28).

use fondation_orchestrator::{LIMIT_RESUME_LABEL, OrchestratorState, current_run_id};
use fondation_protocol::main_chat::MAIN_CHAT_ID;
use fondation_protocol::{
    QueuedSender, TurnItem, TurnItemKind, USER_INPUT_CLOSED, USER_INPUT_DISMISSED, UserInputAnswer,
};

use crate::FondationRuntime;
use crate::restart_resume::RESUME_SENDER_LABEL;

/// Rows of the chat searched for the person's words.
const ASKED_ROWS: u32 = 200;

/// A message Fondation sent to go on with the turn before it: after a restart, after a usage limit.
fn goes_on(sender: &QueuedSender) -> bool {
    sender.attribution == "app"
        && matches!(
            sender.label.as_deref(),
            Some(RESUME_SENDER_LABEL | LIMIT_RESUME_LABEL)
        )
}

/// A message of run `run`: its words and who sent it.
fn message<'a>(i: &'a TurnItem, run: &str) -> Option<(&'a str, Option<&'a QueuedSender>)> {
    match &i.kind {
        TurnItemKind::UserMessage { text, sender, .. } if i.run_id == run => {
            Some((text, sender.as_ref()))
        }
        _ => None,
    }
}

/// The turn that run `run` goes on with, if it does: "Retry" adds no message after the failure,
/// and Fondation's own "Continue" says so.
fn before<'a>(rows: &'a [TurnItem], run: &str) -> Option<&'a str> {
    let first = rows.iter().position(|i| message(i, run).is_some());
    let end = match first {
        Some(n) if message(&rows[n], run)?.1.is_some_and(goes_on) => n,
        Some(_) => return None,
        None => rows.len(),
    };
    let last = rows[..end]
        .iter()
        .rposition(|i| matches!(i.kind, TurnItemKind::UserMessage { .. }))?;
    let failed = || {
        rows[last..]
            .iter()
            .any(|i| i.run_id != run && matches!(i.kind, TurnItemKind::Error { .. }))
    };
    (first.is_some() || failed()).then_some(rows[last].run_id.as_str())
}

/// What the person chose or typed on a question of run `run`, without the words of the question.
fn answers(i: &TurnItem, run: &str) -> Vec<String> {
    let TurnItemKind::UserInputRequest {
        answer: Some(answer),
        answers,
        questions,
        ..
    } = &i.kind
    else {
        return vec![];
    };
    if i.run_id != run || [USER_INPUT_CLOSED, USER_INPUT_DISMISSED].contains(&answer.as_str()) {
        return vec![];
    }
    if questions.is_empty() {
        return vec![answer.clone()];
    }
    answers
        .values()
        .flat_map(|a| match a {
            UserInputAnswer::Text(t) => vec![t.clone()],
            UserInputAnswer::Choices(c) => c.clone(),
        })
        .collect()
}

/// What the person said in the turn in progress of `thread_id`: the messages they typed, and in
/// the main chat their answers to its own questions. A turn that a bot, an automation or another
/// agent started has none: it changes nothing elsewhere.
pub(super) fn person_turn(
    rt: &FondationRuntime,
    state: &OrchestratorState,
    thread_id: &str,
) -> Result<Vec<String>, String> {
    let rows = rt
        .store
        .get_thread_page(thread_id, None, ASKED_ROWS)
        .map(|p| p.items)
        .unwrap_or_default();
    let mut at = state
        .threads
        .get(thread_id)
        .filter(|t| fondation_orchestrator::thread_is_working(&t.run_state))
        .and_then(|t| current_run_id(&t.run_state));
    // The run in progress, and those it goes on with.
    let mut runs: Vec<&str> = Vec::new();
    while let Some(run) = at.filter(|r| !runs.contains(r)) {
        runs.push(run);
        at = before(&rows, run);
    }
    let started_by_person = runs.last().is_some_and(|run| {
        rows.iter()
            .find_map(|i| message(i, run))
            .is_some_and(|(_, by)| by.is_none())
    });
    if !started_by_person {
        return Err("Only a message of the person can lead to this. Tell them what you would do and wait for their answer.".into());
    }
    let mut said = Vec::new();
    for i in &rows {
        for run in &runs {
            if let Some((text, None)) = message(i, run) {
                said.push(text.to_string());
            }
            if thread_id == MAIN_CHAT_ID {
                said.extend(answers(i, run));
            }
        }
    }
    Ok(said)
}

/// Who sent the message that the turn in progress answers, when it is not the person.
pub(super) fn other_author(
    rt: &FondationRuntime,
    state: &OrchestratorState,
    thread_id: &str,
) -> Option<QueuedSender> {
    let run = current_run_id(&state.threads.get(thread_id)?.run_state)?;
    let page = rt.store.get_thread_page(thread_id, None, ASKED_ROWS).ok()?;
    let (_, by) = page.items.iter().find_map(|i| message(i, run))?;
    by.filter(|s| !goes_on(s)).cloned()
}

/// Lowercase words, without the punctuation around them, so a quote matches as it was typed.
fn words(text: &str) -> String {
    text.split_whitespace()
        .map(|w| {
            w.trim_matches(|c: char| !c.is_alphanumeric())
                .to_lowercase()
        })
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

/// The quoted words must be in the message of the person this turn answers: all of it, or three
/// words of it at least, so that an old request or a common word allows nothing. `field` names the
/// quote in the refusal.
pub(crate) fn asked_by_person(
    rt: &FondationRuntime,
    state: &OrchestratorState,
    thread_id: &str,
    field: &str,
    quote: &str,
) -> Result<(), String> {
    let quote = words(quote);
    let found = !quote.is_empty()
        && person_turn(rt, state, thread_id)?.iter().any(|m| {
            let m = words(m);
            m == quote
                || (quote.split(' ').count() >= 3
                    && format!(" {m} ").contains(&format!(" {quote} ")))
        });
    if found {
        Ok(())
    } else {
        Err(format!(
            "{field} is not in the message you are answering. Copy at least three of the person's words exactly, or ask them first."
        ))
    }
}
