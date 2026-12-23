//! The cases of the Swift tests, then cases written from the Swift code for the rules without one.

mod grouping;
mod messages;
mod model;
mod pages;
mod speed;
mod status;
mod views;
mod words;

use std::sync::Arc;

use serde_json::{Value, json};

use super::item::{Item, Page, Thread};
use super::*;

fn item_value(id: &str, run: &str, ordinal: u64, at: i64, kind: Value) -> Value {
    json!({ "id": id, "thread_id": "t1", "run_id": run, "ordinal": ordinal,
        "created_at_ms": at, "updated_at_ms": at, "kind": kind })
}

fn read(value: &Value) -> Item {
    Item::read(&value.to_string()).unwrap()
}

/// An item of run `r1`.
fn item(id: &str, kind: Value) -> Arc<Item> {
    run_item(id, "r1", kind)
}

fn run_item(id: &str, run: &str, kind: Value) -> Arc<Item> {
    Arc::new(read(&item_value(id, run, 1, 0, kind)))
}

fn ids(items: &[Arc<Item>]) -> Vec<&str> {
    items.iter().map(|i| i.id.as_str()).collect()
}

fn thread_value(run_state: Value) -> Value {
    json!({ "id": "t1", "project_id": "p1", "title": "Fix tests", "provider_instance_id": "claude",
        "model_id": "opus", "run_state": run_state, "pending_approvals": 0 })
}

fn thread(run_state: Value) -> Thread {
    serde_json::from_value(thread_value(run_state)).unwrap()
}

fn page_json(run_state: Value, items: &[Value]) -> String {
    json!({ "thread": thread_value(run_state), "items": items, "has_earlier": false,
        "total_items": items.len() })
    .to_string()
}

fn model_with(options: TimelineOptions, run_state: Value, items: &[Value]) -> TimelineModel {
    let model = TimelineModel::new(options, Arc::new(TimelineFolds::new()));
    let page = page_json(run_state, items);
    model.load(page, TimelineLoad::Recent, false).unwrap();
    model
}

fn strings(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}
