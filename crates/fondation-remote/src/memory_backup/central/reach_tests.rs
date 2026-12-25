//! A memory reaches the chats it is for (#15): chats without a project, and recall after a
//! restart of the daemon.

use fondation_memory::embed::{EmbedPhase, MODEL_DIR_NAME, MODEL_FILES};
use fondation_memory::{EMBEDDING_DIMS, Kind, NewMemory};
use fondation_runtime::thread::no_project::NO_PROJECT_ID;
use serde_json::json;

use super::audience_tests::says;
use super::inject_tests::{runtime, thread};
use super::{inject, shared, tools};

#[tokio::test]
async fn a_fact_of_a_chat_without_a_project_reaches_every_project() {
    let dir = tempfile::tempdir().unwrap();
    // Saved for the hidden project by an earlier version.
    let store = fondation_memory::MemoryStore::open(&dir.path().join("db/memory.sqlite")).unwrap();
    let old = NewMemory::new(
        format!("project:{NO_PROJECT_ID}"),
        Kind::Semantic,
        "The staging host is example.test.",
    );
    store.add(old, 1).unwrap();
    drop(store);
    let rt = runtime(dir.path());
    thread(&rt, dir.path(), NO_PROJECT_ID, "thr_reach_main");
    thread(&rt, dir.path(), "prj_a", "thr_reach_a");
    says(&rt, "thr_reach_main", "Remember the staging port.");
    let args = json!({ "text": "The staging port is 4100.", "subject": "staging port" });
    tools::run(&rt, "thr_reach_main", "memory_remember", &args).unwrap();
    let block = inject::for_turn(&rt, "thr_reach_a", "what is the staging port?", true).unwrap();
    assert!(block.contains("4100"), "{block}");
    assert!(block.contains("example.test"), "{block}");
}

/// Files of the right size that are not a model: loading them fails, which shows it was tried.
#[tokio::test]
async fn recall_loads_the_model_even_when_every_memory_has_its_vector() {
    let dir = tempfile::tempdir().unwrap();
    let models = dir.path().join("db/models").join(MODEL_DIR_NAME);
    std::fs::create_dir_all(&models).unwrap();
    for f in MODEL_FILES {
        let file = std::fs::File::create(models.join(f.name)).unwrap();
        file.set_len(f.size.max(1)).unwrap();
    }
    let store = fondation_memory::MemoryStore::open(&dir.path().join("db/memory.sqlite")).unwrap();
    let m = NewMemory::new("user", Kind::Semantic, "Staging deploys on Friday.");
    let id = store.add(m, 1).unwrap().memory.id;
    let mut v = vec![0.0; EMBEDDING_DIMS];
    v[0] = 1.0;
    store.set_embedding(&id, &v).unwrap();
    drop(store);
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    if c.embedder.phase() == EmbedPhase::Unavailable {
        return;
    }
    c.recall("quand part la recette ?", vec!["user".into()], 5);
    for _ in 0..200 {
        if c.embedder.phase() != EmbedPhase::Downloaded {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    panic!("the model was never loaded");
}
