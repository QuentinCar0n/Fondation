//! What the machine says of its terminals (`FondationAPI+TerminalRemote.swift`).

use std::sync::Arc;

use crate::client::FondationClient;
use crate::logic::calls::DaemonCalls;
use crate::logic::drivers::job;
use crate::logic::fields::Fields;
use crate::logic::swift;

const TIMEOUT_MS: u64 = 60_000;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TerminalStatus {
    pub terminal_id: String,
    /// `starting`, `running`, `exited`, `error`.
    pub status: String,
    pub has_running_subprocess: bool,
    pub exit_code: Option<i64>,
    /// "Task running", "Ready", "Starting", "Exited", "Error", "Not started".
    pub label: String,
    pub is_running: bool,
}

/// `status` "closed", or any other word: a terminal the machine does not have.
#[uniffi::export]
pub fn terminal_status(
    terminal_id: String,
    status: String,
    has_running_subprocess: bool,
    exit_code: Option<i64>,
) -> TerminalStatus {
    TerminalStatus {
        label: match status.as_str() {
            "running" if has_running_subprocess => "Task running",
            "running" => "Ready",
            "starting" => "Starting",
            "exited" => "Exited",
            "error" => "Error",
            _ => "Not started",
        }
        .into(),
        is_running: matches!(status.as_str(), "running" | "starting"),
        terminal_id,
        status,
        has_running_subprocess,
        exit_code,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum TerminalStatuses {
    Listed {
        terminals: Vec<TerminalStatus>,
    },
    /// This link may not see terminals. `message`: of the machine, may be empty.
    Forbidden {
        message: String,
    },
    Failed {
        message: String,
    },
}

fn read(body: &str) -> Option<Vec<TerminalStatus>> {
    let o = swift::json_object(body)?;
    Fields(&o).list("terminals", |f| {
        Some(terminal_status(
            f.text("terminal_id").or_else(|| f.text("terminalId"))?,
            f.text("status")?,
            f.flag("has_running_subprocess")
                .or_else(|| f.flag("hasRunningSubprocess"))?,
            f.int("exit_code").or_else(|| f.int("exitCode")),
        ))
    })
}

pub(crate) async fn fetch_statuses(calls: &dyn DaemonCalls) -> TerminalStatuses {
    let get = |path: &str| calls.call("GET", path.into(), None, TIMEOUT_MS);
    let failed = |message: &str| TerminalStatuses::Failed {
        message: message.into(),
    };
    let answer = get("/api/terminals/status").await;
    match answer.status {
        0 => failed("The machine did not answer."),
        403 => TerminalStatuses::Forbidden {
            message: swift::trim(&answer.body).into(),
        },
        // An older daemon has only the list of the ids: they run.
        404 => {
            let list = get("/api/terminals").await;
            let ids = (list.status == 200)
                .then(|| serde_json::from_str::<Vec<String>>(&list.body).ok())
                .flatten();
            match ids {
                Some(ids) => TerminalStatuses::Listed {
                    terminals: ids
                        .into_iter()
                        .map(|id| terminal_status(id, "running".into(), false, None))
                        .collect(),
                },
                None => failed("The environment did not list its terminals."),
            }
        }
        code => match (code == 200).then(|| read(&answer.body)).flatten() {
            Some(terminals) => TerminalStatuses::Listed { terminals },
            None => match swift::trim(&answer.body) {
                "" => failed(&format!("The request failed ({code}).")),
                text => failed(text),
            },
        },
    }
}

#[uniffi::export]
impl FondationClient {
    pub async fn terminal_statuses(self: Arc<Self>) -> TerminalStatuses {
        job(&self, |c| async move { fetch_statuses(&c).await })
            .await
            .unwrap_or(TerminalStatuses::Failed {
                message: "The app is closing.".into(),
            })
    }
}

/// Written from `fetchTerminalStatuses`.
#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    async fn fetch(steps: &[(&str, u16, &str)]) -> TerminalStatuses {
        let s = Script::new(
            steps
                .iter()
                .map(|(r, code, body)| (r.to_string(), *code, body.to_string())),
        );
        let out = fetch_statuses(&s).await;
        s.done();
        out
    }
    const STATUS: &str = "GET /api/terminals/status";

    #[tokio::test]
    async fn statuses_have_a_label() {
        let body = r#"{"terminals":[
            {"terminal_id":"a","status":"running","has_running_subprocess":true},
            {"terminal_id":"b","status":"running","has_running_subprocess":false},
            {"terminal_id":"c","status":"exited","has_running_subprocess":false,"exit_code":1}]}"#;
        let TerminalStatuses::Listed { terminals } = fetch(&[(STATUS, 200, body)]).await else {
            panic!()
        };
        let labels: Vec<_> = terminals.iter().map(|t| t.label.as_str()).collect();
        assert_eq!(labels, ["Task running", "Ready", "Exited"]);
        assert_eq!(
            (terminals[2].exit_code, terminals[2].is_running),
            (Some(1), false)
        );
        let closed = terminal_status("x".into(), "closed".into(), false, None);
        assert_eq!(closed.label, "Not started");
    }

    #[tokio::test]
    async fn older_daemons_and_refusals() {
        let old = [(STATUS, 404, ""), ("GET /api/terminals", 200, r#"["t1"]"#)];
        let TerminalStatuses::Listed { terminals } = fetch(&old).await else {
            panic!()
        };
        assert_eq!(terminals[0].label, "Ready");
        let failed = |m: &str| TerminalStatuses::Failed { message: m.into() };
        assert_eq!(
            fetch(&[(STATUS, 404, ""), ("GET /api/terminals", 500, "")]).await,
            failed("The environment did not list its terminals.")
        );
        assert_eq!(
            fetch(&[(STATUS, 403, " no scope ")]).await,
            TerminalStatuses::Forbidden {
                message: "no scope".into()
            }
        );
        assert_eq!(
            fetch(&[(STATUS, 500, "")]).await,
            failed("The request failed (500).")
        );
        assert_eq!(fetch(&[(STATUS, 200, "odd")]).await, failed("odd"));
    }
}
