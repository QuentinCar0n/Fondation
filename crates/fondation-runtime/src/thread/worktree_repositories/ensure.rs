//! `EnsureWorktree`: the worktree of a new worktree thread (moved out of `lib.rs`).
//!
//! The folder comes from "Worktree location" (`CoreRuntime::worktrees_root`), the branch from
//! "Branch prefix", and the start point follows "Start from remote" (`settings.rs`). Submodules,
//! `t3.json` layout commands and the setup script are unchanged.

use std::path::PathBuf;
use std::sync::Arc;

use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use tracing::warn;

use super::settings;
use crate::CoreRuntime;

impl CoreRuntime {
    pub async fn ensure_worktree(
        self: &Arc<Self>,
        thread_id: String,
        project_root: String,
        base_branch: Option<String>,
    ) {
        // B6: the thread's turn waits on this gate; dropped without an outcome (panic,
        // early return) it fails the turn instead of leaving it waiting.
        let gate = crate::thread::worktree_gates::GateGuard::new(&self.worktree_gates, &thread_id);
        // Projet multi-dépôts : un worktree par dépôt choisi (worktree_repositories.rs).
        let chosen = self.worktree_repositories_for_thread(&thread_id);
        // Hors du dépôt (T3 `~/.t3/worktrees`) : la copie principale reste propre.
        let worktrees_root = self.worktrees_root();
        let wt_path = crate::thread::worktree_repositories::thread_workspace(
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
        let submodules = crate::thread::worktree_layout::resolve_submodules(
            |k| self.store.get_kv(k).ok().flatten(),
            thread_project.as_deref(),
            &root,
        );
        // `worktreeLayout.create` du t3.json, seulement s'il est approuvé tel quel.
        let layout_create = thread_project.as_deref().and_then(|p| {
            let approved = self
                .store
                .get_kv(&crate::thread::worktree_layout::approvals_key(p))
                .ok()
                .flatten()
                .unwrap_or_default();
            crate::thread::worktree_layout::runnable(&root, &approved, "create")
        });
        // Suivi réel des étapes (worktree_setup.rs, carte T3 "Worktree setup").
        let setup_script = self.store.load_orchestrator_state().ok().and_then(|st| {
            let pid = st.threads.get(&thread_id)?.project_id.clone();
            st.projects.get(&pid)?.setup_script.clone()
        });
        let tracker = crate::thread::worktree_setup::SetupTracker::begin(
            &thread_id,
            &branch,
            base_branch.as_deref(),
            &wt_path,
            setup_script.as_deref(),
        );
        let tr = tracker.clone();
        let res = tokio::task::spawn_blocking(move || {
            tr.stage("fetch", "running", None);
            match crate::thread::worktree_setup::fetch_base(&root, base_branch.as_deref()) {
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
                let env = crate::thread::worktree_layout::LayoutEnv {
                    project_root: &root,
                    worktree_root: &wt_clone,
                    branch: &br_clone,
                    base: base_branch.as_deref(),
                    repositories: &repos,
                };
                crate::thread::worktree_layout::run(
                    cmd,
                    &env,
                    crate::thread::worktree_layout::CREATE_TIMEOUT,
                    |l| tr.push_tail("checkout", l),
                )
            } else {
                crate::thread::worktree_repositories::create_thread_worktrees_from(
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
                    let sub = if submodules == "none"
                        || !crate::thread::worktree_setup::has_submodules(&root)
                    {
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
                    let denied = crate::server::managed_policy::capability_denial(
                        crate::server::managed_policy::Capability::WorktreeLayoutCommands,
                    );
                    match tr.setup_command() {
                        Some(_) if denied.is_some() => {
                            let reason = denied.unwrap_or_default();
                            tr.push_tail("setup-script", reason.clone());
                            tr.stage("setup-script", "skipped", Some(reason));
                        }
                        Some(cmd) => {
                            tr.stage("setup-script", "running", None);
                            let ok =
                                crate::thread::worktree_setup::run_setup_script(&tr, &cwd, &cmd);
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

#[cfg(test)]
mod tests {
    use std::path::Path;
    use std::process::Command;
    use std::sync::Arc;

    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_orchestrator::decide;
    use fondation_protocol::{OrchestrationCommand, OutboxEffect};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use serde_json::json;

    use crate::CoreRuntime;

    fn git(dir: &Path, args: &[&str]) -> String {
        let o = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(["-c", "user.email=t@t", "-c", "user.name=t"])
            .args(args)
            .output()
            .unwrap();
        assert!(o.status.success(), "git {args:?}");
        String::from_utf8_lossy(&o.stdout).trim().to_string()
    }

    /// The KV rows the Mac and iOS Worktrees pages write ("Worktree location", "Branch prefix"
    /// with a project override) decide where the `EnsureWorktree` effect puts the worktree and
    /// which branch it starts on.
    #[tokio::test]
    async fn ensure_worktree_follows_location_and_branch_prefix_settings() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("repo");
        std::fs::create_dir_all(&root).unwrap();
        git(&root, &["init", "-q", "-b", "main"]);
        git(&root, &["commit", "-q", "--allow-empty", "-m", "one"]);
        let data = tmp.path().join("data");
        std::fs::create_dir_all(&data).unwrap();
        let id = HostIdentity::load_or_create(&data.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&data.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(data.join("assets")).unwrap());
        let rt = Arc::new(CoreRuntime::new(
            id,
            store,
            assets,
            Arc::new(ProviderRegistry::default()),
            0,
        ));

        let location = tmp.path().join("elsewhere");
        let kv = |k: &str, v: serde_json::Value| rt.store.put_kv(k, &v, 1).unwrap();
        kv(
            "settings.worktreeLocation",
            json!(location.display().to_string()),
        );
        kv("settings.branchNamePrefix", json!("env/"));
        kv("settings.project.pw.branchNamePrefix", json!("fd"));
        kv("settings.worktreeFromRemote", json!(false));
        assert_eq!(rt.worktrees_root(), location);

        let mut n = 0;
        let mut commit = |command: OrchestrationCommand| {
            n += 1;
            let st = rt.store.load_orchestrator_state().unwrap();
            let d = decide(&st, command, 100).unwrap();
            rt.store.commit_decision(&format!("k{n}"), &d, 100).unwrap();
            d
        };
        commit(OrchestrationCommand::CreateProject {
            project_id: "pw".into(),
            name: "repo".into(),
            root_path: root.display().to_string(),
        });
        let d = commit(OrchestrationCommand::CreateThread {
            thread_id: "thr_set00".into(),
            project_id: "pw".into(),
            title: "settings".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: fondation_protocol::RuntimeMode::Auto,
            interaction_mode: fondation_protocol::InteractionMode::Default,
            use_worktree: true,
            base_branch: Some("main".into()),
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        });
        let effect = d
            .effects
            .into_iter()
            .find(|e| matches!(e, OutboxEffect::EnsureWorktree { .. }))
            .unwrap();
        let OutboxEffect::EnsureWorktree {
            thread_id,
            project_root,
            base_branch,
        } = effect
        else {
            unreachable!()
        };
        rt.ensure_worktree(thread_id, project_root, base_branch)
            .await;

        let ws =
            crate::thread::worktree_repositories::thread_workspace(&location, &root, "thr_set00");
        assert!(ws.starts_with(&location), "{}", ws.display());
        assert_eq!(
            git(&ws, &["rev-parse", "--abbrev-ref", "HEAD"]),
            "fd/thr_set0"
        );
        assert!(!rt.default_worktrees_root().join("repo").exists());
        let st = rt.store.load_orchestrator_state().unwrap();
        let t = st.threads.get("thr_set00").unwrap();
        assert_eq!(t.branch.as_deref(), Some("fd/thr_set0"));
        assert_eq!(
            t.worktree_path.as_deref(),
            Some(ws.display().to_string().as_str())
        );

        // Without the project override the environment prefix applies.
        rt.store
            .delete_kv("settings.project.pw.branchNamePrefix")
            .unwrap();
        assert_eq!(
            super::settings::initial_branch(&rt.store, Some("pw"), "thr_next0"),
            "env/thr_next"
        );
    }
}
