//! One browser tab driven over CDP.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::Engine;
use parking_lot::Mutex;
use serde::Serialize;
use serde_json::{Value, json};
use tokio::sync::{broadcast, watch};

use crate::{Browser, Cdp, scripts};

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct DialogInfo {
    #[serde(rename = "dialogId")]
    pub dialog_id: String,
    /// "alert" | "confirm" | "prompt" | "beforeunload" | "auth"
    #[serde(rename = "type")]
    pub kind: String,
    pub message: String,
    #[serde(rename = "defaultValue")]
    pub default_value: String,
    #[serde(rename = "authChallengeId", skip_serializing_if = "Option::is_none")]
    pub auth_challenge_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct FileChooserInfo {
    pub id: String,
    pub multiple: bool,
    pub accept: String,
    #[serde(skip)]
    pub backend_node_id: i64,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct DownloadInfo {
    pub id: String,
    #[serde(rename = "fileName")]
    pub file_name: String,
    pub path: String,
    #[serde(rename = "sizeBytes")]
    pub size_bytes: u64,
    pub url: String,
    #[serde(rename = "completedAt")]
    pub completed_at: String,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct SelectMenuInfo {
    pub id: String,
    pub options: Vec<Value>,
    #[serde(rename = "selectedIndex")]
    pub selected_index: i64,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// EXTRA Fondation: what the page asks a person for (captcha, password, two_factor, dialog).
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct InterventionInfo {
    pub reasons: Vec<String>,
    pub url: String,
    pub title: String,
}

#[derive(Debug, Clone)]
pub struct Frame {
    pub jpeg: Arc<Vec<u8>>,
    /// CSS viewport the frame shows.
    pub css_width: u32,
    pub css_height: u32,
}

#[derive(Debug, Clone)]
pub enum Notice {
    Frame(Frame),
    Viewport {
        width: u32,
        height: u32,
    },
    Dialog(Option<DialogInfo>),
    FileChooser(Option<FileChooserInfo>),
    Download(DownloadInfo),
    SelectMenu(Option<SelectMenuInfo>),
    Intervention(InterventionInfo),
    Navigated {
        url: String,
        title: String,
        loading: bool,
    },
    Popup {
        target_id: String,
        url: String,
    },
    Closed,
}

#[derive(Debug, Clone, Serialize)]
pub struct ConsoleEntry {
    pub level: String,
    pub text: String,
    pub timestamp: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct NetworkEntry {
    pub url: String,
    pub method: String,
    pub status: Option<i64>,
    pub failed: bool,
    #[serde(rename = "errorText", skip_serializing_if = "Option::is_none")]
    pub error_text: Option<String>,
    pub timestamp: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ActionEvent {
    pub id: String,
    pub action: String,
    pub status: String,
    #[serde(rename = "startedAt")]
    pub started_at: String,
    #[serde(rename = "completedAt", skip_serializing_if = "Option::is_none")]
    pub completed_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Default)]
pub struct PageState {
    pub url: String,
    pub title: String,
    pub loading: bool,
    pub load_error: Option<Value>,
    pub dialog: Option<DialogInfo>,
    pub file_chooser: Option<FileChooserInfo>,
    pub select_menu: Option<SelectMenuInfo>,
    pub downloads: Vec<DownloadInfo>,
    pending_downloads: Vec<(String, String, String)>,
    pub console: VecDeque<ConsoleEntry>,
    pub network: VecDeque<NetworkEntry>,
    pub actions: VecDeque<ActionEvent>,
    pub width: u32,
    pub height: u32,
    /// Device pixels per CSS pixel the page renders at (2 for a Retina viewer).
    pub device_scale_factor: f64,
    pub color_scheme: String,
    pub intervention: Option<InterventionInfo>,
    requests: std::collections::HashMap<String, (String, String)>,
}

struct Screencast {
    running: bool,
    viewers: usize,
    max_width: u32,
    max_height: u32,
}

struct Recording {
    dir: tempfile::TempDir,
    frames: Vec<(PathBuf, Instant)>,
    started_at: String,
}

pub struct Page {
    pub browser: Arc<Browser>,
    pub cdp: Arc<Cdp>,
    pub target_id: String,
    pub session_id: String,
    pub state: Mutex<PageState>,
    notices: broadcast::Sender<Notice>,
    load_seq: watch::Sender<u64>,
    screencast: Mutex<Screencast>,
    last_frame: Mutex<Option<Frame>>,
    recording: Mutex<Option<Recording>>,
    seq: std::sync::atomic::AtomicU64,
    /// Where the `upload` action may take files from (`set_upload_roots`). Empty: nowhere.
    upload_roots: Mutex<Vec<PathBuf>>,
}

pub fn now_iso() -> String {
    let d = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    format!("{}.{:03}Z", d.as_secs(), d.subsec_millis())
}

/// `URL_GUIDANCE`: absolute http(s) URL, or a bare host (https; http for loopback).
/// Nothing else: `file:` would read local files and `data:`, `javascript:`, `chrome:`,
/// `blob:`, `view-source:` and the like are not web pages an agent should open.
pub fn normalize_url(raw: &str) -> Result<String, String> {
    let s = raw.trim();
    if s.is_empty() {
        return Err("URL is empty.".into());
    }
    let lower = s.to_ascii_lowercase();
    if lower == "about:blank" {
        return Ok("about:blank".into());
    }
    if lower.starts_with("http://") || lower.starts_with("https://") {
        return Ok(s.to_string());
    }
    let refused = || Err(format!("Only http(s) URLs can be opened: {s}"));
    if s.contains("://") || s.starts_with("//") {
        return refused();
    }
    // `scheme:rest` with a scheme that is not a host name (`localhost:3000` is a host).
    if let Some((scheme, rest)) = lower.split_once(':') {
        let port_like = rest
            .split('/')
            .next()
            .is_some_and(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()));
        let scheme_like = scheme
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'-' || b == b'.');
        if scheme_like && !port_like {
            return refused();
        }
    }
    let host = s.split(['/', ':']).next().unwrap_or("");
    let loopback =
        host == "localhost" || host.starts_with("127.") || host == "[::1]" || host == "0.0.0.0";
    Ok(format!("{}://{s}", if loopback { "http" } else { "https" }))
}

/// Paths an agent may attach with the `upload` action: regular files under one of `roots`
/// once symlinks and `..` are resolved. Returns the canonical paths, which the page gets.
pub fn confine_upload_paths(paths: &[String], roots: &[PathBuf]) -> Result<Vec<String>, String> {
    if paths.is_empty() {
        return Err("Provide paths.".into());
    }
    let roots: Vec<PathBuf> = roots
        .iter()
        .filter_map(|r| std::fs::canonicalize(r).ok())
        .collect();
    paths
        .iter()
        .map(|p| {
            let refused = || {
                format!("Only files of this thread's project or attachments can be uploaded: {p}")
            };
            if !Path::new(p).is_absolute() {
                return Err(refused());
            }
            let real = std::fs::canonicalize(p).map_err(|_| format!("No such file: {p}"))?;
            if !real.is_file() {
                return Err(format!("No such file: {p}"));
            }
            if !roots.iter().any(|r| real.starts_with(r)) {
                return Err(refused());
            }
            real.into_os_string().into_string().map_err(|_| refused())
        })
        .collect()
}

impl Page {
    pub(crate) async fn attach(
        browser: Arc<Browser>,
        target_id: String,
        session_id: String,
        width: u32,
        height: u32,
    ) -> Result<Arc<Self>, String> {
        let cdp = Arc::clone(&browser.cdp);
        let (notices, _) = broadcast::channel(256);
        let (load_seq, _) = watch::channel(0);
        let page = Arc::new(Page {
            browser,
            cdp: Arc::clone(&cdp),
            target_id,
            session_id: session_id.clone(),
            state: Mutex::new(PageState {
                url: "about:blank".into(),
                width,
                height,
                device_scale_factor: 1.0,
                color_scheme: "system".into(),
                ..Default::default()
            }),
            notices,
            load_seq,
            screencast: Mutex::new(Screencast {
                running: false,
                viewers: 0,
                max_width: 1280,
                max_height: 1280,
            }),
            last_frame: Mutex::new(None),
            recording: Mutex::new(None),
            seq: std::sync::atomic::AtomicU64::new(1),
            upload_roots: Mutex::new(Vec::new()),
        });
        // Event loop before enabling domains so no event is missed.
        let events = cdp.subscribe();
        tokio::spawn(Self::event_loop(Arc::downgrade(&page), events));
        let s = Some(session_id.as_str());
        cdp.call(s, "Page.enable", json!({})).await?;
        cdp.call(s, "Runtime.enable", json!({})).await?;
        let _ = cdp.call(s, "Network.enable", json!({})).await;
        let _ = cdp
            .call(
                s,
                "Page.setInterceptFileChooserDialog",
                json!({ "enabled": true }),
            )
            .await;
        cdp.call(
            s,
            "Runtime.addBinding",
            json!({ "name": "__fondationEmit" }),
        )
        .await?;
        cdp.call(
            s,
            "Page.addScriptToEvaluateOnNewDocument",
            json!({ "source": scripts::INIT_SCRIPT }),
        )
        .await?;
        let _ = cdp
            .call(
                s,
                "Runtime.evaluate",
                json!({ "expression": scripts::INIT_SCRIPT }),
            )
            .await;
        let _ = cdp
            .call(
                s,
                "Fetch.enable",
                json!({ "handleAuthRequests": true, "patterns": [{ "urlPattern": "*" }] }),
            )
            .await;
        page.apply_viewport(width, height, 1.0).await?;
        Ok(page)
    }

    fn next_id(&self, prefix: &str) -> String {
        format!(
            "{prefix}{}",
            self.seq.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        )
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Notice> {
        self.notices.subscribe()
    }

    fn notify(&self, n: Notice) {
        let _ = self.notices.send(n);
    }

    pub fn last_frame(&self) -> Option<Frame> {
        self.last_frame.lock().clone()
    }

    async fn event_loop(page: std::sync::Weak<Page>, mut rx: broadcast::Receiver<crate::CdpEvent>) {
        loop {
            let ev = match rx.recv().await {
                Ok(ev) => ev,
                Err(broadcast::error::RecvError::Lagged(_)) => continue,
                Err(_) => break,
            };
            let Some(p) = page.upgrade() else { break };
            let mine = ev.session_id.as_deref() == Some(p.session_id.as_str());
            if mine {
                p.on_page_event(&ev.method, &ev.params);
            } else if ev.session_id.is_none() && p.on_browser_event(&ev.method, &ev.params) {
                break;
            }
        }
    }

    /// Returns true when this tab is gone.
    fn on_browser_event(&self, method: &str, params: &Value) -> bool {
        match method {
            "Browser.downloadWillBegin" if params["frameId"].as_str() == Some(&self.target_id) => {
                let guid = params["guid"].as_str().unwrap_or("").to_string();
                let name = params["suggestedFilename"]
                    .as_str()
                    .unwrap_or("download")
                    .to_string();
                let url = params["url"].as_str().unwrap_or("").to_string();
                self.state.lock().pending_downloads.push((guid, name, url));
            }
            "Browser.downloadProgress" if params["state"].as_str() == Some("completed") => {
                let guid = params["guid"].as_str().unwrap_or("").to_string();
                let mut st = self.state.lock();
                if let Some(pos) = st.pending_downloads.iter().position(|d| d.0 == guid) {
                    let (guid, name, url) = st.pending_downloads.remove(pos);
                    let path = self.browser.download_dir.join(&guid);
                    let size = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
                    let info = DownloadInfo {
                        id: guid,
                        file_name: name,
                        path: path.display().to_string(),
                        size_bytes: size,
                        url,
                        completed_at: now_iso(),
                    };
                    st.downloads.push(info.clone());
                    drop(st);
                    self.notify(Notice::Download(info));
                }
            }
            "Target.targetCreated" => {
                let info = &params["targetInfo"];
                if info["openerId"].as_str() == Some(&self.target_id) && info["type"] == "page" {
                    self.notify(Notice::Popup {
                        target_id: info["targetId"].as_str().unwrap_or("").into(),
                        url: info["url"].as_str().unwrap_or("").into(),
                    });
                }
            }
            "Target.targetDestroyed" if params["targetId"].as_str() == Some(&self.target_id) => {
                self.notify(Notice::Closed);
                return true;
            }
            _ => {}
        }
        false
    }

    fn on_page_event(&self, method: &str, params: &Value) {
        match method {
            "Page.screencastFrame" => {
                let sid = params["sessionId"].as_i64().unwrap_or(0);
                self.cdp.send(
                    Some(&self.session_id),
                    "Page.screencastFrameAck",
                    json!({ "sessionId": sid }),
                );
                let Ok(jpeg) = base64::engine::general_purpose::STANDARD
                    .decode(params["data"].as_str().unwrap_or(""))
                else {
                    return;
                };
                // The browser runs with --force-device-scale-factor, so the frame metadata counts
                // in its own DIPs: the CSS viewport is the emulated one kept in the page state.
                let (css_width, css_height) = {
                    let st = self.state.lock();
                    (st.width, st.height)
                };
                let frame = Frame {
                    jpeg: Arc::new(jpeg),
                    css_width,
                    css_height,
                };
                if let Some(rec) = self.recording.lock().as_mut() {
                    let path = rec.dir.path().join(format!("f{:06}.jpg", rec.frames.len()));
                    if std::fs::write(&path, frame.jpeg.as_slice()).is_ok() {
                        rec.frames.push((path, Instant::now()));
                    }
                }
                *self.last_frame.lock() = Some(frame.clone());
                self.notify(Notice::Frame(frame));
            }
            "Page.frameNavigated" => {
                let f = &params["frame"];
                if f.get("parentId").is_none() {
                    let url = f["url"].as_str().unwrap_or("").to_string();
                    let mut st = self.state.lock();
                    st.url = url.clone();
                    st.load_error = None;
                    st.select_menu = None;
                    let title = st.title.clone();
                    drop(st);
                    self.notify(Notice::Navigated {
                        url,
                        title,
                        loading: true,
                    });
                }
            }
            "Page.frameStartedLoading" if params["frameId"].as_str() == Some(&self.target_id) => {
                self.state.lock().loading = true;
            }
            "Page.loadEventFired" => {
                self.state.lock().loading = false;
                self.load_seq.send_modify(|v| *v += 1);
                let cdp = Arc::clone(&self.cdp);
                let sid = self.session_id.clone();
                let notices = self.notices.clone();
                let url = self.state.lock().url.clone();
                // Title after load, without blocking the event loop.
                let weak = notices.clone();
                tokio::spawn(async move {
                    if let Ok(v) = cdp
                        .call(
                            Some(&sid),
                            "Runtime.evaluate",
                            json!({ "expression": "document.title", "returnByValue": true }),
                        )
                        .await
                    {
                        let title = v["result"]["value"].as_str().unwrap_or("").to_string();
                        let _ = weak.send(Notice::Navigated {
                            url,
                            title,
                            loading: false,
                        });
                    }
                });
            }
            "Page.javascriptDialogOpening" => {
                let info = DialogInfo {
                    dialog_id: self.next_id("dlg"),
                    kind: params["type"].as_str().unwrap_or("alert").into(),
                    message: params["message"].as_str().unwrap_or("").into(),
                    default_value: params["defaultPrompt"].as_str().unwrap_or("").into(),
                    auth_challenge_id: None,
                };
                self.state.lock().dialog = Some(info.clone());
                self.notify(Notice::Dialog(Some(info)));
            }
            "Page.javascriptDialogClosed" => {
                self.state.lock().dialog = None;
                self.notify(Notice::Dialog(None));
            }
            "Page.fileChooserOpened" => {
                let backend = params["backendNodeId"].as_i64().unwrap_or(0);
                let multiple = params["mode"].as_str() == Some("selectMultiple");
                let info = FileChooserInfo {
                    id: self.next_id("fc"),
                    multiple,
                    accept: String::new(),
                    backend_node_id: backend,
                };
                self.state.lock().file_chooser = Some(info.clone());
                // Read `accept` off the input, then tell viewers.
                let cdp = Arc::clone(&self.cdp);
                let sid = self.session_id.clone();
                let notices = self.notices.clone();
                let mut info2 = info;
                tokio::spawn(async move {
                    let obj = cdp
                        .call(
                            Some(&sid),
                            "DOM.resolveNode",
                            json!({ "backendNodeId": backend }),
                        )
                        .await
                        .unwrap_or_default();
                    if let Some(oid) = obj["object"]["objectId"].as_str()
                        && let Ok(v) = cdp
                            .call(
                                Some(&sid),
                                "Runtime.callFunctionOn",
                                json!({ "objectId": oid, "functionDeclaration": "function(){return this.accept||''}", "returnByValue": true }),
                            )
                            .await
                    {
                        info2.accept = v["result"]["value"].as_str().unwrap_or("").into();
                    }
                    let _ = notices.send(Notice::FileChooser(Some(info2)));
                });
            }
            "Runtime.bindingCalled" if params["name"] == "__fondationEmit" => {
                let Ok(v) = serde_json::from_str::<Value>(params["payload"].as_str().unwrap_or(""))
                else {
                    return;
                };
                match v["kind"].as_str() {
                    Some("selectMenu") => {
                        let info = SelectMenuInfo {
                            id: v["id"].as_str().unwrap_or("").into(),
                            options: v["options"].as_array().cloned().unwrap_or_default(),
                            selected_index: v["selectedIndex"].as_i64().unwrap_or(-1),
                            x: v["x"].as_f64().unwrap_or(0.0),
                            y: v["y"].as_f64().unwrap_or(0.0),
                            width: v["width"].as_f64().unwrap_or(0.0),
                            height: v["height"].as_f64().unwrap_or(0.0),
                        };
                        self.state.lock().select_menu = Some(info.clone());
                        self.notify(Notice::SelectMenu(Some(info)));
                    }
                    Some("intervention") => {
                        let info = InterventionInfo {
                            reasons: v["reasons"]
                                .as_array()
                                .map(|a| {
                                    a.iter()
                                        .filter_map(|x| x.as_str().map(String::from))
                                        .collect()
                                })
                                .unwrap_or_default(),
                            url: v["url"].as_str().unwrap_or("").into(),
                            title: v["title"].as_str().unwrap_or("").into(),
                        };
                        let mut st = self.state.lock();
                        if !info.title.is_empty() {
                            st.title = info.title.clone();
                        }
                        st.intervention = Some(info.clone());
                        drop(st);
                        self.notify(Notice::Intervention(info));
                    }
                    _ => {}
                }
            }
            "Runtime.consoleAPICalled" => {
                let text = params["args"]
                    .as_array()
                    .map(|a| {
                        a.iter()
                            .map(|x| {
                                x.get("value")
                                    .map(|v| {
                                        v.as_str()
                                            .map(String::from)
                                            .unwrap_or_else(|| v.to_string())
                                    })
                                    .or_else(|| x["description"].as_str().map(String::from))
                                    .unwrap_or_default()
                            })
                            .collect::<Vec<_>>()
                            .join(" ")
                    })
                    .unwrap_or_default();
                let mut st = self.state.lock();
                st.console.push_back(ConsoleEntry {
                    level: params["type"].as_str().unwrap_or("log").into(),
                    text,
                    timestamp: now_iso(),
                });
                while st.console.len() > 200 {
                    st.console.pop_front();
                }
            }
            "Network.requestWillBeSent" => {
                let id = params["requestId"].as_str().unwrap_or("").to_string();
                let url = params["request"]["url"].as_str().unwrap_or("").to_string();
                let method = params["request"]["method"]
                    .as_str()
                    .unwrap_or("GET")
                    .to_string();
                let mut st = self.state.lock();
                st.requests.insert(id, (url, method));
                if st.requests.len() > 500 {
                    st.requests.clear();
                }
            }
            "Network.responseReceived" | "Network.loadingFailed" => {
                let id = params["requestId"].as_str().unwrap_or("");
                let mut st = self.state.lock();
                let Some((url, method)) = st.requests.remove(id) else {
                    return;
                };
                let failed = method_is_failure(method_name(params));
                st.network.push_back(NetworkEntry {
                    url,
                    method,
                    status: params["response"]["status"].as_i64(),
                    failed,
                    error_text: params["errorText"].as_str().map(String::from),
                    timestamp: now_iso(),
                });
                while st.network.len() > 200 {
                    st.network.pop_front();
                }
            }
            "Fetch.requestPaused" => {
                let rid = params["requestId"].as_str().unwrap_or("").to_string();
                self.cdp.send(
                    Some(&self.session_id),
                    "Fetch.continueRequest",
                    json!({ "requestId": rid }),
                );
            }
            "Fetch.authRequired" => {
                let rid = params["requestId"].as_str().unwrap_or("").to_string();
                let origin = params["authChallenge"]["origin"].as_str().unwrap_or("");
                let realm = params["authChallenge"]["realm"].as_str().unwrap_or("");
                let info = DialogInfo {
                    dialog_id: self.next_id("dlg"),
                    kind: "auth".into(),
                    message: if realm.is_empty() {
                        format!("{origin} asks you to sign in")
                    } else {
                        format!("{origin} asks you to sign in to \"{realm}\"")
                    },
                    default_value: String::new(),
                    auth_challenge_id: Some(rid),
                };
                self.state.lock().dialog = Some(info.clone());
                self.notify(Notice::Dialog(Some(info)));
            }
            _ => {}
        }
    }

    fn s(&self) -> Option<&str> {
        Some(self.session_id.as_str())
    }

    async fn record_action<T>(
        &self,
        action: &str,
        fut: impl std::future::Future<Output = Result<T, String>>,
    ) -> Result<T, String> {
        let id = self.next_id("act");
        let started = now_iso();
        let res = fut.await;
        let mut st = self.state.lock();
        st.actions.push_back(ActionEvent {
            id,
            action: action.into(),
            status: if res.is_ok() {
                "succeeded".into()
            } else {
                "failed".into()
            },
            started_at: started,
            completed_at: Some(now_iso()),
            error: res.as_ref().err().cloned(),
        });
        while st.actions.len() > 100 {
            st.actions.pop_front();
        }
        res
    }

    fn dialog_guard(&self) -> Result<(), String> {
        if let Some(d) = &self.state.lock().dialog {
            return Err(format!(
                "A {} dialog is open on this page (\"{}\"). Answer it with preview_dialog first.",
                d.kind, d.message
            ));
        }
        Ok(())
    }

    // ── Navigation ──

    pub async fn navigate(
        &self,
        raw: &str,
        readiness: &str,
        timeout: Duration,
    ) -> Result<Value, String> {
        let url = normalize_url(raw)?;
        self.record_action("navigate", async {
            let mut rx = self.load_seq.subscribe();
            rx.borrow_and_update();
            let r = self
                .cdp
                .call(self.s(), "Page.navigate", json!({ "url": url }))
                .await?;
            if let Some(err) = r["errorText"].as_str().filter(|e| !e.is_empty()) {
                let le = json!({ "url": url, "code": -1, "description": err });
                self.state.lock().load_error = Some(le);
                return Err(format!("Navigation to {url} failed: {err}"));
            }
            // Same-document navigations (hash changes) carry no loaderId and fire no load event.
            if readiness != "none" && r.get("loaderId").is_some() {
                let _ = tokio::time::timeout(timeout, rx.changed()).await;
            }
            Ok(())
        })
        .await?;
        Ok(self.status_json())
    }

    pub async fn history(&self, delta: i64) -> Result<(), String> {
        let h = self
            .cdp
            .call(self.s(), "Page.getNavigationHistory", json!({}))
            .await?;
        let idx = h["currentIndex"].as_i64().unwrap_or(0) + delta;
        let entries = h["entries"].as_array().cloned().unwrap_or_default();
        if idx < 0 || idx as usize >= entries.len() {
            return Ok(());
        }
        let id = entries[idx as usize]["id"].as_i64().unwrap_or(0);
        self.cdp
            .call(
                self.s(),
                "Page.navigateToHistoryEntry",
                json!({ "entryId": id }),
            )
            .await?;
        Ok(())
    }

    pub async fn reload(&self, ignore_cache: bool) -> Result<(), String> {
        self.cdp
            .call(
                self.s(),
                "Page.reload",
                json!({ "ignoreCache": ignore_cache }),
            )
            .await
            .map(|_| ())
    }

    pub async fn stop_loading(&self) -> Result<(), String> {
        self.cdp
            .call(self.s(), "Page.stopLoading", json!({}))
            .await
            .map(|_| ())
    }

    pub fn status_json(&self) -> Value {
        let st = self.state.lock();
        json!({
            "url": st.url,
            "title": st.title,
            "loading": st.loading,
            "loadError": st.load_error,
            "dialog": st.dialog,
            "fileChooser": st.file_chooser.as_ref().map(|f| json!({ "multiple": f.multiple, "accept": f.accept })),
            "downloads": st.downloads,
            "viewport": { "width": st.width, "height": st.height },
            "colorScheme": st.color_scheme,
            "intervention": st.intervention,
        })
    }

    // ── Script ──

    pub async fn evaluate(&self, expression: &str, await_promise: bool) -> Result<Value, String> {
        self.dialog_guard()?;
        let r = self
            .cdp
            .call_timeout(
                self.s(),
                "Runtime.evaluate",
                json!({ "expression": expression, "returnByValue": true, "awaitPromise": await_promise, "userGesture": true }),
                Duration::from_secs(15),
            )
            .await?;
        if let Some(ex) = r.get("exceptionDetails") {
            let msg = ex["exception"]["description"]
                .as_str()
                .or_else(|| ex["text"].as_str())
                .unwrap_or("evaluation failed");
            return Err(msg.to_string());
        }
        Ok(r["result"]["value"].clone())
    }

    async fn locate(&self, locator: &str) -> Result<(f64, f64, bool), String> {
        let v = self
            .evaluate(&scripts::locate_script(locator), false)
            .await?;
        if let Some(e) = v["error"].as_str() {
            return Err(locator_error(e));
        }
        Ok((
            v["x"].as_f64().unwrap_or(0.0),
            v["y"].as_f64().unwrap_or(0.0),
            v["editable"].as_bool().unwrap_or(false),
        ))
    }

    async fn target_point(&self, args: &Value) -> Result<(f64, f64, bool), String> {
        if let (Some(x), Some(y)) = (args["x"].as_f64(), args["y"].as_f64()) {
            return Ok((x, y, false));
        }
        let loc = args["locator"]
            .as_str()
            .or_else(|| args["selector"].as_str())
            .ok_or("Provide exactly one target.")?;
        self.locate(loc).await
    }

    // ── Input (agent and viewer) ──

    /// Input events return only after the page handled them, so one that opens a JS dialog
    /// would wait for the dialog. A dialog opening counts as done.
    async fn input_call(&self, method: &str, params: Value) -> Result<(), String> {
        let cdp = Arc::clone(&self.cdp);
        let sid = self.session_id.clone();
        let m = method.to_string();
        let mut call = tokio::spawn(async move { cdp.call(Some(&sid), &m, params).await });
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            tokio::select! {
                r = &mut call => return r.map_err(|e| e.to_string())?.map(|_| ()),
                _ = tokio::time::sleep(Duration::from_millis(40)) => {
                    if self.state.lock().dialog.is_some() { return Ok(()); }
                    if Instant::now() >= deadline { return Err(format!("{method} timed out")); }
                }
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn mouse(
        &self,
        kind: &str,
        x: f64,
        y: f64,
        button: &str,
        buttons: i64,
        click_count: i64,
        modifiers: i64,
    ) -> Result<(), String> {
        self.input_call(
            "Input.dispatchMouseEvent",
            json!({ "type": kind, "x": x, "y": y, "button": button, "buttons": buttons, "clickCount": click_count, "modifiers": modifiers }),
        )
        .await
    }

    pub async fn wheel(
        &self,
        x: f64,
        y: f64,
        dx: f64,
        dy: f64,
        modifiers: i64,
    ) -> Result<(), String> {
        self.cdp
            .call(
                self.s(),
                "Input.dispatchMouseEvent",
                json!({ "type": "mouseWheel", "x": x, "y": y, "deltaX": dx, "deltaY": dy, "modifiers": modifiers }),
            )
            .await
            .map(|_| ())
    }

    pub async fn key(
        &self,
        down: bool,
        key: &str,
        code: &str,
        key_code: Option<i64>,
        text: Option<&str>,
        modifiers: i64,
    ) -> Result<(), String> {
        let mut p = json!({
            "type": if down { if text.is_some() { "keyDown" } else { "rawKeyDown" } } else { "keyUp" },
            "key": key,
            "code": code,
            "modifiers": modifiers,
        });
        if let Some(k) = key_code {
            p["windowsVirtualKeyCode"] = json!(k);
            p["nativeVirtualKeyCode"] = json!(k);
        }
        if down && let Some(t) = text {
            p["text"] = json!(t);
            p["unmodifiedText"] = json!(t);
        }
        self.input_call("Input.dispatchKeyEvent", p).await
    }

    pub async fn insert_text(&self, text: &str) -> Result<(), String> {
        self.cdp
            .call(self.s(), "Input.insertText", json!({ "text": text }))
            .await
            .map(|_| ())
    }

    pub async fn click_at(&self, x: f64, y: f64, button: &str, count: i64) -> Result<(), String> {
        let mask = match button {
            "right" => 2,
            "middle" => 4,
            _ => 1,
        };
        self.mouse("mouseMoved", x, y, "none", 0, 0, 0).await?;
        for i in 1..=count.max(1) {
            self.mouse("mousePressed", x, y, button, mask, i, 0).await?;
            self.mouse("mouseReleased", x, y, button, 0, i, 0).await?;
        }
        Ok(())
    }

    /// `preview_act` actions. `secret` replaces `text` for
    /// `type` when the agent passed a secretRef: the value is typed, never returned.
    pub async fn act(
        &self,
        action: &str,
        args: &Value,
        secret: Option<&str>,
    ) -> Result<Value, String> {
        self.dialog_guard()?;
        let label = action.to_string();
        self.record_action(&label, async {
            match action {
                "click" => {
                    let (x, y, _) = self.target_point(args).await?;
                    let button = args["button"].as_str().unwrap_or("left");
                    let count = args["clickCount"].as_i64().unwrap_or(1).clamp(1, 3);
                    self.click_at(x, y, button, count).await?;
                    Ok(json!({ "clicked": true, "x": x, "y": y }))
                }
                "hover" => {
                    let (x, y, _) = self.target_point(args).await?;
                    self.mouse("mouseMoved", x, y, "none", 0, 0, 0).await?;
                    Ok(json!({ "hovered": true }))
                }
                "type" => {
                    let text = secret.map(String::from).or_else(|| args["text"].as_str().map(String::from)).ok_or("Provide text.")?;
                    if let Some(loc) = args["locator"].as_str().or_else(|| args["selector"].as_str()) {
                        let (x, y, editable) = self.locate(loc).await?;
                        if !editable {
                            return Err(format!("Preview automation type requires an editable locator ({} characters).", loc.len()));
                        }
                        self.click_at(x, y, "left", 1).await?;
                    }
                    if args["clear"].as_bool() == Some(true) {
                        self.evaluate(
                            "(() => { const e = document.activeElement; if (!e) return; if ('value' in e) { e.value=''; e.dispatchEvent(new Event('input',{bubbles:true})); } else if (e.isContentEditable) e.textContent=''; })()",
                            false,
                        )
                        .await?;
                    }
                    let editable = self
                        .evaluate("(() => { const e = document.activeElement; return !!e && (e.isContentEditable || ['INPUT','TEXTAREA'].includes(e.tagName)); })()", false)
                        .await?;
                    if editable != json!(true) {
                        return Err("Preview automation type requires an editable focused element.".into());
                    }
                    self.insert_text(&text).await?;
                    // Never echo a secret back.
                    Ok(if secret.is_some() { json!({ "typed": true, "secret": true }) } else { json!({ "typed": true, "length": text.chars().count() }) })
                }
                "press" => {
                    let key = args["key"].as_str().ok_or("Provide key.")?;
                    let mods = args["modifiers"]
                        .as_array()
                        .map(|a| {
                            a.iter().fold(0, |m, x| {
                                m | match x.as_str() {
                                    Some("Alt") => 1,
                                    Some("Control") => 2,
                                    Some("Meta") => 4,
                                    Some("Shift") => 8,
                                    _ => 0,
                                }
                            })
                        })
                        .unwrap_or(0);
                    self.press(key, mods).await?;
                    Ok(json!({ "pressed": key }))
                }
                "scroll" => {
                    let (x, y) = match args["locator"].as_str().or_else(|| args["selector"].as_str()) {
                        Some(loc) => {
                            let (x, y, _) = self.locate(loc).await?;
                            (x, y)
                        }
                        None => {
                            let st = self.state.lock();
                            (st.width as f64 / 2.0, st.height as f64 / 2.0)
                        }
                    };
                    self.wheel(x, y, args["deltaX"].as_f64().unwrap_or(0.0), args["deltaY"].as_f64().unwrap_or(0.0), 0).await?;
                    Ok(json!({ "scrolled": true }))
                }
                "select" => {
                    let loc = args["locator"].as_str().or_else(|| args["selector"].as_str()).ok_or("Provide exactly one of selector or locator.")?;
                    let values = serde_json::to_string(&args["values"]).unwrap_or_else(|_| "[]".into());
                    let body = format!(
                        "if (el.tagName !== 'SELECT') return {{ error: 'not a select' }}; const want = {values}; \
                         for (const o of el.options) o.selected = want.includes(o.value) || want.includes(o.label); \
                         el.dispatchEvent(new Event('input', {{bubbles:true}})); el.dispatchEvent(new Event('change', {{bubbles:true}})); \
                         return {{ selected: Array.from(el.selectedOptions).map(o => o.value) }};"
                    );
                    let v = self.evaluate(&scripts::with_element_script(loc, &body), false).await?;
                    if let Some(e) = v["error"].as_str() {
                        return Err(locator_error(e));
                    }
                    Ok(v)
                }
                "drag" => {
                    let (sx, sy, _) = self.locate(args["source"].as_str().ok_or("Provide source.")?).await?;
                    let (tx, ty, _) = self.locate(args["target"].as_str().ok_or("Provide target.")?).await?;
                    self.mouse("mouseMoved", sx, sy, "none", 0, 0, 0).await?;
                    self.mouse("mousePressed", sx, sy, "left", 1, 1, 0).await?;
                    for i in 1..=10 {
                        let f = i as f64 / 10.0;
                        self.mouse("mouseMoved", sx + (tx - sx) * f, sy + (ty - sy) * f, "left", 1, 0, 0).await?;
                    }
                    self.mouse("mouseReleased", tx, ty, "left", 0, 1, 0).await?;
                    Ok(json!({ "dragged": true }))
                }
                "upload" => {
                    let asked: Vec<String> = args["paths"].as_array().map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default();
                    let roots = self.upload_roots.lock().clone();
                    let paths = confine_upload_paths(&asked, &roots)?;
                    self.upload(&paths, args["locator"].as_str().or_else(|| args["selector"].as_str())).await?;
                    Ok(json!({ "uploaded": paths.len() }))
                }
                other => Err(format!("Unknown action: {other}")),
            }
        })
        .await
    }

    /// Folders the agent's `upload` action may read (the thread's workspace, attachments).
    /// `Page::upload` itself, the user's own picker answer, is not confined.
    pub fn set_upload_roots(&self, roots: Vec<PathBuf>) {
        *self.upload_roots.lock() = roots;
    }

    pub async fn press(&self, key: &str, modifiers: i64) -> Result<(), String> {
        let (k, code, kc, text) = key_info(key);
        let text = if modifiers & (2 | 4) != 0 { None } else { text };
        self.key(true, &k, &code, kc, text.as_deref(), modifiers)
            .await?;
        self.key(false, &k, &code, kc, None, modifiers).await
    }

    pub async fn upload(&self, paths: &[String], locator: Option<&str>) -> Result<(), String> {
        for p in paths {
            if !Path::new(p).is_file() {
                return Err(format!("No such file: {p}"));
            }
        }
        if locator.is_none() {
            let chooser = self.state.lock().file_chooser.take();
            let fc = chooser
                .ok_or("No file picker is open. Pass a locator for an <input type=file>.")?;
            self.cdp
                .call(
                    self.s(),
                    "DOM.setFileInputFiles",
                    json!({ "files": paths, "backendNodeId": fc.backend_node_id }),
                )
                .await?;
            self.notify(Notice::FileChooser(None));
            return Ok(());
        }
        let loc = locator.unwrap_or_default();
        let r = self
            .cdp
            .call(
                self.s(),
                "Runtime.evaluate",
                json!({ "expression": scripts::with_element_script(loc, "return el;"), "returnByValue": false }),
            )
            .await?;
        if r["result"]["subtype"].as_str() != Some("node") {
            return Err(locator_error(&format!("missing:{loc}")));
        }
        let oid = r["result"]["objectId"]
            .as_str()
            .ok_or_else(|| locator_error(&format!("missing:{loc}")))?;
        self.cdp
            .call(
                self.s(),
                "DOM.setFileInputFiles",
                json!({ "files": paths, "objectId": oid }),
            )
            .await?;
        Ok(())
    }

    /// Cancels the open picker (empty upload from a viewer, `uploadPreviewStreamFiles`).
    pub async fn cancel_file_chooser(&self) -> Result<(), String> {
        let fc = self.state.lock().file_chooser.take();
        if let Some(fc) = fc {
            let _ = self
                .cdp
                .call(
                    self.s(),
                    "DOM.setFileInputFiles",
                    json!({ "files": [], "backendNodeId": fc.backend_node_id }),
                )
                .await;
            self.notify(Notice::FileChooser(None));
        }
        Ok(())
    }

    pub async fn answer_select(&self, id: &str, index: i64) -> Result<(), String> {
        let expr = format!(
            "window.__fondation && window.__fondation.answerSelect({}, {index})",
            serde_json::to_string(id).unwrap_or_default()
        );
        self.state.lock().select_menu = None;
        self.notify(Notice::SelectMenu(None));
        self.evaluate(&expr, false).await.map(|_| ())
    }

    pub async fn probe(&self, x: f64, y: f64) -> Result<bool, String> {
        let v = self
            .evaluate(
                &format!("(() => {{ const e = document.elementFromPoint({x}, {y}); return !!e && (e.isContentEditable || ['INPUT','TEXTAREA','SELECT'].includes(e.tagName)); }})()"),
                false,
            )
            .await?;
        Ok(v == json!(true))
    }

    // ── Dialogs ──

    pub async fn dialog(
        &self,
        accept: bool,
        prompt_text: Option<&str>,
        username: Option<&str>,
        password: Option<&str>,
    ) -> Result<Value, String> {
        let d = self
            .state
            .lock()
            .dialog
            .clone()
            .ok_or("No dialog is open.")?;
        if let Some(rid) = &d.auth_challenge_id {
            let resp = if accept {
                json!({ "response": "ProvideCredentials", "username": username.unwrap_or(""), "password": password.unwrap_or("") })
            } else {
                json!({ "response": "CancelAuth" })
            };
            self.cdp
                .call(
                    self.s(),
                    "Fetch.continueWithAuth",
                    json!({ "requestId": rid, "authChallengeResponse": resp }),
                )
                .await?;
            self.state.lock().dialog = None;
            self.notify(Notice::Dialog(None));
        } else {
            let mut p = json!({ "accept": accept });
            if let Some(t) = prompt_text {
                p["promptText"] = json!(t);
            }
            self.cdp
                .call(self.s(), "Page.handleJavaScriptDialog", p)
                .await?;
            self.state.lock().dialog = None;
            self.notify(Notice::Dialog(None));
        }
        Ok(json!({ "handled": true, "type": d.kind, "accepted": accept }))
    }

    // ── Waiting ──

    pub async fn wait_for(&self, args: &Value, timeout: Duration) -> Result<Value, String> {
        let deadline = Instant::now() + timeout;
        let loc = args["locator"]
            .as_str()
            .or_else(|| args["selector"].as_str())
            .map(String::from);
        let text = args["text"].as_str().map(String::from);
        let url_inc = args["urlIncludes"].as_str().map(String::from);
        loop {
            let mut ok = true;
            if let Some(u) = &url_inc {
                ok &= self.state.lock().url.contains(u.as_str());
            }
            if ok && self.state.lock().dialog.is_none() {
                if let Some(l) = &loc {
                    let v = self
                        .evaluate(
                            &scripts::with_element_script(l, "return { found: true };"),
                            false,
                        )
                        .await
                        .unwrap_or(Value::Null);
                    ok &= v["found"] == json!(true);
                }
                if let Some(t) = &text {
                    let expr = format!(
                        "(document.body ? document.body.innerText : '').includes({})",
                        serde_json::to_string(t).unwrap_or_default()
                    );
                    ok &= self.evaluate(&expr, false).await.unwrap_or(Value::Null) == json!(true);
                }
            } else if loc.is_some() || text.is_some() {
                ok = false;
            }
            if ok {
                return Ok(json!({ "matched": true, "url": self.state.lock().url }));
            }
            if Instant::now() >= deadline {
                return Err(format!(
                    "Timed out after {} ms waiting for the condition.",
                    timeout.as_millis()
                ));
            }
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
    }

    // ── Viewport and appearance ──

    async fn apply_viewport(&self, width: u32, height: u32, scale: f64) -> Result<(), String> {
        self.cdp
            .call(
                self.s(),
                "Emulation.setDeviceMetricsOverride",
                json!({ "width": width, "height": height, "deviceScaleFactor": scale, "mobile": false }),
            )
            .await?;
        {
            let mut st = self.state.lock();
            st.width = width;
            st.height = height;
            st.device_scale_factor = scale;
        }
        self.notify(Notice::Viewport { width, height });
        Ok(())
    }

    pub async fn resize(&self, width: u32, height: u32) -> Result<Value, String> {
        let scale = self.state.lock().device_scale_factor;
        self.resize_scaled(width, height, scale).await
    }

    /// Resizes the CSS viewport and sets how many device pixels a CSS pixel takes, so a Retina
    /// viewer gets frames drawn at its backing scale instead of a 1x picture stretched up.
    pub async fn resize_scaled(
        &self,
        width: u32,
        height: u32,
        scale: f64,
    ) -> Result<Value, String> {
        let width = width.clamp(240, 3840);
        let height = height.clamp(240, 3840);
        let scale = if scale.is_finite() {
            scale.clamp(1.0, 3.0)
        } else {
            1.0
        };
        {
            let st = self.state.lock();
            if st.width == width
                && st.height == height
                && (st.device_scale_factor - scale).abs() < 0.01
            {
                return Ok(json!({ "width": width, "height": height, "deviceScaleFactor": scale }));
            }
        }
        self.apply_viewport(width, height, scale).await?;
        let restart = self.screencast.lock().running;
        if restart {
            self.restart_screencast().await;
        }
        Ok(json!({ "width": width, "height": height, "deviceScaleFactor": scale }))
    }

    /// A viewer's pane: CSS viewport = pane size, device scale = its backing scale, and frames
    /// capped at the pane's device pixels, with one screencast restart at most.
    pub async fn fit_viewer(&self, width: u32, height: u32, scale: f64) -> Result<Value, String> {
        let width = width.clamp(240, 3840);
        let height = height.clamp(240, 3840);
        let scale = if scale.is_finite() {
            scale.clamp(1.0, 3.0)
        } else {
            1.0
        };
        let cap = (
            ((width as f64) * scale).ceil() as u32,
            ((height as f64) * scale).ceil() as u32,
        );
        let cap_changed = {
            let mut sc = self.screencast.lock();
            let changed = sc.max_width != cap.0 || sc.max_height != cap.1;
            sc.max_width = cap.0;
            sc.max_height = cap.1;
            changed
        };
        let same_viewport = {
            let st = self.state.lock();
            st.width == width
                && st.height == height
                && (st.device_scale_factor - scale).abs() < 0.01
        };
        if !same_viewport {
            self.apply_viewport(width, height, scale).await?;
        }
        if (cap_changed || !same_viewport) && self.screencast.lock().running {
            self.restart_screencast().await;
        }
        Ok(json!({ "width": width, "height": height, "deviceScaleFactor": scale }))
    }

    pub fn device_scale_factor(&self) -> f64 {
        self.state.lock().device_scale_factor
    }

    pub async fn set_color_scheme(&self, scheme: &str) -> Result<(), String> {
        let value = match scheme {
            "light" | "dark" => scheme,
            _ => "",
        };
        self.cdp
            .call(
                self.s(),
                "Emulation.setEmulatedMedia",
                json!({ "features": [{ "name": "prefers-color-scheme", "value": value }] }),
            )
            .await?;
        self.state.lock().color_scheme = if value.is_empty() {
            "system".into()
        } else {
            value.into()
        };
        Ok(())
    }

    // ── Snapshot ──

    pub async fn snapshot(&self) -> Result<Value, String> {
        let snap = self.evaluate(scripts::SNAPSHOT_SCRIPT, false).await?;
        let shot = self
            .cdp
            .call(
                self.s(),
                "Page.captureScreenshot",
                json!({ "format": "png" }),
            )
            .await?;
        let st = self.state.lock();
        Ok(json!({
            "url": snap["url"],
            "title": snap["title"],
            "loading": st.loading,
            "loadError": st.load_error,
            "visibleText": snap["visibleText"],
            "accessibilityTree": snap["tree"],
            "consoleEntries": st.console.iter().rev().take(50).collect::<Vec<_>>(),
            "networkEntries": st.network.iter().rev().take(50).collect::<Vec<_>>(),
            "actionTimeline": st.actions.iter().rev().take(30).collect::<Vec<_>>(),
            "screenshot": { "mimeType": "image/png", "data": shot["data"], "width": st.width, "height": st.height },
        }))
    }

    pub async fn screenshot_png(&self) -> Result<Vec<u8>, String> {
        let shot = self
            .cdp
            .call(
                self.s(),
                "Page.captureScreenshot",
                json!({ "format": "png" }),
            )
            .await?;
        base64::engine::general_purpose::STANDARD
            .decode(shot["data"].as_str().unwrap_or(""))
            .map_err(|e| e.to_string())
    }

    // ── Screencast ──

    async fn start_screencast(&self, max_width: u32, max_height: u32) {
        let _ = self
            .cdp
            .call(
                self.s(),
                "Page.startScreencast",
                // Quality 92: text stays sharp at Retina scale (70 smeared glyph edges).
                json!({ "format": "jpeg", "quality": 92, "maxWidth": max_width, "maxHeight": max_height, "everyNthFrame": 1 }),
            )
            .await;
    }

    async fn restart_screencast(&self) {
        let (w, h) = {
            let sc = self.screencast.lock();
            (sc.max_width, sc.max_height)
        };
        let _ = self
            .cdp
            .call(self.s(), "Page.stopScreencast", json!({}))
            .await;
        self.start_screencast(w, h).await;
    }

    async fn ensure_screencast(&self) {
        let start = {
            let mut sc = self.screencast.lock();
            let want = sc.viewers > 0 || self.recording.lock().is_some();
            if want && !sc.running {
                sc.running = true;
                Some((sc.max_width, sc.max_height))
            } else if !want && sc.running {
                sc.running = false;
                None
            } else {
                return;
            }
        };
        match start {
            Some((w, h)) => self.start_screencast(w, h).await,
            None => {
                let _ = self
                    .cdp
                    .call(self.s(), "Page.stopScreencast", json!({}))
                    .await;
            }
        }
    }

    /// A viewer starts watching. The largest frame cap wins.
    pub async fn attach_viewer(&self, max_width: u32, max_height: u32) {
        let restart = {
            let mut sc = self.screencast.lock();
            sc.viewers += 1;
            let grow = max_width > sc.max_width || max_height > sc.max_height || sc.viewers == 1;
            if grow {
                sc.max_width = if sc.viewers == 1 {
                    max_width
                } else {
                    sc.max_width.max(max_width)
                };
                sc.max_height = if sc.viewers == 1 {
                    max_height
                } else {
                    sc.max_height.max(max_height)
                };
            }
            grow && sc.running
        };
        if restart {
            self.restart_screencast().await;
        }
        self.ensure_screencast().await;
        // A new viewer of a quiet page still needs a picture.
        if self.last_frame().is_some() && !restart {
            let _ = self
                .cdp
                .call(self.s(), "Page.stopScreencast", json!({}))
                .await;
            let (w, h) = {
                let sc = self.screencast.lock();
                (sc.max_width, sc.max_height)
            };
            self.start_screencast(w, h).await;
        }
    }

    pub async fn detach_viewer(&self) {
        {
            let mut sc = self.screencast.lock();
            sc.viewers = sc.viewers.saturating_sub(1);
        }
        self.ensure_screencast().await;
    }

    pub async fn set_frame_cap(&self, max_width: u32, max_height: u32) {
        {
            let mut sc = self.screencast.lock();
            sc.max_width = max_width.max(1);
            sc.max_height = max_height.max(1);
        }
        if self.screencast.lock().running {
            self.restart_screencast().await;
        }
    }

    pub fn viewers(&self) -> usize {
        self.screencast.lock().viewers
    }

    // ── Recording ──

    pub fn recording_status(&self) -> Value {
        let r = self.recording.lock();
        json!({ "recording": r.is_some(), "startedAt": r.as_ref().map(|r| r.started_at.clone()) })
    }

    pub async fn recording_start(&self) -> Result<Value, String> {
        {
            let mut r = self.recording.lock();
            if r.is_some() {
                return Err("A recording is already running on this tab.".into());
            }
            let dir = tempfile::Builder::new()
                .prefix("fondation-rec-")
                .tempdir()
                .map_err(|e| e.to_string())?;
            *r = Some(Recording {
                dir,
                frames: Vec::new(),
                started_at: now_iso(),
            });
        }
        self.ensure_screencast().await;
        // Force a first frame even on a still page.
        self.restart_screencast().await;
        Ok(self.recording_status())
    }

    /// Encodes the frames to WebM (VP8) with ffmpeg into `out_dir`.
    pub async fn recording_stop(&self, out_dir: &Path) -> Result<Value, String> {
        let rec = self
            .recording
            .lock()
            .take()
            .ok_or("No recording is running on this tab.")?;
        self.ensure_screencast().await;
        let mut frames = rec.frames;
        if frames.is_empty() {
            // A page that never changed still yields one frame.
            let png = self.screenshot_png().await?;
            let p = rec.dir.path().join("still.png");
            std::fs::write(&p, png).map_err(|e| e.to_string())?;
            frames.push((p, Instant::now()));
        }
        let ffmpeg = crate::find_ffmpeg().ok_or_else(|| {
            format!(
                "Recording needs ffmpeg on the host. Run this once on the host, then try again: {}",
                crate::FFMPEG_COMMAND
            )
        })?;
        let mut list = String::new();
        for (i, (path, at)) in frames.iter().enumerate() {
            let next = frames
                .get(i + 1)
                .map(|f| f.1)
                .unwrap_or_else(|| *at + Duration::from_millis(500));
            let dur = next.saturating_duration_since(*at).as_secs_f64().max(0.034);
            list.push_str(&format!("file '{}'\nduration {dur:.3}\n", path.display()));
        }
        if let Some((last, _)) = frames.last() {
            list.push_str(&format!("file '{}'\n", last.display()));
        }
        let list_path = rec.dir.path().join("frames.txt");
        std::fs::write(&list_path, list).map_err(|e| e.to_string())?;
        std::fs::create_dir_all(out_dir).map_err(|e| e.to_string())?;
        let id = format!("rec_{}", uuid::Uuid::now_v7().simple());
        let out = out_dir.join(format!("{id}.webm"));
        let status = tokio::process::Command::new(&ffmpeg)
            .args([
                "-y",
                "-loglevel",
                "error",
                "-f",
                "concat",
                "-safe",
                "0",
                "-i",
            ])
            .arg(&list_path)
            .args([
                "-vf",
                "scale=trunc(iw/2)*2:trunc(ih/2)*2,fps=30",
                "-c:v",
                "libvpx",
                "-b:v",
                "1M",
                "-pix_fmt",
                "yuv420p",
            ])
            .arg(&out)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .await
            .map_err(|e| e.to_string())?;
        if !status.success() {
            return Err("Preview recording could not be saved to the agent environment.".into());
        }
        let size = std::fs::metadata(&out).map(|m| m.len()).unwrap_or(0);
        Ok(
            json!({ "id": id, "path": out.display().to_string(), "mimeType": "video/webm", "sizeBytes": size, "createdAt": now_iso(), "frames": frames.len() }),
        )
    }

    pub async fn close(&self) -> Result<(), String> {
        let r = self
            .cdp
            .call(
                None,
                "Target.closeTarget",
                json!({ "targetId": self.target_id }),
            )
            .await
            .map(|_| ());
        // Viewers learn at once, even before the browser's own targetDestroyed event.
        self.notify(Notice::Closed);
        r
    }
}

fn method_name(params: &Value) -> &str {
    if params.get("errorText").is_some() {
        "Network.loadingFailed"
    } else {
        "Network.responseReceived"
    }
}

fn method_is_failure(m: &str) -> bool {
    m == "Network.loadingFailed"
}

/// Error messages for element locators.
pub fn locator_error(e: &str) -> String {
    if e.starts_with("stale:") {
        "This element ref is stale. Navigation, dialogs, and new snapshots replace refs; take a fresh snapshot and use its refs.".into()
    } else if let Some(l) = e.strip_prefix("missing:") {
        format!("No element matches {l}.")
    } else if let Some(m) = e.strip_prefix("invalid:") {
        format!("Invalid selector: {m}")
    } else {
        e.to_string()
    }
}

/// DOM key name to (key, code, windows key code, text).
pub fn key_info(key: &str) -> (String, String, Option<i64>, Option<String>) {
    let named = |k: &str, code: &str, kc: i64, text: Option<&str>| {
        (
            k.to_string(),
            code.to_string(),
            Some(kc),
            text.map(String::from),
        )
    };
    match key {
        "Enter" => named("Enter", "Enter", 13, Some("\r")),
        "Tab" => named("Tab", "Tab", 9, None),
        "Backspace" => named("Backspace", "Backspace", 8, None),
        "Delete" => named("Delete", "Delete", 46, None),
        "Escape" => named("Escape", "Escape", 27, None),
        "ArrowUp" => named("ArrowUp", "ArrowUp", 38, None),
        "ArrowDown" => named("ArrowDown", "ArrowDown", 40, None),
        "ArrowLeft" => named("ArrowLeft", "ArrowLeft", 37, None),
        "ArrowRight" => named("ArrowRight", "ArrowRight", 39, None),
        "Home" => named("Home", "Home", 36, None),
        "End" => named("End", "End", 35, None),
        "PageUp" => named("PageUp", "PageUp", 33, None),
        "PageDown" => named("PageDown", "PageDown", 34, None),
        " " | "Space" => named(" ", "Space", 32, Some(" ")),
        k if k.chars().count() == 1 => {
            let c = k.chars().next().unwrap_or(' ');
            let up = c.to_ascii_uppercase();
            let code = if c.is_ascii_alphabetic() {
                format!("Key{up}")
            } else if c.is_ascii_digit() {
                format!("Digit{c}")
            } else {
                String::new()
            };
            let kc = if c.is_ascii_alphanumeric() {
                Some(up as i64)
            } else {
                None
            };
            (k.to_string(), code, kc, Some(k.to_string()))
        }
        other => (other.to_string(), other.to_string(), None, None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn urls_follow_the_guidance() {
        assert_eq!(normalize_url("example.com").unwrap(), "https://example.com");
        assert_eq!(
            normalize_url("localhost:3000/x").unwrap(),
            "http://localhost:3000/x"
        );
        assert_eq!(
            normalize_url("127.0.0.1:8080").unwrap(),
            "http://127.0.0.1:8080"
        );
        assert!(normalize_url("javascript:alert(1)").is_err());
        assert!(normalize_url("ftp://x").is_err());
        assert_eq!(normalize_url("about:blank").unwrap(), "about:blank");
        assert_eq!(
            normalize_url("HTTPS://Example.com/a").unwrap(),
            "HTTPS://Example.com/a"
        );
        assert_eq!(
            normalize_url("localhost:3000").unwrap(),
            "http://localhost:3000"
        );
    }

    #[test]
    fn local_and_script_urls_are_refused() {
        for url in [
            "file:///Users/me/.ssh/id_ed25519",
            "FILE:///etc/passwd",
            "file:/etc/passwd",
            "data:text/html,<script>alert(1)</script>",
            "Data:text/plain,x",
            "javascript:alert(1)",
            " JavaScript:alert(1)",
            "chrome://settings",
            "chrome:settings",
            "chrome-extension://abc/x.html",
            "devtools://devtools/bundled/inspector.html",
            "view-source:https://example.com",
            "blob:https://example.com/uuid",
            "filesystem:https://example.com/temporary/x",
            "about:config",
            "vbscript:x",
            "//evil.example/x",
        ] {
            assert!(normalize_url(url).is_err(), "{url} should be refused");
        }
    }

    #[test]
    fn uploads_stay_inside_the_roots() {
        let root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let ok = root.path().join("photo.png");
        std::fs::write(&ok, b"png").unwrap();
        let secret = outside.path().join("id_ed25519");
        std::fs::write(&secret, b"key").unwrap();
        std::fs::create_dir(root.path().join("sub")).unwrap();
        let roots = vec![root.path().to_path_buf()];
        let s = |p: &Path| p.display().to_string();

        let got = confine_upload_paths(&[s(&ok)], &roots).unwrap();
        assert_eq!(got, vec![s(&std::fs::canonicalize(&ok).unwrap())]);

        // Outside every root, through `..`, relative, a folder, no roots at all.
        assert!(confine_upload_paths(&[s(&secret)], &roots).is_err());
        let dotdot = root
            .path()
            .join("sub/../..")
            .join(outside.path().file_name().unwrap())
            .join("id_ed25519");
        assert!(confine_upload_paths(&[s(&dotdot)], &roots).is_err());
        assert!(confine_upload_paths(&["photo.png".into()], &roots).is_err());
        assert!(confine_upload_paths(&[s(&root.path().join("sub"))], &roots).is_err());
        assert!(confine_upload_paths(&[s(&ok)], &[]).is_err());
        assert!(confine_upload_paths(&[], &roots).is_err());
        // One bad path refuses the whole upload.
        assert!(confine_upload_paths(&[s(&ok), s(&secret)], &roots).is_err());

        // A symlink inside the root that points outside it.
        #[cfg(unix)]
        {
            let link = root.path().join("innocent.txt");
            std::os::unix::fs::symlink(&secret, &link).unwrap();
            assert!(confine_upload_paths(&[s(&link)], &roots).is_err());
        }
    }

    #[test]
    fn key_names_map_to_cdp() {
        assert_eq!(key_info("Enter").2, Some(13));
        assert_eq!(key_info("a").1, "KeyA");
        assert_eq!(key_info("5").1, "Digit5");
    }

    #[test]
    fn stale_ref_message_is_stable() {
        assert!(locator_error("stale:e3").starts_with("This element ref is stale."));
    }
}
