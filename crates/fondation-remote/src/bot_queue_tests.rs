use super::*;
use crate::bots_glue::tests::{Rig, rig};
use axum::body::{Body, to_bytes};
use axum::http::{Request, StatusCode};
use fondation_bots::{BotMode, HomeTurn};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, TurnItemKind};
use tower::ServiceExt;

fn picture(hash: &str) -> AssetRef {
    AssetRef {
        hash_blake3: hash.into(),
        filename: "screen.png".into(),
        mime: "image/png".into(),
        size_bytes: 3,
    }
}

/// The person sends `text` in the chat of the bot, which takes nothing (its supervisor is stopped).
fn send(r: &Rig, run_id: &str, text: &str, attachments: Vec<AssetRef>) -> Result<(), String> {
    r.rt.dispatch(CommandEnvelope {
        idempotency_key: format!("send_{run_id}"),
        command: OrchestrationCommand::QueueTurn {
            choices: Default::default(),
            thread_id: r.home.clone(),
            run_id: run_id.into(),
            text: text.into(),
            attachments,
            sender: None,
        },
    })
    .map(|_| ())
}

async fn call(r: &Rig, method: &str, path: &str, body: &str) -> (StatusCode, serde_json::Value) {
    let app = crate::turn_queue::turn_queue_router().with_state(std::sync::Arc::clone(&r.rt));
    let req = Request::builder()
        .method(method)
        .uri(format!("/api/threads/{}/queue{path}", r.home))
        .header("content-type", "application/json")
        .body(Body::from(body.to_string()))
        .unwrap();
    let res = app.oneshot(req).await.unwrap();
    let status = res.status();
    let bytes = to_bytes(res.into_body(), 1 << 20).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap_or_default())
}

fn count(r: &Rig) -> u32 {
    r.rt.store.load_orchestrator_state().unwrap().threads[&r.home].queued_turns
}

#[tokio::test]
async fn a_message_that_waits_for_the_bot_is_listed_counted_edited_and_removed() {
    let r = rig(true).await;
    send(&r, "m1", "first", vec![]).unwrap();
    send(&r, "m2", "second", vec![picture("h1")]).unwrap();
    send(&r, "m2", "second", vec![picture("h1")]).unwrap_or_default();
    assert_eq!(count(&r), 2);
    let (s, v) = call(&r, "GET", "", "").await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["queued"][0]["run_id"], "m1");
    assert_eq!(v["queued"][1]["text"], "second");
    assert_eq!(v["queued"][1]["attachments"][0]["filename"], "screen.png");
    assert_eq!(v["queued"][1]["send_now_blocked"], "agent_cannot_steer");
    assert_eq!(v["is_held"], false);

    let (s, _) = call(&r, "PATCH", "/m2", r#"{"text":"changed","attachments":[]}"#).await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    let (_, v) = call(&r, "GET", "", "").await;
    assert_eq!(v["queued"][1]["text"], "changed");
    assert_eq!(v["queued"][1]["attachments"], serde_json::json!([]));

    assert_eq!(
        call(&r, "DELETE", "/m1", "").await.0,
        StatusCode::NO_CONTENT
    );
    assert_eq!(call(&r, "DELETE", "/m1", "").await.0, StatusCode::NOT_FOUND);
    assert_eq!(count(&r), 1);
    let bots = r.rt.bots().unwrap();
    let pending = bots.store.pending(fondation_bot_id(&r).as_str()).unwrap();
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].body, "changed");
}

fn fondation_bot_id(r: &Rig) -> String {
    bot_of(&r.rt, &r.home).unwrap().id
}

/// "What is wrong here?" with a screenshot: the turn of the bot gets the screenshot, once.
#[tokio::test]
async fn the_bot_receives_the_files_of_the_message() {
    let r = rig(true).await;
    send(&r, "m1", "What is wrong here?", vec![picture("h1")]).unwrap();
    r.rt.bots()
        .unwrap()
        .host
        .start_home_turn(HomeTurn {
            thread_id: r.home.clone(),
            run_id: "m1".into(),
            text: "What is wrong here?".into(),
            sender: None,
            system_notes: vec![],
            mode: BotMode::Supervised,
        })
        .unwrap();
    let items = r.rt.store.load_items(&r.home, None).unwrap();
    assert!(items.iter().any(|i| matches!(&i.kind,
        TurnItemKind::UserMessage { attachments, .. } if *attachments == [picture("h1")])));
    assert!(files(&r.rt, "m1").is_empty());
}
