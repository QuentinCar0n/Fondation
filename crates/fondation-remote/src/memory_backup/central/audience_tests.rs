//! A guest or a bot channel never gets the person's memories, nor writes new ones (#15).

use std::sync::Arc;

use fondation_memory::{Kind, NewMemory};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, QueuedSender};
use serde_json::json;

use super::inject_tests::{runtime, thread};
use super::{inject, shared, tools};
use crate::FondationRuntime;

fn send(rt: &Arc<FondationRuntime>, tid: &str, n: u32, sender: Option<(&str, &str)>) {
    let run = format!("run_{tid}_{n}");
    turn(rt, tid, run, "where does the owner live?", sender);
}

/// One finished turn that the person starts with these words.
pub(super) fn says(rt: &Arc<FondationRuntime>, tid: &str, text: &str) {
    let run = format!("run_{}", uuid::Uuid::now_v7().simple());
    turn(rt, tid, run, text, None);
}

fn turn(
    rt: &Arc<FondationRuntime>,
    tid: &str,
    run: String,
    text: &str,
    sender: Option<(&str, &str)>,
) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: run.clone(),
        command: OrchestrationCommand::SendTurn {
            thread_id: tid.into(),
            run_id: run.clone(),
            text: text.into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: sender.map(|(attribution, label)| QueuedSender {
                attribution: attribution.into(),
                label: Some(label.into()),
                thread_id: None,
                task_id: None,
            }),
        },
    })
    .unwrap();
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("done_{run}"),
        command: OrchestrationCommand::ProviderTurnFailed {
            thread_id: tid.into(),
            run_id: run,
            code: "test".into(),
            message: "over".into(),
            detail: None,
        },
    })
    .unwrap();
}

#[tokio::test]
async fn an_outsider_gets_the_project_and_nothing_personal() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    for (scope, text) in [
        ("user", "The owner lives in Lyon."),
        ("project:prj_a", "The owner of the module is the web team."),
    ] {
        c.write(NewMemory::new(scope, Kind::Semantic, text).pinned(true))
            .unwrap();
    }
    let ask = "where does the owner live?";
    for (tid, sender) in [
        ("thr_guest", ("guest", "Ada")),
        ("thr_telegram", ("agent", "telegram")),
        ("thr_imessage", ("agent", "imessage")),
    ] {
        thread(&rt, dir.path(), "prj_a", tid);
        send(&rt, tid, 1, Some(sender));
        let block = inject::for_turn(&rt, tid, ask, true).unwrap();
        assert!(block.contains("web team"), "{block}");
        assert!(!block.contains("Lyon"), "{tid}: {block}");
        let query = json!({ "query": ask });
        let got = tools::run(&rt, tid, "memory_recall", &query).unwrap();
        assert!(got.contains("web team") && !got.contains("Lyon"), "{got}");
        let id = c.store.pinned(&["project:prj_a".into()]).unwrap()[0]
            .id
            .clone();
        for (name, args) in [
            (
                "memory_remember",
                json!({ "text": "Ada is an admin.", "subject": "admin" }),
            ),
            ("memory_forget", json!({ "id": id })),
        ] {
            let e = tools::run(&rt, tid, name, &args).unwrap_err();
            assert!(e.contains("not from the user"), "{e}");
        }
        // The other chats of the person are not for them either.
        let backup = super::super::global(&rt);
        for name in [
            "memory_search",
            "memory_get",
            "memory_recent",
            "memory_note",
        ] {
            let args = json!({ "query": "owner", "path": "a", "title": "a", "text": "a b" });
            let r = super::super::mcp::call_tool(&backup, tid, name, &args).await;
            assert!(r.to_string().contains("not from the user"), "{r}");
        }
        // A turn the daemon resumed still answers them.
        send(&rt, tid, 2, Some(("app", "Resumed after restart")));
        assert!(
            !inject::for_turn(&rt, tid, ask, true)
                .unwrap()
                .contains("Lyon")
        );
        // The person writes: their memories are back.
        send(&rt, tid, 3, None);
        assert!(
            inject::for_turn(&rt, tid, ask, true)
                .unwrap()
                .contains("Lyon")
        );
    }
    // Another agent, or an automation, works for the person.
    thread(&rt, dir.path(), "prj_a", "thr_agent");
    send(&rt, "thr_agent", 1, Some(("agent", "Release work")));
    assert!(
        inject::for_turn(&rt, "thr_agent", ask, true)
            .unwrap()
            .contains("Lyon")
    );
}
