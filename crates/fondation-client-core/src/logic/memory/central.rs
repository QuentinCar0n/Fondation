//! The memories shared by all the agents and the user (`CentralMemoryModel.swift`).

use crate::logic::machine_words::words;
use std::collections::HashMap;

use serde::Deserialize;
use serde_json::{Map, Value, json};

use crate::logic::plan::{CallPlan, segment};
use crate::logic::swift::{self, as_int, str_of};
use crate::request::RequestMethod;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CentralMemory {
    pub id: String,
    /// `user`, `project:<id>`, `agent:<id>`, `thread:<id>`.
    pub scope: String,
    pub kind: String,
    pub text: String,
    pub subject: String,
    pub source: String,
    /// "Learned from a chat"; empty when the source is not known.
    pub source_label: String,
    pub status: String,
    pub valid_from: i64,
    pub valid_to: Option<i64>,
    pub superseded_by: Option<String>,
    pub pinned: bool,
    pub created_at: i64,
    pub updated_at: i64,
    pub use_count: i64,
    /// Waits for an approval.
    pub pending: bool,
    /// Replaced by a newer one.
    pub history: bool,
}

impl CentralMemory {
    fn read(v: &Value) -> Option<Self> {
        let o = v.as_object()?;
        let text = |key: &str, default: &str| str_of(o, key).unwrap_or(default).to_string();
        let int = |key: &str| o.get(key).filter(|v| v.is_number()).and_then(as_int);
        let source = text("source", "");
        let status = text("status", "active");
        let valid_to = int("validTo");
        Some(Self {
            id: str_of(o, "id")?.into(),
            scope: str_of(o, "scope")?.into(),
            kind: text("kind", "semantic"),
            text: str_of(o, "text")?.into(),
            subject: text("subject", ""),
            source_label: match source.as_str() {
                "user" => "Added by you",
                "extraction" => "Learned from a chat",
                "import" => "Imported",
                "" => "",
                _ => "Saved by an agent",
            }
            .into(),
            source,
            pending: status == "pending",
            status,
            valid_from: int("validFrom").unwrap_or(0),
            history: valid_to.is_some(),
            valid_to,
            superseded_by: str_of(o, "supersededBy").map(Into::into),
            pinned: o.get("pinned").and_then(Value::as_bool).unwrap_or(false),
            created_at: int("createdAt").unwrap_or(0),
            updated_at: int("updatedAt").unwrap_or(0),
            use_count: int("useCount").unwrap_or(0),
        })
    }
}

/// All of them, or none when one cannot be read.
fn memories(o: &Map<String, Value>) -> Option<Vec<CentralMemory>> {
    let list = o.get("memories")?.as_array()?;
    let all: Option<Vec<_>> = list.iter().map(CentralMemory::read).collect();
    Some(all.unwrap_or_default())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct CentralMemoryConfig {
    /// Memories are given to the agents.
    pub inject: bool,
    pub budget_tokens: i64,
    /// New ones are learned from the chats.
    pub extract: bool,
}

const DEFAULT_CONFIG: CentralMemoryConfig = CentralMemoryConfig {
    inject: true,
    budget_tokens: 1500,
    extract: true,
};

/// The model that searches by meaning.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CentralMemorySearch {
    pub line: String,
    /// 0 to 1.
    pub progress: Option<f64>,
    /// Read `CentralMemoryCall::Config` again in 1 s.
    pub downloading: bool,
    pub can_download: bool,
}

fn search(model: Option<&Value>) -> Option<CentralMemorySearch> {
    let model = model?.as_object()?;
    let phase = model.get("phase").and_then(Value::as_object);
    let state = phase.and_then(|p| str_of(p, "state")).unwrap_or("missing");
    let number = |key: &str| {
        let n = phase.and_then(|p| p.get(key)?.as_f64());
        n.map_or(0.0, f64::round)
    };
    let mut progress = None;
    let line = match state {
        "downloading" => {
            let (done, total) = (number("done"), number("total"));
            progress = (total > 0.0).then(|| done / total);
            let percent = progress.map_or(0, |_| (done * 100.0 / total) as i64);
            format!("Downloading the meaning model… {percent}%")
        }
        "downloaded" | "ready" => "Search by meaning is on, in every language.".into(),
        "failed" => match phase.and_then(|p| str_of(p, "error")).unwrap_or("") {
            "" => "The model download failed.".into(),
            e => format!("The model download failed: {e}"),
        },
        "unavailable" => words(
            "Search by meaning is not available on this Mac. Memory finds notes by their words only.",
        ),
        _ => {
            let bytes = model
                .get("totalBytes")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            let mb = ((bytes / 1e6).round() as i64).max(1);
            format!("Keyword search only. The meaning model ({mb} MB) is not downloaded yet.")
        }
    };
    Some(CentralMemorySearch {
        line,
        progress,
        downloading: state == "downloading",
        can_download: !matches!(
            state,
            "downloading" | "downloaded" | "ready" | "unavailable"
        ),
    })
}

/// The memories of one scope, the pinned first, then the newest.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CentralMemoryGroup {
    pub scope: String,
    pub label: String,
    pub memories: Vec<CentralMemory>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CentralMemories {
    /// The user first, then the projects, the agents and the others, by name.
    pub groups: Vec<CentralMemoryGroup>,
    pub active: i64,
    pub pending: i64,
    /// Names of the projects by id, for `central_memory_scope_label`.
    pub projects: HashMap<String, String>,
    pub config: CentralMemoryConfig,
    pub search: CentralMemorySearch,
}

/// "You", "Project · Fondation", "One chat".
#[uniffi::export]
pub fn central_memory_scope_label(scope: String, projects: HashMap<String, String>) -> String {
    scope_label(&scope, &projects)
}

fn scope_label(scope: &str, projects: &HashMap<String, String>) -> String {
    let (kind, id) = scope.split_once(':').unwrap_or((scope, ""));
    match kind {
        "user" => "You".into(),
        "project" => match projects.get(id) {
            Some(name) => format!("Project · {name}"),
            None => "Project".into(),
        },
        "agent" => "Agent".into(),
        "thread" => "One chat".into(),
        _ => scope.into(),
    }
}

/// The answer of `CentralMemoryCall::Search`. None: it cannot be read; when nothing was ever read,
/// the machine has no such memory.
#[uniffi::export]
pub fn central_memories(json: String) -> Option<CentralMemories> {
    let o = swift::json_object(&json)?;
    let count = |key: &str| {
        o.get("counts")
            .and_then(|c| as_int(c.get(key)?))
            .unwrap_or(0)
    };
    let projects = o.get("projects").and_then(Value::as_object);
    let projects: HashMap<String, String> = projects
        .into_iter()
        .flatten()
        .filter_map(|(id, name)| Some((id.clone(), name.as_str()?.into())))
        .collect();
    let mut groups: Vec<CentralMemoryGroup> = Vec::new();
    for m in memories(&o).unwrap_or_default() {
        match groups.iter_mut().find(|g| g.scope == m.scope) {
            Some(g) => g.memories.push(m),
            None => groups.push(CentralMemoryGroup {
                label: scope_label(&m.scope, &projects),
                scope: m.scope.clone(),
                memories: vec![m],
            }),
        }
    }
    let rank = |scope: &str| match scope.split_once(':') {
        None if scope == "user" => 0,
        Some(("project", _)) => 1,
        Some(("agent", _)) => 2,
        _ => 3,
    };
    groups.sort_by(|a, b| {
        let key = |g: &CentralMemoryGroup| (rank(&g.scope), g.label.clone(), g.scope.clone());
        key(a).cmp(&key(b))
    });
    for g in &mut groups {
        g.memories
            .sort_by_key(|m| (!m.pinned, std::cmp::Reverse(m.updated_at)));
    }
    let state = central_memory_state(json);
    let missing = || search(Some(&json!({}))).expect("an object");
    Some(CentralMemories {
        groups,
        active: count("active"),
        pending: count("pending"),
        projects,
        config: state.config.unwrap_or(DEFAULT_CONFIG),
        search: state.search.unwrap_or_else(missing),
    })
}

/// The memories that wait for an approval, or the history of one.
#[uniffi::export]
pub fn central_memory_list(json: String) -> Vec<CentralMemory> {
    let o = swift::json_object(&json).unwrap_or_default();
    memories(&o).unwrap_or_default()
}

/// What an answer about the settings or the model says; none: keep what is on screen.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CentralMemoryState {
    pub config: Option<CentralMemoryConfig>,
    pub search: Option<CentralMemorySearch>,
}

#[uniffi::export]
pub fn central_memory_state(json: String) -> CentralMemoryState {
    let o = swift::json_object(&json).unwrap_or_default();
    let config = o.get("config").cloned();
    CentralMemoryState {
        config: config.and_then(|c| serde_json::from_value(c).ok()),
        search: search(o.get("model")),
    }
}

/// What an import finds in the files of the agents.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CentralMemoryImport {
    /// "Claude Code memory": 4, by name.
    pub origins: Vec<CentralMemoryOrigin>,
    pub total: i64,
    pub added: i64,
    pub already: i64,
    pub refused: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CentralMemoryOrigin {
    pub label: String,
    pub count: i64,
}

#[uniffi::export]
pub fn central_memory_import(json: String) -> Option<CentralMemoryImport> {
    let o = swift::json_object(&json)?;
    let number = |key: &str| o.get(key).and_then(as_int).unwrap_or(0);
    let by = o.get("byOrigin").and_then(Value::as_object);
    let origins: Vec<_> = by
        .into_iter()
        .flatten()
        .filter_map(|(origin, n)| {
            let label = match origin.as_str() {
                "claude-memory" => "Claude Code memory",
                "claude-md" => "CLAUDE.md",
                "agents-md" => "AGENTS.md",
                "fondation-memory-md" => "Project MEMORY.md",
                "fondation-notes" => "Session notes",
                "bot-memory" => "Bot memory",
                other => other,
            };
            Some(CentralMemoryOrigin {
                label: label.into(),
                count: as_int(n)?,
            })
        })
        .collect();
    Some(CentralMemoryImport {
        total: origins.iter().map(|o| o.count).sum(),
        origins,
        added: number("added"),
        already: number("already"),
        refused: number("refused"),
    })
}

/// A write is followed by `Search` and `Pending`. Only a 200 counts as done.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum CentralMemoryCall {
    Search {
        query: String,
    },
    Pending,
    Config,
    Add {
        text: String,
        scope: String,
        pinned: bool,
    },
    /// `current`: the text it has.
    Edit {
        id: String,
        text: String,
        current: String,
    },
    Pin {
        id: String,
        pinned: bool,
    },
    Remove {
        id: String,
    },
    Approve {
        id: String,
    },
    Reject {
        id: String,
    },
    History {
        id: String,
    },
    SetInject {
        on: bool,
    },
    SetExtract {
        on: bool,
    },
    SetBudget {
        tokens: i64,
    },
    /// Then follow the download.
    DownloadModel,
    PreviewImport,
    ApplyImport,
}

/// None: nothing to send (an empty text, or the text it has).
#[uniffi::export]
pub fn central_memory_plan(call: CentralMemoryCall) -> Option<CallPlan> {
    use CentralMemoryCall::*;
    let list = |status: &str, limit: &str| {
        let plan = CallPlan::get("/api/memories").query("status", status);
        plan.query("limit", limit)
    };
    let one = |id: &str, what: &str| format!("/api/memories/{}{what}", segment(id));
    let config = |body: Value| CallPlan::new(RequestMethod::Put, "/api/memories/config").body(body);
    let import = |apply: bool| CallPlan::post("/api/memories/import", json!({ "apply": apply }));
    let patch = |id: &str, body: Value| CallPlan::new(RequestMethod::Patch, one(id, "")).body(body);
    let plan = match call {
        Search { query } => {
            let q = swift::trim(&query);
            list("active", "300").maybe("q", (!q.is_empty()).then_some(q))
        }
        Pending => list("pending", "100"),
        Config => CallPlan::get("/api/memories/config"),
        Add {
            text,
            scope,
            pinned,
        } => {
            let text = Some(swift::trim(&text)).filter(|t| !t.is_empty())?;
            let body = json!({ "scope": scope, "text": text, "pinned": pinned });
            CallPlan::post("/api/memories", body)
        }
        Edit { id, text, current } => {
            let text = Some(swift::trim(&text)).filter(|t| !t.is_empty() && *t != current)?;
            patch(&id, json!({ "text": text }))
        }
        Pin { id, pinned } => patch(&id, json!({ "pinned": pinned })),
        Remove { id } => CallPlan::new(RequestMethod::Delete, one(&id, "")),
        Approve { id } => CallPlan::post(one(&id, "/approve"), json!({})),
        Reject { id } => CallPlan::post(one(&id, "/reject"), json!({})),
        History { id } => CallPlan::get(one(&id, "/history")),
        SetInject { on } => config(json!({ "inject": on })),
        SetExtract { on } => config(json!({ "extract": on })),
        SetBudget { tokens } => config(json!({ "budgetTokens": tokens })),
        DownloadModel => CallPlan::post("/api/memories/model/download", json!({})),
        PreviewImport => import(false),
        ApplyImport => import(true),
    };
    Some(plan.seconds(60))
}

/// The text of a call that failed; none when it worked, or when nothing is worth saying.
#[uniffi::export]
pub fn central_memory_error(call: CentralMemoryCall, status: u16, body: String) -> Option<String> {
    use CentralMemoryCall::*;
    if status == 200 {
        return None;
    }
    let o = swift::json_object(&body).unwrap_or_default();
    let said = str_of(&o, "error").map(Into::into);
    match call {
        Add { .. } => said.or(Some("The memory could not be saved.".into())),
        Edit { .. } | Pin { .. } => Some("The memory could not be changed.".into()),
        PreviewImport => Some("The import sources could not be read.".into()),
        ApplyImport => Some("The import failed.".into()),
        _ => said,
    }
}
