//! `EnsureWorktree`: the worktree of a new worktree thread (moved out of `lib.rs`).
//!
//! The folder comes from "Worktree location" (`FondationRuntime::worktrees_root`), the branch from
//! "Branch prefix", and the start point follows "Start from remote" (`settings.rs`). Submodules,
//! `t3.json` layout commands and the setup script are unchanged.

use std::path::PathBuf;
use std::sync::Arc;

use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use tracing::warn;

use super::settings;
use crate::FondationRuntime;

impl FondationRuntime {
    pub(crate) async fn ensure_worktree(
        self: &Arc<Self>,
        thread_id: String,
        project_root: String,
        base_branch: Option<String>,
    ) {
        // B6: the thread's turn waits on this gate; dropped without an outcome (panic,
        // early return) it fails the turn instead of leaving it waiting.
        let gate = crate::turn_effects::GateGuard::new(&self.worktree_gates, &thread_id);
        // Projet multi-dépôts : un worktree par dépôt choisi (worktree_repositories.rs).
        let chosen = self.worktree_repositories_for_thread(&thread_id);
        // Hors du dépôt (T3 `~/.t3/worktrees`) : la copie principale reste propre.
        let worktrees_root = self.worktrees_root();
        let wt_path = crate::worktree_repositories::thread_workspace(
            &worktrees_root,
            std::path::Path::new(&project_root),
            &thread_id,
        );
        let git = Arc::clone(&self.git);
        let root = PathBuf::from(project_root);
        let wt_clone = wt_path.clone();
        // Réglage "Worktree submodules" : surcharge du projet, environnement, puis t3.json
        // (worktree_layout.rs), défaut récursif.
        let thread_project = self
            .store
            .load_orchestrator_state()
            .ok()
            .and_then(|st| st.threads.get(&thread_id).map(|t| t.project_id.clone()));
        // "Branch prefix" and "Start from remote" (settings.rs).
        let branch = settings::initial_branch(&self.store, thread_project.as_deref(), &thread_id);
        let from_remote = settings::bool_setting(
            &self.store,
            thread_project.as_deref(),
            settings::FROM_REMOTE,
            true,
        );
        let br_clone = branch.clone();
        let submodules = crate::worktree_layout::resolve_submodules(
            |k| self.store.get_kv(k).ok().flatten(),
            thread_project.as_deref(),
            &root,
        );
        // `worktreeLayout.create` du t3.json, seulement s'il est approuvé tel quel.
        let layout_create = thread_project.as_deref().and_then(|p| {
            let approved = self
                .store
                .get_kv(&crate::worktree_layout::approvals_key(p))
                .ok()
                .flatten()
                .unwrap_or_default();
            crate::worktree_layout::runnable(&root, &approved, "create")
        });
        // Suivi réel des étapes (worktree_setup.rs, carte T3 "Worktree setup").
        let setup_script = self.store.load_orchestrator_state().ok().and_then(|st| {
            let pid = st.threads.get(&thread_id)?.project_id.clone();
            st.projects.get(&pid)?.setup_script.clone()
        });
        let tracker = crate::worktree_setup::SetupTracker::begin(
            &thread_id,
            &branch,
            base_branch.as_deref(),
            &wt_path,
            setup_script.as_deref(),
        );
        let tr = tracker.clone();
        let res = tokio::task::spawn_blocking(move || {
            tr.stage("fetch", "running", None);
            match crate::worktree_setup::fetch_base(&root, base_branch.as_deref()) {
                None => tr.stage("fetch", "skipped", None),
                Some(Ok(())) => tr.stage("fetch", "done", None),
                Some(Err(e)) => tr.stage("fetch", "warning", Some(e)),
            }
            tr.stage("checkout", "running", None);
            let tid = wt_clone
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            let r = if let Some(cmd) = layout_create.as_deref() {
                // Le projet monte lui-même le dossier du fil (t3.json worktreeLayout.create).
                let repos = chosen.clone().unwrap_or_default();
                let env = crate::worktree_layout::LayoutEnv {
                    project_root: &root,
                    worktree_root: &wt_clone,
                    branch: &br_clone,
                    base: base_branch.as_deref(),
                    repositories: &repos,
                };
                crate::worktree_layout::run(
                    cmd,
                    &env,
                    crate::worktree_layout::CREATE_TIMEOUT,
                    |l| tr.push_tail("checkout", l),
                )
            } else {
                crate::worktree_repositories::create_thread_worktrees_from(
                    &git,
                    &worktrees_root,
                    &root,
                    &tid,
                    &br_clone,
                    base_branch.as_deref(),
                    chosen.as_deref(),
                    &submodules,
                    from_remote,
                )
                .map(|_| ())
                .map_err(|e| e.to_string())
            };
            match &r {
                Ok(()) => {
                    tr.stage("checkout", "done", None);
                    let sub =
                        if submodules == "none" || !crate::worktree_setup::has_submodules(&root) {
                            "skipped"
                        } else {
                            "done"
                        };
                    tr.stage("submodules", sub, None);
                }
                Err(_) => tr.stage("checkout", "failed", None),
            }
            r
        })
        .await
        .unwrap_or_else(|e| Err(e.to_string()));
        match res {
            Ok(()) => {
                let bound = self
                    .report(
                        CommandEnvelope {
                            idempotency_key: format!("wt_{thread_id}"),
                            command: OrchestrationCommand::WorktreeBound {
                                thread_id: thread_id.clone(),
                                branch,
                                worktree_path: wt_path.display().to_string(),
                            },
                        },
                        true,
                    )
                    .await;
                // The turn may start once the thread points at its worktree.
                gate.finish(bound.map(|_| ()));
                let tr = tracker.clone();
                let cwd = wt_path.clone();
                // Détaché : un script de setup long ne bloque pas les autres effets.
                drop(tokio::task::spawn_blocking(move || {
                    // Managed policy (T3 worktreeLayoutCommands: false): none runs.
                    let denied = crate::managed_policy::capability_denial(
                        crate::managed_policy::Capability::WorktreeLayoutCommands,
                    );
                    match tr.setup_command() {
                        Some(_) if denied.is_some() => {
                            let reason = denied.unwrap_or_default();
                            tr.push_tail("setup-script", reason.clone());
                            tr.stage("setup-script", "skipped", Some(reason));
                        }
                        Some(cmd) => {
                            tr.stage("setup-script", "running", None);
                            let ok = crate::worktree_setup::run_setup_script(&tr, &cwd, &cmd);
                            tr.stage("setup-script", if ok { "done" } else { "failed" }, None);
                        }
                        None => tr.stage("setup-script", "skipped", None),
                    }
                    tr.stage("agent", "done", None);
                    tr.finish("done", None);
                }));
            }
            Err(e) => {
                warn!(thread_id = %thread_id, error = %e, "worktree_create_failed");
                gate.finish(Err(e.clone()));
                tracker.finish("failed", Some(e));
            }
        }
    }
}
