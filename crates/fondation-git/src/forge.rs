//! Vues détail PR / issue via la CLI `gh`.
//!
//! Les commandes sont construites par des fonctions pures (`GhAction::args`, `*_view_args`)
//! et testées sans réseau ; seul `run_gh` lance réellement `gh`.

use std::path::Path;
use std::process::Command;

use fondation_protocol::{DiffFile, PrCheckRun};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{GitError, parse_unified_diff};

// ── Modèles ──

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ForgeLabel {
    pub name: String,
    /// Couleur hexadécimale sans `#` (ex. "d73a4a"), vide si inconnue.
    pub color: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PrReviewer {
    pub login: String,
    /// APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED ou PENDING (relecture demandée).
    pub state: String,
    /// Relecture faite sur un commit antérieur à la tête.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub outdated: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PrFileStat {
    pub path: String,
    pub additions: u32,
    pub deletions: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ForgeComment {
    pub author: String,
    pub body: String,
    pub created_at: String,
    pub url: Option<String>,
    /// Note interne du tracker ; jamais vrai sur GitHub.
    #[serde(default)]
    pub internal: bool,
}

/// Entrée de l'onglet Timeline : `opened`, `commit`, `comment`, `review`, `merged`, `closed`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TimelineEntry {
    pub kind: String,
    pub author: String,
    pub at: String,
    /// Corps du commentaire / de la review, ou titre du commit.
    pub text: String,
    /// État de review (APPROVED…) ou SHA court du commit.
    pub detail: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PrFullDetail {
    pub number: u64,
    pub title: String,
    pub state: String,
    pub body: String,
    pub author: String,
    pub head_ref: String,
    pub base_ref: String,
    pub url: String,
    pub is_draft: bool,
    pub review_decision: Option<String>,
    pub additions: u32,
    pub deletions: u32,
    pub changed_files: u32,
    pub created_at: String,
    pub updated_at: String,
    pub merged_at: Option<String>,
    pub closed_at: Option<String>,
    /// MERGEABLE, CONFLICTING ou UNKNOWN.
    pub mergeable: String,
    pub merge_state_status: String,
    pub labels: Vec<ForgeLabel>,
    pub reviewers: Vec<PrReviewer>,
    pub checks: Vec<PrCheckRun>,
    pub comments: Vec<ForgeComment>,
    pub files: Vec<PrFileStat>,
    pub timeline: Vec<TimelineEntry>,
    /// "Copy checkout command".
    pub checkout_command: String,
    /// Tête (`headRefOid`) affichée : renvoyée par le client pour une fusion gardée.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub head_oid: Option<String>,
    /// Fusion automatique armée : méthode (`MERGE`, `SQUASH`, `REBASE`) de `autoMergeRequest`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_merge_method: Option<String>,
    /// `viewerPermission` du dépôt (ADMIN, MAINTAIN, WRITE, TRIAGE, READ, NONE) ; absent si inconnu.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub viewer_permission: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IssueFullDetail {
    pub number: u64,
    pub title: String,
    pub state: String,
    pub state_reason: Option<String>,
    pub body: String,
    pub author: String,
    pub url: String,
    pub labels: Vec<ForgeLabel>,
    pub assignees: Vec<String>,
    pub created_at: String,
    pub updated_at: String,
    /// IssueRouteScreen « Closed … ago » ; `None` pour une issue ouverte.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub closed_at: Option<String>,
    pub comments: Vec<ForgeComment>,
    /// Droit de triage du compte sur ce tracker (labels, assignés) ; `None` si inconnu.
    #[serde(default)]
    pub viewer_can_triage: Option<bool>,
    /// Audiences de commentaire que le tracker accepte (`internal`, `public`) ; vide sur GitHub.
    #[serde(default)]
    pub comment_audiences: Vec<String>,
    /// Le compte peut commenter ; `None` si inconnu.
    #[serde(default)]
    pub viewer_can_comment: Option<bool>,
    /// Le tracker n'a pas rendu les commentaires.
    #[serde(default)]
    pub comments_unavailable: bool,
    /// Commentaires plus anciens que ceux renvoyés, lus par page.
    #[serde(default)]
    pub older_comments: u64,
}

/// Page de commentaires plus anciens : `comments` dans l'ordre, `older` = ceux d'avant encore.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IssueCommentsPage {
    pub comments: Vec<ForgeComment>,
    pub older: u64,
}

/// Personne assignable sur le dépôt.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ForgePerson {
    pub login: String,
    #[serde(default)]
    pub name: Option<String>,
}

/// Nombre de commentaires du détail ; les plus anciens se lisent par page de cette taille.
pub const ISSUE_COMMENT_PAGE: usize = 30;

// ── Construction des commandes ──

pub const PR_VIEW_FIELDS: &str = "number,title,state,body,author,headRefName,baseRefName,url,isDraft,reviewDecision,additions,deletions,changedFiles,createdAt,updatedAt,mergedAt,closedAt,mergeable,mergeStateStatus,labels,reviewRequests,latestReviews,reviews,statusCheckRollup,comments,files,commits,headRefOid,autoMergeRequest";
pub const ISSUE_VIEW_FIELDS: &str = "number,title,state,stateReason,body,author,url,labels,assignees,createdAt,updatedAt,closedAt,comments";

pub fn pr_view_args(number: u64) -> Vec<String> {
    vec![
        "pr".into(),
        "view".into(),
        number.to_string(),
        "--json".into(),
        PR_VIEW_FIELDS.into(),
    ]
}

pub fn pr_diff_args(number: u64) -> Vec<String> {
    vec![
        "pr".into(),
        "diff".into(),
        number.to_string(),
        "--color=never".into(),
    ]
}

pub fn issue_view_args(number: u64) -> Vec<String> {
    vec![
        "issue".into(),
        "view".into(),
        number.to_string(),
        "--json".into(),
        ISSUE_VIEW_FIELDS.into(),
    ]
}

pub fn label_list_args() -> Vec<String> {
    ["label", "list", "--limit", "200", "--json", "name,color"]
        .iter()
        .map(|s| s.to_string())
        .collect()
}

pub fn checkout_command(number: u64) -> String {
    format!("gh pr checkout {number}")
}

/// Action d'écriture (GitHub ou dépôt local pour `Checkout`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum GhAction {
    /// Merge now : `merge` | `squash` | `rebase`.
    PrMerge {
        number: u64,
        method: String,
        #[serde(default)]
        delete_branch: bool,
        /// Tête affichée quand l'utilisateur a confirmé (headRefOid). Obligatoire : sans elle,
        /// ou si la PR a bougé depuis, la fusion est refusée (409) et `gh` n'est pas lancé.
        #[serde(default)]
        expected_head_sha: Option<String>,
    },
    PrClose {
        number: u64,
        #[serde(default)]
        comment: Option<String>,
    },
    PrReopen {
        number: u64,
    },
    PrReady {
        number: u64,
    },
    PrConvertToDraft {
        number: u64,
    },
    PrComment {
        number: u64,
        body: String,
    },
    /// `event` : `comment` | `approve` | `request_changes`.
    /// Avec `comments` (brouillons de commentaires de ligne), la revue part en un seul appel
    /// REST `POST repos/{owner}/{repo}/pulls/N/reviews` avec ses commentaires
    /// (`GitHubPullRequestApi.submitReview` / `buildReviewSubmission`).
    PrReview {
        number: u64,
        event: String,
        #[serde(default)]
        body: String,
        #[serde(default)]
        comments: Vec<ReviewLineComment>,
        /// Tête relue par l'auteur (`commit_id` de la revue) : les commentaires y sont épinglés.
        #[serde(default)]
        expected_head_sha: Option<String>,
    },
    PrEditTitle {
        number: u64,
        title: String,
    },
    /// Edit description.
    PrEditBody {
        number: u64,
        body: String,
    },
    /// Enable/Disable auto-merge (`gh pr merge --auto` / `--disable-auto`).
    PrAutoMerge {
        number: u64,
        #[serde(default)]
        method: String,
        enable: bool,
        /// Tête affichée (optionnelle) : épinglée par `--match-head-commit`.
        #[serde(default)]
        expected_head_sha: Option<String>,
    },
    /// Base branch : Update branch / Update with rebase.
    PrUpdateBranch {
        number: u64,
        #[serde(default)]
        rebase: bool,
        /// Tête affichée : obligatoire. La mutation GraphQL `updatePullRequestBranch` reçoit
        /// `expectedHeadOid` et la mise à jour est refusée (409) si la PR a bougé.
        #[serde(default)]
        expected_head_sha: Option<String>,
    },
    /// Labels et reviewers (Change labels, Request a review).
    PrEditMeta {
        number: u64,
        #[serde(default)]
        add_labels: Vec<String>,
        #[serde(default)]
        remove_labels: Vec<String>,
        #[serde(default)]
        add_reviewers: Vec<String>,
        /// « take back the review request » (`--remove-reviewer`).
        #[serde(default)]
        remove_reviewers: Vec<String>,
    },
    /// Check out dans le dépôt du projet (pas de worktree).
    PrCheckout {
        number: u64,
    },
    /// "Approve workflows to run" : approuve un run Actions en attente (`action_required`).
    PrApproveWorkflow {
        number: u64,
        run_id: u64,
    },
    /// "Allow edits from maintainers" (champ `maintainer_can_modify`).
    PrMaintainerEdits {
        number: u64,
        allow: bool,
    },
    /// "Revert changes" d'une PR fusionnée (`gh pr revert`, ouvre une PR de retour arrière).
    PrRevert {
        number: u64,
    },
    /// "Delete branch" : supprime la branche de tête sur le dépôt distant.
    PrDeleteBranch {
        number: u64,
        branch: String,
    },
    IssueClose {
        number: u64,
        /// `completed` | `not planned`.
        #[serde(default)]
        reason: Option<String>,
    },
    IssueReopen {
        number: u64,
    },
    IssueComment {
        number: u64,
        body: String,
        /// Audience "internal" (Internal note) sur un tracker qui en a ; absent : réponse publique.
        #[serde(default)]
        internal: bool,
    },
    IssueEditTitle {
        number: u64,
        title: String,
    },
    IssueEditLabels {
        number: u64,
        #[serde(default)]
        add: Vec<String>,
        #[serde(default)]
        remove: Vec<String>,
    },
    IssueEditBody {
        number: u64,
        body: String,
    },
    IssueEditAssignees {
        number: u64,
        #[serde(default)]
        add: Vec<String>,
        #[serde(default)]
        remove: Vec<String>,
    },
}

fn non_empty(field: &str, v: &str) -> Result<(), GitError> {
    if v.trim().is_empty() {
        Err(GitError::Forge(format!("{field} must not be empty")))
    } else {
        Ok(())
    }
}

fn label_list(v: &[String]) -> Result<String, GitError> {
    for l in v {
        if l.trim().is_empty() || l.contains(',') {
            return Err(GitError::Forge(format!("invalid label: {l:?}")));
        }
    }
    Ok(v.iter().map(|l| l.trim()).collect::<Vec<_>>().join(","))
}

impl GhAction {
    pub fn number(&self) -> u64 {
        match self {
            GhAction::PrMerge { number, .. }
            | GhAction::PrClose { number, .. }
            | GhAction::PrReopen { number }
            | GhAction::PrReady { number }
            | GhAction::PrConvertToDraft { number }
            | GhAction::PrComment { number, .. }
            | GhAction::PrReview { number, .. }
            | GhAction::PrEditTitle { number, .. }
            | GhAction::PrEditBody { number, .. }
            | GhAction::PrAutoMerge { number, .. }
            | GhAction::PrUpdateBranch { number, .. }
            | GhAction::PrEditMeta { number, .. }
            | GhAction::IssueEditBody { number, .. }
            | GhAction::IssueEditAssignees { number, .. }
            | GhAction::PrCheckout { number }
            | GhAction::PrApproveWorkflow { number, .. }
            | GhAction::PrMaintainerEdits { number, .. }
            | GhAction::PrRevert { number }
            | GhAction::PrDeleteBranch { number, .. }
            | GhAction::IssueClose { number, .. }
            | GhAction::IssueReopen { number }
            | GhAction::IssueComment { number, .. }
            | GhAction::IssueEditTitle { number, .. }
            | GhAction::IssueEditLabels { number, .. } => *number,
        }
    }

    pub fn is_pull_request(&self) -> bool {
        !matches!(
            self,
            GhAction::IssueClose { .. }
                | GhAction::IssueReopen { .. }
                | GhAction::IssueComment { .. }
                | GhAction::IssueEditTitle { .. }
                | GhAction::IssueEditLabels { .. }
                | GhAction::IssueEditBody { .. }
                | GhAction::IssueEditAssignees { .. }
        )
    }

    /// Arguments `gh` (sans le programme). Les valeurs libres passent en `--flag=valeur`
    /// pour qu'un texte commençant par `-` ne soit jamais lu comme une option.
    pub fn args(&self) -> Result<Vec<String>, GitError> {
        let n = self.number().to_string();
        let s = |x: &str| x.to_string();
        Ok(match self {
            GhAction::PrMerge {
                method,
                delete_branch,
                expected_head_sha,
                ..
            } => {
                let flag = match method.as_str() {
                    "merge" => "--merge",
                    "squash" => "--squash",
                    "rebase" => "--rebase",
                    other => return Err(GitError::Forge(format!("unknown merge method: {other}"))),
                };
                let head = merge_expected_head(expected_head_sha.as_deref())?;
                let mut a = vec![s("pr"), s("merge"), n, s(flag)];
                if *delete_branch {
                    a.push(s("--delete-branch"));
                }
                // gh refuse lui-même la fusion si la tête a bougé entre la vérification et l'appel.
                a.push(s("--match-head-commit"));
                a.push(head);
                a
            }
            GhAction::PrClose { comment, .. } => {
                let mut a = vec![s("pr"), s("close"), n];
                if let Some(c) = comment.as_deref().filter(|c| !c.trim().is_empty()) {
                    a.push(format!("--comment={c}"));
                }
                a
            }
            GhAction::PrReopen { .. } => vec![s("pr"), s("reopen"), n],
            GhAction::PrReady { .. } => vec![s("pr"), s("ready"), n],
            GhAction::PrConvertToDraft { .. } => vec![s("pr"), s("ready"), n, s("--undo")],
            GhAction::PrComment { body, .. } => {
                non_empty("body", body)?;
                vec![s("pr"), s("comment"), n, format!("--body={body}")]
            }
            GhAction::PrReview {
                event,
                body,
                comments,
                expected_head_sha,
                number,
            } if !comments.is_empty() => review_with_comments_args(
                *number,
                event,
                body,
                comments,
                expected_head_sha.as_deref(),
            )?,
            GhAction::PrReview { event, body, .. } => {
                let flag = match event.as_str() {
                    "approve" => "--approve",
                    "request_changes" => "--request-changes",
                    "comment" => "--comment",
                    other => return Err(GitError::Forge(format!("unknown review event: {other}"))),
                };
                if event != "approve" {
                    non_empty("body", body)?;
                }
                let mut a = vec![s("pr"), s("review"), n, s(flag)];
                if !body.trim().is_empty() {
                    a.push(format!("--body={body}"));
                }
                a
            }
            GhAction::PrEditTitle { title, .. } => {
                non_empty("title", title)?;
                vec![s("pr"), s("edit"), n, format!("--title={}", title.trim())]
            }
            GhAction::PrEditBody { body, .. } => {
                vec![s("pr"), s("edit"), n, format!("--body={body}")]
            }
            GhAction::PrAutoMerge {
                method,
                enable,
                expected_head_sha,
                ..
            } => {
                if *enable {
                    let flag = match method.as_str() {
                        "merge" => "--merge",
                        "squash" | "" => "--squash",
                        "rebase" => "--rebase",
                        other => {
                            return Err(GitError::Forge(format!("unknown merge method: {other}")));
                        }
                    };
                    let mut a = vec![s("pr"), s("merge"), n, s("--auto"), s(flag)];
                    if expected_head_sha
                        .as_deref()
                        .is_some_and(|h| !h.trim().is_empty())
                    {
                        a.push(s("--match-head-commit"));
                        a.push(merge_expected_head(expected_head_sha.as_deref())?);
                    }
                    a
                } else {
                    vec![s("pr"), s("merge"), n, s("--disable-auto")]
                }
            }
            GhAction::PrUpdateBranch {
                rebase,
                expected_head_sha,
                ..
            } => {
                // Commande montrée en dry_run : l'id de nœud est lu au moment de l'appel réel.
                let head = merge_expected_head(expected_head_sha.as_deref())?;
                update_branch_args("<node id>", &head, *rebase)
            }
            GhAction::PrEditMeta {
                add_labels,
                remove_labels,
                add_reviewers,
                remove_reviewers,
                ..
            } => {
                if add_labels.is_empty()
                    && remove_labels.is_empty()
                    && add_reviewers.is_empty()
                    && remove_reviewers.is_empty()
                {
                    return Err(GitError::Forge("no change".into()));
                }
                let mut a = vec![s("pr"), s("edit"), n];
                if !add_labels.is_empty() {
                    a.push(format!("--add-label={}", label_list(add_labels)?));
                }
                if !remove_labels.is_empty() {
                    a.push(format!("--remove-label={}", label_list(remove_labels)?));
                }
                if !add_reviewers.is_empty() {
                    a.push(format!("--add-reviewer={}", label_list(add_reviewers)?));
                }
                if !remove_reviewers.is_empty() {
                    a.push(format!(
                        "--remove-reviewer={}",
                        label_list(remove_reviewers)?
                    ));
                }
                a
            }
            GhAction::IssueEditBody { body, .. } => {
                vec![s("issue"), s("edit"), n, format!("--body={body}")]
            }
            GhAction::IssueEditAssignees { add, remove, .. } => {
                if add.is_empty() && remove.is_empty() {
                    return Err(GitError::Forge("no assignee change".into()));
                }
                let mut a = vec![s("issue"), s("edit"), n];
                if !add.is_empty() {
                    a.push(format!("--add-assignee={}", label_list(add)?));
                }
                if !remove.is_empty() {
                    a.push(format!("--remove-assignee={}", label_list(remove)?));
                }
                a
            }
            GhAction::PrCheckout { .. } => vec![s("pr"), s("checkout"), n],
            GhAction::PrApproveWorkflow { run_id, .. } => vec![
                s("api"),
                s("-X"),
                s("POST"),
                format!("repos/{{owner}}/{{repo}}/actions/runs/{run_id}/approve"),
            ],
            GhAction::PrMaintainerEdits { allow, .. } => vec![
                s("api"),
                s("-X"),
                s("PATCH"),
                format!("repos/{{owner}}/{{repo}}/pulls/{n}"),
                s("-F"),
                format!("maintainer_can_modify={allow}"),
            ],
            GhAction::PrRevert { .. } => vec![s("pr"), s("revert"), n],
            GhAction::PrDeleteBranch { branch, .. } => {
                let b = branch.trim();
                let ok = !b.is_empty()
                    && !b.starts_with('-')
                    && !b.contains("..")
                    && b.chars()
                        .all(|c| c.is_ascii_alphanumeric() || "/._-".contains(c));
                if !ok {
                    return Err(GitError::Forge(format!("invalid branch name: {branch:?}")));
                }
                vec![
                    s("api"),
                    s("-X"),
                    s("DELETE"),
                    format!("repos/{{owner}}/{{repo}}/git/refs/heads/{b}"),
                ]
            }
            GhAction::IssueClose { reason, .. } => {
                let mut a = vec![s("issue"), s("close"), n];
                match reason.as_deref() {
                    None | Some("") => {}
                    Some(r @ ("completed" | "not planned")) => a.push(format!("--reason={r}")),
                    Some(other) => {
                        return Err(GitError::Forge(format!("unknown close reason: {other}")));
                    }
                }
                a
            }
            GhAction::IssueReopen { .. } => vec![s("issue"), s("reopen"), n],
            GhAction::IssueComment { body, internal, .. } => {
                non_empty("body", body)?;
                let mut a = vec![s("issue"), s("comment"), n, format!("--body={body}")];
                if *internal {
                    a.push(s("--internal"));
                }
                a
            }
            GhAction::IssueEditTitle { title, .. } => {
                non_empty("title", title)?;
                vec![
                    s("issue"),
                    s("edit"),
                    n,
                    format!("--title={}", title.trim()),
                ]
            }
            GhAction::IssueEditLabels { add, remove, .. } => {
                if add.is_empty() && remove.is_empty() {
                    return Err(GitError::Forge("no label change".into()));
                }
                let mut a = vec![s("issue"), s("edit"), n];
                if !add.is_empty() {
                    a.push(format!("--add-label={}", label_list(add)?));
                }
                if !remove.is_empty() {
                    a.push(format!("--remove-label={}", label_list(remove)?));
                }
                a
            }
        })
    }
}

// ── Garde de fusion ──

/// Commentaire de ligne en attente, envoyé avec la revue (champ `comments[]` de l'API GitHub).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReviewLineComment {
    pub path: String,
    /// Ligne dans le fichier (nouvelle version pour `RIGHT`, ancienne pour `LEFT`).
    pub line: u32,
    /// `RIGHT` (ajout ou contexte) | `LEFT` (ligne supprimée).
    #[serde(default = "default_review_side")]
    pub side: String,
    pub body: String,
    /// Début d'une plage multi-lignes (même côté).
    #[serde(default)]
    pub start_line: Option<u32>,
}

fn default_review_side() -> String {
    "RIGHT".into()
}

/// Nombre maximal de commentaires de ligne dans une revue.
pub const MAX_REVIEW_COMMENTS: usize = 100;

/// `gh api -X POST repos/{owner}/{repo}/pulls/N/reviews` avec `event`, `body`, `commit_id` et
/// `comments[]` (champs `-f` texte brut, `-F` entiers). Les placeholders `{owner}/{repo}` sont
/// résolus par `gh` depuis le dépôt du projet.
pub fn review_with_comments_args(
    number: u64,
    event: &str,
    body: &str,
    comments: &[ReviewLineComment],
    expected_head_sha: Option<&str>,
) -> Result<Vec<String>, GitError> {
    let ev = match event {
        "approve" => "APPROVE",
        "request_changes" => "REQUEST_CHANGES",
        "comment" => "COMMENT",
        other => return Err(GitError::Forge(format!("unknown review event: {other}"))),
    };
    if comments.len() > MAX_REVIEW_COMMENTS {
        return Err(GitError::Forge(format!(
            "too many line comments (max {MAX_REVIEW_COMMENTS})"
        )));
    }
    let mut a: Vec<String> = vec![
        "api".into(),
        "-X".into(),
        "POST".into(),
        format!("repos/{{owner}}/{{repo}}/pulls/{number}/reviews"),
        "-f".into(),
        format!("event={ev}"),
    ];
    if !body.trim().is_empty() {
        a.push("-f".into());
        a.push(format!("body={body}"));
    }
    if let Some(h) = expected_head_sha.map(str::trim).filter(|h| !h.is_empty()) {
        if h.len() < 7 || h.len() > 64 || !h.chars().all(|c| c.is_ascii_hexdigit()) {
            return Err(GitError::Forge("invalid head commit".into()));
        }
        a.push("-f".into());
        a.push(format!("commit_id={h}"));
    }
    for c in comments {
        let path = c.path.trim();
        if path.is_empty() || path.chars().any(char::is_control) {
            return Err(GitError::Forge(format!(
                "invalid comment path: {:?}",
                c.path
            )));
        }
        if c.line == 0 {
            return Err(GitError::Forge("invalid comment line".into()));
        }
        let side = match c.side.to_ascii_uppercase().as_str() {
            "RIGHT" => "RIGHT",
            "LEFT" => "LEFT",
            other => return Err(GitError::Forge(format!("invalid comment side: {other}"))),
        };
        non_empty("comment body", &c.body)?;
        a.push("-f".into());
        a.push(format!("comments[][path]={path}"));
        if let Some(start) = c.start_line.filter(|s| *s > 0 && *s < c.line) {
            a.push("-F".into());
            a.push(format!("comments[][start_line]={start}"));
            a.push("-f".into());
            a.push(format!("comments[][start_side]={side}"));
        }
        a.push("-F".into());
        a.push(format!("comments[][line]={}", c.line));
        a.push("-f".into());
        a.push(format!("comments[][side]={side}"));
        a.push("-f".into());
        a.push(format!("comments[][body]={}", c.body));
    }
    Ok(a)
}

/// Message (PullRequestMergeControls) quand la PR a changé depuis l'affichage.
pub const MERGE_HEAD_CHANGED: &str = "The pull request changed. Refresh before merging.";
/// Même refus pour « Update branch ».
pub const UPDATE_HEAD_CHANGED: &str =
    "The pull request changed. Refresh before updating the branch.";

/// Valide la tête attendue d'une fusion : présente et en hexadécimal (7 à 64 caractères).
pub fn merge_expected_head(expected: Option<&str>) -> Result<String, GitError> {
    let h = expected.map(str::trim).unwrap_or("");
    if h.len() < 7 || h.len() > 64 || !h.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(GitError::Conflict(MERGE_HEAD_CHANGED.into()));
    }
    Ok(h.to_string())
}

/// Tête actuelle (`headRefOid`) de la PR, lue par `gh pr view`.
pub fn current_head_oid(program: &Path, root: &Path, number: u64) -> Result<String, GitError> {
    let args = vec![
        "pr".to_string(),
        "view".into(),
        number.to_string(),
        "--json".into(),
        "headRefOid".into(),
    ];
    let raw = run_gh(program, root, &args)?;
    let v: Value = serde_json::from_str(raw.trim()).map_err(|e| GitError::Forge(e.to_string()))?;
    v.get("headRefOid")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .ok_or_else(|| GitError::Forge("pull request head unavailable".into()))
}

/// Vérifie qu'une fusion vise encore la tête affichée. Refus (Conflict) si la tête manque,
/// est invalide ou ne correspond plus : dans ce cas aucun `gh pr merge` n'est lancé.
pub fn check_merge_head(
    program: &Path,
    root: &Path,
    number: u64,
    expected: Option<&str>,
) -> Result<(), GitError> {
    let want = merge_expected_head(expected)?;
    let now = current_head_oid(program, root, number)?;
    if !now.eq_ignore_ascii_case(&want) {
        return Err(GitError::Conflict(MERGE_HEAD_CHANGED.into()));
    }
    Ok(())
}

/// Mutation GraphQL `updatePullRequestBranch` épinglée sur la tête attendue.
pub fn update_branch_args(node_id: &str, head: &str, rebase: bool) -> Vec<String> {
    vec![
        "api".into(),
        "graphql".into(),
        "-f".into(),
        format!("id={node_id}"),
        "-f".into(),
        format!("oid={head}"),
        "-f".into(),
        format!("method={}", if rebase { "REBASE" } else { "MERGE" }),
        "-f".into(),
        "query=mutation($id: ID!, $oid: GitObjectID!, $method: PullRequestBranchUpdateMethod) { updatePullRequestBranch(input: {pullRequestId: $id, expectedHeadOid: $oid, updateMethod: $method}) { pullRequest { number } } }".into(),
    ]
}

/// « Update branch » gardé : lit id et tête, refuse si la tête a changé, puis lance la
/// mutation avec `expectedHeadOid`.
pub fn guarded_update_branch(
    program: &Path,
    root: &Path,
    number: u64,
    rebase: bool,
    expected: Option<&str>,
) -> Result<String, GitError> {
    let want = merge_expected_head(expected)?;
    let args = vec![
        "pr".to_string(),
        "view".into(),
        number.to_string(),
        "--json".into(),
        "id,headRefOid".into(),
    ];
    let raw = run_gh(program, root, &args)?;
    let v: Value = serde_json::from_str(raw.trim()).map_err(|e| GitError::Forge(e.to_string()))?;
    let now = v.get("headRefOid").and_then(Value::as_str).unwrap_or("");
    if now.is_empty() || !now.eq_ignore_ascii_case(&want) {
        return Err(GitError::Conflict(UPDATE_HEAD_CHANGED.into()));
    }
    let id = v
        .get("id")
        .and_then(Value::as_str)
        .filter(|id| {
            !id.is_empty()
                && id
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || "-_=".contains(c))
        })
        .ok_or_else(|| GitError::Forge("pull request id unavailable".into()))?;
    run_gh(program, root, &update_branch_args(id, &want, rebase)).map(|o| o.trim().to_string())
}

/// Fusion gardée : vérifie la tête puis lance `gh pr merge ... --match-head-commit <sha>`.
pub fn guarded_merge(
    program: &Path,
    root: &Path,
    number: u64,
    method: &str,
    delete_branch: bool,
    expected: Option<&str>,
) -> Result<String, GitError> {
    let action = GhAction::PrMerge {
        number,
        method: method.to_string(),
        delete_branch,
        expected_head_sha: expected.map(str::to_string),
    };
    let args = action.args()?;
    check_merge_head(program, root, number, expected)?;
    run_gh(program, root, &args).map(|o| o.trim().to_string())
}

// ── Exécution ──

/// Lance `program` (le binaire `gh`) dans `root` et renvoie stdout.
/// Jeton GitHub que `gh` reçoit pour un dépôt (app GitHub de Fondation, posé par le démon).
pub type GhTokenProvider = fn(&Path) -> Option<String>;

static GH_TOKEN_PROVIDER: std::sync::OnceLock<GhTokenProvider> = std::sync::OnceLock::new();

/// Enregistre le fournisseur de jeton de `gh` (une seule fois, au démarrage du démon).
pub fn set_gh_token_provider(provider: GhTokenProvider) {
    let _ = GH_TOKEN_PROVIDER.set(provider);
}

pub fn run_gh(program: &Path, root: &Path, args: &[String]) -> Result<String, GitError> {
    let mut cmd = Command::new(program);
    cmd.current_dir(root)
        .args(args)
        .env("GH_PROMPT_DISABLED", "1");
    // Dépôt couvert par une installation de l'app GitHub : quota de l'app.
    if let Some(token) = GH_TOKEN_PROVIDER.get().and_then(|f| f(root)) {
        cmd.env("GH_TOKEN", token);
    }
    // `gh pr checkout` appelle git : le dossier du binaire gh contient souvent git aussi.
    if let Some(dir) = program.parent().filter(|d| !d.as_os_str().is_empty()) {
        let path = std::env::var("PATH").unwrap_or_default();
        cmd.env("PATH", format!("{}:{path}", dir.display()));
    }
    let out = cmd.output().map_err(|e| GitError::Forge(e.to_string()))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(GitError::Forge(if err.is_empty() {
            format!("gh exited with {}", out.status)
        } else {
            err
        }));
    }
    Ok(String::from_utf8_lossy(&out.stdout).to_string())
}

pub fn fetch_pr_detail(program: &Path, root: &Path, number: u64) -> Result<PrFullDetail, GitError> {
    let raw = run_gh(program, root, &pr_view_args(number))?;
    let v: Value = serde_json::from_str(&raw).map_err(|e| GitError::Forge(e.to_string()))?;
    let mut d = parse_pr_detail(&v);
    // Droit sur le dépôt (labels : TRIAGE, reviewers : WRITE) ; inconnu si la lecture échoue.
    d.viewer_permission = run_gh(
        program,
        root,
        &[
            "repo".into(),
            "view".into(),
            "--json".into(),
            "viewerPermission".into(),
        ],
    )
    .ok()
    .and_then(|r| serde_json::from_str::<Value>(&r).ok())
    .and_then(|p| {
        p.get("viewerPermission")
            .and_then(Value::as_str)
            .map(String::from)
    });
    Ok(d)
}

pub fn fetch_pr_diff(program: &Path, root: &Path, number: u64) -> Result<Vec<DiffFile>, GitError> {
    let raw = run_gh(program, root, &pr_diff_args(number))?;
    Ok(parse_unified_diff(&raw))
}

/// Page de fichiers modifiés (`getPullRequestDiff` GitHub : diff complet s'il tient en
/// 8 Mio, sinon `pulls/N/files?per_page=30&page=K`, page suivante tant qu'une page est pleine).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrDiffPage {
    pub files: Vec<DiffFile>,
    /// Page suivante à demander (`None` : tout est chargé).
    pub next_page: Option<u32>,
}

/// Taille de page (`per_page=30`).
pub const DIFF_PAGE_SIZE: u32 = 30;
/// Au-delà, on passe à la liste paginée des fichiers (`tp = 8388608`).
pub const FULL_DIFF_MAX_BYTES: usize = 8 * 1024 * 1024;

pub fn pr_files_page_args(number: u64, page: u32) -> Vec<String> {
    vec![
        "api".into(),
        format!(
            "repos/{{owner}}/{{repo}}/pulls/{number}/files?per_page={DIFF_PAGE_SIZE}&page={page}"
        ),
    ]
}

/// Convertit une page de `GET pulls/N/files` en fichiers de diff.
pub fn parse_pr_files_page(v: &Value, page: u32) -> PrDiffPage {
    let items = v.as_array().cloned().unwrap_or_default();
    let mut files = Vec::with_capacity(items.len());
    for it in &items {
        let path = it
            .get("filename")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        if path.is_empty() {
            continue;
        }
        let status = match it
            .get("status")
            .and_then(Value::as_str)
            .unwrap_or("modified")
        {
            "added" => "added",
            "removed" => "deleted",
            "renamed" => "renamed",
            _ => "modified",
        };
        let patch = it.get("patch").and_then(Value::as_str).unwrap_or("");
        let mut f = if patch.is_empty() {
            None
        } else {
            let raw =
                format!("diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n{patch}\n");
            parse_unified_diff(&raw).into_iter().next()
        }
        .unwrap_or(DiffFile {
            path: path.clone(),
            status: String::new(),
            added: 0,
            removed: 0,
            hunks: Vec::new(),
            previous_path: None,
        });
        f.path = path;
        f.status = status.into();
        f.previous_path = it
            .get("previous_filename")
            .and_then(Value::as_str)
            .filter(|p| !p.is_empty())
            .map(str::to_string);
        f.added = it
            .get("additions")
            .and_then(Value::as_u64)
            .map(|n| n as u32)
            .unwrap_or(f.added);
        f.removed = it
            .get("deletions")
            .and_then(Value::as_u64)
            .map(|n| n as u32)
            .unwrap_or(f.removed);
        files.push(f);
    }
    let next_page = (items.len() as u32 >= DIFF_PAGE_SIZE).then_some(page + 1);
    PrDiffPage { files, next_page }
}

pub fn fetch_pr_files_page(
    program: &Path,
    root: &Path,
    number: u64,
    page: u32,
) -> Result<PrDiffPage, GitError> {
    let raw = run_gh(program, root, &pr_files_page_args(number, page.max(1)))?;
    let v: Value = serde_json::from_str(raw.trim()).map_err(|e| GitError::Forge(e.to_string()))?;
    Ok(parse_pr_files_page(&v, page.max(1)))
}

/// Sans page : diff complet (`gh pr diff`) s'il réussit et tient en 8 Mio, sinon page 1.
/// Avec page : cette page de la liste des fichiers.
pub fn fetch_pr_diff_page(
    program: &Path,
    root: &Path,
    number: u64,
    page: Option<u32>,
) -> Result<PrDiffPage, GitError> {
    if let Some(p) = page {
        return fetch_pr_files_page(program, root, number, p);
    }
    match run_gh(program, root, &pr_diff_args(number)) {
        Ok(raw) if raw.len() <= FULL_DIFF_MAX_BYTES => Ok(PrDiffPage {
            files: parse_unified_diff(&raw),
            next_page: None,
        }),
        // Diff trop gros (ou refusé par GitHub, HTTP 406) : liste paginée ; si elle échoue aussi,
        // c'est l'erreur du diff complet qui est rendue.
        Ok(_) => fetch_pr_files_page(program, root, number, 1),
        Err(e) => fetch_pr_files_page(program, root, number, 1).map_err(|_| e),
    }
}

pub fn fetch_issue_detail(
    program: &Path,
    root: &Path,
    number: u64,
) -> Result<IssueFullDetail, GitError> {
    let raw = run_gh(program, root, &issue_view_args(number))?;
    let v: Value = serde_json::from_str(&raw).map_err(|e| GitError::Forge(e.to_string()))?;
    let mut d = parse_issue_detail(&v);
    let older = d.comments.len().saturating_sub(ISSUE_COMMENT_PAGE);
    d.comments.drain(..older);
    d.older_comments = older as u64;
    // Droit de triage : une lecture de plus ; en cas d'échec, inconnu (l'app laisse essayer).
    let perm = run_gh(
        program,
        root,
        &[
            "repo".into(),
            "view".into(),
            "--json".into(),
            "viewerPermission".into(),
        ],
    )
    .ok()
    .and_then(|r| serde_json::from_str::<Value>(&r).ok())
    .and_then(|p| {
        p.get("viewerPermission")
            .and_then(Value::as_str)
            .map(String::from)
    });
    d.viewer_can_triage = perm.as_deref().and_then(can_triage);
    d.viewer_can_comment = perm.as_deref().and_then(can_comment);
    Ok(d)
}

/// Commentaires d'avant les `before` derniers déjà affichés : `limit` au plus, les plus récents d'abord
/// rendus dans l'ordre chronologique. `gh issue view` n'a pas de curseur : la page vient de la liste entière.
pub fn fetch_issue_comments(
    program: &Path,
    root: &Path,
    number: u64,
    before: usize,
    limit: usize,
) -> Result<IssueCommentsPage, GitError> {
    let args = vec![
        "issue".into(),
        "view".into(),
        number.to_string(),
        "--json".into(),
        "comments".into(),
    ];
    let raw = run_gh(program, root, &args)?;
    let v: Value = serde_json::from_str(&raw).map_err(|e| GitError::Forge(e.to_string()))?;
    if !v.get("comments").map(Value::is_array).unwrap_or(false) {
        return Err(GitError::Forge(
            "comments missing from the tracker answer".into(),
        ));
    }
    Ok(page_comments(
        parse_comments(v.get("comments")),
        before,
        limit,
    ))
}

/// Découpe pure : `all` chronologique, on saute les `before` derniers, on rend les `limit` d'avant.
pub fn page_comments(all: Vec<ForgeComment>, before: usize, limit: usize) -> IssueCommentsPage {
    let end = all.len().saturating_sub(before);
    let start = end.saturating_sub(limit);
    IssueCommentsPage {
        comments: all[start..end].to_vec(),
        older: start as u64,
    }
}

/// Personnes assignables (`gh repo view --json assignableUsers`).
pub fn fetch_assignable_users(program: &Path, root: &Path) -> Result<Vec<ForgePerson>, GitError> {
    let args = vec![
        "repo".into(),
        "view".into(),
        "--json".into(),
        "assignableUsers".into(),
    ];
    let raw = run_gh(program, root, &args)?;
    let v: Value = serde_json::from_str(&raw).map_err(|e| GitError::Forge(e.to_string()))?;
    Ok(parse_people(&v))
}

pub fn parse_people(v: &Value) -> Vec<ForgePerson> {
    arr(v, "assignableUsers")
        .iter()
        .filter_map(|p| {
            let login = p.get("login").and_then(Value::as_str)?.to_string();
            let name = p
                .get("name")
                .and_then(Value::as_str)
                .filter(|n| !n.is_empty())
                .map(String::from);
            Some(ForgePerson { login, name })
        })
        .collect()
}

/// `gh auth status` : le tracker est lisible.
pub fn gh_tracker_readable(program: &Path, root: &Path) -> bool {
    run_gh(program, root, &["auth".into(), "status".into()]).is_ok()
}

pub fn fetch_labels(program: &Path, root: &Path) -> Result<Vec<ForgeLabel>, GitError> {
    let raw = run_gh(program, root, &label_list_args())?;
    let v: Value = serde_json::from_str(&raw).map_err(|e| GitError::Forge(e.to_string()))?;
    Ok(parse_labels(Some(&v)))
}

// ── Parsing (pur) ──

fn st(v: &Value, key: &str) -> String {
    v.get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

fn opt(v: &Value, key: &str) -> Option<String> {
    v.get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(String::from)
}

fn login(v: &Value) -> String {
    v.pointer("/author/login")
        .or_else(|| v.get("login"))
        .and_then(Value::as_str)
        .unwrap_or("unknown")
        .to_string()
}

fn num(v: &Value, key: &str) -> u32 {
    v.get(key).and_then(Value::as_u64).unwrap_or(0) as u32
}

pub fn parse_labels(v: Option<&Value>) -> Vec<ForgeLabel> {
    v.and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|l| {
                    Some(ForgeLabel {
                        name: l.get("name")?.as_str()?.to_string(),
                        color: st(l, "color"),
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

fn parse_comments(v: Option<&Value>) -> Vec<ForgeComment> {
    v.and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .map(|c| ForgeComment {
                    author: login(c),
                    body: st(c, "body"),
                    created_at: st(c, "createdAt"),
                    url: opt(c, "url"),
                    internal: c.get("internal").and_then(Value::as_bool).unwrap_or(false),
                })
                .collect()
        })
        .unwrap_or_default()
}

fn arr<'a>(v: &'a Value, key: &str) -> &'a [Value] {
    v.get(key)
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[])
}

pub fn parse_pr_detail(v: &Value) -> PrFullDetail {
    let number = v.get("number").and_then(Value::as_u64).unwrap_or(0);

    let mut reviewers: Vec<PrReviewer> = Vec::new();
    let head_oid = v.get("headRefOid").and_then(Value::as_str).unwrap_or("");
    for r in arr(v, "latestReviews") {
        let l = login(r);
        if !reviewers.iter().any(|x| x.login == l) {
            let reviewed = r
                .pointer("/commit/oid")
                .and_then(Value::as_str)
                .unwrap_or("");
            reviewers.push(PrReviewer {
                login: l,
                state: opt(r, "state").unwrap_or_else(|| "COMMENTED".into()),
                outdated: !head_oid.is_empty() && !reviewed.is_empty() && reviewed != head_oid,
            });
        }
    }
    for r in arr(v, "reviewRequests") {
        let name = r
            .get("login")
            .or_else(|| r.get("name"))
            .or_else(|| r.get("slug"))
            .and_then(Value::as_str);
        if let Some(l) = name
            && !reviewers.iter().any(|x| x.login == l)
        {
            reviewers.push(PrReviewer {
                login: l.to_string(),
                state: "PENDING".into(),
                outdated: false,
            });
        }
    }

    let checks = arr(v, "statusCheckRollup")
        .iter()
        .map(|c| PrCheckRun {
            name: c
                .get("name")
                .or_else(|| c.get("context"))
                .and_then(Value::as_str)
                .unwrap_or("check")
                .to_string(),
            status: c
                .get("status")
                .or_else(|| c.get("state"))
                .and_then(Value::as_str)
                .unwrap_or("COMPLETED")
                .to_string(),
            conclusion: opt(c, "conclusion"),
            details_url: c
                .get("detailsUrl")
                .or_else(|| c.get("targetUrl"))
                .and_then(Value::as_str)
                .map(String::from),
        })
        .collect();

    let files = arr(v, "files")
        .iter()
        .map(|f| PrFileStat {
            path: st(f, "path"),
            additions: num(f, "additions"),
            deletions: num(f, "deletions"),
        })
        .collect();

    let comments = parse_comments(v.get("comments"));
    let author = login(v);
    let created_at = st(v, "createdAt");
    let merged_at = opt(v, "mergedAt");
    let closed_at = opt(v, "closedAt");
    let state = opt(v, "state").unwrap_or_else(|| "OPEN".into());

    let mut timeline = vec![TimelineEntry {
        kind: "opened".into(),
        author: author.clone(),
        at: created_at.clone(),
        text: String::new(),
        detail: None,
    }];
    for c in arr(v, "commits") {
        let who = c
            .get("authors")
            .and_then(Value::as_array)
            .and_then(|a| a.first())
            .and_then(|a| a.get("login").or_else(|| a.get("name")))
            .and_then(Value::as_str)
            .unwrap_or("unknown")
            .to_string();
        let oid = st(c, "oid");
        timeline.push(TimelineEntry {
            kind: "commit".into(),
            author: who,
            at: opt(c, "committedDate")
                .or_else(|| opt(c, "authoredDate"))
                .unwrap_or_default(),
            text: st(c, "messageHeadline"),
            detail: (!oid.is_empty()).then(|| oid.chars().take(7).collect()),
        });
    }
    for c in &comments {
        timeline.push(TimelineEntry {
            kind: "comment".into(),
            author: c.author.clone(),
            at: c.created_at.clone(),
            text: c.body.clone(),
            detail: None,
        });
    }
    for r in arr(v, "reviews") {
        timeline.push(TimelineEntry {
            kind: "review".into(),
            author: login(r),
            at: st(r, "submittedAt"),
            text: st(r, "body"),
            detail: opt(r, "state"),
        });
    }
    if let Some(at) = &merged_at {
        timeline.push(TimelineEntry {
            kind: "merged".into(),
            author: v
                .pointer("/mergedBy/login")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string(),
            at: at.clone(),
            text: String::new(),
            detail: None,
        });
    } else if let (Some(at), "CLOSED") = (&closed_at, state.as_str()) {
        timeline.push(TimelineEntry {
            kind: "closed".into(),
            author: String::new(),
            at: at.clone(),
            text: String::new(),
            detail: None,
        });
    }
    // Ordre chronologique ; tri stable pour garder "opened" en tête à date égale.
    timeline.sort_by(|a, b| a.at.cmp(&b.at));

    PrFullDetail {
        number,
        title: st(v, "title"),
        state,
        body: st(v, "body"),
        author,
        head_ref: st(v, "headRefName"),
        base_ref: opt(v, "baseRefName").unwrap_or_else(|| "main".into()),
        url: st(v, "url"),
        is_draft: v.get("isDraft").and_then(Value::as_bool).unwrap_or(false),
        review_decision: opt(v, "reviewDecision"),
        additions: num(v, "additions"),
        deletions: num(v, "deletions"),
        changed_files: num(v, "changedFiles"),
        created_at,
        updated_at: st(v, "updatedAt"),
        merged_at,
        closed_at,
        mergeable: opt(v, "mergeable").unwrap_or_else(|| "UNKNOWN".into()),
        merge_state_status: opt(v, "mergeStateStatus").unwrap_or_else(|| "UNKNOWN".into()),
        labels: parse_labels(v.get("labels")),
        reviewers,
        checks,
        comments,
        files,
        timeline,
        checkout_command: checkout_command(number),
        head_oid: opt(v, "headRefOid"),
        auto_merge_method: v
            .get("autoMergeRequest")
            .and_then(|a| a.get("mergeMethod"))
            .and_then(Value::as_str)
            .map(String::from),
        viewer_permission: None,
    }
}

pub fn parse_issue_detail(v: &Value) -> IssueFullDetail {
    IssueFullDetail {
        number: v.get("number").and_then(Value::as_u64).unwrap_or(0),
        title: st(v, "title"),
        state: opt(v, "state").unwrap_or_else(|| "OPEN".into()),
        state_reason: opt(v, "stateReason"),
        body: st(v, "body"),
        author: login(v),
        url: st(v, "url"),
        labels: parse_labels(v.get("labels")),
        assignees: arr(v, "assignees")
            .iter()
            .filter_map(|a| a.get("login").and_then(Value::as_str).map(String::from))
            .collect(),
        created_at: st(v, "createdAt"),
        updated_at: st(v, "updatedAt"),
        closed_at: opt(v, "closedAt").filter(|s| !s.is_empty()),
        comments: parse_comments(v.get("comments")),
        viewer_can_triage: None,
        comment_audiences: arr(v, "commentAudiences")
            .iter()
            .filter_map(|a| a.as_str().map(String::from))
            .filter(|a| a == "internal" || a == "public")
            .collect(),
        viewer_can_comment: None,
        comments_unavailable: !v.get("comments").map(Value::is_array).unwrap_or(false),
        older_comments: 0,
    }
}

/// Commenter : tout accès sauf NONE (un lecteur peut commenter sur GitHub).
pub fn can_comment(permission: &str) -> Option<bool> {
    match permission.trim().to_ascii_uppercase().as_str() {
        "ADMIN" | "MAINTAIN" | "WRITE" | "TRIAGE" | "READ" => Some(true),
        "NONE" => Some(false),
        _ => None,
    }
}

/// `viewerPermission` de `gh repo view` : TRIAGE et plus peuvent changer labels et assignés.
pub fn can_triage(permission: &str) -> Option<bool> {
    match permission.trim().to_ascii_uppercase().as_str() {
        "ADMIN" | "MAINTAIN" | "WRITE" | "TRIAGE" => Some(true),
        "READ" | "NONE" => Some(false),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn issue_comments_page_people_and_comment_access() {
        let c = |i: usize| ForgeComment {
            author: format!("u{i}"),
            body: String::new(),
            created_at: String::new(),
            url: None,
            internal: false,
        };
        let all: Vec<ForgeComment> = (0..35).map(c).collect();
        let p = page_comments(all.clone(), 30, 30);
        assert_eq!(p.comments.len(), 5);
        assert_eq!(p.comments[0].author, "u0");
        assert_eq!(p.older, 0);
        let p = page_comments(all, 10, 20);
        assert_eq!(
            (
                p.comments.first().unwrap().author.as_str(),
                p.comments.len(),
                p.older
            ),
            ("u5", 20, 5)
        );
        assert!(page_comments(vec![], 3, 30).comments.is_empty());
        let people = parse_people(
            &json!({"assignableUsers": [{"login": "ana", "name": "Ana"}, {"login": "bob", "name": ""}, {"name": "x"}]}),
        );
        assert_eq!(
            people,
            vec![
                ForgePerson {
                    login: "ana".into(),
                    name: Some("Ana".into())
                },
                ForgePerson {
                    login: "bob".into(),
                    name: None
                }
            ]
        );
        assert_eq!(can_comment("read"), Some(true));
        assert_eq!(can_comment("NONE"), Some(false));
        assert_eq!(can_comment(""), None);
        assert!(parse_issue_detail(&json!({"number": 1})).comments_unavailable);
        assert!(!parse_issue_detail(&json!({"number": 1, "comments": []})).comments_unavailable);
    }

    #[test]
    fn triage_and_audiences_are_read_from_the_tracker() {
        assert_eq!(can_triage("TRIAGE"), Some(true));
        assert_eq!(can_triage("read"), Some(false));
        assert_eq!(can_triage("??"), None);
        let d = parse_issue_detail(
            &json!({"number": 5, "commentAudiences": ["internal", "public", "x"],
            "comments": [{"author": null, "body": "n", "internal": true}, {"author": {"login": "a"}, "body": "p"}]}),
        );
        assert_eq!(d.comment_audiences, ["internal", "public"]);
        assert!(d.comments[0].internal && d.comments[0].author == "unknown");
        assert!(!d.comments[1].internal);
        let a = |j: Value| {
            serde_json::from_value::<GhAction>(j)
                .unwrap()
                .args()
                .unwrap()
        };
        assert_eq!(
            a(json!({"action":"issue_comment","number":5,"body":"hi"})),
            ["issue", "comment", "5", "--body=hi"]
        );
        assert_eq!(
            a(json!({"action":"issue_comment","number":5,"body":"hi","internal":true})),
            ["issue", "comment", "5", "--body=hi", "--internal"]
        );
    }

    #[test]
    fn action_args_are_built_without_running_gh() {
        let a = |j: Value| {
            serde_json::from_value::<GhAction>(j)
                .unwrap()
                .args()
                .unwrap()
        };
        assert_eq!(
            a(
                json!({"action":"pr_merge","number":7,"method":"squash","expected_head_sha":"0f9e8d7c6b5a"})
            ),
            [
                "pr",
                "merge",
                "7",
                "--squash",
                "--match-head-commit",
                "0f9e8d7c6b5a"
            ]
        );
        assert_eq!(
            a(
                json!({"action":"pr_merge","number":7,"method":"rebase","delete_branch":true,"expected_head_sha":"0f9e8d7c6b5a"})
            ),
            [
                "pr",
                "merge",
                "7",
                "--rebase",
                "--delete-branch",
                "--match-head-commit",
                "0f9e8d7c6b5a"
            ]
        );
        // Sans tête attendue (ou tête invalide), la fusion est refusée avant tout appel.
        for bad in [
            json!({"action":"pr_merge","number":7,"method":"squash"}),
            json!({"action":"pr_merge","number":7,"method":"squash","expected_head_sha":""}),
            json!({"action":"pr_merge","number":7,"method":"squash","expected_head_sha":"--admin"}),
        ] {
            let e = serde_json::from_value::<GhAction>(bad)
                .unwrap()
                .args()
                .unwrap_err();
            assert!(
                matches!(e, GitError::Conflict(ref m) if m == MERGE_HEAD_CHANGED),
                "{e}"
            );
        }
        assert_eq!(
            a(json!({"action":"pr_ready","number":3})),
            ["pr", "ready", "3"]
        );
        assert_eq!(
            a(json!({"action":"pr_convert_to_draft","number":3})),
            ["pr", "ready", "3", "--undo"]
        );
        assert_eq!(
            a(json!({"action":"pr_close","number":3})),
            ["pr", "close", "3"]
        );
        assert_eq!(
            a(json!({"action":"pr_review","number":3,"event":"approve"})),
            ["pr", "review", "3", "--approve"]
        );
        assert_eq!(
            a(json!({"action":"pr_review","number":3,"event":"request_changes","body":"--fix"})),
            ["pr", "review", "3", "--request-changes", "--body=--fix"]
        );
        assert_eq!(
            a(json!({"action":"pr_comment","number":3,"body":"hi"})),
            ["pr", "comment", "3", "--body=hi"]
        );
        assert_eq!(
            a(json!({"action":"pr_checkout","number":9})),
            ["pr", "checkout", "9"]
        );
        assert_eq!(
            a(json!({"action":"issue_close","number":2,"reason":"not planned"})),
            ["issue", "close", "2", "--reason=not planned"]
        );
        assert_eq!(
            a(json!({"action":"issue_edit_title","number":2,"title":"  New  "})),
            ["issue", "edit", "2", "--title=New"]
        );
        assert_eq!(
            a(json!({"action":"issue_edit_labels","number":2,"add":["bug","p1"],"remove":["wip"]})),
            [
                "issue",
                "edit",
                "2",
                "--add-label=bug,p1",
                "--remove-label=wip"
            ]
        );
    }

    #[test]
    fn invalid_actions_are_rejected() {
        let bad = |j: Value| {
            serde_json::from_value::<GhAction>(j)
                .unwrap()
                .args()
                .is_err()
        };
        assert!(bad(
            json!({"action":"pr_merge","number":1,"method":"octopus"})
        ));
        assert!(bad(
            json!({"action":"pr_review","number":1,"event":"comment","body":" "})
        ));
        assert!(bad(json!({"action":"pr_review","number":1,"event":"lgtm"})));
        assert!(bad(json!({"action":"issue_comment","number":1,"body":""})));
        assert!(bad(
            json!({"action":"issue_close","number":1,"reason":"dup"})
        ));
        assert!(bad(json!({"action":"issue_edit_labels","number":1})));
        assert!(bad(
            json!({"action":"issue_edit_labels","number":1,"add":["a,b"]})
        ));
        assert!(
            serde_json::from_value::<GhAction>(json!({"action":"pr_delete","number":1})).is_err()
        );
    }

    #[test]
    fn new_pr_and_issue_actions_build_args() {
        let a = |j: Value| {
            serde_json::from_value::<GhAction>(j)
                .unwrap()
                .args()
                .unwrap()
        };
        assert_eq!(
            a(json!({"action": "pr_auto_merge", "number": 3, "method": "rebase", "enable": true})),
            ["pr", "merge", "3", "--auto", "--rebase"]
        );
        assert_eq!(
            a(json!({"action": "pr_auto_merge", "number": 3, "enable": false})),
            ["pr", "merge", "3", "--disable-auto"]
        );
        let ub = a(
            json!({"action": "pr_update_branch", "number": 3, "rebase": true, "expected_head_sha": "abc1234"}),
        );
        assert_eq!(ub[..2], ["api", "graphql"]);
        assert!(
            ub.contains(&"oid=abc1234".to_string()) && ub.contains(&"method=REBASE".to_string())
        );
        assert!(ub.iter().any(|x| x.contains("expectedHeadOid: $oid")));
        assert!(
            serde_json::from_value::<GhAction>(json!({"action": "pr_update_branch", "number": 3}))
                .unwrap()
                .args()
                .is_err()
        );
        assert_eq!(
            a(json!({"action": "pr_maintainer_edits", "number": 3, "allow": true})),
            [
                "api",
                "-X",
                "PATCH",
                "repos/{owner}/{repo}/pulls/3",
                "-F",
                "maintainer_can_modify=true"
            ]
        );
        assert_eq!(
            a(json!({"action": "pr_revert", "number": 3})),
            ["pr", "revert", "3"]
        );
        assert_eq!(
            a(json!({"action": "pr_delete_branch", "number": 3, "branch": "feat/passkeys"})),
            [
                "api",
                "-X",
                "DELETE",
                "repos/{owner}/{repo}/git/refs/heads/feat/passkeys"
            ]
        );
        let bad: GhAction = serde_json::from_value(
            json!({"action": "pr_delete_branch", "number": 3, "branch": "--force"}),
        )
        .unwrap();
        assert!(bad.args().is_err());
        assert_eq!(
            a(json!({"action": "pr_edit_body", "number": 3, "body": "-x"})),
            ["pr", "edit", "3", "--body=-x"]
        );
        assert_eq!(
            a(
                json!({"action": "pr_edit_meta", "number": 3, "add_labels": ["bug"], "add_reviewers": ["bob"]})
            ),
            ["pr", "edit", "3", "--add-label=bug", "--add-reviewer=bob"]
        );
        assert_eq!(
            a(json!({"action": "pr_edit_meta", "number": 3, "remove_reviewers": ["bob", "eve"]})),
            ["pr", "edit", "3", "--remove-reviewer=bob,eve"]
        );
        assert_eq!(
            a(json!({"action": "issue_edit_body", "number": 5, "body": "b"})),
            ["issue", "edit", "5", "--body=b"]
        );
        assert_eq!(
            a(
                json!({"action": "issue_edit_assignees", "number": 5, "add": ["ana"], "remove": ["bob"]})
            ),
            [
                "issue",
                "edit",
                "5",
                "--add-assignee=ana",
                "--remove-assignee=bob"
            ]
        );
        let bad = serde_json::from_value::<GhAction>(
            json!({"action": "issue_edit_assignees", "number": 5}),
        )
        .unwrap();
        assert!(bad.args().is_err());
        let iss = serde_json::from_value::<GhAction>(
            json!({"action": "issue_edit_body", "number": 5, "body": "b"}),
        )
        .unwrap();
        assert!(!iss.is_pull_request());
    }

    #[test]
    fn view_args_and_checkout_command() {
        assert_eq!(pr_view_args(4)[..3], ["pr", "view", "4"]);
        assert!(pr_view_args(4)[4].contains("statusCheckRollup"));
        assert_eq!(pr_diff_args(4), ["pr", "diff", "4", "--color=never"]);
        assert_eq!(issue_view_args(4)[..3], ["issue", "view", "4"]);
        assert_eq!(checkout_command(12), "gh pr checkout 12");
    }

    #[test]
    fn parses_pr_detail_fixture() {
        let v = json!({
            "number": 12, "title": "Add X", "state": "OPEN", "body": "desc",
            "author": {"login": "ana"}, "headRefName": "feat", "baseRefName": "main",
            "url": "https://github.com/o/r/pull/12", "isDraft": false,
            "reviewDecision": "REVIEW_REQUIRED", "additions": 10, "deletions": 2, "changedFiles": 1,
            "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-03T00:00:00Z",
            "mergedAt": null, "closedAt": null, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN",
            "labels": [{"name": "bug", "color": "d73a4a"}],
            "latestReviews": [{"author": {"login": "bob"}, "state": "APPROVED"}],
            "reviewRequests": [{"login": "cy"}, {"login": "bob"}],
            "reviews": [{"author": {"login": "bob"}, "state": "APPROVED", "body": "ok", "submittedAt": "2026-01-02T12:00:00Z"}],
            "statusCheckRollup": [{"name": "ci", "status": "COMPLETED", "conclusion": "SUCCESS", "detailsUrl": "u"}],
            "comments": [{"author": {"login": "cy"}, "body": "q?", "createdAt": "2026-01-02T00:00:00Z", "url": "c"}],
            "files": [{"path": "a.rs", "additions": 10, "deletions": 2}],
            "commits": [{"oid": "abcdef123456", "messageHeadline": "init", "committedDate": "2026-01-01T01:00:00Z", "authors": [{"login": "ana"}]}]
        });
        let d = parse_pr_detail(&v);
        assert_eq!(d.number, 12);
        assert_eq!(d.labels[0].color, "d73a4a");
        assert_eq!(
            d.reviewers,
            vec![
                PrReviewer {
                    login: "bob".into(),
                    state: "APPROVED".into(),
                    outdated: false
                },
                PrReviewer {
                    login: "cy".into(),
                    state: "PENDING".into(),
                    outdated: false
                },
            ]
        );
        assert_eq!(d.checks[0].conclusion.as_deref(), Some("SUCCESS"));
        assert_eq!(d.files[0].path, "a.rs");
        let kinds: Vec<&str> = d.timeline.iter().map(|t| t.kind.as_str()).collect();
        assert_eq!(kinds, ["opened", "commit", "comment", "review"]);
        assert_eq!(d.timeline[1].detail.as_deref(), Some("abcdef1"));
        assert_eq!(d.checkout_command, "gh pr checkout 12");
    }

    #[test]
    fn parses_issue_detail_fixture() {
        let v = json!({
            "number": 5, "title": "Crash", "state": "CLOSED", "stateReason": "COMPLETED",
            "body": "b", "author": {"login": "ana"}, "url": "u",
            "labels": [{"name": "bug", "color": "ff0000"}], "assignees": [{"login": "bob"}],
            "createdAt": "c", "updatedAt": "u2", "closedAt": "2026-01-04T00:00:00Z",
            "comments": [{"author": {"login": "bob"}, "body": "fixed", "createdAt": "t"}]
        });
        let d = parse_issue_detail(&v);
        assert_eq!(d.closed_at.as_deref(), Some("2026-01-04T00:00:00Z"));
        assert_eq!(d.state, "CLOSED");
        assert_eq!(d.state_reason.as_deref(), Some("COMPLETED"));
        assert_eq!(d.assignees, ["bob"]);
        assert_eq!(d.comments[0].body, "fixed");
    }

    #[test]
    fn review_with_line_comments_maps_verdicts_and_validates() {
        let a = |j: Value| serde_json::from_value::<GhAction>(j).unwrap().args();
        let c = json!([{"path": "a.rs", "line": 3, "body": "x"}]);
        let ok = a(json!({"action":"pr_review","number":1,"event":"request_changes","body":"Fix","comments":c})).unwrap();
        assert!(
            ok.contains(&"event=REQUEST_CHANGES".to_string())
                && ok.contains(&"body=Fix".to_string())
        );
        let ok =
            a(json!({"action":"pr_review","number":1,"event":"approve","comments":c})).unwrap();
        assert!(
            ok.contains(&"event=APPROVE".to_string()) && !ok.iter().any(|x| x.starts_with("body="))
        );
        // Plage multi-lignes.
        let r = a(json!({"action":"pr_review","number":1,"event":"comment","comments":[{"path":"a.rs","line":9,"start_line":7,"body":"x"}]})).unwrap();
        assert!(
            r.windows(2)
                .any(|w| w == ["-F", "comments[][start_line]=7"])
        );
        for bad in [
            json!([{"path": "", "line": 3, "body": "x"}]),
            json!([{"path": "a.rs", "line": 0, "body": "x"}]),
            json!([{"path": "a.rs", "line": 3, "body": "  "}]),
            json!([{"path": "a.rs", "line": 3, "side": "UP", "body": "x"}]),
            json!([{"path": "a\nb", "line": 3, "body": "x"}]),
        ] {
            assert!(
                a(json!({"action":"pr_review","number":1,"event":"comment","comments":bad}))
                    .is_err()
            );
        }
        assert!(a(json!({"action":"pr_review","number":1,"event":"comment","comments":c,"expected_head_sha":"--x"})).is_err());
        // Sans commentaire de ligne : inchangé (`gh pr review`).
        assert_eq!(
            a(json!({"action":"pr_review","number":3,"event":"approve"})).unwrap(),
            ["pr", "review", "3", "--approve"]
        );
    }

    /// The `gh` fakes are sh and python scripts: Unix only.
    #[cfg(unix)]
    mod gh_fakes {
        use super::*;

        /// Faux `gh` : journalise chaque appel (une ligne d'arguments) et répond `headRefOid`.
        fn fake_gh(dir: &Path, head: &str) -> (std::path::PathBuf, std::path::PathBuf) {
            use std::os::unix::fs::PermissionsExt;
            let log = dir.join("calls.log");
            let gh = dir.join("gh");
            std::fs::write(
                &gh,
                format!(
                    "#!/bin/sh\necho \"$*\" >> '{}'\ncase \"$1 $2\" in\n  'pr view') echo '{{\"id\":\"PR_kw7\",\"headRefOid\":\"{head}\"}}' ;;\n  *) echo merged ;;\nesac\n",
                    log.display()
                ),
            )
            .unwrap();
            std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
            (gh, log)
        }

        fn calls(log: &Path) -> Vec<String> {
            std::fs::read_to_string(log)
                .unwrap_or_default()
                .lines()
                .map(str::to_string)
                .collect()
        }

        /// `gh` factice : la PR a une fusion automatique armée, le compte n'a que la lecture.
        #[test]
        fn pr_detail_reads_auto_merge_and_viewer_permission() {
            use std::os::unix::fs::PermissionsExt;
            let d = tempfile::tempdir().unwrap();
            let gh = d.path().join("gh");
            std::fs::write(
                &gh,
                "#!/bin/sh\ncase \"$1 $2\" in\n  'pr view') echo '{\"number\":9,\"title\":\"t\",\"state\":\"OPEN\",\"autoMergeRequest\":{\"mergeMethod\":\"SQUASH\"}}' ;;\n  'repo view') echo '{\"viewerPermission\":\"READ\"}' ;;\nesac\n",
            )
            .unwrap();
            std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
            let p = fetch_pr_detail(&gh, d.path(), 9).unwrap();
            assert_eq!(p.auto_merge_method.as_deref(), Some("SQUASH"));
            assert_eq!(p.viewer_permission.as_deref(), Some("READ"));
            assert!(pr_view_args(9).join(" ").contains("autoMergeRequest"));
            // Sans fusion armée : champ absent du JSON.
            let none = parse_pr_detail(&json!({"number": 1, "autoMergeRequest": null}));
            assert_eq!(none.auto_merge_method, None);
            assert!(
                !serde_json::to_string(&none)
                    .unwrap()
                    .contains("auto_merge_method")
            );
        }

        #[test]
        fn guarded_merge_same_head_passes_match_head_commit() {
            let d = tempfile::tempdir().unwrap();
            let (gh, log) = fake_gh(d.path(), "0f9e8d7c6b5a4f3e");
            let out =
                guarded_merge(&gh, d.path(), 7, "squash", false, Some("0f9e8d7c6b5a4f3e")).unwrap();
            assert_eq!(out, "merged");
            let c = calls(&log);
            assert_eq!(c[0], "pr view 7 --json headRefOid");
            assert_eq!(
                c[1],
                "pr merge 7 --squash --match-head-commit 0f9e8d7c6b5a4f3e"
            );
            assert_eq!(c.len(), 2);
        }

        #[test]
        fn guarded_merge_changed_head_never_calls_merge() {
            let d = tempfile::tempdir().unwrap();
            let (gh, log) = fake_gh(d.path(), "1111111aaaaaaa");
            let e = guarded_merge(&gh, d.path(), 7, "squash", false, Some("0f9e8d7c6b5a4f3e"))
                .unwrap_err();
            assert!(matches!(e, GitError::Conflict(ref m) if m == MERGE_HEAD_CHANGED));
            assert!(
                calls(&log).iter().all(|l| !l.starts_with("pr merge")),
                "{:?}",
                calls(&log)
            );
        }

        #[test]
        fn guarded_merge_missing_head_never_calls_gh() {
            let d = tempfile::tempdir().unwrap();
            let (gh, log) = fake_gh(d.path(), "0f9e8d7c6b5a4f3e");
            let e = guarded_merge(&gh, d.path(), 7, "merge", false, None).unwrap_err();
            assert!(matches!(e, GitError::Conflict(_)));
            assert!(calls(&log).is_empty());
        }

        #[test]
        fn guarded_update_branch_pins_expected_head_oid() {
            let d = tempfile::tempdir().unwrap();
            let (gh, log) = fake_gh(d.path(), "0f9e8d7c6b5a4f3e");
            guarded_update_branch(&gh, d.path(), 7, true, Some("0f9e8d7c6b5a4f3e")).unwrap();
            let c = calls(&log);
            assert_eq!(c[0], "pr view 7 --json id,headRefOid");
            assert!(
                c[1].starts_with(
                    "api graphql -f id=PR_kw7 -f oid=0f9e8d7c6b5a4f3e -f method=REBASE"
                ),
                "{}",
                c[1]
            );
            // Tête changée : aucune mutation.
            let x = d.path().join("x");
            std::fs::create_dir_all(&x).unwrap();
            let (gh2, log2) = fake_gh(&x, "2222222bbbbbbb");
            let e = guarded_update_branch(&gh2, d.path(), 7, false, Some("0f9e8d7c6b5a4f3e"))
                .unwrap_err();
            assert!(matches!(e, GitError::Conflict(_)));
            assert!(calls(&log2).iter().all(|l| !l.starts_with("api graphql")));
        }

        /// Faux `gh` pour la revue et la pagination : journalise ses arguments (JSON, un appel par
        /// ligne), sert 75 fichiers par pages de 30, refuse le diff complet (HTTP 406) et fait
        /// échouer la page 2 tant que le fichier drapeau `failpage2` existe.
        fn fake_forge(dir: &Path) -> (std::path::PathBuf, std::path::PathBuf) {
            use std::os::unix::fs::PermissionsExt;
            let log = dir.join("calls.log");
            let gh = dir.join("gh");
            let script = r#"#!/usr/bin/env python3
    import json, os, sys
    a = sys.argv[1:]
    d = os.path.dirname(os.path.abspath(__file__))
    open(os.path.join(d, "calls.log"), "a").write(json.dumps(a) + "\n")
    if a[:2] == ["pr", "diff"]:
        sys.stderr.write("HTTP 406: Sorry, the diff exceeded the maximum number of files (300).\n"); sys.exit(1)
    if a[:1] == ["api"] and "/files?" in a[1]:
        page = int(a[1].rsplit("page=", 1)[1])
        if page == 2 and os.path.exists(os.path.join(d, "failpage2")):
            sys.stderr.write("HTTP 502: Bad Gateway\n"); sys.exit(1)
        files = [{"filename": "src/f%03d.rs" % i, "status": "added" if i % 2 else "modified", "additions": 1, "deletions": 0,
                  "patch": "@@ -0,0 +1 @@\n+line %d" % i} for i in range(75)]
        print(json.dumps(files[(page - 1) * 30: page * 30])); sys.exit(0)
    if a[:3] == ["api", "-X", "POST"]:
        print(json.dumps({"id": 1, "state": "COMMENTED"})); sys.exit(0)
    sys.exit(1)
    "#;
            std::fs::write(&gh, script).unwrap();
            std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
            (gh, log)
        }

        fn json_calls(log: &Path) -> Vec<Vec<String>> {
            calls(log)
                .iter()
                .map(|l| serde_json::from_str(l).unwrap())
                .collect()
        }

        #[test]
        fn review_with_line_comments_sends_them_in_one_rest_call() {
            let d = tempfile::tempdir().unwrap();
            let (gh, log) = fake_forge(d.path());
            let action: GhAction = serde_json::from_value(json!({
                "action": "pr_review", "number": 44, "event": "comment", "body": "",
                "expected_head_sha": "0f9e8d7c6b5a4f3e2d1c",
                "comments": [
                    {"path": "Sources/Vault/Unlock.swift", "line": 5, "body": "Why not keep Touch ID?"},
                    {"path": "Sources/Vault/Unlock.swift", "line": 4, "side": "LEFT", "body": "--old line"}
                ]
            })).unwrap();
            let args = action.args().unwrap();
            run_gh(&gh, d.path(), &args).unwrap();
            let c = json_calls(&log);
            assert_eq!(c.len(), 1);
            assert_eq!(
                c[0],
                [
                    "api",
                    "-X",
                    "POST",
                    "repos/{owner}/{repo}/pulls/44/reviews",
                    "-f",
                    "event=COMMENT",
                    "-f",
                    "commit_id=0f9e8d7c6b5a4f3e2d1c",
                    "-f",
                    "comments[][path]=Sources/Vault/Unlock.swift",
                    "-F",
                    "comments[][line]=5",
                    "-f",
                    "comments[][side]=RIGHT",
                    "-f",
                    "comments[][body]=Why not keep Touch ID?",
                    "-f",
                    "comments[][path]=Sources/Vault/Unlock.swift",
                    "-F",
                    "comments[][line]=4",
                    "-f",
                    "comments[][side]=LEFT",
                    "-f",
                    "comments[][body]=--old line",
                ]
            );
        }

        #[test]
        fn diff_pages_fall_back_to_file_list_and_retry_a_failed_page() {
            let d = tempfile::tempdir().unwrap();
            let (gh, log) = fake_forge(d.path());
            let p1 = fetch_pr_diff_page(&gh, d.path(), 44, None).unwrap();
            assert_eq!(p1.files.len(), 30);
            assert_eq!(p1.next_page, Some(2));
            assert_eq!(p1.files[1].path, "src/f001.rs");
            assert_eq!(p1.files[1].status, "added");
            assert_eq!(p1.files[1].hunks[0].lines[0].new_line, Some(1));
            std::fs::write(d.path().join("failpage2"), "").unwrap();
            assert!(fetch_pr_diff_page(&gh, d.path(), 44, Some(2)).is_err());
            std::fs::remove_file(d.path().join("failpage2")).unwrap();
            let p2 = fetch_pr_diff_page(&gh, d.path(), 44, Some(2)).unwrap();
            assert_eq!((p2.files.len(), p2.next_page), (30, Some(3)));
            let p3 = fetch_pr_diff_page(&gh, d.path(), 44, Some(3)).unwrap();
            assert_eq!((p3.files.len(), p3.next_page), (15, None));
            let c = json_calls(&log);
            assert_eq!(c[0], ["pr", "diff", "44", "--color=never"]);
            assert_eq!(
                c[1],
                [
                    "api",
                    "repos/{owner}/{repo}/pulls/44/files?per_page=30&page=1"
                ]
            );
            assert_eq!(
                c[2][1],
                "repos/{owner}/{repo}/pulls/44/files?per_page=30&page=2"
            );
            assert_eq!(
                c[3][1],
                "repos/{owner}/{repo}/pulls/44/files?per_page=30&page=2"
            );
            assert_eq!(
                c[4][1],
                "repos/{owner}/{repo}/pulls/44/files?per_page=30&page=3"
            );
        }
    }
}

// ── Filtres de liste (Involvement, Checks, Labels) : champs en plus de `gh pr/issue list` ──

/// Champs de filtrage d'une PR de la liste.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrListExtras {
    #[serde(default)]
    pub labels: Vec<String>,
    /// "passing" | "failing" | "pending" | "" (aucun check).
    #[serde(default)]
    pub checks: String,
    #[serde(default)]
    pub review_requests: Vec<String>,
}

/// Champs de filtrage d'une issue de la liste.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct IssueListExtras {
    #[serde(default)]
    pub assignees: Vec<String>,
    #[serde(default)]
    pub mentions_viewer: bool,
}

pub const PR_LIST_EXTRA_FIELDS: &str = "number,labels,statusCheckRollup,reviewRequests";

pub fn pr_list_extras_args(state: &str, limit: usize) -> Vec<String> {
    vec![
        "pr".into(),
        "list".into(),
        "--state".into(),
        state.into(),
        "--limit".into(),
        limit.to_string(),
        "--json".into(),
        PR_LIST_EXTRA_FIELDS.into(),
    ]
}

pub fn issue_list_extras_args(state: &str, limit: usize, mentions_only: bool) -> Vec<String> {
    let mut a: Vec<String> = vec![
        "issue".into(),
        "list".into(),
        "--state".into(),
        state.into(),
        "--limit".into(),
        limit.to_string(),
        "--json".into(),
        "number,assignees".into(),
    ];
    if mentions_only {
        a.push("--search".into());
        a.push("mentions:@me".into());
    }
    a
}

/// Résumé des checks d'une PR comme le filtre : un échec l'emporte, puis un check en cours, sinon "passing".
pub fn summarize_checks(v: Option<&Value>) -> String {
    let Some(arr) = v.and_then(Value::as_array) else {
        return String::new();
    };
    if arr.is_empty() {
        return String::new();
    }
    let mut pending = false;
    for c in arr {
        let concl = c
            .get("conclusion")
            .or_else(|| c.get("state"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_ascii_uppercase();
        let status = c
            .get("status")
            .and_then(Value::as_str)
            .unwrap_or("COMPLETED")
            .to_ascii_uppercase();
        if matches!(
            concl.as_str(),
            "FAILURE" | "ERROR" | "TIMED_OUT" | "CANCELLED" | "ACTION_REQUIRED" | "STARTUP_FAILURE"
        ) {
            return "failing".into();
        }
        if status != "COMPLETED" || concl == "PENDING" || concl == "EXPECTED" || concl.is_empty() {
            pending = true;
        }
    }
    if pending {
        "pending".into()
    } else {
        "passing".into()
    }
}

fn logins(v: Option<&Value>) -> Vec<String> {
    v.and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|x| {
                    x.get("login")
                        .or_else(|| x.get("name"))
                        .and_then(Value::as_str)
                        .map(str::to_string)
                })
                .collect()
        })
        .unwrap_or_default()
}

pub fn parse_pr_list_extras(v: &Value) -> std::collections::HashMap<u64, PrListExtras> {
    let mut m = std::collections::HashMap::new();
    for p in v.as_array().into_iter().flatten() {
        let Some(n) = p.get("number").and_then(Value::as_u64) else {
            continue;
        };
        m.insert(
            n,
            PrListExtras {
                labels: parse_labels(p.get("labels"))
                    .into_iter()
                    .map(|l| l.name)
                    .collect(),
                checks: summarize_checks(p.get("statusCheckRollup")),
                review_requests: logins(p.get("reviewRequests")),
            },
        );
    }
    m
}

pub fn fetch_pr_list_extras(
    program: &Path,
    root: &Path,
    state: &str,
    limit: usize,
) -> std::collections::HashMap<u64, PrListExtras> {
    run_gh(program, root, &pr_list_extras_args(state, limit))
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .map(|v| parse_pr_list_extras(&v))
        .unwrap_or_default()
}

pub fn fetch_issue_list_extras(
    program: &Path,
    root: &Path,
    state: &str,
    limit: usize,
) -> std::collections::HashMap<u64, IssueListExtras> {
    let mut m = std::collections::HashMap::new();
    if let Some(v) = run_gh(program, root, &issue_list_extras_args(state, limit, false))
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
    {
        for i in v.as_array().into_iter().flatten() {
            if let Some(n) = i.get("number").and_then(Value::as_u64) {
                m.insert(
                    n,
                    IssueListExtras {
                        assignees: logins(i.get("assignees")),
                        mentions_viewer: false,
                    },
                );
            }
        }
    }
    if let Some(v) = run_gh(program, root, &issue_list_extras_args(state, limit, true))
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
    {
        for i in v.as_array().into_iter().flatten() {
            if let Some(n) = i.get("number").and_then(Value::as_u64) {
                m.entry(n).or_default().mentions_viewer = true;
            }
        }
    }
    m
}

/// Login de l'utilisateur gh (`gh api user`), pour "Authored" / "Reviewing" / "Assigned to me".
pub fn fetch_viewer_login(program: &Path, root: &Path) -> Option<String> {
    let s = run_gh(program, root, &["api".to_string(), "user".to_string()]).ok()?;
    let v: Value = serde_json::from_str(&s).ok()?;
    v.get("login").and_then(Value::as_str).map(str::to_string)
}

#[cfg(test)]
mod list_extras_tests {
    use super::*;

    #[test]
    fn approve_workflow_uses_gh_api_with_repo_placeholders() {
        let a = GhAction::PrApproveWorkflow {
            number: 7,
            run_id: 99,
        };
        assert_eq!(
            a.args().unwrap(),
            vec![
                "api",
                "-X",
                "POST",
                "repos/{owner}/{repo}/actions/runs/99/approve"
            ]
        );
        assert!(a.is_pull_request());
    }

    #[test]
    fn checks_summary_matches_the_filter() {
        assert_eq!(summarize_checks(None), "");
        let v = serde_json::json!([{"status":"COMPLETED","conclusion":"SUCCESS"}]);
        assert_eq!(summarize_checks(Some(&v)), "passing");
        let v = serde_json::json!([{"status":"COMPLETED","conclusion":"SUCCESS"},{"status":"IN_PROGRESS","conclusion":null}]);
        assert_eq!(summarize_checks(Some(&v)), "pending");
        let v = serde_json::json!([{"status":"IN_PROGRESS"},{"status":"COMPLETED","conclusion":"FAILURE"}]);
        assert_eq!(summarize_checks(Some(&v)), "failing");
        let v = serde_json::json!([{"context":"ci","state":"SUCCESS"}]);
        assert_eq!(summarize_checks(Some(&v)), "passing");
    }

    #[test]
    fn pr_list_extras_parse_labels_checks_reviewers() {
        let v = serde_json::json!([{"number":42,"labels":[{"name":"bug","color":"d73a4a"}],
            "statusCheckRollup":[{"status":"COMPLETED","conclusion":"FAILURE"}],"reviewRequests":[{"login":"bob"}]}]);
        let m = parse_pr_list_extras(&v);
        let e = &m[&42];
        assert_eq!(e.labels, vec!["bug".to_string()]);
        assert_eq!(e.checks, "failing");
        assert_eq!(e.review_requests, vec!["bob".to_string()]);
    }

    #[test]
    fn pr_files_page_and_git_diff_keep_the_renamed_path() {
        use serde_json::json;
        let page = parse_pr_files_page(
            &json!([{"filename": "src/new.rs", "previous_filename": "src/old.rs", "status": "renamed", "additions": 1, "deletions": 0, "patch": "@@ -1 +1,2 @@\n a\n+b"}]),
            1,
        );
        assert_eq!(page.files[0].status, "renamed");
        assert_eq!(page.files[0].previous_path.as_deref(), Some("src/old.rs"));
        let raw = "diff --git a/a.txt b/b.txt\nsimilarity index 90%\nrename from a.txt\nrename to b.txt\n--- a/a.txt\n+++ b/b.txt\n@@ -1 +1 @@\n-x\n+y\n";
        let files = crate::parse_unified_diff(raw);
        assert_eq!(files[0].path, "b.txt");
        assert_eq!(files[0].status, "renamed");
        assert_eq!(files[0].previous_path.as_deref(), Some("a.txt"));
    }

    #[test]
    fn review_on_an_older_commit_is_outdated() {
        use serde_json::json;
        let d = parse_pr_detail(&json!({
            "number": 3, "headRefOid": "bbb",
            "latestReviews": [
                {"author": {"login": "ann"}, "state": "APPROVED", "commit": {"oid": "aaa"}},
                {"author": {"login": "bob"}, "state": "APPROVED", "commit": {"oid": "bbb"}}
            ]
        }));
        assert!(d.reviewers[0].outdated);
        assert!(!d.reviewers[1].outdated);
    }
}
