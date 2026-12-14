//! Triage sessions (T3 `server.prepareTriage`, `npx t3 triage`).
//!
//! T3 writes a session folder with a playbook for the agent and opens a "No project" draft whose
//! message links the playbook (`triage-playbook.md`); clients spot a triage draft by that link.
//! Fondation does the same: the daemon announces the `triage` capability in `/api/health`, writes
//! the session under `<data dir>/triage/<id>/` and returns the composer text. The CLI twin is
//! `fondationd triage`, which prints the same prompt.
//!
//! - `POST /api/triage/prepare` `{ "client": { "label", "version", "platform" } }` ->
//!   `{ "prompt", "session_dir", "playbook_path" }`. Failure: 500 "Could not write the triage
//!   session files."

use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;

/// File name the prompt links (T3 `TRIAGE_PROMPT_FILE_NAME`).
pub const TRIAGE_PROMPT_FILE_NAME: &str = "triage-playbook.md";
/// Command the clients tell the user to run when the app cannot start triage.
pub const TRIAGE_CLI_COMMAND: &str = "fondationd triage";
/// Capability name announced in `EnvironmentDescriptor.capabilities`.
pub const TRIAGE_CAPABILITY: &str = "triage";

#[derive(Debug, Clone, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct TriageClient {
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub platform: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
pub struct PrepareBody {
    #[serde(default)]
    pub client: TriageClient,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct PreparedTriage {
    /// Composer text that links the session's playbook.
    pub prompt: String,
    pub session_dir: String,
    pub playbook_path: String,
}

/// Composer link for a local file, as the composers serialize it: `)` and spaces encoded.
fn file_link(path: &Path) -> String {
    let p = path
        .display()
        .to_string()
        .replace(' ', "%20")
        .replace(')', "%29")
        .replace('(', "%28");
    format!("[{TRIAGE_PROMPT_FILE_NAME}]({p})")
}

/// Playbook the agent follows (T3 wording kept short; the agent reads it from the link).
pub fn playbook(client: &TriageClient, daemon_version: &str, os: &str) -> String {
    let client_line = match (&client.label, &client.version, &client.platform) {
        (None, None, None) => "unknown client".to_string(),
        (l, v, p) => [
            l.clone(),
            v.clone().map(|v| format!("version {v}")),
            p.clone(),
        ]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join(", "),
    };
    format!(
        "# Triage playbook\n\n\
         You are helping the user triage a problem with Fondation.\n\n\
         ## Context\n\n\
         - Started from: {client_line}\n\
         - Daemon: fondationd {daemon_version} on {os}\n\n\
         ## Steps\n\n\
         1. Ask the user what went wrong, what they expected, and how to reproduce it.\n\
         2. Read the daemon diagnostics (`fondationd diagnostics`) and recent logs before guessing.\n\
         3. Reproduce the problem, then narrow it to the smallest failing case.\n\
         4. Say whether it is a bug, a configuration problem or expected behavior.\n\
         5. Write a short report: summary, steps to reproduce, expected and actual result, evidence.\n\
         6. Never share secrets, tokens or personal data in the report.\n"
    )
}

/// Writes `<root>/<id>/triage-playbook.md` and returns the prompt. Pure apart from the files.
pub fn prepare_in(
    root: &Path,
    id: &str,
    client: &TriageClient,
    daemon_version: &str,
    os: &str,
) -> std::io::Result<PreparedTriage> {
    let dir = root.join(id);
    std::fs::create_dir_all(&dir)?;
    let playbook_path = dir.join(TRIAGE_PROMPT_FILE_NAME);
    std::fs::write(&playbook_path, playbook(client, daemon_version, os))?;
    Ok(PreparedTriage {
        prompt: format!(
            "Help me triage an issue. Follow {}.",
            file_link(&playbook_path)
        ),
        session_dir: dir.display().to_string(),
        playbook_path: playbook_path.display().to_string(),
    })
}

/// Session root: `FONDATION_TRIAGE_DIR` (tests, captures), else `<data dir>/triage`.
pub fn sessions_root(data_dir: &Path) -> PathBuf {
    match std::env::var("FONDATION_TRIAGE_DIR") {
        Ok(p) if !p.trim().is_empty() => PathBuf::from(p),
        _ => data_dir.join("triage"),
    }
}

/// A draft is a triage draft while its message still links the playbook (T3 `isTriagePrompt`).
pub fn is_triage_prompt(prompt: &str) -> bool {
    prompt.contains(&format!("[{TRIAGE_PROMPT_FILE_NAME}]("))
}

fn session_id() -> String {
    let ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    format!("triage_{ms}")
}

async fn api_prepare(
    State(rt): State<Arc<FondationRuntime>>,
    body: Option<Json<PrepareBody>>,
) -> Result<Json<PreparedTriage>, (StatusCode, String)> {
    let client = body.map(|b| b.0.client).unwrap_or_default();
    let root = sessions_root(rt.store.data_dir());
    prepare_in(
        &root,
        &session_id(),
        &client,
        env!("CARGO_PKG_VERSION"),
        std::env::consts::OS,
    )
    .map(Json)
    .map_err(|_| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            "Could not write the triage session files.".to_string(),
        )
    })
}

pub fn triage_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/triage/prepare", post(api_prepare))
        .with_state(rt)
}

/// `fondationd triage`: same session as the app, printed for the terminal.
pub fn prepare_for_cli(data_dir: &Path) -> std::io::Result<PreparedTriage> {
    let client = TriageClient {
        label: Some("fondationd CLI".into()),
        version: Some(env!("CARGO_PKG_VERSION").into()),
        platform: Some(std::env::consts::OS.into()),
    };
    prepare_in(
        &sessions_root(data_dir),
        &session_id(),
        &client,
        env!("CARGO_PKG_VERSION"),
        std::env::consts::OS,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prepare_writes_playbook_and_links_it() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("tri age");
        let client = TriageClient {
            label: Some("Fondation iOS".into()),
            version: Some("1.2".into()),
            platform: Some("ios".into()),
        };
        let p = prepare_in(&root, "s1", &client, "0.1.0", "macos").unwrap();
        assert!(is_triage_prompt(&p.prompt), "{}", p.prompt);
        assert!(
            p.prompt.contains("tri%20age"),
            "spaces encoded: {}",
            p.prompt
        );
        let text = std::fs::read_to_string(&p.playbook_path).unwrap();
        assert!(text.contains("Started from: Fondation iOS, version 1.2, ios"));
        assert!(text.contains("fondationd 0.1.0 on macos"));
        assert!(p.session_dir.ends_with("s1"));
    }

    #[test]
    fn unknown_client_and_unwritable_root() {
        assert!(playbook(&TriageClient::default(), "0", "linux").contains("unknown client"));
        assert!(!is_triage_prompt("Help me with [notes.md](/x)"));
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("f");
        std::fs::write(&file, "x").unwrap();
        // A file where the folder should go: the session cannot be written.
        assert!(prepare_in(&file, "s", &TriageClient::default(), "0", "macos").is_err());
    }
}
