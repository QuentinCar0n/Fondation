//! The page an MCP server shows in a thread, and the messages it exchanges with the app
//! (`McpAppFrame`, `McpAppBridge`: JSON-RPC `ui/*` over `postMessage`). The page runs in a web
//! view without a store of its own; whatever leaves it is asked to the user first.

use std::sync::{Arc, Mutex, MutexGuard};

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde_json::{Map, Value, json};

use crate::logic::percent;
use crate::logic::swift::{self, str_of};
use crate::logic::timeline::{TimelineModel, Type};

/// An app on the whole screen.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct McpAppPage {
    pub title: String,
    pub server: String,
    pub html: String,
}

/// The app of a tool call of this thread: a link names a call, it never brings a page. None:
/// "This app cannot be shown."
#[uniffi::export]
pub fn mcp_app_page(
    timeline: &TimelineModel,
    thread_id: String,
    item_id: String,
) -> Option<McpAppPage> {
    let (thread, items) = timeline.loaded();
    if swift::trim_spaces(&thread_id).is_empty() || thread.id != thread_id {
        return None;
    }
    let item = items
        .iter()
        .find(|i| i.id == item_id && i.is(Type::DynamicTool))?;
    let name = item.kind.server.clone().or_else(|| item.kind.name.clone());
    Some(McpAppPage {
        html: item.kind.app_html.clone()?,
        title: name.clone().unwrap_or_else(|| "App".into()),
        server: name.unwrap_or_else(|| "MCP".into()),
    })
}

/// What shows in the place of the page.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum McpAppProblem {
    /// The HTML is empty: an older machine.
    NoPage,
    /// It tried to go to another page, and was stopped.
    LeftItsPage,
    NotLoaded,
    /// With the button "Show app".
    Closed,
}

#[uniffi::export]
pub fn mcp_app_problem_text(server: String, problem: McpAppProblem) -> String {
    match problem {
        McpAppProblem::NoPage => format!(
            "The {server} app needs a newer Fondation server on this environment. Update the server to use it."
        ),
        McpAppProblem::LeftItsPage => format!("The {server} app left its page and was stopped"),
        McpAppProblem::NotLoaded => format!("Unable to load the {server} app"),
        McpAppProblem::Closed => format!("The {server} app was closed"),
    }
}

/// Whether the web view may follow a navigation. Not: stop the app (`LeftItsPage`).
#[uniffi::export]
pub fn mcp_app_may_navigate(url: String, main_frame: bool) -> bool {
    !main_frame || url.is_empty() || url.to_lowercase().starts_with("about:")
}

/// The script to run before the page: its messages to the app go to `post`, a function of the web
/// view that takes a text (`window.chrome.webview.postMessage`, `fondationHost.postMessage`).
#[uniffi::export]
pub fn mcp_app_script(post: String) -> String {
    format!(
        "(function(){{
  const send = (m) => {post}(JSON.stringify(m));
  const orig = window.postMessage.bind(window);
  const hook = function(m, o){{ if (m && m.jsonrpc === '2.0' && (m.method || false) && !m.__fromHost) {{ send(m); return; }} return orig(m, o || '*'); }};
  try {{ window.parent.postMessage = hook; }} catch(e) {{}}
  window.postMessage = hook;
  window.__mcpHostReply = function(m){{ window.dispatchEvent(new MessageEvent('message', {{ data: m, source: window.parent }})); }};
}})();"
    )
}

/// A web address, as it was written.
pub(super) fn web_url(raw: &str) -> Option<String> {
    let url = reqwest::Url::parse(raw).ok()?;
    matches!(url.scheme(), "http" | "https").then(|| raw.into())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum McpAppDisplay {
    Inline,
    FullScreen,
}

impl McpAppDisplay {
    fn wire(self) -> &'static str {
        match self {
            Self::Inline => "inline",
            Self::FullScreen => "fullscreen",
        }
    }
}

/// A question for the user.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct McpAppQuestion {
    /// Given back to `McpAppHost.answer`.
    pub id: u64,
    /// "Open a link from Linear?".
    pub title: String,
    pub detail: String,
    /// "Allow", "Open", "Save"; the other button is "Don't allow".
    pub action: String,
}

/// What to do for a message of the page. `script`: run it in the page.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum McpAppStep {
    Nothing,
    Reply {
        script: String,
    },
    Ask {
        question: McpAppQuestion,
    },
    Display {
        mode: McpAppDisplay,
        script: String,
    },
    /// Leave the full screen, else close the app.
    Close,
    Resize {
        height: f64,
    },
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct McpAppFile {
    pub name: String,
    pub bytes: Vec<u8>,
}

/// After the user answered: do what is there, then run `script`.
#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct McpAppAnswer {
    /// Goes to the thread as a message, else to the composer.
    pub message: Option<String>,
    pub open_url: Option<String>,
    /// For the save dialog.
    pub files: Vec<McpAppFile>,
    pub script: String,
}

enum Asked {
    Tool,
    Message(String),
    Link(String),
    Files(Vec<Download>),
}

struct Download {
    name: String,
    data: Option<Vec<u8>>,
}

struct Host {
    display: McpAppDisplay,
    next: u64,
    /// Questions without an answer: what they are about, and the id of the message.
    asked: Vec<(u64, Asked, Value)>,
}

/// A file saved from an app is 25 MiB at most.
const MAX_FILE: usize = 25 * 1024 * 1024;

/// The app side of one page.
#[derive(uniffi::Object)]
pub struct McpAppHost {
    server: String,
    inner: Mutex<Host>,
}

fn reply(id: Value, result: Value) -> String {
    script(json!({ "jsonrpc": "2.0", "id": id, "result": result, "__fromHost": true }))
}

fn refuse(id: Value, message: &str, code: i32) -> String {
    let error = json!({ "code": code, "message": message });
    script(json!({ "jsonrpc": "2.0", "id": id, "error": error, "__fromHost": true }))
}

fn script(message: Value) -> String {
    format!("window.__mcpHostReply({message})")
}

/// The last part of a path, safe as the name of a new file.
fn file_name(uri: Option<&str>, name: Option<&str>) -> String {
    let last = |s: &str| {
        let part = s.trim_end_matches(['/', '\\']).rsplit(['/', '\\']).next();
        part.unwrap_or("").to_string()
    };
    let from_uri = || {
        let url = reqwest::Url::parse(uri?).ok()?;
        Some(last(&percent::decode_or_raw(url.path())))
    };
    let name = name.filter(|n| !n.is_empty()).map(last).or_else(from_uri);
    let name = name.filter(|n| !matches!(n.as_str(), "" | "." | ".."));
    name.unwrap_or_else(|| "download".into())
}

fn downloads(contents: Option<&Value>) -> Option<Vec<Download>> {
    let list = contents?.as_array().filter(|l| !l.is_empty())?;
    let read = |e: &Value| {
        let e = e.as_object()?;
        match (
            str_of(e, "type")?,
            e.get("resource").and_then(Value::as_object),
        ) {
            ("resource", Some(r)) => {
                let blob = str_of(r, "blob").and_then(|b| STANDARD.decode(b).ok());
                Some(Download {
                    name: file_name(str_of(r, "uri"), str_of(r, "name")),
                    data: blob.or_else(|| Some(str_of(r, "text")?.as_bytes().to_vec())),
                })
            }
            ("resource_link", _) => Some(Download {
                name: file_name(Some(str_of(e, "uri")?), str_of(e, "name")),
                data: None,
            }),
            _ => None,
        }
    };
    list.iter().map(read).collect()
}

/// The text of a `ui/message`: one part, or several.
fn message_text(params: &Map<String, Value>) -> String {
    let parts = match params.get("content") {
        Some(Value::Array(parts)) if parts.iter().all(Value::is_object) => &parts[..],
        Some(one @ Value::Object(_)) => std::slice::from_ref(one),
        _ => &[],
    };
    let texts: Vec<&str> = parts.iter().filter_map(|p| p["text"].as_str()).collect();
    texts.join("\n")
}

impl McpAppHost {
    fn lock(&self) -> MutexGuard<'_, Host> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn ask(
        &self,
        id: Value,
        asked: Asked,
        title: String,
        detail: String,
        action: &str,
    ) -> McpAppStep {
        let mut h = self.lock();
        h.next += 1;
        let question = h.next;
        h.asked.push((question, asked, id));
        McpAppStep::Ask {
            question: McpAppQuestion {
                id: question,
                title,
                detail,
                action: action.into(),
            },
        }
    }
}

#[uniffi::export]
impl McpAppHost {
    #[uniffi::constructor]
    pub fn new(server: String) -> Arc<Self> {
        Arc::new(Self {
            server,
            inner: Mutex::new(Host {
                display: McpAppDisplay::Inline,
                next: 0,
                asked: vec![],
            }),
        })
    }

    /// The user left the full screen, or opened it.
    pub fn set_display(&self, mode: McpAppDisplay) {
        self.lock().display = mode;
    }

    /// A message of the page, as `mcp_app_script` posts it.
    pub fn message(&self, json: String) -> McpAppStep {
        let Some(m) = swift::json_object(&json) else {
            return McpAppStep::Nothing;
        };
        let Some(method) = str_of(&m, "method") else {
            return McpAppStep::Nothing;
        };
        let id = m.get("id").cloned().unwrap_or(Value::Null);
        let params = m.get("params").and_then(Value::as_object).cloned();
        let params = params.unwrap_or_default();
        let server = &self.server;
        let answer = |script| McpAppStep::Reply { script };
        match method {
            "ui/initialize" => answer(reply(
                id,
                json!({
                    "protocolVersion": str_of(&params, "protocolVersion").unwrap_or("2026-01-26"),
                    "hostInfo": { "name": "fondation", "version": "1" },
                    "hostCapabilities": { "serverTools": {}, "message": { "text": {} },
                        "openLinks": {}, "downloadFile": {} },
                    "hostContext": { "displayMode": self.lock().display.wire(),
                        "availableDisplayModes": ["inline", "fullscreen"] },
                }),
            )),
            "ping" => answer(reply(id, json!({}))),
            "tools/call" => {
                let args = params.get("arguments");
                let args = args.and_then(|a| serde_json::to_string_pretty(a).ok());
                let name = str_of(&params, "name").unwrap_or("");
                let title = format!("Allow {server} to run {name}?");
                self.ask(
                    id,
                    Asked::Tool,
                    title,
                    args.unwrap_or_else(|| "{}".into()),
                    "Allow",
                )
            }
            "ui/message" => {
                let text = message_text(&params);
                let title = format!("Send this message from {server}?");
                self.ask(id, Asked::Message(text.clone()), title, text, "Allow")
            }
            "ui/open-link" => match str_of(&params, "url").and_then(web_url) {
                None => answer(refuse(id, "Only http(s) links can be opened.", -32602)),
                Some(url) => {
                    let title = format!("Open a link from {server}?");
                    self.ask(id, Asked::Link(url.clone()), title, url, "Open")
                }
            },
            "ui/download-file" => match downloads(params.get("contents")) {
                None => answer(refuse(
                    id,
                    "ui/download-file needs embedded resources or resource links.",
                    -32602,
                )),
                Some(files) => {
                    let names: Vec<&str> = files.iter().map(|f| f.name.as_str()).collect();
                    let names = names.join(", ");
                    let title = format!("Save a file from {server}?");
                    self.ask(id, Asked::Files(files), title, names, "Save")
                }
            },
            "ui/request-display-mode" => {
                let asked = match str_of(&params, "mode") {
                    Some("inline") => Some(McpAppDisplay::Inline),
                    Some("fullscreen") => Some(McpAppDisplay::FullScreen),
                    _ => None,
                };
                let mut h = self.lock();
                h.display = asked.unwrap_or(h.display);
                let mode = h.display;
                McpAppStep::Display {
                    mode,
                    script: reply(id, json!({ "mode": mode.wire() })),
                }
            }
            "ui/notifications/request-teardown" => McpAppStep::Close,
            "ui/notifications/size-changed" => match params.get("height").and_then(Value::as_f64) {
                Some(h) => McpAppStep::Resize {
                    height: h.clamp(80.0, 900.0),
                },
                None => McpAppStep::Nothing,
            },
            _ if m.contains_key("id") => {
                answer(refuse(id, &format!("Method not found: {method}"), -32601))
            }
            _ => McpAppStep::Nothing,
        }
    }

    /// The user answered a question; none when it was answered already.
    pub fn answer(&self, question_id: u64, allowed: bool) -> Option<McpAppAnswer> {
        let (_, asked, id) = {
            let mut h = self.lock();
            let at = h.asked.iter().position(|(q, ..)| *q == question_id)?;
            h.asked.remove(at)
        };
        let mut out = McpAppAnswer {
            message: None,
            open_url: None,
            files: vec![],
            script: String::new(),
        };
        out.script = match asked {
            Asked::Files(_) if !allowed => reply(id, json!({ "isError": true })),
            _ if !allowed => refuse(id, "Declined by the user.", -32000),
            Asked::Tool => {
                // The app never runs the tool itself.
                let text = "The agent runs this tool. Ask it in the conversation.";
                refuse(id, text, -32000)
            }
            Asked::Message(text) => {
                out.message = Some(text);
                reply(id, json!({}))
            }
            Asked::Link(url) => {
                out.open_url = Some(url);
                reply(id, json!({}))
            }
            Asked::Files(files) => {
                let problem = files.iter().find_map(|f| match &f.data {
                    None => Some(format!("{} has no contents.", f.name)),
                    Some(d) if d.len() > MAX_FILE => {
                        Some(format!("{} is too large to save.", f.name))
                    }
                    _ => None,
                });
                if let Some(problem) = problem {
                    refuse(id, &problem, -32000)
                } else {
                    let files = files.into_iter();
                    let files = files.filter_map(|f| {
                        Some(McpAppFile {
                            name: f.name,
                            bytes: f.data?,
                        })
                    });
                    out.files = files.collect();
                    reply(id, json!({}))
                }
            }
        };
        Some(out)
    }
}
