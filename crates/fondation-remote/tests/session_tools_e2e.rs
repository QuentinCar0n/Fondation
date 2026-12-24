//! What the session notes promise, the session has: one test for each way a provider gets its
//! servers (Claude Code's `--mcp-config`, Codex's `thread/start` config, ACP's `session/new`, which
//! OpenCode uses too). A fake agent reads the notes and the servers it was given, lists the tools of
//! every server, and sends a picture as a real one would.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode, ThreadMode, TurnItemKind,
};
use fondation_providers::{
    AcpStdioAdapter, ClaudeCliAdapter, CodexAppServerAdapter, ProviderAdapter, ProviderRegistry,
};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::Value;
use tokio::net::TcpListener;

#[path = "../src/test_script.rs"]
mod test_script;
use test_script::write_script;

const THREAD: &str = "thr_tools";

/// Speaks the three protocols just enough for one turn, and writes what it was given to `log`.
const FAKE_AGENT: &str = r#"#!/usr/bin/env python3
import http.client, json, os, sys, urllib.parse
here = os.path.dirname(os.path.abspath(__file__))
def rpc(server, method, params):
    u = urllib.parse.urlparse(server["url"])
    c = http.client.HTTPConnection(u.hostname, u.port, timeout=60)
    h = dict(server["headers"])
    h.update({"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
    c.request("POST", u.path, json.dumps({"jsonrpc": "2.0", "id": 7, "method": method, "params": params}), h)
    r = c.getresponse()
    kind, body = r.getheader("Content-Type"), r.read().decode()
    if "event-stream" in (kind or ""):
        body = [l[5:] for l in body.splitlines() if l.startswith("data:")][-1]
    return json.loads(body)["result"]
def work(notes, servers):
    out = {"notes": notes, "tools": {}}
    for name, server in servers.items():
        if server.get("url"):
            out["tools"][name] = [t["name"] for t in rpc(server, "tools/list", {})["tools"]]
    for name, tools in out["tools"].items():
        if "media_send" in tools:
            out["sent"] = rpc(servers[name], "tools/call", {"name": "media_send", "arguments": {"files": [{"path": "harbour.png", "alt": "The harbour"}]}})
    with open(os.path.join(here, "log.tmp"), "w") as f:
        json.dump(out, f)
    os.rename(os.path.join(here, "log.tmp"), os.path.join(here, "log"))
if "-p" in sys.argv:
    servers, notes = {}, ""
    for a in sys.argv:
        if a.startswith("--mcp-config="):
            servers = json.load(open(a[len("--mcp-config="):]))["mcpServers"]
        if a.startswith("--append-system-prompt="):
            notes = a[len("--append-system-prompt="):]
    work(notes, servers)
    sys.exit(0)
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
notes, servers = "", {}
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    if "id" not in m or "method" not in m:
        continue
    meth, i, p = m["method"], m["id"], m.get("params") or {}
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentCapabilities": {"mcpCapabilities": {"http": True}}}})
    elif meth == "thread/start":
        config = p["config"]
        notes = config.get("developer_instructions", "")
        for k, s in config.items():
            if k.startswith("mcp_servers.") and "url" in s:
                servers[k[len("mcp_servers."):]] = {"url": s["url"], "headers": s.get("http_headers", {})}
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "c9"}}})
    elif meth == "turn/start":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
        work(notes, servers)
        send({"jsonrpc": "2.0", "method": "turn/completed", "params": {}})
    elif meth == "session/new":
        for s in p["mcpServers"]:
            if "url" in s:
                servers[s["name"]] = {"url": s["url"], "headers": {h["name"]: h["value"] for h in s["headers"]}}
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1"}})
    elif meth == "session/prompt":
        text = "\n".join(b.get("text", "") for b in p["prompt"])
        end = "</fondation-session-notes>"
        work(text.split(end)[0] if end in text else "", servers)
        send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "end_turn"}})
    else:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
"#;

/// The header of a PNG: all the daemon reads.
fn png(w: u32, h: u32) -> Vec<u8> {
    let mut b = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".to_vec();
    b.extend(w.to_be_bytes());
    b.extend(h.to_be_bytes());
    b.extend([8, 6, 0, 0, 0, 0, 0, 0, 0]);
    b
}

/// Every `snake_case` word of the notes that is not a name of something else.
fn promised(notes: &str) -> Vec<&str> {
    const OTHER_NAMES: &[&str] = &["artifact_id"];
    notes
        .split(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
        .filter(|w| {
            w.contains('_')
                && w.starts_with(|c: char| c.is_ascii_lowercase())
                && w.ends_with(|c: char| c.is_ascii_lowercase())
                && w.chars().all(|c| c.is_ascii_lowercase() || c == '_')
        })
        .filter(|w| !OTHER_NAMES.contains(w))
        .collect()
}

/// One turn of `agent` in a chat of that mode, then the two rules.
async fn turn(mode: ThreadMode, agent: impl FnOnce(PathBuf) -> Arc<dyn ProviderAdapter>) {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("fake-agent");
    write_script(&bin, FAKE_AGENT);
    let agent = agent(bin);
    let provider = agent.instance_id().to_string();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(agent);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let root = dir.path().join("proj");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(root.join("harbour.png"), png(640, 400)).unwrap();
    let mut commands = vec![
        OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "Soma".into(),
            root_path: root.display().to_string(),
        },
        OrchestrationCommand::CreateThread {
            thread_id: THREAD.into(),
            project_id: "p1".into(),
            title: "Pictures".into(),
            provider_instance_id: provider,
            model_id: None,
            runtime_mode: RuntimeMode::Supervised,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    ];
    if mode == ThreadMode::Coordinator {
        commands.push(OrchestrationCommand::SetThreadMode {
            thread_id: THREAD.into(),
            mode,
        });
    }
    commands.push(OrchestrationCommand::SendTurn {
        sender: None,
        model_options: None,
        thread_id: THREAD.into(),
        run_id: "run_1".into(),
        text: "show me the harbour".into(),
        attachments: vec![],
        model_id: None,
        provider_instance_id: None,
        runtime_mode: None,
        interaction_mode: None,
    });
    for (n, command) in commands.into_iter().enumerate() {
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("k{n}"),
            command,
        })
        .unwrap();
    }
    let log = read_log(&dir.path().join("log")).await;

    let notes = log["notes"].as_str().unwrap();
    let promised = promised(notes);
    for tool in ["html_render", "media_send", "request_secret"] {
        assert!(promised.contains(&tool), "{tool} is not in the notes");
    }
    let offered: Vec<&str> = (log["tools"].as_object().unwrap().values())
        .flat_map(|t| t.as_array().unwrap())
        .map(|t| t.as_str().unwrap())
        .collect();
    let missing: Vec<_> = promised.iter().filter(|t| !offered.contains(t)).collect();
    assert!(missing.is_empty(), "named, not offered: {missing:?}");

    assert_eq!(log["sent"]["isError"], false, "{}", log["sent"]);
    let page = rt.store.get_thread_page(THREAD, None, 100).unwrap();
    let pictures: Vec<_> = (page.items.iter())
        .filter_map(|i| match &i.kind {
            TurnItemKind::Media { media, .. } => Some(media),
            _ => None,
        })
        .flatten()
        .collect();
    assert_eq!(pictures.len(), 1);
    assert_eq!(pictures[0].width, Some(640));
}

async fn read_log(path: &Path) -> Value {
    for _ in 0..600 {
        if path.exists() {
            return serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("the agent wrote nothing");
}

fn claude(bin: PathBuf) -> Arc<dyn ProviderAdapter> {
    Arc::new(ClaudeCliAdapter::new("claude-test", Some(bin)))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn claude_has_the_tools_its_notes_name() {
    turn(ThreadMode::Normal, claude).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_coordinator_has_the_tools_its_notes_name() {
    turn(ThreadMode::Coordinator, claude).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn codex_has_the_tools_its_notes_name() {
    let codex = |bin| Arc::new(CodexAppServerAdapter::new("codex-test", Some(bin))) as _;
    turn(ThreadMode::Normal, codex).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_acp_agent_has_the_tools_its_notes_name() {
    turn(ThreadMode::Normal, |bin| {
        let bin = bin.display().to_string();
        Arc::new(AcpStdioAdapter::new("acp-test", "Fake", bin, vec![]))
    })
    .await;
}
