//! What the Memory page asks for (#15).

use fondation_memory::{Kind, NewMemory};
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
