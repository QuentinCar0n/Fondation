//! What the extraction reads, and what it says when it cannot (#15).

use std::path::Path;
use std::sync::Arc;

use fondation_memory::{ListFilter, Status};
use fondation_protocol::{TurnItem, TurnItemKind};
use parking_lot::Mutex;
use serde_json::json;

use super::extract_tests::{answer, fake, item, runtime, target, user};
use super::{api, extract, shared};
use crate::thread_titles::{GenCommand, Runner};

fn turn(n: u64, said: &str) -> [TurnItem; 2] {
    let run = format!("r{n}");
    [
        user(&run, n * 10, said),
        answer(
            &run,
            n * 10 + 1,
            "Done, I changed the files and ran the tests.",
        ),
    ]
}

fn onepass(run: &str, n: u64) -> TurnItem {
    item(
        run,
        n,
        TurnItemKind::DynamicTool {
            name: "fill_template".into(),
            summary: String::new(),
            status: "completed".into(),
            server: Some("onepass".into()),
            app_html: None,
        },
    )
}

#[tokio::test]
async fn every_turn_since_the_last_pass_is_read_once() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let seen: Arc<Mutex<Vec<GenCommand>>> = Arc::default();
    let mut items: Vec<TurnItem> = turn(1, "We use pnpm in this project now.").into();
    let pass = |items: Vec<TurnItem>| {
        let (rt, seen) = (Arc::clone(&rt), Arc::clone(&seen));
        async move {
            let run = fake("[]", Arc::clone(&seen));
            extract::run_on(&rt, &run, &[target()], "thr_x", &items)
                .await
                .unwrap();
            seen.lock().last().map(|c| c.stdin.clone()).unwrap()
        }
    };
    assert!(pass(items.clone()).await.contains("pnpm"));
    items.extend(turn(2, "The staging port is 4100, use it."));
    let mut secret: Vec<TurnItem> = turn(3, "Fill the env file with OnePass please.").into();
    secret.push(onepass("r3", 32));
    items.extend(secret);
    items.extend(turn(4, "Thanks, fix the typo in the title too."));
    let prompt = pass(items.clone()).await;
    assert!(prompt.contains("4100"), "{prompt}");
    assert!(prompt.contains("fix the typo"), "{prompt}");
    assert!(!prompt.contains("pnpm"), "read before: {prompt}");
    assert!(!prompt.contains("env file"), "a OnePass turn: {prompt}");
    pass(items).await;
    assert_eq!(seen.lock().len(), 2, "nothing new, no call");
}

fn broken() -> Runner {
    Arc::new(|_| Box::pin(async { Err("usage limit reached".to_string()) }))
}

async fn learning(dir: &Path) -> (Arc<crate::FondationRuntime>, axum::Router) {
    let rt = runtime(dir);
    let app = api::router(Arc::clone(&rt));
    (rt, app)
}

#[tokio::test]
async fn a_failed_pass_is_shown_and_its_turn_is_read_later() {
    let dir = tempfile::tempdir().unwrap();
    let (rt, app) = learning(dir.path()).await;
    let state = || async {
        super::tests::call(&app, "GET", "/api/memories/config", None)
            .await
            .1["learning"]
            .clone()
    };
    assert_eq!(state().await, json!(null));
    let items: Vec<TurnItem> = turn(1, "We use pnpm in this project now.").into();
    let failed = extract::run_on(&rt, &broken(), &[target()], "thr_x", &items).await;
    assert!(failed.is_err());
    let s = state().await;
    assert_eq!(s["reason"], "usage limit reached", "{s}");
    assert!(s["failedAt"].as_i64().unwrap() > 0);
    let seen: Arc<Mutex<Vec<GenCommand>>> = Arc::default();
    let run = fake("[]", Arc::clone(&seen));
    extract::run_on(&rt, &run, &[target()], "thr_x", &items)
        .await
        .unwrap();
    assert!(seen.lock()[0].stdin.contains("pnpm"), "read again");
    assert_eq!(state().await, json!(null));
}

#[tokio::test]
async fn the_model_sees_the_declined_memories_close_to_the_turn() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    let decline = |text: &str| {
        let op = json!({ "op": "add", "scope": "user", "text": text });
        extract::apply(&c, "thr_x", None, &[op]);
        let f = ListFilter {
            status: Some(Status::Pending),
            ..Default::default()
        };
        for m in c.store.list(&f).unwrap() {
            c.store.reject(&m.id, crate::now_ms()).unwrap();
        }
    };
    decline("The user likes short answers.");
    for n in 0..15 {
        decline(&format!("Colour number {n} is blue."));
    }
    let known = extract::known_memories(&c, "Please give short answers.", vec!["user".into()]);
    assert!(known.iter().any(|m| m.text.contains("short answers")));
    assert!(known.len() <= 10);
}

#[tokio::test]
async fn the_orders_of_an_agent_or_an_automation_teach_nothing() {
    use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    super::inject_tests::thread(&rt, dir.path(), "prj_a", "thr_mine");
    for origin in ["delegate", "automation"] {
        let tid = format!("thr_{origin}");
        rt.dispatch(CommandEnvelope {
            idempotency_key: tid.clone(),
            command: OrchestrationCommand::CreateThread {
                thread_id: tid,
                project_id: "prj_a".into(),
                title: "t".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: Some("thr_mine".into()),
                link_origin: Some(origin.into()),
                is_side_chat: false,
            },
        })
        .unwrap();
    }
    let seen: Arc<Mutex<Vec<GenCommand>>> = Arc::default();
    let run = fake("[]", Arc::clone(&seen));
    for (tid, calls) in [("thr_mine", 1), ("thr_delegate", 1), ("thr_automation", 1)] {
        super::audience_tests::says(&rt, tid, "Remember to use only the staging database.");
        extract::run_pass(&rt, &run, &[target()], tid)
            .await
            .unwrap();
        assert_eq!(seen.lock().len(), calls, "{tid}");
    }
    let args = json!({ "text": "Use the staging database.", "subject": "database" });
    let said = super::tools::run(&rt, "thr_automation", "memory_remember", &args).unwrap();
    assert!(said.contains("approval"), "{said}");
}

#[tokio::test]
async fn an_agent_without_a_small_model_tries_every_account_until_one_answers() {
    let dir = tempfile::tempdir().unwrap();
    let (rt, app) = learning(dir.path()).await;
    // Its agent cannot read the turns itself, so the enabled accounts do.
    super::inject_tests::thread(&rt, dir.path(), "prj_a", "thr_agent");
    for id in ["claude_one", "claude_two"] {
        let account = json!({ "instance_id": id, "label": id, "driver_kind": "claude",
            "binary_path": format!("/nowhere/{id}"), "enabled": true });
        let account = serde_json::from_value(account).unwrap();
        rt.store.upsert_provider_config(&account, 1).unwrap();
    }
    let targets = extract::targets_for(&rt, "thr_agent");
    let asked: Vec<&str> = targets.iter().map(|t| t.instance_id.as_str()).collect();
    assert_eq!(asked, ["claude_one", "claude_two"]);

    let items: Vec<TurnItem> = turn(1, "We use pnpm in this project now.").into();
    let all_fail = extract::run_on(&rt, &broken(), &targets, "thr_agent", &items).await;
    let reason = all_fail.unwrap_err();
    assert!(
        reason.contains("claude_one: usage limit reached"),
        "{reason}"
    );
    assert!(
        reason.contains("claude_two: usage limit reached"),
        "{reason}"
    );

    let op = json!([{ "op": "add", "scope": "user", "text": "The project uses pnpm." }]);
    let works = fake(&op.to_string(), Arc::default());
    let second: Runner = Arc::new(move |cmd: GenCommand| {
        if cmd.program.contains("claude_one") {
            return Box::pin(async { Err("usage limit reached".to_string()) });
        }
        works(cmd)
    });
    let kept = extract::run_on(&rt, &second, &targets, "thr_agent", &items).await;
    assert_eq!(kept, Ok(1));
    let config = super::tests::call(&app, "GET", "/api/memories/config", None).await;
    assert_eq!(config.1["learning"], json!(null), "one answered");
}
