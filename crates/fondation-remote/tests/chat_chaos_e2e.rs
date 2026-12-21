//! Chaos end to end: fake Claude, Codex and ACP agents misbehave on purpose inside a real
//! runtime (store, orchestrator, effects, watchdog, queue). Whatever the agent does (crash,
//! hang, garbage, huge lines, slow exit, open cards, restart of the daemon), the invariant holds:
//!
//! - every turn reaches `Completed`, `Failed` or `Cancelled` within a bounded time;
//! - a failure has exactly one error row in the timeline;
//! - nothing is left open after the turn (streaming text, running tool, approval card);
//! - the thread accepts the next message, and that turn completes;
//! - no item is duplicated or lost (ids, ordinals and user messages are unique).
//!
//! The agent's behaviour comes from the prompt: the last `MODE=<name>` in it. Own test binary:
//! it sets the first-event limit for the process.
// The fake agents are `#!/usr/bin/env python3` scripts: on Windows their tests are
// ignored until the daemon resolves them through a `.cmd` wrapper (Task 8).

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_auth::{AssetStore, HostIdentity};
use fondation_orchestrator::current_run_id;
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, ProviderInstanceConfig, RunState,
    RuntimeMode, TurnItem, TurnItemKind,
};
use fondation_providers::ProviderRegistry;
use fondation_remote::FondationRuntime;
use fondation_store::FondationStore;

/// First-event limit of every turn of this binary (seconds).
const FIRST_EVENT_LIMIT: &str = "3";

/// Fake `claude -p --output-format stream-json --input-format stream-json`.
const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, re, signal, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
here = os.path.dirname(os.path.abspath(__file__))
def emit(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def mode_of(line):
    if os.path.exists(os.path.join(here, "force_ok")):
        return "ok"
    found = re.findall(r"MODE=([a-z_]+)", line)
    return found[-1] if found else "ok"
def hang(secs=60):
    end = time.time() + secs
    while time.time() < end:
        time.sleep(0.1)
    sys.exit(0)
sid = sys.argv[sys.argv.index("--resume") + 1] if "--resume" in sys.argv else "sid-%d" % os.getpid()
def text(t):
    emit({"type": "assistant", "session_id": sid, "message": {"content": [{"type": "text", "text": t}]}})
def ok():
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": sid, "result": ""})
def init():
    emit({"type": "system", "subtype": "init", "session_id": sid})
    conf = os.environ.get("CLAUDE_CONFIG_DIR")
    if conf:
        d = os.path.join(conf, "projects", "chaos")
        os.makedirs(d, exist_ok=True)
        open(os.path.join(d, sid + ".jsonl"), "a").close()
def finish():
    ok()
    for _ in sys.stdin:
        pass
first = sys.stdin.readline()
mode = mode_of(first)
if mode == "crash_early":
    sys.stderr.write("fatal: chaos crash before any output\n"); sys.stderr.flush()
    sys.exit(3)
if mode == "hang_ignore_term":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
init()
if mode == "ok":
    text("reply ok")
    finish()
elif mode == "crash_partial":
    text("partial answer")
    emit({"type": "assistant", "session_id": sid, "message": {"content": [
        {"type": "tool_use", "id": "toolu_crash", "name": "Bash", "input": {"command": "make"}}]}})
    sys.stderr.write("fatal: chaos crash mid-stream\n"); sys.stderr.flush()
    sys.exit(1)
elif mode in ("hang_progress", "hang_ignore_term"):
    text("thinking hard")
    hang()
elif mode == "silent":
    hang()
elif mode == "garbage":
    out = sys.stdout.buffer
    for raw in [b"not json at all", b'{"type": "assistant", "message": {"content": [{"type": "te',
                b"\xff\xfe\x00 binary \xc3", b"[1, 2, 3]", b'"just a string"', b"null",
                b'{"type": "from_the_future", "x": 1}', b"", b"   "]:
        out.write(raw + b"\n")
    out.flush()
    text("survived garbage")
    finish()
elif mode == "oversized":
    sys.stdout.write("x" * (64 * 1024 * 1024 + 16) + "\n"); sys.stdout.flush()
    text("big " + "y" * 1_000_000)
    text("after huge line")
    finish()
elif mode == "error_slow":
    text("trying")
    emit({"type": "result", "subtype": "error_during_execution", "is_error": True,
          "session_id": sid, "result": "chaos boom"})
    hang()
elif mode == "perm":
    emit({"type": "assistant", "session_id": sid, "message": {"content": [
        {"type": "tool_use", "id": "toolu_perm", "name": "Bash", "input": {"command": "rm -rf build"}}]}})
    emit({"type": "control_request", "request_id": "cli-perm-1", "request": {
        "subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "rm -rf build"},
        "tool_use_id": "toolu_perm"}})
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("type") == "control_response":
            text("permission answered")
            finish()
            break
elif mode == "steer":
    text("working")
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("type") == "user":
            c = m["message"]["content"]
            if isinstance(c, list):
                c = " ".join(p.get("text", "") for p in c if isinstance(p, dict))
            text("steered: " + c)
            finish()
            break
elif mode == "wait_file":
    text("waiting for release")
    end = time.time() + 30
    while not os.path.exists(os.path.join(here, "release")) and time.time() < end:
        time.sleep(0.05)
    text("released")
    finish()
"#;

/// Fake `codex app-server` (JSON-RPC over stdio).
const FAKE_CODEX: &str = r#"#!/usr/bin/env python3
import json, os, re, sys, time
here = os.path.dirname(os.path.abspath(__file__))
if sys.argv[1:3] == ["debug", "models"]:
    sys.exit(0)
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def mode_of(s):
    found = re.findall(r"MODE=([a-z_]+)", s)
    return found[-1] if found else "ok"
def delta(t, item="m1"):
    send({"jsonrpc": "2.0", "method": "item/agentMessage/delta",
          "params": {"threadId": "cx-1", "turnId": "turn-1", "itemId": item, "delta": t}})
def msg_done(t, item="m1"):
    send({"jsonrpc": "2.0", "method": "item/completed", "params": {"threadId": "cx-1", "turnId": "turn-1",
          "item": {"type": "agentMessage", "id": item, "text": t}}})
def done(status="completed", error=None):
    send({"jsonrpc": "2.0", "method": "turn/completed",
          "params": {"threadId": "cx-1", "turn": {"id": "turn-1", "status": status, "error": error, "items": []}}})
def reply(t, item="m1"):
    delta(t, item)
    msg_done(t, item)
    done()
mode = "ok"
linger = False
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
    elif meth in ("thread/start", "thread/resume"):
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "cx-1"}}})
    elif meth == "turn/start":
        mode = mode_of(json.dumps(m.get("params")))
        if mode == "crash_early":
            sys.stderr.write("fatal: chaos crash before any output\n"); sys.stderr.flush()
            sys.exit(3)
        send({"jsonrpc": "2.0", "id": i, "result": {"turn": {"id": "turn-1", "status": "inProgress"}}})
        send({"jsonrpc": "2.0", "method": "turn/started", "params": {"threadId": "cx-1", "turn": {"id": "turn-1"}}})
        if mode == "ok":
            reply("reply ok")
        elif mode == "crash_partial":
            delta("partial answer")
            send({"jsonrpc": "2.0", "method": "item/started", "params": {"threadId": "cx-1", "turnId": "turn-1",
                  "item": {"type": "commandExecution", "id": "c1", "command": "make", "status": "inProgress"}}})
            sys.stderr.write("fatal: chaos crash mid-stream\n"); sys.stderr.flush()
            sys.exit(1)
        elif mode == "hang_progress":
            delta("thinking hard")
        elif mode == "silent":
            pass
        elif mode == "garbage":
            out = sys.stdout.buffer
            for raw in [b"not json at all", b'{"jsonrpc": "2.0", "method": "item/agentMess',
                        b"\xff\xfe\x00 binary \xc3", b"[1, 2, 3]", b"null",
                        b'{"jsonrpc": "2.0", "method": "from/the/future", "params": {}}', b""]:
                out.write(raw + b"\n")
            out.flush()
            reply("survived garbage")
        elif mode == "oversized":
            sys.stdout.write("x" * (64 * 1024 * 1024 + 16) + "\n"); sys.stdout.flush()
            delta("big " + "y" * 1_000_000, "m0")
            msg_done("big " + "y" * 1_000_000, "m0")
            reply("after huge line")
        elif mode == "error_slow":
            delta("trying")
            send({"jsonrpc": "2.0", "method": "error", "params": {"threadId": "cx-1", "turnId": "turn-1",
                  "willRetry": False, "error": {"message": "chaos boom"}}})
            done("failed", {"message": "chaos boom"})
            linger = True
        elif mode == "perm":
            send({"jsonrpc": "2.0", "id": 50, "method": "item/commandExecution/requestApproval",
                  "params": {"threadId": "cx-1", "turnId": "turn-1", "itemId": "c1", "command": "rm -rf build"}})
        elif mode == "steer":
            delta("working ")
        elif mode == "wait_file":
            delta("waiting for release")
            end = time.time() + 30
            while not os.path.exists(os.path.join(here, "release")) and time.time() < end:
                time.sleep(0.05)
            reply("released", "m2")
    elif meth == "turn/steer":
        send({"jsonrpc": "2.0", "id": i, "result": {"turnId": "turn-1"}})
        t = m["params"]["input"][0]["text"]
        msg_done("working ")
        reply("steered: " + t, "m2")
    elif meth is None and i == 50:
        reply("permission answered", "m2")
    elif i is not None and meth is not None:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
if linger:
    time.sleep(60)
"#;

/// Fake ACP agent (JSON-RPC over stdio).
const FAKE_ACP: &str = r#"#!/usr/bin/env python3
import json, os, re, sys, time
here = os.path.dirname(os.path.abspath(__file__))
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def mode_of(s):
    found = re.findall(r"MODE=([a-z_]+)", s)
    return found[-1] if found else "ok"
def chunk(t):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
        "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": t}}}})
prompt_id = None
linger = False
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif meth in ("session/new", "session/load", "session/resume"):
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1"}})
    elif meth == "session/prompt":
        prompt_id = i
        mode = mode_of(json.dumps(m.get("params")))
        def end():
            send({"jsonrpc": "2.0", "id": prompt_id, "result": {"stopReason": "end_turn"}})
        if mode == "ok":
            chunk("reply ok"); end()
        elif mode == "crash_early":
            sys.stderr.write("fatal: chaos crash before any output\n"); sys.stderr.flush()
            sys.exit(3)
        elif mode == "crash_partial":
            chunk("partial answer")
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
                "sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "make", "kind": "execute",
                "status": "in_progress"}}})
            sys.stderr.write("fatal: chaos crash mid-stream\n"); sys.stderr.flush()
            sys.exit(1)
        elif mode == "hang_progress":
            chunk("thinking hard")
        elif mode == "silent":
            pass
        elif mode == "garbage":
            out = sys.stdout.buffer
            for raw in [b"not json at all", b'{"jsonrpc": "2.0", "method": "session/upd',
                        b"\xff\xfe\x00 binary \xc3", b"[1, 2, 3]", b"null",
                        b'{"jsonrpc": "2.0", "method": "from/the/future", "params": {}}', b""]:
                out.write(raw + b"\n")
            out.flush()
            chunk("survived garbage"); end()
        elif mode == "oversized":
            sys.stdout.write("x" * (64 * 1024 * 1024 + 16) + "\n"); sys.stdout.flush()
            chunk("after huge line"); end()
        elif mode == "error_slow":
            chunk("trying")
            send({"jsonrpc": "2.0", "id": i, "error": {"code": -32603, "message": "chaos boom"}})
            linger = True
        elif mode == "perm":
            send({"jsonrpc": "2.0", "id": 99, "method": "session/request_permission", "params": {
                "sessionId": "ses_1", "toolCall": {"toolCallId": "c1", "title": "rm -rf build"},
                "options": [{"optionId": "yes", "name": "Allow", "kind": "allow_once"},
                            {"optionId": "no", "name": "Reject", "kind": "reject_once"}]}})
        elif mode == "wait_file":
            chunk("waiting for release")
            end_at = time.time() + 30
            while not os.path.exists(os.path.join(here, "release")) and time.time() < end_at:
                time.sleep(0.05)
            chunk(" released"); end()
    elif meth is None and i == 99:
        chunk("permission answered")
        send({"jsonrpc": "2.0", "id": prompt_id, "result": {"stopReason": "end_turn"}})
    elif i is not None and meth is not None:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
if linger:
    time.sleep(60)
"#;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Agent {
    Claude,
    Codex,
    Acp,
}

impl Agent {
    fn instance(self) -> &'static str {
        match self {
            Agent::Claude => "claude-chaos",
            Agent::Codex => "codex-chaos",
            Agent::Acp => "acp-chaos",
        }
    }
}

fn write_exec(path: &Path, body: &str) {
    std::fs::write(path, body).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
}

fn bin_dir(root: &Path) -> PathBuf {
    root.join("bin")
}

/// A runtime on `root` (store in `root/data`) with the three fake agents as provider accounts.
fn runtime_at(root: &Path) -> Arc<FondationRuntime> {
    // SAFETY: every test of this binary sets the same value before its runtime starts.
    unsafe { std::env::set_var("FONDATION_FIRST_EVENT_TIMEOUT_SECS", FIRST_EVENT_LIMIT) };
    let bins = bin_dir(root);
    std::fs::create_dir_all(&bins).unwrap();
    write_exec(&bins.join("claude"), FAKE_CLAUDE);
    write_exec(&bins.join("codex"), FAKE_CODEX);
    write_exec(&bins.join("acp-agent"), FAKE_ACP);
    std::fs::create_dir_all(root.join("work")).unwrap();

    let id = HostIdentity::load_or_create(&root.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&root.join("data")).unwrap());
    let account = format!("CLAUDE_CONFIG_DIR={}", root.join("claude-config").display());
    for (agent, driver, binary, args) in [
        (Agent::Claude, "claude", "claude", vec![account]),
        (Agent::Codex, "codex", "codex", vec![]),
        (Agent::Acp, "acp", "acp-agent", vec![]),
    ] {
        store
            .upsert_provider_config(
                &ProviderInstanceConfig {
                    instance_id: agent.instance().into(),
                    label: format!("Chaos {agent:?}"),
                    driver_kind: driver.into(),
                    // Without the path the runtime would start the real CLI on PATH.
                    binary_path: Some(bins.join(binary).display().to_string()),
                    args,
                    default_model: None,
                    enabled: true,
                    appearance: Default::default(),
                },
                0,
            )
            .unwrap();
    }
    let assets = Arc::new(AssetStore::new(root.join("assets")).unwrap());
    FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
}

fn dispatch(
    rt: &Arc<FondationRuntime>,
    key: &str,
    command: OrchestrationCommand,
) -> Result<(), String> {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .map(|_| ())
}

fn create_thread(rt: &Arc<FondationRuntime>, root: &Path, tid: &str, agent: Agent) {
    dispatch(
        rt,
        &format!("p_{tid}"),
        OrchestrationCommand::CreateProject {
            project_id: format!("p_{tid}"),
            name: "Chaos".into(),
            root_path: root.join("work").display().to_string(),
        },
    )
    .unwrap();
    dispatch(
        rt,
        &format!("t_{tid}"),
        OrchestrationCommand::CreateThread {
            thread_id: tid.into(),
            project_id: format!("p_{tid}"),
            title: "Chaos".into(),
            provider_instance_id: agent.instance().into(),
            model_id: None,
            // Supervised: the agent asks before running tools (permission cards).
            runtime_mode: RuntimeMode::Supervised,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    )
    .unwrap();
}

fn send_turn(run: &str, tid: &str, text: &str) -> OrchestrationCommand {
    OrchestrationCommand::SendTurn {
        sender: None,
        model_options: None,
        thread_id: tid.into(),
        run_id: run.into(),
        text: text.into(),
        attachments: vec![],
        model_id: None,
        provider_instance_id: None,
        runtime_mode: None,
        interaction_mode: None,
    }
}

fn queue_turn(run: &str, tid: &str, text: &str) -> OrchestrationCommand {
    OrchestrationCommand::QueueTurn {
        thread_id: tid.into(),
        run_id: run.into(),
        text: text.into(),
        attachments: vec![],
        sender: None,
    }
}

struct Chaos {
    _dir: tempfile::TempDir,
    root: PathBuf,
    rt: Arc<FondationRuntime>,
    tid: String,
    agent: Agent,
}

impl Chaos {
    fn new(agent: Agent, name: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        let rt = runtime_at(&root);
        let tid = format!("t_{name}_{agent:?}").to_lowercase();
        create_thread(&rt, &root, &tid, agent);
        Self {
            _dir: dir,
            root,
            rt,
            tid,
            agent,
        }
    }

    fn send(&self, run: &str, text: &str) {
        dispatch(&self.rt, run, send_turn(run, &self.tid, text)).unwrap();
    }

    fn queue(&self, run: &str, text: &str) {
        dispatch(
            &self.rt,
            &format!("q_{run}"),
            queue_turn(run, &self.tid, text),
        )
        .unwrap();
    }

    fn stop(&self, key: &str) {
        dispatch(
            &self.rt,
            key,
            OrchestrationCommand::CancelRun {
                thread_id: self.tid.clone(),
                reason: "user_stop".into(),
            },
        )
        .unwrap();
    }

    fn release(&self) {
        std::fs::write(bin_dir(&self.root).join("release"), "").unwrap();
    }

    fn state(&self) -> RunState {
        thread_state(&self.rt, &self.tid)
    }

    fn items(&self) -> Vec<TurnItem> {
        items(&self.rt, &self.tid)
    }

    async fn wait_terminal(&self, run: &str, limit: Duration) -> RunState {
        wait_terminal(&self.rt, &self.tid, run, limit).await
    }

    async fn wait_state(&self, what: &str, f: impl Fn(&RunState) -> bool) -> RunState {
        wait_until(what, Duration::from_secs(15), || {
            let s = self.state();
            f(&s).then_some(s)
        })
        .await
    }

    /// Sends a plain message and checks it completes with the agent's reply: the thread is usable.
    async fn next_message_works(&self, run: &str) {
        self.send(run, "next message MODE=ok");
        let end = self.wait_terminal(run, Duration::from_secs(20)).await;
        assert!(
            matches!(end, RunState::Completed { .. }),
            "{:?} next turn: {end:?}\n{}",
            self.agent,
            dump(&self.items())
        );
        assert!(
            assistant_text(&self.items(), run).contains("reply ok"),
            "{:?} next turn has no reply\n{}",
            self.agent,
            dump(&self.items())
        );
        assert_sane(&self.rt, &self.tid).await;
    }
}

fn thread_state(rt: &FondationRuntime, tid: &str) -> RunState {
    rt.store.load_orchestrator_state().unwrap().threads[tid]
        .run_state
        .clone()
}

fn items(rt: &FondationRuntime, tid: &str) -> Vec<TurnItem> {
    rt.store.get_thread_page(tid, None, 200).unwrap().items
}

fn is_terminal(s: &RunState) -> bool {
    matches!(
        s,
        RunState::Completed { .. } | RunState::Failed { .. } | RunState::Cancelled { .. }
    )
}

async fn wait_until<T>(what: &str, limit: Duration, mut f: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + limit;
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(
            Instant::now() < deadline,
            "{what}: not reached in {limit:?}"
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

/// Waits until `run` is the thread's run and has ended.
async fn wait_terminal(rt: &FondationRuntime, tid: &str, run: &str, limit: Duration) -> RunState {
    let deadline = Instant::now() + limit;
    loop {
        let s = thread_state(rt, tid);
        if current_run_id(&s) == Some(run) && is_terminal(&s) {
            return s;
        }
        assert!(
            Instant::now() < deadline,
            "run {run} did not end in {limit:?}: {s:?}\n{}",
            dump(&items(rt, tid))
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

fn dump(items: &[TurnItem]) -> String {
    items
        .iter()
        .map(|i| {
            let mut k = format!("{:?}", i.kind);
            if k.len() > 240 {
                let mut cut = 240;
                while !k.is_char_boundary(cut) {
                    cut -= 1;
                }
                k.truncate(cut);
                k.push('…');
            }
            format!("  #{} {} [{}] {k}", i.ordinal, i.id, i.run_id)
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn assistant_text(items: &[TurnItem], run: &str) -> String {
    items
        .iter()
        .filter(|i| i.run_id == run)
        .filter_map(|i| match &i.kind {
            TurnItemKind::AssistantMessage { text, .. } => Some(text.as_str()),
            _ => None,
        })
        .collect::<Vec<_>>()
        .join("|")
}

fn errors_of(items: &[TurnItem], run: &str) -> Vec<(String, String)> {
    items
        .iter()
        .filter(|i| i.run_id == run)
        .filter_map(|i| match &i.kind {
            TurnItemKind::Error { code, message, .. } => Some((code.clone(), message.clone())),
            _ => None,
        })
        .collect()
}

fn user_texts(items: &[TurnItem]) -> Vec<String> {
    items
        .iter()
        .filter_map(|i| match &i.kind {
            TurnItemKind::UserMessage { text, .. } => Some(text.clone()),
            _ => None,
        })
        .collect()
}

/// The first row a thread shows as still working, if any.
fn open_row(rt: &FondationRuntime, tid: &str, items: &[TurnItem]) -> Option<&'static str> {
    for i in items {
        let open = match &i.kind {
            TurnItemKind::AssistantMessage {
                streaming: true, ..
            } => Some("reply still streaming"),
            TurnItemKind::CommandExecution {
                exit_code: None, ..
            } => Some("command still running"),
            TurnItemKind::DynamicTool { status, .. } if status == "running" => {
                Some("tool still running")
            }
            TurnItemKind::ApprovalRequest { decision: None, .. } => Some("approval card open"),
            TurnItemKind::UserInputRequest { answer: None, .. } => Some("question open"),
            _ => None,
        };
        if open.is_some() {
            return open;
        }
    }
    let st = rt.store.load_orchestrator_state().unwrap();
    st.open_requests
        .values()
        .any(|r| r.thread_id == tid)
        .then_some("open request left")
}

/// The invariant on a thread whose last run ended: nothing left open within a bounded time;
/// unique ids, ordinals and user messages; one error row for a failed run.
async fn assert_sane(rt: &FondationRuntime, tid: &str) {
    let state = thread_state(rt, tid);
    assert!(is_terminal(&state), "not ended: {state:?}");
    // Rows close as the stopped process goes away: bounded, not instant.
    let deadline = Instant::now() + Duration::from_secs(10);
    let items = loop {
        let items = items(rt, tid);
        match open_row(rt, tid, &items) {
            None => break items,
            Some(what) => assert!(
                Instant::now() < deadline,
                "{what} after the turn ended\n{}",
                dump(&items)
            ),
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let d = dump(&items);
    let mut ids = HashSet::new();
    let mut ordinals = HashSet::new();
    for i in &items {
        assert!(ids.insert(i.id.clone()), "duplicate item id {}\n{d}", i.id);
        assert!(
            ordinals.insert(i.ordinal),
            "duplicate ordinal {}\n{d}",
            i.ordinal
        );
    }
    let users = user_texts(&items);
    let unique: HashSet<_> = users.iter().collect();
    assert_eq!(unique.len(), users.len(), "user message duplicated\n{d}");
    if let RunState::Failed { run_id, .. } = &state {
        let errors = errors_of(&items, run_id);
        assert_eq!(errors.len(), 1, "one error row per failed run\n{d}");
        assert!(!errors[0].1.trim().is_empty(), "empty error message\n{d}");
    }
}

/// A run that fails: within `limit`, one visible error row, then the thread works again.
async fn expect_failure(agent: Agent, name: &str, mode: &str, limit: Duration) -> Chaos {
    let c = Chaos::new(agent, name);
    let started = Instant::now();
    c.send("r1", &format!("chaos MODE={mode}"));
    let end = c.wait_terminal("r1", limit).await;
    let RunState::Failed { code, message, .. } = &end else {
        panic!(
            "{agent:?} {mode}: expected a failure, got {end:?}\n{}",
            dump(&c.items())
        );
    };
    eprintln!(
        "{agent:?} {mode}: failed in {:?} with {code}: {message}",
        started.elapsed()
    );
    assert_sane(&c.rt, &c.tid).await;
    c.next_message_works("r2").await;
    c
}

/// A run that completes despite the noise, with `reply` in its answer.
async fn expect_success(agent: Agent, name: &str, mode: &str, reply: &str) {
    let c = Chaos::new(agent, name);
    c.send("r1", &format!("chaos MODE={mode}"));
    let end = c.wait_terminal("r1", Duration::from_secs(30)).await;
    assert!(
        matches!(end, RunState::Completed { .. }),
        "{agent:?} {mode}: {end:?}\n{}",
        dump(&c.items())
    );
    let text = assistant_text(&c.items(), "r1");
    assert!(
        text.contains(reply),
        "{agent:?} {mode}: no {reply:?}\n{}",
        dump(&c.items())
    );
    assert_sane(&c.rt, &c.tid).await;
    c.next_message_works("r2").await;
}

/// Agent hangs after showing progress; Stop ends the run at once and the thread works again.
async fn hang_then_stop(agent: Agent, mode: &str) {
    let c = Chaos::new(agent, mode);
    c.send("r1", &format!("chaos MODE={mode}"));
    wait_until("progress shown", Duration::from_secs(15), || {
        assistant_text(&c.items(), "r1")
            .contains("thinking hard")
            .then_some(())
    })
    .await;
    // Past the first-event limit: progress disarmed the watchdog, the run keeps going.
    tokio::time::sleep(Duration::from_millis(3500)).await;
    assert!(
        matches!(c.state(), RunState::Running { .. }),
        "{agent:?}: {:?}",
        c.state()
    );
    c.stop("stop1");
    let end = c.wait_terminal("r1", Duration::from_secs(5)).await;
    assert!(matches!(end, RunState::Cancelled { .. }), "{end:?}");
    // The stopped process may still report on its way out: nothing changes the stopped run.
    tokio::time::sleep(Duration::from_millis(700)).await;
    assert!(matches!(c.state(), RunState::Cancelled { .. }));
    assert_sane(&c.rt, &c.tid).await;
    c.next_message_works("r2").await;
}

/// Agent opens a permission card; Stop ends the run, closes the card, and the thread works again.
async fn permission_then_stop(agent: Agent) {
    let c = Chaos::new(agent, "perm_stop");
    c.send("r1", "chaos MODE=perm");
    c.wait_state("awaiting the approval", |s| {
        matches!(s, RunState::AwaitingInput { .. })
    })
    .await;
    assert!(
        c.items()
            .iter()
            .any(|i| matches!(i.kind, TurnItemKind::ApprovalRequest { decision: None, .. })),
        "{agent:?}: no open card\n{}",
        dump(&c.items())
    );
    c.stop("stop1");
    let end = c.wait_terminal("r1", Duration::from_secs(5)).await;
    assert!(matches!(end, RunState::Cancelled { .. }), "{end:?}");
    // Cards close as the process goes away.
    wait_until("card closed", Duration::from_secs(10), || {
        (!c.items()
            .iter()
            .any(|i| matches!(i.kind, TurnItemKind::ApprovalRequest { decision: None, .. })))
        .then_some(())
    })
    .await;
    assert_sane(&c.rt, &c.tid).await;
    c.next_message_works("r2").await;
}

/// A message queued while the agent works runs once the turn completes, exactly once.
async fn queued_while_busy(agent: Agent) {
    let c = Chaos::new(agent, "queue");
    c.send("r1", "chaos MODE=wait_file");
    wait_until("agent working", Duration::from_secs(15), || {
        assistant_text(&c.items(), "r1")
            .contains("waiting for release")
            .then_some(())
    })
    .await;
    // A plain send is refused while busy; the app queues instead.
    assert!(dispatch(&c.rt, "busy", send_turn("r_busy", &c.tid, "MODE=ok")).is_err());
    c.queue("r_q", "queued MODE=ok");
    // The same queue request again (a retry) does not queue it twice.
    c.queue("r_q", "queued MODE=ok");
    assert_eq!(c.rt.store.list_queued_turns(&c.tid).unwrap().len(), 1);
    c.release();
    let end = c.wait_terminal("r_q", Duration::from_secs(20)).await;
    assert!(
        matches!(end, RunState::Completed { .. }),
        "{end:?}\n{}",
        dump(&c.items())
    );
    assert!(assistant_text(&c.items(), "r1").contains("released"));
    assert!(assistant_text(&c.items(), "r_q").contains("reply ok"));
    assert!(c.rt.store.list_queued_turns(&c.tid).unwrap().is_empty());
    let users = user_texts(&c.items());
    assert_eq!(
        users
            .iter()
            .filter(|t| t.as_str() == "queued MODE=ok")
            .count(),
        1,
        "{users:?}"
    );
    assert_sane(&c.rt, &c.tid).await;
}

// ---- Crash before any output ----

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_crash_before_output_fails_visibly() {
    expect_failure(
        Agent::Claude,
        "crash_early",
        "crash_early",
        Duration::from_secs(15),
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_crash_before_output_fails_visibly() {
    expect_failure(
        Agent::Codex,
        "crash_early",
        "crash_early",
        Duration::from_secs(15),
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_crash_before_output_fails_visibly() {
    expect_failure(
        Agent::Acp,
        "crash_early",
        "crash_early",
        Duration::from_secs(15),
    )
    .await;
}

// ---- Crash after partial streaming ----

async fn crash_partial(agent: Agent) {
    let c = expect_failure(
        agent,
        "crash_partial",
        "crash_partial",
        Duration::from_secs(15),
    )
    .await;
    // What streamed before the crash stays.
    assert!(
        assistant_text(&c.items(), "r1").contains("partial answer"),
        "{agent:?}\n{}",
        dump(&c.items())
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_crash_mid_stream_keeps_partial_text_and_fails() {
    crash_partial(Agent::Claude).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_crash_mid_stream_keeps_partial_text_and_fails() {
    crash_partial(Agent::Codex).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_crash_mid_stream_keeps_partial_text_and_fails() {
    crash_partial(Agent::Acp).await;
}

// ---- Hang after progress, then Stop ----

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_hang_after_progress_stops() {
    hang_then_stop(Agent::Claude, "hang_progress").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_hang_ignoring_sigterm_stops_and_next_turn_runs() {
    hang_then_stop(Agent::Claude, "hang_ignore_term").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_hang_after_progress_stops() {
    hang_then_stop(Agent::Codex, "hang_progress").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_hang_after_progress_stops() {
    hang_then_stop(Agent::Acp, "hang_progress").await;
}

// ---- Hang without output: first-event watchdog ----

async fn silent(agent: Agent) {
    let c = expect_failure(agent, "silent", "silent", Duration::from_secs(15)).await;
    let errors = errors_of(&c.items(), "r1");
    assert_eq!(errors[0].0, "provider_no_output", "{errors:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_silent_agent_fails_on_the_watchdog() {
    silent(Agent::Claude).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_silent_agent_fails_on_the_watchdog() {
    silent(Agent::Codex).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_silent_agent_fails_on_the_watchdog() {
    silent(Agent::Acp).await;
}

// ---- Garbage, truncated JSON and binary lines ----

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_garbage_lines_are_skipped() {
    expect_success(Agent::Claude, "garbage", "garbage", "survived garbage").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_garbage_lines_are_skipped() {
    expect_success(Agent::Codex, "garbage", "garbage", "survived garbage").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_garbage_lines_are_skipped() {
    expect_success(Agent::Acp, "garbage", "garbage", "survived garbage").await;
}

// ---- Oversized line ----

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_oversized_line_is_dropped_and_the_turn_goes_on() {
    expect_success(Agent::Claude, "oversized", "oversized", "after huge line").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_oversized_line_is_dropped_and_the_turn_goes_on() {
    expect_success(Agent::Codex, "oversized", "oversized", "after huge line").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_oversized_line_is_dropped_and_the_turn_goes_on() {
    expect_success(Agent::Acp, "oversized", "oversized", "after huge line").await;
}

// ---- Error result, then a process that does not exit ----

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_error_result_with_slow_exit_fails_in_bounded_time() {
    expect_failure(
        Agent::Claude,
        "error_slow",
        "error_slow",
        Duration::from_secs(20),
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_error_with_slow_exit_fails_in_bounded_time() {
    expect_failure(
        Agent::Codex,
        "error_slow",
        "error_slow",
        Duration::from_secs(20),
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_error_with_slow_exit_fails_in_bounded_time() {
    expect_failure(
        Agent::Acp,
        "error_slow",
        "error_slow",
        Duration::from_secs(20),
    )
    .await;
}

// ---- Permission request, then Stop ----

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_permission_card_then_stop() {
    permission_then_stop(Agent::Claude).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_permission_card_then_stop() {
    permission_then_stop(Agent::Codex).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_permission_card_then_stop() {
    permission_then_stop(Agent::Acp).await;
}

// ---- Steer while running ----

/// Claude and Codex take the steer into the live turn.
async fn steer_delivered(agent: Agent) {
    let c = Chaos::new(agent, "steer");
    c.send("r1", "chaos MODE=steer");
    wait_until("agent working", Duration::from_secs(15), || {
        assistant_text(&c.items(), "r1")
            .contains("working")
            .then_some(())
    })
    .await;
    dispatch(
        &c.rt,
        "steer1",
        OrchestrationCommand::SteerRun {
            thread_id: c.tid.clone(),
            steer_id: "s1".into(),
            text: "use tabs".into(),
            decline_pending_request: false,
        },
    )
    .unwrap();
    let end = c.wait_terminal("r1", Duration::from_secs(20)).await;
    assert!(
        matches!(end, RunState::Completed { .. }),
        "{agent:?}: {end:?}\n{}",
        dump(&c.items())
    );
    assert!(
        assistant_text(&c.items(), "r1").contains("steered: use tabs"),
        "{agent:?}\n{}",
        dump(&c.items())
    );
    assert!(c.rt.store.list_queued_turns(&c.tid).unwrap().is_empty());
    assert_sane(&c.rt, &c.tid).await;
    c.next_message_works("r2").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_steer_reaches_the_live_turn() {
    steer_delivered(Agent::Claude).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_steer_reaches_the_live_turn() {
    steer_delivered(Agent::Codex).await;
}

/// ACP cannot take a steer: it becomes the next turn, runs once the current one ends, and the
/// message shows once.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_steer_becomes_the_next_turn() {
    let c = Chaos::new(Agent::Acp, "steer");
    c.send("r1", "chaos MODE=wait_file");
    wait_until("agent working", Duration::from_secs(15), || {
        assistant_text(&c.items(), "r1")
            .contains("waiting for release")
            .then_some(())
    })
    .await;
    dispatch(
        &c.rt,
        "steer1",
        OrchestrationCommand::SteerRun {
            thread_id: c.tid.clone(),
            steer_id: "s1".into(),
            text: "steered MODE=ok".into(),
            decline_pending_request: false,
        },
    )
    .unwrap();
    wait_until("steer queued", Duration::from_secs(10), || {
        (c.rt.store.list_queued_turns(&c.tid).unwrap().len() == 1).then_some(())
    })
    .await;
    c.release();
    // The queued steer runs as its own turn and completes.
    let run = wait_until("steer turn ran", Duration::from_secs(20), || {
        let s = c.state();
        let run = current_run_id(&s)?.to_string();
        (run != "r1" && matches!(s, RunState::Completed { .. })).then_some(run)
    })
    .await;
    assert!(
        assistant_text(&c.items(), &run).contains("reply ok"),
        "{}",
        dump(&c.items())
    );
    assert!(c.rt.store.list_queued_turns(&c.tid).unwrap().is_empty());
    assert_sane(&c.rt, &c.tid).await;
}

// ---- Message sent while busy: queued, drained after completion ----

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn claude_message_sent_while_busy_is_queued_then_drained() {
    queued_while_busy(Agent::Claude).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn codex_message_sent_while_busy_is_queued_then_drained() {
    queued_while_busy(Agent::Codex).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn acp_message_sent_while_busy_is_queued_then_drained() {
    queued_while_busy(Agent::Acp).await;
}

// ---- Idempotency ----

/// Two sends racing with the same idempotency key (a client retry) make one turn and one message.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn two_quick_sends_with_the_same_key_make_one_turn() {
    for agent in [Agent::Claude, Agent::Codex, Agent::Acp] {
        let c = Chaos::new(agent, "idem");
        let racers: Vec<_> = (0..4)
            .map(|_| {
                let rt = Arc::clone(&c.rt);
                let tid = c.tid.clone();
                tokio::task::spawn_blocking(move || {
                    dispatch(&rt, "same-key", send_turn("r1", &tid, "only once MODE=ok"))
                })
            })
            .collect();
        for r in racers {
            r.await.unwrap().unwrap();
        }
        // The same run under another key is refused, not a second turn.
        let _ = dispatch(
            &c.rt,
            "other-key",
            send_turn("r1", &c.tid, "only once MODE=ok"),
        );
        let end = c.wait_terminal("r1", Duration::from_secs(20)).await;
        assert!(matches!(end, RunState::Completed { .. }), "{end:?}");
        let users = user_texts(&c.items());
        assert_eq!(users, vec!["only once MODE=ok".to_string()], "{agent:?}");
        assert_eq!(assistant_text(&c.items(), "r1"), "reply ok", "{agent:?}");
        assert_sane(&c.rt, &c.tid).await;
    }
}

// ---- Rows of a run the thread is no longer on (B7) ----

/// A row the stopped `run` sends on its way out, as its turn feeder would (ordinal 0).
fn late_row(tid: &str, run: &str, id: &str, text: &str, streaming: bool) -> OrchestrationCommand {
    OrchestrationCommand::ProviderItemUpserted {
        item: TurnItem {
            id: id.into(),
            thread_id: tid.into(),
            run_id: run.into(),
            ordinal: 0,
            created_at_ms: 1,
            updated_at_ms: 2,
            kind: TurnItemKind::AssistantMessage {
                text: text.into(),
                streaming,
            },
        },
    }
}

/// Stop, the next turn starts, then the stopped process sends a new final text and tries to
/// reopen its reply: neither shows under the next turn; closing its own row still works. After
/// "Edit from here" the cut run's rows do not come back either.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn stopped_run_adds_no_row_to_the_next_turn_nor_after_edit_from_here() {
    let c = Chaos::new(Agent::Claude, "late_rows");
    c.send("r1", "chaos MODE=hang_progress");
    wait_until("progress shown", Duration::from_secs(15), || {
        assistant_text(&c.items(), "r1")
            .contains("thinking hard")
            .then_some(())
    })
    .await;
    c.stop("stop1");
    let end = c.wait_terminal("r1", Duration::from_secs(5)).await;
    assert!(matches!(end, RunState::Cancelled { .. }), "{end:?}");
    c.send("r2", "second MODE=wait_file");
    wait_until("next turn working", Duration::from_secs(15), || {
        assistant_text(&c.items(), "r2")
            .contains("waiting for release")
            .then_some(())
    })
    .await;
    let r1_reply = c
        .items()
        .into_iter()
        .find(|i| i.run_id == "r1" && matches!(i.kind, TurnItemKind::AssistantMessage { .. }))
        .expect("r1 reply");

    dispatch(
        &c.rt,
        "late_final",
        late_row(&c.tid, "r1", "itm_late_final", "late final text", false),
    )
    .unwrap();
    dispatch(
        &c.rt,
        "late_reopen",
        late_row(&c.tid, "r1", &r1_reply.id, "thinking hard again", true),
    )
    .unwrap();
    let items = c.items();
    assert!(
        !items.iter().any(|i| i.id == "itm_late_final"),
        "new row of the stopped run\n{}",
        dump(&items)
    );
    assert!(
        !assistant_text(&items, "r1").contains("again"),
        "stopped run reopened its reply\n{}",
        dump(&items)
    );
    dispatch(
        &c.rt,
        "late_close",
        late_row(&c.tid, "r1", &r1_reply.id, "thinking hard, stopped", false),
    )
    .unwrap();
    assert!(
        assistant_text(&c.items(), "r1").contains("stopped"),
        "closing its own row is kept\n{}",
        dump(&c.items())
    );

    c.release();
    let end = c.wait_terminal("r2", Duration::from_secs(20)).await;
    assert!(matches!(end, RunState::Completed { .. }), "{end:?}");
    assert_sane(&c.rt, &c.tid).await;
    // Every r1 row comes before r2's first row.
    let items = c.items();
    let first_r2 = items.iter().find(|i| i.run_id == "r2").unwrap().ordinal;
    assert!(
        items
            .iter()
            .filter(|i| i.run_id == "r1")
            .all(|i| i.ordinal < first_r2),
        "{}",
        dump(&items)
    );

    // "Edit from here" on r2's message: r2's rows go; its process's last rows stay out.
    let r2_reply = items
        .iter()
        .find(|i| i.run_id == "r2" && matches!(i.kind, TurnItemKind::AssistantMessage { .. }))
        .expect("r2 reply")
        .clone();
    dispatch(
        &c.rt,
        "edit_from_here",
        OrchestrationCommand::TruncateThread {
            thread_id: c.tid.clone(),
            from_ordinal: first_r2,
        },
    )
    .unwrap();
    assert!(!c.items().iter().any(|i| i.run_id == "r2"));
    dispatch(
        &c.rt,
        "late_after_cut",
        late_row(&c.tid, "r2", &r2_reply.id, "released", false),
    )
    .unwrap();
    dispatch(
        &c.rt,
        "late_new_after_cut",
        late_row(&c.tid, "r2", "itm_late_r2", "more", false),
    )
    .unwrap();
    assert!(
        !c.items().iter().any(|i| i.run_id == "r2"),
        "cut run's rows came back\n{}",
        dump(&c.items())
    );
    c.next_message_works("r3").await;
}

// ---- Daemon restart mid-turn ----

/// Root folder of `restart_phase_a_daemon`.
const PHASE_A_ROOT: &str = "FONDATION_CHAOS_PHASE_A_ROOT";
const RESTART_TID: &str = "t_restart";

/// Daemon A's process, killed (SIGKILL) and reaped on drop.
struct KillOnDrop(std::process::Child);

impl Drop for KillOnDrop {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Daemon A of `daemon_restart_mid_turn_closes_the_turn_and_drains_the_queue`: its own process
/// (this test binary again, `PHASE_A_ROOT` set), killed by that test mid-turn. Without the
/// variable it does nothing.
#[test]
#[ignore = "daemon A of daemon_restart_mid_turn_closes_the_turn_and_drains_the_queue, run by that test"]
fn restart_phase_a_daemon() {
    let Some(root) = std::env::var_os(PHASE_A_ROOT).map(PathBuf::from) else {
        return;
    };
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let rt = runtime_at(&root);
        create_thread(&rt, &root, RESTART_TID, Agent::Claude);
        dispatch(
            &rt,
            "r1",
            send_turn("r1", RESTART_TID, "long job MODE=perm"),
        )
        .unwrap();
        wait_until("card open", Duration::from_secs(15), || {
            matches!(
                thread_state(&rt, RESTART_TID),
                RunState::AwaitingInput { .. }
            )
            .then_some(())
        })
        .await;
        dispatch(&rt, "q", queue_turn("r_q", RESTART_TID, "queued MODE=ok")).unwrap();
        std::fs::write(root.join("phase_a_ready"), "").unwrap();
        std::future::pending::<()>().await;
    });
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn daemon_restart_mid_turn_closes_the_turn_and_drains_the_queue() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().to_path_buf();
    let log = std::fs::File::create(root.join("phase_a.log")).unwrap();
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "restart_phase_a_daemon",
            "--exact",
            "--ignored",
            "--nocapture",
            "--test-threads=1",
        ])
        .env(PHASE_A_ROOT, &root)
        .stdout(std::process::Stdio::null())
        .stderr(log)
        .spawn()
        .unwrap();
    let mut daemon_a = KillOnDrop(child);
    wait_until("daemon A mid-turn", Duration::from_secs(60), || {
        if let Some(status) = daemon_a.0.try_wait().ok().flatten() {
            let log = std::fs::read_to_string(root.join("phase_a.log")).unwrap_or_default();
            panic!("daemon A exited early ({status}): {log}");
        }
        root.join("phase_a_ready").exists().then_some(())
    })
    .await;
    // Daemon A dies mid-turn, with an open card and a queued message.
    drop(daemon_a);

    // Daemon B on the same data, after the boot recovery `fondationd up` runs. Its agent only
    // answers, so the resumed turn and the queue can run.
    let rt = runtime_at(&root);
    std::fs::write(bin_dir(&root).join("force_ok"), "").unwrap();
    let ended = fondation_remote::boot_recovery::reconcile_interrupted_runs(&rt);
    assert_eq!(ended, 1);

    // The interrupted run ended with a visible reason and its card closed.
    let items_now = items(&rt, RESTART_TID);
    let errors = errors_of(&items_now, "r1");
    assert_eq!(
        errors.len(),
        1,
        "one error row for the cut run\n{}",
        dump(&items_now)
    );
    assert_eq!(
        errors[0].0,
        fondation_remote::boot_recovery::DAEMON_RESTARTED_CODE
    );
    assert!(
        !items_now.iter().any(|i| i.run_id == "r1"
            && matches!(i.kind, TurnItemKind::ApprovalRequest { decision: None, .. })),
        "card of the cut run still open\n{}",
        dump(&items_now)
    );

    // The resumed turn runs, then the queued message: the queue drains on its own.
    let end = wait_terminal(&rt, RESTART_TID, "r_q", Duration::from_secs(30)).await;
    assert!(
        matches!(end, RunState::Completed { .. }),
        "{end:?}\n{}",
        dump(&items(&rt, RESTART_TID))
    );
    assert!(rt.store.list_queued_turns(RESTART_TID).unwrap().is_empty());
    let all = items(&rt, RESTART_TID);
    assert!(
        assistant_text(&all, "r_q").contains("reply ok"),
        "{}",
        dump(&all)
    );
    let users = user_texts(&all);
    assert_eq!(
        users
            .iter()
            .filter(|t| t.as_str() == "queued MODE=ok")
            .count(),
        1,
        "{users:?}"
    );
    assert_eq!(
        users
            .iter()
            .filter(|t| t.as_str() == "long job MODE=perm")
            .count(),
        1,
        "{users:?}"
    );
    assert_sane(&rt, RESTART_TID).await;
}
