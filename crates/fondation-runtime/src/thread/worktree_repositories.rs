//! Worktree d'un thread sur un projet multi-dépôts ("Repositories in the new worktree",
//! "Each gets its own worktree on the thread's branch", "Start from this branch where a
//! repository has it").
//!
//! Le brouillon choisit les dépôts du projet ; le client enregistre ce choix par projet avec
//! `PUT /api/projects/{id}/worktree-repositories` (lu par `GET` sur la même route) avant de créer
//! le thread. À l'effet `EnsureWorktree`, le daemon crée un worktree par dépôt choisi, tous sur la
//! branche du thread, rangés sous `<données>/worktrees/<projet>/<thread>/<chemin relatif>` (hors//! du dépôt) : le dossier du thread reproduit la disposition du
//! projet. Sans choix enregistré, un projet dont la
//! racine est un dépôt garde l'ancien comportement (un seul worktree, la racine) ; un dossier qui
//! n'est pas un dépôt prend tous ses dépôts quand il en a au plus 8, comme la présélection.
//! La branche de départ ne sert que dans les dépôts qui l'ont ; les autres partent de leur HEAD.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use fondation_git::{GitError, GitService};
use serde::{Deserialize, Serialize};

use crate::CoreRuntime;
use crate::thread::project_repositories::{ProjectRepository, discover};

mod ensure;
pub mod settings;

/// Présélection : au plus 8 dépôts sont cochés d'office.
pub const AUTO_SELECT_LIMIT: usize = 8;

pub fn worktree_repositories_router() -> Router<Arc<CoreRuntime>> {
    Router::new().route(
        "/api/projects/{project_id}/worktree-repositories",
        get(api_get).put(api_put),
    )
}

/// Choix enregistré d'un projet : chemins absolus des dépôts cochés (`None` = jamais choisi).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorktreeRepositoriesChoice {
    #[serde(default)]
    pub repositories: Option<Vec<String>>,
}

pub fn kv_key(project_id: &str) -> String {
    format!("project.{project_id}.worktreeRepositories")
}

/// Un worktree à créer : dépôt source et dossier du worktree.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlannedWorktree {
    pub repository_path: PathBuf,
    pub relative_path: String,
    pub worktree_path: PathBuf,
}

/// Dossier commun des worktrees de threads, sous le dossier de données du daemon : jamais dans
/// le dépôt, la copie principale reste propre.
pub fn worktrees_root(data_dir: &Path) -> PathBuf {
    data_dir.join("worktrees")
}

/// Sous-dossier d'un projet : `<nom>-<empreinte du chemin>`, pour que deux projets de même nom
/// ne partagent pas de dossier. Empreinte FNV-1a 32 bits, stable d'une version à l'autre.
pub fn project_dir_name(project_root: &Path) -> String {
    let name: String = project_root
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' {
                c
            } else {
                '-'
            }
        })
        .collect();
    let name = name.trim_matches('.');
    let mut h: u32 = 0x811c_9dc5;
    for b in project_root.to_string_lossy().as_bytes() {
        h ^= u32::from(*b);
        h = h.wrapping_mul(0x0100_0193);
    }
    if name.is_empty() {
        format!("project-{h:08x}")
    } else {
        format!("{name}-{h:08x}")
    }
}

/// Dossier de travail du thread (lié au thread par `WorktreeBound`).
pub fn thread_workspace(worktrees_root: &Path, project_root: &Path, thread_id: &str) -> PathBuf {
    worktrees_root
        .join(project_dir_name(project_root))
        .join(thread_id)
}

/// Emplacement des anciennes versions, dans le dépôt (migré au démarrage, voir
/// `worktree_migration.rs`).
pub fn legacy_thread_workspace(project_root: &Path, thread_id: &str) -> PathBuf {
    project_root
        .join(fondation_git::LEGACY_WORKTREES_DIR)
        .join(thread_id)
}

/// Dépôts retenus et emplacement de chaque worktree. La racine (".") passe en premier, puis les
/// dépôts imbriqués par profondeur, pour que le worktree parent existe avant ses enfants.
pub fn plan(
    worktrees_root: &Path,
    project_root: &Path,
    thread_id: &str,
    repos: &[ProjectRepository],
    chosen: Option<&[String]>,
) -> Vec<PlannedWorktree> {
    let root_is_repo = repos.iter().any(|r| r.relative_path == ".");
    let selected: Vec<&ProjectRepository> = match chosen {
        Some(c) => repos
            .iter()
            // Windows compares paths (`C:/p/web` and `C:\p\web` name one folder); Unix the
            // text, as always.
            .filter(|r| {
                c.iter().any(|p| {
                    if cfg!(windows) {
                        Path::new(p) == Path::new(&r.repository_path)
                    } else {
                        p == &r.repository_path
                    }
                })
            })
            .collect(),
        None if root_is_repo => repos.iter().filter(|r| r.relative_path == ".").collect(),
        None if repos.len() <= AUTO_SELECT_LIMIT => repos.iter().collect(),
        None => Vec::new(),
    };
    let ws = thread_workspace(worktrees_root, project_root, thread_id);
    let mut out: Vec<PlannedWorktree> = selected
        .into_iter()
        .map(|r| PlannedWorktree {
            repository_path: PathBuf::from(&r.repository_path),
            relative_path: r.relative_path.clone(),
            worktree_path: if r.relative_path == "." {
                ws.clone()
            } else {
                ws.join(&r.relative_path)
            },
        })
        .collect();
    out.sort_by_key(|p| {
        let depth = if p.relative_path == "." {
            0
        } else {
            p.relative_path.matches('/').count() + 1
        };
        (depth, p.relative_path.clone())
    });
    out
}

/// Branche de départ dans ce dépôt : `base` s'il l'a (locale, sinon `origin/<base>`), sinon HEAD.
/// Avec « Start from remote », la branche distante suivie passe d'abord (`settings::start_point`).
pub fn base_for(repo: &Path, base: Option<&str>, from_remote: bool) -> Option<String> {
    settings::start_point(repo, base, from_remote)
}

/// Crée les worktrees du thread et renvoie le dossier à lier au thread. Échoue si aucun worktree
/// n'a pu être créé ; un dépôt imbriqué en échec (dossier déjà occupé, par exemple un sous-module
/// suivi par la racine) est sauté et journalisé. Tests only: the daemon passes "Start from
/// remote" through `create_thread_worktrees_from`.
#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub fn create_thread_worktrees(
    git: &GitService,
    worktrees_root: &Path,
    project_root: &Path,
    thread_id: &str,
    branch: &str,
    base: Option<&str>,
    chosen: Option<&[String]>,
    submodules: &str,
) -> Result<PathBuf, GitError> {
    create_thread_worktrees_from(
        git,
        worktrees_root,
        project_root,
        thread_id,
        branch,
        base,
        chosen,
        submodules,
        false,
    )
}

/// `create_thread_worktrees`, starting from the remote branch with `from_remote`.
#[allow(clippy::too_many_arguments)]
pub fn create_thread_worktrees_from(
    git: &GitService,
    worktrees_root: &Path,
    project_root: &Path,
    thread_id: &str,
    branch: &str,
    base: Option<&str>,
    chosen: Option<&[String]>,
    submodules: &str,
    from_remote: bool,
) -> Result<PathBuf, GitError> {
    let repos = discover(project_root);
    let planned = plan(worktrees_root, project_root, thread_id, &repos, chosen);
    if planned.is_empty() {
        return Err(GitError::Command(
            "no repository selected for the worktree".into(),
        ));
    }
    let ws = thread_workspace(worktrees_root, project_root, thread_id);
    let mut created = 0usize;
    let mut first_err = None;
    for p in &planned {
        if p.worktree_path != ws && p.worktree_path.exists() {
            let occupied = std::fs::read_dir(&p.worktree_path)
                .map(|mut d| d.next().is_some())
                .unwrap_or(true);
            if occupied {
                tracing::warn!(repo = %p.relative_path, "worktree_path_occupied");
                continue;
            }
            let _ = std::fs::remove_dir(&p.worktree_path);
        }
        let start = base_for(&p.repository_path, base, from_remote);
        match git.create_worktree(
            &p.repository_path,
            &p.worktree_path,
            branch,
            start.as_deref(),
        ) {
            Ok(()) => {
                created += 1;
                if let Err(e) = git.init_submodules(&p.worktree_path, submodules) {
                    tracing::warn!(error = %e, repo = %p.relative_path, "worktree_submodules_failed");
                }
            }
            Err(e) => {
                tracing::warn!(error = %e, repo = %p.relative_path, "worktree_create_failed");
                first_err.get_or_insert(e);
            }
        }
    }
    if created == 0 {
        return Err(first_err.unwrap_or_else(|| GitError::Command("no worktree created".into())));
    }
    if !ws.exists() {
        std::fs::create_dir_all(&ws)?;
    }
    Ok(ws)
}

impl CoreRuntime {
    /// Dossier des worktrees de threads de ce daemon (`<données>/worktrees`).
    /// Folder of new worktrees: "Worktree location" when set, else the daemon's own folder.
    pub fn worktrees_root(&self) -> PathBuf {
        settings::configured_location(&self.store).unwrap_or_else(|| self.default_worktrees_root())
    }

    /// The daemon's own worktrees folder, where worktrees made before a location was set live.
    pub fn default_worktrees_root(&self) -> PathBuf {
        worktrees_root(self.store.data_dir())
    }

    /// Choix de dépôts enregistré pour le projet du thread (`None` si jamais choisi).
    pub fn worktree_repositories_for_thread(&self, thread_id: &str) -> Option<Vec<String>> {
        let project_id =
            self.with_locations(|idx| idx.threads.get(thread_id).map(|t| t.project_id.clone()))?;
        let v = self.store.get_kv(&kv_key(&project_id)).ok().flatten()?;
        serde_json::from_value::<WorktreeRepositoriesChoice>(v)
            .ok()?
            .repositories
    }
}

async fn api_get(
    State(rt): State<Arc<CoreRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<WorktreeRepositoriesChoice>, (StatusCode, String)> {
    rt.resolve_project_root(&project_id)
        .ok_or((StatusCode::NOT_FOUND, "project not found".to_string()))?;
    let v = rt.store.get_kv(&kv_key(&project_id)).ok().flatten();
    Ok(Json(
        v.and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default(),
    ))
}

async fn api_put(
    State(rt): State<Arc<CoreRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(body): Json<WorktreeRepositoriesChoice>,
) -> Result<Json<WorktreeRepositoriesChoice>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or((StatusCode::NOT_FOUND, "project not found".to_string()))?;
    // Seuls les dépôts réellement trouvés sous la racine du projet sont gardés.
    let known: Vec<String> = tokio::task::spawn_blocking(move || discover(&root))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .into_iter()
        .map(|r| r.repository_path)
        .collect();
    let clean = WorktreeRepositoriesChoice {
        repositories: body
            .repositories
            .map(|v| v.into_iter().filter(|p| known.contains(p)).collect()),
    };
    let value =
        serde_json::to_value(&clean).map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    rt.store
        .put_kv(&kv_key(&project_id), &value, chrono_now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(clean))
}

fn chrono_now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    /// Dépôt git réel dans un dossier temporaire, avec un commit et, au besoin, une branche.
    fn init_repo(dir: &Path, extra_branch: Option<&str>) {
        std::fs::create_dir_all(dir).unwrap();
        let run = |args: &[&str]| {
            let o = Command::new("git")
                .arg("-C")
                .arg(dir)
                .args([
                    "-c",
                    "user.email=t@t",
                    "-c",
                    "user.name=t",
                    "-c",
                    "init.defaultBranch=main",
                ])
                .args(args)
                .output()
                .unwrap();
            assert!(
                o.status.success(),
                "{:?}: {}",
                args,
                String::from_utf8_lossy(&o.stderr)
            );
        };
        run(&["init", "-q"]);
        std::fs::write(dir.join("README.md"), dir.display().to_string()).unwrap();
        run(&["add", "."]);
        run(&["commit", "-qm", "init"]);
        if let Some(b) = extra_branch {
            run(&["branch", b]);
        }
    }

    fn head_branch(dir: &Path) -> String {
        let o = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(["rev-parse", "--abbrev-ref", "HEAD"])
            .output()
            .unwrap();
        String::from_utf8_lossy(&o.stdout).trim().to_string()
    }

    fn repo(root: &Path, rel: &str) -> ProjectRepository {
        let p = if rel == "." {
            root.to_path_buf()
        } else {
            root.join(rel)
        };
        ProjectRepository {
            name: p.file_name().unwrap().to_string_lossy().into_owned(),
            relative_path: rel.into(),
            repository_path: p.display().to_string(),
        }
    }

    #[test]
    fn plan_keeps_single_worktree_for_a_root_repository_without_choice() {
        let root = Path::new("/p");
        let repos = vec![repo(root, "."), repo(root, "sub")];
        let wr = Path::new("/d/worktrees");
        let p = plan(wr, root, "thr_1", &repos, None);
        assert_eq!(p.len(), 1);
        assert_eq!(
            p[0].worktree_path,
            wr.join(project_dir_name(root)).join("thr_1")
        );
        assert!(p[0].worktree_path.starts_with(wr), "hors du dépôt");
    }

    #[test]
    fn plan_preselects_up_to_eight_nested_repositories_and_orders_parents_first() {
        let root = Path::new("/p");
        let repos = vec![
            repo(root, "libs/shared"),
            repo(root, "api"),
            repo(root, "web"),
        ];
        let wr = Path::new("/d/worktrees");
        let p = plan(wr, root, "thr_1", &repos, None);
        let rels: Vec<_> = p.iter().map(|x| x.relative_path.as_str()).collect();
        assert_eq!(rels, vec!["api", "web", "libs/shared"]);
        assert_eq!(
            p[2].worktree_path,
            wr.join(project_dir_name(root)).join("thr_1/libs/shared")
        );
        let many: Vec<_> = (0..9).map(|i| repo(root, &format!("r{i}"))).collect();
        assert!(
            plan(wr, root, "thr_1", &many, None).is_empty(),
            "plus de 8 dépôts : choix requis"
        );
    }

    #[test]
    fn plan_follows_the_saved_choice() {
        let root = Path::new("/p");
        let repos = vec![repo(root, "."), repo(root, "api"), repo(root, "web")];
        let chosen = vec![
            "/p/web".to_string(),
            "/p".to_string(),
            "/elsewhere".to_string(),
        ];
        let wr = Path::new("/d/worktrees");
        let rels: Vec<_> = plan(wr, root, "t", &repos, Some(&chosen))
            .into_iter()
            .map(|x| x.relative_path)
            .collect();
        assert_eq!(rels, vec![".".to_string(), "web".to_string()]);
        assert!(plan(wr, root, "t", &repos, Some(&[])).is_empty());
    }

    #[test]
    fn creates_one_worktree_per_selected_repository_on_the_thread_branch() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("multi");
        init_repo(&root.join("api"), Some("release"));
        init_repo(&root.join("web"), None);
        init_repo(&root.join("libs/shared"), Some("release"));
        let git = GitService::default();
        let chosen: Vec<String> = ["api", "libs/shared"]
            .iter()
            .map(|r| root.join(r).display().to_string())
            .collect();
        let ws = create_thread_worktrees(
            &git,
            &tmp.path().join("data/worktrees"),
            &root,
            "thr_multi",
            "fondation/thr_mult",
            Some("release"),
            Some(&chosen),
            "none",
        )
        .unwrap();
        assert_eq!(
            ws,
            tmp.path()
                .join("data/worktrees")
                .join(project_dir_name(&root))
                .join("thr_multi")
        );
        assert!(!root.join(".fondation-worktrees").exists());
        for rel in ["api", "libs/shared"] {
            let wt = ws.join(rel);
            assert!(wt.join(".git").is_file(), "worktree {rel}");
            assert!(wt.join("README.md").exists());
            assert_eq!(head_branch(&wt), "fondation/thr_mult");
        }
        assert!(
            !ws.join("web").exists(),
            "dépôt non coché : pas de worktree"
        );
        // Chaque worktree part de la branche "release" de son dépôt.
        let o = Command::new("git")
            .arg("-C")
            .arg(ws.join("api"))
            .args(["merge-base", "--is-ancestor", "release", "HEAD"])
            .status()
            .unwrap();
        assert!(o.success());
    }

    #[test]
    fn base_branch_only_where_a_repository_has_it() {
        let tmp = tempfile::tempdir().unwrap();
        let a = tmp.path().join("a");
        let b = tmp.path().join("b");
        init_repo(&a, Some("develop"));
        init_repo(&b, None);
        assert_eq!(
            base_for(&a, Some("develop"), false).as_deref(),
            Some("develop")
        );
        assert_eq!(base_for(&b, Some("develop"), false), None);
        assert_eq!(base_for(&a, Some("  "), false), None);
        assert_eq!(base_for(&a, None, false), None);

        let root = tmp.path().join("p");
        init_repo(&root.join("a"), Some("develop"));
        init_repo(&root.join("b"), None);
        let git = GitService::default();
        let ws = create_thread_worktrees(
            &git,
            &tmp.path().join("data/worktrees"),
            &root,
            "thr_base",
            "fondation/thr_base",
            Some("develop"),
            None,
            "none",
        )
        .unwrap();
        assert_eq!(head_branch(&ws.join("a")), "fondation/thr_base");
        assert_eq!(head_branch(&ws.join("b")), "fondation/thr_base");
    }

    #[test]
    fn root_repository_with_nested_repository_gets_both_worktrees() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("mono");
        init_repo(&root, None);
        std::fs::write(root.join(".gitignore"), "tools/\n").unwrap();
        init_repo(&root.join("tools"), None);
        let git = GitService::default();
        let all: Vec<String> = discover(&root)
            .into_iter()
            .map(|r| r.repository_path)
            .collect();
        assert_eq!(all.len(), 2);
        let ws = create_thread_worktrees(
            &git,
            &tmp.path().join("data/worktrees"),
            &root,
            "thr_mono",
            "fondation/thr_mono",
            None,
            Some(&all),
            "none",
        )
        .unwrap();
        assert_eq!(head_branch(&ws), "fondation/thr_mono");
        assert_eq!(head_branch(&ws.join("tools")), "fondation/thr_mono");
        // Sans choix, seule la racine reçoit un worktree (comportement d'avant).
        let ws2 = create_thread_worktrees(
            &git,
            &tmp.path().join("data/worktrees"),
            &root,
            "thr_mono2",
            "fondation/thr_mon2",
            None,
            None,
            "none",
        )
        .unwrap();
        assert!(ws2.join(".git").is_file());
        assert!(!ws2.join("tools/.git").exists());
    }

    /// De bout en bout : choix enregistré par la route PUT, puis effet `EnsureWorktree` du daemon.
    #[tokio::test]
    async fn ensure_worktree_effect_uses_the_saved_repositories() {
        use axum::body::{Body, to_bytes};
        use axum::http::Request;
        use fondation_auth::{AssetStore, HostIdentity};
        use fondation_orchestrator::decide;
        use fondation_protocol::{OrchestrationCommand, OutboxEffect};
        use fondation_providers::ProviderRegistry;
        use fondation_store::FondationStore;
        use tower::ServiceExt;

        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("multi");
        init_repo(&root.join("api"), None);
        init_repo(&root.join("web"), None);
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
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(
            &st,
            OrchestrationCommand::CreateProject {
                project_id: "pm".into(),
                name: "multi".into(),
                root_path: root.display().to_string(),
            },
            100,
        )
        .unwrap();
        rt.store.commit_decision("k1", &d, 100).unwrap();

        let body =
            serde_json::json!({ "repositories": [root.join("web").display().to_string(), "/etc"] })
                .to_string();
        let resp = worktree_repositories_router()
            .with_state(Arc::clone(&rt))
            .oneshot(
                Request::put("/api/projects/pm/worktree-repositories")
                    .header("content-type", "application/json")
                    .body(Body::from(body))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let saved: WorktreeRepositoriesChoice =
            serde_json::from_slice(&to_bytes(resp.into_body(), usize::MAX).await.unwrap()).unwrap();
        assert_eq!(
            saved.repositories,
            Some(vec![root.join("web").display().to_string()]),
            "chemin hors projet écarté"
        );

        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(
            &st,
            OrchestrationCommand::CreateThread {
                thread_id: "thr_e2e00".into(),
                project_id: "pm".into(),
                title: "multi".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: fondation_protocol::RuntimeMode::Auto,
                interaction_mode: fondation_protocol::InteractionMode::Default,
                use_worktree: true,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
            100,
        )
        .unwrap();
        rt.store.commit_decision("k2", &d, 100).unwrap();
        assert_eq!(
            rt.worktree_repositories_for_thread("thr_e2e00")
                .map(|v| v.len()),
            Some(1)
        );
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

        let ws = rt
            .worktrees_root()
            .join(project_dir_name(&root))
            .join("thr_e2e00");
        assert!(!root.join(".fondation-worktrees").exists());
        assert_eq!(head_branch(&ws.join("web")), "fondation/thr_e2e0");
        assert!(!ws.join("api").exists());
        let st = rt.store.load_orchestrator_state().unwrap();
        let t = st.threads.get("thr_e2e00").unwrap();
        assert_eq!(
            t.worktree_path.as_deref(),
            Some(ws.display().to_string().as_str())
        );
    }

    #[test]
    fn project_dir_name_is_stable_readable_and_unique_per_path() {
        let a = project_dir_name(Path::new("/Users/me/Dev App/my repo"));
        assert!(a.starts_with("my-repo-"), "{a}");
        assert_eq!(a, project_dir_name(Path::new("/Users/me/Dev App/my repo")));
        assert_ne!(a, project_dir_name(Path::new("/other/my repo")));
        assert!(project_dir_name(Path::new("/")).starts_with("project-"));
        assert_eq!(
            legacy_thread_workspace(Path::new("/p"), "thr_1"),
            PathBuf::from("/p/.fondation-worktrees/thr_1")
        );
    }

    #[test]
    fn nothing_selected_is_an_error() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("p");
        init_repo(&root.join("a"), None);
        let git = GitService::default();
        assert!(
            create_thread_worktrees(
                &git,
                &tmp.path().join("data/worktrees"),
                &root,
                "t",
                "fondation/t",
                None,
                Some(&[]),
                "none"
            )
            .is_err()
        );
        assert!(
            !tmp.path()
                .join("data/worktrees")
                .join(project_dir_name(&root))
                .join("t")
                .exists()
        );
    }
}
