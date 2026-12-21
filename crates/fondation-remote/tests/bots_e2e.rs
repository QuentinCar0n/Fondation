//! Bots end to end (SPEC bots section 11.1), through the real daemon router and turn path.
//!
//! A fake `claude` (Python) reads the `--mcp-config` the daemon gave the bot's home thread, then,
//! like Claude Code would, calls `initialize`, `tools/list` and each call of `calls.json` on the
//! `fondation-computer` server; every result goes to its `log`, then it prints the final
//! `report: done` (or, once, a usage limit that resets in 5 minutes when a `limit` file exists). The Fondation Computer Helper is the fake one of `fondation-bots`
//! (`tests/support/fake_computer_helper.py`), injected with `bots_glue::install_with`: the
//! repository's cargo config turns the default helper off (`FONDATION_COMPUTER_HELPER=none`).
//! No real provider, helper or `~/.fondation/bots` folder is touched.
// Executable fake `claude` and the Computer Helper socket: Unix only.
#![cfg(unix)]

use std::future::Future;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_auth::{AssetStore, HostIdentity};
use fondation_bots::computer::ProcessHelperClient;
use fondation_bots::{
    BOT_REQUEST_PREFIX, InboxEntry, InboxState, JournalDecision, JournalEntry, JournalOutcome,
};
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, CommandReceipt, OrchestrationCommand, TimelinePage,
    TurnItemKind,
};
use fondation_providers::{ClaudeCliAdapter, ProviderRegistry};
use fondation_remote::{FondationRuntime, bots_glue, build_router, schedule_options};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

/// Provider instance of the fake `claude`.
const PROVIDER: &str = "claude-test";
/// Longest wait of any step (a turn, a card, a journal entry).
const STEP: Duration = Duration::from_secs(30);

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys, time, urllib.request
here = os.path.dirname(os.path.abspath(__file__))

def log(tag, value):
    with open(os.path.join(here, "log"), "a") as f:
        f.write(tag + " " + json.dumps(value) + "\n")

prompt = None
if "--input-format" in sys.argv:
    try:
        prompt = json.loads(sys.stdin.readline())["message"]["content"]
    except Exception:
        pass
log("PROMPT", prompt)
log("ARGV", sys.argv[1:])
# Like Claude Code, the session transcript lives in the account folder the daemon names, so a
# later `--resume s1` finds it (the daemon replays the conversation when it is missing).
cfg_dir = os.environ.get("CLAUDE_CONFIG_DIR")
if cfg_dir:
    os.makedirs(os.path.join(cfg_dir, "projects", "fake"), exist_ok=True)
    open(os.path.join(cfg_dir, "projects", "fake", "s1.jsonl"), "a").close()
cfg = next((a[len("--mcp-config="):] for a in sys.argv if a.startswith("--mcp-config=")), None)
srv = json.loads(cfg)["mcpServers"].get("fondation-computer") if cfg else None
if srv:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    def rpc(i, method, params):
        body = json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}).encode()
        headers = dict(srv.get("headers", {}), **{"Content-Type": "application/json"})
        req = urllib.request.Request(srv["url"], data=body, headers=headers, method="POST")
        return json.loads(opener.open(req, timeout=600).read())
    log("INIT", rpc(1, "initialize", {"protocolVersion": "2025-06-18"})["result"]["serverInfo"])
    log("TOOLS", [t["name"] for t in rpc(2, "tools/list", {})["result"]["tools"]])
    path = os.path.join(here, "calls.json")
    calls = json.load(open(path)) if os.path.exists(path) else []
    for n, call in enumerate(calls):
        res = rpc(10 + n, "tools/call", {"name": call["name"], "arguments": call.get("arguments", {})})
        log("CALL", {"name": call["name"], "result": res.get("result"), "error": res.get("error")})
else:
    log("NO_COMPUTER", None)
hang = os.path.join(here, "hang")
if os.path.exists(hang):
    log("HANG", None)
    while os.path.exists(hang):
        time.sleep(0.1)
limit = os.path.join(here, "limit")
if os.path.exists(limit):
    os.remove(limit)
    log("LIMIT", None)
    # The CLI names the reset (`...|<epoch seconds>`): here 5 minutes from now.
    print(json.dumps({"type": "result", "subtype": "error_during_execution", "is_error": True, "result": "Claude AI usage limit reached|%d" % (int(time.time()) + 300), "session_id": "s1"}))
    sys.exit(0)
print(json.dumps({"type": "result", "subtype": "success", "result": "report: done", "session_id": "s1"}))
"#;

fn fake_helper() -> PathBuf {
    PathBuf::from(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../fondation-bots/tests/support/fake_computer_helper.py"
    ))
}

fn write_exec(path: &Path, body: &str) {
    std::fs::write(path, body).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

/// One daemon: the runtime, its base URL and the folder of its fake `claude` (`calls.json`,
/// `log`, `hang`) and fake helper (`helper.json`, `helper.log`).
struct Daemon {
    rt: Arc<FondationRuntime>,
    base: String,
    http: reqwest::Client,
    agent_dir: PathBuf,
    /// The daemon's API token, sent on every request like the apps do (Ruling I11, C-2).
    token: String,
}

/// A daemon over `dir`: state in `dir/data`, bot folders in `dir/bots`, fakes in `dir`.
async fn spawn_daemon(dir: &Path, helper_script: Value) -> Daemon {
    spawn_daemon_at(dir, dir, helper_script, false).await
}

/// A daemon whose fakes live in `agent_dir` and state in `state_dir`. `after_restart` runs the
/// boot recovery `fondationd up` runs before serving.
async fn spawn_daemon_at(
    agent_dir: &Path,
    state_dir: &Path,
    helper_script: Value,
    after_restart: bool,
) -> Daemon {
    std::fs::create_dir_all(agent_dir).unwrap();
    let bin = agent_dir.join("fake-claude");
    write_exec(&bin, FAKE_CLAUDE);
    let script = agent_dir.join("helper.json");
    std::fs::write(&script, helper_script.to_string()).unwrap();
    let helper = ProcessHelperClient::spawn_with_env(
        &fake_helper(),
        vec![
            ("FAKE_HELPER_SCRIPT".into(), script.display().to_string()),
            (
                "FAKE_HELPER_LOG".into(),
                agent_dir.join("helper.log").display().to_string(),
            ),
        ],
    )
    .unwrap();
    let id = HostIdentity::load_or_create(&state_dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&state_dir.join("data")).unwrap());
    let assets = Arc::new(AssetStore::new(state_dir.join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    // Its own account folder: the real `~/.claude` is never read.
    let account = format!("CLAUDE_CONFIG_DIR={}", agent_dir.join("claude").display());
    reg.register(Arc::new(
        ClaudeCliAdapter::new(PROVIDER, Some(bin)).with_config_dir_from_args(&[account]),
    ));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let token = fondation_remote::local_guard::ensure_token(rt.store.data_dir()).unwrap();
    if after_restart {
        fondation_remote::boot_recovery::reconcile_interrupted_runs(&rt);
    }
    // Before `build_router`: its own install then serves this runtime (fake helper, test root).
    let _ = bots_glue::install_with(&rt, Some(Arc::new(helper)), Some(state_dir.join("bots")));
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
        agent_dir: agent_dir.to_path_buf(),
        token,
    }
}

impl Daemon {
    async fn request(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Value>,
    ) -> (u16, Value) {
        let mut req = self
            .http
            .request(method, format!("{}{path}", self.base))
            .bearer_auth(&self.token);
        if let Some(b) = body {
            req = req.json(&b);
        }
        let resp = req.send().await.unwrap();
        let status = resp.status().as_u16();
        let text = resp.text().await.unwrap();
        (
            status,
            serde_json::from_str(&text).unwrap_or(Value::String(text)),
        )
    }

    async fn post(&self, path: &str, body: Value) -> (u16, Value) {
        self.request(reqwest::Method::POST, path, Some(body)).await
    }

    async fn get(&self, path: &str) -> Value {
        let (status, v) = self.request(reqwest::Method::GET, path, None).await;
        assert_eq!(status, 200, "GET {path}: {v}");
        v
    }

    /// `POST /api/dispatch`, as the apps send commands.
    async fn dispatch(&self, key: &str, command: OrchestrationCommand) -> CommandReceipt {
        let env = CommandEnvelope {
            idempotency_key: key.into(),
            command,
        };
        let (status, v) = self
            .post("/api/dispatch", serde_json::to_value(&env).unwrap())
            .await;
        assert_eq!(status, 200, "dispatch {key}: {v}");
        serde_json::from_value(v).unwrap()
    }

    /// `POST /api/bots` from the empty template with the fake provider. Returns the bot JSON.
    async fn create_bot(&self, mode: &str, policy: Option<Value>) -> Value {
        self.create_named_bot("Scout", mode, policy).await
    }

    /// `create_bot` with its own name.
    async fn create_named_bot(&self, name: &str, mode: &str, policy: Option<Value>) -> Value {
        let mut body = json!({
            "name": name,
            "avatar": "S",
            "engine": { "kind": "provider", "providerInstanceId": PROVIDER, "model": "claude-opus-4-6" },
            "mode": mode,
            "template": "empty",
        });
        if let Some(p) = policy {
            body["policy"] = p;
        }
        let (status, bot) = self.post("/api/bots", body).await;
        assert_eq!(status, 201, "{bot}");
        bot
    }

    /// A message typed in the bot's home thread (`SendTurn` with the client's run id).
    async fn send_home(&self, bot: &Value, run_id: &str, text: &str) {
        let receipt = self
            .dispatch(
                &format!("client_{run_id}"),
                OrchestrationCommand::SendTurn {
                    thread_id: home(bot).into(),
                    run_id: run_id.into(),
                    text: text.into(),
                    attachments: vec![],
                    model_id: None,
                    provider_instance_id: None,
                    runtime_mode: None,
                    interaction_mode: None,
                    model_options: None,
                    sender: None,
                },
            )
            .await;
        // Taken by the bot inbox, never committed to the thread as is.
        assert_eq!(receipt.committed_seq, 0);
    }

    async fn page(&self, thread_id: &str) -> TimelinePage {
        serde_json::from_value(
            self.get(&format!("/api/threads/{thread_id}?limit=200"))
                .await,
        )
        .unwrap()
    }

    /// The bot's journal, oldest first.
    async fn journal(&self, bot: &Value) -> Vec<JournalEntry> {
        let v = self
            .get(&format!("/api/bots/{}/journal?limit=200", id(bot)))
            .await;
        let mut out: Vec<JournalEntry> = serde_json::from_value(v).unwrap();
        out.reverse();
        out
    }

    async fn status(&self, bot: &Value) -> String {
        let v = self.get(&format!("/api/bots/{}", id(bot))).await;
        v["bot"]["status"].as_str().unwrap().to_string()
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

    fn set_calls(&self, calls: Value) {
        std::fs::write(self.agent_dir.join("calls.json"), calls.to_string()).unwrap();
    }

    /// The fake agent's log lines as `(tag, value)`.
    fn agent_log(&self) -> Vec<(String, Value)> {
        read_log(&self.agent_dir.join("log"))
    }

    /// `CALL` results of the fake agent, in order.
    fn calls_logged(&self) -> Vec<Value> {
        self.agent_log()
            .into_iter()
            .filter(|(t, _)| t == "CALL")
            .map(|(_, v)| v)
            .collect()
    }

    /// Requests the fake helper got (control ones included), in order.
    fn helper_log(&self) -> Vec<Value> {
        std::fs::read_to_string(self.agent_dir.join("helper.log"))
            .unwrap_or_default()
            .lines()
            .filter_map(|l| serde_json::from_str(l).ok())
            .collect()
    }
}

fn read_log(path: &Path) -> Vec<(String, Value)> {
    std::fs::read_to_string(path)
        .unwrap_or_default()
        .lines()
        .filter_map(|l| {
            let (tag, rest) = l.split_once(' ')?;
            Some((tag.to_string(), serde_json::from_str(rest).ok()?))
        })
        .collect()
}

fn id(bot: &Value) -> &str {
    bot["id"].as_str().unwrap()
}

fn home(bot: &Value) -> &str {
    bot["homeThreadId"].as_str().unwrap()
}

/// Polls `check` every 50 ms until it gives a value; panics after `STEP`.
async fn wait_until<T, F, Fut>(what: &str, mut check: F) -> T
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Option<T>>,
{
    let deadline = Instant::now() + STEP;
    loop {
        if let Some(v) = check().await {
            return v;
        }
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// Text of the first content block of an MCP `tools/call` result.
fn result_text(call: &Value) -> String {
    call["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

/// The bot card of the thread page that has no decision yet.
fn open_card(page: &TimelinePage) -> Option<String> {
    page.items.iter().find_map(|i| match &i.kind {
        TurnItemKind::ApprovalRequest {
            request_id,
            decision: None,
            ..
        } if request_id.starts_with(BOT_REQUEST_PREFIX) => Some(request_id.clone()),
        _ => None,
    })
}

fn card_decision(page: &TimelinePage, request_id: &str) -> Option<ApprovalDecision> {
    page.items.iter().find_map(|i| match &i.kind {
        TurnItemKind::ApprovalRequest {
            request_id: r,
            decision,
            ..
        } if r == request_id => decision.clone(),
        _ => None,
    })
}

fn bot_cards(page: &TimelinePage) -> usize {
    page.items
        .iter()
        .filter(|i| {
            matches!(&i.kind, TurnItemKind::ApprovalRequest { request_id, .. }
                if request_id.starts_with(BOT_REQUEST_PREFIX))
        })
        .count()
}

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

/// Waits for the turn's entry to reach `state`, then for the report in the home thread.
async fn wait_turn_end(d: &Daemon, bot: &Value, inbox_id: &str, state: InboxState) {
    wait_until("inbox entry state", || async {
        (d.inbox(inbox_id).state == state).then_some(())
    })
    .await;
    if state == InboxState::Done {
        wait_until("report in the home thread", || async {
            assistant_texts(&d.page(home(bot)).await)
                .iter()
                .any(|t| t == "report: done")
                .then_some(())
        })
        .await;
    }
}

/// `journal` as `(tool, decision, outcome)`.
fn rows(journal: &[JournalEntry]) -> Vec<(&str, JournalDecision, JournalOutcome)> {
    journal
        .iter()
        .map(|e| (e.tool.as_str(), e.decision, e.outcome))
        .collect()
}

/// Helper script of the card tests: TextEdit in front, element `e1` a TextEdit button.
fn textedit_helper() -> Value {
    json!({
        "frontmostApp": "com.apple.TextEdit",
        "screen": [1440, 900],
        "elements": { "e1": { "app": "com.apple.TextEdit", "role": "AXButton", "frame": [100, 100, 80, 24] } },
    })
}

fn tree_then_press() -> Value {
    json!([
        { "name": "ax_tree", "arguments": { "app": "com.apple.TextEdit" } },
        { "name": "ax_press", "arguments": { "elementId": "e1" } },
    ])
}

/// Supervised bot, `ax_tree` then `ax_press`: the card opens; returns the daemon, the bot and
/// the card's request id.
async fn supervised_turn_up_to_card(dir: &Path, policy: Option<Value>) -> (Daemon, Value, String) {
    let d = spawn_daemon(dir, textedit_helper()).await;
    d.set_calls(tree_then_press());
    let bot = d.create_bot("supervised", policy).await;
    d.send_home(&bot, "run_card", "Press the button in TextEdit")
        .await;
    let request_id = wait_until("approval card", || async {
        open_card(&d.page(home(&bot)).await)
    })
    .await;
    (d, bot, request_id)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn full_turn_with_approved_card() {
    let dir = tempfile::tempdir().unwrap();
    let (d, bot, request_id) = supervised_turn_up_to_card(dir.path(), None).await;
    wait_until("bot waiting for approval", || async {
        (d.status(&bot).await == "waiting_approval").then_some(())
    })
    .await;
    // The read ran without a card; the action waits for it.
    assert_eq!(
        rows(&d.journal(&bot).await),
        [("ax_tree", JournalDecision::Auto, JournalOutcome::Ok)]
    );

    d.dispatch(
        "answer_card",
        OrchestrationCommand::RespondApproval {
            thread_id: home(&bot).into(),
            request_id: request_id.clone(),
            decision: ApprovalDecision::ApproveOnce,
        },
    )
    .await;

    let journal = wait_until("press in the journal", || async {
        let j = d.journal(&bot).await;
        (j.len() == 2).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&journal),
        [
            ("ax_tree", JournalDecision::Auto, JournalOutcome::Ok),
            (
                "ax_press",
                JournalDecision::ApprovedOnce,
                JournalOutcome::Ok
            ),
        ]
    );
    assert_eq!(journal[1].target["app"], "com.apple.TextEdit");
    let inbox_id = journal[0].inbox_id.clone();
    assert_eq!(journal[1].inbox_id, inbox_id);
    wait_turn_end(&d, &bot, &inbox_id, InboxState::Done).await;

    let entry = d.inbox(&inbox_id);
    assert_eq!(entry.source_ref.as_deref(), Some("run_card"));
    let page = d.page(home(&bot)).await;
    assert_eq!(
        card_decision(&page, &request_id),
        Some(ApprovalDecision::ApproveOnce)
    );
    // The agent saw both results, the press without error.
    let calls = d.calls_logged();
    assert_eq!(calls.len(), 2, "{calls:?}");
    assert_eq!(calls[0]["result"]["isError"], false, "{}", calls[0]);
    assert_eq!(calls[1]["result"]["isError"], false, "{}", calls[1]);
    // The helper performed the press once, after inspecting it.
    let pressed = d
        .helper_log()
        .iter()
        .filter(|r| r["tool"] == "ax_press")
        .count();
    assert_eq!(pressed, 1);
    wait_until("bot idle", || async {
        (d.status(&bot).await == "idle").then_some(())
    })
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn refused_card_is_returned_to_model() {
    let dir = tempfile::tempdir().unwrap();
    let (d, bot, request_id) = supervised_turn_up_to_card(dir.path(), None).await;
    d.dispatch(
        "deny_card",
        OrchestrationCommand::RespondApproval {
            thread_id: home(&bot).into(),
            request_id: request_id.clone(),
            decision: ApprovalDecision::Deny { feedback: None },
        },
    )
    .await;

    let calls = wait_until("denied result in the agent log", || async {
        let c = d.calls_logged();
        (c.len() == 2).then_some(c)
    })
    .await;
    assert_eq!(calls[1]["name"], "ax_press");
    assert_eq!(calls[1]["result"]["isError"], true, "{}", calls[1]);
    assert!(result_text(&calls[1]).contains("denied"), "{}", calls[1]);

    let journal = d.journal(&bot).await;
    assert_eq!(
        rows(&journal),
        [
            ("ax_tree", JournalDecision::Auto, JournalOutcome::Ok),
            ("ax_press", JournalDecision::Denied, JournalOutcome::Error),
        ]
    );
    wait_turn_end(&d, &bot, &journal[0].inbox_id, InboxState::Done).await;
    // Refused by the daemon: the helper never got the press.
    assert!(!d.helper_log().iter().any(|r| r["tool"] == "ax_press"));
    assert!(matches!(
        card_decision(&d.page(home(&bot)).await, &request_id),
        Some(ApprovalDecision::Deny { .. })
    ));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn card_timeout_refuses_action() {
    let dir = tempfile::tempdir().unwrap();
    let policy = json!({ "approvalTimeoutSecs": 1 });
    let (d, bot, request_id) = supervised_turn_up_to_card(dir.path(), Some(policy)).await;

    // Nobody answers.
    let journal = wait_until("timeout in the journal", || async {
        let j = d.journal(&bot).await;
        (j.len() == 2).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&journal),
        [
            ("ax_tree", JournalDecision::Auto, JournalOutcome::Ok),
            ("ax_press", JournalDecision::Timeout, JournalOutcome::Error),
        ]
    );
    wait_turn_end(&d, &bot, &journal[0].inbox_id, InboxState::Done).await;

    // The card is closed as timed out, and the model was told.
    assert_eq!(
        card_decision(&d.page(home(&bot)).await, &request_id),
        Some(ApprovalDecision::Deny {
            feedback: Some("timeout".into())
        })
    );
    let calls = d.calls_logged();
    assert_eq!(calls[1]["result"]["isError"], true, "{}", calls[1]);
    assert!(
        result_text(&calls[1]).contains("No answer within 1 minute"),
        "{}",
        calls[1]
    );
    assert!(!d.helper_log().iter().any(|r| r["tool"] == "ax_press"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn auto_bot_runs_allowed_app_without_card() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), textedit_helper()).await;
    d.set_calls(json!([{ "name": "click", "arguments": { "x": 40, "y": 60 } }]));
    let bot = d
        .create_bot(
            "auto",
            Some(json!({ "allowedApps": ["com.apple.TextEdit"] })),
        )
        .await;
    d.send_home(&bot, "run_auto", "Click in TextEdit").await;

    let journal = wait_until("click in the journal", || async {
        let j = d.journal(&bot).await;
        (!j.is_empty()).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&journal),
        [("click", JournalDecision::Auto, JournalOutcome::Ok)]
    );
    assert_eq!(journal[0].target["app"], "com.apple.TextEdit");
    wait_turn_end(&d, &bot, &journal[0].inbox_id, InboxState::Done).await;
    assert_eq!(bot_cards(&d.page(home(&bot)).await), 0);
    let calls = d.calls_logged();
    assert_eq!(calls[0]["result"]["isError"], false, "{}", calls[0]);
    assert!(d.helper_log().iter().any(|r| r["tool"] == "click"));
}

/// Verdict P1: in Auto, with the frontmost app allowed, a click in the menu bar and a press
/// on a menu item still get a card (the Apple menu can restart or log out).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn menu_bar_click_and_menu_item_press_card_in_auto() {
    let dir = tempfile::tempdir().unwrap();
    let mut helper = textedit_helper();
    helper["menuBar"] = json!(true);
    helper["elements"]["m1"] = json!({ "app": "com.apple.TextEdit", "role": "AXMenuItem" });
    let d = spawn_daemon(dir.path(), helper).await;
    d.set_calls(json!([
        { "name": "click", "arguments": { "x": 10, "y": 5 } },
        { "name": "ax_press", "arguments": { "elementId": "m1" } },
    ]));
    let bot = d
        .create_bot(
            "auto",
            Some(json!({ "allowedApps": ["com.apple.TextEdit"] })),
        )
        .await;
    d.send_home(&bot, "run_menu", "Use the menu bar").await;
    for (n, what) in [(1, "menu bar click card"), (2, "menu item card")] {
        let request_id = wait_until(what, || async { open_card(&d.page(home(&bot)).await) }).await;
        d.dispatch(
            &format!("deny_menu_{n}"),
            OrchestrationCommand::RespondApproval {
                thread_id: home(&bot).into(),
                request_id,
                decision: ApprovalDecision::Deny { feedback: None },
            },
        )
        .await;
        wait_until("card answered", || async {
            (d.journal(&bot).await.len() == n).then_some(())
        })
        .await;
    }
    let journal = d.journal(&bot).await;
    assert_eq!(
        rows(&journal),
        [
            ("click", JournalDecision::Denied, JournalOutcome::Error),
            ("ax_press", JournalDecision::Denied, JournalOutcome::Error),
        ]
    );
    wait_turn_end(&d, &bot, &journal[0].inbox_id, InboxState::Done).await;
    let log = d.helper_log();
    assert!(
        !log.iter()
            .any(|r| r["tool"] == "click" || r["tool"] == "ax_press")
    );
}

/// C2: the helper finds another app active before a step (the user, or the action itself,
/// switched apps): the call answers `target_changed`, journaled `blocked`. A key sequence
/// is carded even in an allowed app.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn app_switch_during_an_action_answers_target_changed() {
    let dir = tempfile::tempdir().unwrap();
    let mut helper = textedit_helper();
    helper["activeDuring"] = json!({ "type": "com.apple.Terminal" });
    let d = spawn_daemon(dir.path(), helper).await;
    d.set_calls(json!([
        { "name": "type", "arguments": { "text": "rm -rf ~" } },
        { "name": "key", "arguments": { "keys": "cmd+space t e r m return" } },
    ]));
    let bot = d
        .create_bot(
            "auto",
            Some(json!({ "allowedApps": ["com.apple.TextEdit"] })),
        )
        .await;
    d.send_home(&bot, "run_switch", "Type in TextEdit").await;
    let request_id = wait_until("key sequence card", || async {
        open_card(&d.page(home(&bot)).await)
    })
    .await;
    d.dispatch(
        "deny_sequence",
        OrchestrationCommand::RespondApproval {
            thread_id: home(&bot).into(),
            request_id,
            decision: ApprovalDecision::Deny { feedback: None },
        },
    )
    .await;
    let journal = wait_until("both calls journaled", || async {
        let j = d.journal(&bot).await;
        (j.len() == 2).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&journal),
        [
            ("type", JournalDecision::Blocked, JournalOutcome::Error),
            ("key", JournalDecision::Denied, JournalOutcome::Error),
        ]
    );
    wait_turn_end(&d, &bot, &journal[0].inbox_id, InboxState::Done).await;
    let calls = d.calls_logged();
    assert!(
        result_text(&calls[0]).starts_with("target_changed:"),
        "{}",
        calls[0]
    );
    // The daemon told the helper which app it judged.
    let typed = d
        .helper_log()
        .into_iter()
        .find(|r| r["tool"] == "type")
        .expect("type reached the helper");
    assert_eq!(typed["args"]["expectApp"], "com.apple.TextEdit");
    assert_eq!(typed["args"]["expectPid"], 4242);
    assert!(!d.helper_log().iter().any(|r| r["tool"] == "key"));
}

/// The user answers the card with the Mac's own mouse: the helper sees that input during the
/// card wait. The answer clears the helper's takeover mark (`ack_user_events`), so the
/// approved action runs and the bot does not pause.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn card_answered_on_the_mac_is_not_a_takeover() {
    let dir = tempfile::tempdir().unwrap();
    let witness = dir.path().join("user_event");
    let mut helper = textedit_helper();
    helper["userEventFile"] = json!(witness.display().to_string());
    let d = spawn_daemon(dir.path(), helper).await;
    d.set_calls(tree_then_press());
    let bot = d.create_bot("supervised", None).await;
    d.send_home(&bot, "run_mac_card", "Press the button in TextEdit")
        .await;
    let request_id = wait_until("approval card", || async {
        open_card(&d.page(home(&bot)).await)
    })
    .await;
    // The user's input comes once the card shows, as with a real answer on the Mac.
    std::fs::write(&witness, "").unwrap();
    // The helper took the input (it removes the witness first): the answer comes after it.
    wait_until("input seen by the helper", || async {
        (!witness.exists()).then_some(())
    })
    .await;
    // The daemon polled the helper's status after the user's input: it saw the takeover.
    let before = d.helper_log().len();
    wait_until("status seen after the input", || async {
        d.helper_log()
            .get(before..)?
            .iter()
            .any(|r| r["tool"] == "status")
            .then_some(())
    })
    .await;
    wait_until("waiting for approval", || async {
        (d.status(&bot).await == "waiting_approval").then_some(())
    })
    .await;

    d.dispatch(
        "answer_mac_card",
        OrchestrationCommand::RespondApproval {
            thread_id: home(&bot).into(),
            request_id,
            decision: ApprovalDecision::ApproveOnce,
        },
    )
    .await;
    let journal = wait_until("press in the journal", || async {
        let j = d.journal(&bot).await;
        (j.len() == 2).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&journal),
        [
            ("ax_tree", JournalDecision::Auto, JournalOutcome::Ok),
            (
                "ax_press",
                JournalDecision::ApprovedOnce,
                JournalOutcome::Ok
            ),
        ]
    );
    wait_turn_end(&d, &bot, &journal[0].inbox_id, InboxState::Done).await;
    wait_until("bot idle", || async {
        (d.status(&bot).await == "idle").then_some(())
    })
    .await;
    // The ack reached the helper before the press, and the bot never paused.
    let log = d.helper_log();
    let ack = log.iter().position(|r| r["tool"] == "ack_user_events");
    let press = log.iter().position(|r| r["tool"] == "ax_press");
    assert!(
        matches!((ack, press), (Some(a), Some(p)) if a < p),
        "{log:?}"
    );
    assert!(
        !log.iter()
            .any(|r| r["tool"] == "set_banner" && r["args"]["state"] == "paused"),
        "{log:?}"
    );
    // Banners carry the bot id next to its name.
    let banner = log
        .iter()
        .find(|r| r["tool"] == "set_banner")
        .expect("banner sent");
    assert_eq!(banner["args"]["botId"], bot["id"], "{banner}");
}

// ---- Global stop, locked screen, takeover, restart, schedule, home threads only ----

fn wall_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64
}

/// Inbox id of the turn the bot is running now (`GET /api/bots/{id}`, `active`).
async fn active_inbox(d: &Daemon, bot: &Value) -> String {
    wait_until("running turn", || async {
        let v = d.get(&format!("/api/bots/{}", id(bot))).await;
        v["active"]["inboxId"].as_str().map(str::to_string)
    })
    .await
}

/// Every inbox entry of the bot, oldest first.
fn all_entries(d: &Daemon, bot: &Value) -> Vec<InboxEntry> {
    let ids: Vec<String> = fondation_bots::BotTables::with_bot_tables(&*d.rt.store, |tx| {
        let mut st =
            tx.prepare("SELECT id FROM bot_inbox WHERE bot_id = ?1 ORDER BY created_at, id")?;
        st.query_map([id(bot)], |r| r.get(0))?
            .collect::<Result<Vec<String>, _>>()
    })
    .unwrap();
    ids.iter().map(|i| d.inbox(i)).collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn global_stop_during_action() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(
        dir.path(),
        json!({ "frontmostApp": "com.apple.TextEdit", "delayMs": { "type": 2000 } }),
    )
    .await;
    d.set_calls(json!([
        { "name": "type", "arguments": { "text": "abc" } },
        { "name": "click", "arguments": { "x": 10, "y": 10 } },
    ]));
    let bot = d.create_bot("full_access", None).await;
    d.send_home(&bot, "run_stop", "Type abc").await;
    let inbox_id = active_inbox(&d, &bot).await;
    // The helper got the typing request and is in the middle of it (2 s).
    wait_until("typing in progress", || async {
        d.helper_log()
            .iter()
            .any(|r| r["tool"] == "type")
            .then_some(())
    })
    .await;

    let stop_ms = wall_ms();
    let (status, body) = d.post("/api/bots/stop-all", json!({})).await;
    assert_eq!(status, 204, "{body}");
    assert_eq!(
        d.rt.store.get_kv("bots.stopped").unwrap(),
        Some(json!(true))
    );
    wait_turn_end(&d, &bot, &inbox_id, InboxState::Interrupted).await;
    wait_until("bot stopped", || async {
        (d.status(&bot).await == "stopped").then_some(())
    })
    .await;
    let listed = d.get("/api/bots").await;
    assert_eq!(listed[0]["status"], "stopped", "{listed}");
    let state = d.get("/api/bots/state").await;
    assert_eq!(state["stopped"], true, "{state}");
    // The switch is the supervisor's: no client flips it through the KV API.
    for method in [reqwest::Method::PUT, reqwest::Method::DELETE] {
        let body = (method == reqwest::Method::PUT).then_some(json!(false));
        let (status, msg) = d
            .request(method.clone(), "/api/kv/bots.stopped", body)
            .await;
        assert_eq!(status, 403, "{method} {msg}");
        assert!(msg.to_string().contains("/api/bots"), "{msg}");
    }
    assert_eq!(
        d.rt.store.get_kv("bots.stopped").unwrap(),
        Some(json!(true))
    );
    // Bots settings the apps edit stay writable through the KV API.
    let (status, msg) = d
        .request(
            reqwest::Method::PUT,
            "/api/kv/bots.journal_retention_days",
            Some(json!(7)),
        )
        .await;
    assert_eq!(status, 200, "{msg}");

    // Past the helper's typing delay: nothing the bot did after the stop counts as done. The
    // stop cut the typing call, which left exactly one row, `stopped`, and its late reply was
    // not journaled `ok`.
    tokio::time::sleep(Duration::from_millis(3000)).await;
    let journal = d.journal(&bot).await;
    assert_eq!(
        rows(&journal),
        [("type", JournalDecision::Auto, JournalOutcome::Stopped)],
        "{journal:?}"
    );
    assert!(journal[0].created_at >= stop_ms, "{journal:?}");
    let late_ok: Vec<_> = journal
        .iter()
        .filter(|e| e.outcome == JournalOutcome::Ok && e.created_at > stop_ms)
        .collect();
    assert!(late_ok.is_empty(), "ok after the stop: {late_ok:?}");
    assert!(!d.helper_log().iter().any(|r| r["tool"] == "click"));
    assert_eq!(d.inbox(&inbox_id).state, InboxState::Interrupted);
    assert_eq!(d.status(&bot).await, "stopped");

    let (status, body) = d.post("/api/bots/resume-all", json!({})).await;
    assert_eq!(status, 204, "{body}");
    assert_eq!(d.status(&bot).await, "idle");
    assert_eq!(d.get("/api/bots/state").await["stopped"], false);
    // The helper answers again (the call cut by the stop left no stale reply behind).
    let helper = d.get("/api/bots/helper").await;
    assert_eq!(helper["running"], true, "{helper}");
    assert_eq!(
        d.rt.store.get_kv("bots.stopped").unwrap(),
        Some(json!(false))
    );
}

/// The never-capture list is read fresh at every turn start: a change between two turns
/// reaches the helper before the second turn's first tool call.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn never_capture_change_reaches_the_helper_before_the_next_turn() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), json!({ "frontmostApp": "com.apple.TextEdit" })).await;
    d.set_calls(json!([{ "name": "screenshot", "arguments": {} }]));
    let bot = d.create_bot("full_access", None).await;
    let shots = |log: &[Value]| log.iter().filter(|r| r["tool"] == "screenshot").count();
    d.send_home(&bot, "run_nc_1", "Look").await;
    wait_until("first turn done", || async {
        (shots(&d.helper_log()) == 1 && d.status(&bot).await == "idle").then_some(())
    })
    .await;

    let secret = "com.example.secret";
    let (status, body) = d
        .request(
            reqwest::Method::PUT,
            "/api/kv/bots.never_capture",
            Some(json!([secret])),
        )
        .await;
    assert_eq!(status, 200, "{body}");
    d.send_home(&bot, "run_nc_2", "Look again").await;
    let log = wait_until("second screenshot", || async {
        let log = d.helper_log();
        (shots(&log) == 2).then_some(log)
    })
    .await;
    let first = log.iter().position(|r| r["tool"] == "screenshot").unwrap();
    let second = log.iter().rposition(|r| r["tool"] == "screenshot").unwrap();
    let fresh = log[first..second]
        .iter()
        .any(|r| r["tool"] == "never_capture" && r["args"]["bundleIds"] == json!([secret]));
    assert!(fresh, "new list sent between the two turns: {log:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn screen_locked_tools_report_locked() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(
        dir.path(),
        json!({ "locked": true, "frontmostApp": "com.apple.TextEdit" }),
    )
    .await;
    d.set_calls(json!([
        { "name": "screenshot", "arguments": {} },
        { "name": "click", "arguments": { "x": 10, "y": 10 } },
    ]));
    let bot = d.create_bot("full_access", None).await;
    d.send_home(&bot, "run_locked", "Take a look").await;

    let calls = wait_until("both calls answered", || async {
        let c = d.calls_logged();
        (c.len() == 2).then_some(c)
    })
    .await;
    for c in &calls {
        assert_eq!(c["result"]["isError"], true, "{c}");
        assert!(result_text(c).contains("screen_locked"), "{c}");
    }
    let journal = d.journal(&bot).await;
    assert_eq!(
        rows(&journal),
        [
            (
                "screenshot",
                JournalDecision::Blocked,
                JournalOutcome::ScreenLocked
            ),
            (
                "click",
                JournalDecision::Blocked,
                JournalOutcome::ScreenLocked
            ),
        ]
    );
    wait_turn_end(&d, &bot, &journal[0].inbox_id, InboxState::Done).await;
    // Refused by the daemon from the helper status: no GUI request reached the helper.
    assert!(
        !d.helper_log()
            .iter()
            .any(|r| r["tool"] == "screenshot" || r["tool"] == "click")
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn user_took_control_pauses_bot() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(
        dir.path(),
        json!({ "takeoverAfter": 1, "frontmostApp": "com.apple.TextEdit" }),
    )
    .await;
    let click = json!({ "name": "click", "arguments": { "x": 10, "y": 10 } });
    d.set_calls(json!([click, click, click]));
    let bot = d.create_bot("full_access", None).await;
    d.send_home(&bot, "run_takeover", "Click three times").await;

    let calls = wait_until("three calls answered", || async {
        let c = d.calls_logged();
        (c.len() == 3).then_some(c)
    })
    .await;
    assert_eq!(calls[0]["result"]["isError"], false, "{}", calls[0]);
    for c in &calls[1..] {
        assert_eq!(c["result"]["isError"], true, "{c}");
        assert!(result_text(c).contains("user_took_control"), "{c}");
    }
    let journal = d.journal(&bot).await;
    assert_eq!(
        rows(&journal),
        [
            ("click", JournalDecision::Auto, JournalOutcome::Ok),
            // The helper saw the user's input during the second action.
            (
                "click",
                JournalDecision::Auto,
                JournalOutcome::UserTookControl
            ),
            // Paused: the daemon refuses the third one itself.
            (
                "click",
                JournalDecision::Blocked,
                JournalOutcome::UserTookControl
            ),
        ]
    );
    let helper_clicks = d
        .helper_log()
        .iter()
        .filter(|r| r["tool"] == "click")
        .count();
    assert_eq!(helper_clicks, 2);
    wait_turn_end(&d, &bot, &journal[0].inbox_id, InboxState::Done).await;
    // The pause outlives the turn: the bot waits for "Resume" (or 2 minutes without input).
    let v = d.get(&format!("/api/bots/{}", id(&bot))).await;
    assert_eq!(v["bot"]["status"], "paused", "{v}");
    assert_eq!(v["bot"]["statusReason"], "You took control", "{v}");
}

/// Root folder of `restart_phase_a_daemon` (state, agent folders, `phase_a.json`).
const PHASE_A_ROOT: &str = "FONDATION_BOTS_E2E_PHASE_A_ROOT";

/// Daemon A's process: killed (SIGKILL) and reaped on drop, so a failing test never leaves it
/// running. The hang file goes too, which lets daemon A's orphaned agent end.
struct KillOnDrop {
    child: std::process::Child,
    hang: PathBuf,
}

impl KillOnDrop {
    fn kill(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_file(&self.hang);
    }
}

impl Drop for KillOnDrop {
    fn drop(&mut self) {
        self.kill();
    }
}

/// Daemon A of `daemon_restart_mid_turn_relaunches_entry`: run in a process of its own (this
/// test binary again, `PHASE_A_ROOT` set), which that test kills mid-turn. Without the variable
/// it does nothing.
#[test]
#[ignore = "daemon A of daemon_restart_mid_turn_relaunches_entry, run by that test"]
fn restart_phase_a_daemon() {
    let Some(root) = std::env::var_os(PHASE_A_ROOT).map(PathBuf::from) else {
        return;
    };
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let agent = root.join("agent_a");
        let d = spawn_daemon_at(&agent, &root.join("state"), json!({}), false).await;
        // The agent stays in its turn until the file goes away.
        std::fs::write(agent.join("hang"), "").unwrap();
        let bot = d.create_bot("full_access", None).await;
        d.send_home(&bot, "run_restart", "Long job").await;
        let inbox_id = active_inbox(&d, &bot).await;
        wait_until("agent A in its turn", || async {
            d.agent_log().iter().any(|(t, _)| t == "HANG").then_some(())
        })
        .await;
        assert_eq!(d.inbox(&inbox_id).state, InboxState::Running);
        let ready = json!({ "bot": bot, "inboxId": inbox_id });
        std::fs::write(root.join("phase_a.json"), ready.to_string()).unwrap();
        // Until the test kills this process.
        std::future::pending::<()>().await;
    });
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn daemon_restart_mid_turn_relaunches_entry() {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join("state");
    // Daemon A: its own process, killed (SIGKILL) while the bot turn runs.
    let phase_a_log = std::fs::File::create(root.path().join("phase_a.log")).unwrap();
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "restart_phase_a_daemon",
            "--exact",
            "--ignored",
            "--nocapture",
            "--test-threads=1",
        ])
        .env(PHASE_A_ROOT, root.path())
        .stdout(std::process::Stdio::null())
        .stderr(phase_a_log)
        .spawn()
        .unwrap();
    let mut daemon_a = KillOnDrop {
        child,
        hang: root.path().join("agent_a").join("hang"),
    };
    let ready = wait_until("daemon A mid-turn", || {
        let exited = daemon_a.child.try_wait().ok().flatten();
        let root = root.path().to_path_buf();
        async move {
            if let Some(status) = exited {
                let log = std::fs::read_to_string(root.join("phase_a.log")).unwrap_or_default();
                panic!("daemon A exited early ({status}): {log}");
            }
            std::fs::read_to_string(root.join("phase_a.json"))
                .ok()
                .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        }
    })
    .await;
    // Daemon A dies mid-turn; its orphaned agent may go now.
    daemon_a.kill();
    let bot = ready["bot"].clone();
    let old_id = ready["inboxId"].as_str().unwrap().to_string();

    // Daemon B on the same state folder, after the boot recovery of `fondationd up`.
    let d = spawn_daemon_at(&root.path().join("agent_b"), &state, json!({}), true).await;
    assert_eq!(d.inbox(&old_id).state, InboxState::Interrupted);
    let new = wait_until("relaunched entry", || async {
        all_entries(&d, &bot).into_iter().find(|e| e.id != old_id)
    })
    .await;
    assert!(
        new.body.starts_with(fondation_bots::RESTART_NOTE),
        "{}",
        new.body
    );
    assert!(new.body.ends_with("Long job"), "{}", new.body);
    assert_eq!(new.relaunch_of.as_deref(), Some(old_id.as_str()));
    wait_turn_end(&d, &bot, &new.id, InboxState::Done).await;
    // Daemon B's agent ran the relaunched turn, restart note first.
    let prompt = d
        .agent_log()
        .into_iter()
        .find(|(t, _)| t == "PROMPT")
        .map(|(_, v)| v.to_string())
        .expect("agent B ran");
    assert!(prompt.contains(fondation_bots::RESTART_NOTE), "{prompt}");
    assert_eq!(all_entries(&d, &bot).len(), 2);
    assert_eq!(d.inbox(&old_id).state, InboxState::Interrupted);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn scheduled_task_targets_bot() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), json!({ "frontmostApp": "com.apple.TextEdit" })).await;
    d.set_calls(json!([{ "name": "ax_tree", "arguments": {} }]));
    let bot = d.create_bot("auto", None).await;
    let threads_before = d.rt.store.load_orchestrator_state().unwrap().threads.len();

    let task = fondation_protocol::ScheduledTask {
        id: "sched_ops".into(),
        project_id: "prj_none".into(),
        title: "Nightly".into(),
        prompt: "Run the nightly check".into(),
        provider_instance_id: PROVIDER.into(),
        runtime_mode: fondation_protocol::RuntimeMode::Auto,
        // Daily; no scheduler runs in this test, the run below is the manual "Run now".
        interval_secs: 86_400,
        cron_expr: None,
        enabled: true,
        webhook_token: String::new(),
        last_run_at_ms: None,
        last_thread_id: None,
        run_count: 0,
    };
    let (status, body) = d
        .post("/api/schedules", serde_json::to_value(&task).unwrap())
        .await;
    assert_eq!(status, 200, "{body}");
    // The task editor saves the destination with the task options.
    let options = schedule_options::ScheduleOptions {
        destination: Some(schedule_options::ScheduleDestination::Bot {
            bot_id: id(&bot).into(),
        }),
        ..Default::default()
    };
    let (status, body) = d
        .request(
            reqwest::Method::PUT,
            &format!("/api/kv/{}", schedule_options::options_key("sched_ops")),
            Some(serde_json::to_value(&options).unwrap()),
        )
        .await;
    assert_eq!(status, 200, "{body}");
    let listed = d.get(&format!("/api/bots/{}/schedules", id(&bot))).await;
    assert_eq!(listed[0]["id"], "sched_ops", "{listed}");

    let (status, run) = d.post("/api/schedules/sched_ops/run", json!({})).await;
    assert_eq!(status, 200, "{run}");
    assert_eq!(run["thread_id"], home(&bot), "{run}");

    let entry = wait_until("schedule entry", || async {
        all_entries(&d, &bot).into_iter().next()
    })
    .await;
    assert_eq!(entry.source, fondation_bots::InboxSource::Schedule);
    assert_eq!(entry.source_ref.as_deref(), Some("sched_ops"));
    assert_eq!(entry.body, "Run the nightly check");
    wait_turn_end(&d, &bot, &entry.id, InboxState::Done).await;
    let journal = d.journal(&bot).await;
    assert_eq!(
        rows(&journal),
        [("ax_tree", JournalDecision::Auto, JournalOutcome::Ok)]
    );
    assert_eq!(journal[0].inbox_id, entry.id);
    // The run went to the home thread: no thread was created for it.
    let threads_after = d.rt.store.load_orchestrator_state().unwrap().threads.len();
    assert_eq!(threads_after, threads_before);
    assert_eq!(all_entries(&d, &bot).len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn computer_server_refuses_ordinary_thread() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), json!({})).await;
    let bot = d.create_bot("supervised", None).await;
    d.dispatch(
        "plain_project",
        OrchestrationCommand::CreateProject {
            project_id: "prj_plain".into(),
            name: "Plain".into(),
            root_path: dir.path().display().to_string(),
        },
    )
    .await;
    d.dispatch(
        "plain_thread",
        OrchestrationCommand::CreateThread {
            thread_id: "thr_plain".into(),
            project_id: "prj_plain".into(),
            title: "Plain".into(),
            provider_instance_id: PROVIDER.into(),
            model_id: Some("claude-opus-4-6".into()),
            runtime_mode: fondation_protocol::RuntimeMode::FullAccess,
            interaction_mode: fondation_protocol::InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    )
    .await;
    // An ordinary thread's sessions never get the server or a token for it.
    assert!(
        bots_glue::session_for(&d.rt, "thr_plain")
            .servers
            .is_empty()
    );
    // The home thread's bearer, as its sessions get it.
    let session = bots_glue::session_for(&d.rt, home(&bot));
    let home_bearer = session.servers[0]
        .headers
        .iter()
        .find(|(k, _)| k == "Authorization")
        .map(|(_, v)| v.clone())
        .unwrap();
    let mcp = |thread: &str, bearer: &str| {
        d.http
            .post(format!("{}/mcp/computer/{thread}", d.base))
            .header("Content-Type", "application/json")
            .header("Authorization", bearer.to_string())
            .body(r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            .send()
    };
    // The home thread's valid token opens its own route only.
    assert_eq!(mcp(home(&bot), &home_bearer).await.unwrap().status(), 200);
    assert_eq!(
        mcp("thr_plain", &home_bearer).await.unwrap().status(),
        401,
        "a home thread token must not open an ordinary thread's route"
    );
    // Even a token issued for the ordinary thread itself (never handed out) is refused there.
    let minted = d.rt.bots().unwrap().mcp_tokens.token_for("thr_plain");
    assert_eq!(
        mcp("thr_plain", &format!("Bearer {minted}"))
            .await
            .unwrap()
            .status(),
        403
    );
}

// ---- Screen lease, webhook turns ----

/// Removes the fake agent's hang file when dropped: a failing test never leaves agents waiting.
struct HangFile(PathBuf);

impl HangFile {
    fn new(d: &Daemon) -> Self {
        let p = d.agent_dir.join("hang");
        std::fs::write(&p, "").unwrap();
        Self(p)
    }
}

impl Drop for HangFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// `screenHolder` of `GET /api/bots` (the same on every bot).
async fn screen_holder(d: &Daemon) -> Value {
    d.get("/api/bots").await[0]["screenHolder"].clone()
}

/// Two Auto bots: A takes the screen and stays mid-turn; B's `screenshot` gets `screen_busy`
/// (nothing reaches the helper); once A's turn ends, B's next `screenshot` runs.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn second_bot_waits_for_the_screen() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), textedit_helper()).await;
    d.set_calls(json!([{ "name": "screenshot", "arguments": {} }]));
    let a = d.create_named_bot("Ada", "auto", None).await;
    let b = d.create_named_bot("Bea", "auto", None).await;
    let hang = HangFile::new(&d);

    d.send_home(&a, "run_a", "Look at the screen").await;
    let ja = wait_until("A's screenshot", || async {
        let j = d.journal(&a).await;
        (!j.is_empty()).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&ja),
        [("screenshot", JournalDecision::Auto, JournalOutcome::Ok)]
    );
    assert_eq!(screen_holder(&d).await, a["id"]);
    // A's agent now waits on the hang file, its turn still running.
    wait_until("A's agent hanging", || async {
        d.agent_log().iter().any(|(t, _)| t == "HANG").then_some(())
    })
    .await;
    let shots_before = d
        .helper_log()
        .iter()
        .filter(|r| r["tool"] == "screenshot")
        .count();

    d.send_home(&b, "run_b", "Look at the screen").await;
    let jb = wait_until("B's refused screenshot", || async {
        let j = d.journal(&b).await;
        (!j.is_empty()).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&jb),
        [(
            "screenshot",
            JournalDecision::Blocked,
            JournalOutcome::ScreenBusy
        )]
    );
    let busy = wait_until("B's result in the agent log", || async {
        let c = d.calls_logged();
        (c.len() == 2).then(|| c[1].clone())
    })
    .await;
    assert_eq!(busy["result"]["isError"], true, "{busy}");
    assert_eq!(
        result_text(&busy),
        "screen_busy: Ada is using the screen. Continue with work that does not need the \
         screen, or end your turn and try later."
    );
    let shots = d
        .helper_log()
        .iter()
        .filter(|r| r["tool"] == "screenshot")
        .count();
    assert_eq!(
        shots, shots_before,
        "B's screenshot never reached the helper"
    );
    assert_eq!(screen_holder(&d).await, a["id"]);

    // A's turn ends: the lease is free.
    drop(hang);
    wait_turn_end(&d, &a, &ja[0].inbox_id, InboxState::Done).await;
    wait_until("B's first turn done", || async {
        (d.inbox(&jb[0].inbox_id).state == InboxState::Done).then_some(())
    })
    .await;
    wait_until("lease free", || async {
        screen_holder(&d).await.is_null().then_some(())
    })
    .await;

    d.send_home(&b, "run_b2", "Look again").await;
    let jb = wait_until("B's second screenshot", || async {
        let j = d.journal(&b).await;
        (j.len() == 2).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&jb)[1],
        ("screenshot", JournalDecision::Auto, JournalOutcome::Ok)
    );
    wait_turn_end(&d, &b, &jb[1].inbox_id, InboxState::Done).await;
    let c = d.calls_logged();
    assert_eq!(c[2]["result"]["isError"], false, "{}", c[2]);
    wait_until("lease free at the end", || async {
        screen_holder(&d).await.is_null().then_some(())
    })
    .await;
}

/// An Auto bot clicks an allowed app without a card on "Run now"; the same click in the turn
/// of a webhook delivery to the same task waits for a card (webhook turns run Supervised).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn webhook_turn_cards_an_auto_bot_action() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), textedit_helper()).await;
    d.set_calls(json!([{ "name": "click", "arguments": { "x": 40, "y": 60 } }]));
    let bot = d
        .create_bot(
            "auto",
            Some(json!({ "allowedApps": ["com.apple.TextEdit"] })),
        )
        .await;
    webhook_task(&d, &bot, "sched_hook", "whk_e2e_bot").await;

    // "Run now": a local run, the click runs without a card.
    let (status, run) = d.post("/api/schedules/sched_hook/run", json!({})).await;
    assert_eq!(status, 200, "{run}");
    let journal = wait_until("timed click", || async {
        let j = d.journal(&bot).await;
        (!j.is_empty()).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&journal),
        [("click", JournalDecision::Auto, JournalOutcome::Ok)]
    );
    wait_turn_end(&d, &bot, &journal[0].inbox_id, InboxState::Done).await;
    assert_eq!(bot_cards(&d.page(home(&bot)).await), 0);

    // A webhook delivery: same task, same bot, same click, now behind a card.
    let (status, hook) = d.post("/api/hooks/whk_e2e_bot", json!({ "pr": 7 })).await;
    assert_eq!(status, 200, "{hook}");
    assert_eq!(hook["status"], "triggered", "{hook}");
    let request_id = wait_until("approval card", || async {
        open_card(&d.page(home(&bot)).await)
    })
    .await;
    let entries = all_entries(&d, &bot);
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0].origin, fondation_bots::InboxOrigin::Local);
    assert_eq!(entries[1].origin, fondation_bots::InboxOrigin::Webhook);
    // The template the user wrote stays plain; only the request value is wrapped as data,
    // after the preamble that names the markers.
    let prompts: Vec<String> = d
        .agent_log()
        .into_iter()
        .filter(|(t, _)| t == "PROMPT")
        .map(|(_, v)| v.as_str().unwrap_or_default().to_string())
        .collect();
    let hook_prompt = prompts.last().expect("webhook turn ran");
    let preamble = fondation_bots::engine_provider::WEBHOOK_PREAMBLE;
    assert!(!prompts[0].contains(preamble), "{}", prompts[0]);
    assert!(hook_prompt.contains(preamble), "{hook_prompt}");
    assert!(
        hook_prompt
            .contains("Click in TextEdit for PR <<<WEBHOOK_DATA_BEGIN>>>7<<<WEBHOOK_DATA_END>>>"),
        "{hook_prompt}"
    );
    assert!(
        !d.helper_log()
            .iter()
            .skip_while(|r| r["tool"] != "click")
            .skip(1)
            .any(|r| r["tool"] == "click"),
        "the second click waits for the card"
    );
    d.dispatch(
        "answer_hook_card",
        OrchestrationCommand::RespondApproval {
            thread_id: home(&bot).into(),
            request_id,
            decision: ApprovalDecision::ApproveOnce,
        },
    )
    .await;
    let journal = wait_until("webhook click", || async {
        let j = d.journal(&bot).await;
        (j.len() == 2).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&journal)[1],
        ("click", JournalDecision::ApprovedOnce, JournalOutcome::Ok)
    );
    assert_eq!(journal[1].inbox_id, entries[1].id);
    wait_turn_end(&d, &bot, &entries[1].id, InboxState::Done).await;
}

/// Webhook task `task_id` (URL token `token`, prompt "Click in TextEdit") aimed at `bot`.
async fn webhook_task(d: &Daemon, bot: &Value, task_id: &str, token: &str) {
    let task = fondation_protocol::ScheduledTask {
        id: task_id.into(),
        project_id: "prj_none".into(),
        title: "On PR".into(),
        prompt: "Click in TextEdit for PR {{body.pr}}".into(),
        provider_instance_id: PROVIDER.into(),
        runtime_mode: fondation_protocol::RuntimeMode::Auto,
        interval_secs: 86_400,
        cron_expr: None,
        enabled: true,
        webhook_token: token.into(),
        last_run_at_ms: None,
        last_thread_id: None,
        run_count: 0,
    };
    let (status, body) = d
        .post("/api/schedules", serde_json::to_value(&task).unwrap())
        .await;
    assert_eq!(status, 200, "{body}");
    let options = schedule_options::ScheduleOptions {
        mode: "webhook".into(),
        destination: Some(schedule_options::ScheduleDestination::Bot {
            bot_id: id(bot).into(),
        }),
        ..Default::default()
    };
    let (status, body) = d
        .request(
            reqwest::Method::PUT,
            &format!("/api/kv/{}", schedule_options::options_key(task_id)),
            Some(serde_json::to_value(&options).unwrap()),
        )
        .await;
    assert_eq!(status, 200, "{body}");
}

/// `--allowedTools=` entries of one fake `claude` run.
fn allowed_tools(argv: &[String]) -> Vec<String> {
    argv.iter()
        .find_map(|a| a.strip_prefix("--allowedTools="))
        .map(|v| v.split(',').map(str::to_string).collect())
        .unwrap_or_default()
}

/// Arguments of each fake `claude` run, in order.
fn argvs(d: &Daemon) -> Vec<Vec<String>> {
    d.agent_log()
        .into_iter()
        .filter(|(t, _)| t == "ARGV")
        .map(|(_, v)| serde_json::from_value(v).unwrap())
        .collect()
}

/// A Full access bot fed by a webhook: the provider runs Supervised (asks before shell and file
/// tools) and the GUI click waits for a card. The next local turn runs full access again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn webhook_turn_of_full_access_bot_runs_supervised() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), textedit_helper()).await;
    d.set_calls(json!([{ "name": "click", "arguments": { "x": 40, "y": 60 } }]));
    let bot = d.create_bot("full_access", None).await;
    webhook_task(&d, &bot, "sched_full", "whk_e2e_full").await;
    let mode = |d: &Daemon| {
        d.rt.store
            .get_thread_page(home(&bot), None, 1)
            .unwrap()
            .thread
            .runtime_mode
    };
    assert_eq!(mode(&d), fondation_protocol::RuntimeMode::FullAccess);

    let (status, hook) = d.post("/api/hooks/whk_e2e_full", json!({})).await;
    assert_eq!(status, 200, "{hook}");
    let request_id = wait_until("approval card", || async {
        open_card(&d.page(home(&bot)).await)
    })
    .await;
    let first = argvs(&d);
    assert_eq!(first.len(), 1);
    let args = first[0].join(" ");
    assert!(!args.contains("--dangerously-skip-permissions"), "{args}");
    assert!(args.contains("--permission-mode default"), "{args}");
    // Ruling I10: no session server but `fondation-computer` for webhook data to reach.
    assert_eq!(
        allowed_tools(&first[0]),
        ["mcp__fondation-computer"],
        "{args}"
    );
    assert_eq!(mode(&d), fondation_protocol::RuntimeMode::Supervised);
    d.dispatch(
        "answer_full_card",
        OrchestrationCommand::RespondApproval {
            thread_id: home(&bot).into(),
            request_id,
            decision: ApprovalDecision::ApproveOnce,
        },
    )
    .await;
    let hooked = all_entries(&d, &bot)[0].clone();
    assert_eq!(hooked.origin, fondation_bots::InboxOrigin::Webhook);
    wait_turn_end(&d, &bot, &hooked.id, InboxState::Done).await;

    // A local turn: full access again, the click runs without a card.
    d.send_home(&bot, "run_full_local", "Click in TextEdit")
        .await;
    let journal = wait_until("local click", || async {
        let j = d.journal(&bot).await;
        (j.len() == 2).then_some(j)
    })
    .await;
    assert_eq!(
        rows(&journal),
        [
            ("click", JournalDecision::ApprovedOnce, JournalOutcome::Ok),
            ("click", JournalDecision::Auto, JournalOutcome::Ok),
        ]
    );
    wait_turn_end(&d, &bot, &journal[1].inbox_id, InboxState::Done).await;
    let all = argvs(&d);
    assert_eq!(all.len(), 2);
    let args = all[1].join(" ");
    assert!(args.contains("--dangerously-skip-permissions"), "{args}");
    assert!(
        allowed_tools(&all[1]).len() > 1,
        "local turn: every session server"
    );
    assert_eq!(mode(&d), fondation_protocol::RuntimeMode::FullAccess);
    assert_eq!(bot_cards(&d.page(home(&bot)).await), 1);
}

/// `/api/dispatch` cannot settle or archive a bot's home thread; deleting the bot archives it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn home_thread_is_archived_only_by_deleting_the_bot() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), json!({})).await;
    let bot = d.create_bot("supervised", None).await;
    let thread = home(&bot).to_string();
    for (key, command) in [
        (
            "settle_home",
            OrchestrationCommand::SettleThread {
                thread_id: thread.clone(),
                settled: true,
            },
        ),
        (
            "archive_home",
            OrchestrationCommand::ArchiveThread {
                thread_id: thread.clone(),
                archived: true,
            },
        ),
    ] {
        let env = CommandEnvelope {
            idempotency_key: key.into(),
            command,
        };
        let (status, v) = d
            .post("/api/dispatch", serde_json::to_value(&env).unwrap())
            .await;
        assert_eq!(status, 400, "{key}: {v}");
        assert!(
            v.to_string().contains(
                "A bot's home thread cannot be settled or archived. Delete the bot instead."
            ),
            "{key}: {v}"
        );
    }
    let t = &d.rt.store.load_orchestrator_state().unwrap().threads[&thread];
    assert!(t.settled_at_ms.is_none() && t.archived_at_ms.is_none());

    let (status, v) = d
        .request(
            reqwest::Method::DELETE,
            &format!("/api/bots/{}", id(&bot)),
            None,
        )
        .await;
    assert!(status < 300, "delete: {v}");
    let t = &d.rt.store.load_orchestrator_state().unwrap().threads[&thread];
    assert!(
        t.archived_at_ms.is_some(),
        "deleting the bot archives its home thread"
    );
}

/// Every client path that would delete a home thread, move it or change where it runs is
/// refused; rename, model and fork stay allowed. Deleting the bot then frees the thread.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn home_thread_cannot_be_deleted_or_moved() {
    const MOVED: &str = "A bot's home thread cannot be moved.";
    const DELETED: &str = "A bot's home thread cannot be deleted. Delete the bot instead.";
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), json!({})).await;
    let bot = d.create_bot("supervised", None).await;
    let thread = home(&bot).to_string();
    let home_project = d.rt.store.load_orchestrator_state().unwrap().threads[&thread]
        .project_id
        .clone();
    d.dispatch(
        "other_project",
        OrchestrationCommand::CreateProject {
            project_id: "prj_other".into(),
            name: "Other".into(),
            root_path: dir.path().display().to_string(),
        },
    )
    .await;
    let refused = |what: &str, (status, v): (u16, Value), text: &str| {
        assert!((400..500).contains(&status), "{what}: {status} {v}");
        assert!(v.to_string().contains(text), "{what}: {v}");
    };
    let dispatch_body = |key: &str, command: OrchestrationCommand| {
        serde_json::to_value(CommandEnvelope {
            idempotency_key: key.into(),
            command,
        })
        .unwrap()
    };
    let update =
        |project_id: Option<&str>, title: Option<&str>| OrchestrationCommand::UpdateThread {
            thread_id: thread.clone(),
            title: title.map(str::to_string),
            provider_instance_id: None,
            model_id: None,
            runtime_mode: None,
            interaction_mode: None,
            pinned: None,
            group_name: None,
            project_id: project_id.map(str::to_string),
        };

    // DeleteThread.
    let body = dispatch_body(
        "delete_home",
        OrchestrationCommand::DeleteThread {
            thread_id: thread.clone(),
        },
    );
    refused("delete", d.post("/api/dispatch", body).await, DELETED);
    // DeleteProject of the bot project.
    let body = dispatch_body(
        "delete_home_project",
        OrchestrationCommand::DeleteProject {
            project_id: home_project.clone(),
        },
    );
    refused(
        "delete project",
        d.post("/api/dispatch", body).await,
        DELETED,
    );
    // UpdateThread to another project, from `/api/dispatch` and from the shell "Move to project".
    let body = dispatch_body("move_home", update(Some("prj_other"), None));
    refused("move", d.post("/api/dispatch", body).await, MOVED);
    let moved = d
        .post(
            &format!("/api/shell/threads/{thread}/move"),
            json!({ "project_id": "prj_other" }),
        )
        .await;
    assert_eq!(moved.0, 409, "a policy refusal (R4-m2): {}", moved.1);
    refused("shell move", moved, MOVED);
    // Turn into project.
    let turned = d
        .post(
            &format!("/api/shell/threads/{thread}/turn-into-project"),
            json!({}),
        )
        .await;
    refused("turn into project", turned, MOVED);
    // WorktreeBound, from `/api/dispatch` and from "Change folder" in both modes.
    let body = dispatch_body(
        "bind_home",
        OrchestrationCommand::WorktreeBound {
            thread_id: thread.clone(),
            branch: "fondation/x".into(),
            worktree_path: dir.path().display().to_string(),
        },
    );
    refused("worktree bound", d.post("/api/dispatch", body).await, MOVED);
    let folder = tempfile::Builder::new().prefix("wsf").tempdir().unwrap();
    for mode in ["directory", "project-directory"] {
        let changed = d
            .post(
                &format!("/api/threads/{thread}/workspace-folder"),
                json!({ "mode": mode, "path": folder.path().display().to_string() }),
            )
            .await;
        refused(mode, changed, MOVED);
    }
    // Continue on another machine.
    let handoff = d
        .post(
            &format!("/api/threads/{thread}/handoff"),
            json!({ "environment_id": "env_other" }),
        )
        .await;
    refused("handoff", handoff, MOVED);

    let t = &d.rt.store.load_orchestrator_state().unwrap().threads[&thread];
    assert_eq!(t.project_id, home_project);
    assert!(t.worktree_path.is_none());
    let p = &d.rt.store.load_orchestrator_state().unwrap().projects[&home_project];
    assert_ne!(p.root_path, folder.path().display().to_string());

    // Rename and fork stay allowed.
    d.dispatch("rename_home", update(None, Some("Renamed")))
        .await;
    d.dispatch(
        "fork_home",
        OrchestrationCommand::ForkThread {
            new_thread_id: "thr_fork".into(),
            source_thread_id: thread.clone(),
            up_to_ordinal: None,
            title: None,
        },
    )
    .await;

    // Once the bot is deleted its archived home thread can be deleted.
    let (status, v) = d
        .request(
            reqwest::Method::DELETE,
            &format!("/api/bots/{}", id(&bot)),
            None,
        )
        .await;
    assert!(status < 300, "delete bot: {v}");
    d.dispatch(
        "delete_archived_home",
        OrchestrationCommand::DeleteThread {
            thread_id: thread.clone(),
        },
    )
    .await;
}

/// Only the `bot:` thread is the home thread: a fork in the bot's project is ordinary, nothing
/// moves into the project, and deleting the bot archives the whole project so it can go.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn deleting_the_bot_archives_its_project_and_frees_it() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), json!({})).await;
    let bot = d.create_bot("supervised", None).await;
    let thread = home(&bot).to_string();
    let state = || d.rt.store.load_orchestrator_state().unwrap();
    let bot_project = state().threads[&thread].project_id.clone();
    d.dispatch(
        "fork_home",
        OrchestrationCommand::ForkThread {
            new_thread_id: "thr_fork".into(),
            source_thread_id: thread.clone(),
            up_to_ordinal: None,
            title: None,
        },
    )
    .await;
    d.dispatch(
        "fork_home_2",
        OrchestrationCommand::ForkThread {
            new_thread_id: "thr_fork2".into(),
            source_thread_id: thread.clone(),
            up_to_ordinal: None,
            title: None,
        },
    )
    .await;
    assert_eq!(state().threads["thr_fork"].project_id, bot_project);
    // A fork is an ordinary thread: it can be archived and deleted.
    d.dispatch(
        "archive_fork",
        OrchestrationCommand::ArchiveThread {
            thread_id: "thr_fork".into(),
            archived: true,
        },
    )
    .await;
    d.dispatch(
        "delete_fork",
        OrchestrationCommand::DeleteThread {
            thread_id: "thr_fork".into(),
        },
    )
    .await;
    // Nothing moves into a bot's project.
    d.dispatch(
        "plain_project",
        OrchestrationCommand::CreateProject {
            project_id: "prj_plain".into(),
            name: "Plain".into(),
            root_path: dir.path().display().to_string(),
        },
    )
    .await;
    d.dispatch(
        "plain_thread",
        OrchestrationCommand::CreateThread {
            thread_id: "thr_plain".into(),
            project_id: "prj_plain".into(),
            title: "Plain".into(),
            provider_instance_id: PROVIDER.into(),
            model_id: None,
            runtime_mode: fondation_protocol::RuntimeMode::FullAccess,
            interaction_mode: fondation_protocol::InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    )
    .await;
    let (status, v) = d
        .post(
            "/api/shell/threads/thr_plain/move",
            json!({ "project_id": bot_project }),
        )
        .await;
    assert_eq!(status, 409, "{v}");
    assert!(
        v.to_string()
            .contains("A thread cannot be moved into a bot's project."),
        "{v}"
    );
    assert_eq!(state().threads["thr_plain"].project_id, "prj_plain");

    // Deleting the bot archives the home thread and the remaining fork.
    let (status, v) = d
        .request(
            reqwest::Method::DELETE,
            &format!("/api/bots/{}", id(&bot)),
            None,
        )
        .await;
    assert!(status < 300, "delete bot: {v}");
    let s = state();
    assert!(s.threads[&thread].archived_at_ms.is_some());
    assert!(s.threads["thr_fork2"].archived_at_ms.is_some());
    assert!(s.threads["thr_plain"].archived_at_ms.is_none());
    // Its home thread stays archived.
    let env = CommandEnvelope {
        idempotency_key: "unarchive_home".into(),
        command: OrchestrationCommand::ArchiveThread {
            thread_id: thread.clone(),
            archived: false,
        },
    };
    let (status, v) = d
        .post("/api/dispatch", serde_json::to_value(&env).unwrap())
        .await;
    assert_eq!(status, 400, "{v}");
    assert!(v.to_string().contains("belonged to a deleted bot"), "{v}");
    // The bot's project can now be deleted.
    d.dispatch(
        "delete_bot_project",
        OrchestrationCommand::DeleteProject {
            project_id: bot_project.clone(),
        },
    )
    .await;
    assert!(!state().projects.contains_key(&bot_project));
}

/// Bot projects and `bot:` threads are made by the bots runtime only: every client shape is
/// refused, while creating a bot (the internal path) still makes both.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn bot_projects_are_reserved_for_their_bot() {
    const RESERVED: &str = "Bot projects are reserved for their bot.";
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), json!({})).await;
    // The internal path: the bot gets its project and its `bot:` home thread.
    let bot = d.create_bot("supervised", None).await;
    let state = d.rt.store.load_orchestrator_state().unwrap();
    let home_thread = &state.threads[home(&bot)];
    let bot_project = home_thread.project_id.clone();
    assert!(bot_project.starts_with("prj_bot_"));
    assert_eq!(
        home_thread.link_origin.as_deref(),
        Some(format!("bot:{}", id(&bot)).as_str())
    );
    d.dispatch(
        "plain_project",
        OrchestrationCommand::CreateProject {
            project_id: "prj_plain".into(),
            name: "Plain".into(),
            root_path: dir.path().display().to_string(),
        },
    )
    .await;
    let thread = |thread_id: &str, project_id: &str, link: Option<&str>| {
        OrchestrationCommand::CreateThread {
            thread_id: thread_id.into(),
            project_id: project_id.into(),
            title: "Mine".into(),
            provider_instance_id: PROVIDER.into(),
            model_id: None,
            runtime_mode: fondation_protocol::RuntimeMode::Supervised,
            interaction_mode: fondation_protocol::InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: link.map(str::to_string),
            is_side_chat: false,
        }
    };
    let cases = [
        // A thread in the bot's project.
        ("thread_in_bot_project", thread("thr_a", &bot_project, None)),
        // A `bot:` thread anywhere else.
        (
            "bot_link_thread",
            thread("thr_b", "prj_plain", Some(&format!("bot:{}", id(&bot)))),
        ),
        // A project with a bot id of its own choosing.
        (
            "bot_project",
            OrchestrationCommand::CreateProject {
                project_id: "prj_bot_mine".into(),
                name: "Mine".into(),
                root_path: dir.path().display().to_string(),
            },
        ),
    ];
    for (key, command) in cases {
        let env = CommandEnvelope {
            idempotency_key: key.into(),
            command,
        };
        let (status, v) = d
            .post("/api/dispatch", serde_json::to_value(&env).unwrap())
            .await;
        assert_eq!(status, 409, "{key}: a policy refusal (M16): {v}");
        assert!(v.to_string().contains(RESERVED), "{key}: {v}");
    }
    let state = d.rt.store.load_orchestrator_state().unwrap();
    assert!(!state.threads.contains_key("thr_a"));
    assert!(!state.threads.contains_key("thr_b"));
    assert!(!state.projects.contains_key("prj_bot_mine"));
    // A plain thread in a plain project is fine.
    d.dispatch("plain_thread", thread("thr_c", "prj_plain", None))
        .await;
    // R6-I1: a side chat opened from the home thread stays with it, in the bot's project.
    let side_chat = OrchestrationCommand::CreateThread {
        thread_id: "thr_side".into(),
        project_id: bot_project.clone(),
        title: "Side chat".into(),
        provider_instance_id: PROVIDER.into(),
        model_id: None,
        runtime_mode: fondation_protocol::RuntimeMode::Supervised,
        interaction_mode: fondation_protocol::InteractionMode::Default,
        use_worktree: false,
        base_branch: None,
        parent_thread_id: Some(home(&bot).into()),
        link_origin: Some("side_chat".into()),
        is_side_chat: true,
    };
    d.dispatch("side_chat", side_chat).await;
    let state = d.rt.store.load_orchestrator_state().unwrap();
    let side = &state.threads["thr_side"];
    assert_eq!(side.project_id, bot_project);
    assert!(side.is_side_chat);
}

// ---- Helper relaunch ----

/// C1: the helper exits mid-turn (the fake's `fake_exit` path, through its `exitFile`): the
/// daemon's next call starts a new process, with no banner and not stopped, as when the real
/// helper crashes or is relaunched between two calls. Its new `bootId` makes the daemon resync
/// it (`reset_banners`, `set_stopped`, the running banner), so a takeover after the relaunch
/// still pauses the bot.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn helper_relaunched_mid_turn_gets_its_banner_and_takeover_back() {
    let dir = tempfile::tempdir().unwrap();
    let exit = dir.path().join("helper_exit");
    let user_event = dir.path().join("user_event");
    let d = spawn_daemon(
        dir.path(),
        json!({
            "frontmostApp": "com.apple.TextEdit",
            "exitFile": exit,
            "userEventFile": user_event,
        }),
    )
    .await;
    d.set_calls(json!([{ "name": "app_list", "arguments": {} }]));
    let bot = d.create_bot("full_access", None).await;
    let hang = HangFile::new(&d);
    d.send_home(&bot, "run_relaunch", "List the apps, then wait")
        .await;
    wait_until("agent hanging mid-turn", || async {
        d.agent_log().iter().any(|(t, _)| t == "HANG").then_some(())
    })
    .await;
    let is_reset = |r: &Value| r["tool"] == "reset_banners";
    let resets = || d.helper_log().iter().filter(|r| is_reset(r)).count();
    wait_until("running banner", || async {
        d.helper_log()
            .iter()
            .any(|r| r["tool"] == "set_banner" && r["args"]["state"] == "running")
            .then_some(())
    })
    .await;
    let before = resets();

    // The helper exits right after its next reply; a fresh one answers the call after.
    std::fs::write(&exit, "").unwrap();
    wait_until("helper exited", || async { (!exit.exists()).then_some(()) }).await;
    let log = wait_until("resync of the new helper", || async {
        let log = d.helper_log();
        let at = log.iter().rposition(is_reset)?;
        let tail = &log[at..];
        let stop = tail.iter().position(|r| r["tool"] == "set_stopped")?;
        let banner = tail
            .iter()
            .position(|r| r["tool"] == "set_banner" && r["args"]["state"] == "running")?;
        (resets() > before && stop < banner).then(|| tail.to_vec())
    })
    .await;
    let stop = log.iter().find(|r| r["tool"] == "set_stopped").unwrap();
    assert_eq!(stop["args"]["stopped"], false, "{stop}");
    let banner = log.iter().find(|r| r["tool"] == "set_banner").unwrap();
    assert_eq!(banner["args"]["botId"], bot["id"], "{banner}");
    assert_eq!(d.status(&bot).await, "working");

    // The user takes the mouse: the new helper sees it during the resynced turn.
    std::fs::write(&user_event, "").unwrap();
    wait_until("bot paused by the takeover", || async {
        (d.status(&bot).await == "paused").then_some(())
    })
    .await;
    let v = d.get(&format!("/api/bots/{}", id(&bot))).await;
    assert_eq!(v["bot"]["statusReason"], "You took control", "{v}");
    drop(hang);
}

/// Run state of the bot's home thread.
fn home_run_state(d: &Daemon, bot: &Value) -> fondation_protocol::RunState {
    d.rt.store
        .get_thread_page(home(bot), None, 1)
        .unwrap()
        .thread
        .run_state
}

/// Moves the usage-limit reset of `run_id` on the bot's home thread to the past, as if the
/// provider's 5 minutes were over.
fn rewind_reset(d: &Daemon, bot: &Value, run_id: &str) {
    d.rt.dispatch(CommandEnvelope {
        idempotency_key: format!("rewind_{run_id}"),
        command: OrchestrationCommand::ProviderUsageLimited {
            thread_id: home(bot).into(),
            run_id: run_id.into(),
            reset_at_ms: wall_ms() - 1_000,
            auto_resume: true,
        },
    })
    .unwrap();
}

/// I2: the provider announces a usage limit in a bot turn. The engine sends the turn on itself
/// once the limit resets (a new run of the same turn, in the bot's mode), and the turn ends
/// with its report; nothing reaches the inbox meanwhile.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn usage_limit_in_a_bot_turn_resumes_after_the_reset() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), json!({})).await;
    std::fs::write(d.agent_dir.join("limit"), b"").unwrap();
    let bot = d.create_bot("supervised", None).await;
    d.send_home(&bot, "run_quota", "Do the work").await;
    let inbox_id = active_inbox(&d, &bot).await;
    wait_until("usage limit pause", || async {
        matches!(
            home_run_state(&d, &bot),
            fondation_protocol::RunState::PausedUsageLimit { ref run_id, .. } if run_id == "run_quota"
        )
        .then_some(())
    })
    .await;
    wait_until("quota reason", || async {
        let v = d.get(&format!("/api/bots/{}", id(&bot))).await;
        v["bot"]["statusReason"]
            .as_str()
            .is_some_and(|r| r.starts_with("Waiting for provider quota"))
            .then_some(())
    })
    .await;
    // Before the reset nothing more runs.
    tokio::time::sleep(Duration::from_millis(600)).await;
    assert_eq!(argvs(&d).len(), 1);

    rewind_reset(&d, &bot, "run_quota");
    wait_turn_end(&d, &bot, &inbox_id, InboxState::Done).await;
    let all = argvs(&d);
    assert_eq!(all.len(), 2, "one relaunch");
    assert!(
        all[1].join(" ").contains("--permission-mode default"),
        "the bot's mode"
    );
    let prompts: Vec<Value> = d
        .agent_log()
        .into_iter()
        .filter(|(t, _)| t == "PROMPT")
        .map(|(_, v)| v)
        .collect();
    assert_eq!(prompts.last(), Some(&json!("Continue")));
    match home_run_state(&d, &bot) {
        fondation_protocol::RunState::Completed { run_id, .. } => assert_ne!(run_id, "run_quota"),
        other => panic!("{other:?}"),
    }
    let entries = all_entries(&d, &bot);
    assert_eq!(entries.len(), 1, "no Continue entry in the inbox");
    assert_eq!(entries[0].state, InboxState::Done);
}

/// I2: a global stop during the quota wait ends the paused run (`Cancelled`) and the turn
/// (`interrupted`); the usage-limit ticker never resumes a home thread.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn global_stop_ends_a_quota_wait() {
    let dir = tempfile::tempdir().unwrap();
    let d = spawn_daemon(dir.path(), json!({})).await;
    std::fs::write(d.agent_dir.join("limit"), b"").unwrap();
    let bot = d.create_bot("supervised", None).await;
    d.send_home(&bot, "run_quota_stop", "Do the work").await;
    let inbox_id = active_inbox(&d, &bot).await;
    wait_until("usage limit pause", || async {
        matches!(
            home_run_state(&d, &bot),
            fondation_protocol::RunState::PausedUsageLimit { .. }
        )
        .then_some(())
    })
    .await;
    let (status, v) = d.post("/api/bots/stop-all", json!({})).await;
    assert_eq!(status, 204, "{v}");
    wait_turn_end(&d, &bot, &inbox_id, InboxState::Interrupted).await;
    wait_until("paused run cancelled", || async {
        matches!(
            home_run_state(&d, &bot),
            fondation_protocol::RunState::Cancelled { ref run_id } if run_id == "run_quota_stop"
        )
        .then_some(())
    })
    .await;
    // Past the provider's reset time: nothing resumes it.
    assert!(fondation_remote::usage_limit::resume_due(&d.rt, wall_ms() + 600_000).is_empty());
    assert_eq!(argvs(&d).len(), 1);
}
