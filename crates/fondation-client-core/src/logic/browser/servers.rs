//! Web servers of this machine started by its agents and terminals, or named by a project. The app
//! of the machine lists the listening ports and the processes; the rule is here.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use reqwest::header::{CONTENT_TYPE, HeaderMap, LOCATION};

use crate::client::FondationClient;
use crate::logic::swift;

const DEPTH: usize = 64;
const PROBE_TIMEOUT: Duration = Duration::from_millis(1500);

/// A TCP port a process listens on.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PortListener {
    pub pid: u32,
    /// Name of the program.
    pub command: String,
    /// Address, `127.0.0.1`, `0.0.0.0`, `[::1]`, `*`...
    pub host: String,
    pub port: u16,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProcessParent {
    pub pid: u32,
    pub parent_pid: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LocalServer {
    pub name: String,
    pub port: u16,
    /// 0: found by its address only.
    pub pid: u32,
    /// Named by a script of the project; those come first.
    pub configured: bool,
    pub url: String,
    /// "Node.js localhost:3000".
    pub label: String,
}

fn server(name: String, port: u16, pid: u32, configured: bool) -> LocalServer {
    LocalServer {
        url: format!("http://localhost:{port}"),
        label: format!("{name} localhost:{port}"),
        name,
        port,
        pid,
        configured,
    }
}

fn display_name(command: &str) -> String {
    let name = command.replace("\\x20", " ");
    let name = name.strip_suffix(".exe").unwrap_or(&name);
    if name.to_lowercase().starts_with("python") {
        "Python".into()
    } else if name == "node" {
        "Node.js".into()
    } else {
        name.into()
    }
}

/// The listeners on this machine's own addresses that have the daemon among their ancestors.
fn owned(
    listeners: &[PortListener],
    parents: &[ProcessParent],
    daemon_port: u16,
    own_pid: u32,
) -> Vec<LocalServer> {
    let parents: HashMap<u32, u32> = parents.iter().map(|p| (p.pid, p.parent_pid)).collect();
    let daemon: HashSet<u32> = listeners
        .iter()
        .filter(|l| l.port == daemon_port)
        .map(|l| l.pid)
        .collect();
    let local = |host: &str| {
        matches!(
            host,
            "127.0.0.1" | "*" | "[::1]" | "::1" | "localhost" | "[::]" | "::" | "0.0.0.0"
        )
    };
    let is_browser = |command: &str| {
        let c = command.to_lowercase();
        ["chrome", "chromium", "msedge", "microsoft edge", "brave"]
            .iter()
            .any(|b| c.contains(b))
    };
    let mut seen = HashSet::new();
    let mut out = vec![];
    for l in listeners {
        if l.pid == own_pid || daemon.contains(&l.pid) || !local(&l.host) {
            continue;
        }
        let parent = parents.get(&l.pid);
        // The daemon's own preview browser is not a server of a project.
        if parent.is_some_and(|p| daemon.contains(p)) && is_browser(&l.command) {
            continue;
        }
        let mut ancestors = std::iter::successors(parent, |p| parents.get(p))
            .take(DEPTH)
            .take_while(|p| **p > 1);
        if ancestors.any(|p| daemon.contains(p)) && seen.insert(l.port) {
            out.push(server(display_name(&l.command), l.port, l.pid, false));
        }
    }
    out
}

/// A page, or a redirection to one.
fn is_web_response(status: u16, headers: &HeaderMap) -> bool {
    let text = |name| headers.get(name).and_then(|v| v.to_str().ok());
    if matches!(status, 301 | 302 | 303 | 307 | 308)
        && text(LOCATION).is_some_and(|l| !swift::trim_spaces(l).is_empty())
    {
        return true;
    }
    if !(200..300).contains(&status) || matches!(status, 204 | 205) {
        return false;
    }
    let kind = text(CONTENT_TYPE).and_then(|t| t.split(';').next());
    matches!(
        kind.map(|t| swift::trim_spaces(t).to_lowercase())
            .as_deref(),
        Some("text/html" | "application/xhtml+xml")
    )
}

/// Addresses of this machine only, with their port.
fn candidate(url: &str) -> Option<(reqwest::Url, String, u16)> {
    let url = reqwest::Url::parse(url).ok()?;
    let host = url.host_str()?.to_string();
    let ok = matches!(url.scheme(), "http" | "https")
        && matches!(host.as_str(), "localhost" | "127.0.0.1" | "[::1]");
    let port = url.port_or_known_default()?;
    ok.then_some((url, host, port))
}

async fn probe(urls: Vec<String>) -> Vec<LocalServer> {
    let client = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(PROBE_TIMEOUT)
        .no_proxy()
        .build();
    let Ok(client) = client else { return vec![] };
    let asks = urls
        .iter()
        .filter_map(|u| candidate(u))
        .map(|(url, host, port)| {
            let client = &client;
            async move {
                let r = client.get(url).send().await.ok()?;
                is_web_response(r.status().as_u16(), r.headers())
                    .then(|| server(host, port, 0, true))
            }
        });
    futures_util::future::join_all(asks)
        .await
        .into_iter()
        .flatten()
        .collect()
}

/// A named port that a process of the daemon holds keeps the name of the process.
fn merge(configured: Vec<LocalServer>, owned: Vec<LocalServer>) -> Vec<LocalServer> {
    let mut by_port: BTreeMap<u16, LocalServer> = owned.into_iter().map(|s| (s.port, s)).collect();
    for c in configured {
        by_port.entry(c.port).or_insert(c).configured = true;
    }
    let mut out: Vec<_> = by_port.into_values().collect();
    out.sort_by_key(|s| !s.configured);
    out
}

#[uniffi::export]
impl FondationClient {
    /// The "Local servers" of the browser, on the machine the daemon runs on. `configured_urls`:
    /// preview addresses of the project's scripts; those on this machine are asked for their page.
    pub async fn local_servers(
        self: Arc<Self>,
        listeners: Vec<PortListener>,
        parents: Vec<ProcessParent>,
        daemon_port: u16,
        own_pid: u32,
        configured_urls: Vec<String>,
    ) -> Vec<LocalServer> {
        let owned = owned(&listeners, &parents, daemon_port, own_pid);
        let configured = self
            .run(async move { Ok(probe(configured_urls).await) })
            .await
            .unwrap_or_default();
        merge(configured, owned)
    }
}

/// Written from `BrowserLocalServers.swift`.
#[cfg(test)]
mod tests {
    use super::*;

    fn l(pid: u32, command: &str, host: &str, port: u16) -> PortListener {
        PortListener {
            pid,
            command: command.into(),
            host: host.into(),
            port,
        }
    }

    #[test]
    fn only_children_of_the_daemon_are_listed() {
        let listeners = [
            l(10, "fondationd", "127.0.0.1", 7433),
            l(12, "node", "*", 3000),
            l(12, "node", "[::1]", 3000),
            l(13, "Google\\x20Chrome", "127.0.0.1", 9222),
            l(14, "python3.12", "0.0.0.0", 8000),
            l(15, "node", "192.168.1.2", 4000),
            l(16, "vite.exe", "::1", 5173),
            l(20, "other", "*", 5000),
            l(21, "app", "*", 6000),
        ];
        let parents = [
            (11, 10),
            (12, 11),
            (13, 10),
            (14, 11),
            (15, 11),
            (16, 10),
            (20, 1),
            (21, 10),
        ]
        .map(|(pid, parent_pid)| ProcessParent { pid, parent_pid });
        let found: Vec<_> = owned(&listeners, &parents, 7433, 21)
            .into_iter()
            .map(|s| s.label)
            .collect();
        assert_eq!(
            found,
            [
                "Node.js localhost:3000",
                "Python localhost:8000",
                "vite localhost:5173"
            ]
        );
        // A loop among the parents ends.
        let turn = [(12, 11), (11, 12)].map(|(pid, parent_pid)| ProcessParent { pid, parent_pid });
        assert!(owned(&listeners, &turn, 7433, 21).is_empty());
    }

    #[test]
    fn configured_ports_come_first_and_keep_the_process_name() {
        let found = merge(
            vec![
                server("localhost".into(), 3000, 0, true),
                server("localhost".into(), 80, 0, true),
            ],
            vec![
                server("vite".into(), 1, 5, false),
                server("Node.js".into(), 3000, 6, false),
            ],
        );
        let found: Vec<_> = found
            .iter()
            .map(|s| (s.label.as_str(), s.configured, s.pid))
            .collect();
        assert_eq!(
            found,
            [
                ("localhost localhost:80", true, 0),
                ("Node.js localhost:3000", true, 6),
                ("vite localhost:1", false, 5)
            ]
        );
    }

    #[test]
    fn a_web_page_answers_html_or_redirects() {
        let web = |status, name: Option<(&'static str, &'static str)>| {
            let mut h = HeaderMap::new();
            if let Some((k, v)) = name {
                h.insert(k, v.parse().unwrap());
            }
            is_web_response(status, &h)
        };
        assert!(web(200, Some(("content-type", "Text/HTML; charset=utf-8"))));
        assert!(web(302, Some(("location", "/login"))));
        assert!(!web(302, None));
        assert!(!web(204, Some(("content-type", "text/html"))));
        assert!(!web(200, Some(("content-type", "application/json"))));
        assert!(!web(404, Some(("content-type", "text/html"))));
        let port = |u: &str| candidate(u).map(|c| c.2);
        assert_eq!(port("http://localhost/x"), Some(80));
        assert_eq!(port("https://127.0.0.1"), Some(443));
        assert_eq!(port("http://[::1]:8080"), Some(8080));
        assert_eq!(port("http://example.com"), None);
        assert_eq!(port("ftp://localhost"), None);
    }

    #[tokio::test]
    async fn named_servers_are_asked_for_their_page() {
        let app = axum::Router::new().route(
            "/",
            axum::routing::get(|| async { axum::response::Html("x") }),
        );
        let s = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = s.local_addr().unwrap().port();
        tokio::spawn(async move { axum::serve(s, app).await.unwrap() });
        let urls = vec![
            format!("http://127.0.0.1:{port}/"),
            format!("http://127.0.0.1:{port}/missing"),
            "http://127.0.0.1:1/".into(),
        ];
        let found = probe(urls).await;
        assert_eq!(found.len(), 1);
        assert_eq!((found[0].name.as_str(), found[0].port), ("127.0.0.1", port));
    }
}
