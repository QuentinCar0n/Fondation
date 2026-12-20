//! Provider instance a turn runs on (issue #6).
//!
//! A thread keeps the provider instance it was created with. When that instance is gone (an
//! account removed or disabled, or the scripted `replay` agent of a test daemon that once ran on
//! the user's data), every turn failed with "Unknown provider instance" and every Retry failed
//! the same way. Before the decision, the dispatch now sends such a turn to an instance that
//! exists: the default provider of the settings, else the project's, else the first account the
//! apps list. The orchestrator records the switch as a context handoff, which the timeline shows
//! as one line, and the turn starts on the new instance with a fresh session.
//!
//! The model of the missing instance is dropped with it: `replay-v1` means nothing to Claude.

use fondation_orchestrator::OrchestratorState;
use fondation_protocol::OrchestrationCommand;
use fondation_providers::ProviderRegistry;

/// Scripted test agents. Only a test daemon registers them (fondationd `replay_enabled`), so a
/// thread of the user's data that names one was made by a test daemon on the wrong folder.
pub const TEST_ONLY_INSTANCES: &[&str] = &["replay", "replay-alt"];

/// An instance that exists to run a turn instead of a missing one: the first of `preferred` the
/// registry lists, else a main account (`*-default`, Claude first), else the first listed one.
/// `None` when the registry lists nothing (a test runtime without providers).
pub fn fallback_instance(providers: &ProviderRegistry, preferred: &[&str]) -> Option<String> {
    let listed = providers.list_ids();
    preferred
        .iter()
        .find(|p| !p.is_empty() && listed.iter().any(|l| l == *p))
        .map(|p| p.to_string())
        .or_else(|| listed.iter().find(|l| *l == "claude-default").cloned())
        .or_else(|| listed.iter().find(|l| l.ends_with("-default")).cloned())
        .or_else(|| listed.first().cloned())
}

/// What [`reroute_unknown`] changed: the missing instance and the one the turn now runs on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rerouted {
    pub thread_id: String,
    pub from: String,
    pub to: String,
}

/// A `SendTurn` whose provider instance (the one it names, else its thread's) is not registered
/// goes to [`fallback_instance`] instead, without the missing instance's model.
/// `settings_default`: `ServerSettings::default_provider_instance_id`.
pub fn reroute_unknown(
    providers: &ProviderRegistry,
    settings_default: &str,
    state: &OrchestratorState,
    command: &mut OrchestrationCommand,
) -> Option<Rerouted> {
    let OrchestrationCommand::SendTurn {
        thread_id,
        provider_instance_id,
        model_id,
        ..
    } = command
    else {
        return None;
    };
    let thread = state.threads.get(thread_id.as_str())?;
    let wanted = provider_instance_id
        .clone()
        .unwrap_or_else(|| thread.provider_instance_id.clone());
    if providers.get(&wanted).is_some() {
        return None;
    }
    let project_default = state
        .projects
        .get(&thread.project_id)
        .map(|p| p.default_provider_instance_id.as_str())
        .unwrap_or_default();
    let to = fallback_instance(providers, &[settings_default, project_default])?;
    *provider_instance_id = Some(to.clone());
    *model_id = None;
    Some(Rerouted {
        thread_id: thread_id.clone(),
        from: wanted,
        to,
    })
}

/// Boot migration (issue #6): a thread of this data that still names a scripted test agent this
/// daemon does not run moves to [`fallback_instance`], without the test model, with the handoff
/// line. Idempotent: a moved thread no longer names the test agent, and the idempotency key
/// names the thread and its target. A busy thread is left for the next boot. Returns how many
/// threads moved.
pub fn migrate_test_instance_threads(rt: &crate::CoreRuntime) -> usize {
    if TEST_ONLY_INSTANCES
        .iter()
        .any(|id| rt.providers.get(id).is_some())
    {
        return 0;
    }
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return 0;
    };
    let settings_default = rt
        .store
        .get_settings()
        .map(|s| s.default_provider_instance_id)
        .unwrap_or_default();
    let mut stale: Vec<_> = state
        .threads
        .values()
        .filter(|t| TEST_ONLY_INSTANCES.contains(&t.provider_instance_id.as_str()))
        .collect();
    stale.sort_by(|a, b| a.id.cmp(&b.id));
    let mut moved = 0;
    for thread in stale {
        let project_default = state
            .projects
            .get(&thread.project_id)
            .map(|p| p.default_provider_instance_id.as_str())
            .unwrap_or_default();
        let Some(to) = fallback_instance(&rt.providers, &[&settings_default, project_default])
        else {
            return moved;
        };
        let result = rt.dispatch_internal(fondation_protocol::CommandEnvelope {
            idempotency_key: format!("migrate_test_instance_{}_{to}", thread.id),
            command: OrchestrationCommand::UpdateThread {
                thread_id: thread.id.clone(),
                title: None,
                provider_instance_id: Some(to.clone()),
                model_id: Some(String::new()),
                runtime_mode: None,
                interaction_mode: None,
                pinned: None,
                group_name: None,
                project_id: None,
            },
        });
        match result {
            Ok(_) => {
                moved += 1;
                tracing::info!(thread_id = %thread.id, from = %thread.provider_instance_id, to = %to, "test_instance_thread_migrated");
            }
            Err(e) => {
                tracing::warn!(thread_id = %thread.id, error = %e, "test_instance_thread_migration_skipped");
            }
        }
    }
    moved
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use fondation_orchestrator::decide;
    use fondation_protocol::{
        DomainEvent, InteractionMode, OutboxEffect, RuntimeMode, TurnItemKind,
    };
    use fondation_providers::ReplayAdapter;

    use super::*;

    fn registry(ids: &[&str]) -> ProviderRegistry {
        let reg = ProviderRegistry::default();
        for id in ids {
            reg.register(Arc::new(ReplayAdapter::new(*id)));
        }
        reg
    }

    /// One project "p1" (default provider `project_default`) and one thread "t1" on `provider`
    /// with model `model`.
    fn state(provider: &str, model: Option<&str>, project_default: &str) -> OrchestratorState {
        let mut st = OrchestratorState::default();
        let create_project = OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "Chats".into(),
            root_path: "/tmp/p1".into(),
        };
        let create_thread = OrchestrationCommand::CreateThread {
            thread_id: "t1".into(),
            project_id: "p1".into(),
            title: "Plan demo".into(),
            provider_instance_id: provider.into(),
            model_id: model.map(str::to_string),
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        };
        for cmd in [create_project, create_thread] {
            for ev in decide(&st, cmd, 1).unwrap().events {
                match ev {
                    DomainEvent::ProjectUpserted(mut p) => {
                        p.default_provider_instance_id = project_default.into();
                        st.projects.insert(p.id.clone(), p);
                    }
                    DomainEvent::ThreadUpserted(t) => {
                        st.next_ordinal.insert(t.id.clone(), 2);
                        st.threads.insert(t.id.clone(), t);
                    }
                    _ => {}
                }
            }
        }
        st
    }

    fn send(provider: Option<&str>, model: Option<&str>) -> OrchestrationCommand {
        OrchestrationCommand::SendTurn {
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "Show the plan".into(),
            attachments: vec![],
            model_id: model.map(str::to_string),
            provider_instance_id: provider.map(str::to_string),
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: None,
        }
    }

    fn started_on(st: &OrchestratorState, cmd: OrchestrationCommand) -> (String, Option<String>) {
        let d = decide(st, cmd, 2).unwrap();
        d.effects
            .into_iter()
            .find_map(|e| match e {
                OutboxEffect::StartProviderTurn {
                    provider_instance_id,
                    model_id,
                    ..
                } => Some((provider_instance_id, model_id)),
                _ => None,
            })
            .expect("a turn starts")
    }

    #[test]
    fn a_thread_on_a_missing_test_instance_runs_on_the_default_provider_without_its_model() {
        let reg = registry(&["claude-default", "claude-ska"]);
        let st = state("replay", Some("replay-v1"), "claude-default");
        let mut cmd = send(None, None);
        let r = reroute_unknown(&reg, "claude-ska", &st, &mut cmd).expect("rerouted");
        assert_eq!(r.from, "replay");
        assert_eq!(r.to, "claude-ska");
        assert_eq!(
            started_on(&st, cmd),
            ("claude-ska".to_string(), None),
            "never replay, never replay-v1"
        );
    }

    #[test]
    fn the_switch_shows_as_one_handoff_line() {
        let reg = registry(&["claude-default"]);
        let st = state("replay", Some("replay-v1"), "claude-default");
        let mut cmd = send(None, None);
        reroute_unknown(&reg, "claude-default", &st, &mut cmd).unwrap();
        let d = decide(&st, cmd, 2).unwrap();
        let handoffs = d
            .events
            .iter()
            .filter(|e| {
                matches!(e, DomainEvent::TurnItemUpserted(i)
                    if matches!(i.kind, TurnItemKind::Handoff { .. }))
            })
            .count();
        assert_eq!(handoffs, 1);
    }

    #[test]
    fn a_picked_instance_that_exists_is_kept_with_its_model() {
        let reg = registry(&["claude-default", "claude-ska"]);
        let st = state("replay", Some("replay-v1"), "claude-default");
        let mut cmd = send(Some("claude-ska"), Some("claude-opus-5-5"));
        assert_eq!(reroute_unknown(&reg, "claude-default", &st, &mut cmd), None);
        assert_eq!(
            started_on(&st, cmd),
            ("claude-ska".into(), Some("claude-opus-5-5".into()))
        );
    }

    #[test]
    fn a_picked_instance_that_is_missing_falls_back_too() {
        let reg = registry(&["claude-default"]);
        let st = state("claude-default", None, "claude-default");
        let mut cmd = send(Some("replay"), Some("replay-v1"));
        let r = reroute_unknown(&reg, "", &st, &mut cmd).unwrap();
        assert_eq!(r.to, "claude-default");
        assert_eq!(started_on(&st, cmd), ("claude-default".into(), None));
    }

    #[test]
    fn a_thread_on_a_registered_instance_is_left_alone() {
        let reg = registry(&["claude-default", "codex-default"]);
        let st = state("codex-default", Some("gpt-6-luna"), "claude-default");
        let mut cmd = send(None, None);
        let before = cmd.clone();
        assert_eq!(reroute_unknown(&reg, "claude-default", &st, &mut cmd), None);
        assert_eq!(cmd, before);
    }

    #[test]
    fn fallback_order_settings_then_project_then_main_account() {
        let reg = registry(&["claude-augura", "claude-default", "codex-default"]);
        assert_eq!(
            fallback_instance(&reg, &["codex-default", "claude-augura"]).as_deref(),
            Some("codex-default")
        );
        assert_eq!(
            fallback_instance(&reg, &["gone", "claude-augura"]).as_deref(),
            Some("claude-augura")
        );
        assert_eq!(
            fallback_instance(&reg, &["gone", ""]).as_deref(),
            Some("claude-default")
        );
        let only_codex = registry(&["opencode-acp", "codex-default"]);
        assert_eq!(
            fallback_instance(&only_codex, &[]).as_deref(),
            Some("codex-default")
        );
        assert_eq!(fallback_instance(&registry(&[]), &["claude-default"]), None);
    }

    #[test]
    fn without_any_provider_nothing_changes_and_the_turn_fails_as_before() {
        let reg = registry(&[]);
        let st = state("replay", None, "claude-default");
        let mut cmd = send(None, None);
        assert_eq!(reroute_unknown(&reg, "claude-default", &st, &mut cmd), None);
    }

    fn core(dir: &std::path::Path, ids: &[&str]) -> Arc<crate::CoreRuntime> {
        let id = fondation_auth::HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(fondation_store::FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(fondation_auth::AssetStore::new(dir.join("assets")).unwrap());
        Arc::new(crate::CoreRuntime::new(
            id,
            store,
            assets,
            Arc::new(registry(ids)),
            0,
        ))
    }

    fn commit(rt: &crate::CoreRuntime, key: &str, cmd: OrchestrationCommand) {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
    }

    #[test]
    fn boot_moves_a_thread_left_on_replay_once_and_logs_it() {
        let dir = tempfile::tempdir().unwrap();
        let rt = core(dir.path(), &["claude-default"]);
        commit(
            &rt,
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Chats".into(),
                root_path: "/tmp/p1".into(),
            },
        );
        for (tid, prov) in [("t_replay", "replay"), ("t_claude", "claude-default")] {
            commit(
                &rt,
                tid,
                OrchestrationCommand::CreateThread {
                    thread_id: tid.into(),
                    project_id: "p1".into(),
                    title: "Plan demo".into(),
                    provider_instance_id: prov.into(),
                    model_id: Some(format!("{prov}-v1")),
                    runtime_mode: RuntimeMode::Auto,
                    interaction_mode: InteractionMode::Default,
                    use_worktree: false,
                    base_branch: None,
                    parent_thread_id: None,
                    link_origin: None,
                    is_side_chat: false,
                },
            );
        }
        assert_eq!(migrate_test_instance_threads(&rt), 1);
        let st = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(
            st.threads["t_replay"].provider_instance_id,
            "claude-default"
        );
        assert_eq!(st.threads["t_replay"].model_id, None);
        assert_eq!(
            st.threads["t_claude"].model_id.as_deref(),
            Some("claude-default-v1")
        );
        assert_eq!(migrate_test_instance_threads(&rt), 0, "idempotent");

        // A test daemon that runs replay keeps its threads on it.
        let dir2 = tempfile::tempdir().unwrap();
        let test_rt = core(dir2.path(), &["replay", "claude-default"]);
        assert_eq!(migrate_test_instance_threads(&test_rt), 0);
    }
}
