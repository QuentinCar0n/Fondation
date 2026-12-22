//! The model, effort and account chosen in the composer really reach the CLI. Fake `claude`,
//! `codex` and `opencode` (ACP) binaries record their argv, `CLAUDE_CONFIG_DIR` and every JSON-RPC line; no prompt
//! ever goes to a real provider.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, ProviderInstanceConfig, RuntimeMode, TurnModelOptions};
use fondation_providers::{
    AcpStdioAdapter, ClaudeCliAdapter, CodexAppServerAdapter, ProviderAdapter, ProviderEvent,
    ProviderRegistry, TurnRequest,
};
use serde_json::Value;

const FAKE_CLI: &str = r#"#!/usr/bin/env python3
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
log = open(os.path.join(here, "log"), "a")
def rec(kind, payload):
    log.write(kind + " " + json.dumps(payload) + "\n"); log.flush()
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)" if "claude" in os.path.basename(__file__) else "codex-cli 0.177.4")
    sys.exit(0)
if sys.argv[1:] == ["debug", "models"]:
    sys.stdout.write(open(os.path.join(here, "catalog.json")).read())
    sys.exit(0)
rec("ARGV", sys.argv[1:])
rec("ENV", {"CLAUDE_CONFIG_DIR": os.environ.get("CLAUDE_CONFIG_DIR")})
if "-p" in sys.argv:
    print(json.dumps({"type": "result", "subtype": "success", "result": "ok"}))
    sys.exit(0)
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    rec("IN", m)
    if "id" not in m or "method" not in m:
        continue
    meth, i = m["method"], m["id"]
    if meth == "thread/start":
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "c9"}}})
    elif meth == "turn/start":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
        send({"jsonrpc": "2.0", "method": "turn/completed", "params": {}})
    else:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
"#;

/// Trimmed `codex debug models` output of codex-cli 0.177.4.
const CATALOG: &str = r#"{"models":[
 {"slug":"gpt-6.3-astra","display_name":"GPT-6.3-Astra","visibility":"list","priority":1,"default_reasoning_level":"low",
  "supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"},{"effort":"max"},{"effort":"ultra"}],
  "additional_speed_tiers":["fast"],"service_tiers":[{"id":"priority","name":"Fast"}],"context_window":272000},
 {"slug":"gpt-6-luna","display_name":"GPT-6-Luna","visibility":"list","priority":8,"default_reasoning_level":"medium",
  "supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"},{"effort":"max"}],
  "service_tiers":[{"id":"priority","name":"Fast"}]},
 {"slug":"gpt-x-test","display_name":"GPT X Test","visibility":"list","priority":30,"default_reasoning_level":"medium",
  "supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"}]}
]}"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-routing-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7().simple()
        ));
        std::fs::create_dir_all(&p).unwrap();
        Self(p)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn fake(dir: &Path, name: &str) -> PathBuf {
    let p = dir.join(name);
    std::fs::write(&p, FAKE_CLI).unwrap();
    std::fs::write(dir.join("catalog.json"), CATALOG).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    p
}

fn request(cwd: &Path, model: Option<&str>, opts: TurnModelOptions) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: cwd.to_path_buf(),
        text: "hello".into(),
        model_id: model.map(String::from),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: Some(opts),
        env: vec![],
        lost_session_replay: None,
    }
}

fn effort(e: &str) -> TurnModelOptions {
    TurnModelOptions {
        reasoning_effort: Some(e.into()),
        ..Default::default()
    }
}

/// Runs one turn and returns the records (kind, payload) the fake CLI wrote, then clears them.
async fn turn(dir: &Path, adapter: &dyn ProviderAdapter, req: TurnRequest) -> Vec<(String, Value)> {
    let (tx, _rx) = fondation_providers::event_channel();
    let _ = tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx)).await;
    let log = dir.join("log");
    let out = std::fs::read_to_string(&log)
        .unwrap_or_default()
        .lines()
        .filter_map(|l| {
            let (k, v) = l.split_once(' ')?;
            Some((k.to_string(), serde_json::from_str(v).ok()?))
        })
        .collect();
    let _ = std::fs::remove_file(log);
    out
}

fn argv(records: &[(String, Value)]) -> Vec<String> {
    records
        .iter()
        .find(|(k, _)| k == "ARGV")
        .and_then(|(_, v)| v.as_array().cloned())
        .expect("CLI started")
        .into_iter()
        .filter_map(|a| a.as_str().map(String::from))
        .collect()
}

fn flag(argv: &[String], name: &str) -> Option<String> {
    argv.iter()
        .position(|a| a == name)
        .and_then(|i| argv.get(i + 1))
        .cloned()
}

fn config_dir(records: &[(String, Value)]) -> Option<String> {
    records
        .iter()
        .find(|(k, _)| k == "ENV")
        .and_then(|(_, v)| v["CLAUDE_CONFIG_DIR"].as_str().map(String::from))
}

fn rpc<'a>(records: &'a [(String, Value)], method: &str) -> &'a Value {
    &records
        .iter()
        .find(|(k, v)| k == "IN" && v["method"] == method)
        .expect(method)
        .1
}

#[tokio::test]
async fn claude_default_account_gets_model_effort_and_fast_mode() {
    let dir = TempDir::new();
    let claude = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0, "claude")));
    let opts = TurnModelOptions {
        reasoning_effort: Some("max".into()),
        fast_mode: Some(true),
        thinking: Some(true),
        ..Default::default()
    };
    let r = turn(
        &dir.0,
        &claude,
        request(&dir.0, Some("claude-opus-5-5"), opts),
    )
    .await;
    let a = argv(&r);
    assert_eq!(
        flag(&a, "--model").as_deref(),
        Some("claude-opus-5-5"),
        "{a:?}"
    );
    assert_eq!(flag(&a, "--effort").as_deref(), Some("max"), "{a:?}");
    assert_eq!(
        flag(&a, "--settings").as_deref(),
        Some(r#"{"alwaysThinkingEnabled":true,"fastMode":true}"#),
        "{a:?}"
    );
    // The default account sets no CLAUDE_CONFIG_DIR and drops the daemon's own (the CLI keeps
    // ~/.claude whoever started the daemon).
    assert_eq!(config_dir(&r), None);
}

#[tokio::test]
async fn claude_second_account_runs_with_its_config_dir() {
    let dir = TempDir::new();
    let bin = fake(&dir.0, "claude");
    let reg = ProviderRegistry::default();
    reg.register_from_config(&ProviderInstanceConfig {
        instance_id: "claude-work".into(),
        label: "Claude Work".into(),
        driver_kind: "claude".into(),
        binary_path: Some(bin.display().to_string()),
        args: vec!["CLAUDE_CONFIG_DIR=~/.claude-work".into()],
        default_model: None,
        enabled: true,
        appearance: Default::default(),
    });
    let work = reg.get("claude-work").expect("registered");
    // The picker key `claude-work|claude-sonnet-5-5` reaches the adapter split or whole: same CLI call.
    for model in ["claude-sonnet-5-5", "claude-work|claude-sonnet-5-5"] {
        let r = turn(
            &dir.0,
            work.as_ref(),
            request(&dir.0, Some(model), effort("high")),
        )
        .await;
        let a = argv(&r);
        assert_eq!(
            flag(&a, "--model").as_deref(),
            Some("claude-sonnet-5-5"),
            "{a:?}"
        );
        assert_eq!(flag(&a, "--effort").as_deref(), Some("high"));
        let home = std::env::var("HOME").unwrap();
        assert_eq!(config_dir(&r), Some(format!("{home}/.claude-work")));
    }
}

#[tokio::test]
async fn claude_without_model_uses_the_instance_default_not_the_cli_default() {
    let dir = TempDir::new();
    let claude = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0, "claude")));
    assert_eq!(claude.default_model().as_deref(), Some("claude-opus-5-6"));
    for model in [None, Some("Default"), Some("")] {
        let r = turn(&dir.0, &claude, request(&dir.0, model, effort("medium"))).await;
        assert_eq!(
            flag(&argv(&r), "--model").as_deref(),
            Some("claude-opus-5-6"),
            "{model:?}"
        );
    }
}

#[tokio::test]
async fn claude_display_names_and_aliases_become_slugs() {
    let dir = TempDir::new();
    let claude = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0, "claude")));
    for (sent, want) in [
        ("Claude Opus 5.6", "claude-opus-5-6"),
        ("opus", "claude-opus-5-6"),
        ("Claude Opus 5.5", "claude-opus-5-5"),
        ("Claude Fable 5.2", "claude-fable-5-2"),
        ("haiku-5.5", "claude-haiku-5-5"),
    ] {
        let r = turn(&dir.0, &claude, request(&dir.0, Some(sent), effort("low"))).await;
        assert_eq!(flag(&argv(&r), "--model").as_deref(), Some(want), "{sent}");
    }
}

#[tokio::test]
async fn claude_effort_follows_the_model_profile() {
    let dir = TempDir::new();
    let claude = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0, "claude")));
    let cases = [
        ("claude-opus-5-6", "xhigh", Some("xhigh")),
        ("claude-opus-5-5", "xhigh", Some("xhigh")),
        ("claude-haiku-5-5", "max", Some("max")),
        // Legacy threads: Sonnet 4.6 maps max to high, Opus 4.6 has no xhigh, Haiku 4.5 has no effort.
        ("claude-sonnet-4-6", "max", Some("high")),
        ("claude-opus-4-6", "xhigh", Some("high")),
        ("claude-haiku-4-5", "high", None),
    ];
    for (model, wanted, sent) in cases {
        let r = turn(
            &dir.0,
            &claude,
            request(&dir.0, Some(model), effort(wanted)),
        )
        .await;
        assert_eq!(
            flag(&argv(&r), "--effort").as_deref(),
            sent,
            "{model} {wanted}"
        );
    }
}

#[tokio::test]
async fn codex_gets_model_effort_and_tier_from_its_catalog() {
    let dir = TempDir::new();
    let codex = CodexAppServerAdapter::new("codex-default", Some(fake(&dir.0, "codex")));
    // The health check reads `codex debug models` (the catalog `model/list` serves).
    let (ok, _) = codex.health_check().await;
    assert!(ok);
    let ids: Vec<_> = codex.models().into_iter().map(|m| m.id).collect();
    assert_eq!(ids, vec!["gpt-6.3-astra", "gpt-6-luna", "gpt-x-test"]);
    assert_eq!(codex.default_model().as_deref(), Some("gpt-6.3-astra"));

    let fast_max = TurnModelOptions {
        reasoning_effort: Some("max".into()),
        fast_mode: Some(true),
        ..Default::default()
    };
    let r = turn(
        &dir.0,
        &codex,
        request(&dir.0, Some("gpt-6-luna"), fast_max.clone()),
    )
    .await;
    assert_eq!(rpc(&r, "thread/start")["params"]["model"], "gpt-6-luna");
    let t = rpc(&r, "turn/start");
    assert_eq!(t["params"]["effort"], "max", "GPT-6 models accept max");
    assert_eq!(t["params"]["serviceTier"], "fast");

    // A model without max goes down to xhigh; no model means the catalog default.
    let r = turn(
        &dir.0,
        &codex,
        request(&dir.0, Some("gpt-x-test"), fast_max.clone()),
    )
    .await;
    assert_eq!(rpc(&r, "turn/start")["params"]["effort"], "xhigh");
    let r = turn(&dir.0, &codex, request(&dir.0, None, effort("low"))).await;
    assert_eq!(rpc(&r, "thread/start")["params"]["model"], "gpt-6.3-astra");
    assert_eq!(rpc(&r, "turn/start")["params"]["effort"], "low");
}

/// First Codex turn after a daemon restart, before anything asked for the provider list: the
/// account's catalog (here a ChatGPT account without the manifest default) picks the model, not
/// the bundled manifest (pilot 2026-12-15: "The 'gpt-6.3-astra' model is not supported").
#[tokio::test]
async fn codex_first_turn_without_health_check_uses_the_account_catalog() {
    let dir = TempDir::new();
    let bin = fake(&dir.0, "codex");
    let luna_only = r#"{"models":[{"slug":"gpt-6-luna","display_name":"GPT-6-Luna","visibility":"list",
      "priority":8,"default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low"}]}]}"#;
    std::fs::write(dir.0.join("catalog.json"), luna_only).unwrap();
    let codex = CodexAppServerAdapter::new("codex-default", Some(bin));
    let r = turn(&dir.0, &codex, request(&dir.0, None, effort("low"))).await;
    assert_eq!(rpc(&r, "thread/start")["params"]["model"], "gpt-6-luna");
}

#[test]
fn codex_without_catalog_falls_back_to_the_manifest() {
    let codex = CodexAppServerAdapter::new("codex-x", Some(PathBuf::from("/nonexistent/codex")));
    let ids: Vec<_> = codex.models().into_iter().map(|m| m.id).collect();
    assert!(ids.contains(&"gpt-6.3-astra".to_string()), "{ids:?}");
    assert!(!ids.iter().any(|i| i.starts_with("gpt-5")), "{ids:?}");
    assert_eq!(codex.default_model().as_deref(), Some("gpt-6.3-astra"));
}

/// Fake `opencode acp`: publishes a `model` select in `session/new` (3 choices), then the filtered
/// list in a `config_option_update` (2 choices), as opencode 2.5 does. Records every request.
const FAKE_OPENCODE: &str = r#"#!/usr/bin/env python3
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
log = open(os.path.join(here, "log"), "a")
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def model_opt(choices, current):
    return {"id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": current,
            "options": [{"value": v, "name": n} for v, n in choices]}
ALL = [("azure/gpt-6-sol", "Azure / GPT-6 Sol"), ("azure/kimi-k3", "Azure / Kimi K3"), ("openrouter/glm:free", "OpenRouter / GLM (free)")]
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    log.write("IN " + json.dumps(m) + "\n"); log.flush()
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentCapabilities": {"sessionCapabilities": {"delete": {}}}}})
    elif meth == "session/new":
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1", "configOptions": [model_opt(ALL, "azure/gpt-6-sol")]}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
            "sessionUpdate": "config_option_update", "configOptions": [model_opt(ALL[:2], "azure/gpt-6-sol")]}}})
    elif meth == "session/prompt":
        # Slow start, as opencode reconnecting an MCP server: a title, then a retry notice, then text.
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
            "sessionUpdate": "session_info_update", "title": "hello"}}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
            "sessionUpdate": "session_info_update",
            "_meta": {"opencode/retry": {"attempt": 1, "nextRetryAt": 0, "error": "Request timed out"}}}}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ok"}}}})
        send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "end_turn"}})
    elif i is not None:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
"#;

fn methods(records: &[(String, Value)]) -> Vec<String> {
    records
        .iter()
        .filter(|(k, _)| k == "IN")
        .filter_map(|(_, v)| v["method"].as_str().map(String::from))
        .collect()
}

#[tokio::test]
async fn opencode_publishes_its_models_over_acp_and_the_pick_reaches_the_session() {
    let dir = TempDir::new();
    let bin = dir.0.join("opencode");
    std::fs::write(&bin, FAKE_OPENCODE).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let oc = AcpStdioAdapter::new(
        "opencode-acp",
        "OpenCode (ACP)",
        bin.display().to_string(),
        vec!["acp".into()],
    );
    assert_eq!(
        oc.models()
            .iter()
            .map(|m| m.id.as_str())
            .collect::<Vec<_>>(),
        ["acp-default"],
        "before the probe"
    );

    // Health check = registry probe: initialize, session/new, read the list, delete the session.
    let (ok, _) = oc.health_check().await;
    assert!(ok);
    let models = oc.models();
    let ids: Vec<_> = models.iter().map(|m| m.id.as_str()).collect();
    assert_eq!(
        ids,
        ["azure/gpt-6-sol", "azure/kimi-k3"],
        "the config_option_update list wins"
    );
    // Short name for the picker, upstream provider apart, full id kept for selection.
    assert_eq!(models[1].label, "Kimi K3");
    assert_eq!(models[1].upstream.as_deref(), Some("Azure"));
    assert_eq!(
        oc.model_source().map(|(s, _)| s).as_deref(),
        Some("agent"),
        "listed live by the agent"
    );
    assert_eq!(models[0].agents, ["build", "plan"]);
    assert_eq!(oc.default_model().as_deref(), Some("azure/gpt-6-sol"));
    let log = std::fs::read_to_string(dir.0.join("log")).unwrap_or_default();
    let probe: Vec<(String, Value)> = log
        .lines()
        .filter_map(|l| {
            l.split_once(' ')
                .and_then(|(k, v)| Some((k.to_string(), serde_json::from_str(v).ok()?)))
        })
        .collect();
    let _ = std::fs::remove_file(dir.0.join("log"));
    assert_eq!(
        methods(&probe),
        ["initialize", "session/new", "session/delete"],
        "the probe never prompts"
    );

    // A turn on Kimi with the plan agent: model, then mode, then the prompt.
    let opts = TurnModelOptions {
        agent: Some("plan".into()),
        ..Default::default()
    };
    let r = turn(
        &dir.0,
        &oc,
        request(&dir.0, Some("opencode-acp|azure/kimi-k3"), opts),
    )
    .await;
    assert_eq!(
        methods(&r),
        [
            "initialize",
            "session/new",
            "session/set_config_option",
            "session/set_mode",
            "session/prompt"
        ]
    );
    let set = rpc(&r, "session/set_config_option");
    assert_eq!(set["params"]["sessionId"], "ses_1");
    assert_eq!(set["params"]["configId"], "model");
    assert_eq!(set["params"]["value"], "azure/kimi-k3");

    // The current model and the default pick send no switch.
    for model in [Some("azure/gpt-6-sol"), Some("acp-default"), None] {
        let r = turn(
            &dir.0,
            &oc,
            request(&dir.0, model, TurnModelOptions::default()),
        )
        .await;
        assert_eq!(
            methods(&r),
            ["initialize", "session/new", "session/prompt"],
            "{model:?}"
        );
    }
}

/// A slow ACP agent that streams session updates before its answer is alive: each update is an
/// `AgentActivity` (the first-output watchdog counts it), and an `opencode/retry` notice is a
/// status line that the first answer text clears.
#[tokio::test]
async fn acp_session_updates_are_liveness_and_retry_notices_a_status() {
    let dir = TempDir::new();
    let bin = dir.0.join("opencode");
    std::fs::write(&bin, FAKE_OPENCODE).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let oc = AcpStdioAdapter::new(
        "opencode-acp",
        "OpenCode",
        bin.to_string_lossy().to_string(),
        vec!["acp".into()],
    );
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(
        Duration::from_secs(20),
        oc.run_turn(request(&dir.0, None, TurnModelOptions::default()), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn ok");
    let mut kinds = Vec::new();
    while let Ok(ev) = rx.try_recv() {
        kinds.push(match ev {
            ProviderEvent::AgentActivity { .. } => "activity".to_string(),
            ProviderEvent::ExtensionStatus { key, text, .. } => format!("status {key}={text}"),
            ProviderEvent::ItemUpserted(_) => "item".into(),
            ProviderEvent::TurnCompleted { .. } => "completed".into(),
            _ => "other".into(),
        });
    }
    let first_item = kinds
        .iter()
        .position(|k| k == "item")
        .expect("an answer item");
    let before = &kinds[..first_item];
    assert!(
        before.iter().filter(|k| k.as_str() == "activity").count() >= 2,
        "{kinds:?}"
    );
    assert!(
        before
            .iter()
            .any(|k| k == "status acp-retry=OpenCode is retrying: Request timed out, attempt 1"),
        "{kinds:?}"
    );
    assert!(
        kinds.contains(&"status acp-retry=".to_string()),
        "the answer clears the notice: {kinds:?}"
    );
    assert_eq!(kinds.last().map(String::as_str), Some("completed"));
}
