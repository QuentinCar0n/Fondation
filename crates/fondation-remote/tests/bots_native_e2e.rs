//! Native bot turns end to end (bots P2), through the real daemon router and turn path.
//!
//! The bot's model is a fake vendor on `127.0.0.1:0` (scripted JSON answers, every request
//! recorded), reached through the engine's client factory (`bots_glue::install_full`), so no
//! environment variable is set. The Fondation Computer Helper is the fake one of
//! `fondation-bots`. The device connectors hub is installed first with a memory vault
//! (`device_connectors::install_with_vault`): the login Keychain is never touched. The hub is
//! one per process, so the tests share its vault: the Anthropic key (always the same value) is
//! stored by the turn, stop and cost cap tests, only the native turn test touches the xAI entry
//! and only `missing_key_marks_turn_failed` the OpenAI one.

use std::collections::HashMap;
use std::future::Future;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::Router;
use axum::body::Bytes;
use axum::extract::State;
use axum::http::{HeaderMap, Uri};
use axum::response::IntoResponse;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_bots::BotTables;
use fondation_bots::computer::ProcessHelperClient;
use fondation_bots::engine_native::anthropic::AnthropicClient;
use fondation_bots::engine_native::openai_compat::OpenAiCompatClient;
use fondation_bots::engine_native::{ClientFactory, ModelClient};
use fondation_bots::{InboxEntry, InboxState, JournalEntry, NativeVendor};
use fondation_protocol::{
    CommandEnvelope, OrchestrationCommand, RunState, TimelinePage, TurnItemKind,
};
use fondation_providers::{ClaudeCliAdapter, ProviderRegistry};
use fondation_remote::bots_native::NATIVE_INSTANCE_ID;
use fondation_remote::device_connectors::{self, MemoryVault};
use fondation_remote::{FondationRuntime, bots_glue, build_router};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::net::TcpListener;

/// Longest wait of any step.
const STEP: Duration = Duration::from_secs(30);
const ANTHROPIC_KEY: &str = "sk-ant-e2e-0123456789";
const OPENAI_KEY: &str = "sk-openai-e2e-0123456789";
const XAI_KEY: &str = "xai-e2e-0123456789";

// ── Fake vendor ──

/// One request the fake vendor got.
#[derive(Debug, Clone)]
struct Recorded {
    path: String,
    headers: HashMap<String, String>,
    body: Value,
}

/// Answers of the fake vendor, in order: a JSON body and an optional delay.
type Script = Vec<(Value, Option<Duration>)>;

#[derive(Clone)]
struct VendorState {
    script: Arc<Mutex<Script>>,
    requests: Arc<Mutex<Vec<Recorded>>>,
}

/// A model vendor answering every path with its script, in order (the last answer repeats).
struct FakeVendor {
    base: String,
    requests: Arc<Mutex<Vec<Recorded>>>,
}

async fn vendor_answer(
    State(s): State<VendorState>,
    uri: Uri,
    headers: HeaderMap,
    body: Bytes,
) -> axum::response::Response {
    let headers = headers
        .iter()
        .map(|(k, v)| {
            (
                k.as_str().to_ascii_lowercase(),
                v.to_str().unwrap_or_default().to_string(),
            )
        })
        .collect();
    s.requests.lock().push(Recorded {
        path: uri.path().to_string(),
        headers,
        body: serde_json::from_slice(&body).unwrap_or(Value::Null),
    });
    let (answer, delay) = {
        let mut q = s.script.lock();
        if q.len() > 1 {
            q.remove(0)
        } else {
            q[0].clone()
        }
    };
    if let Some(d) = delay {
        tokio::time::sleep(d).await;
    }
    ([("content-type", "application/json")], answer.to_string()).into_response()
}

impl FakeVendor {
    async fn start(script: Script) -> Self {
        let requests = Arc::new(Mutex::new(Vec::new()));
        let state = VendorState {
            script: Arc::new(Mutex::new(script)),
            requests: requests.clone(),
        };
        let app = Router::new().fallback(vendor_answer).with_state(state);
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        Self {
            base: format!("http://{addr}"),
            requests,
        }
    }

    fn requests(&self) -> Vec<Recorded> {
        self.requests.lock().clone()
    }

    /// Every vendor's client at this fake.
    fn factory(&self) -> ClientFactory {
        let base = self.base.clone();
        Arc::new(move |vendor, key, cancel| -> Arc<dyn ModelClient> {
            match vendor {
                NativeVendor::Anthropic => {
                    Arc::new(AnthropicClient::new(base.clone(), key, cancel))
                }
                NativeVendor::Xai | NativeVendor::Openai => {
                    Arc::new(OpenAiCompatClient::new(vendor, base.clone(), key, cancel))
                }
            }
        })
    }
}

fn usage() -> Value {
    json!({ "input_tokens": 1200, "output_tokens": 40, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0 })
}

/// Anthropic answer that asks for one screenshot.
fn anthropic_screenshot() -> Value {
    json!({
        "id": "msg_e2e_1", "type": "message", "role": "assistant", "model": "claude-opus-5-5",
        "content": [
            { "type": "text", "text": "Let me look at the screen." },
            { "type": "tool_use", "id": "toolu_e2e_1", "name": "screenshot", "input": {} }
        ],
        "stop_reason": "tool_use", "stop_details": null, "usage": usage(),
    })
}

/// Anthropic turn asking for one shell command (the tool step where there is no computer use).
fn anthropic_shell() -> Value {
    json!({
        "id": "msg_e2e_1", "type": "message", "role": "assistant", "model": "claude-opus-5-5",
        "content": [
            { "type": "text", "text": "Let me check." },
            { "type": "tool_use", "id": "toolu_e2e_1", "name": "shell", "input": { "command": "echo ok" } }
        ],
        "stop_reason": "tool_use", "stop_details": null, "usage": usage(),
    })
}

/// Anthropic final answer.
fn anthropic_done(text: &str) -> Value {
    json!({
        "id": "msg_e2e_2", "type": "message", "role": "assistant", "model": "claude-opus-5-5",
        "content": [{ "type": "text", "text": text }],
        "stop_reason": "end_turn", "stop_details": null, "usage": usage(),
    })
}

/// OpenAI final answer.
fn openai_done(text: &str) -> Value {
    json!({
        "id": "chatcmpl-e2e", "object": "chat.completion", "created": 1797300010,
        "model": "gpt-6.2-sol",
        "choices": [{
            "index": 0,
            "message": { "role": "assistant", "content": text, "refusal": null },
            "finish_reason": "stop"
        }],
        "usage": { "prompt_tokens": 900, "completion_tokens": 40, "total_tokens": 940 }
    })
}

// ── Daemon ──

fn fake_helper() -> PathBuf {
    PathBuf::from(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../fondation-bots/tests/support/fake_computer_helper.py"
    ))
}

struct Daemon {
    rt: Arc<FondationRuntime>,
    base: String,
    http: reqwest::Client,
    token: String,
}

/// A daemon over `dir` whose native bots reach `vendor`.
async fn spawn_daemon(dir: &Path, vendor: &FakeVendor) -> Daemon {
    let script = dir.join("helper.json");
    std::fs::write(
        &script,
        json!({ "frontmostApp": "com.apple.TextEdit", "screen": [1440, 900] }).to_string(),
    )
    .unwrap();
    let helper = ProcessHelperClient::spawn_with_env(
        &fake_helper(),
        vec![
            ("FAKE_HELPER_SCRIPT".into(), script.display().to_string()),
            (
                "FAKE_HELPER_LOG".into(),
                dir.join("helper.log").display().to_string(),
            ),
        ],
    )
    .unwrap();
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("data")).unwrap());
    // Before `build_router`: its own install then keeps this memory vault (first call wins).
    device_connectors::install_with_vault(Arc::clone(&store), Box::new(MemoryVault::default()));
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    // A visible provider beside the hidden native one (`/api/providers` lists it alone).
    reg.register(Arc::new(ClaudeCliAdapter::new(
        "claude-test",
        Some(dir.join("no-claude")),
    )));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let token = fondation_remote::local_guard::ensure_token(rt.store.data_dir()).unwrap();
    let _ = bots_glue::install_full(
        &rt,
        Some(Arc::new(helper)),
        Some(dir.join("bots")),
        Some(vendor.factory()),
    );
    let app = build_router(Arc::clone(&rt)).into_make_service_with_connect_info::<SocketAddr>();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    Daemon {
        rt,
        base: format!("http://127.0.0.1:{port}"),
        http: reqwest::Client::builder()
            .no_proxy()
            .timeout(STEP)
            .build()
            .unwrap(),
        token,
    }
}

impl Daemon {
    /// Status and body text.
    async fn request(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Value>,
    ) -> (u16, String) {
        let mut req = self
            .http
            .request(method, format!("{}{path}", self.base))
            .bearer_auth(&self.token);
        if let Some(b) = body {
            req = req.json(&b);
        }
        let resp = req.send().await.unwrap();
        let status = resp.status().as_u16();
        (status, resp.text().await.unwrap())
    }

    async fn get(&self, path: &str) -> Value {
        let (status, text) = self.request(reqwest::Method::GET, path, None).await;
        assert_eq!(status, 200, "GET {path}: {text}");
        serde_json::from_str(&text).unwrap()
    }

    async fn post(&self, path: &str, body: Value) -> (u16, Value) {
        let (status, text) = self.request(reqwest::Method::POST, path, Some(body)).await;
        (
            status,
            serde_json::from_str(&text).unwrap_or(Value::String(text)),
        )
    }

    async fn put_key(&self, vendor: &str, key: &str) -> (u16, String) {
        self.request(
            reqwest::Method::PUT,
            &format!("/api/bots/native/keys/{vendor}"),
            Some(json!({ "key": key })),
        )
        .await
    }

    async fn vendors(&self) -> (Value, String) {
        let (status, text) = self
            .request(reqwest::Method::GET, "/api/bots/native/vendors", None)
            .await;
        assert_eq!(status, 200, "{text}");
        (serde_json::from_str(&text).unwrap(), text)
    }

    /// `POST /api/bots`, native engine of `vendor` with its default model, full access.
    async fn create_native_bot(&self, vendor: NativeVendor) -> Value {
        self.create_native_bot_with(vendor, vendor.default_model(), None)
            .await
    }

    /// `create_native_bot` with its own model and limits.
    async fn create_native_bot_with(
        &self,
        vendor: NativeVendor,
        model: &str,
        limits: Option<Value>,
    ) -> Value {
        let mut body = json!({
            "name": "Native",
            "avatar": "N",
            "engine": {
                "kind": "native",
                "vendor": vendor.slug(),
                "model": model,
                "secretId": vendor.vault_name(),
            },
            "mode": "full_access",
            "template": "empty",
        });
        if let Some(l) = limits {
            body["limits"] = l;
        }
        let (status, bot) = self.post("/api/bots", body).await;
        assert_eq!(status, 201, "{bot}");
        bot
    }

    /// `POST /api/bots/{id}/inbox`; returns the entry id.
    async fn push(&self, bot: &Value, body: &str) -> String {
        let (status, v) = self
            .post(
                &format!("/api/bots/{}/inbox", id(bot)),
                json!({ "body": body }),
            )
            .await;
        assert_eq!(status, 202, "{v}");
        v["entry"]["id"].as_str().unwrap().to_string()
    }

    async fn page(&self, thread_id: &str) -> TimelinePage {
        serde_json::from_value(
            self.get(&format!("/api/threads/{thread_id}?limit=200"))
                .await,
        )
        .unwrap()
    }

    fn inbox(&self, inbox_id: &str) -> InboxEntry {
        self.rt
            .bots()
            .unwrap()
            .store
            .get_inbox(inbox_id)
            .unwrap()
            .unwrap()
    }

    /// Every inbox entry of the bot.
    fn entry_count(&self, bot: &Value) -> usize {
        self.rt
            .store
            .with_bot_tables(|tx| {
                tx.query_row(
                    "SELECT COUNT(*) FROM bot_inbox WHERE bot_id = ?1",
                    [id(bot)],
                    |r| r.get::<_, i64>(0),
                )
            })
            .unwrap() as usize
    }

    async fn status(&self, bot: &Value) -> String {
        let v = self.get(&format!("/api/bots/{}", id(bot))).await;
        v["bot"]["status"].as_str().unwrap().to_string()
    }

    async fn journal(&self, bot: &Value) -> Vec<JournalEntry> {
        serde_json::from_value(
            self.get(&format!("/api/bots/{}/journal?limit=200", id(bot)))
                .await,
        )
        .unwrap()
    }
}

fn id(bot: &Value) -> &str {
    bot["id"].as_str().unwrap()
}

fn home(bot: &Value) -> &str {
    bot["homeThreadId"].as_str().unwrap()
}

/// `code` of a bots error body (`docs/bots/error-codes.json`).
fn code_of(body: &str) -> String {
    serde_json::from_str::<Value>(body).unwrap()["code"]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

/// Polls `check` every 50 ms until it gives a value; panics after `STEP`.
async fn wait_until<T, F, Fut>(what: &str, check: F) -> T
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Option<T>>,
{
    wait_within(what, STEP, check).await
}

/// `wait_until` that panics after `limit`.
async fn wait_within<T, F, Fut>(what: &str, limit: Duration, mut check: F) -> T
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Option<T>>,
{
    let deadline = Instant::now() + limit;
    loop {
        if let Some(v) = check().await {
            return v;
        }
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

async fn wait_state(d: &Daemon, inbox_id: &str, state: InboxState) {
    wait_until("inbox entry state", || async {
        (d.inbox(inbox_id).state == state).then_some(())
    })
    .await;
}

/// Final assistant messages of the page, in order.
fn assistant_texts(page: &TimelinePage) -> Vec<String> {
    page.items
        .iter()
        .filter_map(|i| match &i.kind {
            TurnItemKind::AssistantMessage {
                text,
                streaming: false,
            } => Some(text.clone()),
            _ => None,
        })
        .collect()
}

/// Longest wait for a home thread's run to reach its final state once the turn's message or
/// inbox state is seen: the run closes just after, on another task.
const RUN_STATE_WAIT: Duration = Duration::from_secs(10);

/// Polls the bot's home thread until `done` holds for its run state (`what` names it in the
/// panic), within `RUN_STATE_WAIT`; returns that page.
async fn wait_run_state(
    d: &Daemon,
    bot: &Value,
    what: &str,
    done: fn(&RunState) -> bool,
) -> TimelinePage {
    wait_within(what, RUN_STATE_WAIT, || async {
        let page = d.page(home(bot)).await;
        done(&page.thread.run_state).then_some(page)
    })
    .await
}

/// Waits for `text` among the home thread's assistant messages; returns the page.
async fn wait_message(d: &Daemon, bot: &Value, text: &str) -> TimelinePage {
    wait_until("assistant message", || async {
        let page = d.page(home(bot)).await;
        assistant_texts(&page)
            .iter()
            .any(|t| t == text)
            .then_some(page)
    })
    .await
}

fn interrupt_reasons(page: &TimelinePage) -> Vec<String> {
    page.items
        .iter()
        .filter_map(|i| match &i.kind {
            TurnItemKind::RunInterruptRequest { reason } => Some(reason.clone()),
            _ => None,
        })
        .collect()
}

/// The key routes: stored under the vendor's entry, never echoed, bad values refused without
/// the value. Runs everywhere (the turn below needs computer use).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn native_key_routes_never_echo_the_key() {
    let dir = tempfile::tempdir().unwrap();
    let vendor = FakeVendor::start(vec![]).await;
    let d = spawn_daemon(dir.path(), &vendor).await;

    // Keys: stored under the vendor's entry, never echoed. A paste's outer spaces go; a space
    // or a control character inside is refused without the value.
    for bad in [
        format!("sk-ant {ANTHROPIC_KEY}"),
        format!("{ANTHROPIC_KEY}\nx"),
        format!("{ANTHROPIC_KEY}\u{7}"),
        format!("{ANTHROPIC_KEY}\u{e9}"),
    ] {
        let (status, body) = d.put_key("anthropic", &bad).await;
        assert_eq!(status, 400, "{body}");
        assert!(!body.contains(ANTHROPIC_KEY), "{body}");
        assert_eq!(code_of(&body), "bad_key", "{body}");
    }
    let (status, body) = d
        .put_key("anthropic", &format!("  {ANTHROPIC_KEY}\n"))
        .await;
    assert_eq!(status, 204, "{body}");
    assert!(body.is_empty(), "{body}");
    let (status, body) = d.put_key("mistral", ANTHROPIC_KEY).await;
    assert_eq!(status, 404, "{body}");
    assert!(!body.contains(ANTHROPIC_KEY), "{body}");
    assert_eq!(code_of(&body), "unknown_vendor", "{body}");
    let (status, body) = d.put_key("anthropic", "").await;
    assert_eq!(status, 400, "{body}");
    assert_eq!(code_of(&body), "bad_key", "{body}");
    let (status, body) = d.put_key("xai", XAI_KEY).await;
    assert_eq!(status, 204, "{body}");
    let (vendors, text) = d.vendors().await;
    assert!(
        !text.contains(ANTHROPIC_KEY) && !text.contains(XAI_KEY),
        "{text}"
    );
    let anthropic = vendors
        .as_array()
        .unwrap()
        .iter()
        .find(|v| v["vendor"] == "anthropic")
        .unwrap();
    assert_eq!(anthropic["hasKey"], true, "{vendors}");
    assert_eq!(anthropic["label"], "Anthropic");
    assert_eq!(anthropic["defaultModel"], "claude-opus-5-6");
    assert_eq!(anthropic["secretId"], "BOT_ANTHROPIC_API_KEY");
    assert_eq!(anthropic["models"][0], "claude-opus-5-6");
    assert_eq!(anthropic["models"][1], "claude-opus-5-5");
    let xai = |v: &Value| {
        v.as_array()
            .unwrap()
            .iter()
            .find(|v| v["vendor"] == "xai")
            .unwrap()["hasKey"]
            .clone()
    };
    assert_eq!(xai(&vendors), true);
    let (status, body) = d
        .request(reqwest::Method::DELETE, "/api/bots/native/keys/xai", None)
        .await;
    assert_eq!(status, 204, "{body}");
    assert_eq!(xai(&d.vendors().await.0), false);
}

/// A native turn in the bot's home thread: its tool row, answer, journal, cost and requests. The
/// tool step is a screenshot where there is computer use, a shell command on Windows.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn native_bot_turn_shows_in_home_thread() {
    let dir = tempfile::tempdir().unwrap();
    let first = if cfg!(windows) {
        anthropic_shell()
    } else {
        anthropic_screenshot()
    };
    let vendor = FakeVendor::start(vec![
        (first, None),
        (anthropic_done("Captured: a TextEdit window."), None),
    ])
    .await;
    let d = spawn_daemon(dir.path(), &vendor).await;

    let (status, body) = d.put_key("anthropic", ANTHROPIC_KEY).await;
    assert_eq!(status, 204, "{body}");

    let bot = d.create_native_bot(NativeVendor::Anthropic).await;
    let inbox_id = d.push(&bot, "Prends une capture").await;
    wait_state(&d, &inbox_id, InboxState::Done).await;
    wait_until("bot idle", || async {
        (d.status(&bot).await == "idle").then_some(())
    })
    .await;

    // The run closes just after the turn: wait for it, never read it once (load race).
    let page = wait_run_state(&d, &bot, "run completed", |s| {
        matches!(s, RunState::Completed { .. })
    })
    .await;
    let users: Vec<&str> = page
        .items
        .iter()
        .filter_map(|i| match &i.kind {
            TurnItemKind::UserMessage { text, .. } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(users, ["Prends une capture"], "{:?}", page.items);
    if cfg!(windows) {
        let command = page
            .items
            .iter()
            .find_map(|i| match &i.kind {
                TurnItemKind::CommandExecution {
                    command, exit_code, ..
                } => Some((command.clone(), *exit_code)),
                _ => None,
            })
            .expect("command row");
        assert_eq!(
            command,
            ("echo ok".to_string(), Some(0)),
            "{:?}",
            page.items
        );
    } else {
        let tool = page
            .items
            .iter()
            .find_map(|i| match &i.kind {
                TurnItemKind::DynamicTool {
                    name,
                    status,
                    server,
                    ..
                } => Some((name.clone(), status.clone(), server.clone())),
                _ => None,
            })
            .expect("tool row");
        assert_eq!(
            tool,
            (
                "mcp__fondation-computer__screenshot".to_string(),
                "completed".to_string(),
                Some("fondation-computer".to_string())
            )
        );
    }
    let last_text = page.items.iter().rev().find_map(|i| match &i.kind {
        TurnItemKind::AssistantMessage {
            text,
            streaming: false,
        } => Some(text.clone()),
        _ => None,
    });
    assert_eq!(last_text.as_deref(), Some("Captured: a TextEdit window."));
    assert_eq!(page.thread.provider_instance_id, NATIVE_INSTANCE_ID);
    let page_text = serde_json::to_string(&page.items).unwrap();
    assert!(!page_text.contains(ANTHROPIC_KEY));

    // The engine's own `SendTurn` (`bot_turn_` key, bots runtime path) is not taken by the inbox.
    assert_eq!(d.entry_count(&bot), 1);

    let journal = d.journal(&bot).await;
    assert_eq!(journal.len(), 1, "{journal:?}");
    let want = if cfg!(windows) { "shell" } else { "screenshot" };
    assert_eq!(journal[0].tool, want);

    // Today's spend: both requests, through the daemon's own router and ledger.
    let cost = d
        .get(&format!("/api/bots/{}/cost", bot["id"].as_str().unwrap()))
        .await;
    assert_eq!(cost["requests"], 2, "{cost}");
    assert!(cost["usd"].as_f64().unwrap() > 0.0, "{cost}");
    assert_eq!(cost["limitUsd"], 5.0, "{cost}");
    assert!(cost["inputTokens"].as_u64().unwrap() > 0, "{cost}");
    assert!(!cost.to_string().contains(ANTHROPIC_KEY));

    let requests = vendor.requests();
    assert_eq!(requests.len(), 2, "{requests:?}");
    assert_eq!(requests[0].path, "/v1/messages");
    assert_eq!(
        requests[0].headers.get("x-api-key").map(String::as_str),
        Some(ANTHROPIC_KEY)
    );
    assert_eq!(requests[0].body["model"], "claude-opus-5-6");

    // The hidden adapter is never listed.
    let providers = d.get("/api/providers").await;
    let text = providers.to_string();
    assert!(!text.contains(NATIVE_INSTANCE_ID), "{text}");
    assert!(text.contains("claude-test"), "{text}");
    assert!(d.rt.providers.get(NATIVE_INSTANCE_ID).is_some());
}

/// A native bot whose vendor answers in 30 s, with its turn in the middle of that request.
async fn native_turn_in_flight(dir: &Path) -> (FakeVendor, Daemon, Value, String) {
    let vendor = FakeVendor::start(vec![(
        anthropic_done("late"),
        Some(Duration::from_secs(30)),
    )])
    .await;
    let d = spawn_daemon(dir, &vendor).await;
    let (status, body) = d.put_key("anthropic", ANTHROPIC_KEY).await;
    assert_eq!(status, 204, "{body}");
    let bot = d.create_native_bot(NativeVendor::Anthropic).await;
    let inbox_id = d.push(&bot, "Attends").await;
    wait_until("request at the vendor", || async {
        (!vendor.requests().is_empty()).then_some(())
    })
    .await;
    (vendor, d, bot, inbox_id)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn stop_button_cancels_native_turn() {
    let dir = tempfile::tempdir().unwrap();
    let (vendor, d, bot, inbox_id) = native_turn_in_flight(dir.path()).await;
    let started = Instant::now();
    let (status, body) = d
        .post(
            "/api/dispatch",
            serde_json::to_value(CommandEnvelope {
                idempotency_key: "client_stop_1".into(),
                command: OrchestrationCommand::CancelRun {
                    thread_id: home(&bot).into(),
                    reason: "user_stop".into(),
                },
            })
            .unwrap(),
        )
        .await;
    assert_eq!(status, 200, "{body}");
    wait_state(&d, &inbox_id, InboxState::Interrupted).await;
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "{:?}",
        started.elapsed()
    );
    let page = wait_run_state(&d, &bot, "run cancelled", |s| {
        matches!(s, RunState::Cancelled { .. })
    })
    .await;
    assert_eq!(interrupt_reasons(&page), ["user_stop"]);
    assert_eq!(vendor.requests().len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn stop_all_cancels_native_turn() {
    let dir = tempfile::tempdir().unwrap();
    let (vendor, d, bot, inbox_id) = native_turn_in_flight(dir.path()).await;
    let started = Instant::now();
    let (status, body) = d.post("/api/bots/stop-all", json!({})).await;
    assert_eq!(status, 204, "{body}");
    wait_state(&d, &inbox_id, InboxState::Interrupted).await;
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "{:?}",
        started.elapsed()
    );
    let page = wait_run_state(&d, &bot, "run cancelled", |s| {
        matches!(s, RunState::Cancelled { .. })
    })
    .await;
    // The run host stopped the run itself.
    assert_eq!(interrupt_reasons(&page), ["bot_stopped"]);
    assert_eq!(vendor.requests().len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn missing_key_marks_turn_failed() {
    let dir = tempfile::tempdir().unwrap();
    let vendor = FakeVendor::start(vec![(openai_done("Done."), None)]).await;
    let d = spawn_daemon(dir.path(), &vendor).await;
    let bot = d.create_native_bot(NativeVendor::Openai).await;
    let (vendors, _) = d.vendors().await;
    let openai = vendors
        .as_array()
        .unwrap()
        .iter()
        .find(|v| v["vendor"] == "openai")
        .unwrap()
        .clone();
    assert_eq!(openai["hasKey"], false, "{vendors}");

    let inbox_id = d.push(&bot, "Fais quelque chose").await;
    wait_state(&d, &inbox_id, InboxState::Failed).await;
    assert!(vendor.requests().is_empty());
    // Ruling (T11): the failure says why in the home thread, once; no run opens.
    let report = "Turn not started: missing_api_key. Add the vendor's API key in the bot settings.";
    let page = wait_message(&d, &bot, report).await;
    assert_eq!(assistant_texts(&page), [report]);
    assert!(
        !page
            .items
            .iter()
            .any(|i| matches!(i.kind, TurnItemKind::UserMessage { .. })),
        "no run opens without a key: {:?}",
        page.items
    );

    // The same bot with its key: the vendor gets the turn (the failure was the key).
    let (status, body) = d.put_key("openai", OPENAI_KEY).await;
    assert_eq!(status, 204, "{body}");
    wait_until("bot idle", || async {
        (d.status(&bot).await == "idle").then_some(())
    })
    .await;
    let inbox_id = d.push(&bot, "Encore").await;
    wait_state(&d, &inbox_id, InboxState::Done).await;
    let requests = vendor.requests();
    assert_eq!(requests.len(), 1, "{requests:?}");
    assert_eq!(requests[0].path, "/chat/completions");
    assert_eq!(
        requests[0].headers.get("authorization").cloned(),
        Some(format!("Bearer {OPENAI_KEY}"))
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn model_of_another_vendor_is_reported() {
    let dir = tempfile::tempdir().unwrap();
    let vendor = FakeVendor::start(vec![(anthropic_done("never"), None)]).await;
    let d = spawn_daemon(dir.path(), &vendor).await;
    // Refused when the engine is written, with its code.
    let (status, v) = d
        .post(
            "/api/bots",
            json!({
                "name": "Native", "avatar": "N", "template": "empty",
                "engine": {"kind": "native", "vendor": "anthropic", "model": "gpt-6.2-sol",
                           "secretId": "BOT_ANTHROPIC_API_KEY"},
            }),
        )
        .await;
    assert_eq!(
        (status, v["code"].as_str()),
        (400, Some("model_vendor_mismatch")),
        "{v}"
    );
    // A bot stored before that check (an older daemon's row) is still refused at its turn.
    let bot = d
        .create_native_bot_with(NativeVendor::Anthropic, "claude-opus-5-5", None)
        .await;
    let store = &d.rt.bots().unwrap().store;
    let mut row = store.get_bot(id(&bot)).unwrap().unwrap();
    row.engine = fondation_bots::BotEngine::Native {
        vendor: NativeVendor::Anthropic,
        model: "gpt-6.2-sol".into(),
        secret_id: "BOT_ANTHROPIC_API_KEY".into(),
    };
    store.update_bot(&row).unwrap();
    let inbox_id = d.push(&bot, "Fais quelque chose").await;
    wait_state(&d, &inbox_id, InboxState::Failed).await;
    let report = "Turn not started: model_vendor_mismatch. Pick one of the vendor's models in the bot settings.";
    let page = wait_message(&d, &bot, report).await;
    assert_eq!(assistant_texts(&page), [report]);
    assert!(vendor.requests().is_empty());
}

/// I1: a native turn at an exhausted daily cost cap opens and closes its run without any
/// request, then the supervisor's limit report shows in the home thread.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn cost_cap_reached_reports_the_limit() {
    let dir = tempfile::tempdir().unwrap();
    let vendor = FakeVendor::start(vec![(anthropic_done("never"), None)]).await;
    let d = spawn_daemon(dir.path(), &vendor).await;
    let (status, body) = d.put_key("anthropic", ANTHROPIC_KEY).await;
    assert_eq!(status, 204, "{body}");
    let bot = d
        .create_native_bot_with(
            NativeVendor::Anthropic,
            "claude-opus-5-5",
            Some(json!({ "maxCostUsdPerDay": 0.0 })),
        )
        .await;
    let inbox_id = d.push(&bot, "Prends une capture").await;
    wait_state(&d, &inbox_id, InboxState::Done).await;
    let report = "Limit reached: daily cost ($0.00)";
    let page = wait_message(&d, &bot, report).await;
    assert_eq!(assistant_texts(&page), [report]);
    let page = wait_run_state(&d, &bot, "run completed", |s| {
        matches!(s, RunState::Completed { .. })
    })
    .await;
    let users: Vec<&TurnItemKind> = page
        .items
        .iter()
        .filter(|i| matches!(i.kind, TurnItemKind::UserMessage { .. }))
        .map(|i| &i.kind)
        .collect();
    assert_eq!(users.len(), 1, "{:?}", page.items);
    // The report belongs to the turn's run.
    let run_of = |want: &str| {
        page.items
            .iter()
            .find(|i| match &i.kind {
                TurnItemKind::AssistantMessage { text, .. } => text == want,
                TurnItemKind::UserMessage { .. } => want.is_empty(),
                _ => false,
            })
            .map(|i| i.run_id.clone())
    };
    assert_eq!(run_of(report), run_of(""));
    assert!(vendor.requests().is_empty());
}
