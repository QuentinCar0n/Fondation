//! Claude's to-do calls as the plan of the turn.
//!
//! | Tool | Effect on the plan |
//! |---|---|
//! | `TaskCreate` | adds a step |
//! | `TaskUpdate` | changes, renames or removes a step |
//! | `TaskList` | the whole list, read back |
//! | `TaskGet` | nothing |
//! | `TodoWrite` (older CLI, or `CLAUDE_CODE_ENABLE_TASKS=0`) | replaces the list |
//!
//! These calls never get a tool row: a turn that changes the plan has one `TodoList` item, updated
//! in place, as with Codex, and posted again when the turn goes far below its row ([`REPOST_AFTER`];
//! the apps show the last one of a turn). A change counts once its result says it worked. Claude keeps its tasks
//! for the whole session and later turns name them by id only, so the list lives per thread,
//! between turns. After a daemon restart it is empty until Claude lists its tasks or makes new
//! ones; until then an update of an unknown task stays an ordinary tool row.

use std::collections::HashMap;
use std::sync::Arc;

use fondation_protocol::{TodoEntry, TurnItem, TurnItemKind};
use parking_lot::Mutex;
use serde_json::Value;

/// Tool calls after which the plan is posted again, further down, changed or not. The apps open a chat on its
/// last 80 rows and a tool call can bring three (thinking, text, tool).
const REPOST_AFTER: usize = 25;

/// Claude Code gives recent models (Opus 4.8, Sonnet 5 and later) no to-do tool without this.
pub const ENABLE_VAR: &str = "CLAUDE_CODE_ENABLE_TODO_TOOLS";

#[derive(Debug, Clone, PartialEq)]
struct Task {
    id: String,
    title: String,
    status: String,
}

fn text(v: &Value, key: &str) -> Option<String> {
    v.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

/// The to-do list of one Claude session.
#[derive(Debug, Default)]
pub struct TodoBoard {
    tasks: Vec<Task>,
}

impl TodoBoard {
    fn knows(&self, id: &str) -> bool {
        self.tasks.iter().any(|t| t.id == id)
    }

    fn create(&mut self, input: &Value, result: &Value, result_text: &str) {
        let id = result
            .pointer("/task/id")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| id_in(result_text));
        let (Some(id), Some(title)) = (id, text(input, "subject")) else {
            return;
        };
        // A finished list is history, and an id used again means that the CLI started a new list.
        if self.knows(&id) || self.tasks.iter().all(|t| t.status == "completed") {
            self.tasks.clear();
        }
        self.tasks.push(Task {
            id,
            title,
            status: "pending".into(),
        });
    }

    fn update(&mut self, input: &Value) {
        let Some(id) = text(input, "taskId") else {
            return;
        };
        let status = text(input, "status");
        if status.as_deref() == Some("deleted") {
            self.tasks.retain(|t| t.id != id);
            return;
        }
        if let Some(task) = self.tasks.iter_mut().find(|t| t.id == id) {
            if let Some(status) = status {
                task.status = status;
            }
            if let Some(title) = text(input, "subject") {
                task.title = title;
            }
        }
    }

    /// `list`: the `tasks` of a `TaskList` result, or the `todos` of a `TodoWrite` call.
    fn replace(&mut self, list: Option<&Value>, title_key: &str) {
        let Some(list) = list.and_then(Value::as_array) else {
            return;
        };
        self.tasks = list
            .iter()
            .filter_map(|t| {
                Some(Task {
                    id: text(t, "id").unwrap_or_default(),
                    title: text(t, title_key)?,
                    status: text(t, "status").unwrap_or_else(|| "pending".into()),
                })
            })
            .collect();
    }

    fn entries(&self) -> Vec<TodoEntry> {
        self.tasks
            .iter()
            .map(|t| TodoEntry {
                title: t.title.clone(),
                status: t.status.clone(),
            })
            .collect()
    }
}

/// Whether a plan row still has steps to do.
pub(crate) fn is_open_plan(item: &TurnItem) -> bool {
    matches!(&item.kind, TurnItemKind::TodoList { items } if items.iter().any(|t| t.status != "completed"))
}

/// The same plan as a new row, at the end of the turn.
pub(crate) fn posted_again(item: &TurnItem, now_ms: i64) -> TurnItem {
    TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        ordinal: 0,
        created_at_ms: now_ms,
        updated_at_ms: now_ms.max(item.updated_at_ms + 1),
        ..item.clone()
    }
}

/// Task id of "Task #12 created successfully: ...".
fn id_in(result_text: &str) -> Option<String> {
    let rest = result_text.strip_prefix("Task #")?;
    let id: String = rest.chars().take_while(char::is_ascii_digit).collect();
    (!id.is_empty()).then_some(id)
}

/// The list of each thread.
#[derive(Default)]
pub struct TodoBoards(Mutex<HashMap<String, Arc<Mutex<TodoBoard>>>>);

impl TodoBoards {
    /// Starts a turn. A new CLI session (`resumed` false) starts with an empty list.
    pub fn turn(&self, thread_id: &str, resumed: bool) -> TurnTodos {
        let mut boards = self.0.lock();
        if !resumed {
            boards.remove(thread_id);
        }
        TurnTodos {
            board: Arc::clone(boards.entry(thread_id.to_string()).or_default()),
            calls: HashMap::new(),
            item: None,
            tools_since_post: 0,
            called: false,
        }
    }
}

/// The to-do calls of one turn and its plan row.
pub struct TurnTodos {
    board: Arc<Mutex<TodoBoard>>,
    /// Calls waiting for their result, by `tool_use_id`.
    calls: HashMap<String, (String, Value)>,
    item: Option<TurnItem>,
    /// Tool rows the turn got since `item` was posted.
    tools_since_post: usize,
    called: bool,
}

impl TurnTodos {
    /// Takes a `tool_use` block. False: not a to-do call, it gets its usual row.
    pub fn on_call(&mut self, tool: &str, tool_use_id: &str, input: &Value) -> bool {
        let mine = match tool {
            "TaskCreate" | "TaskList" | "TaskGet" | "TodoWrite" => true,
            // Its task can still be on its way, created by the same message.
            "TaskUpdate" => {
                text(input, "taskId").is_some_and(|id| self.board.lock().knows(&id))
                    || self.calls.values().any(|(tool, _)| tool == "TaskCreate")
            }
            _ => false,
        };
        if mine {
            self.called = true;
            self.calls
                .insert(tool_use_id.to_string(), (tool.to_string(), input.clone()));
        } else {
            self.tools_since_post += 1;
        }
        mine
    }

    /// The plan in a new row when the turn went far below the last one: an agent can work for long
    /// on one step. A plan with nothing left to do stays where it is.
    pub fn keep_near(&mut self, now_ms: i64) -> Option<TurnItem> {
        if self.tools_since_post < REPOST_AFTER || !self.item.as_ref().is_some_and(is_open_plan) {
            return None;
        }
        self.tools_since_post = 0;
        let item = self.item.as_mut()?;
        *item = posted_again(item, now_ms);
        Some(item.clone())
    }

    /// Whether this result answers a call taken by [`Self::on_call`].
    pub fn owns(&self, tool_use_id: &str) -> bool {
        self.calls.contains_key(tool_use_id)
    }

    /// Whether the turn made a to-do call.
    pub fn called(&self) -> bool {
        self.called
    }

    /// Applies the result of a call. `structured`: the `tool_use_result` of the message. Returns
    /// the turn's plan row when the plan changed.
    pub fn on_result(
        &mut self,
        (thread_id, run_id): (&str, &str),
        block: &Value,
        structured: &Value,
        result_text: &str,
        now_ms: i64,
    ) -> Option<TurnItem> {
        let id = block.get("tool_use_id").and_then(Value::as_str)?;
        let (tool, input) = self.calls.remove(id)?;
        if block.get("is_error").and_then(Value::as_bool) == Some(true)
            || structured.get("success").and_then(Value::as_bool) == Some(false)
        {
            return None;
        }
        let items = {
            let mut board = self.board.lock();
            let before = board.tasks.clone();
            match tool.as_str() {
                "TaskCreate" => board.create(&input, structured, result_text),
                "TaskUpdate" => board.update(&input),
                "TaskList" => board.replace(structured.get("tasks"), "subject"),
                "TodoWrite" => board.replace(input.get("todos"), "content"),
                _ => {}
            }
            if board.tasks == before {
                return None;
            }
            board.entries()
        };
        if self.tools_since_post >= REPOST_AFTER {
            self.item = None;
        }
        if self.item.is_none() {
            self.tools_since_post = 0;
        }
        let item = self.item.get_or_insert_with(|| TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: thread_id.to_string(),
            run_id: run_id.to_string(),
            ordinal: 0,
            created_at_ms: now_ms,
            updated_at_ms: now_ms - 1,
            kind: TurnItemKind::TodoList { items: vec![] },
        });
        item.kind = TurnItemKind::TodoList { items };
        // Two changes in one millisecond get two dates: the apps redraw a row when its date changes.
        item.updated_at_ms = now_ms.max(item.updated_at_ms + 1);
        Some(item.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn run(t: &mut TurnTodos, tool: &str, input: Value, result: Value) -> Option<TurnItem> {
        assert!(t.on_call(tool, "toolu", &input));
        let block = json!({"type": "tool_result", "tool_use_id": "toolu"});
        t.on_result(("t", "r"), &block, &result, "", 5)
    }

    fn create(t: &mut TurnTodos, id: &str, subject: &str) -> Option<TurnItem> {
        let result = json!({"task": {"id": id, "subject": subject}});
        run(t, "TaskCreate", json!({"subject": subject}), result)
    }

    fn update(t: &mut TurnTodos, input: Value) -> Option<TurnItem> {
        run(t, "TaskUpdate", input, json!({"success": true}))
    }

    fn steps(item: Option<TurnItem>) -> Vec<(String, String)> {
        match item.expect("the plan changed").kind {
            TurnItemKind::TodoList { items } => {
                items.into_iter().map(|e| (e.title, e.status)).collect()
            }
            other => panic!("{other:?}"),
        }
    }

    fn s(title: &str, status: &str) -> (String, String) {
        (title.into(), status.into())
    }

    #[test]
    fn tasks_are_added_renamed_and_deleted_on_one_row() {
        let boards = TodoBoards::default();
        let mut t = boards.turn("t", false);
        let first = create(&mut t, "1", "A").unwrap();
        create(&mut t, "2", "B");
        let renamed = update(
            &mut t,
            json!({"taskId": "2", "subject": "B2", "status": "in_progress"}),
        );
        assert_eq!(renamed.as_ref().unwrap().id, first.id);
        assert_eq!(steps(renamed), [s("A", "pending"), s("B2", "in_progress")]);
        let deleted = update(&mut t, json!({"taskId": "1", "status": "deleted"}));
        assert_eq!(steps(deleted), [s("B2", "in_progress")]);
    }

    #[test]
    fn a_new_plan_drops_a_finished_one_and_keeps_an_open_one() {
        let boards = TodoBoards::default();
        let mut t = boards.turn("t", false);
        create(&mut t, "1", "A");
        update(&mut t, json!({"taskId": "1", "status": "completed"}));
        let mut t = boards.turn("t", true);
        assert_eq!(steps(create(&mut t, "2", "B")), [s("B", "pending")]);
        let added = create(&mut t, "3", "C");
        assert_eq!(steps(added), [s("B", "pending"), s("C", "pending")]);
        // Ids start over: another list.
        assert_eq!(steps(create(&mut t, "2", "D")), [s("D", "pending")]);
    }

    #[test]
    fn a_new_session_starts_empty_and_unknown_tasks_keep_their_tool_row() {
        let boards = TodoBoards::default();
        create(&mut boards.turn("t", false), "1", "A");
        let mut t = boards.turn("t", false);
        assert!(!t.on_call("TaskUpdate", "x", &json!({"taskId": "1"})));
        assert!(!t.on_call("Bash", "y", &json!({"command": "ls"})));
        assert!(!t.called());
        // Reading the list gives the plan back.
        let list = json!({"tasks": [{"id": "1", "subject": "A", "status": "in_progress"}]});
        let read = run(&mut t, "TaskList", json!({}), list.clone());
        assert_eq!(steps(read), [s("A", "in_progress")]);
        assert_eq!(run(&mut t, "TaskList", json!({}), list), None, "no change");
        assert!(t.on_call("TaskUpdate", "z", &json!({"taskId": "1"})));
    }

    #[test]
    fn refused_and_failed_calls_change_nothing() {
        let boards = TodoBoards::default();
        let mut t = boards.turn("t", false);
        create(&mut t, "1", "A");
        let failed = json!({"success": false, "error": "Task not found"});
        let input = json!({"taskId": "1", "status": "completed"});
        assert_eq!(run(&mut t, "TaskUpdate", input, failed), None);
        assert!(t.on_call("TaskCreate", "e", &json!({"subject": "B"})));
        let block = json!({"tool_use_id": "e", "is_error": true});
        assert_eq!(t.on_result(("t", "r"), &block, &Value::Null, "no", 5), None);
        assert!(!t.owns("e"));
    }

    /// The apps redraw a row when its date changes: two updates in one millisecond (Claude ends a
    /// step and starts the next in one message) need two dates.
    #[test]
    fn two_updates_in_the_same_millisecond_have_two_dates() {
        let boards = TodoBoards::default();
        let mut t = boards.turn("t", false);
        let mut last = 0;
        for i in 0..50 {
            let item = create(&mut t, &i.to_string(), "A").unwrap();
            assert!(item.updated_at_ms > last, "update {i}");
            last = item.updated_at_ms;
        }
    }

    /// The apps open a chat on its last 80 rows: a plan that changes far down a long turn is posted
    /// again there, or it is missing from the chat.
    #[test]
    fn a_plan_that_changes_far_below_its_row_gets_a_new_row() {
        let boards = TodoBoards::default();
        let mut t = boards.turn("t", false);
        let first = create(&mut t, "1", "A").unwrap();
        let tools = |t: &mut TurnTodos, n: usize| {
            for _ in 0..n {
                assert!(!t.on_call("Bash", "b", &json!({"command": "ls"})));
            }
        };
        tools(&mut t, REPOST_AFTER - 1);
        let near = update(&mut t, json!({"taskId": "1", "status": "in_progress"})).unwrap();
        assert_eq!(near.id, first.id);
        tools(&mut t, 1);
        let far = update(&mut t, json!({"taskId": "1", "status": "completed"})).unwrap();
        assert_ne!(far.id, first.id);
        assert_eq!(steps(Some(far.clone())), [s("A", "completed")]);
        let next = create(&mut t, "2", "B").unwrap();
        assert_eq!(next.id, far.id, "one row until it is far again");
    }

    /// One step can take a hundred tool calls: the plan follows without a change, while it is open.
    #[test]
    fn an_open_plan_that_does_not_change_follows_the_turn() {
        let boards = TodoBoards::default();
        let mut t = boards.turn("t", false);
        let posted = |t: &mut TurnTodos, n: usize| {
            let mut rows = vec![];
            for _ in 0..n {
                assert!(!t.on_call("Bash", "b", &json!({"command": "ls"})));
                rows.extend(t.keep_near(5));
            }
            rows
        };
        assert!(posted(&mut t, 100).is_empty(), "no plan, no row");
        let first = create(&mut t, "1", "A").unwrap();
        let again = posted(&mut t, 100);
        assert_eq!(again.len(), 100 / REPOST_AFTER);
        assert!(
            again
                .iter()
                .all(|i| i.id != first.id && i.kind == first.kind)
        );
        let done = update(&mut t, json!({"taskId": "1", "status": "completed"})).unwrap();
        assert_eq!(
            done.id,
            again.last().unwrap().id,
            "a change goes to the last row"
        );
        assert!(posted(&mut t, 100).is_empty(), "nothing left to do");
    }

    /// Claude can create a task and start it in the same message, before any result came back.
    #[test]
    fn a_task_started_in_the_message_that_creates_it_is_followed() {
        let boards = TodoBoards::default();
        let mut t = boards.turn("t", false);
        assert!(t.on_call("TaskCreate", "a", &json!({"subject": "A"})));
        assert!(t.on_call(
            "TaskUpdate",
            "b",
            &json!({"taskId": "1", "status": "in_progress"})
        ));
        let done = |t: &mut TurnTodos, id: &str, result: Value| {
            t.on_result(("t", "r"), &json!({"tool_use_id": id}), &result, "", 5)
        };
        done(&mut t, "a", json!({"task": {"id": "1"}}));
        let started = done(&mut t, "b", json!({"success": true}));
        assert_eq!(steps(started), [s("A", "in_progress")]);
    }

    /// Random calls against a plain model of the list: same steps after each one, one item per change.
    #[test]
    fn a_long_random_session_matches_a_plain_model() {
        for seed in 0..200u64 {
            let mut state = seed;
            let mut rand = move |n: u64| {
                state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
                let mut z = state;
                z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
                z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
                (z ^ (z >> 31)) % n
            };
            let boards = TodoBoards::default();
            let mut t = boards.turn("t", false);
            let mut model: Vec<(String, String, String)> = vec![];
            let mut next_id = 1;
            for step in 0..300 {
                let before = model.clone();
                let id = (1 + rand(next_id)).to_string();
                let known = model.iter().any(|m| m.0 == id);
                let got = match rand(10) {
                    0..=2 => {
                        let (id, title) = (next_id.to_string(), format!("T{step}"));
                        next_id += 1;
                        if model.iter().all(|m| m.2 == "completed") {
                            model.clear();
                        }
                        model.push((id.clone(), title.clone(), "pending".into()));
                        create(&mut t, &id, &title)
                    }
                    3..=6 if known => {
                        let status = ["pending", "in_progress", "completed"][rand(3) as usize];
                        model.iter_mut().find(|m| m.0 == id).unwrap().2 = status.into();
                        update(&mut t, json!({"taskId": id, "status": status}))
                    }
                    7 if known => {
                        model.retain(|m| m.0 != id);
                        update(&mut t, json!({"taskId": id, "status": "deleted"}))
                    }
                    8 => {
                        t = boards.turn("t", true);
                        None
                    }
                    _ => {
                        let input = json!({"taskId": id, "status": "completed"});
                        assert!(known || !t.on_call("TaskUpdate", "x", &input));
                        None
                    }
                };
                let want: Vec<_> = model.iter().map(|m| s(&m.1, &m.2)).collect();
                match got {
                    Some(item) => assert_eq!(steps(Some(item)), want, "seed {seed} step {step}"),
                    None => assert_eq!(before, model, "seed {seed} step {step}: change not told"),
                }
            }
        }
    }

    #[test]
    fn the_id_comes_from_the_text_without_a_structured_result() {
        assert_eq!(
            id_in("Task #12 created successfully: A").as_deref(),
            Some("12")
        );
        assert_eq!(id_in("Task created"), None);
    }
}
