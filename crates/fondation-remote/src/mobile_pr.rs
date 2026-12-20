//! Écrans PR iOS (PullRequestsScreen, PullRequestRouteScreen) : liste et détail au format
//! des contrats (`PullRequestListEntry`, `PullRequestDetail`), avec ce que la liste agrégée de
//! `activity.rs` ne donne pas : couleurs des libellés, état des checks au format, conflits,
//! visibilité, dépôt et hôte, appartenance à une pile (stack) de PR.
//!
//! Les lectures passent par `gh` (comme le reste du code PR Mac) ; les écritures réutilisent
//! `/api/activity/.../action`, sauf deux absentes de `GhAction` : retirer un relecteur et
//! retirer une PR de la file de fusion (« Remove from queue »).

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_git::forge::{PR_VIEW_FIELDS, PrFullDetail, parse_pr_detail, run_gh};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::FondationRuntime;

type ApiError = (StatusCode, String);

// ── Modèles ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MobilePrLabel {
    pub name: String,
    /// Hexadécimal sans `#`, absent si l'hôte n'en donne pas.
    pub color: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StackMembership {
    /// Numéro de la PR la plus haute de la pile (celle qui la nomme).
    pub number: u64,
    /// 1 = la couche posée sur la branche de base.
    pub position: u32,
    pub size: u32,
    pub base: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MobilePrEntry {
    pub project_id: String,
    pub project_title: String,
    pub host: String,
    pub repository: String,
    pub number: u64,
    pub title: String,
    pub url: String,
    pub author: Option<String>,
    pub head_branch: String,
    pub base_branch: String,
    /// `open` | `closed` | `merged`.
    pub state: String,
    pub is_draft: bool,
    /// `mergeable` | `conflicting` | `unknown`.
    pub mergeability: String,
    pub additions: u32,
    pub deletions: u32,
    pub created_at: String,
    pub updated_at: String,
    pub viewer_review_requested: bool,
    pub labels: Vec<MobilePrLabel>,
    /// `approved` | `changes-requested` | `review-required`.
    pub review_decision: Option<String>,
    /// `passing` | `failing` | `pending`.
    pub checks_state: Option<String>,
    /// `public` | `private`, absent si l'hôte ne le dit pas.
    pub visibility: Option<String>,
    pub stack: Option<StackMembership>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobilePrListError {
    pub project_id: String,
    pub project_title: String,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobilePrList {
    pub items: Vec<MobilePrEntry>,
    pub errors: Vec<MobilePrListError>,
    pub gh_available: bool,
    pub viewer: Option<String>,
    /// Vrai si un projet a rendu autant de PR que la limite demandée (« Load more »).
    pub has_more: bool,
}

/// Check au format (`PullRequestCheck`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MobileCheck {
    pub name: String,
    /// pending | action-required | success | failure | skipped | neutral | cancelled
    pub status: String,
    pub description: Option<String>,
    pub url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StackLayer {
    pub number: u64,
    pub title: Option<String>,
    pub is_draft: bool,
    pub head_branch: String,
    pub state: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MobileStack {
    pub base: String,
    pub layers: Vec<StackLayer>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobilePrDetail {
    #[serde(flatten)]
    pub detail: PrFullDetail,
    pub project_id: String,
    pub host: String,
    pub repository: String,
    pub mergeability: String,
    pub mobile_checks: Vec<MobileCheck>,
    pub stack: Option<MobileStack>,
    pub viewer: Option<String>,
    pub visibility: Option<String>,
    pub head_sha: Option<String>,
    pub maintainer_can_modify: Option<bool>,
    pub auto_merge_enabled: Option<bool>,
    pub auto_merge_method: Option<String>,
    /// Position dans la file de fusion, si la PR y attend.
    pub merge_queue_position: Option<u32>,
    /// Runs Actions en attente d'approbation (`ACTION_REQUIRED`).
    pub workflow_approvals_required: u32,
    pub label_colors: HashMap<String, String>,
    /// Erreur de la recherche de pile (liste des PR ouvertes), pour « Retry stack lookup ».
    pub stack_error: Option<String>,
}

/// Candidat relecteur au format (`PullRequestReviewerCandidate`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReviewerCandidate {
    /// Identifiant envoyé à `gh pr edit --add-reviewer` (`login` ou `org/slug`).
    pub id: String,
    pub login: String,
    pub name: Option<String>,
    /// `user` | `team`.
    pub kind: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReviewerCandidates {
    /// Faux si l'hôte accepte un identifiant mais ne liste pas les candidats (accès refusé à la liste).
    pub list_candidates: bool,
    pub candidates: Vec<ReviewerCandidate>,
}

// ── Fonctions pures (testées sans `gh`) ──

pub const LIST_FIELDS: &str = "number,title,state,author,headRefName,baseRefName,url,isDraft,reviewDecision,additions,deletions,createdAt,updatedAt,labels,statusCheckRollup,reviewRequests,mergeable";
pub const DETAIL_EXTRA_FIELDS: &str = "maintainerCanModify,autoMergeRequest,isCrossRepository";

pub fn list_args(state: &str, limit: usize) -> Vec<String> {
    let state = match state {
        "closed" | "merged" | "all" => state,
        _ => "open",
    };
    vec![
        "pr".into(),
        "list".into(),
        "--state".into(),
        state.into(),
        "--limit".into(),
        limit.to_string(),
        "--json".into(),
        LIST_FIELDS.into(),
    ]
}

/// `https://github.com/acme/onepass/pull/42` → (`github.com`, `acme/onepass`).
pub fn repo_from_url(url: &str) -> (String, String) {
    let rest = url.split("://").nth(1).unwrap_or(url);
    let mut parts = rest.split('/');
    let host = parts.next().unwrap_or_default().to_string();
    let owner = parts.next().unwrap_or_default();
    let name = parts.next().unwrap_or_default();
    let repo = if owner.is_empty() {
        String::new()
    } else {
        format!("{owner}/{name}")
    };
    (host, repo)
}

pub fn mobile_state(state: &str) -> String {
    match state.to_ascii_uppercase().as_str() {
        "MERGED" => "merged".into(),
        "CLOSED" => "closed".into(),
        _ => "open".into(),
    }
}

pub fn mobile_mergeability(v: &str) -> String {
    match v.to_ascii_uppercase().as_str() {
        "MERGEABLE" => "mergeable".into(),
        "CONFLICTING" => "conflicting".into(),
        _ => "unknown".into(),
    }
}

pub fn mobile_review_decision(v: &str) -> Option<String> {
    match v.to_ascii_uppercase().as_str() {
        "APPROVED" => Some("approved".into()),
        "CHANGES_REQUESTED" => Some("changes-requested".into()),
        "REVIEW_REQUIRED" => Some("review-required".into()),
        _ => None,
    }
}

/// Statut d'un check GitHub (`status` + `conclusion`, ou `state` d'un status commit).
pub fn mobile_check_status(status: &str, conclusion: Option<&str>) -> &'static str {
    let c = conclusion.unwrap_or("").to_ascii_uppercase();
    let s = status.to_ascii_uppercase();
    match c.as_str() {
        "SUCCESS" => "success",
        "FAILURE" | "ERROR" | "TIMED_OUT" | "STARTUP_FAILURE" => "failure",
        "ACTION_REQUIRED" => "action-required",
        "CANCELLED" => "cancelled",
        "SKIPPED" => "skipped",
        "NEUTRAL" | "STALE" => "neutral",
        _ => match s.as_str() {
            "SUCCESS" => "success",
            "FAILURE" | "ERROR" => "failure",
            _ => "pending",
        },
    }
}

fn s(v: &Value, k: &str) -> String {
    v.get(k)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

fn labels(v: Option<&Value>) -> Vec<MobilePrLabel> {
    v.and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|l| {
                    let name = l.get("name").and_then(Value::as_str)?.to_string();
                    let color = l
                        .get("color")
                        .and_then(Value::as_str)
                        .map(|c| c.trim_start_matches('#').to_string())
                        .filter(|c| !c.is_empty());
                    Some(MobilePrLabel { name, color })
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Une ligne de `gh pr list --json LIST_FIELDS` au format.
pub fn parse_entry(
    v: &Value,
    project_id: &str,
    project_title: &str,
    viewer: Option<&str>,
) -> MobilePrEntry {
    let url = s(v, "url");
    let (host, repository) = repo_from_url(&url);
    let checks = fondation_git::forge::summarize_checks(v.get("statusCheckRollup"));
    let requested = v
        .get("reviewRequests")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter().any(|r| {
                r.get("login")
                    .and_then(Value::as_str)
                    .is_some_and(|l| Some(l) == viewer)
            })
        })
        .unwrap_or(false);
    MobilePrEntry {
        project_id: project_id.into(),
        project_title: project_title.into(),
        host,
        repository,
        number: v.get("number").and_then(Value::as_u64).unwrap_or(0),
        title: s(v, "title"),
        url,
        author: v
            .pointer("/author/login")
            .and_then(Value::as_str)
            .map(str::to_string),
        head_branch: s(v, "headRefName"),
        base_branch: s(v, "baseRefName"),
        state: mobile_state(&s(v, "state")),
        is_draft: v.get("isDraft").and_then(Value::as_bool).unwrap_or(false),
        mergeability: mobile_mergeability(&s(v, "mergeable")),
        additions: v.get("additions").and_then(Value::as_u64).unwrap_or(0) as u32,
        deletions: v.get("deletions").and_then(Value::as_u64).unwrap_or(0) as u32,
        created_at: s(v, "createdAt"),
        updated_at: s(v, "updatedAt"),
        viewer_review_requested: requested,
        labels: labels(v.get("labels")),
        review_decision: mobile_review_decision(&s(v, "reviewDecision")),
        checks_state: (!checks.is_empty()).then_some(checks),
        visibility: None,
        stack: None,
    }
}

/// Piles de PR d'un même projet : une PR ouverte dont la base est la branche de tête d'une autre
/// PR ouverte est posée sur elle. Renvoie, pour chaque numéro, la chaîne de bas en haut.
pub fn stack_chains(prs: &[(u64, String, String, bool)]) -> HashMap<u64, (Vec<u64>, String)> {
    // (numéro, head, base, ouverte)
    let open: Vec<&(u64, String, String, bool)> = prs.iter().filter(|p| p.3).collect();
    // Une PR ouverte depuis la branche par défaut (fork qui pousse `main`) ne porte pas de pile.
    let by_head: HashMap<&str, u64> = open
        .iter()
        .filter(|p| p.1 != p.2 && !matches!(p.1.as_str(), "main" | "master" | "trunk" | "develop"))
        .map(|p| (p.1.as_str(), p.0))
        .collect();
    let mut child: HashMap<u64, u64> = HashMap::new();
    for p in &open {
        if let Some(&parent) = by_head.get(p.2.as_str())
            && parent != p.0
        {
            child.entry(parent).or_insert(p.0);
        }
    }
    let mut out = HashMap::new();
    for p in &open {
        if by_head.contains_key(p.2.as_str()) {
            continue; // pas une racine
        }
        let mut chain = vec![p.0];
        let mut seen: HashSet<u64> = HashSet::from([p.0]);
        let mut cur = p.0;
        while let Some(&c) = child.get(&cur) {
            if !seen.insert(c) {
                break;
            }
            chain.push(c);
            cur = c;
        }
        if chain.len() > 1 {
            for &n in &chain {
                out.insert(n, (chain.clone(), p.2.clone()));
            }
        }
    }
    out
}

pub fn apply_stacks(entries: &mut [MobilePrEntry]) {
    let mut by_project: HashMap<String, Vec<(u64, String, String, bool)>> = HashMap::new();
    for e in entries.iter() {
        by_project.entry(e.project_id.clone()).or_default().push((
            e.number,
            e.head_branch.clone(),
            e.base_branch.clone(),
            e.state == "open",
        ));
    }
    let chains: HashMap<String, HashMap<u64, (Vec<u64>, String)>> = by_project
        .into_iter()
        .map(|(k, v)| (k, stack_chains(&v)))
        .collect();
    for e in entries.iter_mut() {
        if let Some((chain, base)) = chains.get(&e.project_id).and_then(|m| m.get(&e.number)) {
            let position = chain.iter().position(|n| *n == e.number).unwrap_or(0) as u32 + 1;
            e.stack = Some(StackMembership {
                number: *chain.last().unwrap_or(&e.number),
                position,
                size: chain.len() as u32,
                base: base.clone(),
            });
        }
    }
}

pub fn mobile_checks(v: &Value) -> Vec<MobileCheck> {
    v.get("statusCheckRollup")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .map(|c| {
                    let status = c
                        .get("status")
                        .or_else(|| c.get("state"))
                        .and_then(Value::as_str)
                        .unwrap_or("COMPLETED");
                    let conclusion = c.get("conclusion").and_then(Value::as_str);
                    MobileCheck {
                        name: c
                            .get("name")
                            .or_else(|| c.get("context"))
                            .and_then(Value::as_str)
                            .unwrap_or("check")
                            .to_string(),
                        status: mobile_check_status(status, conclusion).into(),
                        description: c
                            .get("description")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                        url: c
                            .get("detailsUrl")
                            .or_else(|| c.get("targetUrl"))
                            .and_then(Value::as_str)
                            .map(str::to_string),
                    }
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Candidats relecteurs depuis `gh api repos/<r>/collaborators` et `gh api repos/<r>/teams`.
pub fn reviewer_candidates(
    owner: &str,
    users: &Value,
    teams: Option<&Value>,
) -> Vec<ReviewerCandidate> {
    let mut out: Vec<ReviewerCandidate> = users
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|u| u.get("login").and_then(Value::as_str))
                .map(|l| ReviewerCandidate {
                    id: l.into(),
                    login: l.into(),
                    name: None,
                    kind: "user".into(),
                })
                .collect()
        })
        .unwrap_or_default();
    if let Some(arr) = teams.and_then(Value::as_array) {
        for t in arr {
            let Some(slug) = t.get("slug").and_then(Value::as_str) else {
                continue;
            };
            out.push(ReviewerCandidate {
                id: format!("{owner}/{slug}"),
                login: slug.into(),
                name: t.get("name").and_then(Value::as_str).map(str::to_string),
                kind: "team".into(),
            });
        }
    }
    out
}

/// Une liste refusée par l'hôte (droits) laisse saisir un identifiant ; les autres erreurs remontent.
pub fn listing_refused(message: &str) -> bool {
    let m = message.to_ascii_lowercase();
    m.contains("http 403") || m.contains("http 404") || m.contains("must have push access")
}

pub fn reviewers_args(
    number: u64,
    add: &[String],
    remove: &[String],
) -> Result<Vec<String>, String> {
    let ok = |l: &String| {
        !l.is_empty()
            && l.chars()
                .all(|c| c.is_ascii_alphanumeric() || "-_/.".contains(c))
    };
    if add.is_empty() && remove.is_empty() {
        return Err("Nothing to change.".into());
    }
    if !add.iter().chain(remove).all(ok) {
        return Err("Invalid reviewer login.".into());
    }
    let mut a = vec!["pr".into(), "edit".into(), number.to_string()];
    for l in add {
        a.push(format!("--add-reviewer={l}"));
    }
    for l in remove {
        a.push(format!("--remove-reviewer={l}"));
    }
    Ok(a)
}

/// « Remove from queue » : mutation GraphQL `dequeuePullRequest` sur l'id de nœud de la PR.
pub fn dequeue_args(node_id: &str) -> Result<Vec<String>, String> {
    if node_id.is_empty()
        || !node_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || "-_=".contains(c))
    {
        return Err("Invalid pull request id.".into());
    }
    Ok(vec![
        "api".into(),
        "graphql".into(),
        "-f".into(),
        format!("id={node_id}"),
        "-f".into(),
        "query=mutation($id: ID!) { dequeuePullRequest(input: {id: $id}) { mergeQueueEntry { id } } }".into(),
    ])
}

// ── Accès `gh` ──

fn gh() -> Result<PathBuf, ApiError> {
    crate::activity::find_binary("gh").ok_or_else(|| {
        (
            StatusCode::FAILED_DEPENDENCY,
            "GitHub CLI (gh) not found on this machine".to_string(),
        )
    })
}

fn root_of(rt: &FondationRuntime, pid: &str) -> Result<PathBuf, ApiError> {
    rt.resolve_project_root(pid)
        .filter(|p| p.is_dir())
        .ok_or_else(|| (StatusCode::NOT_FOUND, format!("unknown project: {pid}")))
}

async fn blocking<T: Send + 'static>(
    f: impl FnOnce() -> T + Send + 'static,
) -> Result<T, ApiError> {
    tokio::time::timeout(Duration::from_secs(60), tokio::task::spawn_blocking(f))
        .await
        .map_err(|_| (StatusCode::GATEWAY_TIMEOUT, "gh timed out".to_string()))?
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

fn gh_json(gh: &Path, root: &Path, args: &[String]) -> Result<Value, String> {
    let out = run_gh(gh, root, args).map_err(|e| e.to_string())?;
    serde_json::from_str(&out).map_err(|e| e.to_string())
}

fn viewer(gh: &Path, root: &Path) -> Option<String> {
    static VIEWER: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    VIEWER
        .get_or_init(|| fondation_git::forge::fetch_viewer_login(gh, root))
        .clone()
}

fn projects(rt: &FondationRuntime) -> Result<Vec<(String, String, PathBuf)>, ApiError> {
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let mut seen = HashSet::new();
    let mut out: Vec<(String, String, PathBuf)> = st
        .projects
        .values()
        .filter(|p| Path::new(&p.root_path).join(".git").exists())
        .filter(|p| seen.insert(p.root_path.clone()))
        .map(|p| (p.id.clone(), p.name.clone(), PathBuf::from(&p.root_path)))
        .collect();
    out.sort_by(|a, b| a.1.cmp(&b.1));
    Ok(out)
}

// ── Routes ──

#[derive(Deserialize)]
struct ListQuery {
    state: Option<String>,
    limit: Option<usize>,
    /// `true` : ne pas rendre une liste plus vieille que quelques secondes (tirage pour
    /// rafraîchir, deuxième passe après une réponse `stale`). Rejoint une lecture en cours.
    fresh: Option<bool>,
    /// `true` : le client sait lire `cache` et accepte une liste périmée tout de suite (il refait
    /// un appel `fresh` ensuite). Sans ce drapeau, jamais de liste plus vieille que le TTL.
    swr: Option<bool>,
}

/// Une liste plus jeune que ça est rendue sans `gh`.
pub const LIST_TTL: Duration = Duration::from_secs(45);
/// Avec `fresh=true` : une lecture de moins de 5 s suffit (deux tirages rapides = un seul `gh`).
pub const LIST_FRESH_TTL: Duration = Duration::from_secs(5);
/// Limite d'un projet : au-delà, il passe en erreur et les autres s'affichent.
pub const PROJECT_TIMEOUT: Duration = Duration::from_secs(25);
/// Projets lus en même temps (un `gh` chacun).
pub const MAX_PARALLEL: usize = 6;

pub(crate) fn list_policy(fresh: bool, swr: bool) -> crate::forge_cache::Policy {
    crate::forge_cache::Policy {
        ttl: if fresh { LIST_FRESH_TTL } else { LIST_TTL },
        fresh: fresh || !swr,
    }
}

/// Empreinte de l'ensemble des projets : un projet ajouté ou retiré change la clé du cache.
pub(crate) fn projects_fingerprint<'a>(roots: impl Iterator<Item = (&'a str, &'a Path)>) -> String {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    for (id, root) in roots {
        id.hash(&mut h);
        root.hash(&mut h);
    }
    format!("{:016x}", h.finish())
}

/// Lit les projets en parallèle (au plus `MAX_PARALLEL` `gh` à la fois, chacun limité à
/// `PROJECT_TIMEOUT`). Un projet sans remote est ignoré en silence.
async fn fetch_list(
    gh: PathBuf,
    projects: Vec<(String, String, PathBuf)>,
    state: String,
    limit: usize,
) -> MobilePrList {
    let sem = Arc::new(tokio::sync::Semaphore::new(MAX_PARALLEL));
    // Le login (mis en mémoire après la première lecture) part en même temps que les listes.
    let viewer_task = {
        let gh = gh.clone();
        let root = projects.first().map(|p| p.2.clone());
        tokio::task::spawn_blocking(move || root.and_then(|r| viewer(&gh, &r)))
    };
    let mut set = tokio::task::JoinSet::new();
    for (i, (pid, name, root)) in projects.into_iter().enumerate() {
        let (gh, state, sem) = (gh.clone(), state.clone(), Arc::clone(&sem));
        set.spawn(async move {
            let _permit = sem.acquire_owned().await;
            let out = crate::forge_cache::blocking_with_timeout(PROJECT_TIMEOUT, move || {
                if !crate::forge_cache::has_git_remote(&root) {
                    return Ok(None);
                }
                gh_json(&gh, &root, &list_args(&state, limit)).map(Some)
            })
            .await;
            (i, pid, name, out)
        });
    }
    let mut rows = Vec::new();
    while let Some(joined) = set.join_next().await {
        if let Ok(row) = joined {
            rows.push(row);
        }
    }
    // Ordre stable (celui des projets), quel que soit l'ordre d'arrivée.
    rows.sort_by_key(|r| r.0);
    let viewer = viewer_task.await.ok().flatten();
    let mut items = Vec::new();
    let mut errors = Vec::new();
    let mut has_more = false;
    for (_, pid, name, out) in rows {
        match out {
            Ok(Some(v)) => {
                let arr = v.as_array().cloned().unwrap_or_default();
                has_more |= arr.len() >= limit;
                items.extend(
                    arr.iter()
                        .map(|x| parse_entry(x, &pid, &name, viewer.as_deref())),
                );
            }
            Ok(None) => {}
            Err(message) if crate::forge_cache::is_no_remote_error(&message) => {}
            Err(message) => errors.push(MobilePrListError {
                project_id: pid,
                project_title: name,
                message,
            }),
        }
    }
    apply_stacks(&mut items);
    items.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    MobilePrList {
        items,
        errors,
        gh_available: true,
        viewer,
        has_more,
    }
}

/// Liste servie par le cache : `cache` dit si elle vient de la forge, du cache frais ou
/// d'une entrée périmée en cours de revalidation (le client refait alors un appel `fresh`).
async fn api_list(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<ListQuery>,
) -> Result<Json<Value>, ApiError> {
    let state = match q.state.as_deref() {
        Some(s @ ("closed" | "merged" | "all")) => s.to_string(),
        _ => "open".to_string(),
    };
    let limit = q.limit.unwrap_or(30).clamp(1, 200);
    let Some(gh) = crate::activity::find_binary("gh") else {
        return Ok(Json(
            serde_json::to_value(MobilePrList {
                items: vec![],
                errors: vec![],
                gh_available: false,
                viewer: None,
                has_more: false,
            })
            .unwrap_or_default(),
        ));
    };
    let projects = projects(&rt)?;
    let key = format!(
        "mobile-prs|{state}|{limit}|{}",
        projects_fingerprint(projects.iter().map(|p| (p.0.as_str(), p.2.as_path())))
    );
    let cache = crate::forge_cache::lists_for(rt.store.data_dir());
    let (mut value, meta) = cache
        .get(
            &key,
            list_policy(q.fresh.unwrap_or(false), q.swr.unwrap_or(false)),
            move || async move {
                let list = fetch_list(gh, projects, state, limit).await;
                // Tous les projets en échec (réseau coupé) : rien à garder.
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

/// Après une écriture sur une PR (fusion, fermeture, libellés…) : la liste suivante relit `gh`.
pub fn invalidate_lists(rt: &FondationRuntime) {
    let cache = crate::forge_cache::lists_for(rt.store.data_dir());
    cache.invalidate_prefix("mobile-prs|");
    cache.invalidate_prefix("activity-");
    let prefix = format!("{}|", rt.store.data_dir().display());
    detail_cache().invalidate_prefix(&prefix);
}

/// Champs de la liste des PR ouvertes lue pour la pile du détail : sans checks ni revues,
/// la requête coûte une fraction de `LIST_FIELDS`.
pub const STACK_FIELDS: &str = "number,title,state,isDraft,headRefName,baseRefName";

pub fn stack_list_args() -> Vec<String> {
    vec![
        "pr".into(),
        "list".into(),
        "--state".into(),
        "open".into(),
        "--limit".into(),
        "100".into(),
        "--json".into(),
        STACK_FIELDS.into(),
    ]
}

/// Un détail plus jeune que ça est rendu sans `gh` (retour sur une PR, deux vues montées).
pub const DETAIL_TTL: Duration = Duration::from_secs(20);

fn detail_cache() -> Arc<crate::forge_cache::SwrCache> {
    static CACHE: std::sync::OnceLock<Arc<crate::forge_cache::SwrCache>> =
        std::sync::OnceLock::new();
    Arc::clone(CACHE.get_or_init(|| Arc::new(crate::forge_cache::SwrCache::in_memory())))
}

#[derive(Deserialize)]
struct DetailQuery {
    fresh: Option<bool>,
}

async fn api_detail(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
    Query(q): Query<DetailQuery>,
) -> Result<Json<Value>, ApiError> {
    let root = root_of(&rt, &pid)?;
    let gh = gh()?;
    let key = format!("{}|{pid}|{number}", rt.store.data_dir().display());
    let fresh = q.fresh.unwrap_or(false);
    // Jamais de détail périmé (il porte la tête de PR que la fusion vérifie) : TTL court et
    // coalescence seulement ; `fresh` raccourcit le TTL après une écriture.
    let policy = crate::forge_cache::Policy {
        ttl: if fresh { LIST_FRESH_TTL } else { DETAIL_TTL },
        fresh: true,
    };
    let (mut value, meta) = detail_cache()
        .get(&key, policy, move || async move {
            let d = crate::forge_cache::blocking_with_timeout(PROJECT_TIMEOUT, move || {
                fetch_detail(&gh, &root, &pid, number)
            })
            .await?;
            serde_json::to_value(d)
                .map(|v| (v, true))
                .map_err(|e| e.to_string())
        })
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

/// `gh pr view`, la liste légère pour la pile et le login partent en même temps.
fn fetch_detail(gh: &Path, root: &Path, pid: &str, number: u64) -> Result<MobilePrDetail, String> {
    let pid = pid.to_string();
    {
        let view_args: Vec<String> = vec![
            "pr".into(),
            "view".into(),
            number.to_string(),
            "--json".into(),
            format!("{PR_VIEW_FIELDS},{DETAIL_EXTRA_FIELDS}"),
        ];
        let (v, open, viewer_login) = std::thread::scope(|sc| {
            let open = sc.spawn(|| gh_json(gh, root, &stack_list_args()));
            let viewer_login = sc.spawn(|| viewer(gh, root));
            let v = gh_json(gh, root, &view_args);
            (
                v,
                open.join()
                    .unwrap_or_else(|_| Err("stack lookup crashed".into())),
                viewer_login.join().ok().flatten(),
            )
        });
        let v = v?;
        let detail = parse_pr_detail(&v);
        let (host, repository) = repo_from_url(&detail.url);
        // Pile : la liste des PR ouvertes du projet (même règle que la liste).
        let stack_error = open.as_ref().err().cloned();
        let stack = open.ok().and_then(|l| {
            let arr = l.as_array().cloned().unwrap_or_default();
            let rows: Vec<(u64, String, String, bool)> = arr
                .iter()
                .map(|x| {
                    (
                        x.get("number").and_then(Value::as_u64).unwrap_or(0),
                        s(x, "headRefName"),
                        s(x, "baseRefName"),
                        true,
                    )
                })
                .collect();
            let chains = stack_chains(&rows);
            let (chain, base) = chains.get(&number)?.clone();
            Some(MobileStack {
                base,
                layers: chain
                    .iter()
                    .filter_map(|n| {
                        arr.iter()
                            .find(|x| x.get("number").and_then(Value::as_u64) == Some(*n))
                    })
                    .map(|x| StackLayer {
                        number: x.get("number").and_then(Value::as_u64).unwrap_or(0),
                        title: Some(s(x, "title")),
                        is_draft: x.get("isDraft").and_then(Value::as_bool).unwrap_or(false),
                        head_branch: s(x, "headRefName"),
                        state: mobile_state(&s(x, "state")),
                    })
                    .collect(),
            })
        });
        let checks = mobile_checks(&v);
        let auto = v.get("autoMergeRequest").filter(|a| !a.is_null());
        Ok(MobilePrDetail {
            project_id: pid.clone(),
            host,
            repository,
            mergeability: mobile_mergeability(&s(&v, "mergeable")),
            workflow_approvals_required: checks
                .iter()
                .filter(|c| c.status == "action-required")
                .count() as u32,
            mobile_checks: checks,
            stack,
            viewer: viewer_login,
            visibility: None,
            head_sha: v
                .get("headRefOid")
                .and_then(Value::as_str)
                .map(str::to_string),
            maintainer_can_modify: v.get("maintainerCanModify").and_then(Value::as_bool),
            auto_merge_enabled: v.get("autoMergeRequest").map(|a| !a.is_null()),
            auto_merge_method: auto
                .and_then(|a| a.get("mergeMethod"))
                .and_then(Value::as_str)
                .map(|m| m.to_ascii_lowercase()),
            merge_queue_position: v
                .pointer("/mergeQueueEntry/position")
                .and_then(Value::as_u64)
                .map(|p| p as u32),
            stack_error,
            label_colors: detail
                .labels
                .iter()
                .filter(|l| !l.color.is_empty())
                .map(|l| (l.name.clone(), l.color.clone()))
                .collect(),
            detail,
        })
    }
}

#[derive(Deserialize)]
struct ReviewersBody {
    #[serde(default)]
    add: Vec<String>,
    #[serde(default)]
    remove: Vec<String>,
    #[serde(default)]
    confirm: bool,
}

async fn api_reviewers(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
    Json(b): Json<ReviewersBody>,
) -> Result<Json<Value>, ApiError> {
    let args =
        reviewers_args(number, &b.add, &b.remove).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    if !b.confirm {
        return Err((
            StatusCode::PRECONDITION_REQUIRED,
            "this action requires explicit confirmation (confirm: true)".into(),
        ));
    }
    let root = root_of(&rt, &pid)?;
    let gh = gh()?;
    blocking(move || run_gh(&gh, &root, &args))
        .await?
        .map_err(|e| (StatusCode::BAD_GATEWAY, e.to_string()))?;
    invalidate_lists(&rt);
    Ok(Json(serde_json::json!({ "ok": true })))
}

#[derive(Deserialize)]
struct DequeueBody {
    #[serde(default)]
    confirm: bool,
}

async fn api_dequeue(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
    Json(b): Json<DequeueBody>,
) -> Result<Json<Value>, ApiError> {
    if !b.confirm {
        return Err((
            StatusCode::PRECONDITION_REQUIRED,
            "this action requires explicit confirmation (confirm: true)".into(),
        ));
    }
    let root = root_of(&rt, &pid)?;
    let gh = gh()?;
    blocking(move || -> Result<(), String> {
        let v = gh_json(
            &gh,
            &root,
            &[
                "pr".into(),
                "view".into(),
                number.to_string(),
                "--json".into(),
                "id".into(),
            ],
        )?;
        let id = v
            .get("id")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        run_gh(&gh, &root, &dequeue_args(&id)?).map_err(|e| e.to_string())?;
        Ok(())
    })
    .await?
    .map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
    invalidate_lists(&rt);
    Ok(Json(serde_json::json!({ "ok": true })))
}

async fn api_reviewer_candidates(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((pid, number)): AxumPath<(String, u64)>,
) -> Result<Json<ReviewerCandidates>, ApiError> {
    let root = root_of(&rt, &pid)?;
    let gh = gh()?;
    blocking(move || -> Result<ReviewerCandidates, String> {
        let v = gh_json(
            &gh,
            &root,
            &[
                "pr".into(),
                "view".into(),
                number.to_string(),
                "--json".into(),
                "url".into(),
            ],
        )?;
        let (_, repository) =
            repo_from_url(v.get("url").and_then(Value::as_str).unwrap_or_default());
        let owner = repository.split('/').next().unwrap_or_default().to_string();
        match gh_json(
            &gh,
            &root,
            &["api".into(), format!("repos/{repository}/collaborators")],
        ) {
            Ok(users) => {
                let teams = gh_json(
                    &gh,
                    &root,
                    &["api".into(), format!("repos/{repository}/teams")],
                )
                .ok();
                Ok(ReviewerCandidates {
                    list_candidates: true,
                    candidates: reviewer_candidates(&owner, &users, teams.as_ref()),
                })
            }
            Err(e) if listing_refused(&e) => Ok(ReviewerCandidates {
                list_candidates: false,
                candidates: vec![],
            }),
            Err(e) => Err(e),
        }
    })
    .await?
    .map(Json)
    .map_err(|e| (StatusCode::BAD_GATEWAY, e))
}

#[derive(Deserialize)]
struct AuthorQuery {
    q: Option<String>,
}

/// Recherche d'auteurs sur l'hôte des dépôts (`PullRequestFilterSearchScreen`, « Couldn't search the host »).
async fn api_authors(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<AuthorQuery>,
) -> Result<Json<Vec<String>>, ApiError> {
    let gh = gh()?;
    let projects = projects(&rt)?;
    let query = q.q.unwrap_or_default().trim().to_ascii_lowercase();
    blocking(move || -> Result<Vec<String>, String> {
        let mut out: Vec<String> = Vec::new();
        for (_, _, root) in &projects {
            let remote = run_gh(
                &gh,
                root,
                &[
                    "repo".into(),
                    "view".into(),
                    "--json".into(),
                    "nameWithOwner".into(),
                    "-q".into(),
                    ".nameWithOwner".into(),
                ],
            )
            .map_err(|e| e.to_string())?;
            let users = gh_json(
                &gh,
                root,
                &[
                    "api".into(),
                    format!("repos/{}/collaborators", remote.trim()),
                ],
            )?;
            for c in reviewer_candidates("", &users, None) {
                if (query.is_empty() || c.login.to_ascii_lowercase().contains(&query))
                    && !out.contains(&c.login)
                {
                    out.push(c.login);
                }
            }
        }
        out.sort();
        Ok(out)
    })
    .await?
    .map(Json)
    .map_err(|e| (StatusCode::BAD_GATEWAY, e))
}

pub fn mobile_pr_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/mobile/pull-requests", get(api_list))
        .route("/api/mobile/projects/{pid}/prs/{number}", get(api_detail))
        .route(
            "/api/mobile/projects/{pid}/prs/{number}/reviewers",
            post(api_reviewers),
        )
        .route(
            "/api/mobile/projects/{pid}/prs/{number}/dequeue",
            post(api_dequeue),
        )
        .route(
            "/api/mobile/projects/{pid}/prs/{number}/reviewer-candidates",
            get(api_reviewer_candidates),
        )
        .route("/api/mobile/authors", get(api_authors))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn list_policy_serves_stale_only_to_clients_that_ask() {
        // Client sans `swr` (Mac, ancien iOS) : jamais de liste plus vieille que le TTL.
        let p = list_policy(false, false);
        assert!(p.fresh);
        assert_eq!(p.ttl, LIST_TTL);
        // iOS première passe : liste périmée rendue tout de suite, revalidée en fond.
        let p = list_policy(false, true);
        assert!(!p.fresh);
        // Tirage pour rafraîchir : lecture de moins de 5 s.
        let p = list_policy(true, true);
        assert!(p.fresh);
        assert_eq!(p.ttl, LIST_FRESH_TTL);
    }

    #[test]
    fn projects_fingerprint_changes_with_projects() {
        let a = projects_fingerprint([("p1", Path::new("/a"))].into_iter());
        let b =
            projects_fingerprint([("p1", Path::new("/a")), ("p2", Path::new("/b"))].into_iter());
        assert_ne!(a, b);
        assert_eq!(
            a,
            projects_fingerprint([("p1", Path::new("/a"))].into_iter())
        );
    }

    #[test]
    fn stack_lookup_reads_light_fields_only() {
        let args = stack_list_args();
        let fields = args.last().unwrap();
        assert!(!fields.contains("statusCheckRollup"));
        assert!(fields.contains("headRefName") && fields.contains("baseRefName"));
    }
    use serde_json::json;

    #[test]
    fn list_entry_has_mobile_fields() {
        let v = json!({"number": 43, "title": "Fix Safari", "state": "OPEN", "author": {"login": "ana"},
            "headRefName": "fix/safari", "baseRefName": "main", "url": "https://forge.local/acme/onepass/pull/43",
            "isDraft": false, "reviewDecision": "CHANGES_REQUESTED", "additions": 64, "deletions": 12,
            "createdAt": "c", "updatedAt": "u", "mergeable": "CONFLICTING",
            "labels": [{"name": "bug", "color": "d73a4a"}, {"name": "x", "color": ""}],
            "statusCheckRollup": [{"name": "ci", "status": "COMPLETED", "conclusion": "FAILURE"}],
            "reviewRequests": [{"login": "bob"}]});
        let e = parse_entry(&v, "p1", "OnePass", Some("bob"));
        assert_eq!(e.host, "forge.local");
        assert_eq!(e.repository, "acme/onepass");
        assert_eq!(e.state, "open");
        assert_eq!(e.mergeability, "conflicting");
        assert_eq!(e.review_decision.as_deref(), Some("changes-requested"));
        assert_eq!(e.checks_state.as_deref(), Some("failing"));
        assert!(e.viewer_review_requested);
        assert_eq!(e.labels[0].color.as_deref(), Some("d73a4a"));
        assert_eq!(e.labels[1].color, None);
        assert!(!parse_entry(&v, "p1", "OnePass", Some("ana")).viewer_review_requested);
    }

    #[test]
    fn stacks_follow_base_and_head_branches() {
        let rows = vec![
            (42, "feat/passkeys".to_string(), "main".to_string(), true),
            (
                44,
                "feat/passkeys-ui".to_string(),
                "feat/passkeys".to_string(),
                true,
            ),
            (
                45,
                "feat/passkeys-docs".to_string(),
                "feat/passkeys-ui".to_string(),
                true,
            ),
            (41, "fix/csv".to_string(), "main".to_string(), true),
            (43, "main".to_string(), "main".to_string(), true),
            (30, "old".to_string(), "feat/passkeys".to_string(), false),
        ];
        let c = stack_chains(&rows);
        assert_eq!(c[&44].0, vec![42, 44, 45]);
        assert_eq!(c[&42].1, "main");
        assert!(!c.contains_key(&41));
        assert!(!c.contains_key(&43));
        assert!(!c.contains_key(&30));
        let mut entries: Vec<MobilePrEntry> = rows
            .iter()
            .filter(|r| r.3)
            .map(|r| parse_entry(&json!({"number": r.0, "headRefName": r.1, "baseRefName": r.2, "state": "OPEN"}), "p", "P", None))
            .collect();
        apply_stacks(&mut entries);
        let s44 = entries
            .iter()
            .find(|e| e.number == 44)
            .unwrap()
            .stack
            .clone()
            .unwrap();
        assert_eq!((s44.position, s44.size, s44.number), (2, 3, 45));
        assert!(
            entries
                .iter()
                .find(|e| e.number == 41)
                .unwrap()
                .stack
                .is_none()
        );
    }

    #[test]
    fn checks_map_to_mobile_statuses() {
        assert_eq!(mobile_check_status("COMPLETED", Some("SUCCESS")), "success");
        assert_eq!(mobile_check_status("COMPLETED", Some("FAILURE")), "failure");
        assert_eq!(
            mobile_check_status("COMPLETED", Some("ACTION_REQUIRED")),
            "action-required"
        );
        assert_eq!(mobile_check_status("IN_PROGRESS", None), "pending");
        assert_eq!(mobile_check_status("COMPLETED", Some("SKIPPED")), "skipped");
        assert_eq!(
            mobile_check_status("COMPLETED", Some("CANCELLED")),
            "cancelled"
        );
        assert_eq!(mobile_check_status("SUCCESS", None), "success");
        let v = json!({"statusCheckRollup": [{"name": "lint", "status": "IN_PROGRESS", "conclusion": null, "detailsUrl": "u"}]});
        assert_eq!(
            mobile_checks(&v)[0],
            MobileCheck {
                name: "lint".into(),
                status: "pending".into(),
                description: None,
                url: Some("u".into())
            }
        );
    }

    #[test]
    fn reviewer_candidates_include_teams() {
        let users = serde_json::json!([{"login": "ana"}, {"login": "bob"}]);
        let teams = serde_json::json!([{"slug": "ios", "name": "iOS team"}]);
        let c = reviewer_candidates("acme", &users, Some(&teams));
        assert_eq!(c.len(), 3);
        assert_eq!(
            c[2],
            ReviewerCandidate {
                id: "acme/ios".into(),
                login: "ios".into(),
                name: Some("iOS team".into()),
                kind: "team".into()
            }
        );
        assert!(listing_refused(
            "HTTP 403: Must have push access to view repository collaborators"
        ));
        assert!(!listing_refused("HTTP 502: Bad Gateway"));
        assert!(reviewers_args(1, &["acme/ios".into()], &[]).is_ok());
    }

    #[test]
    fn write_args_are_validated() {
        let a = reviewers_args(7, &["bob".into()], &["cy".into()]).unwrap();
        assert_eq!(
            a,
            vec![
                "pr",
                "edit",
                "7",
                "--add-reviewer=bob",
                "--remove-reviewer=cy"
            ]
        );
        assert!(reviewers_args(7, &[], &[]).is_err());
        assert!(reviewers_args(7, &["bob;rm".into()], &[]).is_err());
        assert!(
            dequeue_args("PR_kwDO1=")
                .unwrap()
                .last()
                .unwrap()
                .contains("dequeuePullRequest")
        );
        assert!(dequeue_args("x y").is_err());
        assert_eq!(list_args("bogus", 5)[3], "open");
        assert_eq!(
            repo_from_url("https://github.com/o/r/pull/1"),
            ("github.com".into(), "o/r".into())
        );
    }
}
