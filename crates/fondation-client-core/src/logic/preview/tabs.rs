//! The tabs of the machine's browser in the panel of a desktop: which one shows, and when an agent's
//! page opens the panel (`ServerBrowserPanel.swift`, `BrowserLocalhost.swift`).

use std::collections::HashMap;
use std::sync::Mutex;

use serde_json::Value;

use crate::client::lock;
use crate::logic::fields::Fields;

/// A tab of `GET /api/preview`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewTab {
    pub id: String,
    pub url: String,
    pub title: String,
    /// It runs in the browser of the machine: the apps show it as a stream.
    pub headless: bool,
    pub thread_id: Option<String>,
}

/// `None`: not a list of tabs.
#[uniffi::export]
pub fn preview_tabs(json: String) -> Option<Vec<PreviewTab>> {
    let v: Value = serde_json::from_str(&json).ok()?;
    let read = |v| {
        let f = Fields::of(v)?;
        Some(PreviewTab {
            id: f.text("tab_id")?,
            url: f.text("url").unwrap_or_default(),
            title: f.text("title").unwrap_or_default(),
            headless: f.flag("headless") == Some(true),
            thread_id: f.text("thread_id").filter(|t| !t.is_empty()),
        })
    };
    v.as_array()?.iter().map(read).collect()
}

fn is_of(tab: &PreviewTab, thread: Option<&String>) -> bool {
    tab.headless && (tab.thread_id.is_none() || tab.thread_id.as_ref() == thread)
}

/// The tabs the agents drive for the open thread.
#[uniffi::export]
pub fn agent_preview_tabs(tabs: Vec<PreviewTab>, thread_id: Option<String>) -> Vec<PreviewTab> {
    let mut tabs = tabs;
    tabs.retain(|t| is_of(t, thread_id.as_ref()));
    tabs
}

/// The tab the panel shows: the one asked for, else the last one of the thread. None: the browser of
/// this device shows in its place.
#[uniffi::export]
pub fn shown_preview_tab(
    tabs: Vec<PreviewTab>,
    requested: Option<String>,
    thread_id: Option<String>,
) -> Option<PreviewTab> {
    let asked = tabs
        .iter()
        .find(|t| t.headless && Some(&t.id) == requested.as_ref());
    let shown = asked.or_else(|| tabs.iter().rfind(|t| is_of(t, thread_id.as_ref())));
    shown.cloned()
}

/// Says when an agent opens a page for the open thread. One per machine.
#[derive(Default, uniffi::Object)]
pub struct PreviewTabWatch {
    /// The address of each tab, once a list was read.
    seen: Mutex<Option<HashMap<String, String>>>,
}

#[uniffi::export]
impl PreviewTabWatch {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// A new list. The id of the tab to show: a new one, or one that went elsewhere. The tabs of the
    /// first list open nothing.
    pub fn apply(&self, tabs: Vec<PreviewTab>, thread_id: Option<String>) -> Option<String> {
        let mut seen = lock(&self.seen);
        let opened = seen.as_ref().and_then(|before| {
            tabs.iter().rfind(|t| {
                is_of(t, thread_id.as_ref())
                    && !matches!(t.url.as_str(), "" | "about:blank")
                    && before.get(&t.id) != Some(&t.url)
            })
        });
        let opened = opened.map(|t| t.id.clone());
        let server = tabs.into_iter().filter(|t| t.headless);
        *seen = Some(server.map(|t| (t.id, t.url)).collect());
        opened
    }
}

/// The port of a page of the machine itself: `http://localhost:3000`. None: another host.
#[uniffi::export]
pub fn localhost_page_port(url: String) -> Option<u16> {
    let url = reqwest::Url::parse(&url).ok()?;
    matches!(url.host_str()?, "localhost" | "127.0.0.1" | "[::1]")
        .then(|| url.port_or_known_default())?
}

/// Written from the Swift views: they have no Swift tests.
#[cfg(test)]
mod tests {
    use super::*;

    fn tabs(json: &str) -> Vec<PreviewTab> {
        preview_tabs(json.into()).unwrap()
    }

    #[test]
    fn the_last_tab_of_the_thread_shows() {
        let list = tabs(
            r#"[{"tab_id":"a","url":"https://a","title":"A","headless":true,"thread_id":"t1"},
                {"tab_id":"b","url":"https://b","headless":true},
                {"tab_id":"c","url":"https://c","headless":true,"thread_id":"t2"},
                {"tab_id":"d","url":"https://d","thread_id":"t1"}]"#,
        );
        let shown = |asked: Option<&str>, thread: Option<&str>| {
            shown_preview_tab(list.clone(), asked.map(Into::into), thread.map(Into::into))
                .map(|t| t.id)
        };
        assert_eq!(shown(None, Some("t1")).as_deref(), Some("b"));
        assert_eq!(shown(Some("a"), Some("t2")).as_deref(), Some("a"));
        assert_eq!(shown(Some("gone"), Some("t2")).as_deref(), Some("c"));
        assert_eq!(shown(Some("d"), None).as_deref(), Some("b"));
        assert_eq!(agent_preview_tabs(list.clone(), Some("t1".into())).len(), 2);
        assert_eq!(preview_tabs("{}".into()), None);
    }

    #[test]
    fn a_page_of_an_agent_opens_once() {
        let watch = PreviewTabWatch::new();
        let tab = |id: &str, url: &str, thread: &str| PreviewTab {
            id: id.into(),
            url: url.into(),
            title: String::new(),
            headless: true,
            thread_id: Some(thread.into()),
        };
        let see = |list: Vec<PreviewTab>| watch.apply(list, Some("t".into()));
        assert_eq!(see(vec![tab("a", "https://a", "t")]), None);
        let blank = vec![tab("a", "https://a", "t"), tab("b", "about:blank", "t")];
        assert_eq!(see(blank), None);
        let two = vec![tab("a", "https://a", "t"), tab("b", "https://b", "t")];
        assert_eq!(see(two.clone()).as_deref(), Some("b"));
        assert_eq!(see(two), None);
        assert_eq!(see(vec![tab("c", "https://c", "other")]), None);
        assert_eq!(see(vec![tab("a", "https://z", "t")]).as_deref(), Some("a"));
    }

    #[test]
    fn only_a_page_of_the_machine_has_a_port() {
        let port = |url: &str| localhost_page_port(url.into());
        assert_eq!(port("http://localhost:3000/a"), Some(3000));
        assert_eq!(port("https://127.0.0.1"), Some(443));
        assert_eq!(port("http://[::1]:8080"), Some(8080));
        assert_eq!(port("https://example.test:3000"), None);
        assert_eq!(port("about:blank"), None);
    }
}
