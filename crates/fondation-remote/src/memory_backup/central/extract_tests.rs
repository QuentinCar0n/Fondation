//! Extraction into Pending, with a fake model.

use std::path::Path;
use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_memory::{Kind, ListFilter, NewMemory, Status};
use fondation_protocol::{TurnItem, TurnItemKind};
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;
use parking_lot::Mutex;

use super::{extract, shared};
use crate::FondationRuntime;
use crate::thread_titles::{Driver, GenCommand, Runner, Target};

pub(super) fn runtime(dir: &Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
}

pub(super) fn item(run: &str, n: u64, kind: TurnItemKind) -> TurnItem {
    TurnItem {
        id: format!("itm_{n}"),
        thread_id: "thr_x".into(),
        run_id: run.into(),
        ordinal: n,
        created_at_ms: 0,
        updated_at_ms: 0,
        kind,
    }
}

pub(super) fn user(run: &str, n: u64, text: &str) -> TurnItem {
    item(
        run,
        n,
        TurnItemKind::UserMessage {
            text: text.into(),
            attachments: vec![],
            is_steer: false,
            sender: None,
        },
    )
}

pub(super) fn answer(run: &str, n: u64, text: &str) -> TurnItem {
    item(
        run,
        n,
        TurnItemKind::AssistantMessage {
            text: text.into(),
            streaming: false,
        },
    )
}

pub(super) fn target() -> Target {
    Target {
        driver: Driver::Claude,
        binary: Some("fake".into()),
        config_dir: None,
        model: Some("haiku".into()),
        instance_id: "claude".into(),
        quick: false,
    }
}

/// Answers like `claude -p --output-format json` with `reply`, and keeps the prompt.
pub(super) fn fake(reply: &str, seen: Arc<Mutex<Vec<GenCommand>>>) -> Runner {
    let out = serde_json::json!({ "result": reply }).to_string();
    Arc::new(move |cmd: GenCommand| {
        seen.lock().push(cmd);
        let out = out.clone();
        Box::pin(async move { Ok(out) })
    })
}

#[test]
fn reads_only_the_last_turn_and_never_a_health_one() {
    let items = vec![
        user("r1", 1, "old question about nothing much here"),
        answer("r1", 2, "old answer"),
        user(
            "r2",
            3,
            "From now on run the tests with cargo nextest please",
        ),
        answer(
            "r2",
            4,
            "Done, I will use cargo nextest run for the tests from now on.",
        ),
    ];
    let (u, a) = extract::last_turn(&items).unwrap();
    assert!(u.contains("cargo nextest") && a.contains("from now on"));
    let mut health = items.clone();
    health.push(item(
        "r2",
        5,
        TurnItemKind::DynamicTool {
            name: "health_query".into(),
            summary: String::new(),
            status: "completed".into(),
            server: Some("fondation-health".into()),
            app_html: None,
        },
    ));
    assert!(extract::last_turn(&health).is_none());
    assert!(
        extract::last_turn(&[user("r", 1, "thanks"), answer("r", 2, "You're welcome!")]).is_none()
    );
}

#[test]
fn parses_the_json_array_of_an_answer() {
    let ops = extract::parse_ops("Sure:\n```json\n[{\"op\":\"add\",\"text\":\"a\"}]\n```");
    assert_eq!(ops.len(), 1);
    assert!(extract::parse_ops("nothing").is_empty());
    assert!(extract::parse_ops("[not json]").is_empty());
}

#[tokio::test]
async fn proposals_land_in_pending_with_guards_and_dedup() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    let old = c
        .write(
            NewMemory::new("user", Kind::Procedural, "Run the tests with make test.")
                .subject("test command"),
        )
        .unwrap()
        .memory;
    let reply = format!(
        r#"[{{"op":"supersede","id":"{}","scope":"project","kind":"procedural","subject":"x","text":"Run the tests with cargo nextest run."}},
           {{"op":"add","scope":"user","kind":"semantic","subject":"reply language","text":"Prefers answers in French."}},
           {{"op":"add","scope":"user","kind":"semantic","subject":"sleep","text":"Sleeps six hours a night and has high blood pressure."}},
           {{"op":"add","scope":"user","kind":"semantic","subject":"token","text":"token = ghp_abcdefghijklmnopqrstuvwxyz0123"}}]"#,
        old.id
    );
    let seen = Arc::new(Mutex::new(Vec::new()));
    let items = vec![
        user(
            "r1",
            1,
            "From now on run the tests with cargo nextest, and answer me in French.",
        ),
        answer(
            "r1",
            2,
            "D'accord, je lancerai les tests avec cargo nextest run désormais.",
        ),
    ];
    let kept = extract::run_on(
        &rt,
        &fake(&reply, Arc::clone(&seen)),
        &[target()],
        "thr_x",
        &items,
    )
    .await
    .unwrap();
    assert_eq!(kept, 2);
    let cmd = seen.lock()[0].clone();
    assert!(
        cmd.stdin.contains(&old.id),
        "existing memories are in the prompt"
    );
    let sys = cmd
        .args
        .iter()
        .position(|a| a == "--system-prompt")
        .unwrap();
    assert!(cmd.args[sys + 1].contains("durable memories"));
    let pending = c
        .store
        .list(&ListFilter {
            status: Some(Status::Pending),
            ..Default::default()
        })
        .unwrap();
    assert_eq!(pending.len(), 2);
    assert!(pending.iter().all(|m| m.source == "thr_x"));
    let sup = pending.iter().find(|m| m.text.contains("nextest")).unwrap();
    assert_eq!(
        sup.scope, "user",
        "a supersede keeps the old memory's scope"
    );
    assert_eq!(sup.subject, "test command");
    // The old one stays active until the user approves.
    assert!(c.store.get(&old.id).unwrap().is_live());
    c.store.approve(&sup.id, 10).unwrap();
    assert!(!c.store.get(&old.id).unwrap().is_live());
    // Same proposals again: nothing new (a declined one is not proposed again either).
    let fr = pending.iter().find(|m| m.text.contains("French")).unwrap();
    c.store.reject(&fr.id, 11).unwrap();
    let again = extract::run_on(&rt, &fake(&reply, seen), &[target()], "thr_x", &items)
        .await
        .unwrap();
    assert_eq!(again, 0);
}

#[tokio::test]
async fn extraction_off_does_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    let mut cfg = c.config();
    cfg.extract = false;
    c.save_config(&cfg);
    let seen = Arc::new(Mutex::new(Vec::new()));
    let items = vec![
        user(
            "r",
            1,
            "Remember that the staging server is staging.example.com",
        ),
        answer("r", 2, "Noted, the staging server is staging.example.com."),
    ];
    assert_eq!(
        extract::run_on(
            &rt,
            &fake("[]", Arc::clone(&seen)),
            &[target()],
            "thr_x",
            &items
        )
        .await
        .unwrap(),
        0
    );
    assert!(seen.lock().is_empty());
}
