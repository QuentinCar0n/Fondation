//! Streaming replies over `/ws-json`: a client that asks for appends (`?stream_deltas=1`) and one
//! that does not (an older app) rebuild the same text from the same events.

mod app_auth;

use std::sync::Arc;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{DomainEvent, TurnItem, TurnItemKind};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

type Ws =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn spawn_test_server() -> (String, tempfile::TempDir, Arc<FondationRuntime>) {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    (format!("127.0.0.1:{port}"), dir, rt)
}

/// Connects and waits for the first `shell` frame: the event subscription is live after it.
async fn connect(url: &str, data_dir: &std::path::Path) -> Ws {
    let (mut ws, _) = tokio_tungstenite::connect_async(app_auth::ws(url, data_dir))
        .await
        .unwrap();
    loop {
        let v = next_json(&mut ws).await;
        if v["payload"]["frame"] == "shell" {
            return ws;
        }
    }
}

async fn next_json(ws: &mut Ws) -> Value {
    loop {
        let msg = tokio::time::timeout(Duration::from_secs(5), ws.next())
            .await
            .expect("frame in time")
            .unwrap()
            .unwrap();
        if let Message::Text(t) = msg {
            return serde_json::from_str(&t).unwrap();
        }
    }
}

fn reply(text: &str, streaming: bool, at: i64) -> DomainEvent {
    DomainEvent::TurnItemUpserted(TurnItem {
        id: "item_a".into(),
        thread_id: "thr_1".into(),
        run_id: "run_1".into(),
        ordinal: 3,
        created_at_ms: 1,
        updated_at_ms: at,
        kind: TurnItemKind::AssistantMessage {
            text: text.into(),
            streaming,
        },
    })
}

/// Applies a frame the way the apps do; returns the frame type.
fn apply(text: &mut String, version: &mut u64, v: &Value) -> String {
    let p = &v["payload"];
    let frame = p["frame"].as_str().unwrap().to_string();
    match frame.as_str() {
        "event_delta" => {
            *text = p["event"]["kind"]["text"].as_str().unwrap().to_string();
            *version = 0;
        }
        "stream_append" => {
            assert_eq!(p["offset"].as_u64().unwrap(), text.len() as u64, "no gap");
            assert_eq!(p["version"].as_u64().unwrap(), *version + 1);
            text.push_str(p["text"].as_str().unwrap());
            assert_eq!(p["len"].as_u64().unwrap(), text.len() as u64);
            *version += 1;
        }
        other => panic!("unexpected {other}"),
    }
    frame
}

#[tokio::test]
async fn old_and_new_clients_rebuild_the_same_streamed_text() {
    let (host, _dir, rt) = spawn_test_server().await;
    let mut old = connect(&format!("ws://{host}/ws-json"), rt.store.data_dir()).await;
    let mut new = connect(
        &format!("ws://{host}/ws-json?stream_deltas=1"),
        rt.store.data_dir(),
    )
    .await;

    let full =
        "Voilà **la réponse** 🚀\n\n```swift\nlet x = 1\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |\n";
    let cuts: Vec<usize> = (1..=full.len())
        .filter(|i| full.is_char_boundary(*i))
        .step_by(5)
        .chain([full.len()])
        .collect();
    let (mut old_text, mut old_v) = (String::new(), 0);
    let (mut new_text, mut new_v) = (String::new(), 0);
    let mut appends = 0;
    let mut old_bytes = 0;
    let mut new_bytes = 0;
    for (n, cut) in cuts.iter().enumerate() {
        let seq = n as u64 + 10;
        rt.events_tx
            .send((seq, reply(&full[..*cut], true, seq as i64)))
            .unwrap();
        let o = next_json(&mut old).await;
        old_bytes += o.to_string().len();
        assert_eq!(apply(&mut old_text, &mut old_v, &o), "event_delta");
        let w = next_json(&mut new).await;
        new_bytes += w.to_string().len();
        if apply(&mut new_text, &mut new_v, &w) == "stream_append" {
            appends += 1;
            assert_eq!(w["payload"]["seq"].as_u64(), Some(seq));
            assert_eq!(w["payload"]["thread_id"], "thr_1");
        }
        assert_eq!(new_text, old_text);
        assert_eq!(new_text, full[..*cut]);
    }
    assert_eq!(
        appends,
        cuts.len() - 1,
        "every snapshot after the first is an append"
    );
    assert!(new_bytes < old_bytes, "appends are smaller");

    // On demand: the client asks for a resync, the next snapshot is whole.
    new.send(Message::Text(
        json!({"protocol_version": 2, "request_id": null,
               "payload": {"frame": "stream_resync", "item_id": "item_a"}})
        .to_string()
        .into(),
    ))
    .await
    .unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let more = format!("{full}more");
    rt.events_tx.send((500, reply(&more, true, 500))).unwrap();
    let w = next_json(&mut new).await;
    assert_eq!(apply(&mut new_text, &mut new_v, &w), "event_delta");
    assert_eq!(new_text, more);
    let _ = next_json(&mut old).await;

    // The final text always goes whole, to both.
    let done = format!("{more}!");
    rt.events_tx.send((501, reply(&done, false, 501))).unwrap();
    for ws in [&mut old, &mut new] {
        let v = next_json(ws).await;
        assert_eq!(v["payload"]["frame"], "event_delta");
        assert_eq!(v["payload"]["event"]["kind"]["streaming"], false);
        assert_eq!(v["payload"]["event"]["kind"]["text"], done.as_str());
    }
}
