//! The cached orchestrator state (PERF2). `load_orchestrator_state` hands out a shared
//! `Arc<OrchestratorState>` instead of a full copy of every project, thread and open card; a
//! commit updates the cache in place (`Arc::make_mut`), which copies the state only when a
//! reader still holds the previous snapshot.

use super::*;

/// What one `commit_decision` changed in the orchestrator state, applied to the cache
/// after the transaction commits.
#[derive(Default)]
pub(crate) struct StateDelta {
    pub(crate) projects_upserted: Vec<Project>,
    pub(crate) projects_deleted: Vec<String>,
    pub(crate) threads_upserted: Vec<ThreadSummary>,
    pub(crate) plans: Vec<TurnItem>,
    /// Sub-agent cards (#12), by child thread id.
    pub(crate) subagent_cards: Vec<(String, TurnItem)>,
    pub(crate) item_threads: HashSet<String>,
    /// Last checkpoint per thread and request cards (C5: applied in place).
    pub(crate) checkpoints: Vec<(String, String)>,
    pub(crate) requests: Vec<TurnItem>,
    /// Queue rows added and removed (B17: kept in the cache instead of a full rebuild).
    pub(crate) queued: Vec<(String, QueuedTurn, bool)>,
    pub(crate) popped: Vec<(String, String)>,
    /// Threads whose run state names a run `thread_runs` did not know (B7).
    pub(crate) runs: Vec<ThreadSummary>,
    pub(crate) invalidate: bool,
}

impl StateDelta {
    pub(crate) fn apply(
        self,
        st: &mut OrchestratorState,
        conn: &Connection,
    ) -> Result<(), StoreError> {
        for p in self.projects_upserted {
            st.projects.insert(p.id.clone(), p);
        }
        for id in self.projects_deleted {
            st.projects.remove(&id);
        }
        for t in self.threads_upserted {
            st.threads.insert(t.id.clone(), t);
        }
        for t in &self.runs {
            fondation_orchestrator::note_thread_run(&mut st.thread_runs, t);
        }
        for item in self.plans {
            st.plan_items.insert(item.id.clone(), item);
        }
        for (child, item) in self.subagent_cards {
            st.subagent_cards.insert(child, item);
        }
        for (tid, cp) in self.checkpoints {
            st.last_checkpoint_id.insert(tid, cp);
        }
        for item in self.requests {
            if let Some((request_id, open)) = request_state(&item.kind) {
                let request_id = request_id.to_string();
                if open {
                    st.open_requests.insert(request_id, item);
                } else {
                    st.open_requests.remove(&request_id);
                }
            }
        }
        for (tid, q, front) in self.queued {
            let list = st.queued_turns.entry(tid).or_default();
            if let Some(waiting) = list.iter_mut().find(|w| w.run_id == q.run_id) {
                *waiting = q;
            } else if front {
                list.insert(0, q);
            } else {
                list.push(q);
            }
        }
        for (tid, run_id) in self.popped {
            if let Some(list) = st.queued_turns.get_mut(&tid) {
                list.retain(|q| q.run_id != run_id);
                if list.is_empty() {
                    st.queued_turns.remove(&tid);
                }
            }
        }
        // Exact `MAX(ordinal) + 1` (an upsert of an existing id keeps its first ordinal).
        for tid in self.item_threads {
            let max: Option<i64> = conn.query_row(
                "SELECT MAX(ordinal) FROM proj_turn_items WHERE thread_id = ?1",
                params![tid],
                |r| r.get(0),
            )?;
            match max {
                Some(m) => st.next_ordinal.insert(tid, (m as u64) + 1),
                None => st.next_ordinal.remove(&tid),
            };
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::{item, seeded_store, upsert};

    fn note(text: &str) -> TurnItemKind {
        TurnItemKind::SystemNotice {
            message: text.into(),
            level: Default::default(),
        }
    }

    /// PERF2: reads share one state instead of copying it, and a commit never changes the
    /// snapshot a reader still holds (copy on write); with no reader left it updates in place.
    #[test]
    fn readers_share_the_state_and_keep_their_snapshot() {
        let dir = tempfile::tempdir().unwrap();
        let store = seeded_store(dir.path());
        let a = store.load_orchestrator_state().unwrap();
        let b = store.load_orchestrator_state().unwrap();
        assert!(Arc::ptr_eq(&a, &b), "a read is a pointer copy");
        let before = a.next_ordinal["t1"];

        upsert(&store, "k_cow_1", item("t1", 40, note("one")));
        assert_eq!(
            a.next_ordinal["t1"], before,
            "a held snapshot never changes"
        );
        let c = store.load_orchestrator_state().unwrap();
        assert_eq!(c.next_ordinal["t1"], 41);
        let fresh = store.load_orchestrator_state_fresh().unwrap();
        assert_eq!(c.next_ordinal, fresh.next_ordinal);
        assert_eq!(c.threads, fresh.threads);

        drop((a, b));
        let ptr = Arc::as_ptr(&c);
        drop(c);
        upsert(&store, "k_cow_2", item("t1", 41, note("two")));
        let d = store.load_orchestrator_state().unwrap();
        assert_eq!(Arc::as_ptr(&d), ptr, "no reader left: updated in place");
        assert_eq!(d.next_ordinal["t1"], 42);
    }
}
