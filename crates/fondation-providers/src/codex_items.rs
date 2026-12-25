//! Timeline rows of a Codex turn, from the app-server's item notifications.
//!
//! Before this module a Codex turn only showed its answer text: commands, file changes,
//! reasoning, MCP calls, web searches and the plan never reached the timeline (E2E pilot
//! 2026-12-15). Codex reports each step as a `ThreadItem` (`item/started`, then
//! `item/completed`) plus deltas; [`CodexTimeline`] turns them into the item kinds Claude rows
//! use, so a Codex thread reads like a native Codex thread:
//!
//! | Codex | Fondation |
//! |---|---|
//! | `agentMessage` + `item/agentMessage/delta` | `AssistantMessage` (one row per text segment) |
//! | `commandExecution` + `item/commandExecution/outputDelta` | `CommandExecution` + output |
//! | `fileChange` | one `FileChange` per file, with its +/- line counts |
//! | `reasoning` + `item/reasoning/*Delta` | `Reasoning` (empty ones dropped) |
//! | `mcpToolCall`, `dynamicToolCall` | `DynamicTool` |
//! | `webSearch` | `WebSearch` |
//! | `plan` + `item/plan/delta` | `ProposedPlan` |
//! | `turn/plan/updated` | `TodoList` (one per turn, updated in place, posted again every [`PLAN_REPOST_ROWS`] rows) |
//!
//! Text and tools interleave in true order: a text segment is closed when a tool, a reasoning
//! row or the plan starts, and the next text opens a new row. Agent messages with nothing in
//! between stay in one row, as separate paragraphs.

use std::collections::{HashMap, HashSet};

use fondation_protocol::{TodoEntry, TurnItem, TurnItemKind};
use serde_json::Value;

use crate::ProviderEvent;
use crate::claude_todos::{is_open_plan, posted_again};
use crate::codex_approvals::unwrap_shell;

/// Most characters of a tool's arguments shown on its row.
const SUMMARY_MAX: usize = 120;

#[derive(Default)]
struct ReasoningState {
    item_id: String,
    summary: Vec<String>,
    content: Vec<String>,
    created_ms: i64,
    emitted: bool,
}

impl ReasoningState {
    fn text(&self) -> String {
        let join = |parts: &[String]| {
            parts
                .iter()
                .map(|p| p.trim())
                .filter(|p| !p.is_empty())
                .collect::<Vec<_>>()
                .join("\n\n")
        };
        let summary = join(&self.summary);
        if summary.is_empty() {
            join(&self.content)
        } else {
            summary
        }
    }
}

/// Rows after which an open plan is posted again, further down: the apps open a chat on its last 80
/// rows and show the last plan of a turn.
const PLAN_REPOST_ROWS: usize = 40;

/// Rows of one Codex turn. Feed every app-server message to [`CodexTimeline::observe`], then call
/// [`CodexTimeline::finish`] when the turn ends.
pub struct CodexTimeline {
    thread_id: String,
    run_id: String,
    cwd: String,
    /// Rows by Codex item id (a `fileChange` has one row per file).
    tools: HashMap<String, Vec<TurnItem>>,
    /// Codex item ids in the order they started.
    tool_order: Vec<String>,
    /// Commands whose output came as deltas (else the completed item's output is sent).
    output_streamed: HashSet<String>,
    /// Row of the open text segment and its agent messages (Codex id, text).
    seg_id: String,
    seg_parts: Vec<(String, String)>,
    /// Agent messages of segments already closed (a late `item/completed` must not repeat them).
    closed_messages: HashSet<String>,
    reasoning: HashMap<String, ReasoningState>,
    plans: HashMap<String, (TurnItem, String)>,
    todo: Option<TurnItem>,
    /// Codex items completed since `todo` was posted.
    items_since_todo: usize,
}

fn new_id() -> String {
    format!("itm_{}", uuid::Uuid::now_v7().simple())
}

fn str_at<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str)
}

fn cut(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        s.to_string()
    } else {
        format!("{}…", s.chars().take(max).collect::<String>())
    }
}

/// Lines added and removed by one Codex file change (`kind.type` add, delete or update).
pub fn diff_counts(kind: &str, diff: &str) -> (u32, u32) {
    let lines = diff.lines().count() as u32;
    match kind {
        "add" => (lines, 0),
        "delete" => (0, lines),
        _ => {
            let mut added = 0;
            let mut removed = 0;
            for l in diff.lines() {
                if l.starts_with('+') && !l.starts_with("+++") {
                    added += 1;
                } else if l.starts_with('-') && !l.starts_with("---") {
                    removed += 1;
                }
            }
            (added, removed)
        }
    }
}

/// Row status of a file change: what happened to the file, or how the change ended.
fn file_status(kind: &str, codex_status: &str) -> String {
    match codex_status {
        "failed" => "failed".into(),
        "declined" => "denied".into(),
        _ => match kind {
            "add" => "added".into(),
            "delete" => "deleted".into(),
            _ => "modified".into(),
        },
    }
}

fn tool_status(codex_status: &str) -> String {
    match codex_status {
        "completed" => "completed".into(),
        "failed" => "failed".into(),
        "declined" => "declined".into(),
        _ => "running".into(),
    }
}

fn todo_status(codex_status: &str) -> String {
    match codex_status {
        "completed" => "completed".into(),
        "inProgress" | "in_progress" => "in_progress".into(),
        _ => "pending".into(),
    }
}

fn elapsed(item: &Value) -> Option<u64> {
    if let Some(d) = item.get("durationMs").and_then(Value::as_u64) {
        return Some(d);
    }
    let start = item.get("startedAtMs").and_then(Value::as_i64)?;
    let end = item.get("completedAtMs").and_then(Value::as_i64)?;
    Some((end - start).max(0) as u64)
}

fn args_summary(args: Option<&Value>) -> String {
    args.map_or(String::new(), |a| {
        cut(&crate::secret_arguments::row_text(a), SUMMARY_MAX)
    })
}

impl CodexTimeline {
    pub fn new(thread_id: &str, run_id: &str, cwd: &str) -> Self {
        Self {
            thread_id: thread_id.to_string(),
            run_id: run_id.to_string(),
            cwd: cwd.to_string(),
            tools: HashMap::new(),
            tool_order: Vec::new(),
            output_streamed: HashSet::new(),
            seg_id: new_id(),
            seg_parts: Vec::new(),
            closed_messages: HashSet::new(),
            reasoning: HashMap::new(),
            plans: HashMap::new(),
            todo: None,
            items_since_todo: 0,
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

    /// Text of the open segment: its agent messages, one paragraph each.
    fn seg_text(&self) -> String {
        self.seg_parts
            .iter()
            .map(|(_, t)| t.as_str())
            .filter(|t| !t.is_empty())
            .collect::<Vec<_>>()
            .join("\n\n")
    }

    /// Whether the turn wrote any answer text yet.
    pub fn has_text(&self) -> bool {
        !self.seg_text().is_empty()
    }

    fn seg_event(&self, streaming: bool, now: i64) -> ProviderEvent {
        ProviderEvent::ItemUpserted(self.item(
            self.seg_id.clone(),
            TurnItemKind::AssistantMessage {
                text: self.seg_text(),
                streaming,
            },
            now,
        ))
    }

    /// Ends the open text segment (its row stops streaming); the next text opens a new row.
    fn close_segment(&mut self, now: i64, out: &mut Vec<ProviderEvent>) {
        if self.has_text() {
            out.push(self.seg_event(false, now));
            self.seg_id = new_id();
        }
        for (id, _) in self.seg_parts.drain(..) {
            self.closed_messages.insert(id);
        }
    }

    fn message_part(&mut self, codex_id: &str) -> &mut String {
        let at = match self.seg_parts.iter().position(|(id, _)| id == codex_id) {
            Some(i) => i,
            None => {
                self.seg_parts.push((codex_id.to_string(), String::new()));
                self.seg_parts.len() - 1
            }
        };
        &mut self.seg_parts[at].1
    }

    /// Paths of the `fileChange` item `codex_item_id` (for its approval card).
    pub fn file_paths(&self, codex_item_id: &str) -> Vec<String> {
        self.tools
            .get(codex_item_id)
            .map(|rows| {
                rows.iter()
                    .filter_map(|r| match &r.kind {
                        TurnItemKind::FileChange { path, .. } => Some(path.clone()),
                        _ => None,
                    })
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Rows and output for one app-server message (notifications only; requests are handled by
    /// the adapter).
    pub fn observe(&mut self, v: &Value, now: i64) -> Vec<ProviderEvent> {
        let mut out = Vec::new();
        let Some(method) = v.get("method").and_then(Value::as_str) else {
            return out;
        };
        if v.get("id").is_some() {
            return out;
        }
        let p = v.get("params").cloned().unwrap_or(Value::Null);
        match method {
            "item/agentMessage/delta" => {
                let Some(delta) = str_at(&p, "delta") else {
                    return out;
                };
                let codex_id = str_at(&p, "itemId").unwrap_or("message").to_string();
                if self.closed_messages.contains(&codex_id) {
                    return out;
                }
                self.message_part(&codex_id).push_str(delta);
                if self.has_text() {
                    out.push(self.seg_event(true, now));
                }
            }
            "item/started" | "item/completed" => {
                let completed = method == "item/completed";
                if let Some(item) = p.get("item") {
                    self.on_item(item, completed, now, &mut out);
                    if completed {
                        // A file change has one row per file.
                        let rows = str_at(item, "id").and_then(|id| self.tools.get(id));
                        self.items_since_todo += rows.map_or(1, |r| r.len().max(1));
                        self.keep_plan_near(now, &mut out);
                    }
                }
            }
            "item/commandExecution/outputDelta" => {
                if let (Some(id), Some(delta)) = (str_at(&p, "itemId"), str_at(&p, "delta"))
                    && !delta.is_empty()
                {
                    self.output_streamed.insert(id.to_string());
                    out.push(ProviderEvent::CommandOutput {
                        command_id: id.to_string(),
                        data: delta.as_bytes().to_vec(),
                    });
                }
            }
            "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta" => {
                let (Some(id), Some(delta)) = (str_at(&p, "itemId"), str_at(&p, "delta")) else {
                    return out;
                };
                let summary = method.ends_with("summaryTextDelta");
                let index = p
                    .get(if summary {
                        "summaryIndex"
                    } else {
                        "contentIndex"
                    })
                    .and_then(Value::as_u64)
                    .unwrap_or(0) as usize;
                let st = self.reasoning_state(id, now);
                let parts = if summary {
                    &mut st.summary
                } else {
                    &mut st.content
                };
                while parts.len() <= index {
                    parts.push(String::new());
                }
                parts[index].push_str(delta);
                self.emit_reasoning(id, None, now, &mut out);
            }
            "item/plan/delta" => {
                let (Some(id), Some(delta)) = (str_at(&p, "itemId"), str_at(&p, "delta")) else {
                    return out;
                };
                let mut text = self
                    .plans
                    .get(id)
                    .map(|(_, t)| t.clone())
                    .unwrap_or_default();
                text.push_str(delta);
                self.emit_plan(id, text, now, &mut out);
            }
            "turn/plan/updated" => {
                let steps: Vec<TodoEntry> = p
                    .get("plan")
                    .and_then(Value::as_array)
                    .map(|a| {
                        a.iter()
                            .filter_map(|s| {
                                Some(TodoEntry {
                                    title: str_at(s, "step")?.to_string(),
                                    status: todo_status(str_at(s, "status").unwrap_or("")),
                                })
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                if steps.is_empty() {
                    return out;
                }
                let mut item = match self.todo.take() {
                    Some(t) => t,
                    None => {
                        self.close_segment(now, &mut out);
                        self.items_since_todo = 0;
                        self.item(new_id(), TurnItemKind::TodoList { items: vec![] }, now)
                    }
                };
                item.kind = TurnItemKind::TodoList { items: steps };
                item.updated_at_ms = now;
                out.push(ProviderEvent::ItemUpserted(item.clone()));
                self.todo = Some(item);
            }
            _ => {}
        }
        out
    }

    fn keep_plan_near(&mut self, now: i64, out: &mut Vec<ProviderEvent>) {
        if self.items_since_todo < PLAN_REPOST_ROWS {
            return;
        }
        if let Some(item) = self.todo.as_mut().filter(|t| is_open_plan(t)) {
            *item = posted_again(item, now);
            out.push(ProviderEvent::ItemUpserted(item.clone()));
            self.items_since_todo = 0;
        }
    }

    fn reasoning_state(&mut self, codex_id: &str, now: i64) -> &mut ReasoningState {
        self.reasoning
            .entry(codex_id.to_string())
            .or_insert_with(|| ReasoningState {
                item_id: new_id(),
                created_ms: now,
                ..Default::default()
            })
    }

    /// Sends the reasoning row once it has text (an empty reasoning never gets a row).
    fn emit_reasoning(
        &mut self,
        codex_id: &str,
        duration_ms: Option<u64>,
        now: i64,
        out: &mut Vec<ProviderEvent>,
    ) {
        let Some(st) = self.reasoning.get(codex_id) else {
            return;
        };
        let text = st.text();
        if text.is_empty() {
            return;
        }
        if !st.emitted {
            self.close_segment(now, out);
        }
        let st = self.reasoning.get_mut(codex_id).expect("present");
        st.emitted = true;
        let item = TurnItem {
            id: st.item_id.clone(),
            thread_id: self.thread_id.clone(),
            run_id: self.run_id.clone(),
            ordinal: 0,
            created_at_ms: st.created_ms,
            updated_at_ms: now,
            kind: TurnItemKind::Reasoning {
                text,
                duration_ms,
                collapsed: true,
            },
        };
        out.push(ProviderEvent::ItemUpserted(item));
    }

    fn emit_plan(&mut self, codex_id: &str, text: String, now: i64, out: &mut Vec<ProviderEvent>) {
        if text.trim().is_empty() {
            return;
        }
        let mut item = match self.plans.remove(codex_id) {
            Some((item, _)) => item,
            None => {
                self.close_segment(now, out);
                self.item(
                    new_id(),
                    TurnItemKind::ProposedPlan {
                        title: "Plan".into(),
                        markdown: String::new(),
                        approved: None,
                    },
                    now,
                )
            }
        };
        item.kind = TurnItemKind::ProposedPlan {
            title: "Plan".into(),
            markdown: text.clone(),
            approved: None,
        };
        item.updated_at_ms = now;
        out.push(ProviderEvent::ItemUpserted(item.clone()));
        self.plans.insert(codex_id.to_string(), (item, text));
    }

    /// Opens the rows of a tool item the first time it is seen.
    fn open_tool(
        &mut self,
        codex_id: &str,
        rows: Vec<TurnItem>,
        now: i64,
        out: &mut Vec<ProviderEvent>,
    ) {
        self.close_segment(now, out);
        for r in &rows {
            out.push(ProviderEvent::ItemUpserted(r.clone()));
        }
        self.tool_order.push(codex_id.to_string());
        self.tools.insert(codex_id.to_string(), rows);
    }

    fn on_item(&mut self, item: &Value, completed: bool, now: i64, out: &mut Vec<ProviderEvent>) {
        let Some(codex_id) = str_at(item, "id").map(str::to_string) else {
            return;
        };
        let ty = str_at(item, "type").unwrap_or("");
        match ty {
            "agentMessage" => {
                // The completed text is authoritative: deltas can differ from it.
                let text = str_at(item, "text").unwrap_or("");
                if completed && !text.is_empty() && !self.closed_messages.contains(&codex_id) {
                    *self.message_part(&codex_id) = text.to_string();
                    // Written: the apps show that the turn goes on (#7). A later message of the
                    // same row marks it as being written again.
                    out.push(self.seg_event(false, now));
                }
            }
            "reasoning" => {
                let st = self.reasoning_state(&codex_id, now);
                if completed {
                    let strings = |k: &str| -> Vec<String> {
                        item.get(k)
                            .and_then(Value::as_array)
                            .map(|a| {
                                a.iter()
                                    .filter_map(Value::as_str)
                                    .map(String::from)
                                    .collect()
                            })
                            .unwrap_or_default()
                    };
                    let summary = strings("summary");
                    let content = strings("content");
                    if summary.iter().any(|s| !s.trim().is_empty()) {
                        st.summary = summary;
                    }
                    if content.iter().any(|s| !s.trim().is_empty()) {
                        st.content = content;
                    }
                    let duration = elapsed(item);
                    self.emit_reasoning(&codex_id, duration, now, out);
                }
            }
            "plan" => {
                if completed {
                    let text = str_at(item, "text").unwrap_or("").to_string();
                    self.emit_plan(&codex_id, text, now, out);
                }
            }
            "commandExecution" => self.on_command(&codex_id, item, completed, now, out),
            "fileChange" => self.on_file_change(&codex_id, item, completed, now, out),
            "mcpToolCall" | "dynamicToolCall" => {
                let status = tool_status(str_at(item, "status").unwrap_or("inProgress"));
                let status = if completed && status == "running" {
                    "completed".to_string()
                } else {
                    status
                };
                let server = if ty == "mcpToolCall" {
                    str_at(item, "server")
                } else {
                    str_at(item, "namespace")
                }
                .map(String::from);
                let kind = TurnItemKind::DynamicTool {
                    name: str_at(item, "tool").unwrap_or("tool").to_string(),
                    summary: args_summary(item.get("arguments")),
                    status,
                    server,
                    app_html: None,
                };
                self.upsert_single(&codex_id, kind, now, out);
            }
            "webSearch" => {
                let query = str_at(item, "query")
                    .filter(|q| !q.is_empty())
                    .or_else(|| item.pointer("/action/query").and_then(Value::as_str))
                    .or_else(|| item.pointer("/action/url").and_then(Value::as_str))
                    .unwrap_or("")
                    .to_string();
                let results = item
                    .get("results")
                    .and_then(Value::as_array)
                    .map(|a| a.len() as u32)
                    .unwrap_or(0);
                self.upsert_single(
                    &codex_id,
                    TurnItemKind::WebSearch {
                        query,
                        results,
                        status: if completed { "completed" } else { "running" }.into(),
                    },
                    now,
                    out,
                );
            }
            _ => {}
        }
    }

    /// Opens or updates the single row of a tool item.
    fn upsert_single(
        &mut self,
        codex_id: &str,
        kind: TurnItemKind,
        now: i64,
        out: &mut Vec<ProviderEvent>,
    ) {
        if let Some(rows) = self.tools.get_mut(codex_id) {
            if let Some(row) = rows.first_mut()
                && row.kind != kind
            {
                row.kind = kind;
                row.updated_at_ms = now;
                out.push(ProviderEvent::ItemUpserted(row.clone()));
            }
            return;
        }
        let row = self.item(new_id(), kind, now);
        self.open_tool(codex_id, vec![row], now, out);
    }

    fn on_command(
        &mut self,
        codex_id: &str,
        item: &Value,
        completed: bool,
        now: i64,
        out: &mut Vec<ProviderEvent>,
    ) {
        if !self.tools.contains_key(codex_id) {
            let kind = TurnItemKind::CommandExecution {
                command_id: codex_id.to_string(),
                command: unwrap_shell(str_at(item, "command").unwrap_or("")),
                cwd: str_at(item, "cwd")
                    .map(String::from)
                    .or_else(|| Some(self.cwd.clone())),
                exit_code: None,
                duration_ms: None,
                background: false,
            };
            let row = self.item(new_id(), kind, now);
            self.open_tool(codex_id, vec![row], now, out);
        }
        if !completed {
            return;
        }
        let status = str_at(item, "status").unwrap_or("completed");
        if !self.output_streamed.contains(codex_id)
            && let Some(o) = str_at(item, "aggregatedOutput").filter(|o| !o.is_empty())
        {
            out.push(ProviderEvent::CommandOutput {
                command_id: codex_id.to_string(),
                data: o.as_bytes().to_vec(),
            });
        }
        let code = item
            .get("exitCode")
            .and_then(Value::as_i64)
            .map(|c| c as i32)
            .unwrap_or(match status {
                "completed" => 0,
                _ => 1,
            });
        let duration = elapsed(item);
        if let Some(row) = self.tools.get_mut(codex_id).and_then(|r| r.first_mut())
            && let TurnItemKind::CommandExecution {
                exit_code,
                duration_ms,
                ..
            } = &mut row.kind
        {
            *exit_code = Some(code);
            *duration_ms = duration.or(Some((now - row.created_at_ms).max(0) as u64));
            row.updated_at_ms = now;
            out.push(ProviderEvent::ItemUpserted(row.clone()));
        }
    }

    fn on_file_change(
        &mut self,
        codex_id: &str,
        item: &Value,
        completed: bool,
        now: i64,
        out: &mut Vec<ProviderEvent>,
    ) {
        let status =
            str_at(item, "status").unwrap_or(if completed { "completed" } else { "inProgress" });
        let changes: Vec<(String, String, String)> = item
            .get("changes")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|c| {
                        Some((
                            str_at(c, "path")?.to_string(),
                            c.pointer("/kind/type")
                                .and_then(Value::as_str)
                                .unwrap_or("update")
                                .to_string(),
                            str_at(c, "diff").unwrap_or("").to_string(),
                        ))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let kinds: Vec<TurnItemKind> = changes
            .iter()
            .map(|(path, kind, diff)| {
                let (added, removed) = diff_counts(kind, diff);
                TurnItemKind::FileChange {
                    path: path.clone(),
                    added,
                    removed,
                    status: file_status(kind, status),
                }
            })
            .collect();
        if !self.tools.contains_key(codex_id) {
            let rows = kinds
                .into_iter()
                .map(|k| self.item(new_id(), k, now))
                .collect();
            self.open_tool(codex_id, rows, now, out);
            return;
        }
        let rows = self.tools.get_mut(codex_id).expect("present");
        for kind in kinds {
            let TurnItemKind::FileChange { path, .. } = &kind else {
                continue;
            };
            let existing = rows
                .iter_mut()
                .find(|r| matches!(&r.kind, TurnItemKind::FileChange { path: p, .. } if p == path));
            match existing {
                Some(row) if row.kind != kind => {
                    row.kind = kind;
                    row.updated_at_ms = now;
                    out.push(ProviderEvent::ItemUpserted(row.clone()));
                }
                Some(_) => {}
                None => {
                    let row = TurnItem {
                        id: new_id(),
                        thread_id: self.thread_id.clone(),
                        run_id: self.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now,
                        updated_at_ms: now,
                        kind,
                    };
                    out.push(ProviderEvent::ItemUpserted(row.clone()));
                    rows.push(row);
                }
            }
        }
    }

    /// The turn ended: the open text row stops streaming and tools that never completed stop.
    pub fn finish(&mut self, now: i64) -> Vec<ProviderEvent> {
        let mut out = Vec::new();
        if self.has_text() {
            out.push(self.seg_event(false, now));
        }
        for id in &self.tool_order {
            for row in self.tools.get_mut(id).into_iter().flatten() {
                if crate::claude_tools::stop_unfinished(row, now) {
                    out.push(ProviderEvent::ItemUpserted(row.clone()));
                }
            }
        }
        out
    }
}

/// Next step of a Codex compaction exchange (see [`CodexCompactScan`]).
pub enum CompactStep {
    Continue,
    /// A request to write to the app-server.
    Send(Value),
    Done(Result<crate::CompactionOutcome, crate::ProviderError>),
}

/// Codex native compaction on a resumed thread: `thread/resume` (id 2), then
/// `thread/compact/start` (id 3); the compaction runs as a turn of that thread and ends with
/// its `turn/completed`.
pub struct CodexCompactScan {
    thread: String,
    compacted: bool,
}

impl CodexCompactScan {
    pub fn new(thread: &str) -> Self {
        Self {
            thread: thread.to_string(),
            compacted: false,
        }
    }

    pub fn observe(&mut self, v: &Value) -> CompactStep {
        let method = v.get("method").and_then(Value::as_str);
        let reply = |id: i64| method.is_none() && v.get("id") == Some(&serde_json::json!(id));
        let failed = |what: &str| {
            let msg = v
                .pointer("/error/message")
                .and_then(Value::as_str)
                .unwrap_or("no message");
            CompactStep::Done(Err(crate::ProviderError::Protocol(format!(
                "{what}: {msg}"
            ))))
        };
        if reply(1) && v.get("error").is_some() {
            return failed("Codex refused to start");
        }
        if reply(2) {
            if v.get("error").is_some() {
                return failed("Codex could not resume the thread");
            }
            return CompactStep::Send(serde_json::json!({
                "jsonrpc": "2.0", "id": 3, "method": "thread/compact/start",
                "params": { "threadId": self.thread }
            }));
        }
        if reply(3) && v.get("error").is_some() {
            return failed("Codex could not compact the thread");
        }
        let of_thread = v.pointer("/params/threadId").and_then(Value::as_str);
        if of_thread.is_some_and(|t| t != self.thread) {
            return CompactStep::Continue;
        }
        match method {
            Some("thread/compacted") => self.compacted = true,
            Some("turn/completed") => {
                return CompactStep::Done(match crate::codex_turn_failure(v) {
                    Some(f) => Err(crate::ProviderError::Protocol(f.message)),
                    None => Ok(crate::CompactionOutcome::default()),
                });
            }
            _ => {}
        }
        CompactStep::Continue
    }

    /// Output ended: a compaction already reported counts as done.
    pub fn at_eof(&self) -> Result<crate::CompactionOutcome, crate::ProviderError> {
        if self.compacted {
            Ok(crate::CompactionOutcome::default())
        } else {
            Err(crate::ProviderError::Unavailable(
                "Codex stopped before finishing the compaction".into(),
            ))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_row_of_a_tool_hides_a_secret_argument() {
        let args = serde_json::json!({ "page": "Album", "api_token": "example" });
        let shown = r#"{"api_token":"hidden","page":"Album"}"#;
        assert_eq!(args_summary(Some(&args)), shown);
        assert_eq!(
            args_summary(Some(&serde_json::json!(args.to_string()))),
            shown
        );
        assert_eq!(args_summary(None), "");
    }

    use serde_json::json;

    /// A finished note is not "being written" while Codex prepares the next step (#7).
    #[test]
    fn a_finished_note_stops_streaming_at_once() {
        let mut t = CodexTimeline::new("t", "r", "/tmp");
        let mut writing = |method: &str, params: serde_json::Value| -> Vec<(String, bool)> {
            t.observe(&json!({"method": method, "params": params}), 5)
                .into_iter()
                .filter_map(|e| match e {
                    ProviderEvent::ItemUpserted(i) => match i.kind {
                        TurnItemKind::AssistantMessage { text, streaming } => {
                            Some((text, streaming))
                        }
                        _ => None,
                    },
                    _ => None,
                })
                .collect()
        };
        let delta = |id: &str, d: &str| json!({"itemId": id, "delta": d});
        let done = |id: &str, text: &str| json!({"item": {"id": id, "type": "agentMessage", "text": text}});
        assert!(
            writing("item/agentMessage/delta", delta("m1", "I will"))
                .iter()
                .all(|w| w.1)
        );
        assert_eq!(
            writing("item/completed", done("m1", "I will rewrite it.")),
            [("I will rewrite it.".to_string(), false)]
        );
        // A second message joins the same row: it is written again, then done.
        assert!(
            writing("item/agentMessage/delta", delta("m2", "Now"))
                .iter()
                .all(|w| w.1)
        );
        assert!(!writing("item/completed", done("m2", "Now."))[0].1);
    }

    #[test]
    fn an_open_plan_follows_a_long_turn() {
        let mut t = CodexTimeline::new("t", "r", "/tmp");
        let plan = |t: &mut CodexTimeline, status: &str| {
            let params = json!({"plan": [{"step": "A", "status": status}]});
            t.observe(&json!({"method": "turn/plan/updated", "params": params}), 5)
        };
        let commands = |t: &mut CodexTimeline, n: usize| -> Vec<String> {
            let mut plans = vec![];
            for i in 0..n {
                let item = json!({"id": format!("c{i}"), "type": "commandExecution", "command": "ls", "status": "completed", "exitCode": 0});
                let v = json!({"method": "item/completed", "params": {"item": item}});
                plans.extend(t.observe(&v, 6).into_iter().filter_map(|e| match e {
                    ProviderEvent::ItemUpserted(i)
                        if matches!(i.kind, TurnItemKind::TodoList { .. }) =>
                    {
                        Some(i.id)
                    }
                    _ => None,
                }));
            }
            plans
        };
        assert!(commands(&mut t, 100).is_empty(), "no plan, no row");
        assert_eq!(plan(&mut t, "inProgress").len(), 1);
        let again = commands(&mut t, PLAN_REPOST_ROWS * 2);
        assert_eq!(again.len(), 2);
        assert_ne!(again[0], again[1]);
        let ProviderEvent::ItemUpserted(done) = &plan(&mut t, "completed")[0] else {
            panic!("the plan changed")
        };
        assert_eq!(done.id, again[1], "a change goes to the last row");
        assert!(commands(&mut t, 100).is_empty(), "nothing left to do");
    }

    #[test]
    fn diff_counts_by_kind() {
        assert_eq!(diff_counts("add", "hello\nworld\n"), (2, 0));
        assert_eq!(diff_counts("delete", "a\n"), (0, 1));
        assert_eq!(
            diff_counts(
                "update",
                "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n+more\n"
            ),
            (2, 1)
        );
    }

    #[test]
    fn compact_scan_resumes_compacts_and_ends_at_the_turn_end() {
        use serde_json::json;
        let mut scan = CodexCompactScan::new("cx-1");
        let CompactStep::Send(msg) =
            scan.observe(&json!({"jsonrpc": "2.0", "id": 2, "result": {"thread": {"id": "cx-1"}}}))
        else {
            panic!("compact request expected");
        };
        assert_eq!(msg["method"], "thread/compact/start");
        assert_eq!(msg["params"]["threadId"], "cx-1");
        // Another thread's turn end does not end the compaction.
        assert!(matches!(
            scan.observe(&json!({"method": "turn/completed",
                "params": {"threadId": "other", "turn": {"id": "t", "status": "completed"}}})),
            CompactStep::Continue
        ));
        assert!(matches!(
            scan.observe(&json!({"method": "turn/completed",
                "params": {"threadId": "cx-1", "turn": {"id": "t", "status": "completed"}}})),
            CompactStep::Done(Ok(_))
        ));
        let mut gone = CodexCompactScan::new("cx-1");
        assert!(matches!(
            gone.observe(&json!({"id": 2, "error": {"message": "no rollout found"}})),
            CompactStep::Done(Err(_))
        ));
        assert!(gone.at_eof().is_err());
    }
}
