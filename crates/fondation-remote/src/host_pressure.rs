//! Host pressure (T3 `config.hostPressure`, read by the iOS HostPressurePill and the thread row icon).
//!
//! `GET /api/host-pressure` answers the severe pressure kinds of the daemon's machine, the free disk
//! space and the heaviest agents (working threads whose provider process is alive, by resident memory):
//! `{ "kinds": ["memory"], "disk_free_bytes": 1, "heaviest_agents": [{ "thread_id", "agent", "memory_bytes" }] }`.
//! Only severe pressure counts, like T3: macOS memory pressure level warning or critical, less than
//! 5 GB free on the data volume, a load average above twice the CPU count.
//! `GET /api/shell/agent-alive?thread_id=` tells whether a stopped turn's process still runs.
//! `FONDATION_HOST_PRESSURE=memory,disk,cpu` forces kinds (captures and tests on a healthy machine).

use std::process::Command;
use std::sync::Arc;

use axum::extract::State;
use axum::routing::get;
use axum::{Json, Router};
use serde::Serialize;

use crate::FondationRuntime;

const DISK_LOW_BYTES: u64 = 5_000_000_000;

#[derive(Debug, Serialize, PartialEq)]
pub struct HostPressureAgent {
    pub thread_id: Option<String>,
    pub agent: String,
    pub memory_bytes: u64,
}

#[derive(Debug, Serialize)]
pub struct HostPressure {
    pub kinds: Vec<&'static str>,
    pub disk_free_bytes: Option<u64>,
    pub heaviest_agents: Vec<HostPressureAgent>,
}

fn run(cmd: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(cmd).args(args).output().ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// Kinds forced by `FONDATION_HOST_PRESSURE`, in T3's order (memory, disk, cpu, io).
pub fn forced_kinds(value: &str) -> Vec<&'static str> {
    ["memory", "disk", "cpu", "io"]
        .into_iter()
        .filter(|k| value.split(',').any(|v| v.trim() == *k))
        .collect()
}

/// `df -k` free kilobytes (4th column of the second line) to bytes.
pub fn parse_df_free(out: &str) -> Option<u64> {
    let line = out.lines().nth(1)?;
    line.split_whitespace()
        .nth(3)?
        .parse::<u64>()
        .ok()
        .map(|kb| kb * 1024)
}

fn measured_kinds(disk_free: Option<u64>) -> Vec<&'static str> {
    let mut kinds = Vec::new();
    // 1 normal, 2 warning, 4 critical.
    if let Some(level) = run("sysctl", &["-n", "kern.memorystatus_vm_pressure_level"])
        .and_then(|s| s.parse::<u32>().ok())
    {
        if level >= 2 {
            kinds.push("memory");
        }
    }
    if disk_free.is_some_and(|b| b < DISK_LOW_BYTES) {
        kinds.push("disk");
    }
    let cpus = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1) as f64;
    let load = run("sysctl", &["-n", "vm.loadavg"]).and_then(|s| {
        s.trim_matches(|c| c == '{' || c == '}')
            .split_whitespace()
            .next()
            .and_then(|v| v.parse::<f64>().ok())
    });
    if load.is_some_and(|l| l > cpus * 2.0) {
        kinds.push("cpu");
    }
    kinds
}

async fn api_host_pressure(State(rt): State<Arc<FondationRuntime>>) -> Json<HostPressure> {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/".into());
    let disk_free = run("df", &["-k", &home]).and_then(|o| parse_df_free(&o));
    let kinds = match std::env::var("FONDATION_HOST_PRESSURE") {
        Ok(v) if !v.is_empty() && v != "0" => {
            let k = forced_kinds(&v);
            if k.is_empty() { vec!["memory"] } else { k }
        }
        _ => measured_kinds(disk_free),
    };
    let mut agents = Vec::new();
    if !kinds.is_empty() {
        if let Ok(state) = rt.store.load_orchestrator_state() {
            for (id, t) in state.threads.iter() {
                use fondation_protocol::RunState;
                if !matches!(
                    t.run_state,
                    RunState::Starting { .. }
                        | RunState::Running { .. }
                        | RunState::AwaitingInput { .. }
                        | RunState::Compacting { .. }
                ) {
                    continue;
                }
                let Some(pid) = rt.thread_provider(id) else {
                    continue;
                };
                let Some(adapter) = rt.providers.get(&pid) else {
                    continue;
                };
                let Some(proc_pid) = adapter.running_pid(id) else {
                    continue;
                };
                let rss_kb = run("ps", &["-o", "rss=", "-p", &proc_pid.to_string()])
                    .and_then(|s| s.trim().parse::<u64>().ok())
                    .unwrap_or(0);
                agents.push(HostPressureAgent {
                    thread_id: Some(id.clone()),
                    agent: adapter.label().to_string(),
                    memory_bytes: rss_kb * 1024,
                });
            }
        }
        agents.sort_by(|a, b| b.memory_bytes.cmp(&a.memory_bytes));
        agents.truncate(3);
    }
    Json(HostPressure {
        kinds,
        disk_free_bytes: disk_free,
        heaviest_agents: agents,
    })
}

#[derive(Debug, serde::Deserialize)]
pub struct AgentAliveQuery {
    pub thread_id: String,
}

/// `GET /api/shell/agent-alive?thread_id=` `{ "alive": bool }`: whether the provider process of the
/// thread's last turn still runs. A Stop marks the run cancelled at once; an agent that ignores SIGTERM
/// keeps running, which is when T3 shows "Not responding to Stop" and offers Force stop.
async fn api_agent_alive(
    State(rt): State<Arc<FondationRuntime>>,
    axum::extract::Query(q): axum::extract::Query<AgentAliveQuery>,
) -> Json<serde_json::Value> {
    let alive = rt
        .thread_provider(&q.thread_id)
        .and_then(|pid| rt.providers.get(&pid))
        .and_then(|a| a.running_pid(&q.thread_id))
        .is_some();
    Json(serde_json::json!({ "alive": alive }))
}

pub fn host_pressure_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/host-pressure", get(api_host_pressure))
        .route("/api/shell/agent-alive", get(api_agent_alive))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forced_kinds_keep_t3_order_and_skip_unknown() {
        assert_eq!(forced_kinds("disk,memory,bogus"), vec!["memory", "disk"]);
        assert!(forced_kinds("1").is_empty());
    }

    #[test]
    fn parses_df_free_bytes() {
        let out = "Filesystem 1024-blocks Used Available Capacity iused ifree %iused Mounted on\n/dev/disk3s5 971350180 800000000 120000000 87% 1 2 0% /System/Volumes/Data\n";
        assert_eq!(parse_df_free(out), Some(120_000_000 * 1024));
        assert_eq!(parse_df_free("header only"), None);
    }
}
