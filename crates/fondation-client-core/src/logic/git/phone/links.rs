//! Pull requests linked to a thread, by hand or by its branch
//! (`MobileScreensThreadPullRequests.swift`, `MobileThreadALinkedPRs.swift`).

use serde::Deserialize;
use serde_json::json;

use super::ForgeTone;
use crate::logic::git::PullRequestListEntry;
use crate::logic::plan::{CallPlan, read, refusal};
use crate::logic::swift_text::trim;
use crate::request::RequestMethod;

/// How the forge calls a pull request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ForgeTerm {
    PullRequest,
    MergeRequest,
    ChangeRequest,
}

/// From the address of the remote.
#[uniffi::export]
pub fn forge_term(remote_url: Option<String>) -> ForgeTerm {
    let remote = remote_url.unwrap_or_default().to_lowercase();
    if remote.contains("gitlab") {
        ForgeTerm::MergeRequest
    } else if remote.contains("gerrit") || remote.contains("googlesource") {
        ForgeTerm::ChangeRequest
    } else {
        ForgeTerm::PullRequest
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ForgeTermTexts {
    /// "Linked pull requests".
    pub linked: String,
    /// "Link pull request".
    pub link: String,
    /// "No linked pull requests."
    pub none_linked: String,
    /// "Pull request URL or #42".
    pub placeholder: String,
    pub prompt: String,
    pub invalid: String,
    /// "No open PR", when the branch has none.
    pub no_open_title: String,
    pub no_open_text: String,
    /// "Unable to open PR".
    pub open_failed_title: String,
    pub open_failed_text: String,
    pub link_failed: String,
    pub unlink_failed: String,
}

#[uniffi::export]
pub fn forge_term_texts(term: ForgeTerm) -> ForgeTermTexts {
    let (noun, title, short) = match term {
        ForgeTerm::PullRequest => ("pull request", "Pull request", "PR"),
        ForgeTerm::MergeRequest => ("merge request", "Merge request", "MR"),
        ForgeTerm::ChangeRequest => ("change request", "Change request", "change request"),
    };
    ForgeTermTexts {
        linked: format!("Linked {noun}s"),
        link: format!("Link {noun}"),
        none_linked: format!("No linked {noun}s."),
        placeholder: format!("{title} URL or #42"),
        prompt: format!("Paste a {noun} URL, or enter 123 / #123 for this thread's repository."),
        invalid: format!("Use a {noun} URL, 123, or #123."),
        no_open_title: format!("No open {short}"),
        no_open_text: format!("This branch does not have an open {noun}."),
        open_failed_title: format!("Unable to open {short}"),
        open_failed_text: format!("The {noun} could not be opened."),
        link_failed: format!("Couldn't link this {noun}"),
        unlink_failed: format!("Couldn't unlink this {noun}"),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum LinkCall {
    /// Links of every thread.
    Links,
    /// Addresses the user dismissed from this thread.
    Dismissed,
    /// Addresses this thread watches.
    Watched,
    /// `url`: `linked_pull_request_input`.
    Link {
        url: String,
    },
    Watch {
        url: String,
        watching: bool,
    },
    /// Unlinks what was linked by hand, dismisses what came from the branch.
    Remove {
        url: String,
    },
}

#[uniffi::export]
pub fn linked_pull_request_plan(thread_id: String, call: LinkCall) -> CallPlan {
    let route = |what: &str| format!("/api/threads/{thread_id}/links{what}");
    let plan = match call {
        LinkCall::Links => CallPlan::get("/api/thread-links").query("kind", "pr"),
        LinkCall::Dismissed => CallPlan::get(route("/dismissed")),
        LinkCall::Watched => CallPlan::get(route("/watched")),
        LinkCall::Link { url } => {
            CallPlan::post(route(""), json!({ "kind": "pr", "url": url })).seconds(60)
        }
        LinkCall::Watch { url, watching } => {
            CallPlan::post(route("/watch"), json!({ "url": url, "watching": watching }))
        }
        LinkCall::Remove { url } => CallPlan::new(RequestMethod::Delete, route(""))
            .body(json!({ "kind": "pr", "url": url })),
    };
    match plan.timeout_ms {
        60_000 => plan,
        _ => plan.seconds(10),
    }
}

/// The text under "Couldn't link this pull request": what the machine said, else "Try again.".
#[uniffi::export]
pub fn forge_refusal(status: u16, body: String) -> String {
    if status == 0 {
        "Try again.".into()
    } else {
        refusal(&body, "Try again.")
    }
}

/// What to send for "123", "#123" or an address; none when it names no pull request.
#[uniffi::export]
pub fn linked_pull_request_input(text: String) -> Option<String> {
    let text = trim(&text);
    let last = text.split(['/', '#']).rfind(|p| !p.is_empty())?;
    let number: u64 = last.parse().ok()?;
    let short = text.starts_with('#') || text.parse::<u64>().is_ok();
    Some(if short {
        format!("#{number}")
    } else {
        text.into()
    })
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkedPullRequest {
    pub number: u64,
    pub url: String,
    /// None: the forge did not answer for it.
    pub entry: Option<PullRequestListEntry>,
    /// Linked by hand, so "Unlink"; else found from the branch, so "Dismiss".
    pub by_hand: bool,
    pub watching: bool,
    pub is_open: bool,
    /// Its title, or "Waiting for host state".
    pub title: String,
    /// "fondation/app #12 · Draft".
    pub subtitle: String,
    pub repository: String,
    pub tone: ForgeTone,
    /// Read by a screen reader.
    pub spoken: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct LinkedPullRequests {
    pub lines: Vec<LinkedPullRequest>,
    /// "1 open · 2 linked".
    pub summary: String,
}

/// The answers of `LinkCall` and of the list (state all, limit 100). One that failed is none.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct LinkedPullRequestsInput {
    pub thread_id: String,
    pub project_id: Option<String>,
    pub branch: Option<String>,
    pub links_json: Option<String>,
    pub list_json: Option<String>,
    pub dismissed_json: Option<String>,
    pub watched_json: Option<String>,
}

fn texts(json: Option<String>) -> Vec<String> {
    json.and_then(|j| read(&j).ok()).unwrap_or_default()
}

fn repository(entry: Option<&PullRequestListEntry>, url: &str) -> String {
    if let Some(e) = entry.filter(|e| !e.repository.is_empty()) {
        return e.repository.clone();
    }
    let parts: Vec<&str> = url.split('/').filter(|p| !p.is_empty()).collect();
    match parts.iter().position(|p| *p == "pull") {
        Some(i) if i >= 2 => format!("{}/{}", parts[i - 2], parts[i - 1]),
        _ => String::new(),
    }
}

fn line(
    number: u64,
    url: String,
    entry: Option<PullRequestListEntry>,
    by_hand: bool,
    watching: bool,
) -> LinkedPullRequest {
    let e = entry.as_ref();
    let is_open = e.is_none_or(|e| e.state == "open");
    let repository = repository(e, &url);
    let state = e.map(|e| match e.state.as_str() {
        "merged" => "Merged",
        "closed" => "Closed",
        _ if e.is_draft => "Draft",
        _ => "Open",
    });
    let title = e.map(|e| e.title.clone());
    let mut spoken = vec![format!(
        "Pull request {number}, {}",
        title.as_deref().unwrap_or("waiting for host state")
    )];
    if let (Some(e), Some(state)) = (e, state) {
        spoken.push(state.into());
        if e.mergeability.eq_ignore_ascii_case("conflicting") {
            spoken.push(if e.base_branch.is_empty() {
                "has conflicts".into()
            } else {
                format!("conflicts with {}", e.base_branch)
            });
        }
    }
    if !repository.is_empty() {
        spoken.push(repository.clone());
    }
    if let Some(checks) = e
        .and_then(|e| e.checks_state.as_deref())
        .filter(|_| is_open)
    {
        spoken.push(
            match checks {
                "passing" => "checks passing",
                "failing" => "checks failing",
                _ => "checks pending",
            }
            .into(),
        );
    }
    LinkedPullRequest {
        number,
        by_hand,
        watching,
        is_open,
        title: title.unwrap_or_else(|| "Waiting for host state".into()),
        subtitle: match (e, state) {
            (Some(e), Some(state)) => format!("{} #{} · {state}", e.repository, e.number),
            _ => format!("#{number}"),
        },
        repository,
        tone: match state {
            Some("Merged") => ForgeTone::Merged,
            Some("Closed") => ForgeTone::Danger,
            Some("Open") => ForgeTone::Success,
            _ => ForgeTone::Muted,
        },
        spoken: spoken.join(", "),
        url,
        entry,
    }
}

#[uniffi::export]
pub fn linked_pull_requests(input: LinkedPullRequestsInput) -> LinkedPullRequests {
    #[derive(Deserialize)]
    struct Link {
        thread_id: String,
        url: String,
        number: Option<u64>,
        watching: Option<bool>,
    }
    let links: Vec<Link> = input
        .links_json
        .and_then(|j| read(&j).ok())
        .unwrap_or_default();
    let list = input
        .list_json
        .and_then(|j| crate::logic::git::pull_request_list(j).ok())
        .map(|l| l.items)
        .unwrap_or_default();
    let mine: Vec<PullRequestListEntry> = list
        .into_iter()
        .filter(|e| input.project_id.as_ref().is_none_or(|p| *p == e.project_id))
        .collect();
    let mut lines: Vec<LinkedPullRequest> = Vec::new();
    for l in links.into_iter().filter(|l| l.thread_id == input.thread_id) {
        let Some(number) = l.number else { continue };
        if lines.iter().any(|x| x.number == number) {
            continue;
        }
        let entry = mine.iter().find(|e| e.number == number).cloned();
        lines.push(line(number, l.url, entry, true, l.watching == Some(true)));
    }
    let (dismissed, watched) = (texts(input.dismissed_json), texts(input.watched_json));
    if let Some(branch) = input.branch.filter(|b| !b.is_empty()) {
        for e in mine {
            if e.head_branch == branch
                && !lines.iter().any(|x| x.number == e.number)
                && !dismissed.contains(&e.url)
            {
                let watching = watched.contains(&e.url);
                lines.push(line(e.number, e.url.clone(), Some(e), false, watching));
            }
        }
    }
    let open = lines.iter().filter(|l| l.is_open).count();
    LinkedPullRequests {
        summary: format!("{open} open · {} linked", lines.len()),
        lines,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn words_of_the_forge() {
        let of = |url: &str| forge_term(Some(url.into()));
        assert_eq!(of("git@gitlab.com:a/b.git"), ForgeTerm::MergeRequest);
        assert_eq!(of("https://x.googlesource.com/b"), ForgeTerm::ChangeRequest);
        assert_eq!(forge_term(None), ForgeTerm::PullRequest);
        let t = forge_term_texts(ForgeTerm::MergeRequest);
        assert_eq!(t.no_open_title, "No open MR");
        assert_eq!(t.invalid, "Use a merge request URL, 123, or #123.");
        assert_eq!(t.placeholder, "Merge request URL or #42");
    }

    #[test]
    fn inputs() {
        for (text, sent) in [
            (" 42 ", Some("#42")),
            ("#42", Some("#42")),
            (
                "https://github.com/a/b/pull/42",
                Some("https://github.com/a/b/pull/42"),
            ),
            ("https://github.com/a/b", None),
            ("", None),
        ] {
            assert_eq!(
                linked_pull_request_input(text.into()).as_deref(),
                sent,
                "{text}"
            );
        }
        let plan = linked_pull_request_plan("t".into(), LinkCall::Remove { url: "u".into() });
        assert_eq!(plan.method, RequestMethod::Delete);
        assert_eq!(plan.path, "/api/threads/t/links");
        assert_eq!(forge_refusal(400, " no \n".into()), "no");
        assert_eq!(forge_refusal(0, "timed out".into()), "Try again.");
    }

    #[test]
    fn lines_of_a_thread() {
        let entry = |number: u64, branch: &str, state: &str| {
            json!({ "project_id": "p", "project_title": "P", "host": "github.com",
                "repository": "a/b", "number": number, "title": format!("PR {number}"),
                "url": format!("https://github.com/a/b/pull/{number}"), "author": "me",
                "head_branch": branch, "base_branch": "main", "state": state, "is_draft": false,
                "mergeability": "conflicting", "additions": 1, "deletions": 0, "created_at": "",
                "updated_at": "", "viewer_review_requested": false, "labels": [],
                "review_decision": null, "checks_state": "failing", "visibility": null,
                "stack": null })
        };
        let list = json!({ "items": [entry(1, "x", "merged"), entry(2, "topic", "open"),
            entry(3, "topic", "open")], "errors": [], "gh_available": true, "viewer": "me",
            "has_more": false });
        let got = linked_pull_requests(LinkedPullRequestsInput {
            thread_id: "t".into(),
            project_id: Some("p".into()),
            branch: Some("topic".into()),
            links_json: Some(
                r##"[{"thread_id":"t","url":"https://github.com/a/b/pull/1","number":1,"watching":true},
                {"thread_id":"t","url":"https://github.com/c/d/pull/9","number":9,"watching":null},
                {"thread_id":"o","url":"#4","number":4,"watching":null}]"##
                    .into(),
            ),
            list_json: Some(list.to_string()),
            dismissed_json: Some(r#"["https://github.com/a/b/pull/3"]"#.into()),
            watched_json: Some(r#"["https://github.com/a/b/pull/2"]"#.into()),
        });
        assert_eq!(got.summary, "2 open · 3 linked");
        let seen: Vec<_> = got
            .lines
            .iter()
            .map(|l| (l.number, l.by_hand, l.watching, l.subtitle.as_str()))
            .collect();
        assert_eq!(
            seen,
            [
                (1, true, true, "a/b #1 · Merged"),
                (9, true, false, "#9"),
                (2, false, true, "a/b #2 · Open")
            ]
        );
        assert_eq!(got.lines[1].repository, "c/d");
        assert_eq!(
            got.lines[2].spoken,
            "Pull request 2, PR 2, Open, conflicts with main, a/b, checks failing"
        );
    }
}
