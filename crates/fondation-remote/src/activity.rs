//! Routes des écrans "activité" et onboarding :
//! `/pull-requests`, `/issues`, `/usage`, flux "Add project" (sources) et `/welcome` (agents).

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_git::forge::{
    ForgeLabel, GhAction, IssueFullDetail, IssueListExtras, PrDiffPage, PrFullDetail, PrListExtras,
    fetch_issue_detail, fetch_issue_list_extras, fetch_labels, fetch_pr_detail, fetch_pr_diff,
    fetch_pr_diff_page, fetch_pr_list_extras, fetch_viewer_login, run_gh,
};
use fondation_git::sources::{
    DiscoveredProject, GithubRepo, clone_repo, discover_projects, init_new_project,
    list_github_repos, view_github_repo,
};
use fondation_protocol::{
    CommandEnvelope, DiffFile, IssueSummary, OrchestrationCommand, ProviderInstanceConfig,
    PullRequestSummary,
};
use fondation_providers::default_acp_registry;
use fondation_usage::UsageReports;
use fondation_usage::scan::UsageReport;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};

type ApiError = (StatusCode, String);

#[derive(Clone)]
pub struct ActivityState {
    pub rt: Arc<FondationRuntime>,
    /// Dossier personnel lu pour "Find my projects" et l'usage des agents (surchargé en test).
    pub home: PathBuf,
}

/// Routeur des écrans activité, avec `$HOME` comme racine de découverte.
pub fn activity_router(rt: Arc<FondationRuntime>) -> Router {
    let home = fondation_platform::paths::home_dir_or("/");
    activity_router_with_home(rt, home)
}

pub fn activity_router_with_home(rt: Arc<FondationRuntime>, home: PathBuf) -> Router {
    Router::new()
        .route("/api/activity/pull-requests", get(api_all_prs))
        .route("/api/activity/issues", get(api_all_issues))
        .route(
            "/api/activity/projects/{pid}/prs/{number}",
            get(api_pr_detail),
        )
        .route(
            "/api/activity/projects/{pid}/prs/{number}/diff",
            get(api_pr_diff),
        )
        .route(
            "/api/activity/projects/{pid}/prs/{number}/diff-page",
            get(api_pr_diff_page),
        )
        .route(
            "/api/activity/projects/{pid}/prs/{number}/action",
            post(api_pr_action),
        )
        .route(
            "/api/activity/projects/{pid}/issues/{number}",
            get(api_issue_detail),
        )
        .route(
            "/api/activity/projects/{pid}/issues/{number}/action",
            post(api_issue_action),
        )
        .route("/api/activity/projects/{pid}/labels", get(api_labels))
        .route("/api/activity/projects/{pid}/assignees", get(api_assignees))
        .route(
            "/api/activity/projects/{pid}/issues/{number}/comments",
            get(api_issue_comments),
        )
        .route("/api/usage", get(api_usage))
        .route("/api/sources/discover", get(api_discover))
        .route("/api/sources/github-repos", get(api_github_repos))
        .route("/api/sources/github-repo", get(api_github_repo))
        .route("/api/sources/new-project", post(api_new_project))
        .route("/api/sources/clone", post(api_clone))
        .route("/api/sources/local", post(api_local))
        .route("/api/sources/import", post(api_import))
        .route("/api/sources/browse", get(api_browse))
        .route("/api/agents/catalog", get(api_agent_catalog))
        .route("/api/agents/{id}/install", post(api_agent_install))
        .route("/api/agents/{id}/enable", post(api_agent_enable))
        .with_state(ActivityState { rt, home })
}

fn internal<E: std::fmt::Display>(e: E) -> ApiError {
    (StatusCode::INTERNAL_SERVER_ERROR, e.to_string())
}

fn bad<E: std::fmt::Display>(e: E) -> ApiError {
    (StatusCode::BAD_REQUEST, e.to_string())
}

/// Erreur forge : un refus de précondition (tête de PR changée) devient 409, le reste 400.
pub(crate) fn forge_err(e: fondation_git::GitError) -> ApiError {
    match e {
        fondation_git::GitError::Conflict(m) => (StatusCode::CONFLICT, m),
        other => bad(other),
    }
}

// ── Pull requests & issues agrégés ──

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProjectRef {
    pub project_id: String,
    pub project_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AggregatedPr {
    #[serde(flatten)]
    pub project: ProjectRef,
    #[serde(flatten)]
    pub pr: PullRequestSummary,
    #[serde(flatten, default)]
    pub extras: PrListExtras,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AggregatedIssue {
    #[serde(flatten)]
    pub project: ProjectRef,
    #[serde(flatten)]
    pub issue: IssueSummary,
    #[serde(flatten, default)]
    pub extras: IssueListExtras,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SourceError {
    #[serde(flatten)]
    pub project: ProjectRef,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AggregatedList<T> {
    pub items: Vec<T>,
    pub errors: Vec<SourceError>,
    pub projects_scanned: usize,
    pub gh_available: bool,
    /// Login gh de l'utilisateur (filtres Involvement), si connu.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub viewer: Option<String>,
    /// Faux quand `gh` est là mais ne peut pas lire le tracker.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tracker_readable: Option<bool>,
}

#[derive(Deserialize)]
pub struct ActivityQuery {
    state: Option<String>,
    limit: Option<usize>,
    /// Voir `mobile_pr::ListQuery::fresh`.
    fresh: Option<bool>,
    /// Voir `mobile_pr::ListQuery::swr`.
    swr: Option<bool>,
}

fn gh_available() -> bool {
    find_binary("gh").is_some()
}

/// Un projet par dossier racine (plusieurs projets peuvent pointer sur le même dépôt).
fn unique_projects(rt: &FondationRuntime) -> Result<Vec<(ProjectRef, PathBuf)>, ApiError> {
    let st = rt.store.load_orchestrator_state().map_err(internal)?;
    let mut seen = HashSet::new();
    let mut out: Vec<(ProjectRef, PathBuf)> = st
        .projects
        .values()
        .filter(|p| Path::new(&p.root_path).join(".git").exists())
        .filter(|p| seen.insert(p.root_path.clone()))
        .map(|p| {
            (
                ProjectRef {
                    project_id: p.id.clone(),
                    project_name: p.name.clone(),
                },
                PathBuf::from(&p.root_path),
            )
        })
        .collect();
    out.sort_by(|a, b| a.0.project_name.cmp(&b.0.project_name));
    Ok(out)
}

async fn fan_out<T, F>(
    rt: &FondationRuntime,
    f: F,
) -> Result<(Vec<(ProjectRef, Vec<T>)>, Vec<SourceError>, usize), ApiError>
where
    T: Send + 'static,
    F: Fn(&Path) -> Result<Vec<T>, String> + Send + Sync + Clone + 'static,
{
    let projects = unique_projects(rt)?;
    let n = projects.len();
    let mut set = tokio::task::JoinSet::new();
    for (pref, root) in projects {
        let f = f.clone();
        set.spawn(async move {
            // Projet sans remote : rien à lister, et pas d'erreur.
            let res = tokio::time::timeout(
                crate::mobile_pr::PROJECT_TIMEOUT,
                tokio::task::spawn_blocking(move || {
                    if crate::forge_cache::has_git_remote(&root) {
                        f(&root)
                    } else {
                        Ok(Vec::new())
                    }
                }),
            )
            .await;
            let out = match res {
                Ok(Ok(r)) => r,
                Ok(Err(e)) => Err(e.to_string()),
                Err(_) => Err("timed out".to_string()),
            };
            (pref, out)
        });
    }
    let mut ok = Vec::new();
    let mut errors = Vec::new();
    while let Some(joined) = set.join_next().await {
        let (pref, out) = joined.map_err(internal)?;
        match out {
            Ok(items) => ok.push((pref, items)),
            Err(message) if crate::forge_cache::is_no_remote_error(&message) => {}
            Err(message) => errors.push(SourceError {
                project: pref,
                message,
            }),
        }
    }
    Ok((ok, errors, n))
}

/// Liste agrégée servie par le cache des listes forge (voir `forge_cache`) : rendue tout de
/// suite si connue, revalidée en fond, une seule lecture `gh` pour des appels concurrents.
async fn cached_aggregate<T, Fut>(
    rt: &FondationRuntime,
    kind: &str,
    q: &ActivityQuery,
    compute: impl FnOnce(String, usize) -> Fut + Send + 'static,
) -> Result<Json<Value>, ApiError>
where
    T: Serialize,
    Fut: std::future::Future<Output = Result<AggregatedList<T>, ApiError>> + Send + 'static,
{
    let state = q.state.clone().unwrap_or_else(|| "open".into());
    let limit = q.limit.unwrap_or(30).clamp(1, 1000);
    let projects = unique_projects(rt)?;
    let key = format!(
        "activity-{kind}|{state}|{limit}|{}",
        crate::mobile_pr::projects_fingerprint(
            projects
                .iter()
                .map(|(p, root)| (p.project_id.as_str(), root.as_path()))
        )
    );
    let cache = crate::forge_cache::lists_for(rt.store.data_dir());
    let (mut value, meta) = cache
        .get(
            &key,
            crate::mobile_pr::list_policy(q.fresh.unwrap_or(false), q.swr.unwrap_or(false)),
            move || async move {
                let list = compute(state, limit).await.map_err(|(_, m)| m)?;
                let keep = list.errors.is_empty() || !list.items.is_empty();
                serde_json::to_value(list)
                    .map(|v| (v, keep))
                    .map_err(|e| e.to_string())
            },
        )
        .await
        .map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
    if let Some(obj) = value.as_object_mut() {
        obj.insert(
            "cache".into(),
            serde_json::to_value(meta).unwrap_or_default(),
        );
    }
    Ok(Json(value))
}

fn no_gh<T: Serialize>() -> Json<Value> {
    Json(
        serde_json::to_value(AggregatedList::<T> {
            items: vec![],
            errors: vec![],
            projects_scanned: 0,
            gh_available: false,
            viewer: None,
            tracker_readable: None,
        })
        .unwrap_or_default(),
    )
}

async fn api_all_prs(
    State(s): State<ActivityState>,
    Query(q): Query<ActivityQuery>,
) -> Result<Json<Value>, ApiError> {
    if !gh_available() {
        return Ok(no_gh::<AggregatedPr>());
    }
    let rt = Arc::clone(&s.rt);
    cached_aggregate(&s.rt, "prs", &q, move |state, limit| async move {
        let git = Arc::clone(&rt.git);
        let gh = find_binary("gh");
        let viewer = {
            let rt = Arc::clone(&rt);
            tokio::spawn(async move { viewer_login(&rt).await })
        };
        let (ok, errors, n) = fan_out(&rt, move |root| {
            // Liste et extras (libellés, checks, revues) en même temps.
            let (prs, extras) = std::thread::scope(|sc| {
                let extras = sc.spawn(|| {
                    gh.as_deref()
                        .map(|g| fetch_pr_list_extras(g, root, &state, limit))
                        .unwrap_or_default()
                });
                let prs = git.list_pull_requests(root, &state, limit);
                (prs, extras.join().unwrap_or_default())
            });
            let prs = prs.map_err(|e| e.to_string())?;
            Ok(prs
                .into_iter()
                .map(|pr| {
                    let e = extras.get(&pr.number).cloned().unwrap_or_default();
                    (pr, e)
                })
                .collect())
        })
        .await?;
        let viewer = viewer.await.ok().flatten();
        let mut items: Vec<AggregatedPr> = ok
            .into_iter()
            .flat_map(|(p, prs)| {
                prs.into_iter().map(move |(pr, extras)| AggregatedPr {
                    project: p.clone(),
                    pr,
                    extras,
                })
            })
            .collect();
        items.sort_by(|a, b| b.pr.updated_at.cmp(&a.pr.updated_at));
        Ok(AggregatedList {
            items,
            errors,
            projects_scanned: n,
            gh_available: true,
            viewer,
            tracker_readable: None,
        })
    })
    .await
}

/// `gh auth status` coûte un aller-retour réseau : lu au plus toutes les 5 minutes.
async fn tracker_readable(rt: &FondationRuntime) -> bool {
    static LAST: parking_lot::Mutex<Option<(std::time::Instant, bool)>> =
        parking_lot::Mutex::new(None);
    if let Some((at, v)) = *LAST.lock()
        && at.elapsed() < Duration::from_secs(300)
    {
        return v;
    }
    let (Some(g), Ok(Some((_, root)))) = (
        find_binary("gh"),
        unique_projects(rt).map(|v| v.into_iter().next()),
    ) else {
        return true;
    };
    let readable =
        tokio::task::spawn_blocking(move || fondation_git::forge::gh_tracker_readable(&g, &root))
            .await
            .unwrap_or(true);
    *LAST.lock() = Some((std::time::Instant::now(), readable));
    readable
}

async fn api_all_issues(
    State(s): State<ActivityState>,
    Query(q): Query<ActivityQuery>,
) -> Result<Json<Value>, ApiError> {
    if !gh_available() {
        return Ok(no_gh::<AggregatedIssue>());
    }
    let rt = Arc::clone(&s.rt);
    cached_aggregate(&s.rt, "issues", &q, move |state, limit| async move {
        let readable = {
            let rt = Arc::clone(&rt);
            tokio::spawn(async move { tracker_readable(&rt).await })
        };
        let viewer = {
            let rt = Arc::clone(&rt);
            tokio::spawn(async move { viewer_login(&rt).await })
        };
        let git = Arc::clone(&rt.git);
        let gh = find_binary("gh");
        let (ok, errors, n) = fan_out(&rt, move |root| {
            // Liste et extras (assignés, mentions) en même temps.
            let (list, extras) = std::thread::scope(|sc| {
                let extras = sc.spawn(|| {
                    gh.as_deref()
                        .map(|g| fetch_issue_list_extras(g, root, &state, limit))
                        .unwrap_or_default()
                });
                let list = git.list_issues(root, &state, limit);
                (list, extras.join().unwrap_or_default())
            });
            let list = list.map_err(|e| e.to_string())?;
            Ok(list
                .into_iter()
                .map(|i| {
                    let e = extras.get(&i.number).cloned().unwrap_or_default();
                    (i, e)
                })
                .collect())
        })
        .await?;
        if !readable.await.unwrap_or(true) {
            return Ok(AggregatedList {
                items: vec![],
                errors: vec![],
                projects_scanned: 0,
                gh_available: true,
                viewer: None,
                tracker_readable: Some(false),
            });
        }
        let viewer = viewer.await.ok().flatten();
        let mut items: Vec<AggregatedIssue> = ok
            .into_iter()
            .flat_map(|(p, list)| {
                list.into_iter()
                    .map(move |(issue, extras)| AggregatedIssue {
                        project: p.clone(),
                        issue,
                        extras,
                    })
            })
            .collect();
        items.sort_by(|a, b| b.issue.updated_at.cmp(&a.issue.updated_at));
        // Labeled issues join the automation queues (automations_glue.rs).
        crate::automations_glue::on_issues_listed(&rt, &items);
        Ok(AggregatedList {
            items,
            errors,
            projects_scanned: n,
            gh_available: true,
            viewer,
            tracker_readable: None,
        })
    })
    .await
}

/// Login gh, lu une fois par démon (dans le premier projet), pour les filtres Involvement.
async fn viewer_login(rt: &FondationRuntime) -> Option<String> {
    static VIEWER: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    if let Some(v) = VIEWER.get() {
        return v.clone();
    }
    let gh = find_binary("gh")?;
    let root = unique_projects(rt).ok()?.into_iter().next()?.1;
    let v = tokio::task::spawn_blocking(move || fetch_viewer_login(&gh, &root))
        .await
        .ok()
        .flatten();
    let _ = VIEWER.set(v.clone());
    v
}

// ── Détail PR / issue et actions (via `gh`) ──

fn project_root(rt: &FondationRuntime, pid: &str) -> Result<PathBuf, ApiError> {
    let root = rt
        .resolve_project_root(pid)
        .ok_or_else(|| (StatusCode::NOT_FOUND, format!("unknown project: {pid}")))?;
    if !root.is_dir() {
        return Err((
            StatusCode::NOT_FOUND,
            format!("project folder missing: {}", root.display()),
        ));
    }
    Ok(root)
}

pub(crate) fn gh_program() -> Result<PathBuf, ApiError> {
    find_binary("gh").ok_or_else(|| {
        (
            StatusCode::FAILED_DEPENDENCY,
            "GitHub CLI (gh) not found on this machine".to_string(),
        )
    })
}

/// Lecture `gh` bornée à 60 s, hors du runtime async.
async fn gh_read<T, F>(f: F) -> Result<Json<T>, ApiError>
where
    T: Send + 'static,
    F: FnOnce() -> Result<T, fondation_git::GitError> + Send + 'static,
{
    tokio::time::timeout(Duration::from_secs(60), tokio::task::spawn_blocking(f))
        .await
        .map_err(|_| (StatusCode::GATEWAY_TIMEOUT, "gh timed out".to_string()))?
        .map_err(internal)?
        .map(Json)
        .map_err(bad)
}

async fn api_pr_detail(
    State(s): State<ActivityState>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
) -> Result<Json<PrFullDetail>, ApiError> {
    let root = project_root(&s.rt, &pid)?;
    let gh = gh_program()?;
    gh_read(move || fetch_pr_detail(&gh, &root, number)).await
}

async fn api_pr_diff(
    State(s): State<ActivityState>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
) -> Result<Json<Vec<DiffFile>>, ApiError> {
    let root = project_root(&s.rt, &pid)?;
    let gh = gh_program()?;
    gh_read(move || fetch_pr_diff(&gh, &root, number)).await
}

#[derive(Deserialize)]
pub struct DiffPageQuery {
    /// Absent : diff complet s'il tient, sinon page 1. Présent : cette page de fichiers.
    page: Option<u32>,
}

/// « Load more files » / « Retry loading files » : fichiers modifiés par pages de 30.
async fn api_pr_diff_page(
    State(s): State<ActivityState>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
    Query(q): Query<DiffPageQuery>,
) -> Result<Json<PrDiffPage>, ApiError> {
    let root = project_root(&s.rt, &pid)?;
    let gh = gh_program()?;
    gh_read(move || fetch_pr_diff_page(&gh, &root, number, q.page)).await
}

async fn api_issue_detail(
    State(s): State<ActivityState>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
) -> Result<Json<IssueFullDetail>, ApiError> {
    let root = project_root(&s.rt, &pid)?;
    let gh = gh_program()?;
    gh_read(move || fetch_issue_detail(&gh, &root, number)).await
}

async fn api_labels(
    State(s): State<ActivityState>,
    AxumPath(pid): AxumPath<String>,
) -> Result<Json<Vec<ForgeLabel>>, ApiError> {
    let root = project_root(&s.rt, &pid)?;
    let gh = gh_program()?;
    gh_read(move || fetch_labels(&gh, &root)).await
}

async fn api_assignees(
    State(s): State<ActivityState>,
    AxumPath(pid): AxumPath<String>,
) -> Result<Json<Vec<fondation_git::forge::ForgePerson>>, ApiError> {
    let root = project_root(&s.rt, &pid)?;
    let gh = gh_program()?;
    gh_read(move || fondation_git::forge::fetch_assignable_users(&gh, &root)).await
}

#[derive(Deserialize)]
struct CommentsQuery {
    /// Commentaires déjà affichés (les plus récents).
    before: Option<usize>,
    limit: Option<usize>,
}

async fn api_issue_comments(
    State(s): State<ActivityState>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
    Query(q): Query<CommentsQuery>,
) -> Result<Json<fondation_git::forge::IssueCommentsPage>, ApiError> {
    let root = project_root(&s.rt, &pid)?;
    let gh = gh_program()?;
    let before = q.before.unwrap_or(0);
    let limit = q
        .limit
        .unwrap_or(fondation_git::forge::ISSUE_COMMENT_PAGE)
        .clamp(1, 100);
    gh_read(move || fondation_git::forge::fetch_issue_comments(&gh, &root, number, before, limit))
        .await
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActionOutcome {
    pub ok: bool,
    pub dry_run: bool,
    /// Commande lancée (ou qui le serait en `dry_run`), programme compris.
    pub command: Vec<String>,
    pub output: String,
}

/// Corps : `{ "action": "pr_merge", "method": "squash", "confirm": true }` (le numéro vient de l'URL).
/// Toute écriture exige `confirm: true` (confirmée dans l'UI) ; `dry_run: true` renvoie la
/// commande sans rien lancer.
async fn run_action(
    s: ActivityState,
    pid: String,
    number: u64,
    mut body: Value,
    pull_request: bool,
) -> Result<Json<ActionOutcome>, ApiError> {
    let obj = body
        .as_object_mut()
        .ok_or_else(|| bad("expected a JSON object"))?;
    let confirm = obj
        .remove("confirm")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let dry_run = obj
        .remove("dry_run")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    obj.insert("number".into(), json!(number));
    let action: GhAction = serde_json::from_value(body).map_err(bad)?;
    if action.is_pull_request() != pull_request {
        return Err(bad(format!(
            "action does not apply to {}",
            if pull_request {
                "a pull request"
            } else {
                "an issue"
            }
        )));
    }
    let args = action.args().map_err(forge_err)?;
    let root = project_root(&s.rt, &pid)?;
    let mut command = vec!["gh".to_string()];
    command.extend(args.iter().cloned());
    if dry_run {
        return Ok(Json(ActionOutcome {
            ok: true,
            dry_run: true,
            command,
            output: String::new(),
        }));
    }
    if !confirm {
        return Err((
            StatusCode::PRECONDITION_REQUIRED,
            "this action requires explicit confirmation (confirm: true)".into(),
        ));
    }
    let gh = gh_program()?;
    // Auto-settle: a merged (switch) or closed (always) pull request settles its threads.
    let terminal = match &action {
        GhAction::PrMerge { .. } => Some(true),
        GhAction::PrClose { .. } => Some(false),
        _ => None,
    };
    let settle_root = root.clone();
    // Fusion : la tête affichée doit être encore la tête actuelle, sinon 409 sans `gh pr merge`.
    let output = tokio::time::timeout(
        Duration::from_secs(180),
        tokio::task::spawn_blocking(move || match &action {
            GhAction::PrMerge {
                expected_head_sha, ..
            } => {
                fondation_git::forge::check_merge_head(
                    &gh,
                    &root,
                    number,
                    expected_head_sha.as_deref(),
                )?;
                run_gh(&gh, &root, &args)
            }
            // Update branch : mutation GraphQL avec expectedHeadOid, après la même vérification.
            GhAction::PrUpdateBranch {
                rebase,
                expected_head_sha,
                ..
            } => fondation_git::forge::guarded_update_branch(
                &gh,
                &root,
                number,
                *rebase,
                expected_head_sha.as_deref(),
            ),
            _ => run_gh(&gh, &root, &args),
        }),
    )
    .await
    .map_err(|_| (StatusCode::GATEWAY_TIMEOUT, "gh timed out".to_string()))?
    .map_err(internal)?
    .map_err(forge_err)?;
    if let Some(merged) = terminal {
        crate::auto_settle::note_pull_request_terminal(&s.rt, &settle_root, number, merged, None);
    }
    Ok(Json(ActionOutcome {
        ok: true,
        dry_run: false,
        command,
        output: output.trim().to_string(),
    }))
}

async fn api_pr_action(
    State(s): State<ActivityState>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
    Json(body): Json<Value>,
) -> Result<Json<ActionOutcome>, ApiError> {
    let rt = Arc::clone(&s.rt);
    let out = run_action(s, pid, number, body, true).await;
    // Écriture faite (ou tentée) : les listes en cache ne sont plus sûres.
    crate::mobile_pr::invalidate_lists(&rt);
    out
}

async fn api_issue_action(
    State(s): State<ActivityState>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
    Json(body): Json<Value>,
) -> Result<Json<ActionOutcome>, ApiError> {
    let rt = Arc::clone(&s.rt);
    let out = run_action(s, pid, number, body, false).await;
    // Écriture faite (ou tentée) : les listes en cache ne sont plus sûres.
    crate::mobile_pr::invalidate_lists(&rt);
    out
}

// ── Usage ──

#[derive(Deserialize)]
pub struct UsageQuery {
    days: Option<i64>,
    /// Inclut les journaux Claude Code (tokens, coût estimé).
    agents: Option<bool>,
    /// Sans rapport en cache, répond tout de suite `pending` avec l'avancement du balayage.
    progress: Option<bool>,
    /// Fuseau du client en minutes à l'est d'UTC (-480 en Californie l'hiver) : jours locaux.
    tz: Option<i32>,
}

async fn api_usage(
    State(s): State<ActivityState>,
    Query(q): Query<UsageQuery>,
) -> Result<Json<UsageReport>, ApiError> {
    let days = q.days.unwrap_or(30).clamp(1, 365);
    let tz = crate::usage_summary::clamp_tz(q.tz);
    let store = Arc::clone(&s.rt.store);
    if q.agents.unwrap_or(false) {
        // Journaux d'agents : cache de rapports (réponse immédiate, mise à jour en arrière-plan).
        let rep = crate::usage_summary::agent_usage(
            store,
            s.home.clone(),
            days,
            tz,
            q.progress.unwrap_or(false),
        )
        .await
        .map_err(internal)?;
        return Ok(Json(rep));
    }
    let since_ms = crate::usage_summary::since_ms_for(days, tz);
    let report = tokio::task::spawn_blocking(move || {
        let mut rep = store
            .usage_report_tz(since_ms, tz)
            .map_err(|e| e.to_string())?;
        // Ledger tokens priced with the custom model prices ("Model prices"), like the agents.
        let prices = crate::usage_prices::load_prices(&store);
        fondation_usage::scan::apply_ledger_tokens(
            &mut rep,
            &std::collections::HashSet::new(),
            &prices,
        );
        Ok::<_, String>(rep)
    })
    .await
    .map_err(internal)?
    .map_err(internal)?;
    Ok(Json(report))
}

// ── Sources : Add project ──

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveredEntry {
    #[serde(flatten)]
    pub project: DiscoveredProject,
    pub already_added: bool,
}

#[derive(Deserialize)]
pub struct LimitQuery {
    limit: Option<usize>,
}

fn existing_roots(rt: &FondationRuntime) -> Result<Vec<(String, String)>, ApiError> {
    let st = rt.store.load_orchestrator_state().map_err(internal)?;
    Ok(st
        .projects
        .values()
        .map(|p| (p.id.clone(), p.root_path.clone()))
        .collect())
}

async fn api_discover(
    State(s): State<ActivityState>,
    Query(q): Query<LimitQuery>,
) -> Result<Json<Vec<DiscoveredEntry>>, ApiError> {
    let limit = q.limit.unwrap_or(50).clamp(1, 500);
    let home = s.home.clone();
    let found = tokio::task::spawn_blocking(move || discover_projects(&home, limit))
        .await
        .map_err(internal)?;
    let roots: HashSet<String> = existing_roots(&s.rt)?
        .into_iter()
        .map(|(_, r)| normalize_root(&r))
        .collect();
    Ok(Json(
        found
            .into_iter()
            .map(|p| DiscoveredEntry {
                already_added: roots.contains(&normalize_root(&p.path)),
                project: p,
            })
            .collect(),
    ))
}

async fn api_github_repos(Query(q): Query<LimitQuery>) -> Result<Json<Vec<GithubRepo>>, ApiError> {
    if !gh_available() {
        return Err((StatusCode::SERVICE_UNAVAILABLE, "gh CLI not found".into()));
    }
    let limit = q.limit.unwrap_or(50).clamp(1, 200);
    tokio::task::spawn_blocking(move || list_github_repos(limit))
        .await
        .map_err(internal)?
        .map(Json)
        .map_err(bad)
}

#[derive(Deserialize)]
pub struct RepoQuery {
    repo: String,
}

/// "Lookup repository" (source GitHub) : `gh repo view owner/repo`.
async fn api_github_repo(Query(q): Query<RepoQuery>) -> Result<Json<GithubRepo>, ApiError> {
    if !gh_available() {
        return Err((StatusCode::SERVICE_UNAVAILABLE, "gh CLI not found".into()));
    }
    tokio::task::spawn_blocking(move || view_github_repo(&q.repo))
        .await
        .map_err(internal)?
        .map(Json)
        .map_err(bad)
}

fn normalize_root(p: &str) -> String {
    std::fs::canonicalize(p)
        .map(|c| c.to_string_lossy().to_string())
        .unwrap_or_else(|_| p.trim_end_matches('/').to_string())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AddedProject {
    pub project_id: String,
    pub root_path: String,
    pub name: String,
    pub already_existed: bool,
}

/// Enregistre `root` comme projet (ou renvoie le projet existant sur le même dossier).
pub(crate) fn register_project(
    rt: &Arc<FondationRuntime>,
    root: &Path,
    name: Option<&str>,
) -> Result<AddedProject, ApiError> {
    let root_s = normalize_root(&root.to_string_lossy());
    let name = name
        .map(str::trim)
        .filter(|n| !n.is_empty())
        .map(String::from)
        .unwrap_or_else(|| {
            Path::new(&root_s)
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_else(|| root_s.clone())
        });
    for (pid, r) in existing_roots(rt)? {
        if normalize_root(&r) == root_s {
            return Ok(AddedProject {
                project_id: pid,
                root_path: root_s,
                name,
                already_existed: true,
            });
        }
    }
    let pid = format!("prj_{}", uuid::Uuid::now_v7().simple());
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("cp_{pid}"),
        command: OrchestrationCommand::CreateProject {
            project_id: pid.clone(),
            name: name.clone(),
            root_path: root_s.clone(),
        },
    })
    .map_err(bad)?;
    Ok(AddedProject {
        project_id: pid,
        root_path: root_s,
        name,
        already_existed: false,
    })
}

#[derive(Deserialize)]
pub struct NewProjectReq {
    parent: String,
    name: String,
}

async fn api_new_project(
    State(s): State<ActivityState>,
    Json(req): Json<NewProjectReq>,
) -> Result<Json<AddedProject>, ApiError> {
    let parent = PathBuf::from(&req.parent);
    let name = req.name.clone();
    let root = tokio::task::spawn_blocking(move || init_new_project(&parent, &name))
        .await
        .map_err(internal)?
        .map_err(bad)?;
    register_project(&s.rt, &root, Some(req.name.trim())).map(Json)
}

#[derive(Deserialize)]
pub struct CloneReq {
    url: String,
    parent: String,
    name: Option<String>,
}

async fn api_clone(
    State(s): State<ActivityState>,
    Json(req): Json<CloneReq>,
) -> Result<Json<AddedProject>, ApiError> {
    let parent = PathBuf::from(&req.parent);
    let url = req.url.clone();
    let name = req.name.clone();
    let root = tokio::time::timeout(
        Duration::from_secs(600),
        tokio::task::spawn_blocking(move || clone_repo(&url, &parent, name.as_deref())),
    )
    .await
    .map_err(|_| (StatusCode::GATEWAY_TIMEOUT, "clone timed out".to_string()))?
    .map_err(internal)?
    .map_err(bad)?;
    register_project(&s.rt, &root, None).map(Json)
}

#[derive(Deserialize)]
pub struct LocalReq {
    path: String,
    name: Option<String>,
}

async fn api_local(
    State(s): State<ActivityState>,
    Json(req): Json<LocalReq>,
) -> Result<Json<AddedProject>, ApiError> {
    let p = PathBuf::from(&req.path);
    if !p.is_absolute() || !p.is_dir() {
        return Err(bad(format!("not a folder: {}", req.path)));
    }
    register_project(&s.rt, &p, req.name.as_deref()).map(Json)
}

/// Requête du navigateur de dossiers de "Add project".
#[derive(Deserialize)]
pub struct BrowseQuery {
    path: Option<String>,
}

#[derive(Serialize)]
pub struct BrowseEntry {
    pub name: String,
    pub path: String,
}

#[derive(Serialize)]
pub struct BrowseListing {
    pub path: String,
    pub parent: Option<String>,
    pub home: String,
    pub exists: bool,
    pub entries: Vec<BrowseEntry>,
    /// Plus de `BROWSE_MAX_ENTRIES` sous-dossiers : la liste est coupée.
    #[serde(default)]
    pub truncated: bool,
}

/// Plafond de la liste renvoyée par le navigateur de dossiers.
pub const BROWSE_MAX_ENTRIES: usize = 500;

/// Liste les sous-dossiers visibles d'un dossier de l'hôte (`~` et chemin vide = dossier personnel).
pub fn browse_dir(home: &std::path::Path, raw: Option<&str>) -> BrowseListing {
    let raw = raw.unwrap_or("").trim();
    let path = if raw.is_empty() || raw == "~" {
        home.to_path_buf()
    } else if let Some(rest) = fondation_platform::paths::strip_home_prefix(raw) {
        home.join(rest)
    } else {
        PathBuf::from(raw)
    };
    // Chemins relatifs refusés ; `..` et liens résolus avant de lister (jamais le contenu des fichiers).
    if !path.is_absolute() {
        let home_s = home.to_string_lossy().to_string();
        return BrowseListing {
            path: raw.to_string(),
            parent: None,
            home: home_s,
            exists: false,
            entries: Vec::new(),
            truncated: false,
        };
    }
    let path = path.canonicalize().unwrap_or(path);
    let mut entries: Vec<BrowseEntry> = std::fs::read_dir(&path)
        .map(|rd| {
            rd.filter_map(|e| e.ok())
                .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
                .filter_map(|e| {
                    let name = e.file_name().to_string_lossy().to_string();
                    if name.starts_with('.') {
                        return None;
                    }
                    Some(BrowseEntry {
                        path: e.path().to_string_lossy().to_string(),
                        name,
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    entries.sort_by_key(|e| e.name.to_lowercase());
    let truncated = entries.len() > BROWSE_MAX_ENTRIES;
    entries.truncate(BROWSE_MAX_ENTRIES);
    BrowseListing {
        truncated,
        exists: path.is_dir(),
        parent: path.parent().map(|p| p.to_string_lossy().to_string()),
        path: path.to_string_lossy().to_string(),
        home: home.to_string_lossy().to_string(),
        entries,
    }
}

async fn api_browse(
    State(s): State<ActivityState>,
    Query(q): Query<BrowseQuery>,
) -> Json<BrowseListing> {
    let home = s.home.clone();
    let listing = tokio::task::spawn_blocking(move || browse_dir(&home, q.path.as_deref()))
        .await
        .unwrap_or(BrowseListing {
            path: String::new(),
            parent: None,
            home: String::new(),
            exists: false,
            entries: Vec::new(),
            truncated: false,
        });
    Json(listing)
}

#[cfg(test)]
mod browse_tests {
    use super::browse_dir;

    #[test]
    fn lists_visible_subfolders_sorted() {
        let dir = std::env::temp_dir().join(format!("fondation-browse-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("Zeta")).unwrap();
        std::fs::create_dir_all(dir.join("alpha")).unwrap();
        std::fs::create_dir_all(dir.join(".hidden")).unwrap();
        std::fs::write(dir.join("file.txt"), "x").unwrap();
        let l = browse_dir(&dir, Some("~"));
        let names: Vec<_> = l.entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, vec!["alpha", "Zeta"]);
        assert!(l.exists);
        let missing = browse_dir(&dir, Some("~/nope"));
        assert!(!missing.exists && missing.entries.is_empty());
        let relative = browse_dir(&dir, Some("alpha"));
        assert!(
            !relative.exists && relative.entries.is_empty(),
            "relative paths are refused"
        );
        let up = browse_dir(&dir, Some(&format!("{}/alpha/..", dir.display())));
        assert_eq!(up.entries.len(), 2, "dot-dot is resolved");
        assert!(!up.path.ends_with(".."));
        for i in 0..(super::BROWSE_MAX_ENTRIES + 3) {
            std::fs::create_dir_all(dir.join("many").join(format!("d{i:04}"))).unwrap();
        }
        let many = browse_dir(&dir, Some("~/many"));
        assert!(many.truncated && many.entries.len() == super::BROWSE_MAX_ENTRIES);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[derive(Deserialize)]
pub struct ImportReq {
    paths: Vec<String>,
}

async fn api_import(
    State(s): State<ActivityState>,
    Json(req): Json<ImportReq>,
) -> Result<Json<Value>, ApiError> {
    let mut imported = Vec::new();
    let mut skipped = Vec::new();
    for path in req.paths {
        let p = PathBuf::from(&path);
        if !p.is_absolute() || !p.is_dir() {
            skipped.push(json!({ "path": path, "reason": "not a folder" }));
            continue;
        }
        match register_project(&s.rt, &p, None) {
            Ok(a) => imported.push(a),
            Err((_, reason)) => skipped.push(json!({ "path": path, "reason": reason })),
        }
    }
    Ok(Json(json!({ "imported": imported, "skipped": skipped })))
}

// ── Agents (onboarding /welcome) ──

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentEntry {
    pub id: String,
    pub label: String,
    /// "core" (liste principale) ou "more" ("Add more agents")
    pub tier: String,
    pub binary: String,
    pub installed: bool,
    pub binary_path: Option<String>,
    /// Commande d'installation affichée dans "Show command" (None : installation manuelle).
    pub install_command: Option<Vec<String>>,
    pub docs_url: Option<String>,
    /// Instance ACP à activer via "Turn on" (registre ACP), si l'agent parle ACP.
    pub acp_instance_id: Option<String>,
}

struct AgentDef {
    id: &'static str,
    label: &'static str,
    tier: &'static str,
    binary: &'static str,
    install: Option<&'static [&'static str]>,
    docs: Option<&'static str>,
    acp: Option<&'static str>,
}

const AGENTS: &[AgentDef] = &[
    AgentDef {
        id: "claude",
        label: "Claude",
        tier: "core",
        binary: "claude",
        install: Some(&["npm", "install", "-g", "@anthropic-ai/claude-code"]),
        docs: Some("https://docs.anthropic.com/en/docs/claude-code"),
        acp: None,
    },
    AgentDef {
        id: "codex",
        label: "Codex",
        tier: "core",
        binary: "codex",
        install: Some(&["npm", "install", "-g", "@openai/codex"]),
        docs: Some("https://github.com/openai/codex"),
        acp: None,
    },
    AgentDef {
        id: "antigravity",
        label: "Antigravity",
        tier: "core",
        binary: "antigravity|agy",
        install: None,
        docs: Some("https://antigravity.google"),
        acp: None,
    },
    AgentDef {
        id: "fx",
        label: "fx",
        tier: "more",
        binary: "fx",
        install: None,
        docs: None,
        acp: None,
    },
    AgentDef {
        id: "grok-build",
        label: "Grok Build",
        tier: "more",
        binary: "grok",
        install: None,
        docs: None,
        acp: None,
    },
    AgentDef {
        id: "kiro",
        label: "Kiro",
        tier: "more",
        binary: "kiro-cli",
        install: None,
        docs: Some("https://kiro.dev"),
        acp: Some("kiro-acp"),
    },
    AgentDef {
        id: "muse-code",
        label: "Muse Code",
        tier: "more",
        binary: "muse",
        install: None,
        docs: None,
        acp: None,
    },
    AgentDef {
        id: "opencode",
        label: "OpenCode",
        tier: "more",
        binary: "opencode",
        install: Some(&["npm", "install", "-g", "opencode-ai"]),
        docs: Some("https://opencode.ai"),
        acp: Some("opencode-acp"),
    },
    AgentDef {
        id: "pi",
        label: "Pi",
        tier: "more",
        binary: "pi",
        install: None,
        docs: None,
        acp: None,
    },
    AgentDef {
        id: "gemini",
        label: "Gemini CLI",
        tier: "more",
        binary: "gemini",
        install: Some(&["npm", "install", "-g", "@google/gemini-cli"]),
        docs: Some("https://github.com/google-gemini/gemini-cli"),
        acp: Some("gemini-acp"),
    },
];

/// Cherche un exécutable dans PATH puis dans les dossiers usuels (le daemon lancé par l'app
/// n'hérite pas toujours du PATH du shell).
pub fn find_binary(name: &str) -> Option<PathBuf> {
    if cfg!(windows) {
        return fondation_providers::resolve_binary(name); // `gh.exe`, then `gh.cmd`
    }
    let mut dirs: Vec<PathBuf> = std::env::var_os("PATH")
        .map(|p| std::env::split_paths(&p).collect())
        .unwrap_or_default();
    if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
        for d in [
            ".local/bin",
            ".npm-global/bin",
            ".bun/bin",
            ".cargo/bin",
            ".claude/local",
        ] {
            dirs.push(home.join(d));
        }
    }
    for d in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
        dirs.push(PathBuf::from(d));
    }
    dirs.into_iter().map(|d| d.join(name)).find(|p| p.is_file())
}

/// `binary` peut lister des alias séparés par `|` (ex. "antigravity|agy").
fn find_any(binaries: &str) -> Option<PathBuf> {
    binaries.split('|').find_map(find_binary)
}

fn catalog() -> Vec<AgentEntry> {
    AGENTS
        .iter()
        .map(|a| {
            let path = find_any(a.binary);
            AgentEntry {
                id: a.id.into(),
                label: a.label.into(),
                tier: a.tier.into(),
                binary: a.binary.split('|').next().unwrap_or(a.binary).into(),
                installed: path.is_some(),
                binary_path: path.map(|p| p.to_string_lossy().to_string()),
                install_command: a.install.map(|c| c.iter().map(|s| s.to_string()).collect()),
                docs_url: a.docs.map(String::from),
                acp_instance_id: a.acp.map(String::from),
            }
        })
        .collect()
}

async fn api_agent_catalog() -> Result<Json<Vec<AgentEntry>>, ApiError> {
    tokio::task::spawn_blocking(catalog)
        .await
        .map(Json)
        .map_err(internal)
}

#[derive(Deserialize, Default)]
pub struct InstallReq {
    /// Doit valoir `true` : l'utilisateur a confirmé l'installation dans l'UI.
    #[serde(default)]
    confirm: bool,
}

async fn api_agent_install(
    AxumPath(id): AxumPath<String>,
    Json(req): Json<InstallReq>,
) -> Result<Json<Value>, ApiError> {
    let def = AGENTS
        .iter()
        .find(|a| a.id == id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, format!("unknown agent: {id}")))?;
    let cmd = def.install.ok_or_else(|| {
        (
            StatusCode::UNPROCESSABLE_ENTITY,
            format!("{} has no automatic install; see its docs", def.label),
        )
    })?;
    if !req.confirm {
        return Err((
            StatusCode::PRECONDITION_REQUIRED,
            "install requires explicit confirmation (confirm: true)".into(),
        ));
    }
    let program = find_binary(cmd[0]).ok_or_else(|| {
        (
            StatusCode::FAILED_DEPENDENCY,
            format!("{} not found on this machine", cmd[0]),
        )
    })?;
    let args: Vec<String> = cmd[1..].iter().map(|s| s.to_string()).collect();
    let out = tokio::time::timeout(
        Duration::from_secs(900),
        tokio::task::spawn_blocking(move || {
            let mut c = Command::new(&program);
            c.args(&args);
            // npm a besoin de node dans PATH : on ajoute le dossier du binaire.
            if let Some(dir) = program.parent() {
                let path = std::env::var("PATH").unwrap_or_default();
                c.env("PATH", format!("{}:{path}", dir.display()));
            }
            c.output()
        }),
    )
    .await
    .map_err(|_| (StatusCode::GATEWAY_TIMEOUT, "install timed out".to_string()))?
    .map_err(internal)?
    .map_err(internal)?;
    let tail = |b: &[u8]| {
        let s = String::from_utf8_lossy(b);
        let lines: Vec<&str> = s.lines().collect();
        lines[lines.len().saturating_sub(40)..].join("\n")
    };
    Ok(Json(json!({
        "ok": out.status.success(),
        "command": cmd.join(" "),
        "stdout": tail(&out.stdout),
        "stderr": tail(&out.stderr),
        "installed": find_any(def.binary).is_some(),
    })))
}

/// "Turn on" : active l'instance ACP de l'agent depuis le registre.
async fn api_agent_enable(
    State(s): State<ActivityState>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, ApiError> {
    let def = AGENTS
        .iter()
        .find(|a| a.id == id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, format!("unknown agent: {id}")))?;
    let acp = def.acp.ok_or_else(|| {
        (
            StatusCode::UNPROCESSABLE_ENTITY,
            format!("{} has no ACP integration", def.label),
        )
    })?;
    let mut cfg: ProviderInstanceConfig = default_acp_registry()
        .into_iter()
        .find(|c| c.instance_id == acp)
        .ok_or_else(|| {
            (
                StatusCode::NOT_FOUND,
                format!("{acp} missing from ACP registry"),
            )
        })?;
    cfg.enabled = true;
    s.rt.store
        .upsert_provider_config(&cfg, now_ms())
        .map_err(internal)?;
    s.rt.providers.register_from_config(&cfg);
    Ok(Json(json!({ "enabled": cfg.instance_id })))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{Body, to_bytes};
    use axum::http::Request;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use tower::ServiceExt;

    struct Harness {
        _dir: tempfile::TempDir,
        home: tempfile::TempDir,
        rt: Arc<FondationRuntime>,
    }

    fn harness() -> Harness {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let reg = Arc::new(ProviderRegistry::default());
        let rt = FondationRuntime::new(id, store, assets, reg, 0);
        Harness {
            _dir: dir,
            // Next to the test binary: discovery skips `/tmp` (Linux's temp folder) as scratch.
            home: tempfile::tempdir_in(std::env::current_exe().unwrap().parent().unwrap()).unwrap(),
            rt,
        }
    }

    impl Harness {
        fn app(&self) -> Router {
            activity_router_with_home(Arc::clone(&self.rt), self.home.path().to_path_buf())
        }
    }

    async fn call(
        app: Router,
        method: &str,
        uri: &str,
        body: Option<Value>,
    ) -> (StatusCode, Value) {
        let mut req = Request::builder().method(method).uri(uri);
        let body = match body {
            Some(b) => {
                req = req.header("content-type", "application/json");
                Body::from(b.to_string())
            }
            None => Body::empty(),
        };
        let resp = app.oneshot(req.body(body).unwrap()).await.unwrap();
        let status = resp.status();
        let bytes = to_bytes(resp.into_body(), 4 << 20).await.unwrap();
        let v = serde_json::from_slice(&bytes)
            .unwrap_or(Value::String(String::from_utf8_lossy(&bytes).to_string()));
        (status, v)
    }

    #[tokio::test]
    async fn new_project_local_import_and_dedupe() {
        let h = harness();
        let ws = tempfile::tempdir().unwrap();
        let parent = ws.path().to_string_lossy().to_string();

        let (st, v) = call(
            h.app(),
            "POST",
            "/api/sources/new-project",
            Some(json!({ "parent": parent, "name": "alpha" })),
        )
        .await;
        assert_eq!(st, StatusCode::OK, "{v}");
        assert!(v["project_id"].as_str().unwrap().starts_with("prj_"));
        assert_eq!(v["already_existed"], false);
        assert!(ws.path().join("alpha/.git").exists());

        // Même dossier via "Local folder" : pas de doublon.
        let (st, v2) = call(
            h.app(),
            "POST",
            "/api/sources/local",
            Some(json!({ "path": ws.path().join("alpha").to_string_lossy() })),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v2["already_existed"], true);
        assert_eq!(v2["project_id"], v["project_id"]);

        // Nom invalide refusé.
        let (st, _) = call(
            h.app(),
            "POST",
            "/api/sources/new-project",
            Some(json!({ "parent": parent, "name": "../x" })),
        )
        .await;
        assert_eq!(st, StatusCode::BAD_REQUEST);

        // Import : un dossier valide, un absent.
        std::fs::create_dir_all(ws.path().join("beta")).unwrap();
        let (st, v) = call(
            h.app(),
            "POST",
            "/api/sources/import",
            Some(json!({ "paths": [ws.path().join("beta").to_string_lossy(), "/nope/nope"] })),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["imported"].as_array().unwrap().len(), 1);
        assert_eq!(v["skipped"].as_array().unwrap().len(), 1);
        let st_state = h.rt.store.load_orchestrator_state().unwrap();
        assert_eq!(st_state.projects.len(), 2);
    }

    #[tokio::test]
    async fn clone_local_repo_registers_project() {
        let h = harness();
        let ws = tempfile::tempdir().unwrap();
        let src = init_new_project(ws.path(), "origin").unwrap();
        std::fs::write(src.join("a.txt"), "a").unwrap();
        for args in [
            vec!["add", "."],
            vec![
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@t",
                "commit",
                "-qm",
                "c",
            ],
        ] {
            assert!(
                Command::new("git")
                    .arg("-C")
                    .arg(&src)
                    .args(&args)
                    .status()
                    .unwrap()
                    .success()
            );
        }
        let dest = ws.path().join("dest");
        std::fs::create_dir_all(&dest).unwrap();
        let (st, v) = call(
            h.app(),
            "POST",
            "/api/sources/clone",
            Some(json!({ "url": src.to_string_lossy(), "parent": dest.to_string_lossy() })),
        )
        .await;
        assert_eq!(st, StatusCode::OK, "{v}");
        assert_eq!(v["name"], "origin");
        assert!(dest.join("origin/a.txt").exists());

        let (st, _) = call(
            h.app(),
            "POST",
            "/api/sources/clone",
            Some(json!({ "url": "--upload-pack=x", "parent": dest.to_string_lossy() })),
        )
        .await;
        assert_eq!(st, StatusCode::BAD_REQUEST);
    }

    #[tokio::test]
    async fn discover_flags_already_added_projects() {
        let h = harness();
        let proj = h.home.path().join("code/app");
        std::fs::create_dir_all(proj.join(".git")).unwrap();
        let cdir = h.home.path().join(".claude/projects/-code-app");
        std::fs::create_dir_all(&cdir).unwrap();
        std::fs::write(
            cdir.join("s.jsonl"),
            format!("{}\n", json!({ "cwd": proj })),
        )
        .unwrap();
        let (_, v) = call(h.app(), "GET", "/api/sources/discover", None).await;
        assert_eq!(v.as_array().unwrap().len(), 1);
        assert_eq!(v[0]["already_added"], false);
        let _ = call(
            h.app(),
            "POST",
            "/api/sources/import",
            Some(json!({ "paths": [proj.to_string_lossy()] })),
        )
        .await;
        let (_, v) = call(h.app(), "GET", "/api/sources/discover", None).await;
        assert_eq!(v[0]["already_added"], true);
        assert_eq!(v[0]["name"], "app");
    }

    #[tokio::test]
    async fn usage_report_with_agent_logs() {
        let h = harness();
        let pdir = h.home.path().join(".claude/projects/-p");
        std::fs::create_dir_all(&pdir).unwrap();
        let ts = format!("{}T12:00:00Z", fondation_usage::scan::day_from_ms(now_ms()));
        std::fs::write(
            pdir.join("s.jsonl"),
            format!("{{\"type\":\"assistant\",\"timestamp\":\"{ts}\",\"message\":{{\"id\":\"m\",\"model\":\"claude-haiku-4-5\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}}}\n"),
        )
        .unwrap();
        let (st, v) = call(h.app(), "GET", "/api/usage?days=7", None).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["totals"]["input_tokens"], 0);
        assert!(v["agent_scan"].is_null());
        let (_, v) = call(h.app(), "GET", "/api/usage?days=7&agents=true", None).await;
        assert_eq!(v["totals"]["input_tokens"], 10);
        assert_eq!(v["totals"]["output_tokens"], 5);
        assert_eq!(v["by_model"][0]["model"], "claude-haiku-4-5");
    }

    #[tokio::test]
    async fn usage_report_reads_codex_sessions() {
        let h = harness();
        let day = fondation_usage::scan::day_from_ms(now_ms());
        let sdir = h.home.path().join(".codex/sessions/2026/12/14");
        std::fs::create_dir_all(&sdir).unwrap();
        let tc = |hh: u32, input: u64, cached: u64, output: u64| {
            format!(
                "{{\"timestamp\":\"{day}T{hh:02}:00:00Z\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"token_count\",\"info\":{{\"total_token_usage\":{{\"input_tokens\":{input},\"cached_input_tokens\":{cached},\"output_tokens\":{output},\"reasoning_output_tokens\":0,\"total_tokens\":{}}}}}}}}}\n",
                input + output
            )
        };
        let ctx = format!(
            "{{\"timestamp\":\"{day}T00:00:00Z\",\"type\":\"turn_context\",\"payload\":{{\"model\":\"gpt-5-codex\"}}}}\n"
        );
        std::fs::write(
            sdir.join("rollout-a.jsonl"),
            format!("{ctx}{}{}", tc(0, 1000, 400, 100), tc(0, 3000, 1400, 300)),
        )
        .unwrap();
        let (_, v) = call(h.app(), "GET", "/api/usage?days=7", None).await;
        assert_eq!(
            v["totals"]["input_tokens"], 0,
            "agent logs stay off without agents=true"
        );
        let (st, v) = call(h.app(), "GET", "/api/usage?days=7&agents=true", None).await;
        assert_eq!(st, StatusCode::OK);
        // Cumul final : 3000 en entrée dont 1400 en cache, 300 en sortie.
        assert_eq!(v["totals"]["input_tokens"], 1600);
        assert_eq!(v["totals"]["cache_read_tokens"], 1400);
        assert_eq!(v["totals"]["output_tokens"], 300);
        let m = v["by_model"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["source"] == "codex")
            .unwrap();
        assert_eq!(m["model"], "gpt-5-codex");
        assert_eq!(m["price_source"], "automatic");
        assert!(m["cost_usd"].as_f64().unwrap() > 0.0);
        let d = v["by_day"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| d["day"] == day.as_str())
            .unwrap();
        assert_eq!(d["sources"]["codex"]["total_tokens"], 3300);
    }

    #[tokio::test]
    async fn lists_skip_projects_without_remote_and_serve_from_cache() {
        let h = harness();
        let repo = tempfile::tempdir().unwrap();
        let git_ok = std::process::Command::new("git")
            .current_dir(repo.path())
            .args(["init", "-q"])
            .status()
            .is_ok_and(|s| s.success());
        if !git_ok {
            return;
        }
        h.rt.dispatch(CommandEnvelope {
            idempotency_key: "cp_noremote".into(),
            command: OrchestrationCommand::CreateProject {
                project_id: "p_noremote".into(),
                name: "Jumpspace".into(),
                root_path: repo.path().to_string_lossy().into_owned(),
            },
        })
        .unwrap();
        for path in ["/api/activity/pull-requests", "/api/activity/issues"] {
            let (st, v) = call(h.app(), "GET", path, None).await;
            assert_eq!(st, StatusCode::OK, "{path}: {v}");
            // Jamais « no git remotes found » par projet : le projet est ignoré.
            assert_eq!(v["errors"].as_array().unwrap().len(), 0, "{path}: {v}");
            if v["gh_available"] == true {
                assert_eq!(v["cache"]["status"], "miss", "{path}: {v}");
                let (_, again) = call(h.app(), "GET", path, None).await;
                assert_eq!(again["cache"]["status"], "fresh", "{path}: {again}");
            }
        }
    }

    #[tokio::test]
    async fn activity_lists_and_agents_guard() {
        let h = harness();
        // Aucun projet : listes vides (avec ou sans gh).
        let (st, v) = call(h.app(), "GET", "/api/activity/pull-requests", None).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["items"].as_array().unwrap().len(), 0);
        assert_eq!(v["projects_scanned"], 0);
        let (st, v) = call(h.app(), "GET", "/api/activity/issues?state=all", None).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["errors"].as_array().unwrap().len(), 0);

        let (st, v) = call(h.app(), "GET", "/api/agents/catalog", None).await;
        assert_eq!(st, StatusCode::OK);
        let ids: Vec<&str> = v
            .as_array()
            .unwrap()
            .iter()
            .map(|a| a["id"].as_str().unwrap())
            .collect();
        assert!(ids.contains(&"claude") && ids.contains(&"opencode"));

        // Jamais d'installation sans confirmation explicite (aucune install réelle ici).
        let (st, _) = call(
            h.app(),
            "POST",
            "/api/agents/codex/install",
            Some(json!({})),
        )
        .await;
        assert_eq!(st, StatusCode::PRECONDITION_REQUIRED);
        let (st, _) = call(
            h.app(),
            "POST",
            "/api/agents/nope/install",
            Some(json!({ "confirm": true })),
        )
        .await;
        assert_eq!(st, StatusCode::NOT_FOUND);
        let (st, _) = call(
            h.app(),
            "POST",
            "/api/agents/fx/install",
            Some(json!({ "confirm": true })),
        )
        .await;
        assert_eq!(st, StatusCode::UNPROCESSABLE_ENTITY);

        // "Turn on" ACP.
        let (st, v) = call(h.app(), "POST", "/api/agents/kiro/enable", None).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        assert!(
            h.rt.store
                .list_provider_configs()
                .unwrap()
                .iter()
                .any(|c| c.instance_id == "kiro-acp" && c.enabled)
        );
    }

    #[tokio::test]
    async fn pr_and_issue_actions_dry_run_and_guards() {
        // Aucun appel réseau : seules les branches dry_run / refus sont exercées.
        let h = harness();
        let ws = tempfile::tempdir().unwrap();
        let (_, v) = call(
            h.app(),
            "POST",
            "/api/sources/new-project",
            Some(json!({ "parent": ws.path().to_string_lossy(), "name": "repo" })),
        )
        .await;
        let pid = v["project_id"].as_str().unwrap().to_string();
        let pr = |n: u32| format!("/api/activity/projects/{pid}/prs/{n}/action");
        let issue = |n: u32| format!("/api/activity/projects/{pid}/issues/{n}/action");

        let (st, v) = call(
            h.app(),
            "POST",
            &pr(7),
            Some(json!({ "action": "pr_merge", "method": "rebase", "expected_head_sha": "0f9e8d7c6b5a", "dry_run": true })),
        )
        .await;
        assert_eq!(st, StatusCode::OK, "{v}");
        assert_eq!(v["dry_run"], true);
        assert_eq!(
            v["command"],
            json!([
                "gh",
                "pr",
                "merge",
                "7",
                "--rebase",
                "--match-head-commit",
                "0f9e8d7c6b5a"
            ])
        );

        // Garde de fusion : sans tête attendue, 409 et rien n'est lancé (même confirmé).
        for body in [
            json!({ "action": "pr_merge", "method": "squash", "confirm": true }),
            json!({ "action": "pr_merge", "method": "squash", "expected_head_sha": "", "confirm": true }),
            json!({ "action": "pr_update_branch", "confirm": true }),
        ] {
            let (st, v) = call(h.app(), "POST", &pr(7), Some(body)).await;
            assert_eq!(st, StatusCode::CONFLICT, "{v}");
            assert!(
                v.as_str()
                    .unwrap_or("")
                    .starts_with("The pull request changed. Refresh before"),
                "{v}"
            );
        }

        let (_, v) = call(
            h.app(),
            "POST",
            &pr(7),
            Some(json!({ "action": "pr_review", "event": "approve", "body": "LGTM", "dry_run": true })),
        )
        .await;
        assert_eq!(
            v["command"],
            json!(["gh", "pr", "review", "7", "--approve", "--body=LGTM"])
        );

        let (_, v) = call(
            h.app(),
            "POST",
            &pr(7),
            Some(json!({ "action": "pr_checkout", "dry_run": true })),
        )
        .await;
        assert_eq!(v["command"], json!(["gh", "pr", "checkout", "7"]));

        let (_, v) = call(
            h.app(),
            "POST",
            &issue(3),
            Some(json!({ "action": "issue_edit_labels", "add": ["bug"], "dry_run": true })),
        )
        .await;
        assert_eq!(
            v["command"],
            json!(["gh", "issue", "edit", "3", "--add-label=bug"])
        );

        let (_, v) = call(
            h.app(),
            "POST",
            &issue(3),
            Some(json!({ "action": "issue_close", "reason": "completed", "dry_run": true })),
        )
        .await;
        assert_eq!(
            v["command"],
            json!(["gh", "issue", "close", "3", "--reason=completed"])
        );

        // Actions ajoutées (vague 2) : auto-merge, update branch, description, labels/reviewers, assignees.
        for (path, body, cmd) in [
            (
                pr(7),
                json!({ "action": "pr_auto_merge", "method": "squash", "enable": true, "dry_run": true }),
                json!(["gh", "pr", "merge", "7", "--auto", "--squash"]),
            ),
            (
                pr(7),
                json!({ "action": "pr_auto_merge", "enable": false, "dry_run": true }),
                json!(["gh", "pr", "merge", "7", "--disable-auto"]),
            ),
            (
                pr(7),
                json!({ "action": "pr_edit_body", "body": "New", "dry_run": true }),
                json!(["gh", "pr", "edit", "7", "--body=New"]),
            ),
            (
                pr(7),
                json!({ "action": "pr_edit_meta", "add_reviewers": ["bob"], "dry_run": true }),
                json!(["gh", "pr", "edit", "7", "--add-reviewer=bob"]),
            ),
            (
                issue(3),
                json!({ "action": "issue_edit_body", "body": "B", "dry_run": true }),
                json!(["gh", "issue", "edit", "3", "--body=B"]),
            ),
            (
                issue(3),
                json!({ "action": "issue_edit_assignees", "add": ["ana"], "dry_run": true }),
                json!(["gh", "issue", "edit", "3", "--add-assignee=ana"]),
            ),
        ] {
            let (_, v) = call(h.app(), "POST", &path, Some(body)).await;
            assert_eq!(v["command"], cmd);
            assert_eq!(v["dry_run"], true);
        }
        // Sans confirmation explicite, une écriture réelle est refusée (428).
        let (st, _) = call(
            h.app(),
            "POST",
            &pr(7),
            Some(json!({ "action": "pr_update_branch", "expected_head_sha": "0f9e8d7c6b5a" })),
        )
        .await;
        assert_eq!(st, StatusCode::PRECONDITION_REQUIRED);

        // Écriture sans confirmation : refusée avant tout lancement de gh.
        let (st, _) = call(
            h.app(),
            "POST",
            &pr(7),
            Some(json!({ "action": "pr_close" })),
        )
        .await;
        assert_eq!(st, StatusCode::PRECONDITION_REQUIRED);
        let (st, _) = call(
            h.app(),
            "POST",
            &issue(3),
            Some(json!({ "action": "issue_reopen", "confirm": false })),
        )
        .await;
        assert_eq!(st, StatusCode::PRECONDITION_REQUIRED);

        // Mauvaise ressource, action inconnue, paramètres invalides.
        let (st, _) = call(h.app(), "POST", &issue(3), Some(json!({ "action": "pr_merge", "method": "squash", "expected_head_sha": "0f9e8d7c6b5a", "dry_run": true }))).await;
        assert_eq!(st, StatusCode::BAD_REQUEST);
        let (st, _) = call(
            h.app(),
            "POST",
            &pr(7),
            Some(json!({ "action": "pr_explode", "dry_run": true })),
        )
        .await;
        assert_eq!(st, StatusCode::BAD_REQUEST);
        let (st, _) = call(
            h.app(),
            "POST",
            &pr(7),
            Some(json!({ "action": "pr_merge", "method": "octopus", "dry_run": true })),
        )
        .await;
        assert_eq!(st, StatusCode::BAD_REQUEST);

        // Projet inconnu : 404 avant toute lecture gh.
        let (st, _) = call(h.app(), "GET", "/api/activity/projects/nope/prs/1", None).await;
        assert_eq!(st, StatusCode::NOT_FOUND);
        let (st, _) = call(h.app(), "GET", "/api/activity/projects/nope/issues/1", None).await;
        assert_eq!(st, StatusCode::NOT_FOUND);
        let (st, _) = call(
            h.app(),
            "POST",
            "/api/activity/projects/nope/prs/1/action",
            Some(json!({ "action": "pr_ready", "dry_run": true })),
        )
        .await;
        assert_eq!(st, StatusCode::NOT_FOUND);
    }
}
