//! The entries the main chat writes on its own.
//!
//! The watcher sleeps on the event bus. When a chat changes to a state that matters it waits a
//! moment for others to join, then compares the states of all chats with those already dealt with
//! and writes one row for what is new. Comparing states instead of reading events is what makes
//! it safe: a missed event, or a daemon that was down, changes nothing.
//!
//! An entry is a timeline row, not a message: it starts no turn, so the main chat can never wake
//! itself. Its agent reads the entries with the person's next message (`tools::take_context`).

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use fondation_orchestrator::OrchestratorState;
use fondation_protocol::main_chat::{ChatRef, ChatUpdate, ChatUpdates, MAIN_CHAT_ID, chat_event};
use fondation_protocol::{DomainEvent, RunState, ThreadSummary, TurnItem, TurnItemKind};
use tokio::sync::broadcast::error::RecvError;
use tokio::time::Instant;

use super::view::{self, Ended, Signal};
use super::{Doc, MainChat, service};
use crate::{FondationRuntime, coordinator, notice_presence, now_ms};

/// Run id of the entry rows, which belong to no turn.
const RUN_ID: &str = "main_chat";
/// Updates of one row. Questions and blocked chats are always kept.
const ROW_MAX: usize = 20;
/// Lines kept for the agent's next turn.
const UNREAD_MAX: usize = 40;
const REFS_MAX: usize = 4;
/// Rows of a chat read to describe its last turn.
const TAIL: u32 = 60;
/// A closed request is forgotten after this long.
const SEEN_MS: i64 = 24 * 60 * 60 * 1000;

/// How long changes wait for others before they are written.
#[derive(Clone, Copy)]
pub(super) struct Timing {
    /// After the last change.
    pub quiet: Duration,
    /// After the first one.
    pub max: Duration,
    /// After the start of the daemon: interrupted turns resume first.
    pub boot: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Self {
            quiet: Duration::from_secs(2),
            max: Duration::from_secs(10),
            boot: Duration::from_secs(5),
        }
    }
}

/// Starts the watcher, from `build_router`.
pub(crate) fn spawn(rt: &Arc<FondationRuntime>) {
    spawn_with(rt, Timing::default());
}

pub(super) fn spawn_with(rt: &Arc<FondationRuntime>, timing: Timing) {
    let Some(service) = service(rt) else {
        return;
    };
    let mut rx = rt.events_tx.subscribe();
    let rt = Arc::clone(rt);
    tokio::spawn(async move {
        let mut last = LastStates::default();
        let mut first = Instant::now();
        // The next write, if one is due. `None`: nothing runs until an event comes.
        let mut due = Some(first + timing.boot);
        let mut retry = false;
        loop {
            let changed = tokio::select! {
                biased;
                _ = rt.shutdown.cancelled() => break,
                ev = rx.recv() => match ev {
                    Ok((_, ev)) => last.changed(&ev) && service.is_on(),
                    Err(RecvError::Lagged(missed)) => {
                        tracing::warn!(missed, "main_chat_events_lagged");
                        service.is_on()
                    }
                    Err(RecvError::Closed) => break,
                },
                _ = service.wake.notified() => true,
                _ = tokio::time::sleep_until(due.unwrap_or(first)), if due.is_some() => {
                    retry = false;
                    due = match flush(&rt, &service, now_ms()) {
                        // A device that went away without a word stops counting then.
                        Ok(true) => {
                            retry = true;
                            Some(Instant::now()
                                + Duration::from_millis(notice_presence::STALE_MS as u64))
                        }
                        Ok(false) => None,
                        Err(e) => {
                            tracing::warn!(error = %e, "main_chat_entries_failed");
                            retry = true;
                            Some(Instant::now() + timing.max)
                        }
                    };
                    false
                }
            };
            if changed {
                let now = Instant::now();
                if due.is_none() || retry {
                    first = now;
                    retry = false;
                }
                due = Some((now + timing.quiet).min(first + timing.max));
            }
        }
    });
}

/// The part of each chat's state an entry can come from, to skip the many events of a turn that
/// only moves on.
#[derive(Default)]
struct LastStates(HashMap<String, LastState>);

/// Run state, run, open requests, then: messages wait, archived, settled.
type LastState = (std::mem::Discriminant<RunState>, String, u32, [bool; 3]);

impl LastStates {
    fn changed(&mut self, ev: &DomainEvent) -> bool {
        match ev {
            DomainEvent::ThreadUpserted(t) if t.id != MAIN_CHAT_ID => {
                let now = (
                    std::mem::discriminant(&t.run_state),
                    fondation_orchestrator::current_run_id(&t.run_state)
                        .unwrap_or_default()
                        .to_string(),
                    t.pending_approvals,
                    [
                        t.queued_turns > 0,
                        t.archived_at_ms.is_some(),
                        t.settled_at_ms.is_some(),
                    ],
                );
                if self.0.get(&t.id) == Some(&now) {
                    return false;
                }
                self.0.insert(t.id.clone(), now);
                true
            }
            DomainEvent::ThreadDeleted { thread_id } => {
                self.0.remove(thread_id);
                true
            }
            DomainEvent::TurnItemUpserted(i) if i.thread_id != MAIN_CHAT_ID => {
                view::decision_of(i).is_some()
            }
            _ => false,
        }
    }
}

/// Turns the main chat on. Turns that ended before are not news; open questions are, unless their
/// entry is there from the last time it was on: the entry goes on, and closes with its question.
pub(super) fn turn_on(rt: &FondationRuntime, service: &MainChat) -> Result<(), String> {
    let state = load(rt)?;
    let mut doc = service.doc.lock();
    let mut next = Doc {
        enabled: true,
        pending: doc.pending.clone(),
        ..Default::default()
    };
    // The main chat may have been deleted and made again meanwhile.
    next.open_rows = doc.open_rows.clone();
    next.open_rows
        .retain(|r| matches!(rt.store.item_ordinal(&r.id), Ok(Some(_))));
    for key in next
        .open_rows
        .iter()
        .chain(&next.pending)
        .flat_map(open_keys)
    {
        let at = doc.seen.get(&key).copied().unwrap_or_else(now_ms);
        next.seen.insert(key, at);
    }
    // Every ended turn, also that of a chat with an open plan or in the archive: it is no news
    // when the plan is closed or the chat comes back.
    for t in state.threads.values() {
        if matches!(
            t.run_state,
            RunState::Completed { .. } | RunState::Failed { .. }
        ) && let Some(run) = fondation_orchestrator::current_run_id(&t.run_state)
        {
            next.ended.insert(
                t.id.clone(),
                Ended {
                    run_id: run.into(),
                    at_ms: t.updated_at_ms,
                },
            );
        }
    }
    service.save(&rt.store, &mut doc, next)?;
    drop(doc);
    service.wake.notify_one();
    Ok(())
}

fn load(rt: &FondationRuntime) -> Result<Arc<OrchestratorState>, String> {
    rt.store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())
}

/// Chats a device shows right now.
fn on_screen() -> HashSet<String> {
    notice_presence::current()
        .devices
        .into_iter()
        .filter(|d| d.active)
        .filter_map(|d| d.viewing_thread_id)
        .collect()
}

/// Writes what is new since the last call: closes the entries whose state is over, then adds one
/// row for the states not dealt with yet. Returns whether a question is kept back because the
/// person has that chat open.
pub(super) fn flush(rt: &FondationRuntime, service: &MainChat, now: i64) -> Result<bool, String> {
    #[cfg(test)]
    service.looks.fetch_add(1, Ordering::Relaxed);
    let mut doc = service.doc.lock();
    if !doc.enabled {
        return Ok(false);
    }
    let state = load(rt)?;
    if !state.threads.contains_key(MAIN_CHAT_ID) {
        return Ok(false);
    }
    if let Some(row) = doc.pending.clone() {
        finish(rt, service, &mut doc, row)?;
    }
    let signals = view::signals(&state, fondation_bots::guard::is_bot_home_thread);
    clear_over(rt, service, &mut doc, &signals, now)?;

    let mut next = doc.clone();
    let looking = on_screen();
    let mut held = false;
    let mut due: Vec<Signal> = Vec::new();
    for s in signals {
        let known = if s.ends {
            next.ended
                .get(&s.thread_id)
                .is_some_and(|e| e.run_id == s.run_id)
        } else {
            next.seen.contains_key(&s.key)
        };
        if known {
            continue;
        }
        let seen_live = looking.contains(&s.thread_id);
        // The person may leave that chat without answering: the question is kept, not dropped.
        if seen_live && !s.ends {
            held = true;
            continue;
        }
        if s.ends {
            next.ended.insert(
                s.thread_id.clone(),
                Ended {
                    run_id: s.run_id.clone(),
                    at_ms: now,
                },
            );
        } else {
            next.seen.insert(s.key.clone(), now);
        }
        if !seen_live {
            due.push(s);
        }
    }
    next.ended.retain(|t, _| state.threads.contains_key(t));
    let open: HashSet<String> = next.open_rows.iter().flat_map(open_keys).collect();
    next.seen
        .retain(|k, at| now - *at < SEEN_MS || open.contains(k));
    if !due.is_empty() {
        let row = row_of(rt, &state, due, now);
        if let TurnItemKind::ChatUpdates(u) = &row.kind {
            next.unread.extend(u.updates.iter().map(super::tools::line));
            let extra = next.unread.len().saturating_sub(UNREAD_MAX);
            next.unread.drain(..extra);
        }
        next.pending = Some(row);
    }
    service.save(&rt.store, &mut doc, next)?;
    if let Some(row) = doc.pending.clone() {
        finish(rt, service, &mut doc, row)?;
    }
    service.held.store(held, Ordering::Relaxed);
    Ok(held)
}

/// Puts a decided row in the timeline and forgets it. Its id is the key: a row already there
/// (the daemon stopped just after it) is not written twice.
fn finish(
    rt: &FondationRuntime,
    service: &MainChat,
    doc: &mut Doc,
    row: TurnItem,
) -> Result<(), String> {
    write_row(rt, &format!("main_chat_row_{}", row.id), row.clone())?;
    let mut next = doc.clone();
    next.pending = None;
    if open_keys(&row).next().is_some() {
        next.open_rows.push(row);
    }
    service.save(&rt.store, doc, next)
}

/// Writes `row` at the end of the main chat, or in its place when it is there already.
pub(super) fn write_row(rt: &FondationRuntime, key: &str, mut row: TurnItem) -> Result<(), String> {
    rt.commit_projection(
        key,
        MAIN_CHAT_ID,
        |state| {
            if !state.threads.contains_key(MAIN_CHAT_ID) {
                return Err("the main chat no longer exists".to_string());
            }
            row.ordinal = match rt.store.item_ordinal(&row.id) {
                Ok(Some(o)) => o,
                _ => *state.next_ordinal.get(MAIN_CHAT_ID).unwrap_or(&2),
            };
            Ok(vec![DomainEvent::TurnItemUpserted(row)])
        },
        |e| e,
    )
    .map(|_| ())
}

/// Entries of a row that are not over, by key.
fn open_keys(row: &TurnItem) -> impl Iterator<Item = String> + '_ {
    let updates = match &row.kind {
        TurnItemKind::ChatUpdates(u) => u.updates.as_slice(),
        _ => &[],
    };
    updates
        .iter()
        .filter(|u| u.cleared_at_ms.is_none() && !u.key.starts_with("end:"))
        .map(|u| u.key.clone())
}

/// Marks the entries whose state is over: answered here or in the chat, resumed, stopped.
fn clear_over(
    rt: &FondationRuntime,
    service: &MainChat,
    doc: &mut Doc,
    signals: &[Signal],
    now: i64,
) -> Result<(), String> {
    let current: HashSet<&str> = signals.iter().map(|s| s.key.as_str()).collect();
    let mut next = doc.clone();
    let mut rows = Vec::new();
    for mut row in std::mem::take(&mut next.open_rows) {
        let mut touched = false;
        if let TurnItemKind::ChatUpdates(u) = &mut row.kind {
            for u in &mut u.updates {
                if u.cleared_at_ms.is_none()
                    && !u.key.starts_with("end:")
                    && !current.contains(u.key.as_str())
                {
                    u.cleared_at_ms = Some(now);
                    touched = true;
                }
            }
        }
        if touched {
            row.updated_at_ms = now;
            // The person may have cut the main chat above it ("Edit from here").
            if matches!(rt.store.item_ordinal(&row.id), Ok(None)) {
                continue;
            }
            write_row(
                rt,
                &format!("main_chat_clear_{}_{now}", row.id),
                row.clone(),
            )?;
        }
        if open_keys(&row).next().is_some() {
            rows.push(row);
        }
    }
    next.open_rows = rows;
    service.save(&rt.store, doc, next)
}

fn row_of(
    rt: &FondationRuntime,
    state: &OrchestratorState,
    mut due: Vec<Signal>,
    now: i64,
) -> TurnItem {
    let rank = |s: &Signal| match s.event {
        chat_event::NEEDS_DECISION => 0,
        chat_event::BLOCKED => 1,
        chat_event::FAILED => 2,
        _ => 3,
    };
    due.sort_by(|a, b| (rank(a), &a.thread_id, &a.key).cmp(&(rank(b), &b.thread_id, &b.key)));
    let keep = due.iter().filter(|s| rank(s) < 2).count().max(ROW_MAX);
    let more = due.len().saturating_sub(keep) as u32;
    due.truncate(keep);
    TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: MAIN_CHAT_ID.into(),
        run_id: RUN_ID.into(),
        ordinal: 0,
        created_at_ms: now,
        updated_at_ms: now,
        kind: TurnItemKind::ChatUpdates(ChatUpdates {
            updates: due
                .into_iter()
                .filter_map(|s| state.threads.get(&s.thread_id).map(|t| (s, t)))
                .map(|(s, t)| update_of(rt, state, t, s, now))
                .collect(),
            more,
        }),
    }
}

/// The entry of one state: names, the decision, and for a finished turn the start of its answer
/// and what it made.
fn update_of(
    rt: &FondationRuntime,
    state: &OrchestratorState,
    t: &ThreadSummary,
    s: Signal,
    now: i64,
) -> ChatUpdate {
    let finished = s.event == chat_event::FINISHED;
    // Only a card the state does not hold comes without its question.
    let unnamed = s.decision.as_ref().is_some_and(|d| d.question.is_empty());
    let items = if finished || unnamed {
        rt.store
            .get_thread_page(&t.id, None, TAIL)
            .map(|p| p.items)
            .unwrap_or_default()
    } else {
        vec![]
    };
    let mut decision = s.decision;
    if unnamed && let Some(d) = &mut decision {
        let found = items
            .iter()
            .rev()
            .filter_map(view::decision_of)
            .find(|i| i.request_id == d.request_id);
        if let Some(found) = found {
            *d = found;
        }
    }
    // From the first row of the turn: a page or a file carries the name of its tool as run id.
    let start = items.iter().position(|i| i.run_id == s.run_id);
    let run = || items[start.unwrap_or(items.len())..].iter();
    let detail = if finished {
        run()
            .filter_map(|i| match &i.kind {
                TurnItemKind::AssistantMessage { text, .. } if !text.trim().is_empty() => {
                    Some(coordinator::cut(text))
                }
                _ => None,
            })
            .next_back()
    } else {
        s.detail
    };
    let mut refs: Vec<ChatRef> = if finished {
        run().filter_map(ref_of).collect()
    } else {
        vec![]
    };
    refs.drain(..refs.len().saturating_sub(REFS_MAX));
    ChatUpdate {
        key: s.key,
        event: s.event.into(),
        thread_id: t.id.clone(),
        title: view::one_line(&t.title, 120),
        project_id: t.project_id.clone(),
        project_name: view::project_name(state, &t.project_id),
        run_id: s.run_id,
        at_ms: now,
        decision,
        detail,
        reset_at_ms: s.reset_at_ms,
        cleared_at_ms: None,
        refs,
    }
}

/// A media or artifact row of another chat, by reference: neither files nor pages are copied.
fn ref_of(i: &TurnItem) -> Option<ChatRef> {
    match &i.kind {
        TurnItemKind::Media { media, caption } => Some(ChatRef {
            item_id: i.id.clone(),
            title: caption.clone(),
            media: media.iter().take(REFS_MAX).cloned().collect(),
            artifact: None,
        }),
        TurnItemKind::HtmlVisual {
            title,
            artifact: Some(a),
            ..
        } => Some(ChatRef {
            item_id: i.id.clone(),
            title: Some(title.clone()),
            media: vec![],
            artifact: Some(a.clone()),
        }),
        _ => None,
    }
}
