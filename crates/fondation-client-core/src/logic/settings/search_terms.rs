//! Search terms of the settings pages (APPLOGIC-005, `MobileSettingsSearchTerms.swift`): what
//! each page holds beyond the title of its row.

use crate::logic::swift;

#[rustfmt::skip]
const TERMS: &[(&str, &[&str])] = &[
    ("Fondation Account", &["sign in", "sign out", "login", "clerk", "connect"]),
    ("Remote control", &["servers", "connections", "pair", "add environment", "remote", "linked environments", "link machine", "tailscale"]),
    ("Notifications", &["push", "alerts", "live activity", "agent activity"]),
    ("Appearance", &["show usage consumed", "usage limits", "usage bars", "bar direction", "used", "remaining", "quota", "percent", "theme", "dark mode", "light mode", "colors", "font size", "text size", "code", "diffs", "terminal", "word break", "math", "tool calls in chat", "hide tool calls", "commands edits searches", "work log", "zen", "final answers only"]),
    ("Thread rows", &["thread list", "customize", "layout", "sidebar", "card", "branch", "worktree", "project name", "environment", "machine", "pull request", "issues", "provider", "agents", "subagents", "spacer", "hide", "row height"]),
    ("Navigation tabs", &["tabs", "tab order", "reorder", "hide tabs"]),
    ("Keyboard", &["return key", "send message", "new line", "hardware keyboard"]),
    ("Voice", &["microphone", "dictation", "transcription", "transcribe on", "transcription model", "this device", "environment", "on-device", "audio input", "preferred microphone", "microphone order", "bluetooth", "read aloud", "text to speech", "speech provider"]),
    ("Scheduled tasks", &["automations", "schedule", "cron", "recurring", "webhook"]),
    ("Projects", &["project", "overview", "checkouts", "delete project", "pin", "pinned projects"]),
    ("General", &["language", "locale", "translation", "english", "project grouping", "group projects", "organization", "sidebar", "working section", "new threads", "last project", "open on launch", "startup", "launch", "new chat", "last chat"]),
    ("Threads", &["new threads", "default workspace", "default permissions", "access", "response streaming", "preview browser", "browser access", "auto-settle", "settle", "snooze", "usage limits", "auto-resume", "thread behavior"]),
    ("Chat", &["follow-ups", "queue", "steer", "while the agent is running", "attachments", "resize image attachments", "image resizing", "downscale", "2000px", "full resolution", "original size", "opening threads", "last message", "haptics", "streaming haptics", "vibration", "vibrate"]),
    ("Archive", &["archive", "archived", "restore", "unarchive"]),
    ("Providers", &["provider accounts", "codex", "claude", "cursor", "opencode", "sign in", "login", "auth"]),
    ("Source control & issues", &["git", "pull requests", "co-authors", "agent credits", "default branch", "automatically pull", "clone into host folders", "ghq"]),
    ("Worktrees", &["worktree", "branch naming", "branch prefix", "submodules", "start from remote"]),
    ("Labs", &["beta", "boring sidebar", "group by project", "project folders", "fast worktree checkout", "clone cache", "background compaction", "agent feedback"]),
    ("Maintenance", &["updates", "provider updates", "restart", "manage environments"]),
    ("About", &["version", "diagnostics", "client storage", "cache", "legal", "privacy", "terms", "open source licenses"]),
];

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SettingsSearchTerms {
    /// Title of the page.
    pub page: String,
    pub terms: Vec<String>,
}

#[uniffi::export]
pub fn settings_search_terms() -> Vec<SettingsSearchTerms> {
    TERMS
        .iter()
        .map(|(page, terms)| SettingsSearchTerms {
            page: page.to_string(),
            terms: terms.iter().map(|t| t.to_string()).collect(),
        })
        .collect()
}

/// A row of the settings home.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SettingsSearchEntry {
    pub title: String,
    pub keywords: Vec<String>,
    /// Page the row opens when it is not its title.
    pub route: Option<String>,
}

fn terms_of(page: &str) -> impl Iterator<Item = &'static str> {
    let terms = TERMS.iter().find(|t| t.0 == page).map_or(&[][..], |t| t.1);
    terms.iter().copied()
}

/// Positions of the entries a query finds: titles that start with it, then terms equal to it or
/// starting with it, then titles and terms that contain it; the list's order breaks ties. Case
/// and accents do not count.
#[uniffi::export]
pub fn search_settings(query: String, entries: Vec<SettingsSearchEntry>) -> Vec<u32> {
    let q = swift::fold(swift::trim(&query));
    if q.is_empty() {
        return Vec::new();
    }
    let rank = |e: &SettingsSearchEntry| {
        let title = swift::fold(&e.title);
        let pages = [Some(e.title.as_str()), e.route.as_deref()];
        let terms: Vec<String> = e
            .keywords
            .iter()
            .map(|k| swift::fold(k))
            .chain(
                pages
                    .into_iter()
                    .flatten()
                    .flat_map(terms_of)
                    .map(swift::fold),
            )
            .collect();
        if title.starts_with(&q) {
            Some(0)
        } else if terms.iter().any(|t| t.starts_with(&q)) {
            Some(1)
        } else if title.contains(&q) {
            Some(2)
        } else if terms.iter().any(|t| t.contains(&q)) {
            Some(3)
        } else {
            None
        }
    };
    let mut hits: Vec<(i32, u32)> = entries
        .iter()
        .enumerate()
        .filter_map(|(i, e)| Some((rank(e)?, i as u32)))
        .collect();
    hits.sort_unstable();
    hits.into_iter().map(|h| h.1).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_page_has_terms_once() {
        let all = settings_search_terms();
        assert_eq!(all.len(), 20);
        let pages: std::collections::HashSet<_> = all.iter().map(|p| &p.page).collect();
        assert_eq!(pages.len(), all.len());
        assert!(all.iter().all(|p| !p.terms.is_empty()));
        assert!(
            all.iter()
                .any(|p| p.page == "Labs" && p.terms.contains(&"clone cache".into()))
        );
    }

    /// Written from `MSHomeIndex.search`.
    #[test]
    fn titles_come_before_terms() {
        let e = |title: &str, keywords: &[&str], route: Option<&str>| SettingsSearchEntry {
            title: title.into(),
            keywords: keywords.iter().map(|k| k.to_string()).collect(),
            route: route.map(Into::into),
        };
        let entries = vec![
            e("About", &[], None),
            e("Voice", &[], None),
            e("My archive", &[], None),
            e("Old chats", &[], Some("Archive")),
            e("Archive", &[], None),
            e("Files", &["Unarchive all"], None),
        ];
        let find = |q: &str| search_settings(q.into(), entries.clone());
        assert_eq!(find(" ÀRCHIV "), [4, 3, 2, 5]);
        assert_eq!(find("microphone"), [1]);
        assert!(find("  ").is_empty());
    }
}
