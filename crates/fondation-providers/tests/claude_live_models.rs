//! The Claude model picker follows what the CLI offers to the account: a fake `claude` answers
//! the `initialize` control request with its model list (no turn, no token). It never reaches a
//! real account.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use fondation_protocol::{InteractionMode, RuntimeMode, TurnModelOptions};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, TurnRequest};

/// `mode` file next to the script: `ok` (default), `hang`, `exit`, `garbage`. `answer.json` is
/// the `response.response` object it sends back.
const FAKE: &str = r#"#!/usr/bin/env python3
import json, os, sys, time
here = os.path.dirname(os.path.abspath(__file__))
if sys.argv[1:] == ["--version"]:
    print("2.1.348 (Claude Code)")
    sys.exit(0)
with open(os.path.join(here, "log"), "a") as log:
    log.write(json.dumps({"argv": sys.argv[1:], "config": os.environ.get("CLAUDE_CONFIG_DIR")}) + "\n")
if "-p" in sys.argv:
    model = sys.argv[sys.argv.index("--model") + 1] if "--model" in sys.argv else ""
    refused = open(os.path.join(here, "refuse")).read().split() if os.path.exists(os.path.join(here, "refuse")) else []
    if model in refused:
        # As the CLI does: the error text as an assistant message, then an error result.
        text = "There's an issue with the selected model (%s). It may not exist or you may not have access to it. Run --model to pick a different model." % model
        print(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": text}]}}))
        print(json.dumps({"type": "result", "subtype": "success", "is_error": True, "result": text}))
        sys.exit(1)
    print(json.dumps({"type": "result", "subtype": "success", "result": "ok"}))
    sys.exit(0)
mode = open(os.path.join(here, "mode")).read().strip() if os.path.exists(os.path.join(here, "mode")) else "ok"
if mode == "exit":
    sys.exit(3)
if mode == "hang":
    time.sleep(60)
    sys.exit(0)
for line in sys.stdin:
    m = json.loads(line)
    if mode == "garbage":
        print("not json at all"); print(json.dumps({"type": "control_response", "response": {"subtype": "error"}}))
        sys.stdout.flush()
        time.sleep(60)
    print(json.dumps({"type": "system", "subtype": "noise"}))
    answer = json.load(open(os.path.join(here, "answer.json")))
    print(json.dumps({"type": "control_response", "response": {"subtype": "success", "request_id": m["request_id"], "response": answer}}))
    sys.stdout.flush()
    time.sleep(60)
"#;

/// The account has a model newer than the manifest (Opus 5.7) and no Opus 5.6 yet.
const NEWER: &str = r#"{"models":[
 {"value":"default","resolvedModel":"claude-opus-5-7","displayName":"Default (recommended)","description":"Use the default model (currently Opus 5.7) · $4/$20 per Mtok","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"],"supportsFastMode":true},
 {"value":"opus","resolvedModel":"claude-opus-5-7","displayName":"Opus","description":"Opus 5.7 · For complex work and everyday tasks · $4/$20 per Mtok","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max","ultra"],"supportsFastMode":true},
 {"value":"opus[1m]","resolvedModel":"claude-opus-5-7[1m]","displayName":"Opus (1M context)","description":"Opus 5.7 with 1M context","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"],"supportsFastMode":true},
 {"value":"sonnet","resolvedModel":"claude-sonnet-5-5","displayName":"Sonnet","description":"Sonnet 5.5 · Fast and capable","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
 {"value":"haiku","resolvedModel":"claude-haiku-5-5-20261007","displayName":"Haiku","description":"Haiku 5.5 · Fastest","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]}
]}"#;

/// The account's list holds the manifest default (Opus 5.6); its own default is Opus 5.5.
const CURRENT: &str = r#"{"models":[
 {"value":"default","resolvedModel":"claude-opus-5-5","description":"Use the default model (currently Opus 5.5)"},
 {"value":"opus","resolvedModel":"claude-opus-5-6","description":"Opus 5.6 · For complex work"},
 {"value":"sonnet","resolvedModel":"claude-sonnet-5-5","description":"Sonnet 5.5 · Fast"}
]}"#;

/// Probe time limit in these tests: long enough for a Python start on a loaded machine, far
/// below the fake's 60 s hang.
const PROBE_TIMEOUT: Duration = Duration::from_secs(8);

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-live-{}-{}",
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

fn fake(dir: &Path, answer: &str) -> PathBuf {
    let p = dir.join("claude");
    std::fs::write(&p, FAKE).unwrap();
    std::fs::write(dir.join("answer.json"), answer).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    p
}

fn adapter(dir: &Path, answer: &str) -> ClaudeCliAdapter {
    ClaudeCliAdapter::new("claude-test", Some(fake(dir, answer)))
        .with_config_dir_from_args(&[format!("CLAUDE_CONFIG_DIR={}", dir.join("cfg").display())])
        .with_model_probe_timeout(PROBE_TIMEOUT)
}

fn ids(a: &ClaudeCliAdapter) -> Vec<String> {
    a.models().into_iter().map(|m| m.id).collect()
}

fn request(cwd: &Path, model: Option<&str>, effort: &str) -> TurnRequest {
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
        model_options: Some(TurnModelOptions {
            reasoning_effort: Some(effort.into()),
            ..Default::default()
        }),
        env: vec![],
        lost_session_replay: None,
    }
}

/// argv of the last `-p` run recorded by the fake.
async fn turn_argv(dir: &Path, a: &ClaudeCliAdapter, req: TurnRequest) -> Vec<String> {
    let (tx, mut rx) = tokio::sync::mpsc::channel(64);
    let _ = tokio::time::timeout(Duration::from_secs(20), a.run_turn(req, tx)).await;
    while rx.try_recv().is_ok() {}
    let log = std::fs::read_to_string(dir.join("log")).unwrap();
    let last = log
        .lines()
        .map(|l| serde_json::from_str::<serde_json::Value>(l).unwrap())
        .rfind(|v| v["argv"].as_array().unwrap().iter().any(|x| x == "-p"))
        .unwrap();
    last["argv"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| x.as_str().unwrap().to_string())
        .collect()
}

fn flag(argv: &[String], name: &str) -> Option<String> {
    argv.iter()
        .position(|a| a == name)
        .and_then(|i| argv.get(i + 1).cloned())
}

#[tokio::test]
async fn a_newer_model_of_the_account_shows_with_its_label_efforts_and_fast() {
    let dir = TempDir::new();
    let a = adapter(&dir.0, NEWER);
    // Before any probe: the manifest alone, its default.
    assert!(!ids(&a).contains(&"claude-opus-5-7".to_string()));
    assert_eq!(a.default_model().as_deref(), Some("claude-opus-5-6"));
    a.refresh_models().await;

    let models = a.models();
    let list = ids(&a);
    assert_eq!(list[0], "claude-opus-5-7", "{list:?}");
    let opus = &models[0];
    assert_eq!(opus.label, "Claude Opus 5.7");
    assert_eq!(opus.efforts, vec!["low", "medium", "high", "xhigh", "max"]);
    assert_eq!(opus.default_effort.as_deref(), Some("medium"));
    assert!(opus.supports_fast_mode);
    assert_eq!(opus.context_window, 1_000_000);
    // Known slugs keep the manifest's description; the date suffix goes.
    let haiku = models.iter().find(|m| m.id == "claude-haiku-5-5").unwrap();
    assert_eq!(haiku.label, "Claude Haiku 5.5");
    // Manifest models the CLI does not list stay, after the live ones; no duplicate.
    for want in ["claude-opus-5-6", "claude-opus-5-5", "claude-fable-5-2"] {
        assert!(list.contains(&want.to_string()), "{want} {list:?}");
    }
    let mut dedup = list.clone();
    dedup.sort();
    dedup.dedup();
    assert_eq!(dedup.len(), list.len(), "{list:?}");
    assert!(
        list.iter()
            .all(|m| !m.contains('[') && !m.ends_with("20261007"))
    );
    assert_eq!(a.model_source().map(|(s, _)| s).as_deref(), Some("agent"));

    // The CLI runs models it does not list: the manifest default stays.
    assert_eq!(a.default_model().as_deref(), Some("claude-opus-5-6"));
    let argv = turn_argv(&dir.0, &a, request(&dir.0, None, "medium")).await;
    assert_eq!(flag(&argv, "--model").as_deref(), Some("claude-opus-5-6"));
    // The new model works end to end: its effort reaches the CLI.
    let argv = turn_argv(
        &dir.0,
        &a,
        request(&dir.0, Some("claude-opus-5-7"), "xhigh"),
    )
    .await;
    assert_eq!(flag(&argv, "--model").as_deref(), Some("claude-opus-5-7"));
    assert_eq!(flag(&argv, "--effort").as_deref(), Some("xhigh"));
    // An existing thread keeps its model.
    let argv = turn_argv(&dir.0, &a, request(&dir.0, Some("claude-opus-5-5"), "high")).await;
    assert_eq!(flag(&argv, "--model").as_deref(), Some("claude-opus-5-5"));
}

#[tokio::test]
async fn the_manifest_default_stays_when_the_account_has_it() {
    let dir = TempDir::new();
    let a = adapter(&dir.0, CURRENT);
    a.refresh_models().await;
    assert_eq!(a.default_model().as_deref(), Some("claude-opus-5-6"));
    let list = ids(&a);
    assert_eq!(
        &list[..3],
        ["claude-opus-5-5", "claude-opus-5-6", "claude-sonnet-5-5"]
    );
    let opus = a
        .models()
        .into_iter()
        .find(|m| m.id == "claude-opus-5-6")
        .unwrap();
    assert_eq!(opus.label, "Claude Opus 5.6");
}

#[tokio::test]
async fn a_cli_that_hangs_exits_or_prints_garbage_keeps_the_last_list() {
    let dir = TempDir::new();
    let a = adapter(&dir.0, NEWER);
    a.refresh_models().await;
    let good = ids(&a);
    assert_eq!(good[0], "claude-opus-5-7");
    for mode in ["hang", "exit", "garbage"] {
        std::fs::write(dir.0.join("mode"), mode).unwrap();
        let t = Instant::now();
        a.refresh_models().await;
        assert!(
            t.elapsed() < PROBE_TIMEOUT + Duration::from_secs(5),
            "{mode}: {:?}",
            t.elapsed()
        );
        assert_eq!(ids(&a), good, "{mode}");
    }
}

#[tokio::test]
async fn a_cli_that_never_answers_leaves_the_manifest_list() {
    let dir = TempDir::new();
    let a = adapter(&dir.0, NEWER);
    std::fs::write(dir.0.join("mode"), "hang").unwrap();
    let t = Instant::now();
    a.refresh_models().await;
    assert!(t.elapsed() < PROBE_TIMEOUT + Duration::from_secs(5));
    assert!(!ids(&a).contains(&"claude-opus-5-7".to_string()));
    assert_eq!(a.default_model().as_deref(), Some("claude-opus-5-6"));
    assert_eq!(a.model_source(), None);
}

#[tokio::test]
async fn the_probe_runs_with_the_instance_account_and_without_settings() {
    let dir = TempDir::new();
    let a = adapter(&dir.0, NEWER);
    a.refresh_models().await;
    let log = std::fs::read_to_string(dir.0.join("log")).unwrap();
    let v: serde_json::Value = serde_json::from_str(log.lines().next().unwrap()).unwrap();
    assert_eq!(v["config"], dir.0.join("cfg").display().to_string());
    let argv: Vec<&str> = v["argv"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| x.as_str().unwrap())
        .collect();
    assert!(argv.contains(&"--input-format") && argv.contains(&"--strict-mcp-config"));
    assert!(!argv.contains(&"-p"), "no turn: {argv:?}");
}

#[tokio::test]
async fn a_health_check_reads_the_list_behind_it_without_waiting() {
    let dir = TempDir::new();
    let a = adapter(&dir.0, NEWER);
    let t = Instant::now();
    let (ok, version) = a.health_check().await;
    assert!(ok, "{version:?}");
    // Only `--version` is awaited; the probe runs behind (the fake keeps it open 60 s).
    assert!(t.elapsed() < PROBE_TIMEOUT, "{:?}", t.elapsed());
    let deadline = Instant::now() + PROBE_TIMEOUT + Duration::from_secs(5);
    while !ids(&a).contains(&"claude-opus-5-7".to_string()) {
        assert!(Instant::now() < deadline, "live list never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    // A second status call inside the TTL does not start another probe.
    let probes = || {
        std::fs::read_to_string(dir.0.join("log"))
            .unwrap()
            .lines()
            .count()
    };
    let before = probes();
    a.health_check().await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(probes(), before);
}

/// Events of one turn, and the `--model` of every `-p` run it started.
async fn run(
    dir: &Path,
    a: &ClaudeCliAdapter,
    req: TurnRequest,
) -> (Vec<fondation_providers::ProviderEvent>, Vec<Option<String>>) {
    let before = std::fs::read_to_string(dir.join("log"))
        .unwrap_or_default()
        .lines()
        .count();
    let (tx, mut rx) = tokio::sync::mpsc::channel(256);
    tokio::time::timeout(Duration::from_secs(30), a.run_turn(req, tx))
        .await
        .unwrap()
        .unwrap();
    let mut events = Vec::new();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    let models = std::fs::read_to_string(dir.join("log"))
        .unwrap()
        .lines()
        .skip(before)
        .map(|l| serde_json::from_str::<serde_json::Value>(l).unwrap())
        .filter(|v| v["argv"].as_array().unwrap().iter().any(|x| x == "-p"))
        .map(|v| {
            let argv: Vec<String> = v["argv"]
                .as_array()
                .unwrap()
                .iter()
                .map(|x| x.as_str().unwrap().to_string())
                .collect();
            flag(&argv, "--model")
        })
        .collect();
    (events, models)
}

fn notices(events: &[fondation_providers::ProviderEvent]) -> Vec<String> {
    use fondation_protocol::TurnItemKind;
    events
        .iter()
        .filter_map(|e| match e {
            fondation_providers::ProviderEvent::ItemUpserted(i) => match &i.kind {
                TurnItemKind::SystemNotice { message, .. } => Some(message.clone()),
                _ => None,
            },
            _ => None,
        })
        .collect()
}

fn assistant_texts(events: &[fondation_providers::ProviderEvent]) -> Vec<String> {
    use fondation_protocol::TurnItemKind;
    events
        .iter()
        .filter_map(|e| match e {
            fondation_providers::ProviderEvent::ItemUpserted(i) => match &i.kind {
                TurnItemKind::AssistantMessage { text, .. } => Some(text.clone()),
                _ => None,
            },
            _ => None,
        })
        .collect()
}

fn completed(events: &[fondation_providers::ProviderEvent]) -> bool {
    events
        .iter()
        .any(|e| matches!(e, fondation_providers::ProviderEvent::TurnCompleted { .. }))
}

fn failed_code(events: &[fondation_providers::ProviderEvent]) -> Option<String> {
    events.iter().find_map(|e| match e {
        fondation_providers::ProviderEvent::TurnFailed { code, .. } => Some(code.clone()),
        _ => None,
    })
}

#[tokio::test]
async fn a_refused_default_runs_once_on_the_fallback_and_becomes_it() {
    let dir = TempDir::new();
    let a = adapter(&dir.0, CURRENT);
    std::fs::write(dir.0.join("refuse"), "claude-opus-5-6").unwrap();
    assert_eq!(a.default_model().as_deref(), Some("claude-opus-5-6"));

    let (events, models) = run(&dir.0, &a, request(&dir.0, None, "high")).await;
    assert_eq!(
        models,
        vec![
            Some("claude-opus-5-6".to_string()),
            Some("claude-opus-5-5".to_string())
        ]
    );
    assert!(completed(&events), "{events:?}");
    assert_eq!(failed_code(&events), None);
    let n = notices(&events);
    assert_eq!(n.len(), 1, "{n:?}");
    assert!(
        n[0].contains("claude-opus-5-6") && n[0].contains("claude-opus-5-5"),
        "{n:?}"
    );
    // The CLI's error text is not a reply.
    assert!(
        assistant_texts(&events)
            .iter()
            .all(|t| !t.contains("issue with the selected model")),
        "{events:?}"
    );
    assert_eq!(a.default_model().as_deref(), Some("claude-opus-5-5"));

    // A thread that asks for the refused model explicitly tries it once more; access arrives.
    std::fs::remove_file(dir.0.join("refuse")).unwrap();
    let (events, models) = run(&dir.0, &a, request(&dir.0, Some("claude-opus-5-6"), "high")).await;
    assert_eq!(models, vec![Some("claude-opus-5-6".to_string())]);
    assert!(completed(&events));
    assert!(notices(&events).is_empty());
    assert_eq!(a.default_model().as_deref(), Some("claude-opus-5-6"));
}

#[tokio::test]
async fn the_live_list_default_is_the_fallback_and_a_refresh_clears_a_refusal() {
    let dir = TempDir::new();
    // The account's list has Opus 5.7 as its own default and no Opus 5.6.
    let a = adapter(&dir.0, NEWER);
    a.refresh_models().await;
    std::fs::write(dir.0.join("refuse"), "claude-opus-5-6").unwrap();
    let (events, models) = run(&dir.0, &a, request(&dir.0, None, "high")).await;
    assert_eq!(models[1].as_deref(), Some("claude-opus-5-7"));
    assert!(completed(&events));
    assert_eq!(a.default_model().as_deref(), Some("claude-opus-5-7"));
    // The list names Opus 5.6 now: the refusal goes.
    std::fs::write(dir.0.join("answer.json"), CURRENT).unwrap();
    std::fs::remove_file(dir.0.join("refuse")).unwrap();
    a.refresh_models().await;
    assert_eq!(a.default_model().as_deref(), Some("claude-opus-5-6"));
}

#[tokio::test]
async fn a_second_refusal_fails_as_model_not_found_without_a_loop() {
    let dir = TempDir::new();
    let a = adapter(&dir.0, CURRENT);
    std::fs::write(dir.0.join("refuse"), "claude-opus-5-6 claude-opus-5-5").unwrap();
    let (events, models) = run(&dir.0, &a, request(&dir.0, None, "high")).await;
    assert_eq!(models.len(), 2, "{models:?}");
    assert!(!completed(&events));
    assert_eq!(failed_code(&events).as_deref(), Some("model_not_found"));
    assert_eq!(notices(&events).len(), 1);
    // No model of the family left: the default stays the configured one, the turn fails as today.
    let (events, models) = run(&dir.0, &a, request(&dir.0, None, "high")).await;
    assert_eq!(models, vec![Some("claude-opus-5-6".to_string())]);
    assert_eq!(failed_code(&events).as_deref(), Some("model_not_found"));
    assert!(notices(&events).is_empty());
}
