//! No health fact in memory, whatever the words (owner decision 6).

use fondation_memory::ListFilter;
use serde_json::json;

use super::inject_tests::{runtime, thread};
use super::{extract, shared, tools};

#[tokio::test]
async fn what_the_model_marks_as_health_is_dropped() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    let ops = [
        json!({ "op": "add", "scope": "user", "subject": "condition", "text": "Lives with lupus.", "health": true }),
        json!({ "op": "add", "scope": "user", "subject": "language", "text": "Answers in French.", "health": false }),
    ];
    assert_eq!(extract::apply(&c, "thr_x", None, &ops), 1);
    let all = c.store.list(&ListFilter::default()).unwrap();
    assert_eq!(all.len(), 1);
    assert_eq!(all[0].text, "Answers in French.");
}

#[tokio::test]
async fn an_agent_cannot_save_a_health_fact_but_can_save_a_rule_of_a_fitness_project() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    thread(&rt, dir.path(), "prj_a", "thr_health");
    let save = |subject: &str, text: &str| {
        tools::run(
            &rt,
            "thr_health",
            "memory_remember",
            &json!({ "subject": subject, "text": text }),
        )
    };
    assert!(save("morning", "I take insulin every morning.").is_err());
    assert!(save("asthme", "Depuis 2010.").is_err());
    save("workout tests", "Run the workout tests with xcodebuild.").unwrap();
}
