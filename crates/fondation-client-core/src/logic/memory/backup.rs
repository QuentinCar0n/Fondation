//! The backup of the conversations (`ConversationMemory.swift`). No token goes through the app:
//! the machine uses its own sign-in to GitHub.

use serde::Deserialize;
use serde_json::{Value, json};

use crate::logic::plan::{CallPlan, counted, segment};
use crate::logic::swift::{self, str_of};
use crate::request::RequestMethod;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct MemoryBackupConfig {
    pub enabled: bool,
    pub remote_url: String,
    /// "me/fondation-memory".
    pub repo_full_name: Option<String>,
    pub web_url: Option<String>,
    /// False: Fondation cannot check that the remote is private; say so.
    pub visibility_checked: bool,
    pub branch: String,
    /// 1 to 120.
    pub interval_minutes: i64,
    pub include_json: bool,
    /// Health and finances stay out.
    pub exclude_sensitive_connectors: bool,
    pub excluded_projects: Vec<String>,
    pub excluded_threads: Vec<String>,
    pub agent_memory: bool,
    pub inject_memory: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct MemoryBackupState {
    pub last_sync_ms: Option<i64>,
    pub last_push_ms: Option<i64>,
    pub last_attempt_ms: Option<i64>,
    pub last_commit: Option<String>,
    pub last_error: Option<String>,
    pub offline: bool,
    pub pending_commits: i64,
    pub threads_in_backup: i64,
    pub last_backup_threads: i64,
    /// None: "Back up existing conversations" shows.
    pub imported_existing_at_ms: Option<i64>,
}

/// Something an agent read.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct MemoryAccess {
    pub at_ms: i64,
    pub thread_id: String,
    pub tool: String,
    pub detail: String,
    pub results: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct MemoryGitHub {
    pub signed_in: Option<bool>,
    pub login: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct MemoryBackup {
    pub config: MemoryBackupConfig,
    pub state: MemoryBackupState,
    pub dirty_threads: i64,
    pub repo_ready: bool,
    pub local_path: String,
    pub default_repo_name: String,
    pub github: MemoryGitHub,
    pub access_log: Vec<MemoryAccess>,
    pub sync_error: Option<String>,
}

/// The answer of `MemoryBackupCall::Read` and of a change of the settings.
#[uniffi::export]
pub fn memory_backup(status: u16, body: String) -> Option<MemoryBackup> {
    (status == 200).then(|| serde_json::from_str(&body).ok())?
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MemoryBackupTone {
    Ok,
    Pending,
    Failed,
    Idle,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MemoryBackupLine {
    pub text: String,
    pub tone: MemoryBackupTone,
}

/// "Backed up 3 min. ago". `busy`: `memory_backup_busy_label` of the action under way.
#[uniffi::export]
pub fn memory_backup_line(
    backup: Option<MemoryBackup>,
    busy: Option<String>,
    now_ms: i64,
) -> MemoryBackupLine {
    use MemoryBackupTone::*;
    let Some(b) = backup else {
        return MemoryBackupLine {
            text: "Loading…".into(),
            tone: Idle,
        };
    };
    let s = &b.state;
    let tone = match () {
        () if !b.config.enabled => Idle,
        () if s.offline => Pending,
        () if s.last_error.is_some() => Failed,
        () if s.last_push_ms.is_none() => Pending,
        () => Ok,
    };
    let text = match (busy, s.last_push_ms.or(s.last_sync_ms)) {
        _ if !b.config.enabled => "Not set up".into(),
        (Some(busy), _) => busy,
        _ if s.offline => {
            let commits = counted(s.pending_commits.max(0) as usize, "commit", "commits");
            format!("{commits} waiting for the network")
        }
        _ if s.last_error.is_some() => "Last backup failed".into(),
        (_, Some(at)) => format!("Backed up {}", ago(at, now_ms)),
        _ => "Waiting for the first backup".into(),
    };
    MemoryBackupLine { text, tone }
}

/// "just now", "3 min. ago", "2 wk. ago".
fn ago(at_ms: i64, now_ms: i64) -> String {
    let s = (now_ms - at_ms) / 1000;
    let (n, unit) = match s {
        ..45 => return "just now".into(),
        45..60 => (s, "sec."),
        60..3_600 => (s / 60, "min."),
        3_600..86_400 => (s / 3_600, "hr."),
        86_400..604_800 => (s / 86_400, if s < 172_800 { "day" } else { "days" }),
        604_800..2_592_000 => (s / 604_800, "wk."),
        2_592_000..31_536_000 => (s / 2_592_000, "mo."),
        _ => (s / 31_536_000, "yr."),
    };
    format!("{n} {unit} ago")
}

/// "memory_search · 2 results · 3 min. ago", and its symbol.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MemoryAccessLine {
    pub text: String,
    pub symbol: String,
}

#[uniffi::export]
pub fn memory_access_line(access: MemoryAccess, now_ms: i64) -> MemoryAccessLine {
    let results = counted(access.results.max(0) as usize, "result", "results");
    MemoryAccessLine {
        text: format!(
            "{} · {results} · {}",
            access.tool,
            ago(access.at_ms, now_ms)
        ),
        symbol: match access.tool.as_str() {
            "memory_search" => "magnifyingglass",
            "memory_get" => "doc.text",
            "memory_recent" => "clock",
            "memory_note" => "square.and.pencil",
            _ => "text.append",
        }
        .into(),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MemoryRepository {
    pub full_name: String,
    /// A public one cannot be chosen.
    pub is_private: bool,
    pub web_url: Option<String>,
}

#[uniffi::export]
pub fn memory_repositories(json: String) -> Vec<MemoryRepository> {
    let o = swift::json_object(&json).unwrap_or_default();
    let list = o.get("repos").and_then(Value::as_array);
    let read = |v: &Value| {
        let o = v.as_object()?;
        Some(MemoryRepository {
            full_name: str_of(o, "fullName")?.into(),
            is_private: o.get("private").and_then(Value::as_bool).unwrap_or(false),
            web_url: str_of(o, "webUrl").map(Into::into),
        })
    };
    list.into_iter().flatten().filter_map(read).collect()
}

/// The MEMORY.md of a project.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectMemory {
    pub text: String,
    pub path: Option<String>,
}

/// None after a read: show an empty text. After a save: it was not saved.
#[uniffi::export]
pub fn project_memory(status: u16, body: String) -> Option<ProjectMemory> {
    let o = (status == 200).then(|| swift::json_object(&body))??;
    Some(ProjectMemory {
        text: str_of(&o, "text")?.into(),
        path: str_of(&o, "path").map(Into::into),
    })
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MemoryBackupCall {
    Read,
    Repositories,
    // The actions: one at a time, five minutes at most, answered to `memory_backup_answer`.
    Connect {
        repo: String,
    },
    ConnectRemote {
        url: String,
    },
    CreateRepository {
        name: String,
    },
    BackUpNow,
    BackUpExisting,
    Disconnect,
    // The settings: the answer is the whole state.
    SetInterval {
        minutes: i64,
    },
    SetIncludeJson {
        on: bool,
    },
    SetExcludeSensitive {
        on: bool,
    },
    SetExcludedProjects {
        project_ids: Vec<String>,
    },
    SetExcludedThreads {
        thread_ids: Vec<String>,
    },
    SetAgentMemory {
        on: bool,
    },
    SetInjectMemory {
        on: bool,
    },
    /// Also in the menu of a thread. Read the state again afterwards.
    ExcludeThread {
        thread_id: String,
        excluded: bool,
    },
    ReadProjectMemory {
        project_id: String,
    },
    SaveProjectMemory {
        project_id: String,
        text: String,
    },
    /// Read the state again afterwards.
    ClearAccessLog,
}

/// What the state line says while an action runs; none for a call that is no action.
#[uniffi::export]
pub fn memory_backup_busy_label(call: MemoryBackupCall) -> Option<String> {
    use MemoryBackupCall::*;
    let label = match call {
        Connect { .. } | ConnectRemote { .. } => "Connecting…",
        CreateRepository { .. } => "Creating…",
        BackUpNow => "Backing up…",
        BackUpExisting => "Backing up all conversations…",
        Disconnect => "Disconnecting…",
        _ => return None,
    };
    Some(label.into())
}

#[uniffi::export]
pub fn memory_backup_plan(call: MemoryBackupCall) -> CallPlan {
    use MemoryBackupCall::*;
    let action = memory_backup_busy_label(call.clone()).is_some();
    let post = |what: &str, body: Value| CallPlan::post(format!("/api/memory/{what}"), body);
    let config = |body: Value| CallPlan::new(RequestMethod::Put, "/api/memory/config").body(body);
    let project = |id: &str| format!("/api/memory/projects/{}/memory", segment(id));
    let plan = match call {
        Read => CallPlan::get("/api/memory"),
        Repositories => CallPlan::get("/api/memory/repos"),
        Connect { repo } => post("connect", json!({ "repo": repo })),
        ConnectRemote { url } => post("connect", json!({ "remoteUrl": url })),
        CreateRepository { name } => post("create-repo", json!({ "name": name })),
        BackUpNow => post("backup-now", json!({})),
        BackUpExisting => post("import-existing", json!({})),
        Disconnect => post("disconnect", json!({})),
        SetInterval { minutes } => config(json!({ "intervalMinutes": minutes })),
        SetIncludeJson { on } => config(json!({ "includeJson": on })),
        SetExcludeSensitive { on } => config(json!({ "excludeSensitiveConnectors": on })),
        SetExcludedProjects { project_ids } => config(json!({ "excludedProjects": project_ids })),
        SetExcludedThreads { thread_ids } => config(json!({ "excludedThreads": thread_ids })),
        SetAgentMemory { on } => config(json!({ "agentMemory": on })),
        SetInjectMemory { on } => config(json!({ "injectMemory": on })),
        ExcludeThread {
            thread_id,
            excluded,
        } => {
            let route = format!("threads/{}/exclude", segment(&thread_id));
            post(&route, json!({ "excluded": excluded }))
        }
        ReadProjectMemory { project_id } => CallPlan::get(project(&project_id)),
        SaveProjectMemory { project_id, text } => {
            CallPlan::new(RequestMethod::Put, project(&project_id)).body(json!({ "text": text }))
        }
        ClearAccessLog => CallPlan::new(RequestMethod::Delete, "/api/memory/access-log"),
    };
    plan.seconds(if action { 300 } else { 90 })
}

/// What an action did.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MemoryBackupAnswer {
    /// None: keep the one on screen.
    pub backup: Option<MemoryBackup>,
    pub error: Option<String>,
    /// Read the state again.
    pub refresh: bool,
}

#[uniffi::export]
pub fn memory_backup_answer(status: u16, body: String) -> MemoryBackupAnswer {
    if status == 0 {
        return MemoryBackupAnswer {
            backup: None,
            error: Some("The server could not be reached.".into()),
            refresh: false,
        };
    }
    if let Some(backup) = memory_backup(status, body.clone()) {
        return MemoryBackupAnswer {
            error: backup.sync_error.clone(),
            backup: Some(backup),
            refresh: false,
        };
    }
    let o = swift::json_object(&body).unwrap_or_default();
    MemoryBackupAnswer {
        backup: None,
        error: Some(str_of(&o, "error").unwrap_or("The request failed.").into()),
        refresh: true,
    }
}
