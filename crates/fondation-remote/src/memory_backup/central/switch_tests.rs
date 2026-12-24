//! The two switches of the Memory page also stop the agents' tools (#15).

use std::sync::Arc;

use fondation_memory::{Kind, NewMemory};
use serde_json::{Value, json};

use super::audience_tests::says;
use super::inject_tests::{runtime, thread};
use super::{shared, tools};
use crate::FondationRuntime;
use crate::memory_backup::{global, mcp, session_for};

async fn listed(rt: &Arc<FondationRuntime>, tid: &str) -> String {
    let msg = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" });
    let v = mcp::rpc(&global(rt), tid, msg).await.unwrap();
    let names: Vec<&str> = v["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|t| t["name"].as_str())
        .collect();
    names.join(" ")
}

#[tokio::test]
async fn with_both_switches_off_agents_neither_read_nor_save_on_their_own() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let tid = "thr_switch";
    thread(&rt, dir.path(), "prj_a", tid);
    let c = shared(&rt).unwrap();
    let text = "The staging port is 4100.";
    c.write(NewMemory::new("project:prj_a", Kind::Semantic, text))
        .unwrap();
    says(&rt, tid, "What is the staging port?");
    let run = |name: &str, args: Value| tools::run(&rt, tid, name, &args);
    let recall = || run("memory_recall", json!({ "query": "staging port" }));
    let save = || {
        run(
            "memory_remember",
            json!({ "text": "The staging port is 4200.", "subject": "staging port" }),
        )
    };
    assert!(recall().unwrap().contains("4100"));
    assert!(listed(&rt, tid).await.contains("memory_recall"));

    let mut cfg = c.config();
    (cfg.inject, cfg.extract) = (false, false);
    c.save_config(&cfg);
    assert!(recall().unwrap_err().contains("turned off"));
    assert!(save().unwrap_err().contains("turned off"));
    assert!(!listed(&rt, tid).await.contains("memory_recall"));
    let notes = session_for(&rt, tid).notes.join("\n");
    assert!(!notes.contains("memory_recall finds"), "{notes}");
    assert!(notes.contains("only when the user asks"), "{notes}");

    // The person's own request still counts, and the answer shows no other memory.
    says(&rt, tid, "Remember the new staging port.");
    let said = save().unwrap();
    assert!(!said.contains("4100"), "{said}");
}
