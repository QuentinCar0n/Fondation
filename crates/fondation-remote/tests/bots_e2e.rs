//! Bots end to end (SPEC bots section 11.1), through the real daemon router and turn path.
//!
//! A fake `claude` (Python) reads the `--mcp-config` the daemon gave the bot's home thread, then,
//! like Claude Code would, calls `initialize`, `tools/list` and each call of `calls.json` on the
//! `fondation-computer` server; every result goes to its `log`, then it prints the final
//! `report: done`. The Fondation Computer Helper is the fake one of `fondation-bots`
//! (`tests/support/fake_computer_helper.py`), injected with `bots_glue::install_with`: the
//! repository's cargo config turns the default helper off (`FONDATION_COMPUTER_HELPER=none`).
//! No real provider, helper or `~/.fondation/bots` folder is touched.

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
use fondation_remote::{FondationRuntime, bots_glue, build_router};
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
    reg.register(Arc::new(ClaudeCliAdapter::new(PROVIDER, Some(bin))));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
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
        http: reqwest::Client::builder().no_proxy().build().unwrap(),
        agent_dir: agent_dir.to_path_buf(),
    }
}

impl Daemon {
    async fn request(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Value>,
    ) -> (u16, Value) {
        let mut req = self.http.request(method, format!("{}{path}", self.base));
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
        let mut body = json!({
            "name": "Scout",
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
            .bots
            .get()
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
    assert_eq!(d.status(&bot).await, "waiting_approval");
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
