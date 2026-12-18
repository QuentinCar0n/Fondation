//! Safety nets around the provider turn effects (chat reliability audit, parts B and C).
//!
//! - **Provider reports (C3).** Every command a provider event turns into is dispatched through
//!   [`FondationRuntime::report`]: a failure is always logged, and a report that ends or opens
//!   something (turn started, completed, failed, checkpoint, request, final item) is retried with
//!   a bounded backoff while the failure is the store's (a locked or busy database). Before, a
//!   busy database lost the final answer or the turn end and the thread stayed "working".
//! - **Orphaned runs (B5).** A turn whose adapter returned without a terminal event, or whose
//!   effect panicked, is failed with [`PROVIDER_EXITED_CODE`] instead of staying "working".
//! - **Keep-awake (B5).** The idle-sleep assertion of a turn is a guard: it ends with the turn,
//!   panics included.
//! - **Worktree gates (B6).** A thread's first turn waits for its `EnsureWorktree` effect and
//!   fails when the worktree cannot be created, instead of running in the main checkout.
//! - **Thread folder (REL1).** A turn, a compaction or a checkpoint never runs in the daemon's
//!   own directory: when the thread's folder cannot be resolved or no longer exists, the turn
//!   fails with [`THREAD_DIR_MISSING_CODE`], the checkpoint is `none` and the diff is empty.
//! - **Queue drain (B4, B12, C8).** A queued message leaves the queue only once its turn
//!   committed, under one idempotency key shared by the drain, "Send now" and "Resume queue".

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use fondation_protocol::{CommandEnvelope, CommandReceipt, OrchestrationCommand, RunState};
use parking_lot::Mutex;
use tokio::sync::watch;

use crate::FondationRuntime;

/// Failure code of a run whose provider ended without reporting how (B5).
pub const PROVIDER_EXITED_CODE: &str = "provider_exited";

/// Message of a run ended by [`PROVIDER_EXITED_CODE`].
pub const PROVIDER_EXITED_MESSAGE: &str =
    "The agent stopped without finishing the turn. Send the message again to retry.";

/// Failure code of a turn whose worktree could not be created (B6).
pub const WORKTREE_FAILED_CODE: &str = "worktree_failed";

/// Failure code of a turn whose thread folder is unknown or was deleted (REL1).
pub const THREAD_DIR_MISSING_CODE: &str = "thread_dir_missing";

/// Delays between attempts of a retried provider report (C3): about 8 s in all, beyond the
/// store's own 5 s busy timeout per attempt.
pub const REPORT_RETRY_DELAYS: [Duration; 5] = [
    Duration::from_millis(250),
    Duration::from_millis(500),
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(4),
];

/// Longest wait of a turn for its thread's worktree (fetch, checkout, `worktreeLayout.create`).
pub const WORKTREE_WAIT: Duration = Duration::from_secs(15 * 60);

/// Longest wait for a checkpoint's git capture before a `none` checkpoint ends the run (B8).
pub const CHECKPOINT_CAPTURE_TIMEOUT: Duration = Duration::from_secs(60);

/// A dispatch failure a retry can fix: the store failed (locked database, I/O), not the
/// orchestrator refusing the command.
pub fn is_transient(error: &str) -> bool {
    let e = error.to_ascii_lowercase();
    e.starts_with("sqlite error")
        || e.starts_with("io error")
        || e.contains("database is locked")
        || e.contains("database is busy")
}

/// Runs `attempt` until it succeeds, fails for good, or `delays` run out. Only transient
/// failures ([`is_transient`]) are retried. `on_error` sees every failure with its attempt
/// number (1-based).
pub async fn retry_transient<T>(
    delays: &[Duration],
    mut attempt: impl FnMut() -> Result<T, String>,
    mut on_error: impl FnMut(usize, &str),
) -> Result<T, String> {
    let mut n = 0;
    loop {
        n += 1;
        match attempt() {
            Ok(v) => return Ok(v),
            Err(e) => {
                on_error(n, &e);
                match delays.get(n - 1) {
                    Some(d) if is_transient(&e) => tokio::time::sleep(*d).await,
                    _ => return Err(e),
                }
            }
        }
    }
}

/// `run_id` is the thread's live run and nothing will end it but its provider: starting,
/// running, or waiting on a request of that run.
pub fn run_still_open(state: &RunState, run_id: &str) -> bool {
    match state {
        RunState::Starting { run_id: r, .. }
        | RunState::Running { run_id: r, .. }
        | RunState::AwaitingInput { run_id: r, .. } => r == run_id,
        _ => false,
    }
}

/// Prefix of an idempotency key, for logs (the rest is an id).
fn key_kind(key: &str) -> &str {
    key.split('_').next().unwrap_or(key)
}

impl FondationRuntime {
    /// Dispatches a command a provider event produced (C3). Every failure is logged with the
    /// key kind, the thread and the error. With `retry`, a transient failure is retried with
    /// [`REPORT_RETRY_DELAYS`]; the same idempotency key makes a retry after a commit that did
    /// land harmless.
    pub async fn report(
        self: &Arc<Self>,
        envelope: CommandEnvelope,
        retry: bool,
    ) -> Result<CommandReceipt, String> {
        let delays: &[Duration] = if retry { &REPORT_RETRY_DELAYS } else { &[] };
        let key = envelope.idempotency_key.clone();
        let thread_id = report_thread(&envelope.command)
            .unwrap_or_default()
            .to_string();
        let rt = Arc::clone(self);
        retry_transient(
            delays,
            || rt.dispatch(envelope.clone()),
            |attempt, e| {
                if is_transient(e) {
                    tracing::warn!(
                        kind = key_kind(&key),
                        thread_id = %thread_id,
                        attempt,
                        retry,
                        error = %e,
                        "provider_report_dispatch_failed"
                    );
                } else {
                    // The orchestrator refused it (a stale run, a stopped turn): expected now
                    // and then, never retried.
                    tracing::info!(
                        kind = key_kind(&key),
                        thread_id = %thread_id,
                        error = %e,
                        "provider_report_refused"
                    );
                }
            },
        )
        .await
    }

    /// Ends `run_id` with [`PROVIDER_EXITED_CODE`] when it is still open (B5): the adapter
    /// returned without a terminal event, or the effect driving it panicked.
    pub async fn end_orphaned_run(self: &Arc<Self>, thread_id: &str, run_id: &str, why: &str) {
        let open = self
            .store
            .load_orchestrator_state()
            .ok()
            .and_then(|st| st.threads.get(thread_id).map(|t| t.run_state.clone()))
            .is_some_and(|s| run_still_open(&s, run_id));
        if !open {
            return;
        }
        tracing::warn!(thread_id, run_id, why, "provider_turn_orphaned");
        let _ = self
            .report(
                CommandEnvelope {
                    idempotency_key: format!("exited_{run_id}"),
                    command: OrchestrationCommand::ProviderTurnFailed {
                        thread_id: thread_id.into(),
                        run_id: run_id.into(),
                        code: PROVIDER_EXITED_CODE.into(),
                        message: PROVIDER_EXITED_MESSAGE.into(),
                        detail: Some(why.into()),
                    },
                },
                true,
            )
            .await;
    }

    /// Sends the head of the thread's queue as a turn (B4, B12, C8). The message leaves the
    /// queue only after its turn committed, and the key `qsend_<run_id>` is shared with "Send
    /// now" and "Resume queue": of two concurrent senders one starts the turn and the other gets
    /// its receipt, so a run id never starts twice. Returns whether a turn was sent.
    pub fn drain_turn_queue(self: &Arc<Self>, thread_id: &str) -> bool {
        let q = match self.store.peek_queued_turn(thread_id) {
            Ok(Some(q)) => q,
            Ok(None) => return false,
            Err(e) => {
                tracing::warn!(thread_id, error = %e, "turn_queue_peek_failed");
                return false;
            }
        };
        // A thread that started another turn meanwhile keeps the message queued (a SendTurn
        // now would queue it a second time).
        let state = self
            .store
            .load_orchestrator_state()
            .ok()
            .and_then(|st| st.threads.get(thread_id).map(|t| t.run_state.clone()));
        if !state.as_ref().is_some_and(|s| {
            matches!(
                crate::turn_queue::send_now_mode(s),
                crate::turn_queue::SendNowMode::Turn
            ) && !matches!(s, RunState::PausedUsageLimit { .. })
        }) {
            tracing::info!(thread_id, run_id = %q.run_id, "turn_queue_drain_deferred_thread_busy");
            return false;
        }
        let sent = self.dispatch(CommandEnvelope {
            idempotency_key: queued_send_key(&q.run_id),
            command: crate::turn_queue::queued_turn_command(thread_id, &q),
        });
        match sent {
            Ok(_) => {
                match self.store.take_queued_turn(thread_id, &q.run_id) {
                    Ok(_) => self.publish_queue_change(thread_id),
                    // The turn started: the next drain finds its receipt and removes the row.
                    Err(e) => {
                        tracing::warn!(thread_id, run_id = %q.run_id, error = %e, "turn_queue_take_failed")
                    }
                }
                true
            }
            Err(e) => {
                // Nothing left the queue: the message is still first and the user sees it.
                tracing::warn!(thread_id, run_id = %q.run_id, error = %e, "turn_queue_send_failed_kept");
                false
            }
        }
    }
}

impl FondationRuntime {
    /// Settings > Providers > Environment variables, secrets read from their secret provider
    /// now (secret_providers.rs). Unresolved ones are left out and logged (names only).
    pub(crate) async fn resolve_provider_env(
        &self,
        provider_instance_id: &str,
    ) -> Vec<(String, String)> {
        let (env, errors) = crate::secret_providers::provider_env(
            |k| self.store.get_kv(k).ok().flatten(),
            provider_instance_id,
            crate::device_connectors::password_sources::find_op().as_deref(),
        )
        .await;
        for e in errors {
            tracing::warn!(provider = %provider_instance_id, "provider env secret unresolved: {e}");
        }
        env
    }

    /// The `RunCompaction` effect (B3): the provider's own compaction of the thread's native
    /// session. Real token counts (0 when the provider does not give them), the new session
    /// bound when the provider forked one. Any failure, a thread without a session included,
    /// ends the compaction with `CompactionFailed` and the reason.
    pub(crate) async fn run_compaction(self: &Arc<Self>, thread_id: String) {
        let thread = self
            .store
            .load_orchestrator_state()
            .ok()
            .and_then(|st| st.threads.get(&thread_id).cloned());
        let outcome = match thread {
            None => Err("The thread no longer exists.".to_string()),
            Some(t) => match (
                t.provider_session_id.clone(),
                self.providers.get(&t.provider_instance_id),
            ) {
                (None, _) => Err(
                    "This thread has no agent session to compact yet. Send a message first."
                        .to_string(),
                ),
                (Some(_), None) => Err(format!(
                    "The provider {} is not available.",
                    t.provider_instance_id
                )),
                // REL1: never compact in the daemon's own directory.
                (Some(session), Some(adapter)) => match self.existing_thread_dir(&thread_id) {
                    None => Err(
                        "The thread's folder no longer exists. Restore it, then compact again."
                            .to_string(),
                    ),
                    Some(cwd) => {
                        let req = fondation_providers::CompactionRequest {
                            thread_id: thread_id.clone(),
                            cwd,
                            provider_session_id: session,
                            model_id: t.model_id.clone(),
                            env: self.resolve_provider_env(&t.provider_instance_id).await,
                        };
                        adapter
                            .compact_session(&req)
                            .await
                            .map_err(|e| e.to_string())
                    }
                },
            },
        };
        let key = uuid::Uuid::now_v7().simple();
        match outcome {
            Ok(out) => {
                tracing::info!(
                    thread_id = %thread_id,
                    tokens_before = out.tokens_before.unwrap_or(0),
                    tokens_after = out.tokens_after.unwrap_or(0),
                    new_session = out.new_session_id.is_some(),
                    "compaction_completed"
                );
                // Bound first: a turn that starts right after the compaction resumes the new
                // session.
                if let Some(session_id) = out.new_session_id {
                    let _ = self
                        .report(
                            CommandEnvelope {
                                idempotency_key: format!("sess_{thread_id}_{session_id}"),
                                command: OrchestrationCommand::ProviderSessionBound {
                                    thread_id: thread_id.clone(),
                                    session_id,
                                },
                            },
                            true,
                        )
                        .await;
                }
                let _ = self
                    .report(
                        CommandEnvelope {
                            idempotency_key: format!("cmp_done_{thread_id}_{key}"),
                            command: OrchestrationCommand::CompactionCompleted {
                                thread_id,
                                tokens_before: out.tokens_before.unwrap_or(0),
                                tokens_after: out.tokens_after.unwrap_or(0),
                                background_fork: false,
                            },
                        },
                        true,
                    )
                    .await;
            }
            Err(message) => {
                tracing::warn!(thread_id = %thread_id, error = %message, "compaction_failed");
                let _ = self
                    .report(
                        CommandEnvelope {
                            idempotency_key: format!("cmp_fail_{thread_id}_{key}"),
                            command: OrchestrationCommand::CompactionFailed { thread_id, message },
                        },
                        true,
                    )
                    .await;
            }
        }
    }
}

impl FondationRuntime {
    /// Commits projection events that do not go through the orchestrator (a card answered, a
    /// session forgotten, imported messages) under the dispatch lock, built from the state read
    /// inside that lock (C7, C14: handlers used to write a thread copy read before the lock, so a
    /// running thread could be written back as idle, and ordinals chosen outside it could clash).
    /// `build` returns the events, or none for nothing to do. A key already committed is a no-op.
    /// Returns whether something was committed; `store_err` maps a store failure.
    pub(crate) fn commit_projection<E>(
        &self,
        key: &str,
        thread_id: &str,
        build: impl FnOnce(
            &fondation_orchestrator::OrchestratorState,
        ) -> Result<Vec<fondation_protocol::DomainEvent>, E>,
        store_err: impl FnOnce(String) -> E,
    ) -> Result<bool, E> {
        let _guard = self.dispatch_lock.lock();
        if let Ok(Some(_)) = self.store.get_receipt(key) {
            return Ok(false);
        }
        let state = match self.store.load_orchestrator_state() {
            Ok(st) => st,
            Err(e) => return Err(store_err(e.to_string())),
        };
        let events = build(&state)?;
        if events.is_empty() {
            return Ok(false);
        }
        let d = fondation_orchestrator::Decision {
            events,
            effects: vec![],
            affected_thread_id: Some(thread_id.to_string()),
        };
        let committed = match self.store.commit_decision(key, &d, crate::now_ms()) {
            Ok((_, committed)) => committed,
            Err(e) => return Err(store_err(e.to_string())),
        };
        if let Some(idx) = self.locations.lock().as_mut() {
            for (_, ev) in &committed {
                idx.apply(ev);
            }
        }
        for (seq, ev) in committed {
            let _ = self.events_tx.send((seq, ev));
        }
        Ok(true)
    }
}

impl FondationRuntime {
    /// The thread's folder (its worktree, else its project root) when it still exists on disk
    /// (REL1). `None` for an unknown thread, a thread without a folder, or a folder that was
    /// deleted or moved: callers fail closed instead of falling back to the daemon's own
    /// directory.
    pub fn existing_thread_dir(&self, thread_id: &str) -> Option<std::path::PathBuf> {
        self.resolve_thread_cwd(thread_id).filter(|p| p.is_dir())
    }

    /// Ends run `run_id` with [`THREAD_DIR_MISSING_CODE`] before its agent starts (REL1).
    pub(crate) async fn fail_turn_thread_dir_missing(
        self: &Arc<Self>,
        thread_id: String,
        run_id: String,
    ) {
        let folder = self.resolve_thread_cwd(&thread_id);
        tracing::warn!(thread_id = %thread_id, run_id = %run_id, known = folder.is_some(), "provider_turn_thread_dir_missing");
        let message = match &folder {
            Some(p) => format!(
                "The thread's folder {} no longer exists. Restore it or move the thread to another project, then send the message again.",
                p.display()
            ),
            None => "The thread's folder could not be found. Open the project again, then send the message again.".to_string(),
        };
        let _ = self
            .report(
                CommandEnvelope {
                    idempotency_key: format!("fail_{run_id}"),
                    command: OrchestrationCommand::ProviderTurnFailed {
                        thread_id,
                        run_id,
                        code: THREAD_DIR_MISSING_CODE.into(),
                        message,
                        detail: None,
                    },
                },
                true,
            )
            .await;
    }

    /// Publishes the thread as stored after a queue change made outside the orchestrator (a
    /// message removed, sent now, drained): its `queued_turns` is recounted from the queue rows
    /// by the store and the apps see the new count at once (B14).
    pub(crate) fn publish_queue_change(&self, thread_id: &str) {
        let r = self.commit_projection(
            &format!("queue_sync_{thread_id}_{}", uuid::Uuid::now_v7().simple()),
            thread_id,
            |st| {
                Ok::<_, String>(
                    st.threads
                        .get(thread_id)
                        .cloned()
                        .map(fondation_protocol::DomainEvent::ThreadUpserted)
                        .into_iter()
                        .collect(),
                )
            },
            |e| e,
        );
        if let Err(e) = r {
            tracing::warn!(thread_id, error = %e, "queue_change_publish_failed");
        }
    }
}

/// Idempotency key of the turn that sends queued message `run_id` (drain, send now, resume).
pub fn queued_send_key(run_id: &str) -> String {
    format!("qsend_{run_id}")
}

fn report_thread(cmd: &OrchestrationCommand) -> Option<&str> {
    match cmd {
        OrchestrationCommand::ProviderTurnStarted { thread_id, .. }
        | OrchestrationCommand::ProviderTurnCompleted { thread_id, .. }
        | OrchestrationCommand::ProviderTurnFailed { thread_id, .. }
        | OrchestrationCommand::ProviderRequestOpened { thread_id, .. }
        | OrchestrationCommand::ProviderSessionBound { thread_id, .. }
        | OrchestrationCommand::ProviderUsageLimited { thread_id, .. }
        | OrchestrationCommand::CheckpointCaptured { thread_id, .. } => Some(thread_id),
        OrchestrationCommand::ProviderItemUpserted { item } => Some(&item.thread_id),
        _ => None,
    }
}

/// Idle-sleep assertion (what `caffeinate -i` holds) for the length of a turn, released when
/// dropped (turn end, early return or panic). macOS also releases it if the daemon dies. The one
/// keep-awake guard of the daemon: provider turns, bot turns (`bots_glue::supervisor_config`)
/// and automation runs (`automations_glue`) all use it.
///
/// Held in-process through IOKit, not by a `caffeinate` child: that child, spawned while another
/// thread ran `Command::output` (`git` in `thread_branch::fill_initial_branch`), inherited both
/// ends of the output pipe and kept it open for the whole turn, so the read blocked the
/// dispatch until the turn ended (found by `fondationd bench`, 2026-12-17).
pub struct KeepAwake(#[allow(dead_code)] Option<power::Assertion>);

impl KeepAwake {
    pub fn start(enabled: bool) -> Self {
        Self(if enabled {
            power::Assertion::prevent_idle_sleep()
        } else {
            None
        })
    }
}

#[cfg(target_os = "macos")]
mod power {
    use std::ffi::{CString, c_char, c_void};

    type CFStringRef = *const c_void;
    const UTF8: u32 = 0x0800_0100; // kCFStringEncodingUTF8
    const ASSERTION_ON: u32 = 255; // kIOPMAssertionLevelOn

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFStringCreateWithCString(
            alloc: *const c_void,
            s: *const c_char,
            encoding: u32,
        ) -> CFStringRef;
        fn CFRelease(cf: *const c_void);
    }

    #[link(name = "IOKit", kind = "framework")]
    unsafe extern "C" {
        fn IOPMAssertionCreateWithName(
            kind: CFStringRef,
            level: u32,
            name: CFStringRef,
            id: *mut u32,
        ) -> i32;
        fn IOPMAssertionRelease(id: u32) -> i32;
    }

    fn cf_string(s: &str) -> Option<CFStringRef> {
        let c = CString::new(s).ok()?;
        // SAFETY: `c` is a NUL-terminated UTF-8 string; a null result is checked.
        let r = unsafe { CFStringCreateWithCString(std::ptr::null(), c.as_ptr(), UTF8) };
        (!r.is_null()).then_some(r)
    }

    pub struct Assertion(u32);

    impl Assertion {
        /// `kIOPMAssertionTypePreventUserIdleSystemSleep`, the assertion of `caffeinate -i`.
        pub fn prevent_idle_sleep() -> Option<Self> {
            let kind = cf_string("PreventUserIdleSystemSleep")?;
            let Some(name) = cf_string("Fondation agent turn") else {
                // SAFETY: `kind` was created above and is released once.
                unsafe { CFRelease(kind) };
                return None;
            };
            let mut id = 0u32;
            // SAFETY: both strings are live CFStrings; `id` is a valid out-parameter.
            let rc = unsafe { IOPMAssertionCreateWithName(kind, ASSERTION_ON, name, &mut id) };
            // SAFETY: the call copies what it keeps; each string is released once.
            unsafe {
                CFRelease(kind);
                CFRelease(name);
            }
            if rc != 0 {
                tracing::warn!(io_return = rc, "keep_awake_assertion_failed");
                return None;
            }
            Some(Self(id))
        }
    }

    impl Drop for Assertion {
        fn drop(&mut self) {
            // SAFETY: `self.0` is an assertion this process created and releases once.
            unsafe { IOPMAssertionRelease(self.0) };
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod power {
    pub struct Assertion;
    impl Assertion {
        pub fn prevent_idle_sleep() -> Option<Self> {
            None
        }
    }
}

/// Outcome of a thread's worktree creation: `None` while it runs.
type GateState = Option<Result<(), String>>;

/// Worktree creations in flight, by thread (B6).
#[derive(Default)]
pub struct WorktreeGates(Mutex<HashMap<String, watch::Sender<GateState>>>);

impl WorktreeGates {
    /// Marks the thread's worktree as being created. Called before the effects of the decision
    /// that asked for it are spawned, so the turn of the same decision always sees the gate.
    pub fn open(&self, thread_id: &str) {
        let (tx, _) = watch::channel(None);
        self.0.lock().insert(thread_id.to_string(), tx);
    }

    /// Ends the gate with the creation's outcome and wakes the turns waiting on it.
    pub fn finish(&self, thread_id: &str, outcome: Result<(), String>) {
        if let Some(tx) = self.0.lock().remove(thread_id) {
            let _ = tx.send(Some(outcome));
        }
    }

    /// Waits for the thread's worktree when one is being created. `Ok` when none is, or once it
    /// exists; `Err` with the reason when its creation failed or took longer than `limit`.
    pub async fn wait(&self, thread_id: &str, limit: Duration) -> Result<(), String> {
        let rx = self.0.lock().get(thread_id).map(|tx| tx.subscribe());
        let Some(mut rx) = rx else { return Ok(()) };
        let waited = tokio::time::timeout(limit, async {
            loop {
                if let Some(outcome) = rx.borrow_and_update().clone() {
                    return outcome;
                }
                if rx.changed().await.is_err() {
                    // Sender dropped without an outcome: the creation ended abnormally.
                    return Err("the worktree setup ended before the worktree was ready".into());
                }
            }
        })
        .await;
        match waited {
            Ok(outcome) => outcome,
            Err(_) => Err(format!(
                "the worktree was not ready after {} minutes",
                limit.as_secs() / 60
            )),
        }
    }
}

/// Finishes a worktree gate when dropped without an outcome (the effect panicked or returned
/// early), so the waiting turn fails instead of waiting for nothing.
pub struct GateGuard<'a> {
    gates: &'a WorktreeGates,
    thread_id: String,
    done: bool,
}

impl<'a> GateGuard<'a> {
    pub fn new(gates: &'a WorktreeGates, thread_id: &str) -> Self {
        Self {
            gates,
            thread_id: thread_id.to_string(),
            done: false,
        }
    }

    pub fn finish(mut self, outcome: Result<(), String>) {
        self.done = true;
        self.gates.finish(&self.thread_id, outcome);
    }
}

impl Drop for GateGuard<'_> {
    fn drop(&mut self) {
        if !self.done {
            self.gates.finish(
                &self.thread_id,
                Err("the worktree setup stopped unexpectedly".into()),
            );
        }
    }
}

/// First 8 characters of a thread id for a branch name (B16: a byte slice panicked on a
/// non-ASCII client id).
pub fn branch_suffix(thread_id: &str) -> String {
    thread_id.chars().take(8).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The assertion is held while the guard lives, without a child process whose inherited
    /// pipes could block another thread's `Command::output`.
    #[cfg(target_os = "macos")]
    #[test]
    fn keep_awake_holds_an_assertion_without_a_child() {
        let guard = KeepAwake::start(true);
        assert!(guard.0.is_some());
        let out = std::process::Command::new("git")
            .arg("--version")
            .output()
            .unwrap();
        assert!(out.status.success());
        drop(guard);
        assert!(KeepAwake::start(false).0.is_none());
    }
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn transient_errors_are_the_store_ones() {
        assert!(is_transient("sqlite error: database is locked"));
        assert!(is_transient("io error: disk full"));
        assert!(!is_transient("thread not found: t1"));
        assert!(!is_transient("stale run r1"));
    }

    #[tokio::test(start_paused = true)]
    async fn a_locked_store_is_retried_and_a_refusal_is_not() {
        let calls = AtomicUsize::new(0);
        let errors = AtomicUsize::new(0);
        let r = retry_transient(
            &REPORT_RETRY_DELAYS,
            || {
                if calls.fetch_add(1, Ordering::SeqCst) < 2 {
                    Err("sqlite error: database is locked".to_string())
                } else {
                    Ok(7)
                }
            },
            |_, _| {
                errors.fetch_add(1, Ordering::SeqCst);
            },
        )
        .await;
        assert_eq!(r, Ok(7));
        assert_eq!(calls.load(Ordering::SeqCst), 3);
        assert_eq!(
            errors.load(Ordering::SeqCst),
            2,
            "every failure is reported"
        );

        let calls = AtomicUsize::new(0);
        let r: Result<(), String> = retry_transient(
            &REPORT_RETRY_DELAYS,
            || {
                calls.fetch_add(1, Ordering::SeqCst);
                Err("stale run".to_string())
            },
            |_, _| {},
        )
        .await;
        assert!(r.is_err());
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // Bounded: a store that never recovers gives up after the last delay.
        let calls = AtomicUsize::new(0);
        let r: Result<(), String> = retry_transient(
            &REPORT_RETRY_DELAYS,
            || {
                calls.fetch_add(1, Ordering::SeqCst);
                Err("sqlite error: database is locked".to_string())
            },
            |_, _| {},
        )
        .await;
        assert!(r.is_err());
        assert_eq!(calls.load(Ordering::SeqCst), REPORT_RETRY_DELAYS.len() + 1);
    }

    #[test]
    fn open_runs() {
        let running = RunState::Running {
            run_id: "r".into(),
            started_at_ms: 1,
            pending_steers: vec![],
        };
        assert!(run_still_open(&running, "r"));
        assert!(!run_still_open(&running, "other"));
        assert!(!run_still_open(&RunState::Idle, "r"));
        assert!(!run_still_open(
            &RunState::Cancelled { run_id: "r".into() },
            "r"
        ));
    }

    #[tokio::test]
    async fn a_turn_waits_for_its_worktree_and_sees_a_failure() {
        let gates = Arc::new(WorktreeGates::default());
        // No worktree being created: nothing to wait for.
        assert_eq!(gates.wait("t0", Duration::from_secs(1)).await, Ok(()));

        gates.open("t1");
        let g = Arc::clone(&gates);
        let waiter = tokio::spawn(async move { g.wait("t1", Duration::from_secs(5)).await });
        tokio::task::yield_now().await;
        gates.finish("t1", Err("checkout failed".into()));
        assert_eq!(waiter.await.unwrap(), Err("checkout failed".into()));

        // A setup that dies without an outcome fails the waiting turn too.
        gates.open("t2");
        let g = Arc::clone(&gates);
        let waiter = tokio::spawn(async move { g.wait("t2", Duration::from_secs(5)).await });
        tokio::task::yield_now().await;
        drop(GateGuard::new(&gates, "t2"));
        assert!(waiter.await.unwrap().is_err());

        gates.open("t3");
        GateGuard::new(&gates, "t3").finish(Ok(()));
        assert_eq!(gates.wait("t3", Duration::from_secs(1)).await, Ok(()));
    }

    #[tokio::test(start_paused = true)]
    async fn a_worktree_that_never_comes_times_out() {
        let gates = WorktreeGates::default();
        gates.open("t1");
        assert!(gates.wait("t1", Duration::from_secs(3)).await.is_err());
    }

    // ── Runtime-level tests with a scripted adapter ──

    use async_trait::async_trait;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{
        InteractionMode, ModelDescriptor, ProviderCapabilities, RuntimeMode, TurnItemKind,
    };
    use fondation_providers::{
        CompactionOutcome, CompactionRequest, ProviderAdapter, ProviderError, ProviderEvent,
        ProviderRegistry, TurnRequest,
    };
    use fondation_store::FondationStore;
    use tokio::sync::mpsc;

    #[derive(Clone, Copy, PartialEq)]
    enum Run {
        /// Returns `Ok` without a terminal event (B5).
        Silent,
        /// Panics inside `run_turn` (B5).
        Panic,
        /// Starts and completes the turn.
        Complete,
    }

    struct Scripted {
        run: Run,
        runs: Arc<AtomicUsize>,
        steer_ok: bool,
        compact: Result<CompactionOutcome, String>,
    }

    #[async_trait]
    impl ProviderAdapter for Scripted {
        fn instance_id(&self) -> &str {
            "scripted"
        }
        fn label(&self) -> &str {
            "Scripted"
        }
        fn driver_kind(&self) -> &str {
            "replay"
        }
        fn default_model(&self) -> Option<String> {
            None
        }
        fn models(&self) -> Vec<ModelDescriptor> {
            vec![]
        }
        fn capabilities(&self) -> ProviderCapabilities {
            ProviderCapabilities {
                can_steer_mid_turn: true,
                ..Default::default()
            }
        }
        async fn health_check(&self) -> (bool, Option<String>) {
            (true, None)
        }
        async fn run_turn(
            &self,
            req: TurnRequest,
            tx: mpsc::UnboundedSender<ProviderEvent>,
        ) -> Result<(), ProviderError> {
            self.runs.fetch_add(1, Ordering::SeqCst);
            let (thread_id, run_id) = (req.thread_id.clone(), req.run_id.clone());
            let _ = tx.send(ProviderEvent::TurnStarted {
                thread_id: thread_id.clone(),
                run_id: run_id.clone(),
            });
            match self.run {
                Run::Silent => Ok(()),
                Run::Panic => panic!("scripted adapter panics"),
                Run::Complete => {
                    let _ = tx.send(ProviderEvent::TurnCompleted { thread_id, run_id });
                    Ok(())
                }
            }
        }
        async fn cancel_turn(&self, _thread_id: &str) -> Result<(), ProviderError> {
            Ok(())
        }
        async fn steer_turn(
            &self,
            _thread_id: &str,
            _steer_id: &str,
            _text: &str,
        ) -> Result<(), ProviderError> {
            if self.steer_ok {
                Ok(())
            } else {
                Err(ProviderError::Unavailable("process gone".into()))
            }
        }
        async fn compact_session(
            &self,
            _req: &CompactionRequest,
        ) -> Result<CompactionOutcome, ProviderError> {
            self.compact.clone().map_err(ProviderError::Unavailable)
        }
    }

    fn scripted(run: Run) -> Scripted {
        Scripted {
            run,
            runs: Arc::new(AtomicUsize::new(0)),
            steer_ok: true,
            compact: Ok(CompactionOutcome::default()),
        }
    }

    fn runtime_with(dir: &std::path::Path, adapter: Scripted) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        let reg = ProviderRegistry::default();
        reg.register(Arc::new(adapter));
        FondationRuntime::new(id, store, assets, Arc::new(reg), 0)
    }

    fn send(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
        rt.dispatch(CommandEnvelope {
            idempotency_key: key.into(),
            command,
        })
        .unwrap();
    }

    fn create(rt: &Arc<FondationRuntime>, root: &std::path::Path, use_worktree: bool) {
        send(
            rt,
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "P".into(),
                root_path: root.display().to_string(),
            },
        );
        send(
            rt,
            "t",
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "Work".into(),
                provider_instance_id: "scripted".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        );
    }

    fn turn(run_id: &str) -> OrchestrationCommand {
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: run_id.into(),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        }
    }

    fn state(rt: &FondationRuntime) -> RunState {
        rt.store.load_orchestrator_state().unwrap().threads["t1"]
            .run_state
            .clone()
    }

    async fn wait_for(rt: &FondationRuntime, done: impl Fn(&RunState) -> bool) -> RunState {
        for _ in 0..500 {
            let s = state(rt);
            if done(&s) {
                return s;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("still {:?}", state(rt));
    }

    fn failed_with(code: &str) -> impl Fn(&RunState) -> bool + '_ {
        move |s| matches!(s, RunState::Failed { code: c, .. } if c == code)
    }

    /// B5: an adapter that returns without a terminal event no longer leaves "working".
    #[tokio::test]
    async fn a_turn_that_ends_without_reporting_fails_provider_exited() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime_with(dir.path(), scripted(Run::Silent));
        create(&rt, dir.path(), false);
        send(&rt, "s1", turn("r1"));
        wait_for(&rt, failed_with(PROVIDER_EXITED_CODE)).await;
    }

    /// B5: a turn effect that panics ends its run too.
    #[tokio::test]
    async fn a_panicking_turn_effect_fails_its_run() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime_with(dir.path(), scripted(Run::Panic));
        create(&rt, dir.path(), false);
        send(&rt, "s1", turn("r1"));
        wait_for(&rt, failed_with(PROVIDER_EXITED_CODE)).await;
    }

    /// A normal turn is not touched by the safety net.
    #[tokio::test]
    async fn a_completed_turn_is_left_alone() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime_with(dir.path(), scripted(Run::Complete));
        create(&rt, dir.path(), false);
        send(&rt, "s1", turn("r1"));
        wait_for(&rt, |s| matches!(s, RunState::Completed { .. })).await;
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(matches!(state(&rt), RunState::Completed { .. }));
    }

    /// B13: a run stopped before its adapter started never reaches the adapter.
    #[tokio::test]
    async fn a_run_stopped_before_the_cli_starts_never_runs() {
        let dir = tempfile::tempdir().unwrap();
        let adapter = scripted(Run::Complete);
        let runs = Arc::clone(&adapter.runs);
        let rt = runtime_with(dir.path(), adapter);
        create(&rt, dir.path(), false);
        // Current-thread runtime: the turn effect has not run yet when the stop lands.
        send(&rt, "s1", turn("r1"));
        send(
            &rt,
            "stop",
            OrchestrationCommand::CancelRun {
                thread_id: "t1".into(),
                reason: "user".into(),
            },
        );
        for _ in 0..50 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(
            matches!(state(&rt), RunState::Cancelled { .. }),
            "{:?}",
            state(&rt)
        );
        assert_eq!(runs.load(Ordering::SeqCst), 0, "the CLI never started");
    }

    /// B6: the first turn of a worktree thread waits for the worktree and fails when it cannot
    /// be made, instead of running in the main checkout.
    #[tokio::test]
    async fn a_turn_whose_worktree_fails_never_runs_in_the_main_checkout() {
        let dir = tempfile::tempdir().unwrap();
        let not_a_repo = tempfile::tempdir().unwrap();
        let adapter = scripted(Run::Complete);
        let runs = Arc::clone(&adapter.runs);
        let rt = runtime_with(dir.path(), adapter);
        create(&rt, not_a_repo.path(), true);
        send(&rt, "s1", turn("r1"));
        wait_for(&rt, failed_with(WORKTREE_FAILED_CODE)).await;
        assert_eq!(runs.load(Ordering::SeqCst), 0);
    }

    /// REL1: a thread whose project folder was deleted never starts its agent in the daemon's
    /// own directory: the turn fails with `thread_dir_missing` and the diff is empty.
    #[tokio::test]
    async fn a_turn_whose_project_folder_was_deleted_fails_closed() {
        let dir = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        let adapter = scripted(Run::Complete);
        let runs = Arc::clone(&adapter.runs);
        let rt = runtime_with(dir.path(), adapter);
        create(&rt, project.path(), false);
        assert!(rt.existing_thread_dir("t1").is_some());
        drop(project);
        assert!(
            rt.resolve_thread_cwd("t1").is_some(),
            "the index still knows the folder"
        );
        assert!(rt.existing_thread_dir("t1").is_none());

        send(&rt, "s1", turn("r1"));
        let s = wait_for(&rt, failed_with(THREAD_DIR_MISSING_CODE)).await;
        assert!(
            matches!(&s, RunState::Failed { message, .. } if message.contains("no longer exists"))
        );
        assert_eq!(runs.load(Ordering::SeqCst), 0, "the CLI never started");

        let frame = crate::wire_frames::handle_single_frame(
            &rt,
            fondation_protocol::WireFrame {
                protocol_version: fondation_protocol::PROTOCOL_VERSION,
                request_id: Some(1),
                payload: fondation_protocol::FramePayload::GetDiff {
                    thread_id: "t1".into(),
                },
            },
        )
        .await;
        assert!(
            matches!(&frame.payload, fondation_protocol::FramePayload::Diff { files } if files.is_empty()),
            "{:?}",
            frame.payload
        );
    }

    /// REL1: a checkpoint of a thread whose folder is gone is `none`, never a snapshot of the
    /// daemon's own directory (a git repository when the tests run).
    #[tokio::test]
    async fn a_checkpoint_without_the_thread_folder_is_none() {
        let dir = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        let rt = runtime_with(dir.path(), scripted(Run::Silent));
        create(&rt, project.path(), false);
        for (key, cmd) in [
            ("s1", turn("r1")),
            (
                "done",
                OrchestrationCommand::ProviderTurnCompleted {
                    thread_id: "t1".into(),
                    run_id: "r1".into(),
                },
            ),
        ] {
            let st = rt.store.load_orchestrator_state().unwrap();
            let d = fondation_orchestrator::decide(&st, cmd, 1).unwrap();
            rt.store.commit_decision(key, &d, 1).unwrap();
        }
        drop(project);
        Arc::clone(&rt)
            .execute_effect(fondation_protocol::OutboxEffect::CaptureCheckpoint {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            })
            .await;
        let checkpoints = rt.store.list_checkpoints("t1").unwrap();
        assert_eq!(checkpoints.len(), 1, "{checkpoints:?}");
        assert_eq!(checkpoints[0].1, "none");
        assert!(matches!(state(&rt), RunState::Completed { .. }));
    }

    /// A1: a steer the adapter could not deliver becomes a queued turn, never "delivered".
    #[tokio::test]
    async fn an_undelivered_steer_is_queued_not_marked_delivered() {
        let dir = tempfile::tempdir().unwrap();
        let mut adapter = scripted(Run::Silent);
        adapter.steer_ok = false;
        let rt = runtime_with(dir.path(), adapter);
        create(&rt, dir.path(), false);
        // A running turn, committed without its effect.
        for (key, cmd) in [
            ("s1", turn("r1")),
            (
                "st",
                OrchestrationCommand::ProviderTurnStarted {
                    thread_id: "t1".into(),
                    run_id: "r1".into(),
                },
            ),
        ] {
            let st = rt.store.load_orchestrator_state().unwrap();
            let d = fondation_orchestrator::decide(&st, cmd, 1).unwrap();
            rt.store.commit_decision(key, &d, 1).unwrap();
        }
        Arc::clone(&rt)
            .execute_effect(fondation_protocol::OutboxEffect::DeliverSteer {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                steer_id: "str_1".into(),
                text: "also this".into(),
            })
            .await;
        assert!(rt.store.get_receipt("sdel_str_1").unwrap().is_none());
        assert!(rt.store.get_receipt("sund_str_1").unwrap().is_some());
    }

    /// B3: compaction is the provider's own; no session fails it with a reason.
    #[tokio::test]
    async fn compaction_reports_real_numbers_or_fails_with_a_reason() {
        let dir = tempfile::tempdir().unwrap();
        let mut adapter = scripted(Run::Complete);
        adapter.compact = Ok(CompactionOutcome {
            tokens_before: Some(5000),
            tokens_after: None,
            new_session_id: Some("sess_new".into()),
        });
        let rt = runtime_with(dir.path(), adapter);
        create(&rt, dir.path(), false);
        let compact = |key: &str| {
            send(
                &rt,
                key,
                OrchestrationCommand::TriggerCompaction {
                    thread_id: "t1".into(),
                    fork_session_id: "f".into(),
                },
            )
        };
        compact("c1");
        wait_for(&rt, |s| matches!(s, RunState::Idle)).await;
        let notice = rt.store.load_items("t1", None).unwrap();
        assert!(
            !notice
                .iter()
                .any(|i| matches!(i.kind, TurnItemKind::Compaction { .. })),
            "no session: nothing was compacted"
        );
        send(
            &rt,
            "bind",
            OrchestrationCommand::ProviderSessionBound {
                thread_id: "t1".into(),
                session_id: "sess_old".into(),
            },
        );
        compact("c2");
        for _ in 0..200 {
            let items = rt.store.load_items("t1", None).unwrap();
            if let Some(TurnItemKind::Compaction {
                tokens_before,
                tokens_after,
                ..
            }) = items
                .iter()
                .rev()
                .map(|i| &i.kind)
                .find(|k| matches!(k, TurnItemKind::Compaction { .. }))
            {
                assert_eq!((*tokens_before, *tokens_after), (5000, 0));
                let t = &rt.store.load_orchestrator_state().unwrap().threads["t1"];
                assert_eq!(t.provider_session_id.as_deref(), Some("sess_new"));
                assert!(matches!(t.run_state, RunState::Idle));
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("compaction never completed: {:?}", state(&rt));
    }

    /// C8, B12: a queued message leaves the queue only once its turn committed, and the drain
    /// and "Send now" never start it twice.
    #[tokio::test]
    async fn a_queued_message_is_sent_once_and_never_lost() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime_with(dir.path(), scripted(Run::Silent));
        create(&rt, dir.path(), false);
        let q = fondation_protocol::QueuedTurn {
            run_id: "rq".into(),
            text: "queued".into(),
            attachments: vec![],
            queued_at_ms: 1,
            sender: None,
            provider_instance_id: None,
            model_id: None,
        };
        let d = fondation_orchestrator::Decision {
            events: vec![fondation_protocol::DomainEvent::TurnQueued {
                thread_id: "t1".into(),
                queued: q.clone(),
                front: false,
            }],
            effects: vec![],
            affected_thread_id: Some("t1".into()),
        };
        rt.store.commit_decision("queue", &d, 1).unwrap();

        // A thread that works keeps the message queued (sending now would queue it twice).
        let st = rt.store.load_orchestrator_state().unwrap();
        let busy = fondation_orchestrator::decide(&st, turn("r0"), 1).unwrap();
        rt.store.commit_decision("busy", &busy, 1).unwrap();
        assert!(!rt.drain_turn_queue("t1"));
        assert_eq!(rt.store.list_queued_turns("t1").unwrap(), vec![q.clone()]);
        let st = rt.store.load_orchestrator_state().unwrap();
        let ended = fondation_orchestrator::decide(
            &st,
            OrchestrationCommand::ProviderTurnFailed {
                thread_id: "t1".into(),
                run_id: "r0".into(),
                code: "x".into(),
                message: "x".into(),
                detail: None,
            },
            2,
        )
        .unwrap();
        rt.store.commit_decision("ended", &ended, 2).unwrap();

        assert!(rt.drain_turn_queue("t1"));
        // A second drain (or a click) for the same message starts nothing more.
        assert!(!rt.drain_turn_queue("t1"));
        assert!(rt.store.list_queued_turns("t1").unwrap().is_empty());
        let sent = rt
            .store
            .load_items("t1", None)
            .unwrap()
            .into_iter()
            .filter(|i| i.run_id == "rq" && matches!(i.kind, TurnItemKind::UserMessage { .. }))
            .count();
        assert_eq!(sent, 1);
        assert_eq!(
            fondation_orchestrator::current_run_id(&state(&rt)),
            Some("rq")
        );
    }

    /// C7: a projection commit decides from the state read under the dispatch lock.
    #[tokio::test]
    async fn commit_projection_is_idempotent_and_skips_empty_decisions() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime_with(dir.path(), scripted(Run::Complete));
        create(&rt, dir.path(), false);
        let none = rt
            .commit_projection("k", "t1", |_| Ok::<_, String>(vec![]), |e| e)
            .unwrap();
        assert!(!none);
        let rename = |st: &fondation_orchestrator::OrchestratorState| {
            let mut t = st.threads["t1"].clone();
            t.title = "Renamed".into();
            Ok::<_, String>(vec![fondation_protocol::DomainEvent::ThreadUpserted(t)])
        };
        assert!(rt.commit_projection("k2", "t1", rename, |e| e).unwrap());
        assert!(!rt.commit_projection("k2", "t1", rename, |e| e).unwrap());
        assert_eq!(
            rt.store.load_orchestrator_state().unwrap().threads["t1"].title,
            "Renamed"
        );
    }

    #[test]
    fn branch_suffix_never_splits_a_character() {
        assert_eq!(branch_suffix("thr_0123456789"), "thr_0123");
        assert_eq!(branch_suffix("été-çà-ü-ñ"), "été-çà-ü");
        assert_eq!(branch_suffix("ab"), "ab");
    }
}
