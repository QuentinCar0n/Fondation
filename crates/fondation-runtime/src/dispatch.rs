//! The dispatch path of every command (plan task 1.7c): interceptors, then under one lock the
//! idempotency check, the managed policy, the guards, the decision, the commit and the event
//! publish. What runs around it that the core does not own (turn effects, titles, settle,
//! restart refusal) comes from the assembly's [`DispatchExecutor`].

use std::any::Any;
use std::sync::Arc;

use fondation_ext_api::GuardDecision;
use fondation_orchestrator::{Decision, OrchestratorState, decide};
use fondation_protocol::{
    CommandEnvelope, CommandReceipt, OrchestrationCommand, OutboxEffect, ProviderInstanceConfig,
};
use fondation_store::ForkCopy;

use crate::core::CoreRuntime;
use crate::server::managed_policy;
use crate::sys::now_ms;
use crate::thread::{branch, item_ordinal, provider_route};

/// Notes the executor takes from a command before it is decided and gets back once its
/// effects may run (for example the title to generate after a first message).
pub type DispatchNotes = Box<dyn Any + Send>;

/// The assembly's part of a dispatch. Every method runs once per decided command.
pub trait DispatchExecutor: Send + Sync {
    /// Under the dispatch lock, with the state the command is decided on and before any
    /// change to the command. `Err` refuses it with that wire string.
    fn begin(
        &self,
        state: &OrchestratorState,
        envelope: &CommandEnvelope,
    ) -> Result<DispatchNotes, String>;

    /// Under the dispatch lock, right after the commit and before the events are published.
    fn committed(&self, decision: &Decision, fork: Option<&ForkCopy>);

    /// After the lock is released: start the effects and run what follows the command.
    fn after(&self, effects: Vec<OutboxEffect>, notes: DispatchNotes);
}

/// No assembly: nothing runs around the decision (core unit tests).
struct NoExecutor;

impl DispatchExecutor for NoExecutor {
    fn begin(&self, _: &OrchestratorState, _: &CommandEnvelope) -> Result<DispatchNotes, String> {
        Ok(Box::new(()))
    }
    fn committed(&self, _: &Decision, _: Option<&ForkCopy>) {}
    fn after(&self, effects: Vec<OutboxEffect>, _: DispatchNotes) {
        if !effects.is_empty() {
            tracing::debug!(count = effects.len(), "dispatch_effects_without_executor");
        }
    }
}

impl CoreRuntime {
    /// Sets the assembly's executor, once, before the server starts.
    pub fn set_dispatch_executor(&self, executor: Arc<dyn DispatchExecutor>) {
        if self.dispatch_executor.set(executor).is_err() {
            tracing::warn!("dispatch_executor_already_set");
        }
    }

    fn executor(&self) -> Arc<dyn DispatchExecutor> {
        self.dispatch_executor
            .get()
            .cloned()
            .unwrap_or_else(|| Arc::new(NoExecutor))
    }

    /// Commits projection events that do not go through the orchestrator (a card answered, a
    /// session forgotten, imported messages) under the dispatch lock, built from the state read
    /// inside that lock (C7, C14: handlers used to write a thread copy read before the lock, so a
    /// running thread could be written back as idle, and ordinals chosen outside it could clash).
    /// `build` returns the events, or none for nothing to do. A key already committed is a no-op.
    /// Returns whether something was committed; `store_err` maps a store failure.
    pub fn commit_projection<E>(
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
        let committed = match self.store.commit_decision(key, &d, now_ms()) {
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

    /// Dispatches a client command (every guard and interceptor applies).
    pub fn dispatch(&self, envelope: CommandEnvelope) -> Result<CommandReceipt, String> {
        self.dispatch_command(envelope, false)
    }

    /// Dispatches a command of an extension's own runtime (the bots runtime creating a bot's
    /// project and home thread): guards that do not apply to it are skipped.
    pub fn dispatch_internal(&self, envelope: CommandEnvelope) -> Result<CommandReceipt, String> {
        self.dispatch_command(envelope, true)
    }

    /// Serializes decision and SQLite commit, notifies subscribers, and hands the effects to the
    /// executor. `internal` is an extension's own runtime (the bots runtime creating a bot's
    /// project): guards and interceptors that do not apply to it are skipped.
    pub fn dispatch_command(
        &self,
        envelope: CommandEnvelope,
        internal: bool,
    ) -> Result<CommandReceipt, String> {
        // Interceptors run without the hooks lock held: one may dispatch a command itself.
        let interceptors = self.extensions.hooks().interceptors();
        for i in &interceptors {
            if let Some(r) = i.intercept_command(&envelope, internal) {
                return r;
            }
        }
        let fork_info = match &envelope.command {
            OrchestrationCommand::ForkThread {
                new_thread_id,
                source_thread_id,
                up_to_ordinal,
                ..
            } => Some((
                source_thread_id.clone(),
                new_thread_id.clone(),
                *up_to_ordinal,
            )),
            _ => None,
        };
        let executor = self.executor();

        let (receipt, effects, notes) = {
            let _guard = self.dispatch_lock.lock();
            if let Ok(Some(existing)) = self.store.get_receipt(&envelope.idempotency_key) {
                return Ok(existing);
            }
            let state = self
                .store
                .load_orchestrator_state()
                .map_err(|e| e.to_string())?;
            // Server: a thread, mode switch or turn above the managed policy's
            // limits.maxRuntimeMode, or on a driver it does not allow, is refused whatever the
            // client sent (managedRuntimeModeDenial, isManagedDriverAllowed).
            {
                let configs = std::cell::OnceCell::new();
                let driver_of = |id: &str| {
                    configs
                        .get_or_init(|| self.store.list_provider_configs().unwrap_or_default())
                        .iter()
                        .find(|c: &&ProviderInstanceConfig| c.instance_id == id)
                        .map(|c| (c.driver_kind.clone(), c.label.clone()))
                };
                if let Some(reason) =
                    managed_policy::command_denial(&state, &envelope.command, driver_of)
                {
                    return Err(reason);
                }
            }
            let now = now_ms();
            let notes = executor.begin(&state, &envelope)?;
            let mut command = envelope.command;
            if let OrchestrationCommand::RespondApproval {
                request_id,
                decision,
                ..
            } = &mut command
            {
                *decision = self.secrets.narrow(request_id, decision.clone());
            }
            item_ordinal::normalize(&self.store, &state, &mut command);
            branch::fill_initial_branch(&state, &mut command);
            // Issue #6: a turn for a provider instance that is not registered (a removed account,
            // a test agent) runs on one that is, with a handoff line, instead of failing forever.
            if matches!(command, OrchestrationCommand::SendTurn { .. }) {
                let default = self
                    .store
                    .get_settings()
                    .map(|s| s.default_provider_instance_id)
                    .unwrap_or_default();
                if let Some(r) =
                    provider_route::reroute_unknown(&self.providers, &default, &state, &mut command)
                {
                    tracing::warn!(thread_id = %r.thread_id, from = %r.from, to = %r.to, "provider_instance_unknown_rerouted");
                }
            }
            // B7: a run the thread is no longer on (Stop then the next turn, "Edit from here")
            // adds no row; it may only close a row it already has. One indexed lookup, only for
            // such a run's rows.
            let superseded = fondation_orchestrator::superseded_new_row(&state, &command, |id| {
                !matches!(self.store.item_ordinal(id), Ok(None))
            });
            let decision = if let Some(item) = superseded {
                tracing::debug!(thread_id = %item.thread_id, run_id = %item.run_id, item_id = %item.id, "superseded_run_row_dropped");
                Decision::superseded_row(item)
            } else {
                // Extension rules first (bot home thread, bot projects): the first guard that
                // denies wins, with the wire string clients know. An extension's own runtime
                // skips the guards that do not apply to it (the bot project reservation).
                if let GuardDecision::Deny(why) =
                    self.extensions.hooks().guard_as(&state, &command, internal)
                {
                    return Err(why);
                }
                decide(&state, command, now).map_err(|e| e.to_string())?
            };
            // C6: the fork's history is copied in the fork's own transaction.
            let fork_copy = fork_info.map(|(src, dst, ord)| ForkCopy {
                source_thread_id: src,
                target_thread_id: dst,
                up_to_ordinal: ord,
            });
            let (receipt, committed) = self
                .store
                .commit_decision_with_fork(
                    &envelope.idempotency_key,
                    &decision,
                    now,
                    fork_copy.as_ref(),
                )
                .map_err(|e| e.to_string())?;
            executor.committed(&decision, fork_copy.as_ref());
            if let Some(idx) = self.locations.lock().as_mut() {
                for (_, ev) in &committed {
                    idx.apply(ev);
                }
            }
            // Published under the dispatch lock: two concurrent dispatches reach subscribers in
            // commit order (seq 10 before 11), never reversed. `send` never blocks.
            for (seq, ev) in committed {
                let _ = self.events_tx.send((seq, ev));
            }
            (receipt, decision.effects, notes)
        };

        executor.after(effects, notes);
        Ok(receipt)
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_ext_api::{CommandGuard, MessageInterceptor};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;

    use super::*;

    fn core(dir: &std::path::Path) -> CoreRuntime {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        CoreRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn create(project_id: &str, key: &str) -> CommandEnvelope {
        CommandEnvelope {
            idempotency_key: key.into(),
            command: OrchestrationCommand::CreateProject {
                project_id: project_id.into(),
                name: "P".into(),
                root_path: "/tmp/p".into(),
            },
        }
    }

    struct DenyReserved;
    impl CommandGuard for DenyReserved {
        fn guard(&self, _: &OrchestratorState, cmd: &OrchestrationCommand) -> GuardDecision {
            match cmd {
                OrchestrationCommand::CreateProject { project_id, .. }
                    if project_id.starts_with("res_") =>
                {
                    GuardDecision::Deny("reserved".into())
                }
                _ => GuardDecision::Allow,
            }
        }
        fn applies_to_internal(&self) -> bool {
            false
        }
    }

    struct RefuseBlocked;
    impl MessageInterceptor for RefuseBlocked {
        fn intercept_command(
            &self,
            env: &CommandEnvelope,
            _internal: bool,
        ) -> Option<Result<CommandReceipt, String>> {
            matches!(&env.command, OrchestrationCommand::CreateProject { project_id, .. } if project_id == "blocked")
                .then(|| Err("blocked".to_string()))
        }
    }

    #[derive(Default)]
    struct Counting {
        begun: AtomicUsize,
        committed: AtomicUsize,
        after: AtomicUsize,
    }
    impl DispatchExecutor for Counting {
        fn begin(
            &self,
            _: &OrchestratorState,
            env: &CommandEnvelope,
        ) -> Result<DispatchNotes, String> {
            self.begun.fetch_add(1, Ordering::SeqCst);
            if env.idempotency_key == "refuse" {
                return Err("draining".into());
            }
            Ok(Box::new(7u8))
        }
        fn committed(&self, _: &Decision, _: Option<&ForkCopy>) {
            self.committed.fetch_add(1, Ordering::SeqCst);
        }
        fn after(&self, _: Vec<OutboxEffect>, notes: DispatchNotes) {
            assert_eq!(notes.downcast_ref::<u8>(), Some(&7));
            self.after.fetch_add(1, Ordering::SeqCst);
        }
    }

    /// Interceptors run first, guards before the decision (skipped for internal commands when
    /// they say so), the executor around the commit, and a replayed key commits nothing.
    #[test]
    fn dispatch_runs_interceptors_guards_and_the_executor_in_order() {
        let dir = tempfile::tempdir().unwrap();
        let core = core(dir.path());
        core.extensions.add_hooks(|h| {
            h.add_guard(Arc::new(DenyReserved));
            h.add_interceptor(Arc::new(RefuseBlocked));
        });
        let exec = Arc::new(Counting::default());
        core.set_dispatch_executor(exec.clone());

        assert_eq!(
            core.dispatch_command(create("blocked", "k0"), false),
            Err("blocked".into())
        );
        assert_eq!(
            exec.begun.load(Ordering::SeqCst),
            0,
            "intercepted before the lock"
        );

        assert_eq!(
            core.dispatch_command(create("res_a", "k1"), false),
            Err("reserved".into())
        );
        assert!(core.dispatch_command(create("res_a", "k2"), true).is_ok());

        assert_eq!(
            core.dispatch_command(create("p", "refuse"), false),
            Err("draining".into())
        );
        let first = core.dispatch_command(create("p", "k3"), false).unwrap();
        let again = core.dispatch_command(create("p", "k3"), false).unwrap();
        assert_eq!(first, again);
        assert_eq!(exec.committed.load(Ordering::SeqCst), 2);
        assert_eq!(exec.after.load(Ordering::SeqCst), 2);
        assert!(
            core.store
                .load_orchestrator_state()
                .unwrap()
                .projects
                .contains_key("p")
        );
    }
}
