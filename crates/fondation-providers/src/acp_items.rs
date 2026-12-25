//! Timeline rows of an ACP turn, from the agent's `session/update` notifications (#7).
//!
//! Before this module every update that carried a text went into the reply, thoughts and
//! sub-agent text included, and a tool call left no row: the "Working" section of a running
//! OpenCode turn had nothing to open. [`AcpTimeline`] turns the updates into the item kinds
//! Claude and Codex rows use:
//!
//! | ACP update | Fondation |
//! |---|---|
//! | `agent_message_chunk` | `AssistantMessage` (one row per text segment) |
//! | `agent_thought_chunk` | `Reasoning` (one row per thought; its duration once it ends) |
//! | `tool_call`, `tool_call_update` of kind `execute` | `CommandExecution` + output |
//! | ... `edit`, `delete`, `move` | one `FileChange` per file |
//! | ... `search` with a pattern | `FileSearch` |
//! | ... any other kind | `DynamicTool` |
//! | `plan` | `TodoList` (one per turn, posted again every [`PLAN_REPOST_ROWS`] tools) |
//! | anything else, known or not | no row: a sign of life |
//!
//! A tool call is keyed by its `toolCallId`. Its updates carry only what changed, and agents
//! often open it before they know its input, so its rows are worked out again from everything
//! known so far, under the same ids. Updates of an OpenCode child session (a sub-agent) are not
//! the reply and get no row, as with Claude's sub-agents: the tool that started it shows.

use std::collections::HashMap;

use fondation_protocol::{TodoEntry, TurnItem, TurnItemKind};
use serde_json::Value;

use crate::ProviderEvent;
use crate::claude_todos::{is_open_plan, posted_again};
use crate::claude_tools::{replace_counts, stop_unfinished};
use crate::codex_items::diff_counts;

/// Most characters of a tool's arguments or title shown on its row.
const SUMMARY_MAX: usize = 120;
/// Rows after which an open plan is posted again, as with Codex: the apps open a chat on its
/// last 80 rows.
const PLAN_REPOST_ROWS: usize = 40;
/// A streaming thought is sent at most this often: agents send it word by word, and each version
/// carries the whole text.
const THOUGHT_EVERY_MS: i64 = 100;
/// `_meta` key OpenCode puts on the updates of a child session.
const CHILD_SESSION_META: &str = "opencode/child-session";

struct Thought {
    row: TurnItem,
    message: Option<String>,
    text: String,
    /// When the row was last sent; `None` before the first time.
    sent_at: Option<i64>,
}

/// Everything the agent said of one tool call.
struct Tool {
    rows: Vec<TurnItem>,
    name: Option<String>,
    title: String,
    kind: String,
    status: &'static str,
    input: Value,
    output: Value,
    content: Vec<Value>,
    locations: Vec<String>,
    /// Command output already sent.
    printed: String,
}

/// Rows of one ACP turn. Feed every `session/update` to [`AcpTimeline::observe`], then call
/// [`AcpTimeline::finish`] when the turn ends.
pub struct AcpTimeline {
    thread_id: String,
    run_id: String,
    cwd: String,
    /// Names of the MCP servers the session got: agents name their tools `<server>_<tool>`.
    servers: Vec<String>,
    /// The open text segment: row id, text and the agent's id of its last message.
    text_id: String,
    text: String,
    text_message: Option<String>,
    /// A tool or the plan moved since the last text: the next text is a new segment.
    text_break: bool,
    thought: Option<Thought>,
    tools: HashMap<String, Tool>,
    tool_order: Vec<String>,
    todo: Option<TurnItem>,
    tools_since_todo: usize,
}

fn new_id() -> String {
    format!("itm_{}", uuid::Uuid::now_v7().simple())
}

fn str_at<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
}

fn cut(s: &str) -> String {
    if s.chars().count() <= SUMMARY_MAX {
        return s.to_string();
    }
    format!("{}…", s.chars().take(SUMMARY_MAX).collect::<String>())
}

/// A command given as one string or as a list of words.
fn command_text(input: &Value) -> Option<String> {
    let v = input.get("command").or_else(|| input.get("cmd"))?;
    match v {
        Value::String(s) if !s.trim().is_empty() => Some(s.clone()),
        Value::Array(words) => Some(
            words
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join(" "),
        )
        .filter(|s| !s.is_empty()),
        _ => None,
    }
}

fn number_at(v: &Value, keys: &[&str]) -> Option<i64> {
    [v.get("metadata"), Some(v)]
        .into_iter()
        .flatten()
        .find_map(|o| keys.iter().find_map(|k| o.get(*k).and_then(Value::as_i64)))
}

impl Tool {
    fn new() -> Self {
        Self {
            rows: Vec::new(),
            name: None,
            title: String::new(),
            kind: String::new(),
            status: "running",
            input: Value::Null,
            output: Value::Null,
            content: Vec::new(),
            locations: Vec::new(),
            printed: String::new(),
        }
    }

    fn done(&self) -> bool {
        self.status != "running"
    }

    /// Takes in what an update says; what it leaves out stays.
    fn merge(&mut self, u: &Value) {
        if let Some(n) = str_at(u, "name") {
            self.name = Some(n.to_string());
        }
        if let Some(t) = str_at(u, "title") {
            // Agents without a `name` often open the call with the tool's name as its title.
            self.name.get_or_insert_with(|| t.to_string());
            self.title = t.to_string();
        }
        if let Some(k) = str_at(u, "kind") {
            self.kind = k.to_string();
        }
        // A late progress update never reopens a finished call.
        match str_at(u, "status") {
            Some("completed") => self.status = "completed",
            Some("failed") => self.status = "failed",
            _ => {}
        }
        if let Some(i) = u.get("rawInput").filter(|i| !i.is_null()) {
            self.input = i.clone();
        }
        if let Some(o) = u.get("rawOutput").filter(|o| !o.is_null()) {
            self.output = o.clone();
        }
        if let Some(c) = u.get("content").and_then(Value::as_array) {
            self.content = c.clone();
        }
        if let Some(l) = u.get("locations").and_then(Value::as_array) {
            self.locations = l
                .iter()
                .filter_map(|l| str_at(l, "path").map(str::to_string))
                .collect();
        }
    }

    /// Text the call printed: its text contents, else what the raw output holds.
    fn printed_text(&self) -> String {
        let shown = self
            .content
            .iter()
            .filter_map(|c| c.pointer("/content/text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n");
        if !shown.is_empty() {
            return shown;
        }
        self.output
            .as_str()
            .or_else(|| {
                ["output", "stdout", "aggregated_output"]
                    .iter()
                    .find_map(|k| self.output.get(*k).and_then(Value::as_str))
            })
            .unwrap_or("")
            .to_string()
    }

    /// One `FileChange` per file: from the agent's own per-file summary, else the diffs, else
    /// the paths it announced.
    fn file_changes(&self) -> Vec<TurnItemKind> {
        type Change = (String, (u32, u32), &'static str);
        let from_summary = |f: &Value| -> Option<Change> {
            let what = match str_at(f, "status") {
                Some("added") => "added",
                Some("deleted") => "deleted",
                _ => "modified",
            };
            let count = |k: &str| f.get(k).and_then(Value::as_u64).map(|n| n as u32);
            let counts = match (count("additions"), count("deletions")) {
                (Some(a), Some(d)) => (a, d),
                // A patch marks its lines, whatever happened to the file.
                _ => diff_counts("update", str_at(f, "patch").unwrap_or("")),
            };
            Some((str_at(f, "file")?.to_string(), counts, what))
        };
        let from_diff = |d: &Value| -> Option<Change> {
            if d.get("type").and_then(Value::as_str) != Some("diff") {
                return None;
            }
            let old = d.get("oldText").and_then(Value::as_str);
            let new = d.get("newText").and_then(Value::as_str).unwrap_or("");
            let what = match old {
                _ if self.kind == "delete" => "deleted",
                None => "added",
                Some(_) => "modified",
            };
            let counts = replace_counts(old.unwrap_or(""), new);
            Some((str_at(d, "path")?.to_string(), counts, what))
        };
        let summary = self.output.pointer("/metadata/files");
        let mut changes: Vec<Change> = summary
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(from_summary)
            .collect();
        if changes.is_empty() {
            changes = self.content.iter().filter_map(from_diff).collect();
        }
        if changes.is_empty() {
            let what = match self.kind.as_str() {
                "delete" => "deleted",
                _ => "modified",
            };
            let in_input = ["path", "filePath", "file_path"]
                .iter()
                .find_map(|k| str_at(&self.input, k).map(str::to_string));
            let paths = match in_input {
                Some(p) if self.locations.is_empty() => vec![p],
                _ => self.locations.clone(),
            };
            changes = paths.into_iter().map(|p| (p, (0, 0), what)).collect();
        }
        let mut files: Vec<Change> = Vec::new();
        for (path, (added, removed), what) in changes {
            match files.iter_mut().find(|f| f.0 == path) {
                Some(f) => {
                    f.1.0 += added;
                    f.1.1 += removed;
                }
                None => files.push((path, (added, removed), what)),
            }
        }
        let failed = self.status == "failed";
        files
            .into_iter()
            .map(|(path, (added, removed), what)| TurnItemKind::FileChange {
                path,
                added,
                removed,
                status: if failed { "failed" } else { what }.to_string(),
            })
            .collect()
    }

    /// The rows this call has now.
    fn kinds(&self, cwd: &str, servers: &[String], now: i64) -> Vec<TurnItemKind> {
        let label = self.name.as_deref().unwrap_or("tool");
        // `<server>_<tool>`, longest server name first.
        let server = servers
            .iter()
            .filter(|s| {
                label
                    .strip_prefix(s.as_str())
                    .is_some_and(|r| r.len() > 1 && r.starts_with(['_', '-', '.', '/', ':']))
            })
            .max_by_key(|s| s.len());
        if server.is_none() {
            match self.kind.as_str() {
                "execute" => {
                    let title = Some(self.title.clone()).filter(|t| !t.is_empty());
                    let exit = number_at(&self.output, &["exit", "exitCode", "exit_code"]);
                    let started = self.rows.first().map_or(now, |r| r.created_at_ms);
                    let ended = self.rows.first().and_then(|r| match r.kind {
                        TurnItemKind::CommandExecution { duration_ms, .. } => duration_ms,
                        _ => None,
                    });
                    return vec![TurnItemKind::CommandExecution {
                        // The row's own id: agents number their calls from one again.
                        command_id: String::new(),
                        command: command_text(&self.input)
                            .or(title)
                            .unwrap_or_else(|| label.to_string()),
                        cwd: str_at(&self.input, "cwd")
                            .or_else(|| str_at(&self.input, "workdir"))
                            .or(Some(cwd))
                            .map(str::to_string),
                        exit_code: self
                            .done()
                            .then(|| exit.unwrap_or((self.status == "failed").into()) as i32),
                        duration_ms: self
                            .done()
                            .then(|| ended.unwrap_or((now - started).max(0) as u64)),
                        background: false,
                    }];
                }
                "edit" | "delete" | "move" => {
                    let files = self.file_changes();
                    if !files.is_empty() {
                        return files;
                    }
                }
                "search" => {
                    let query = str_at(&self.input, "pattern")
                        .or_else(|| str_at(&self.input, "glob"))
                        .map(str::to_string);
                    if let Some(query) = query {
                        let matches = number_at(&self.output, &["matches", "count"]);
                        return vec![TurnItemKind::FileSearch {
                            query,
                            matches: matches.unwrap_or(0).max(0) as u32,
                            status: self.status.to_string(),
                        }];
                    }
                }
                _ => {}
            }
        }
        let name = server
            .and_then(|s| label.get(s.len() + 1..))
            .unwrap_or(label);
        let summary = if !self.title.is_empty() && self.title != label {
            self.title.clone()
        } else {
            match &self.input {
                Value::Object(o) if o.is_empty() => String::new(),
                input => crate::secret_arguments::row_text(input),
            }
        };
        vec![TurnItemKind::DynamicTool {
            name: cut(name),
            summary: cut(&summary),
            status: self.status.to_string(),
            server: server.cloned(),
            app_html: None,
        }]
    }
}

impl AcpTimeline {
    pub fn new(thread_id: &str, run_id: &str, cwd: &str, servers: Vec<String>) -> Self {
        Self {
            thread_id: thread_id.to_string(),
            run_id: run_id.to_string(),
            cwd: cwd.to_string(),
            servers,
            text_id: new_id(),
            text: String::new(),
            text_message: None,
            text_break: false,
            thought: None,
            tools: HashMap::new(),
            tool_order: Vec::new(),
            todo: None,
            tools_since_todo: 0,
        }
    }

    fn item(&self, id: String, kind: TurnItemKind, now: i64) -> TurnItem {
        TurnItem {
            id,
            thread_id: self.thread_id.clone(),
            run_id: self.run_id.clone(),
            ordinal: 0,
            created_at_ms: now,
            updated_at_ms: now,
            kind,
        }
    }

    fn text_event(&self, streaming: bool, now: i64) -> ProviderEvent {
        ProviderEvent::ItemUpserted(self.item(
            self.text_id.clone(),
            TurnItemKind::AssistantMessage {
                text: self.text.clone(),
                streaming,
            },
            now,
        ))
    }

    /// Ends the open text row; the next text opens a new one.
    fn close_text(&mut self, now: i64, out: &mut Vec<ProviderEvent>) {
        if !self.text.trim().is_empty() {
            out.push(self.text_event(false, now));
            self.text_id = new_id();
        }
        self.text.clear();
        self.text_message = None;
        self.text_break = false;
    }

    /// Ends the open thought: its last words and how long it took.
    fn close_thought(&mut self, now: i64, out: &mut Vec<ProviderEvent>) {
        let Some(mut t) = self.thought.take() else {
            return;
        };
        if t.text.trim().is_empty() {
            return;
        }
        t.row.kind = TurnItemKind::Reasoning {
            text: t.text.trim().to_string(),
            duration_ms: Some((now - t.row.created_at_ms).max(0) as u64),
            collapsed: true,
        };
        t.row.updated_at_ms = now;
        out.push(ProviderEvent::ItemUpserted(t.row));
    }

    /// Rows and output for one `session/update` (`params.update`). Empty when it shows nothing.
    pub fn observe(&mut self, update: &Value, now: i64) -> Vec<ProviderEvent> {
        let mut out = Vec::new();
        let child = update
            .get("_meta")
            .is_some_and(|m| m.get(CHILD_SESSION_META).is_some_and(|c| !c.is_null()));
        if child {
            return out;
        }
        match update.get("sessionUpdate").and_then(Value::as_str) {
            Some("agent_message_chunk") => self.on_text(update, now, &mut out),
            Some("agent_thought_chunk") => self.on_thought(update, now, &mut out),
            Some("tool_call" | "tool_call_update") => self.on_tool(update, now, &mut out),
            Some("plan") => self.on_plan(update, now, &mut out),
            _ => {}
        }
        out
    }

    fn on_text(&mut self, u: &Value, now: i64, out: &mut Vec<ProviderEvent>) {
        let Some(chunk) = u
            .pointer("/content/text")
            .and_then(Value::as_str)
            .filter(|c| !c.is_empty())
        else {
            return;
        };
        self.close_thought(now, out);
        if self.text_break {
            self.close_text(now, out);
        }
        // Blank lines between a tool and the text are not a text yet.
        let chunk = match self.text.is_empty() {
            true => chunk.trim_start_matches(['\n', '\r']),
            false => chunk,
        };
        let message = str_at(u, "messageId").map(str::to_string);
        if message.is_some() {
            if self.text_message.is_some() && self.text_message != message && !self.text.is_empty()
            {
                self.text.truncate(self.text.trim_end().len());
                self.text.push_str("\n\n");
            }
            self.text_message = message;
        }
        self.text.push_str(chunk);
        if !self.text.trim().is_empty() {
            out.push(self.text_event(true, now));
        }
    }

    fn on_thought(&mut self, u: &Value, now: i64, out: &mut Vec<ProviderEvent>) {
        let Some(chunk) = u
            .pointer("/content/text")
            .and_then(Value::as_str)
            .filter(|c| !c.is_empty())
        else {
            return;
        };
        let message = str_at(u, "messageId").map(str::to_string);
        let mut t = self.thought.take().unwrap_or_else(|| Thought {
            row: self.item(
                new_id(),
                TurnItemKind::Reasoning {
                    text: String::new(),
                    duration_ms: None,
                    collapsed: true,
                },
                now,
            ),
            message: message.clone(),
            text: String::new(),
            sent_at: None,
        });
        if message.is_some() && t.message != message {
            t.text.truncate(t.text.trim_end().len());
            if !t.text.is_empty() {
                t.text.push_str("\n\n");
            }
            t.message = message;
        }
        t.text.push_str(chunk);
        let due = t.sent_at.is_none_or(|at| now - at >= THOUGHT_EVERY_MS);
        if due && !t.text.trim().is_empty() {
            if t.sent_at.is_none() {
                self.close_text(now, out);
            }
            t.sent_at = Some(now);
            t.row.updated_at_ms = now;
            t.row.kind = TurnItemKind::Reasoning {
                text: t.text.trim().to_string(),
                duration_ms: None,
                collapsed: true,
            };
            out.push(ProviderEvent::ItemUpserted(t.row.clone()));
        }
        self.thought = Some(t);
    }

    fn on_tool(&mut self, u: &Value, now: i64, out: &mut Vec<ProviderEvent>) {
        let Some(call) = str_at(u, "toolCallId").map(str::to_string) else {
            return;
        };
        let opened = !self.tools.contains_key(&call);
        let mut tool = self.tools.remove(&call).unwrap_or_else(Tool::new);
        let was_done = tool.done();
        tool.merge(u);
        // The plan has its own row.
        let plan_tool = tool
            .name
            .as_deref()
            .is_some_and(|n| matches!(n, "todowrite" | "todoread"));
        if !plan_tool {
            if opened {
                self.close_thought(now, out);
                self.close_text(now, out);
                self.tool_order.push(call.clone());
            }
            self.sync_rows(&mut tool, now, out);
            if tool.done() && !was_done {
                self.tools_since_todo += tool.rows.len().max(1);
                self.keep_plan_near(now, out);
            }
        }
        self.text_break = !self.text.is_empty();
        self.tools.insert(call, tool);
    }

    /// Brings the rows of a call up to date, in place, and sends the ones that changed.
    fn sync_rows(&self, tool: &mut Tool, now: i64, out: &mut Vec<ProviderEvent>) {
        let kinds = tool.kinds(&self.cwd, &self.servers, now);
        for (n, mut kind) in kinds.into_iter().enumerate() {
            let id = match tool.rows.get(n) {
                Some(r) => r.id.clone(),
                None => new_id(),
            };
            let is_command = if let TurnItemKind::CommandExecution { command_id, .. } = &mut kind {
                *command_id = id.clone();
                true
            } else {
                false
            };
            let changed = tool.rows.get(n).is_none_or(|r| r.kind != kind);
            // The output comes before the row that says the command ended.
            let printed = match is_command {
                true => tool.printed_text(),
                false => String::new(),
            };
            let fresh = printed
                .strip_prefix(tool.printed.as_str())
                .filter(|f| !f.is_empty())
                .map(|f| f.as_bytes().to_vec());
            let opening = tool.rows.get(n).is_none();
            let row = match tool.rows.get_mut(n) {
                Some(r) => {
                    r.kind = kind;
                    if changed {
                        r.updated_at_ms = now;
                    }
                    r.clone()
                }
                None => {
                    let r = self.item(id.clone(), kind, now);
                    tool.rows.push(r.clone());
                    r
                }
            };
            if let Some(data) = fresh {
                if opening {
                    let mut started = row.clone();
                    if let TurnItemKind::CommandExecution {
                        exit_code,
                        duration_ms,
                        ..
                    } = &mut started.kind
                    {
                        *exit_code = None;
                        *duration_ms = None;
                    }
                    out.push(ProviderEvent::ItemUpserted(started));
                }
                out.push(ProviderEvent::CommandOutput {
                    command_id: id,
                    data,
                });
                tool.printed = printed;
            }
            if changed {
                out.push(ProviderEvent::ItemUpserted(row));
            }
        }
    }

    fn on_plan(&mut self, u: &Value, now: i64, out: &mut Vec<ProviderEvent>) {
        let items: Vec<TodoEntry> = u
            .get("entries")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|e| {
                Some(TodoEntry {
                    title: str_at(e, "content")?.to_string(),
                    status: match str_at(e, "status") {
                        Some("completed") => "completed",
                        Some("in_progress") => "in_progress",
                        _ => "pending",
                    }
                    .to_string(),
                })
            })
            .collect();
        if items.is_empty() {
            return;
        }
        let kind = TurnItemKind::TodoList { items };
        let row = match self.todo.take() {
            Some(mut row) => {
                row.kind = kind;
                row.updated_at_ms = now;
                row
            }
            None => {
                self.close_thought(now, out);
                self.close_text(now, out);
                self.tools_since_todo = 0;
                self.item(new_id(), kind, now)
            }
        };
        out.push(ProviderEvent::ItemUpserted(row.clone()));
        self.todo = Some(row);
        self.text_break = !self.text.is_empty();
    }

    fn keep_plan_near(&mut self, now: i64, out: &mut Vec<ProviderEvent>) {
        if self.tools_since_todo < PLAN_REPOST_ROWS {
            return;
        }
        if let Some(row) = self.todo.as_mut().filter(|t| is_open_plan(t)) {
            *row = posted_again(row, now);
            out.push(ProviderEvent::ItemUpserted(row.clone()));
            self.tools_since_todo = 0;
        }
    }

    /// The turn ended: the open text and thought are closed, tools that never ended stop.
    pub fn finish(&mut self, now: i64) -> Vec<ProviderEvent> {
        let mut out = Vec::new();
        self.close_thought(now, &mut out);
        self.close_text(now, &mut out);
        for call in &self.tool_order {
            for row in self
                .tools
                .get_mut(call)
                .into_iter()
                .flat_map(|t| &mut t.rows)
            {
                if stop_unfinished(row, now) {
                    out.push(ProviderEvent::ItemUpserted(row.clone()));
                }
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn timeline() -> AcpTimeline {
        AcpTimeline::new(
            "t",
            "r",
            "/w",
            vec!["fondation".into(), "fondation-memory".into()],
        )
    }

    fn items(events: Vec<ProviderEvent>) -> Vec<TurnItem> {
        events
            .into_iter()
            .filter_map(|e| match e {
                ProviderEvent::ItemUpserted(i) => Some(i),
                _ => None,
            })
            .collect()
    }

    fn chunk(kind: &str, message: &str, text: &str) -> Value {
        json!({ "sessionUpdate": kind, "messageId": message,
                "content": { "type": "text", "text": text } })
    }

    #[test]
    fn the_text_after_a_tool_is_a_new_row_and_a_new_message_a_paragraph() {
        let mut t = timeline();
        t.observe(&chunk("agent_message_chunk", "m1", "Je lance "), 1);
        t.observe(&chunk("agent_message_chunk", "m1", "la compilation."), 2);
        let two = items(t.observe(&chunk("agent_message_chunk", "m2", "Encore."), 3));
        assert!(
            matches!(&two[0].kind, TurnItemKind::AssistantMessage { text, .. }
            if text == "Je lance la compilation.\n\nEncore.")
        );
        let call = json!({ "sessionUpdate": "tool_call", "toolCallId": "1", "title": "x" });
        let closed = items(t.observe(&call, 4));
        assert_eq!(closed[0].id, two[0].id);
        assert!(matches!(
            closed[0].kind,
            TurnItemKind::AssistantMessage {
                streaming: false,
                ..
            }
        ));
        let after = items(t.observe(&chunk("agent_message_chunk", "m2", "\n\nLa fiche"), 5));
        assert_ne!(after[0].id, two[0].id);
        assert!(
            matches!(&after[0].kind, TurnItemKind::AssistantMessage { text, .. }
            if text == "La fiche")
        );
    }

    #[test]
    fn a_thought_streams_in_one_row_without_a_version_per_word() {
        let mut t = timeline();
        let mut sent = Vec::new();
        for n in 0..50 {
            sent.extend(items(t.observe(
                &chunk("agent_thought_chunk", "r0", &format!("w{n} ")),
                1_000 + n * 10,
            )));
        }
        assert_eq!(sent.len(), 5, "at most one every 100 ms");
        let end = items(t.observe(&chunk("agent_message_chunk", "m", "Done."), 1_600));
        assert!(sent.iter().chain(&end[..1]).all(|i| i.id == sent[0].id));
        let TurnItemKind::Reasoning {
            text, duration_ms, ..
        } = &end[0].kind
        else {
            panic!("{end:?}")
        };
        assert!(text.ends_with("w49"), "nothing lost: {text}");
        assert_eq!(*duration_ms, Some(600));
        // An empty thought never gets a row.
        let mut t = timeline();
        assert!(
            t.observe(&chunk("agent_thought_chunk", "r0", " "), 1)
                .is_empty()
        );
        assert!(t.finish(2).is_empty());
    }

    #[test]
    fn mcp_tools_name_their_server() {
        let mut t = timeline();
        let call = json!({ "sessionUpdate": "tool_call", "toolCallId": "1",
            "name": "fondation-memory_memory_recall", "title": "fondation-memory_memory_recall",
            "kind": "other", "rawInput": { "query": "tests" } });
        let row = &items(t.observe(&call, 1))[0];
        assert!(
            matches!(&row.kind, TurnItemKind::DynamicTool { name, server, summary, .. }
            if name == "memory_recall" && server.as_deref() == Some("fondation-memory")
                && summary == r#"{"query":"tests"}"#)
        );
    }

    #[test]
    fn the_row_of_a_tool_hides_a_secret_argument() {
        let mut t = timeline();
        let call = json!({ "sessionUpdate": "tool_call", "toolCallId": "1", "name": "add_page",
            "title": "add_page", "kind": "other",
            "rawInput": { "page": "Album", "api_token": "example" } });
        let row = &items(t.observe(&call, 1))[0];
        assert!(
            matches!(&row.kind, TurnItemKind::DynamicTool { summary, .. }
            if summary == r#"{"api_token":"hidden","page":"Album"}"#)
        );
    }

    #[test]
    fn command_output_comes_once_and_before_the_end() {
        let mut t = timeline();
        let say = |status: &str, text: &str| {
            json!({ "sessionUpdate": "tool_call_update", "toolCallId": "1", "kind": "execute",
                "status": status, "rawInput": { "command": "make" },
                "content": [{ "type": "content", "content": { "type": "text", "text": text } }] })
        };
        let mut all = Vec::new();
        for (status, text) in [
            ("in_progress", "a\n"),
            ("in_progress", "a\nb\n"),
            ("failed", "a\nb\n"),
            ("in_progress", "a\nb\n"),
        ] {
            all.extend(t.observe(&say(status, text), 1));
        }
        let output: Vec<u8> = all
            .iter()
            .filter_map(|e| match e {
                ProviderEvent::CommandOutput { data, .. } => Some(data.clone()),
                _ => None,
            })
            .flatten()
            .collect();
        assert_eq!(output, b"a\nb\n");
        let last = items(all).pop().unwrap();
        let TurnItemKind::CommandExecution {
            command_id,
            exit_code,
            ..
        } = &last.kind
        else {
            panic!("{last:?}")
        };
        assert_eq!(*exit_code, Some(1), "a finished call stays finished");
        assert_eq!(command_id, &last.id);
        assert!(items(t.finish(9)).is_empty());
    }

    #[test]
    fn the_agents_file_summary_wins_over_whole_file_diffs() {
        let mut t = timeline();
        let done = json!({ "sessionUpdate": "tool_call_update", "toolCallId": "1", "kind": "edit",
            "status": "completed",
            "content": [{ "type": "diff", "path": "/w/a", "oldText": "1\n2\n3\n", "newText": "0\n2\n4\n" }],
            "rawOutput": { "metadata": { "files": [
                { "file": "a", "status": "modified", "patch": "@@\n-1\n+0\n 2\n-3\n+4\n" },
                { "file": "b", "status": "added", "additions": 7, "deletions": 0 } ] } } });
        let kinds: Vec<_> = items(t.observe(&done, 1))
            .into_iter()
            .map(|i| match i.kind {
                TurnItemKind::FileChange {
                    path,
                    added,
                    removed,
                    status,
                } => (path, added, removed, status),
                other => panic!("{other:?}"),
            })
            .collect();
        assert_eq!(
            kinds,
            [
                ("a".into(), 2, 2, "modified".into()),
                ("b".into(), 7, 0, "added".into())
            ]
        );
    }
}
