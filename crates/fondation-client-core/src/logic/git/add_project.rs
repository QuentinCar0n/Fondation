//! The names an app reads in what the user types to add a project (`MobileScreensAddProject.swift`,
//! `MobileAppAccessSuggestion`).

use crate::logic::threads::grouping::normalized_remote;

/// Where a repository is cloned from, and what it is called.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CloneTarget {
    pub url: String,
    pub title: String,
    /// Name of the folder and of the project.
    pub name: String,
}

/// A remote URL as it was typed: nothing is checked. `None`: nothing was typed.
#[uniffi::export]
pub fn clone_target(typed: String) -> Option<CloneTarget> {
    let url = typed.trim();
    if url.is_empty() {
        return None;
    }
    let path = url.trim_end_matches('/');
    let path = path.strip_suffix(".git").unwrap_or(path);
    let name = path.split(['/', ':']).rfind(|p| !p.is_empty());
    Some(CloneTarget {
        url: url.into(),
        title: url.into(),
        name: name.unwrap_or("repository").into(),
    })
}

/// `owner/repo` of what was typed, a GitHub address included. `None`: "Enter the repository as
/// owner/repo."
#[uniffi::export]
pub fn typed_github_repository(typed: String) -> Option<String> {
    let text = typed.trim().replace("https://github.com/", "");
    let parts: Vec<&str> = text.split('/').filter(|p| !p.is_empty()).collect();
    (parts.len() == 2).then(|| parts.join("/"))
}

/// What the machine found for `owner/repo` (`GET /api/sources/github-repo`).
#[uniffi::export]
pub fn github_clone_target(name_with_owner: String, url: String) -> CloneTarget {
    let name = name_with_owner.rsplit('/').next().unwrap_or_default();
    CloneTarget {
        name: name.into(),
        url: if url.is_empty() {
            format!("https://github.com/{name_with_owner}.git")
        } else {
            format!("{url}.git")
        },
        title: name_with_owner,
    }
}

/// `owner/repo` of a remote on github.com, whatever its form, in lower case. `None` elsewhere.
#[uniffi::export]
pub fn github_repository_of_remote(remote: String) -> Option<String> {
    let place = normalized_remote(&remote);
    let path = place.strip_prefix("github.com/")?;
    let parts: Vec<&str> = path.split('/').collect();
    (parts.len() == 2 && parts.iter().all(|p| !p.is_empty())).then(|| path.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_clone_is_named_after_the_last_part() {
        let name = |t: &str| clone_target(t.into()).map(|c| c.name);
        assert_eq!(
            name("https://github.com/org/repo.git").as_deref(),
            Some("repo")
        );
        assert_eq!(name(" git@host:repo.git/ ").as_deref(), Some("repo"));
        assert_eq!(name("https://host/a/b///").as_deref(), Some("b"));
        assert_eq!(name("///").as_deref(), Some("repository"));
        assert_eq!(name("  "), None);
    }

    #[test]
    fn github_repositories() {
        let typed = |t: &str| typed_github_repository(t.into());
        assert_eq!(
            typed(" https://github.com/Org/Repo/ ").as_deref(),
            Some("Org/Repo")
        );
        assert_eq!(typed("org/repo").as_deref(), Some("org/repo"));
        assert_eq!(
            (typed("repo"), typed("a/b/c"), typed("")),
            (None, None, None)
        );
        let t = github_clone_target("Org/Repo".into(), String::new());
        assert_eq!(
            (t.url.as_str(), t.name.as_str()),
            ("https://github.com/Org/Repo.git", "Repo")
        );
        let t = github_clone_target("Org/Repo".into(), "https://github.com/Org/Repo".into());
        assert_eq!(t.url, "https://github.com/Org/Repo.git");
        let of = |t: &str| github_repository_of_remote(t.into());
        for r in [
            "git@github.com:o/r.git",
            "ssh://git@github.com/o/r.git",
            "https://github.com/o/r/",
        ] {
            assert_eq!(of(r).as_deref(), Some("o/r"), "{r}");
        }
        assert_eq!(
            (of("https://gitlab.com/o/r"), of("https://github.com/o")),
            (None, None)
        );
    }
}
