//! Provider sign out.
//!
//! - `POST /api/providers/{instance_id}/sign-out`: stops the running threads of this provider
//!   instance (they share its sign-in), then runs the provider CLI's own logout command on this
//!   machine. Thread history is kept. Codex runs `codex logout`, Claude runs `claude auth logout`
//!   with the instance's `KEY=VALUE` arguments (for example `CLAUDE_CONFIG_DIR`) as environment.
//!   The test provider `replay` has no sign-in: the call only stops its threads.
//!   Other drivers answer 400 "Sign out of this provider on the environment's machine.".
//! - `FONDATION_PROVIDER_SIGN_OUT_COMMAND` replaces the logout command (tests only).

use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::CommandEnvelope;
use fondation_providers::agent_process::{agent_command, spawn_agent};
use serde_json::{Value, json};

use crate::FondationRuntime;
use crate::force_stop::cancel_commands;

/// What signing out runs for a driver.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SignOutCommand {
    /// Nothing to run (test provider without a sign-in).
    None,
    /// Program, arguments and extra environment.
    Run {
        program: String,
        args: Vec<String>,
        env: Vec<(String, String)>,
    },
}

/// Logout command of a driver. `None` when Fondation cannot sign out of this provider.
pub fn sign_out_command(
    driver_kind: &str,
    binary_path: Option<&str>,
    instance_args: &[String],
    override_cmd: Option<&str>,
) -> Option<SignOutCommand> {
    let env: Vec<(String, String)> = instance_args
        .iter()
        .filter_map(|a| {
            let (k, v) = a.split_once('=')?;
            let valid = !k.is_empty()
                && k.chars()
                    .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_');
            valid.then(|| (k.to_string(), v.to_string()))
        })
        .collect();
    if let Some(cmd) = override_cmd.filter(|c| !c.trim().is_empty()) {
        let mut parts = cmd.split_whitespace().map(str::to_string);
        let program = parts.next()?;
        return Some(SignOutCommand::Run {
            program,
            args: parts.collect(),
            env,
        });
    }
    let bin = |default: &str| {
        binary_path
            .filter(|b| !b.trim().is_empty())
            .unwrap_or(default)
            .to_string()
    };
    match driver_kind {
        "replay" => Some(SignOutCommand::None),
        "codex" => Some(SignOutCommand::Run {
            program: bin("codex"),
            args: vec!["logout".into()],
            env,
        }),
        "claude" => Some(SignOutCommand::Run {
            program: bin("claude"),
            args: vec!["auth".into(), "logout".into()],
            env,
        }),
        _ => None,
    }
}

/// Runs a [`SignOutCommand::Run`]. The agent is found and started as a turn starts it, so an npm
/// install works on Windows too; past the time limit it is ended with what it started.
pub async fn run_sign_out(
    program: &str,
    args: &[String],
    env: Vec<(String, String)>,
) -> Result<(), String> {
    let mut cmd = agent_command(std::path::Path::new(program));
    cmd.args(args)
        .envs(env)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let (mut child, tree) =
        spawn_agent(&mut cmd).map_err(|e| format!("{program} could not start: {e}"))?;
    let status = tokio::time::timeout(SIGN_OUT_LIMIT, child.wait())
        .await
        .map_err(|_| {
            format!(
                "{program} did not finish within {} s",
                SIGN_OUT_LIMIT.as_secs()
            )
        })?
        .map_err(|e| e.to_string())?;
    tree.finish(status.success());
    if status.success() {
        Ok(())
    } else {
        Err(format!("{program} ended with {status}"))
    }
}

const SIGN_OUT_LIMIT: Duration = Duration::from_secs(30);

type ApiErr = (StatusCode, Json<Value>);

fn err(code: StatusCode, message: &str) -> ApiErr {
    (code, Json(json!({ "error": message })))
}

async fn api_sign_out(
    State(rt): State<Arc<FondationRuntime>>,
    Path(instance_id): Path<String>,
) -> Result<Json<Value>, ApiErr> {
    let configs = rt
        .store
        .list_provider_configs()
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()))?;
    let statuses = rt.providers.list_statuses().await;
    let (driver, binary, args) = configs
        .iter()
        .find(|c| c.instance_id == instance_id)
        .map(|c| (c.driver_kind.clone(), c.binary_path.clone(), c.args.clone()))
        .or_else(|| {
            statuses
                .iter()
                .find(|s| s.instance_id == instance_id)
                .map(|s| (s.driver_kind.clone(), None, Vec::new()))
        })
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "Unknown provider."))?;
    let override_cmd = std::env::var("FONDATION_PROVIDER_SIGN_OUT_COMMAND").ok();
    let Some(command) =
        sign_out_command(&driver, binary.as_deref(), &args, override_cmd.as_deref())
    else {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Sign out of this provider on the environment's machine.",
        ));
    };

    // Running threads that share this sign-in stop first. Their history stays.
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()))?;
    let mut stopped = Vec::new();
    for (thread_id, thread) in &state.threads {
        if rt.thread_provider(thread_id).as_deref() != Some(instance_id.as_str()) {
            continue;
        }
        let commands = cancel_commands(thread_id, &thread.run_state);
        if commands.is_empty() {
            continue;
        }
        if let Some(adapter) = rt.providers.get(&instance_id) {
            let _ = adapter.cancel_turn(thread_id).await;
        }
        for command in commands {
            rt.dispatch(CommandEnvelope {
                idempotency_key: format!("sign_out_{}", uuid::Uuid::now_v7().simple()),
                command,
            })
            .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, &e))?;
        }
        stopped.push(thread_id.clone());
    }
    stopped.sort();

    if let SignOutCommand::Run { program, args, env } = command
        && let Err(e) = run_sign_out(&program, &args, env).await
    {
        tracing::warn!(instance_id = %instance_id, error = %e, "provider_sign_out_failed");
        let message = format!("Could not sign out: {e}.");
        return Err(err(StatusCode::BAD_GATEWAY, &message));
    }
    tracing::info!(instance_id = %instance_id, stopped = stopped.len(), "provider_signed_out");
    Ok(Json(
        json!({ "instanceId": instance_id, "stoppedThreadIds": stopped }),
    ))
}

pub fn provider_sign_out_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route("/api/providers/{instance_id}/sign-out", post(api_sign_out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_sign_out_runs_an_npm_installed_cli_and_says_why_it_failed() {
        use fondation_providers::agent_process::test_support::{Launcher, install_script_fake_as};
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("codex");
        std::fs::write(
            &bin,
            "#!/usr/bin/env python3\nimport os, sys\nsys.exit(0 if sys.argv[1:] == ['logout'] and os.environ.get('CODEX_HOME') == 'x' else 3)\n",
        )
        .unwrap();
        install_script_fake_as(&bin, Launcher::NpmShim);
        let program = bin.display().to_string();
        let env = vec![("CODEX_HOME".to_string(), "x".to_string())];
        run_sign_out(&program, &["logout".into()], env)
            .await
            .unwrap();
        let err = run_sign_out(&program, &["logout".into()], vec![])
            .await
            .unwrap_err();
        assert!(err.contains('3'), "{err}");
        let err = run_sign_out("fondation-no-such-cli", &[], vec![])
            .await
            .unwrap_err();
        assert!(err.contains("could not start"), "{err}");
    }

    #[test]
    fn sign_out_command_per_driver() {
        assert_eq!(
            sign_out_command("replay", None, &[], None),
            Some(SignOutCommand::None)
        );
        assert_eq!(
            sign_out_command("codex", None, &[], None),
            Some(SignOutCommand::Run {
                program: "codex".into(),
                args: vec!["logout".into()],
                env: vec![],
            })
        );
        assert_eq!(
            sign_out_command(
                "claude",
                Some("/opt/bin/claude"),
                &["CLAUDE_CONFIG_DIR=/srv/work".into(), "--verbose".into()],
                None
            ),
            Some(SignOutCommand::Run {
                program: "/opt/bin/claude".into(),
                args: vec!["auth".into(), "logout".into()],
                env: vec![("CLAUDE_CONFIG_DIR".into(), "/srv/work".into())],
            })
        );
        assert_eq!(sign_out_command("acp", None, &[], None), None);
    }

    #[test]
    fn sign_out_override_replaces_the_command() {
        assert_eq!(
            sign_out_command("acp", None, &[], Some("/bin/true now")),
            Some(SignOutCommand::Run {
                program: "/bin/true".into(),
                args: vec!["now".into()],
                env: vec![],
            })
        );
        assert_eq!(sign_out_command("acp", None, &[], Some("  ")), None);
    }
}
