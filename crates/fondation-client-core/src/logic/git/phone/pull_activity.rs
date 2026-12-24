//! The activity of a pull request: commits, comments, reviews and discussions, what the filters
//! hide, the reactions, and the attachments of a description.

use std::collections::BTreeMap;
use std::sync::LazyLock;

use regex::Regex;
use serde::Deserialize;

use super::short_age;
use crate::logic::error::LogicError;
use crate::logic::plan::read;
use crate::logic::swift_text::prefix;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullActivityFilter {
    /// all, comments or commits.
    pub kind: String,
    pub bots: bool,
    /// Shows what is resolved or dismissed too.
    pub resolved: bool,
    pub newest_first: bool,
}

#[uniffi::export]
pub fn default_pull_activity_filter() -> PullActivityFilter {
    PullActivityFilter {
        kind: "all".into(),
        bots: true,
        resolved: false,
        newest_first: false,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PullThreadComment {
    pub id: String,
    pub database_id: Option<u64>,
    pub author: String,
    pub body: String,
    pub created_at: String,
    pub url: String,
    #[serde(skip)]
    pub age: String,
}

/// A review thread on a line.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PullThread {
    pub id: String,
    pub resolved: bool,
    pub outdated: bool,
    pub path: String,
    pub line: Option<u64>,
    pub side: String,
    pub total_comments: u64,
    pub comments: Vec<PullThreadComment>,
    /// "src/a.rs:12".
    #[serde(skip)]
    pub place: String,
    /// Outdated, Resolved or Unresolved.
    #[serde(skip)]
    pub state: String,
    /// Drawn in the warning color.
    #[serde(skip)]
    pub is_waiting: bool,
    /// Comments the machine did not send.
    #[serde(skip)]
    pub has_more: bool,
}

/// `MobileForgeCall::ReviewThreads`.
#[uniffi::export]
pub fn pull_threads(json: String, now_ms: i64) -> Result<Vec<PullThread>, LogicError> {
    let mut all: Vec<PullThread> = read(&json)?;
    for t in &mut all {
        t.place = match t.line {
            Some(line) => format!("{}:{line}", t.path),
            None => t.path.clone(),
        };
        t.state = match () {
            _ if t.outdated => "Outdated",
            _ if t.resolved => "Resolved",
            _ => "Unresolved",
        }
        .into();
        t.is_waiting = !t.outdated && !t.resolved;
        t.has_more = t.total_comments > t.comments.len() as u64;
        for c in &mut t.comments {
            c.age = short_age(&c.created_at, now_ms);
        }
    }
    Ok(all)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PullActivityKind {
    Commit,
    Comment,
    Review,
    Discussion,
    /// Merged, closed: a card without a verb.
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullActivityRow {
    pub id: String,
    pub kind: PullActivityKind,
    /// None: "Unknown author".
    pub author: Option<String>,
    pub age: String,
    pub text: String,
    /// "approved", "started a discussion".
    pub verb: Option<String>,
    /// Of a commit.
    pub sha: Option<String>,
    /// To react to it or change it; none when the forge gives no id.
    pub comment_id: Option<u64>,
    /// Written by the account of the machine.
    pub is_mine: bool,
    pub thread: Option<PullThread>,
    pub more_replies: u64,
    pub spoken: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct PullActivity {
    pub rows: Vec<PullActivityRow>,
    /// "3 hidden" by the switches.
    pub hidden: Option<String>,
    /// Counts under the description: name, emoji, count.
    pub reactions: Vec<PullReaction>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullReaction {
    pub name: String,
    pub emoji: String,
    pub count: i64,
}

const REACTIONS: [(&str, &str); 8] = [
    ("thumbs-up", "👍"),
    ("thumbs-down", "👎"),
    ("laugh", "😄"),
    ("hooray", "🎉"),
    ("confused", "😕"),
    ("heart", "❤️"),
    ("rocket", "🚀"),
    ("eyes", "👀"),
];

/// The eight reactions, in menu order.
#[uniffi::export]
pub fn pull_reactions() -> Vec<PullReaction> {
    let one = |(name, emoji): (&str, &str)| PullReaction {
        name: name.into(),
        emoji: emoji.into(),
        count: 0,
    };
    REACTIONS.into_iter().map(one).collect()
}

#[derive(Deserialize)]
struct Meta {
    viewer: Option<String>,
    comments: Vec<MetaComment>,
    reactions: Option<BTreeMap<String, i64>>,
}

#[derive(Deserialize)]
struct MetaComment {
    comment_id: Option<u64>,
    author: String,
    created_at: String,
    minimized: bool,
}

fn is_bot(author: &str) -> bool {
    author.ends_with("[bot]") || author == "github-actions" || author == "dependabot"
}

/// `detail_json`: `MobileForgeCall::Detail`. `threads_json`, `meta_json`: `ReviewThreads` and
/// `CommentMeta`, none when they failed.
#[uniffi::export]
pub fn pull_activity(
    detail_json: String,
    threads_json: Option<String>,
    meta_json: Option<String>,
    filter: PullActivityFilter,
    now_ms: i64,
) -> Result<PullActivity, LogicError> {
    struct Seen {
        row: PullActivityRow,
        at: String,
        minimized: bool,
    }
    let pr = crate::logic::git::forge_pull_request(detail_json)?.pull_request;
    let threads = threads_json
        .and_then(|j| pull_threads(j, now_ms).ok())
        .unwrap_or_default();
    let meta: Option<Meta> = meta_json.and_then(|j| read(&j).ok());
    let viewer = meta.as_ref().and_then(|m| m.viewer.as_deref());
    let mut all: Vec<Seen> = Vec::new();
    for (i, t) in pr.timeline.into_iter().enumerate() {
        if t.kind == "opened" {
            continue;
        }
        let known = meta.as_ref().and_then(|m| {
            m.comments
                .iter()
                .find(|c| c.author == t.author && c.created_at == t.at)
        });
        let kind = match t.kind.as_str() {
            "commit" => PullActivityKind::Commit,
            "comment" => PullActivityKind::Comment,
            "review" => PullActivityKind::Review,
            _ => PullActivityKind::Other,
        };
        let verb = (kind == PullActivityKind::Review)
            .then(|| match t.detail.as_deref()? {
                "APPROVED" => Some("approved"),
                "CHANGES_REQUESTED" => Some("requested changes"),
                "COMMENTED" => Some("commented"),
                _ => Some("reviewed"),
            })
            .flatten();
        let sha = t.detail.filter(|_| kind == PullActivityKind::Commit);
        all.push(Seen {
            minimized: known.is_some_and(|c| c.minimized),
            row: PullActivityRow {
                id: format!("t{i}"),
                kind,
                age: short_age(&t.at, now_ms),
                spoken: match kind {
                    PullActivityKind::Commit => format!(
                        "View commit {}, {}",
                        prefix(sha.as_deref().unwrap_or(""), 7),
                        t.text
                    ),
                    _ => String::new(),
                },
                text: t.text,
                verb: verb.map(Into::into),
                sha,
                comment_id: known.and_then(|c| c.comment_id),
                is_mine: known.is_some_and(|c| Some(c.author.as_str()) == viewer),
                thread: None,
                more_replies: 0,
                author: Some(t.author).filter(|a| !a.is_empty()),
            },
            at: t.at,
        });
    }
    for t in threads {
        let first = t.comments.first();
        all.push(Seen {
            at: first.map(|c| c.created_at.clone()).unwrap_or_default(),
            minimized: t.resolved,
            row: PullActivityRow {
                id: t.id.clone(),
                kind: PullActivityKind::Discussion,
                author: first.map(|c| c.author.clone()).filter(|a| !a.is_empty()),
                age: first.map(|c| c.age.clone()).unwrap_or_default(),
                text: first.map(|c| c.body.clone()).unwrap_or_default(),
                verb: Some("started a discussion".into()),
                sha: None,
                comment_id: None,
                is_mine: false,
                more_replies: t.total_comments.saturating_sub(1),
                spoken: format!(
                    "Open {} discussion in {}",
                    if t.resolved { "resolved" } else { "unresolved" },
                    t.path
                ),
                thread: Some(t),
            },
        });
    }
    let of_kind = |r: &PullActivityRow| match filter.kind.as_str() {
        "comments" => matches!(
            r.kind,
            PullActivityKind::Comment | PullActivityKind::Review | PullActivityKind::Discussion
        ),
        "commits" => r.kind == PullActivityKind::Commit,
        _ => true,
    };
    let all: Vec<Seen> = all.into_iter().filter(|s| of_kind(&s.row)).collect();
    let before = all.len();
    let mut shown: Vec<Seen> = all
        .into_iter()
        .filter(|s| filter.bots || !s.row.author.as_deref().is_some_and(is_bot))
        .filter(|s| filter.resolved || !s.minimized)
        .collect();
    let hidden = before - shown.len();
    if filter.newest_first {
        shown.sort_by(|a, b| b.at.cmp(&a.at));
    } else {
        shown.sort_by(|a, b| a.at.cmp(&b.at));
    }
    let counts = meta.and_then(|m| m.reactions).unwrap_or_default();
    Ok(PullActivity {
        rows: shown.into_iter().map(|s| s.row).collect(),
        hidden: (hidden > 0).then(|| format!("{hidden} hidden")),
        reactions: counts
            .into_iter()
            .map(|(name, count)| PullReaction {
                emoji: REACTIONS
                    .iter()
                    .find(|(n, _)| *n == name)
                    .map_or(name.clone(), |(_, e)| (*e).into()),
                name,
                count,
            })
            .collect(),
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PullAttachmentKind {
    Image,
    Video,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullAttachment {
    pub url: String,
    pub caption: String,
    pub kind: PullAttachmentKind,
}

fn is_web(url: &str) -> bool {
    url.starts_with("https://") || url.starts_with("http://")
}

fn file_name(url: &str) -> String {
    let path = url.split(['?', '#']).next().unwrap_or(url);
    match path.split('/').rfind(|p| !p.is_empty()) {
        Some(last) if last.contains('.') => {
            crate::logic::percent::decode(last).unwrap_or_else(|| last.into())
        }
        _ => String::new(),
    }
}

fn kind_of(name: &str) -> PullAttachmentKind {
    let name = name.to_lowercase();
    let ends = |all: &[&str]| all.iter().any(|e| name.ends_with(e));
    if ends(&[".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic"]) {
        PullAttachmentKind::Image
    } else if ends(&[".mp4", ".mov", ".webm", ".m4v"]) {
        PullAttachmentKind::Video
    } else {
        PullAttachmentKind::Unknown
    }
}

/// Images, videos and lone attachment links of a description, without the badges of the bots.
#[uniffi::export]
pub fn pull_attachments(markdown: String) -> Vec<PullAttachment> {
    static IMAGE: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r#"!\[([^\]]*)\]\(\s*<?([^)\s>]+)>?(?:\s+"([^"]*)")?\s*\)"#).unwrap()
    });
    static IMG: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r#"(?i)<img\b[^>]*?src\s*=\s*"([^"]+)"[^>]*>"#).unwrap());
    static ALT: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r#"(?i)alt\s*=\s*"([^"]*)""#).unwrap());
    static VIDEO: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r#"(?i)<video\b[^>]*?src\s*=\s*"([^"]+)"[^>]*>"#).unwrap());
    use PullAttachmentKind::*;
    let mut out: Vec<PullAttachment> = Vec::new();
    let mut add = |url: &str, caption: &str, none: &str, kind| {
        let badge = ["shields.io", "badge", "codecov.io"];
        if is_web(url)
            && !badge.iter().any(|b| url.contains(b))
            && !out.iter().any(|a| a.url == url)
        {
            out.push(PullAttachment {
                url: url.into(),
                caption: if caption.is_empty() { none } else { caption }.into(),
                kind,
            });
        }
    };
    for m in IMAGE.captures_iter(&markdown) {
        let text = |i| m.get(i).map_or("", |g| g.as_str());
        let caption = if text(1).is_empty() { text(3) } else { text(1) };
        add(text(2), caption, "Image", Image);
    }
    for m in IMG.captures_iter(&markdown) {
        let alt = ALT.captures(&m[0]).map(|a| a[1].to_string());
        add(&m[1], &alt.unwrap_or_default(), "Image", Image);
    }
    for m in VIDEO.captures_iter(&markdown) {
        add(&m[1], &file_name(&m[1]), "Video", Video);
    }
    for line in markdown.lines().map(str::trim) {
        let lone = is_web(line)
            && !line.contains(' ')
            && (line.contains("/user-attachments/") || line.contains("/assets/"));
        if lone {
            let name = file_name(line);
            let kind = kind_of(&name);
            let none = match kind {
                Image => "Image",
                Video => "Video",
                Unknown => "Attachment",
            };
            add(line, &name, none, kind);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn detail() -> String {
        let entry = |kind: &str, author: &str, at: &str, text: &str, detail: Option<&str>| json!({ "kind": kind, "author": author, "at": at, "text": text, "detail": detail });
        json!({ "number": 12, "title": "Add", "state": "OPEN", "body": "", "author": "ann",
            "head_ref": "t", "base_ref": "main", "url": "u", "is_draft": false,
            "review_decision": null, "additions": 0, "deletions": 0, "changed_files": 0,
            "created_at": "", "updated_at": "", "merged_at": null, "closed_at": null,
            "mergeable": "", "merge_state_status": "", "labels": [], "reviewers": [],
            "checks": [], "comments": [], "files": [], "checkout_command": "",
            "timeline": [entry("opened", "ann", "1", "", None),
                entry("commit", "ann", "2", "First", Some("0123456789")),
                entry("comment", "me", "3", "Hello", None),
                entry("comment", "ci[bot]", "4", "Done", None),
                entry("review", "bob", "6", "", Some("APPROVED"))] })
        .to_string()
    }

    #[test]
    fn rows_and_filters() {
        let threads = json!([
            { "id": "a", "resolved": false, "outdated": false, "path": "src/a.rs", "line": 4,
              "side": "RIGHT", "total_comments": 3, "comments": [{ "id": "c", "database_id": 1,
              "author": "bob", "body": "Why?", "created_at": "5", "url": "" }] },
            { "id": "b", "resolved": true, "outdated": false, "path": "b", "line": null,
              "side": "RIGHT", "total_comments": 1, "comments": [] }])
        .to_string();
        let meta = json!({ "viewer": "me", "reactions": { "heart": 2 }, "comments": [
            { "url": "", "comment_id": 9, "author": "me", "created_at": "3", "minimized": false,
              "reason": null }] })
        .to_string();
        let get = |change: fn(&mut PullActivityFilter)| {
            let mut f = default_pull_activity_filter();
            change(&mut f);
            pull_activity(detail(), Some(threads.clone()), Some(meta.clone()), f, 0).unwrap()
        };
        let all = get(|_| {});
        let ids: Vec<_> = all.rows.iter().map(|r| r.id.as_str()).collect();
        assert_eq!(ids, ["t1", "t2", "t3", "a", "t4"]);
        assert_eq!(all.hidden.as_deref(), Some("1 hidden"));
        assert_eq!(all.rows[0].spoken, "View commit 0123456, First");
        assert!(all.rows[1].is_mine);
        assert_eq!(all.rows[1].comment_id, Some(9));
        assert_eq!(all.rows[4].verb.as_deref(), Some("approved"));
        let talk = &all.rows[3];
        assert_eq!(
            (talk.more_replies, talk.spoken.as_str()),
            (2, "Open unresolved discussion in src/a.rs")
        );
        let thread = talk.thread.as_ref().unwrap();
        assert_eq!(
            (thread.place.as_str(), thread.state.as_str()),
            ("src/a.rs:4", "Unresolved")
        );
        assert!(thread.has_more);
        assert_eq!(all.reactions[0].emoji, "❤️");
        let commits = get(|f| f.kind = "commits".into());
        assert_eq!((commits.rows.len(), commits.hidden), (1, None));
        let no_bots = get(|f| {
            f.bots = false;
            f.resolved = true;
            f.newest_first = true;
        });
        assert_eq!(no_bots.rows[0].id, "t4");
        assert_eq!(no_bots.hidden.as_deref(), Some("1 hidden"));
    }

    #[test]
    fn attachments() {
        let md = "![Shot](https://x/a.png \"T\")\n![](https://img.shields.io/b.svg)\n\
            <img width=\"3\" src=\"https://x/b.png\" alt=\"Two\">\n\
            <video src=\"https://x/my%20clip.mp4\"></video>\n\
            https://github.com/user-attachments/assets/1234\nhttps://x/a.png\n![r](local.png)";
        let got: Vec<_> = pull_attachments(md.into())
            .into_iter()
            .map(|a| (a.caption, a.kind))
            .collect();
        use PullAttachmentKind::*;
        assert_eq!(
            got,
            [
                ("Shot".into(), Image),
                ("Two".into(), Image),
                ("my clip.mp4".to_string(), Video),
                ("Attachment".into(), Unknown)
            ]
        );
    }
}
