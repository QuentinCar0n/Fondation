//! Timeline ordinals of provider items (pilot 2026-12-15, bug 11).
//!
//! Adapters send items with ordinal 0 and the turn's feeder numbers them. Two cases broke the
//! "one ordinal per item" rule:
//! - an item sent again with ordinal 0 (a tool call finished, a denied command got its exit
//!   code) was numbered again: the store kept the old ordinal column but the payload carried the
//!   new number, so the timeline showed a gap where the item was and a duplicate where it landed
//!   (next to the turn's checkpoint, numbered from the column);
//! - the feeder's counter does not see items the orchestrator adds meanwhile (steers, approval
//!   answers), so a new item could take an ordinal already used.
//!
//! [`normalize`] runs under the dispatch lock: a known item keeps its stored ordinal, a new item
//! whose ordinal is 0 or taken gets the thread's next one.

use fondation_orchestrator::OrchestratorState;
use fondation_protocol::{OrchestrationCommand, TurnItem};
use fondation_store::FondationStore;

/// Fixes the ordinal of the item a provider command carries (see the module comment).
pub(crate) fn normalize(
    store: &FondationStore,
    state: &OrchestratorState,
    command: &mut OrchestrationCommand,
) {
    let item = match command {
        OrchestrationCommand::ProviderItemUpserted { item }
        | OrchestrationCommand::ProviderRequestOpened { item, .. } => item,
        _ => return,
    };
    if let Some(ordinal) = resolve(store, state, item) {
        item.ordinal = ordinal;
    }
}

/// The ordinal `item` must carry, when it differs from the one it has.
fn resolve(store: &FondationStore, state: &OrchestratorState, item: &TurnItem) -> Option<u64> {
    if let Ok(Some(stored)) = store.item_ordinal(&item.id) {
        return (stored != item.ordinal).then_some(stored);
    }
    let taken = item.ordinal == 0
        || store
            .item_id_at_ordinal(&item.thread_id, item.ordinal)
            .ok()
            .flatten()
            .is_some_and(|other| other != item.id);
    if !taken {
        return None;
    }
    Some(
        state
            .next_ordinal
            .get(&item.thread_id)
            .copied()
            .unwrap_or(2),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_orchestrator::decide;
    use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};

    fn commit(store: &FondationStore, key: &str, mut cmd: OrchestrationCommand) {
        let st = store.load_orchestrator_state().unwrap();
        normalize(store, &st, &mut cmd);
        let d = decide(&st, cmd, 100).unwrap();
        store.commit_decision(key, &d, 100).unwrap();
    }

    fn command(id: &str, ordinal: u64, exit_code: Option<i32>) -> OrchestrationCommand {
        OrchestrationCommand::ProviderItemUpserted {
            item: TurnItem {
                id: id.into(),
                thread_id: "t1".into(),
                run_id: "r1".into(),
                ordinal,
                created_at_ms: 1,
                updated_at_ms: 2,
                kind: TurnItemKind::CommandExecution {
                    command_id: id.into(),
                    command: "git status".into(),
                    cwd: None,
                    exit_code,
                    duration_ms: None,
                },
            },
        }
    }

    #[test]
    fn items_keep_one_ordinal_each() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();
        commit(
            &store,
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "P".into(),
                root_path: "/tmp/p".into(),
            },
        );
        commit(
            &store,
            "t",
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "T".into(),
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
        );
        // New item with ordinal 0: the next free one.
        commit(&store, "a1", command("a", 0, None));
        let first = store.item_ordinal("a").unwrap().unwrap();
        // Sent again (exit code arrived), renumbered by the feeder: keeps its ordinal.
        commit(&store, "a2", command("a", first + 7, Some(0)));
        // A new item claiming an ordinal already used: moved to the next free one.
        commit(&store, "b1", command("b", first, None));
        let page = store.get_thread_page("t1", None, 50).unwrap();
        let mut ordinals: Vec<u64> = page.items.iter().map(|i| i.ordinal).collect();
        let a = page.items.iter().find(|i| i.id == "a").unwrap();
        assert_eq!(a.ordinal, first, "payload ordinal matches the stored one");
        assert!(matches!(
            a.kind,
            TurnItemKind::CommandExecution {
                exit_code: Some(0),
                ..
            }
        ));
        let b = page.items.iter().find(|i| i.id == "b").unwrap();
        assert_eq!(b.ordinal, first + 1);
        let n = ordinals.len();
        ordinals.dedup();
        assert_eq!(
            ordinals.len(),
            n,
            "no two items share an ordinal: {ordinals:?}"
        );
    }
}
