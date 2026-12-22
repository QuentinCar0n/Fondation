//! Markdown format of the conversation backup: one file per thread, readable by a person and by an
//! agent, plus a global `index.json` and `INDEX.md` rebuilt from the files' front matter.
//!
//! ```text
//! threads/<project>/<YYYY-MM>/<YYYY-MM-DD>-<slug>-<short id>.md
//! ---
//! id: "thr_…"
//! title: "Fix the login flow"
//! project: "Fondation"
//! provider: "claude-default"
//! model: "claude-opus-5-5"
//! created: "2026-12-14T10:02:11Z"
//! updated: "2026-12-14T10:20:40Z"
//! branch: "main"
//! tags: ["pinned"]
//! ---
//! # Fix the login flow
//! ### User · 2026-12-14 10:02 UTC
//! …
//! ### Assistant · 2026-12-14 10:03 UTC
//! …
//! > **Tools**
//! > - `cargo test` (exit 0, 12.1 s)
//! > - Edited `src/auth.rs` +12/-3
//! ```
//!
//! Tool output is never written: commands keep their command line and exit code, file changes
//! their line counts, MCP tools their one-line summary. Health and finance connector results,
//! secret tools and binary attachments are left out.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use chrono::{TimeZone, Utc};
use fondation_protocol::{ApprovalDecision, ThreadSummary, TurnItem, TurnItemKind};
use fondation_store::FondationStore;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::redact::{redact, redact_json};

/// Longest command line or tool summary kept in a tool line.
const TOOL_LINE_MAX: usize = 200;

#[derive(Debug, Clone)]
pub struct RenderOptions {
    /// Leave out health and finance connector results (default on).
    pub exclude_sensitive_connectors: bool,
    /// Literal secrets to mask.
    pub known_secrets: Vec<String>,
}

impl Default for RenderOptions {
    fn default() -> Self {
        Self {
            exclude_sensitive_connectors: true,
            known_secrets: Vec::new(),
        }
    }
}

fn iso(ms: i64) -> String {
    Utc.timestamp_millis_opt(ms)
        .single()
        .map(|d| d.format("%Y-%m-%dT%H:%M:%SZ").to_string())
        .unwrap_or_default()
}

fn stamp(ms: i64) -> String {
    Utc.timestamp_millis_opt(ms)
        .single()
        .map(|d| d.format("%Y-%m-%d %H:%M UTC").to_string())
        .unwrap_or_default()
}

/// ASCII slug (accents folded), at most `max` characters, never empty.
pub fn slug(s: &str, max: usize) -> String {
    let mut out = String::new();
    let mut dash = false;
    for ch in s.chars() {
        let c = match ch {
            'à' | 'á' | 'â' | 'ä' | 'ã' | 'å' | 'À' | 'Á' | 'Â' | 'Ä' => 'a',
            'é' | 'è' | 'ê' | 'ë' | 'É' | 'È' | 'Ê' | 'Ë' => 'e',
            'î' | 'ï' | 'í' | 'ì' | 'Î' | 'Ï' => 'i',
            'ô' | 'ö' | 'ó' | 'ò' | 'õ' | 'Ô' | 'Ö' => 'o',
            'ù' | 'û' | 'ü' | 'ú' | 'Ù' | 'Û' | 'Ü' => 'u',
            'ç' | 'Ç' => 'c',
            'ñ' | 'Ñ' => 'n',
            c => c,
        };
        if c.is_ascii_alphanumeric() {
            out.push(c.to_ascii_lowercase());
            dash = false;
        } else if !dash && !out.is_empty() {
            out.push('-');
            dash = true;
        }
        if out.len() >= max {
            break;
        }
    }
    let out = out.trim_matches('-').to_string();
    if out.is_empty() {
        "untitled".into()
    } else {
        out
    }
}

/// Last 8 alphanumeric characters of the id (uuid v7 ids share their leading timestamp).
pub fn short_id(id: &str) -> String {
    let alnum: Vec<char> = id.chars().filter(|c| c.is_ascii_alphanumeric()).collect();
    let start = alnum.len().saturating_sub(8);
    alnum[start..]
        .iter()
        .collect::<String>()
        .to_ascii_lowercase()
}

/// Creation time of a thread: its first item, else its last update.
pub fn created_ms(thread: &ThreadSummary, items: &[TurnItem]) -> i64 {
    items
        .iter()
        .map(|i| i.created_at_ms)
        .min()
        .unwrap_or(thread.updated_at_ms)
}

/// Repository-relative path of a thread's file (forward slashes).
pub fn thread_path(project: &str, title: &str, id: &str, created: i64) -> String {
    let d = Utc
        .timestamp_millis_opt(created)
        .single()
        .unwrap_or_else(Utc::now);
    format!(
        "threads/{}/{}/{}-{}-{}.md",
        slug(project, 40),
        d.format("%Y-%m"),
        d.format("%Y-%m-%d"),
        slug(title, 48),
        short_id(id)
    )
}

fn q(s: &str) -> String {
    serde_json::to_string(s).unwrap_or_else(|_| "\"\"".into())
}

pub fn one_line(s: &str, max: usize) -> String {
    let flat: String = s.split_whitespace().collect::<Vec<_>>().join(" ");
    if flat.chars().count() <= max {
        flat
    } else {
        format!("{}…", flat.chars().take(max).collect::<String>())
    }
}

/// Backticks inside inline code would end it early.
fn code(s: &str) -> String {
    let s = s.replace('`', "'");
    format!("`{s}`")
}

/// MCP or connector tools whose results stay out of the backup (health, finances).
pub fn is_sensitive_tool(name: &str, server: Option<&str>) -> bool {
    let n = name.to_ascii_lowercase();
    let s = server.unwrap_or("").to_ascii_lowercase();
    [
        "health",
        "finance",
        "bank",
        "plaid",
        "transaction",
        "workout",
        "sleep_",
        "heart_rate",
    ]
    .iter()
    .any(|k| n.contains(k) || s.contains(k))
}

/// Tools that hand out secrets (`secret_get`, `onepassword_get`, `request_secret`).
pub fn is_secret_tool(name: &str) -> bool {
    let n = name.to_ascii_lowercase();
    n.contains("secret")
        || n.contains("onepassword")
        || n.contains("password")
        || n.contains("1password")
}

fn tool_line(kind: &TurnItemKind, opts: &RenderOptions) -> Option<String> {
    let known = &opts.known_secrets;
    Some(match kind {
        TurnItemKind::CommandExecution {
            command,
            exit_code,
            duration_ms,
            ..
        } => {
            let mut meta = Vec::new();
            if let Some(c) = exit_code {
                meta.push(format!("exit {c}"));
            }
            if let Some(d) = duration_ms {
                meta.push(format!("{:.1} s", *d as f64 / 1000.0));
            }
            let cmd = code(&one_line(&redact(command, known), TOOL_LINE_MAX));
            if meta.is_empty() {
                cmd
            } else {
                format!("{cmd} ({})", meta.join(", "))
            }
        }
        TurnItemKind::FileChange {
            path,
            added,
            removed,
            status,
        } => {
            let verb = match status.as_str() {
                "added" | "created" | "add" => "Created",
                "deleted" | "removed" | "delete" => "Deleted",
                _ => "Edited",
            };
            format!("{verb} {} +{added}/-{removed}", code(&redact(path, known)))
        }
        TurnItemKind::FileSearch { query, matches } => {
            format!(
                "Searched files for {} ({matches} matches)",
                code(&one_line(&redact(query, known), 120))
            )
        }
        TurnItemKind::WebSearch { query, results } => {
            format!(
                "Web search {} ({results} results)",
                code(&one_line(&redact(query, known), 120))
            )
        }
        TurnItemKind::DynamicTool {
            name,
            summary,
            status,
            server,
            ..
        } => {
            let label = match server {
                Some(s) if !s.is_empty() => format!("{s}/{name}"),
                _ => name.clone(),
            };
            if opts.exclude_sensitive_connectors && is_sensitive_tool(name, server.as_deref()) {
                format!(
                    "{}: result not backed up (health or finance connector)",
                    code(&label)
                )
            } else if is_secret_tool(name) {
                format!("{}: secret used, value never stored", code(&label))
            } else {
                let s = one_line(&redact(summary, known), TOOL_LINE_MAX);
                if s.is_empty() {
                    format!("{} ({status})", code(&label))
                } else {
                    format!("{}: {s}", code(&label))
                }
            }
        }
        TurnItemKind::Subagent { role, status, .. } => {
            format!("Subagent {} ({status})", code(role))
        }
        TurnItemKind::ApprovalRequest {
            title, decision, ..
        } => {
            let d = match decision {
                Some(ApprovalDecision::ApproveOnce) => "approved once",
                Some(ApprovalDecision::ApproveSession) => "approved for the session",
                Some(ApprovalDecision::Deny { .. }) => "denied",
                None => "pending",
            };
            format!("Approval: {} ({d})", one_line(&redact(title, known), 120))
        }
        TurnItemKind::SecretRequest { label, status, .. } => {
            format!(
                "Secret requested: {} ({status}, value never stored)",
                one_line(label, 80)
            )
        }
        TurnItemKind::TodoList { items } => {
            let done = items
                .iter()
                .filter(|i| i.status == "completed" || i.status == "done")
                .count();
            format!("Todo list: {done}/{} done", items.len())
        }
        TurnItemKind::HtmlVisual { title, .. } => format!("Visual: {}", one_line(title, 120)),
        TurnItemKind::Error { message, .. } => format!(
            "Error: {}",
            one_line(&redact(message, known), TOOL_LINE_MAX)
        ),
        _ => return None,
    })
}

/// Metadata of one thread file, read back from its front matter.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadMeta {
    pub id: String,
    pub title: String,
    pub project: String,
    pub provider: String,
    pub model: String,
    pub created: String,
    pub updated: String,
    pub branch: String,
    pub tags: Vec<String>,
    /// Repository-relative path, forward slashes.
    pub path: String,
    #[serde(default)]
    pub messages: u32,
}

pub struct Rendered {
    pub markdown: String,
}

/// Renders one thread. `items` in timeline order.
pub fn render_thread(
    thread: &ThreadSummary,
    project: &str,
    items: &[TurnItem],
    opts: &RenderOptions,
) -> Rendered {
    let known = &opts.known_secrets;
    let created = created_ms(thread, items);
    let updated = items
        .iter()
        .map(|i| i.updated_at_ms)
        .max()
        .unwrap_or(0)
        .max(thread.updated_at_ms);
    let mut tags = Vec::new();
    if thread.pinned {
        tags.push("pinned".to_string());
    }
    if thread.is_side_chat {
        tags.push("side-chat".to_string());
    }
    if let Some(g) = thread.group_name.as_deref().filter(|g| !g.is_empty()) {
        tags.push(g.to_string());
    }
    if thread.parent_thread_id.is_some() {
        tags.push("fork".to_string());
    }
    let title = redact(&one_line(&thread.title, 200), known);
    let mut md = String::new();
    md.push_str("---\n");
    md.push_str(&format!("id: {}\n", q(&thread.id)));
    md.push_str(&format!("title: {}\n", q(&title)));
    md.push_str(&format!("project: {}\n", q(project)));
    md.push_str(&format!("provider: {}\n", q(&thread.provider_instance_id)));
    md.push_str(&format!(
        "model: {}\n",
        q(thread.model_id.as_deref().unwrap_or(""))
    ));
    md.push_str(&format!("created: {}\n", q(&iso(created))));
    md.push_str(&format!("updated: {}\n", q(&iso(updated))));
    md.push_str(&format!(
        "branch: {}\n",
        q(thread.branch.as_deref().unwrap_or(""))
    ));
    md.push_str(&format!(
        "tags: {}\n",
        serde_json::to_string(&tags).unwrap_or_else(|_| "[]".into())
    ));
    if let Some(p) = &thread.parent_thread_id {
        md.push_str(&format!("parent: {}\n", q(p)));
    }
    md.push_str("---\n\n");
    md.push_str(&format!("# {title}\n"));

    let mut tools: Vec<String> = Vec::new();
    let flush = |md: &mut String, tools: &mut Vec<String>| {
        if tools.is_empty() {
            return;
        }
        md.push_str("\n> **Tools**\n");
        for t in tools.drain(..) {
            md.push_str(&format!("> - {t}\n"));
        }
    };
    for item in items {
        match &item.kind {
            TurnItemKind::UserMessage {
                text,
                attachments,
                sender,
                ..
            } => {
                flush(&mut md, &mut tools);
                let who = match sender {
                    Some(s) if s.attribution == "agent" => "User (sent by an agent)",
                    Some(s) if s.attribution == "automation" => "User (scheduled task)",
                    _ => "User",
                };
                md.push_str(&format!("\n### {who} · {}\n\n", stamp(item.created_at_ms)));
                md.push_str(redact(text, known).trim_end());
                md.push('\n');
                if !attachments.is_empty() {
                    let names: Vec<String> = attachments
                        .iter()
                        .map(|a| one_line(&a.filename, 60))
                        .collect();
                    md.push_str(&format!(
                        "\n_{} attachment(s) not backed up: {}_\n",
                        attachments.len(),
                        names.join(", ")
                    ));
                }
            }
            TurnItemKind::AssistantMessage { text, .. } => {
                flush(&mut md, &mut tools);
                if text.trim().is_empty() {
                    continue;
                }
                md.push_str(&format!(
                    "\n### Assistant · {}\n\n",
                    stamp(item.created_at_ms)
                ));
                md.push_str(redact(text, known).trim_end());
                md.push('\n');
            }
            TurnItemKind::ProposedPlan {
                title,
                markdown,
                approved,
            } => {
                flush(&mut md, &mut tools);
                let state = match approved {
                    Some(true) => "approved",
                    Some(false) => "rejected",
                    None => "proposed",
                };
                md.push_str(&format!(
                    "\n### Plan ({state}) · {}\n\n",
                    one_line(&redact(title, known), 120)
                ));
                md.push_str(redact(markdown, known).trim_end());
                md.push('\n');
            }
            TurnItemKind::UserInputRequest { prompt, answer, .. } => {
                flush(&mut md, &mut tools);
                md.push_str(&format!(
                    "\n> **Question:** {}\n",
                    one_line(&redact(prompt, known), 400)
                ));
                if let Some(a) = answer {
                    md.push_str(&format!(
                        "> **Answer:** {}\n",
                        one_line(&redact(a, known), 400)
                    ));
                }
            }
            kind => {
                if let Some(line) = tool_line(kind, opts) {
                    tools.push(line);
                }
            }
        }
    }
    flush(&mut md, &mut tools);
    Rendered { markdown: md }
}

/// Complete JSON export of a thread (for a future re-import), every string masked.
pub fn export_json(
    thread: &ThreadSummary,
    project: &str,
    items: &[TurnItem],
    opts: &RenderOptions,
) -> String {
    let items: Vec<Value> = items
        .iter()
        .filter_map(|i| {
            if let TurnItemKind::DynamicTool { name, server, .. } = &i.kind
                && opts.exclude_sensitive_connectors
                && is_sensitive_tool(name, server.as_deref())
            {
                return None;
            }
            if matches!(
                i.kind,
                TurnItemKind::Reasoning { .. } | TurnItemKind::HtmlVisual { .. }
            ) {
                return None;
            }
            serde_json::to_value(i).ok()
        })
        .collect();
    let mut v = json!({
        "version": 1,
        "project": project,
        "thread": thread,
        "items": items,
    });
    redact_json(&mut v, &opts.known_secrets);
    serde_json::to_string_pretty(&v).unwrap_or_default() + "\n"
}

/// What follows the opening `---` line of a front matter, LF or CRLF.
fn after_front_matter_open(text: &str) -> Option<&str> {
    text.strip_prefix("---\n")
        .or_else(|| text.strip_prefix("---\r\n"))
}

/// The text after the front matter (its closing `---` line, LF or CRLF), or `None` without
/// one.
pub fn front_matter_body(text: &str) -> Option<&str> {
    let rest = after_front_matter_open(text)?;
    ["\n---\n", "\n---\r\n"]
        .iter()
        .filter_map(|close| rest.find(close).map(|i| &rest[i + close.len()..]))
        .max_by_key(|body| body.len())
        .map(str::trim_start)
}

/// Reads the front matter of a thread file.
pub fn parse_front_matter(text: &str) -> Option<BTreeMap<String, Value>> {
    let rest = after_front_matter_open(text)?;
    let end = rest.find("\n---")?;
    let mut map = BTreeMap::new();
    for line in rest[..end].lines() {
        let Some((k, v)) = line.split_once(':') else {
            continue;
        };
        let v = v.trim();
        let parsed =
            serde_json::from_str::<Value>(v).unwrap_or_else(|_| Value::String(v.to_string()));
        map.insert(k.trim().to_string(), parsed);
    }
    Some(map)
}

pub fn meta_of(text: &str, path: &str) -> Option<ThreadMeta> {
    let fm = parse_front_matter(text)?;
    let s = |k: &str| fm.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    let id = s("id");
    if id.is_empty() {
        return None;
    }
    let messages = text
        .lines()
        .filter(|l| l.starts_with("### User") || l.starts_with("### Assistant"))
        .count() as u32;
    Some(ThreadMeta {
        id,
        title: s("title"),
        project: s("project"),
        provider: s("provider"),
        model: s("model"),
        created: s("created"),
        updated: s("updated"),
        branch: s("branch"),
        tags: fm
            .get("tags")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default(),
        path: path.to_string(),
        messages,
    })
}

/// Every thread file of a repository (`threads/**/*.md`, MEMORY.md files excluded).
pub fn scan_threads(repo: &Path) -> Vec<ThreadMeta> {
    let mut out = Vec::new();
    let mut stack = vec![repo.join("threads")];
    while let Some(dir) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&dir) else {
            continue;
        };
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                stack.push(p);
            } else if p.extension().is_some_and(|x| x == "md")
                && p.file_name().is_some_and(|n| n != "MEMORY.md")
                && let Ok(text) = std::fs::read_to_string(&p)
                && let Some(m) = meta_of(&text, &rel(repo, &p))
            {
                out.push(m);
            }
        }
    }
    out.sort_by(|a, b| b.updated.cmp(&a.updated).then(a.path.cmp(&b.path)));
    out
}

pub fn rel(repo: &Path, p: &Path) -> String {
    p.strip_prefix(repo)
        .unwrap_or(p)
        .to_string_lossy()
        .replace('\\', "/")
}

pub fn abs(repo: &Path, rel: &str) -> PathBuf {
    rel.split('/')
        .fold(repo.to_path_buf(), |acc, part| acc.join(part))
}

/// `index.json`: every thread, newest first. No generation time, so an unchanged set of threads
/// gives an unchanged file (no empty commits).
pub fn index_json(metas: &[ThreadMeta]) -> String {
    serde_json::to_string_pretty(&json!({ "version": 1, "threads": metas })).unwrap_or_default()
        + "\n"
}

/// `INDEX.md`: threads grouped by project, newest first.
pub fn index_md(metas: &[ThreadMeta]) -> String {
    let mut by_project: BTreeMap<&str, Vec<&ThreadMeta>> = BTreeMap::new();
    for m in metas {
        by_project.entry(m.project.as_str()).or_default().push(m);
    }
    let mut md = String::from("# Conversation backup\n\n");
    md.push_str(&format!(
        "{} threads from Fondation. One Markdown file per thread under `threads/`; durable facts in `projects/<project>/MEMORY.md`; notes in `notes/`.\n",
        metas.len()
    ));
    for (project, list) in by_project {
        md.push_str(&format!(
            "\n## {}\n\n",
            if project.is_empty() {
                "No project"
            } else {
                project
            }
        ));
        for m in list {
            let day = m.created.get(..10).unwrap_or("");
            let model = if m.model.is_empty() {
                m.provider.clone()
            } else {
                format!("{} · {}", m.provider, m.model)
            };
            md.push_str(&format!(
                "- {day} [{}]({}) · {model}\n",
                m.title.replace(['[', ']'], ""),
                m.path
            ));
        }
    }
    md
}

/// Every item of a thread, oldest first (pages of 200).
pub fn load_items(store: &FondationStore, thread_id: &str) -> Vec<TurnItem> {
    let mut all: Vec<TurnItem> = Vec::new();
    let mut before = None;
    loop {
        let Ok(page) = store.get_thread_page(thread_id, before, 200) else {
            break;
        };
        let first = page.items.first().map(|i| i.ordinal);
        let mut items = page.items;
        items.append(&mut all);
        all = items;
        if !page.has_earlier || first.is_none() || first == before {
            break;
        }
        before = first;
    }
    all
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::{AssetRef, InteractionMode, RunState, RuntimeMode};

    pub fn thread(id: &str, title: &str) -> ThreadSummary {
        ThreadSummary {
            id: id.into(),
            project_id: "p1".into(),
            parent_thread_id: None,
            link_origin: None,
            title: title.into(),
            branch: Some("main".into()),
            worktree_path: None,
            provider_instance_id: "claude-default".into(),
            model_id: Some("claude-opus-5-5".into()),
            provider_session_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            run_state: RunState::Idle,
            settled_at_ms: None,
            snoozed_until_ms: None,
            pinned: true,
            group_name: None,
            is_side_chat: false,
            queued_turns: 0,
            pin_order: None,
            active_order: None,
            auto_settle_disabled_at_ms: None,
            user_unsettled_at_ms: None,
            archived_at_ms: None,
            last_seq: 0,
            pending_approvals: 0,
            pending_request_kind: None,
            mode: Default::default(),
            diff_added: 0,
            diff_removed: 0,
            updated_at_ms: 1_765_706_400_000,
        }
    }

    pub fn item(ord: u64, kind: TurnItemKind) -> TurnItem {
        TurnItem {
            id: format!("i{ord}"),
            thread_id: "t".into(),
            run_id: "r".into(),
            ordinal: ord,
            created_at_ms: 1_765_706_400_000 + ord as i64 * 60_000,
            updated_at_ms: 1_765_706_400_000 + ord as i64 * 60_000,
            kind,
        }
    }

    fn sample() -> Vec<TurnItem> {
        vec![
            item(
                1,
                TurnItemKind::UserMessage {
                    text: "Fix login. My key is sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWx".into(),
                    attachments: vec![AssetRef {
                        hash_blake3: "h".into(),
                        filename: "shot.png".into(),
                        mime: "image/png".into(),
                        size_bytes: 9,
                    }],
                    is_steer: false,
                    sender: None,
                },
            ),
            item(
                2,
                TurnItemKind::Reasoning {
                    text: "secret thoughts".into(),
                    duration_ms: None,
                    collapsed: true,
                },
            ),
            item(
                3,
                TurnItemKind::CommandExecution {
                    command_id: "c".into(),
                    command: "GH_TOKEN=ghp_1234567890abcdefghijABCDEFGHIJ123456 gh pr list".into(),
                    cwd: None,
                    exit_code: Some(0),
                    duration_ms: Some(1200),
                },
            ),
            item(
                4,
                TurnItemKind::FileChange {
                    path: "src/auth.rs".into(),
                    added: 12,
                    removed: 3,
                    status: "modified".into(),
                },
            ),
            item(
                5,
                TurnItemKind::DynamicTool {
                    name: "health_summary".into(),
                    summary: "Steps 9000, resting HR 52".into(),
                    status: "completed".into(),
                    server: Some("fondation-device".into()),
                    app_html: None,
                },
            ),
            item(
                6,
                TurnItemKind::DynamicTool {
                    name: "secret_get".into(),
                    summary: "/tmp/secret-files/x".into(),
                    status: "completed".into(),
                    server: Some("fondation-device".into()),
                    app_html: None,
                },
            ),
            item(
                7,
                TurnItemKind::AssistantMessage {
                    text: "Done. Login fixed.".into(),
                    streaming: false,
                },
            ),
        ]
    }

    #[test]
    fn markdown_has_front_matter_messages_and_tool_summary() {
        let r = render_thread(
            &thread("thr_0193abcdef12", "Fix the login flow"),
            "Fondation",
            &sample(),
            &RenderOptions::default(),
        );
        let md = &r.markdown;
        assert!(md.starts_with("---\nid: \"thr_0193abcdef12\"\ntitle: \"Fix the login flow\"\nproject: \"Fondation\"\n"), "{md}");
        assert!(md.contains("provider: \"claude-default\"\nmodel: \"claude-opus-5-5\"\n"));
        assert!(md.contains("branch: \"main\"\ntags: [\"pinned\"]\n"));
        assert!(md.contains("\n# Fix the login flow\n"));
        assert!(md.contains("### User · 2025-12-14 10:01 UTC"), "{md}");
        assert!(md.contains("### Assistant · "));
        assert!(md.contains("Done. Login fixed."));
        assert!(
            md.contains("> - `GH_TOKEN=[REDACTED] gh pr list` (exit 0, 1.2 s)"),
            "{md}"
        );
        assert!(md.contains("> - Edited `src/auth.rs` +12/-3"));
        assert!(md.contains("result not backed up (health or finance connector)"));
        assert!(md.contains("`fondation-device/secret_get`: secret used, value never stored"));
        assert!(md.contains("_1 attachment(s) not backed up: shot.png_"));
        for leak in [
            "sk-ant-api03",
            "ghp_1234",
            "9000",
            "resting HR",
            "secret thoughts",
            "/tmp/secret-files",
        ] {
            assert!(!md.contains(leak), "leaked {leak}: {md}");
        }
    }

    /// A thread file checked out with CRLF (another machine, a CRLF checkout) reads the same.
    #[test]
    fn crlf_front_matter_reads_the_same() {
        let r = render_thread(
            &thread("thr_0193abcdef12", "Fix login"),
            "Fondation",
            &sample(),
            &RenderOptions::default(),
        );
        let crlf = r.markdown.replace('\n', "\r\n");
        let (lf, cr) = (
            meta_of(&r.markdown, "x.md").unwrap(),
            meta_of(&crlf, "x.md").unwrap(),
        );
        assert_eq!(
            (cr.id, cr.title, cr.messages),
            (lf.id, lf.title, lf.messages)
        );
        assert_eq!(
            front_matter_body(&crlf).map(|b| b.replace("\r\n", "\n")),
            front_matter_body(&r.markdown).map(str::to_string)
        );
    }

    #[test]
    fn front_matter_round_trips_into_the_index() {
        let r = render_thread(
            &thread("thr_0193abcdef12", "Fix \"login\": flow"),
            "Fondation",
            &sample(),
            &RenderOptions::default(),
        );
        let m = meta_of(&r.markdown, "threads/x.md").unwrap();
        assert_eq!(m.id, "thr_0193abcdef12");
        assert_eq!(m.title, "Fix \"login\": flow");
        assert_eq!(m.tags, vec!["pinned"]);
        assert_eq!(m.messages, 2);
        let idx = index_md(std::slice::from_ref(&m));
        assert!(idx.contains("## Fondation"));
        assert!(idx.contains("(threads/x.md) · claude-default · claude-opus-5-5"));
        let j: Value = serde_json::from_str(&index_json(&[m])).unwrap();
        assert_eq!(j["threads"][0]["path"], "threads/x.md");
    }

    #[test]
    fn path_layout() {
        let p = thread_path(
            "Fondation Ultra",
            "Réglages: mémoire & GitHub!",
            "thr_0193-ab12-cd34ef56",
            1_765_706_400_000,
        );
        assert_eq!(
            p,
            "threads/fondation-ultra/2025-12/2025-12-14-reglages-memoire-github-cd34ef56.md"
        );
        assert_eq!(slug("", 10), "untitled");
    }

    #[test]
    fn json_export_is_masked_and_skips_sensitive_items() {
        let s = export_json(
            &thread("t1", "x"),
            "P",
            &sample(),
            &RenderOptions::default(),
        );
        assert!(!s.contains("sk-ant-api03"));
        assert!(!s.contains("ghp_1234"));
        assert!(!s.contains("resting HR"));
        assert!(!s.contains("secret thoughts"));
        let v: Value = serde_json::from_str(&s).unwrap();
        assert_eq!(v["version"], 1);
    }
}
