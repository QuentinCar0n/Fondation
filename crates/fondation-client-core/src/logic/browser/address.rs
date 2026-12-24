//! The address bar, the history of a tab and the pages used lately.

use serde_json::{Value, json};

use crate::logic::fields::Fields;
use crate::logic::markdown::{url_host, written_host};
use crate::logic::percent;
use crate::logic::search::browser_search_url;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

const RECENTS: &str = "fondation.browser.recent";
const RECENTS_KEPT: usize = 12;
/// Characters of an address (RFC 3986) beyond letters and digits. The others are escaped.
const URL_ALLOWED: &str = "-._~:/?#[]@!$&'()*+,;=%";

/// The pages of a tab.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct BrowserHistory {
    pub urls: Vec<String>,
    /// Page shown. Meaningless while `urls` is empty.
    pub index: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BrowserHistoryView {
    /// Page shown, and text of the address bar.
    pub url: Option<String>,
    pub can_go_back: bool,
    pub can_go_forward: bool,
}

#[uniffi::export]
pub fn browser_history_view(history: BrowserHistory) -> BrowserHistoryView {
    let i = history.index as usize;
    BrowserHistoryView {
        url: history.urls.get(i).cloned(),
        can_go_back: i > 0,
        can_go_forward: i + 1 < history.urls.len(),
    }
}

/// `step`: -1 for back, 1 for forward. Outside of the history nothing moves.
#[uniffi::export]
pub fn browser_history_go(mut history: BrowserHistory, step: i32) -> BrowserHistory {
    if let Some(i) = history.index.checked_add_signed(step)
        && (i as usize) < history.urls.len()
    {
        history.index = i;
    }
    history
}

/// `URL(string:)`, then `absoluteString`.
fn page_url(text: &str) -> Option<String> {
    let escaped = percent::encode(text, URL_ALLOWED);
    let url = reqwest::Url::parse(text).ok()?;
    let host = written_host(text).unwrap_or_default();
    Some(if host.is_ascii() { escaped } else { url.into() })
}

/// The address a text of the bar means: an address, a host, or words to search. `None`: nothing to
/// open.
#[uniffi::export]
pub fn browser_address(state: &DeviceState, input: String) -> Option<String> {
    let text = swift::trim(&input);
    let first = text.chars().next()?;
    if text.contains("://") {
        return page_url(text);
    }
    let local = text.starts_with("localhost") || swift::is_number(first);
    page_url(&if local {
        format!("http://{text}")
    } else if text.contains('.') {
        format!("https://{text}")
    } else {
        browser_search_url(state, text.into())
    })
}

/// Opens a text of the address bar: the page goes to the recents, and the pages ahead are dropped.
/// `None`: nothing to open.
#[uniffi::export]
pub fn browser_navigate(
    state: &DeviceState,
    mut history: BrowserHistory,
    input: String,
) -> Result<Option<BrowserHistory>, StateError> {
    let Some(url) = browser_address(state, input) else {
        return Ok(None);
    };
    browser_record_recent(state, url.clone(), None)?;
    if !history.urls.is_empty() {
        history.urls.truncate(history.index as usize + 1);
    }
    history.urls.push(url);
    history.index = history.urls.len() as u32 - 1;
    Ok(Some(history))
}

/// A page of "Recently used".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BrowserRecent {
    pub url: String,
    /// The title of the page, else its host.
    pub title: String,
    pub host: String,
    /// On this machine or the local network.
    pub is_local: bool,
}

fn load(state: &DeviceState) -> Vec<(String, String)> {
    let Some(Value::Array(list)) = state.pref(RECENTS) else {
        return vec![];
    };
    let read = |v: &Value| {
        let f = Fields::of(v)?;
        Some((f.text("url")?, f.text("title")?))
    };
    list.iter()
        .map(read)
        .collect::<Option<_>>()
        .unwrap_or_default()
}

fn save(state: &DeviceState, list: &[(String, String)]) -> Result<(), StateError> {
    let list = list
        .iter()
        .map(|(url, title)| json!({"url": url, "title": title}));
    state.set_pref(RECENTS, list.collect())
}

/// The last twelve pages, the newest first.
#[uniffi::export]
pub fn browser_recents(state: &DeviceState) -> Vec<BrowserRecent> {
    load(state)
        .into_iter()
        .map(|(url, title)| {
            let known = url_host(&url).filter(|h| !h.is_empty());
            let is_local = known.as_deref().is_some_and(|h| {
                matches!(h, "localhost" | "127.0.0.1" | "0.0.0.0") || h.ends_with(".local")
            });
            let host = known.unwrap_or_else(|| url.clone());
            BrowserRecent {
                title: if title.is_empty() {
                    host.clone()
                } else {
                    title
                },
                host,
                is_local,
                url,
            }
        })
        .collect()
}

/// Adds a page, or brings it back to the front. Without a `title` the known one stays. Only http
/// and https are kept.
#[uniffi::export]
pub fn browser_record_recent(
    state: &DeviceState,
    url: String,
    title: Option<String>,
) -> Result<(), StateError> {
    let scheme = url.split(':').next().unwrap_or_default().to_lowercase();
    if !matches!(scheme.as_str(), "http" | "https") {
        return Ok(());
    }
    let mut list = load(state);
    let known = list.iter().find(|(u, _)| *u == url).map(|(_, t)| t.clone());
    list.retain(|(u, _)| *u != url);
    list.insert(0, (url, title.or(known).unwrap_or_default()));
    list.truncate(RECENTS_KEPT);
    save(state, &list)
}

#[uniffi::export]
pub fn browser_remove_recent(state: &DeviceState, url: String) -> Result<(), StateError> {
    let mut list = load(state);
    list.retain(|(u, _)| *u != url);
    save(state, &list)
}

#[uniffi::export]
pub fn browser_clear_recents(state: &DeviceState) -> Result<(), StateError> {
    state.remove_pref(RECENTS)
}

/// Written from `navigate` and `BrowserRecent`.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_address_bar_tells_hosts_from_words() {
        let d = DeviceState::in_memory();
        let at = |s: &str| browser_address(&d, s.into());
        for (input, url) in [
            ("localhost:3000", "http://localhost:3000"),
            ("127.0.0.1:80/x", "http://127.0.0.1:80/x"),
            ("8080", "http://8080"),
            (" example.com/a b ", "https://example.com/a%20b"),
            ("https://é.fr/ü", "https://xn--9ca.fr/%C3%BC"),
            ("file:///tmp/a", "file:///tmp/a"),
            ("rust book", "https://duckduckgo.com/?q=rust%20book"),
        ] {
            assert_eq!(at(input).as_deref(), Some(url), "{input}");
        }
        assert_eq!(at("  "), None);
        assert_eq!(at("http://"), None);
    }

    #[test]
    fn a_new_page_drops_the_pages_ahead() {
        let d = DeviceState::in_memory();
        let go = |h: BrowserHistory, s: &str| browser_navigate(&d, h, s.into()).unwrap().unwrap();
        let mut h = go(BrowserHistory::default(), "a.com");
        h = go(h, "b.com");
        h = go(h, "c.com");
        h = browser_history_go(h, -1);
        h = browser_history_go(h, -1);
        assert_eq!(browser_history_go(h.clone(), -1), h);
        let v = browser_history_view(h.clone());
        assert_eq!(v.url.as_deref(), Some("https://a.com"));
        assert!(!v.can_go_back && v.can_go_forward);
        h = go(h, "d.com");
        assert_eq!(h.urls, ["https://a.com", "https://d.com"]);
        assert_eq!(h.index, 1);
        assert_eq!(browser_navigate(&d, h, "".into()).unwrap(), None);
    }

    #[test]
    fn recents_keep_twelve_pages_and_known_titles() {
        let d = DeviceState::in_memory();
        let add = |u: &str, t: Option<&str>| {
            browser_record_recent(&d, u.into(), t.map(Into::into)).unwrap()
        };
        add("http://mac.local:1", Some("Home"));
        for i in 0..11 {
            add(&format!("https://{i}.com/x"), None);
        }
        add("http://mac.local:1", None);
        add("file:///etc", None);
        let list = browser_recents(&d);
        assert_eq!(list.len(), 12);
        assert_eq!(list[0].title, "Home");
        assert!(list[0].is_local && !list[1].is_local);
        assert_eq!(
            (list[1].title.as_str(), list[1].host.as_str()),
            ("10.com", "10.com")
        );
        add("https://new.com", None);
        assert_eq!(browser_recents(&d).len(), 12);
        browser_remove_recent(&d, "https://new.com".into()).unwrap();
        assert_eq!(browser_recents(&d).len(), 11);
        browser_clear_recents(&d).unwrap();
        assert!(browser_recents(&d).is_empty());
    }
}
