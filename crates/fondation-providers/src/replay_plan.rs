//! Replay `/todo burst` and `/todo clear`: a long working turn with a plan, for the E2E bench. The
//! plan goes through the same code as Claude's to-do calls ([`crate::claude_todos`]).

use std::time::Duration;

use fondation_protocol::{TurnItem, TurnItemKind};
use serde_json::{Value, json};
use tokio::sync::mpsc;

use crate::claude_todos::{TodoBoards, TurnTodos};
use crate::{ProviderEvent, TurnRequest, now_ms};

const STEPS: usize = 14;
/// Tool rows of one step: the turn ends far past the 80 rows that the apps load at first.
const TOOLS: usize = 8;

/// Plays the calls of one message: results come back together, often in one millisecond.
fn calls(
    todos: &mut TurnTodos,
    req: &TurnRequest,
    calls: &[(&str, Value, Value)],
) -> Vec<TurnItem> {
    for (i, (tool, input, _)) in calls.iter().enumerate() {
        todos.on_call(tool, &format!("toolu_{i}"), input);
    }
    let run = (req.thread_id.as_str(), req.run_id.as_str());
    let results = calls.iter().enumerate();
    results
        .filter_map(|(i, (_, _, result))| {
            let block = json!({"tool_use_id": format!("toolu_{i}")});
            todos.on_result(run, &block, result, "", now_ms())
        })
        .collect()
}

fn set(id: usize, status: &str) -> (&'static str, Value, Value) {
    let input = json!({"taskId": id.to_string(), "status": status});
    ("TaskUpdate", input, json!({"success": true}))
}

/// `clear`: the plan is made then emptied. Else its steps are done one by one, all but the last.
pub(super) async fn play(req: &TurnRequest, tx: &mpsc::Sender<ProviderEvent>, clear: bool) {
    let boards = TodoBoards::default();
    let mut todos = boards.turn(&req.thread_id, false);
    let mut plan = Vec::new();
    for id in 1..=STEPS {
        let title = if id == 3 {
            "Step 3 has a long title that goes over two lines on the Mac and over three on the iPhone, so its row is taller than the others".to_string()
        } else {
            format!("Step {id} of the burst")
        };
        let result = json!({"task": {"id": id.to_string()}});
        plan.extend(calls(
            &mut todos,
            req,
            &[("TaskCreate", json!({"subject": title}), result)],
        ));
    }
    if clear {
        let all: Vec<_> = (1..=STEPS).map(|id| set(id, "deleted")).collect();
        plan.extend(calls(&mut todos, req, &all));
    }
    for item in plan {
        let _ = tx.send(ProviderEvent::ItemUpserted(item)).await;
    }
    for id in (1..STEPS).filter(|_| !clear) {
        for n in 0..TOOLS {
            todos.on_call("Bash", "", &Value::Null);
            let now = now_ms();
            let row = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now,
                updated_at_ms: now,
                kind: TurnItemKind::CommandExecution {
                    command_id: format!("cmd_{}", uuid::Uuid::now_v7().simple()),
                    command: format!("echo step {id} call {n}"),
                    cwd: None,
                    exit_code: Some(0),
                    duration_ms: Some(1),
                    background: false,
                },
            };
            let _ = tx.send(ProviderEvent::ItemUpserted(row)).await;
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        // One message ends a step and starts the next.
        for item in calls(
            &mut todos,
            req,
            &[set(id, "completed"), set(id + 1, "in_progress")],
        ) {
            let _ = tx.send(ProviderEvent::ItemUpserted(item)).await;
        }
    }
}
