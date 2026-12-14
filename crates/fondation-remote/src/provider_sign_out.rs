//! Provider sign out (T3 SettingsProviderAccountsRouteScreen "Sign out?").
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
use serde_json::{json, Value};

use crate::force_stop::cancel_commands;
use crate::FondationRuntime;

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

    if let SignOutCommand::Run { program, args, env } = command {
        let mut cmd = tokio::process::Command::new(&program);
        cmd.args(&args)
            .envs(env)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        let outcome = tokio::time::timeout(Duration::from_secs(30), cmd.status()).await;
        let ok = matches!(outcome, Ok(Ok(s)) if s.success());
        if !ok {
            tracing::warn!(instance_id = %instance_id, "provider_sign_out_failed");
            return Err(err(StatusCode::BAD_GATEWAY, "Could not sign out."));
        }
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
        assert_eq!(
            sign_out_command("acp", None, &[], Some("  ")),
            None
        );
    }
}
