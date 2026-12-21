//! A Codex account instance runs `codex` with its own `CODEX_HOME`; the default instance sets
//! none. A fake `codex` records its environment; nothing reaches a real provider.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, ProviderInstanceConfig, RuntimeMode};
use fondation_providers::{ProviderAdapter, ProviderRegistry, TurnRequest, codex_home_from_args};

const FAKE_CODEX: &str = r#"#!/usr/bin/env python3
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
if sys.argv[1:] == ["--version"]:
    print("codex-cli 0.177.4"); sys.exit(0)
if sys.argv[1:] == ["debug", "models"]:
    print('{"models":[]}'); sys.exit(0)
with open(os.path.join(here, "env"), "w") as f:
    json.dump({"CODEX_HOME": os.environ.get("CODEX_HOME")}, f)
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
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

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-codex-home-{}-{}",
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

fn fake(dir: &Path) -> PathBuf {
    let p = dir.join("codex");
    std::fs::write(&p, FAKE_CODEX).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    p
}

fn config(id: &str, bin: &Path, args: Vec<String>) -> ProviderInstanceConfig {
    ProviderInstanceConfig {
        instance_id: id.into(),
        label: id.into(),
        driver_kind: "codex".into(),
        binary_path: Some(bin.display().to_string()),
        args,
        default_model: None,
        enabled: true,
        appearance: Default::default(),
    }
}

/// Runs one turn and returns the `CODEX_HOME` the fake CLI saw.
async fn recorded_home(dir: &Path, adapter: &dyn ProviderAdapter) -> Option<String> {
    let (tx, _rx) = fondation_providers::event_channel();
    let req = TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "hello".into(),
        model_id: None,
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
    };
    let _ = tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx)).await;
    let raw = std::fs::read_to_string(dir.join("env")).expect("codex started");
    let v: serde_json::Value = serde_json::from_str(&raw).unwrap();
    v["CODEX_HOME"].as_str().map(String::from)
}

#[tokio::test]
async fn codex_account_runs_with_its_home() {
    let dir = TempDir::new();
    let bin = fake(&dir.0);
    let home = dir.0.join("acct");
    let reg = ProviderRegistry::default();
    reg.register_from_config(&config(
        "acc_w",
        &bin,
        vec![format!("CODEX_HOME={}", home.display())],
    ));
    let a = reg.get("acc_w").expect("registered");
    assert_eq!(
        recorded_home(&dir.0, a.as_ref()).await,
        Some(home.display().to_string())
    );
    let status = reg
        .list_statuses()
        .await
        .into_iter()
        .find(|s| s.instance_id == "acc_w")
        .unwrap();
    assert_eq!(status.config_dir, Some(home.display().to_string()));
}

#[tokio::test]
async fn default_codex_instance_sets_no_home() {
    // The test process may itself run under a CODEX_HOME: the default instance inherits it.
    let inherited = std::env::var("CODEX_HOME").ok();
    let dir = TempDir::new();
    let bin = fake(&dir.0);
    let reg = ProviderRegistry::default();
    reg.register_from_config(&config("codex-default", &bin, vec![]));
    let a = reg.get("codex-default").expect("registered");
    assert_eq!(recorded_home(&dir.0, a.as_ref()).await, inherited);
    let status = reg
        .list_statuses()
        .await
        .into_iter()
        .find(|s| s.instance_id == "codex-default")
        .unwrap();
    assert_eq!(status.config_dir.as_deref(), Some("~/.codex"));
}

#[test]
fn codex_home_from_args_expands_and_ignores_empty() {
    assert_eq!(codex_home_from_args(&["CODEX_HOME=".into()]), None);
    assert_eq!(codex_home_from_args(&["--x".into()]), None);
    assert!(
        codex_home_from_args(&["CODEX_HOME=~/.codex-work".into()])
            .unwrap()
            .ends_with(".codex-work")
    );
    assert_eq!(
        codex_home_from_args(&["CODEX_HOME=/a/b".into()]),
        Some(PathBuf::from("/a/b"))
    );
}
