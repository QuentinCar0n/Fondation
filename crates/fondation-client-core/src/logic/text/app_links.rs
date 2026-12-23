//! Links that open the app (`fondation://`): `MobileAppShortcuts`, `W4PromptLinks` and the share
//! inbox of the iPhone app.

use reqwest::Url;

use crate::logic::swift_text::trim_lines;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AppLink {
    NewChat,
    Usage,
    /// `page`: empty, `onboarding`, `gallery` or a widget id.
    Widgets {
        page: String,
    },
    /// The draft being dictated, or the saved dictations.
    Dictation,
    Thread {
        thread_id: String,
    },
    /// A draft to fill in. It is never sent by the link.
    Prompt {
        prompt: String,
        /// `owner/name`.
        repository: Option<String>,
        pull_request: Option<u64>,
    },
    Share {
        text: String,
    },
    /// Pairing with a machine: the pairing screen reads the whole link.
    Pair,
    /// The end of a sign-in started by this app.
    SignIn,
}

/// `None`: not a link of the app. `fondation://new` with a prompt, a repository or a pull request
/// is a prompt link. (The iPhone app opens an empty chat for it and loses the prompt.)
#[uniffi::export]
pub fn parse_app_link(link: String) -> Option<AppLink> {
    let url = Url::parse(link.trim()).ok()?;
    if url.scheme() != "fondation" {
        return None;
    }
    let query = |name: &str| {
        url.query_pairs()
            .find(|(n, _)| n == name)
            .map(|(_, v)| trim_lines(&v).to_string())
            .filter(|v| !v.is_empty())
    };
    let path = url.path().trim_matches('/');
    let prompt = || AppLink::Prompt {
        prompt: query("prompt").unwrap_or_default(),
        repository: query("repo"),
        pull_request: query("pr").and_then(|n| n.parse().ok()),
    };
    Some(match url.host_str()? {
        "new" if ["prompt", "repo", "pr"].iter().any(|n| query(n).is_some()) => prompt(),
        "new" => AppLink::NewChat,
        "prompt" => prompt(),
        "usage" => AppLink::Usage,
        "widgets" => AppLink::Widgets { page: path.into() },
        "dictation" => AppLink::Dictation,
        "thread" => AppLink::Thread {
            thread_id: Some(path)
                .filter(|p| !p.is_empty() && !p.contains(['/', '%']))?
                .into(),
        },
        "share" => AppLink::Share {
            text: query("text")?,
        },
        "pair" => AppLink::Pair,
        "auth" => AppLink::SignIn,
        _ => return None,
    })
}

/// Whether the remote of a project is the repository of a prompt link (`owner/name`): same end,
/// without case and without `.git`.
#[uniffi::export]
pub fn remote_is_repository(remote_url: String, repository: String) -> bool {
    let clean = |s: &str| s.trim().to_lowercase().replace(".git", "");
    let want = clean(&repository);
    let remote = clean(&remote_url).replace(':', "/");
    !want.is_empty() && (remote == want || remote.ends_with(&format!("/{want}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(s: &str) -> Option<AppLink> {
        parse_app_link(s.into())
    }

    #[test]
    fn shortcut_and_widget_links() {
        assert_eq!(parse("fondation://new"), Some(AppLink::NewChat));
        assert_eq!(parse("fondation://usage"), Some(AppLink::Usage));
        assert_eq!(
            parse("fondation://widgets/gallery"),
            Some(AppLink::Widgets {
                page: "gallery".into()
            })
        );
        assert_eq!(
            parse("fondation://thread/thr_1?message=x"),
            Some(AppLink::Thread {
                thread_id: "thr_1".into()
            })
        );
        for other in [
            "fondation://thread",
            "fondation://thread/a/b",
            "fondation://nope",
            "https://new",
            "",
        ] {
            assert_eq!(parse(other), None, "{other}");
        }
    }

    #[test]
    fn prompt_links_keep_their_prompt() {
        for host in ["new", "prompt"] {
            let link = format!("fondation://{host}?prompt=Fix%20it%0A&repo=o/r&pr=12");
            assert_eq!(
                parse(&link),
                Some(AppLink::Prompt {
                    prompt: "Fix it".into(),
                    repository: Some("o/r".into()),
                    pull_request: Some(12)
                })
            );
        }
    }

    #[test]
    fn share_needs_a_text() {
        assert_eq!(
            parse("fondation://share?text=a%26b"),
            Some(AppLink::Share { text: "a&b".into() })
        );
        assert_eq!(parse("fondation://share"), None);
    }

    #[test]
    fn account_and_pairing_links() {
        assert_eq!(parse("fondation://pair?code=1"), Some(AppLink::Pair));
        assert_eq!(
            parse("fondation://auth/email?token=x"),
            Some(AppLink::SignIn)
        );
    }

    #[test]
    fn a_remote_is_found_by_its_end() {
        let is = |remote: &str, repo: &str| remote_is_repository(remote.into(), repo.into());
        assert!(is("git@github.com:Acme/App.git", "acme/app"));
        assert!(is("https://github.com/acme/app", "Acme/App.git"));
        assert!(is("acme/app", "acme/app"));
        assert!(!is("https://github.com/acme/my-app", "app2"));
        assert!(!is("https://github.com/notacme/app", "acme/app"));
        assert!(!is("", "acme/app"));
        assert!(!is("https://github.com/acme/app", ""));
    }
}
