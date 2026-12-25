//! What the Memory page asks for (#15).

use fondation_memory::{Kind, NewMemory, Status};
use serde_json::{Value, json};

use super::inject_tests::{runtime, thread};
use super::tests::call;
use super::{api, shared};

fn texts(v: &Value) -> Vec<&str> {
    let list = v["memories"].as_array().unwrap();
    list.iter().map(|m| m["text"].as_str().unwrap()).collect()
}

#[tokio::test]
async fn the_search_finds_the_start_of_words_and_short_words() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    for text in ["Staging deploys on Friday.", "The CI runs at night."] {
        c.write(NewMemory::new("user", Kind::Semantic, text))
            .unwrap();
    }
    let app = api::router(rt.clone());
    let find = async |q: &str| {
        let uri = format!("/api/memories?status=active&q={q}");
        call(&app, "GET", &uri, None).await.1
    };
    assert_eq!(texts(&find("deploy").await), ["Staging deploys on Friday."]);
    assert_eq!(texts(&find("CI").await), ["The CI runs at night."]);
    assert_eq!(
        texts(&find("stag%20fri").await),
        ["Staging deploys on Friday."]
    );
    assert!(texts(&find("%26").await).is_empty(), "no word, no memory");
    assert!(
        texts(&find("deploy%20night").await).is_empty(),
        "all the words"
    );
}

#[tokio::test]
async fn the_page_gets_the_names_of_chats_and_the_hidden_memories_apart() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    thread(&rt, dir.path(), "prj_a", "thr_named");
    let c = shared(&rt).unwrap();
    let m = NewMemory::new("user", Kind::Semantic, "Learned in a chat.").source("thr_named");
    c.write(m).unwrap();
    let app = api::router(rt.clone());
    let (_, v) = call(&app, "GET", "/api/memories?status=active", None).await;
    assert_eq!(v["names"]["thread:thr_named"], json!("t"), "{v}");
    let (_, v) = call(&app, "GET", "/api/memories?hidden=true", None).await;
    assert!(texts(&v).is_empty(), "{v}");
}

#[tokio::test]
async fn deleting_a_memory_deletes_the_versions_it_replaced() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    let mut last = String::new();
    for city in ["Lyon", "Nantes", "Lille"] {
        let m = NewMemory::new("user", Kind::Semantic, format!("Lives in {city}."));
        last = c.write(m.subject("city")).unwrap().memory.id;
    }
    c.write(NewMemory::new("user", Kind::Semantic, "Prefers dark mode."))
        .unwrap();
    assert_eq!(c.store.export_all().unwrap().len(), 4);
    c.store.delete(&last).unwrap();
    let left = c.store.export_all().unwrap();
    assert_eq!(left.len(), 1, "{left:?}");
}

#[tokio::test]
async fn a_replaced_memory_is_listed_with_its_successor_and_can_come_back() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    let says = |text: &str| {
        let m = NewMemory::new("user", Kind::Semantic, text).subject("city");
        c.write(m).unwrap().memory
    };
    let (old, new) = (says("Lives in Lyon."), says("Lives in Nantes."));
    let app = api::router(rt.clone());
    let closed = "/api/memories?status=active&closed=true";
    let (_, v) = call(&app, "GET", closed, None).await;
    assert_eq!(texts(&v), ["Lives in Lyon."]);
    assert_eq!(v["newer"][&old.id], json!("Lives in Nantes."), "{v}");
    let uri = format!("/api/memories/{}/approve", old.id);
    call(&app, "POST", &uri, Some(json!({}))).await;
    let (_, v) = call(&app, "GET", "/api/memories?status=active", None).await;
    assert_eq!(texts(&v), ["Lives in Lyon."]);
    let (_, v) = call(&app, "GET", closed, None).await;
    assert_eq!(v["newer"][&new.id], json!("Lives in Lyon."), "{v}");
}

#[tokio::test]
async fn an_open_page_hears_of_new_memories_once_for_a_burst_and_without_their_text() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    let mut events = rt.events_tx.subscribe();
    for n in 0..5 {
        let m = NewMemory::new(
            "user",
            Kind::Semantic,
            format!("Fact number {n} about teas."),
        );
        c.write(m.source("thr_x").status(Status::Pending)).unwrap();
    }
    let wait = std::time::Duration::from_secs(5);
    let told = tokio::time::timeout(wait, events.recv()).await;
    let (seq, event) = told.expect("told in time").unwrap();
    assert_eq!(seq, 0, "live only");
    assert_eq!(
        serde_json::to_value(event).unwrap(),
        json!({ "type": "memories.updated", "active": 0, "pending": 5 })
    );
    tokio::time::sleep(std::time::Duration::from_millis(600)).await;
    assert!(events.try_recv().is_err(), "once for the five");
}
