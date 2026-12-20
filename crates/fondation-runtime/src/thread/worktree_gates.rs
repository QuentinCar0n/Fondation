//! Worktree gates (B6, chat reliability audit): a thread's first turn waits for its
//! `EnsureWorktree` effect and fails when the worktree cannot be created, instead of running
//! in the main checkout.

use std::collections::HashMap;
use std::time::Duration;

use parking_lot::Mutex;
use tokio::sync::watch;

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
    use std::sync::Arc;

    use super::*;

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

    #[test]
    fn branch_suffix_never_splits_a_character() {
        assert_eq!(branch_suffix("thr_0123456789"), "thr_0123");
        assert_eq!(branch_suffix("été-çà-ü-ñ"), "été-çà-ü");
        assert_eq!(branch_suffix("ab"), "ab");
    }
}
