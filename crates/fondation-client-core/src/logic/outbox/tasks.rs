//! The new chats that are not on a machine yet (`MobileThreadB1Outbox`): written while the
//! machine was away, they leave when it answers. Their unsent drafts are in `drafts`.

use serde::{Deserialize, Serialize};

use super::send_state::{QueueOutcome, queue_outcome};
use crate::logic::composer::send::{NewThread, OutgoingTurn};
use crate::logic::composer::{new_key, new_thread_id};
use crate::logic::models::routing::TurnOptions;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

const BUCKET: &str = "queuedTasks";

/// A new chat that waits. Its ids are made once: a lost answer never makes a second chat.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, uniffi::Record)]
pub struct QueuedTask {
    pub id: String,
    /// The machine it was written for, as the app names it.
    pub machine: String,
    pub project_id: String,
    /// First line of the text, for the list.
    pub title: String,
    pub text: String,
    pub created_at_ms: i64,
    pub provider: Option<String>,
    pub model: Option<String>,
    pub runtime_mode: Option<String>,
    pub options: TurnOptions,
    pub use_worktree: bool,
    pub base_branch: Option<String>,
    pub thread_id: String,
    pub create_key: String,
    pub run_id: String,
    pub send_key: String,
    /// Why the machine refused it: it stays in the list until the user edits or deletes it.
    pub refused: Option<String>,
}

/// Name of an unsent chat: the first line that says something, 80 characters at most.
#[uniffi::export]
pub fn pending_task_title(text: String) -> String {
    let line = text.lines().map(swift::trim).find(|l| !l.is_empty());
    line.map_or("New task".into(), |l| l.chars().take(80).collect())
}

fn all(state: &DeviceState) -> Vec<QueuedTask> {
    let mut list: Vec<QueuedTask> = state
        .all(BUCKET)
        .into_values()
        .filter_map(|v| serde_json::from_value(v).ok())
        .collect();
    list.sort_by(|a, b| (b.created_at_ms, &b.id).cmp(&(a.created_at_ms, &a.id)));
    list
}

/// Keeps a new chat on the disk. An error: it is not kept, the text stays in the composer.
#[uniffi::export]
pub fn queue_task(
    state: &DeviceState,
    machine: String,
    new: NewThread,
    turn: OutgoingTurn,
    now_ms: i64,
) -> Result<QueuedTask, StateError> {
    let task = QueuedTask {
        id: new_key(),
        machine,
        project_id: new.project_id,
        title: pending_task_title(turn.text.clone()),
        text: turn.text,
        created_at_ms: now_ms,
        provider: turn.provider,
        model: turn.model,
        runtime_mode: turn.runtime_mode,
        options: turn.options,
        use_worktree: new.use_worktree,
        base_branch: new.base_branch,
        thread_id: new.thread_id.unwrap_or_else(new_thread_id),
        create_key: new.idempotency_key.unwrap_or_else(new_key),
        run_id: new_key(),
        send_key: new_key(),
        refused: None,
    };
    state.put(BUCKET, &task.id, serde_json::json!(task))?;
    Ok(task)
}

/// The ones of a machine, newest first.
#[uniffi::export]
pub fn queued_tasks(state: &DeviceState, machine: String) -> Vec<QueuedTask> {
    let mut list = all(state);
    list.retain(|t| t.machine == machine);
    list
}

/// Edited or deleted.
#[uniffi::export]
pub fn drop_queued_task(state: &DeviceState, id: String) -> Result<(), StateError> {
    state.delete(BUCKET, &id)
}

/// The chat to create.
#[uniffi::export]
pub fn queued_task_thread(task: QueuedTask) -> NewThread {
    NewThread {
        project_id: task.project_id,
        title: swift::trim(&task.text).chars().take(60).collect(),
        provider: task.provider,
        model: task.model,
        runtime_mode: task.runtime_mode,
        interaction_mode: None,
        use_worktree: task.use_worktree,
        base_branch: task.base_branch,
        is_side_chat: false,
        parent_thread_id: None,
        thread_id: Some(task.thread_id),
        idempotency_key: Some(task.create_key),
    }
}

/// Its message, once the chat is there.
#[uniffi::export]
pub fn queued_task_turn(task: QueuedTask) -> OutgoingTurn {
    OutgoingTurn {
        thread_id: task.thread_id,
        text: task.text,
        provider: task.provider,
        model: task.model,
        runtime_mode: task.runtime_mode,
        options: task.options,
        run_id: Some(task.run_id),
        idempotency_key: Some(task.send_key),
        ..Default::default()
    }
}

/// The machine answered to the create. `true`: the chat is there, send its message then drop the
/// task. A refusal is kept with the task; anything else is tried again.
#[uniffi::export]
pub fn queued_task_answered(
    state: &DeviceState,
    id: String,
    status: u16,
    failure: Option<String>,
) -> Result<bool, StateError> {
    match queue_outcome(status) {
        QueueOutcome::Sent => Ok(true),
        QueueOutcome::RetryLater => Ok(false),
        QueueOutcome::Refused => {
            if let Some(mut t) = all(state).into_iter().find(|t| t.id == id) {
                let said = failure.filter(|f| !f.trim().is_empty());
                t.refused = Some(said.unwrap_or_else(|| "An error occurred.".into()));
                state.put(BUCKET, &id, serde_json::json!(t))?;
            }
            Ok(false)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn new(project: &str) -> NewThread {
        NewThread {
            project_id: project.into(),
            title: String::new(),
            provider: None,
            model: None,
            runtime_mode: None,
            interaction_mode: None,
            use_worktree: true,
            base_branch: Some("main".into()),
            is_side_chat: false,
            parent_thread_id: None,
            thread_id: None,
            idempotency_key: None,
        }
    }
    fn turn(text: &str) -> OutgoingTurn {
        OutgoingTurn {
            text: text.into(),
            model: Some("m".into()),
            options: TurnOptions {
                effort: Some("high".into()),
                ..Default::default()
            },
            ..Default::default()
        }
    }

    #[test]
    fn a_task_keeps_its_ids_until_the_machine_has_it() {
        let state = DeviceState::in_memory();
        let queue =
            |text: &str, at| queue_task(&state, "lan:a".into(), new("p"), turn(text), at).unwrap();
        let a = queue("\n  Fix it \nplease", 1);
        let b = queue("Second", 2);
        queue_task(&state, "lan:b".into(), new("p"), turn("Other"), 3).unwrap();
        let list = queued_tasks(&state, "lan:a".into());
        assert_eq!(list, [b.clone(), a.clone()], "newest first, one machine");
        assert_eq!(a.title, "Fix it");
        let made = queued_task_thread(a.clone());
        assert_eq!(
            (made.thread_id.as_deref(), made.base_branch.as_deref()),
            (Some(a.thread_id.as_str()), Some("main"))
        );
        let sent = queued_task_turn(a.clone());
        assert_eq!(
            (sent.thread_id, sent.idempotency_key),
            (a.thread_id.clone(), Some(a.send_key.clone()))
        );
        assert_eq!(sent.options.effort.as_deref(), Some("high"));

        assert!(!queued_task_answered(&state, a.id.clone(), 0, None).unwrap());
        assert!(!queued_task_answered(&state, a.id.clone(), 503, None).unwrap());
        assert_eq!(queued_tasks(&state, "lan:a".into())[1].refused, None);
        assert!(
            !queued_task_answered(&state, a.id.clone(), 404, Some("No project".into())).unwrap()
        );
        assert_eq!(
            queued_tasks(&state, "lan:a".into())[1].refused.as_deref(),
            Some("No project")
        );
        assert!(queued_task_answered(&state, b.id.clone(), 200, None).unwrap());
        drop_queued_task(&state, b.id).unwrap();
        assert_eq!(queued_tasks(&state, "lan:a".into()).len(), 1);
        assert_eq!(pending_task_title(" \n ".into()), "New task");
    }
}
