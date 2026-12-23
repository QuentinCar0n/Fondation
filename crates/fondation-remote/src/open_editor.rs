//! `POST /api/projects/{project_id}/open-editor`: opens the project's folder in the user's editor
//! on the daemon's machine (`preferred_editor`, `cursor` by default). An editor that is missing or
//! does not start is an error, never `opened`.

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use fondation_providers::agent_process::agent_command;
use fondation_providers::resolve_binary;
use serde_json::{Value, json};

use crate::FondationRuntime;

/// How long a launcher (`code`, `cursor`) has to say it failed. An editor still running after it
/// has started; a failure that comes later is logged.
const LAUNCH_WAIT: Duration = Duration::from_secs(1);

pub(crate) async fn api_open_editor(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let editor = rt
        .store
        .get_settings()
        .map(|s| s.preferred_editor)
        .unwrap_or_else(|_| "cursor".into());
    open(&editor, &root, LAUNCH_WAIT).await?;
    Ok(Json(
        json!({ "opened": root.display().to_string(), "editor": editor }),
    ))
}

/// Starts `editor` (`cursor.cmd` and `code.cmd` on Windows too) on `root`, and gives it `wait` to
/// say that it failed.
async fn open(editor: &str, root: &Path, wait: Duration) -> Result<(), (StatusCode, String)> {
    let failed = |why: String| {
        (
            StatusCode::BAD_GATEWAY,
            format!("The editor \"{editor}\" did not start: {why}"),
        )
    };
    let Some(program) = resolve_binary(editor) else {
        return Err((
            StatusCode::NOT_FOUND,
            format!(
                "The editor \"{editor}\" was not found on this machine. Install its command line tool, or choose another editor in Settings."
            ),
        ));
    };
    let mut cmd = agent_command(&program);
    cmd.arg(root)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    // Not killed with this handle, nor (Windows) with the launcher's job: the editor stays.
    #[cfg(windows)]
    let spawned =
        fondation_platform::process::spawn_apart(|flags| cmd.creation_flags(flags).spawn());
    #[cfg(not(windows))]
    let spawned = cmd.spawn();
    let mut child = spawned.map_err(|e| failed(e.to_string()))?;
    match tokio::time::timeout(wait, child.wait()).await {
        Ok(Ok(status)) if !status.success() => Err(failed(status.to_string())),
        Ok(Err(e)) => Err(failed(e.to_string())),
        Ok(Ok(_)) => Ok(()),
        Err(_) => {
            let editor = editor.to_string();
            tokio::spawn(async move {
                match child.wait().await {
                    Ok(status) if status.success() => {}
                    ended => tracing::warn!(editor, ?ended, "editor_failed_late"),
                }
            });
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_providers::agent_process::test_support::{Launcher, install_script_fake_as};

    /// Long enough for a loaded machine to start Python.
    const LONG: Duration = Duration::from_secs(60);

    #[tokio::test]
    async fn an_editor_that_does_not_start_is_an_error() {
        let dir = tempfile::tempdir().unwrap();
        let (status, message) = open("fondation-no-such-editor", dir.path(), LONG)
            .await
            .unwrap_err();
        assert_eq!(status, StatusCode::NOT_FOUND);
        assert!(message.contains("fondation-no-such-editor"), "{message}");
        let bin = dir.path().join("broken");
        std::fs::write(&bin, "#!/usr/bin/env python3\nimport sys\nsys.exit(4)\n").unwrap();
        install_script_fake_as(&bin, Launcher::NpmShim);
        let bin = bin.display().to_string();
        let (status, _) = open(&bin, dir.path(), LONG).await.unwrap_err();
        assert_eq!(status, StatusCode::BAD_GATEWAY);
        // Not failed yet: opened, as far as the app can be told.
        open(&bin, dir.path(), Duration::ZERO).await.unwrap();
    }

    /// `code` and `cursor` are batch files on Windows, started through cmd.exe.
    #[tokio::test]
    async fn an_editor_opens_the_folder() {
        let dir = tempfile::tempdir().unwrap();
        let project = dir.path().join("mon projet é");
        std::fs::create_dir_all(&project).unwrap();
        let bin = dir.path().join("code");
        std::fs::write(
            &bin,
            "#!/usr/bin/env python3\nimport os, sys\nopen(os.path.join(sys.argv[1], 'opened'), 'w').write('ok')\n",
        )
        .unwrap();
        install_script_fake_as(&bin, Launcher::PlainCmd);
        let bin = bin.display().to_string();
        open(&bin, &project, LONG).await.unwrap();
        for _ in 0..100 {
            if project.join("opened").is_file() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        panic!("the editor did not get the folder");
    }
}
