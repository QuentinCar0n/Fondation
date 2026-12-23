//! How the phone's chat list puts projects of one repository together (`ProjectGrouping.swift`).

use std::collections::HashMap;

use serde::Deserialize;

use crate::logic::swift;

/// Setting `fondation.mobile.projectGrouping`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ProjectGrouping {
    /// Same origin, or same folder without one.
    Repository,
    /// Same repository and same path inside it: monorepo folders stay apart.
    RepositoryPath,
    Separate,
}

/// Repository of a project, from `GET /api/project-repositories`; both `None` outside git.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ProjectRepository {
    pub project_id: String,
    pub repo_root: Option<String>,
    pub remote_url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectFolder {
    pub id: String,
    pub root_path: String,
}

/// Projects shown as one. The first one stands for the group.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectSet {
    pub key: String,
    pub project_ids: Vec<String>,
    /// Name of a set of several projects: the repository, with the path inside it when paths
    /// are kept apart. `None` for a project alone, which keeps its own name.
    pub name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectGroupingChoice {
    pub id: String,
    pub label: String,
    pub detail: String,
}

#[uniffi::export]
pub fn project_grouping_choices() -> Vec<ProjectGroupingChoice> {
    [
        (
            "repository",
            "Group by repository",
            "Matching repositories appear as one project.",
        ),
        (
            "repository_path",
            "Group by repository path",
            "Keep monorepo paths separate.",
        ),
        (
            "separate",
            "Keep separate",
            "Show every workspace as its own project.",
        ),
    ]
    .iter()
    .map(|(id, label, detail)| ProjectGroupingChoice {
        id: id.to_string(),
        label: label.to_string(),
        detail: detail.to_string(),
    })
    .collect()
}

/// The grouping of a stored value; by repository when absent or unknown.
#[uniffi::export]
pub fn project_grouping(stored: Option<String>) -> ProjectGrouping {
    match stored.as_deref() {
        Some("repository_path") => ProjectGrouping::RepositoryPath,
        Some("separate") => ProjectGrouping::Separate,
        _ => ProjectGrouping::Repository,
    }
}

/// The answer of `GET /api/project-repositories`. Empty when unreadable: every project then
/// stays on its own.
#[uniffi::export]
pub fn project_repositories(body: String) -> Vec<ProjectRepository> {
    serde_json::from_str(&body).unwrap_or_default()
}

/// One repository whatever the form of its URL: `git@github.com:o/r.git`,
/// `https://github.com/o/r` and `ssh://git@github.com/o/r.git` all read `github.com/o/r`. A port
/// is not part of the identity.
pub fn normalized_remote(url: &str) -> String {
    let lower = swift::trim(url).to_lowercase();
    let mut u = lower.as_str();
    for scheme in ["https://", "http://", "ssh://", "git://"] {
        u = u.strip_prefix(scheme).unwrap_or(u);
    }
    if let Some((user, rest)) = u.split_once('@')
        && !user.contains('/')
    {
        u = rest;
    }
    let mut out = match u.split_once(':') {
        Some((host, after)) if !host.contains('/') => {
            // `host:owner/repo`, or `host:port/owner/repo`.
            let path = after
                .trim_start_matches(swift::is_number)
                .strip_prefix('/')
                .unwrap_or(after);
            format!("{host}/{path}")
        }
        _ => u.to_string(),
    };
    out.truncate(out.trim_end_matches('/').len());
    if let Some(base) = out.strip_suffix(".git") {
        out.truncate(base.len());
    }
    out
}

fn trimmed(path: &str) -> &str {
    match path.trim_end_matches('/') {
        "" if !path.is_empty() => "/",
        p => p,
    }
}

/// Path of `root` inside `repo_root`: empty for the top level, `None` when it is not inside.
fn relative_path<'a>(root: &'a str, repo_root: &str) -> Option<&'a str> {
    let (r, top) = (trimmed(root), trimmed(repo_root));
    if r == top {
        return Some("");
    }
    r.strip_prefix(top)?.strip_prefix('/')
}

impl ProjectGrouping {
    fn key(self, project: &ProjectFolder, repository: Option<&ProjectRepository>) -> String {
        let alone = || format!("project:{}", project.id);
        let Some((r, top)) = repository.and_then(|r| Some((r, r.repo_root.as_deref()?))) else {
            return alone();
        };
        let repo = match &r.remote_url {
            Some(url) => format!("remote:{}", normalized_remote(url)),
            None => format!("root:{}", trimmed(top)),
        };
        match self {
            ProjectGrouping::Separate => alone(),
            ProjectGrouping::Repository => repo,
            ProjectGrouping::RepositoryPath => {
                let root = &project.root_path;
                let path = relative_path(root, top).unwrap_or_else(|| trimmed(root));
                format!("{repo}|{path}")
            }
        }
    }

    fn name(self, root_path: &str, repository: &ProjectRepository) -> Option<String> {
        let top = repository.repo_root.as_deref()?;
        let base = match &repository.remote_url {
            Some(url) => normalized_remote(url),
            None => trimmed(top).to_string(),
        };
        let repo = base
            .rsplit('/')
            .find(|p| !p.is_empty())
            .unwrap_or(&base)
            .to_string();
        match relative_path(root_path, top).filter(|r| !r.is_empty()) {
            Some(rel) if self == ProjectGrouping::RepositoryPath => Some(format!("{repo}/{rel}")),
            _ => Some(repo),
        }
    }
}

/// Puts projects together, in the order of `projects`.
#[uniffi::export]
pub fn group_projects(
    grouping: ProjectGrouping,
    projects: Vec<ProjectFolder>,
    repositories: Vec<ProjectRepository>,
) -> Vec<ProjectSet> {
    let repositories: HashMap<&str, &ProjectRepository> = repositories
        .iter()
        .map(|r| (r.project_id.as_str(), r))
        .collect();
    let mut at: HashMap<String, usize> = HashMap::new();
    let mut out: Vec<(ProjectSet, &ProjectFolder)> = Vec::new();
    for p in &projects {
        let key = grouping.key(p, repositories.get(p.id.as_str()).copied());
        let i = *at.entry(key.clone()).or_insert_with(|| {
            let set = ProjectSet {
                key,
                project_ids: Vec::new(),
                name: None,
            };
            out.push((set, p));
            out.len() - 1
        });
        out[i].0.project_ids.push(p.id.clone());
    }
    out.into_iter()
        .map(|(mut set, first)| {
            if set.project_ids.len() > 1 {
                set.name = repositories
                    .get(first.id.as_str())
                    .and_then(|r| grouping.name(&first.root_path, r));
            }
            set
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remotes_of_one_repository_normalize_the_same() {
        for form in [
            "git@github.com:Owner/Repo.git",
            "https://github.com/owner/repo",
            "ssh://git@github.com/owner/repo.git",
            "https://github.com/owner/repo.git/",
        ] {
            assert_eq!(normalized_remote(form), "github.com/owner/repo");
        }
        assert_eq!(normalized_remote("ssh://git@host:2222/o/r.git"), "host/o/r");
        assert_eq!(normalized_remote("host:42owner/r"), "host/42owner/r");
    }

    fn repo(id: &str, root: Option<&str>, remote: Option<&str>) -> ProjectRepository {
        ProjectRepository {
            project_id: id.into(),
            repo_root: root.map(Into::into),
            remote_url: remote.map(Into::into),
        }
    }
    fn repos() -> Vec<ProjectRepository> {
        vec![
            repo("web", Some("/code/mono"), Some("git@github.com:o/mono.git")),
            repo("api", Some("/code/mono"), Some("git@github.com:o/mono.git")),
            repo(
                "web2",
                Some("/tmp/mono-copy"),
                Some("https://github.com/o/mono"),
            ),
            repo("local", Some("/code/local"), None),
            repo("notes", None, None),
        ]
    }
    fn groups(g: ProjectGrouping) -> Vec<Vec<String>> {
        let projects = [
            ("web", "/code/mono/apps/web"),
            ("api", "/code/mono/apps/api"),
            ("web2", "/tmp/mono-copy/apps/web"),
            ("local", "/code/local"),
            ("notes", "/notes"),
            ("unknown", "/elsewhere"),
        ]
        .map(|(id, root)| ProjectFolder {
            id: id.into(),
            root_path: root.into(),
        });
        group_projects(g, projects.to_vec(), repos())
            .into_iter()
            .map(|s| s.project_ids)
            .collect()
    }

    #[test]
    fn by_repository_merges_every_folder_and_clone_of_a_repository() {
        assert_eq!(
            groups(ProjectGrouping::Repository),
            [
                vec!["web", "api", "web2"],
                vec!["local"],
                vec!["notes"],
                vec!["unknown"]
            ]
        );
    }

    #[test]
    fn by_repository_path_keeps_monorepo_folders_apart() {
        assert_eq!(
            groups(ProjectGrouping::RepositoryPath),
            [
                vec!["web", "web2"],
                vec!["api"],
                vec!["local"],
                vec!["notes"],
                vec!["unknown"]
            ]
        );
        let name = |g: ProjectGrouping| g.name("/code/mono/apps/web", &repos()[0]).unwrap();
        assert_eq!(name(ProjectGrouping::RepositoryPath), "mono/apps/web");
        assert_eq!(name(ProjectGrouping::Repository), "mono");
    }

    #[test]
    fn separate_keeps_every_project() {
        assert_eq!(groups(ProjectGrouping::Separate).len(), 6);
    }

    #[test]
    fn stored_value_defaults_to_repository() {
        let g = |v: Option<&str>| project_grouping(v.map(Into::into));
        assert_eq!(g(None), ProjectGrouping::Repository);
        assert_eq!(g(Some("repository_path")), ProjectGrouping::RepositoryPath);
        assert_eq!(g(Some("bogus")), ProjectGrouping::Repository);
    }

    #[test]
    fn decodes_the_daemon_payload() {
        let json = r#"[{"project_id":"p","repo_root":"/r","remote_url":null}]"#;
        assert_eq!(
            project_repositories(json.into()),
            [repo("p", Some("/r"), None)]
        );
        assert!(project_repositories("{}".into()).is_empty());
    }
}
