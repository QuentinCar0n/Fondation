//! Host pressure.
//!
//! `GET /api/host-pressure` answers the severe pressure kinds of the daemon's machine, the free disk
//! space and the heaviest agents (working threads whose provider process is alive, by resident memory):
//! `{ "kinds": ["memory"], "disk_free_bytes": 1, "heaviest_agents": [{ "thread_id", "agent", "memory_bytes" }] }`.
//! Only severe pressure counts: macOS memory pressure level warning or critical, less than
//! 5 GB free on the data volume, a load average above twice the CPU count.
//! `GET /api/shell/agent-alive?thread_id=` tells whether a stopped turn's process still runs.
//! Windows: only the free space of the data folder's volume is measured; `unmeasured` names the
//! kinds that are not (`["memory", "cpu"]`), so their absence from `kinds` says nothing.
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
    /// CPU used, in cores (`ps %cpu` / 100, one decimal). `cpuCores`.
    pub cpu_cores: Option<f64>,
}

#[derive(Debug, Serialize)]
pub struct HostPressure {
    pub kinds: Vec<&'static str>,
    pub disk_free_bytes: Option<u64>,
    pub heaviest_agents: Vec<HostPressureAgent>,
    /// `memory` when memory or disk is short, else `cpu`.
    pub ranked_by: &'static str,
    /// Kinds this system gives no measure of.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub unmeasured: Vec<&'static str>,
}

/// Agents ranked by what is short: memory first, else CPU (cores) for CPU or I/O pressure.
pub fn ranking(kinds: &[&str]) -> &'static str {
    if kinds.iter().any(|k| *k == "cpu" || *k == "io") && !kinds.contains(&"memory") {
        "cpu"
    } else {
        "memory"
    }
}

/// `ps -o rss=,%cpu=` line: resident kilobytes and CPU percent, to bytes and cores.
#[cfg(any(not(windows), test))]
pub fn parse_ps_usage(out: &str) -> (u64, Option<f64>) {
    let mut it = out.split_whitespace();
    let rss = it.next().and_then(|v| v.parse::<u64>().ok()).unwrap_or(0) * 1024;
    let cores = it
        .next()
        .and_then(|v| v.replace(',', ".").parse::<f64>().ok())
        .map(|pct| (pct / 10.0).round() / 10.0);
    (rss, cores)
}

fn run(cmd: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(cmd).args(args).output().ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// Kinds forced by `FONDATION_HOST_PRESSURE`, in this order (memory, disk, cpu, io).
pub fn forced_kinds(value: &str) -> Vec<&'static str> {
    ["memory", "disk", "cpu", "io"]
        .into_iter()
        .filter(|k| value.split(',').any(|v| v.trim() == *k))
        .collect()
}

/// `df -k` free kilobytes (4th column of the second line) to bytes.
#[cfg(any(not(windows), test))]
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
    if cfg!(windows) {
        if disk_free.is_some_and(|b| b < DISK_LOW_BYTES) {
            kinds.push("disk");
        }
        return kinds;
    }
    // 1 normal, 2 warning, 4 critical.
    if let Some(level) = run("sysctl", &["-n", "kern.memorystatus_vm_pressure_level"])
        .and_then(|s| s.parse::<u32>().ok())
        && level >= 2
    {
        kinds.push("memory");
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

/// Free space of the volume that holds the daemon's data (Windows) or the home folder.
#[cfg(windows)]
fn disk_free(rt: &FondationRuntime) -> Option<u64> {
    fondation_platform::proc_list::disk_free_bytes(rt.store.data_dir()).ok()
}

#[cfg(not(windows))]
fn disk_free(_rt: &FondationRuntime) -> Option<u64> {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/".into());
    run("df", &["-k", &home]).and_then(|o| parse_df_free(&o))
}

/// The kinds [`measured_kinds`] cannot tell here.
fn unmeasured(disk_free: Option<u64>) -> Vec<&'static str> {
    if !cfg!(windows) {
        return Vec::new();
    }
    let mut kinds = vec!["memory", "cpu"];
    if disk_free.is_none() {
        kinds.push("disk");
    }
    kinds
}

/// Memory and processor use of an agent. Windows: `None` when it cannot be read, and the use of
/// the agent itself, not of the cmd.exe it may have been started through.
fn agent_usage(pid: u32) -> Option<(u64, Option<f64>)> {
    #[cfg(windows)]
    {
        let pid = fondation_providers::agent_process::agent_pid(pid);
        crate::windows_processes::usage_of(pid).map(|(memory, cores)| (memory, Some(cores)))
    }
    #[cfg(not(windows))]
    Some(
        run("ps", &["-o", "rss=,%cpu=", "-p", &pid.to_string()])
            .map(|s| parse_ps_usage(&s))
            .unwrap_or((0, None)),
    )
}

async fn api_host_pressure(State(rt): State<Arc<FondationRuntime>>) -> Json<HostPressure> {
    let disk_free = disk_free(&rt);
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
                let Some((memory_bytes, cpu_cores)) = agent_usage(proc_pid) else {
                    continue;
                };
                agents.push(HostPressureAgent {
                    thread_id: Some(id.clone()),
                    agent: adapter.label().to_string(),
                    memory_bytes,
                    cpu_cores,
                });
            }
        }
        if ranking(&kinds) == "cpu" {
            agents.sort_by(|a, b| {
                b.cpu_cores
                    .unwrap_or(0.0)
                    .total_cmp(&a.cpu_cores.unwrap_or(0.0))
            });
        } else {
            agents.sort_by_key(|a| std::cmp::Reverse(a.memory_bytes));
        }
        agents.truncate(3);
    }
    let ranked_by = ranking(&kinds);
    Json(HostPressure {
        kinds,
        disk_free_bytes: disk_free,
        heaviest_agents: agents,
        ranked_by,
        unmeasured: unmeasured(disk_free),
    })
}

#[derive(Debug, serde::Deserialize)]
pub struct AgentAliveQuery {
    pub thread_id: String,
}

/// `GET /api/shell/agent-alive?thread_id=` `{ "alive": bool }`: whether the provider process of the
/// thread's last turn still runs. A Stop marks the run cancelled at once; an agent that ignores SIGTERM
/// keeps running, which is when the app shows "Not responding to Stop" and offers Force stop.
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
    fn forced_kinds_keep_their_order_and_skip_unknown() {
        assert_eq!(forced_kinds("disk,memory,bogus"), vec!["memory", "disk"]);
        assert!(forced_kinds("1").is_empty());
    }

    #[cfg(windows)]
    #[test]
    fn a_full_disk_is_told_and_what_is_not_measured_too_windows() {
        assert_eq!(measured_kinds(Some(DISK_LOW_BYTES - 1)), ["disk"]);
        assert!(measured_kinds(Some(DISK_LOW_BYTES)).is_empty());
        assert_eq!(unmeasured(Some(1)), ["memory", "cpu"]);
        assert_eq!(unmeasured(None), ["memory", "cpu", "disk"]);
        assert!(agent_usage(std::process::id()).unwrap().0 > 1 << 20);
        assert!(agent_usage(4_000_000_000).is_none());
    }

    #[test]
    fn ranks_by_cpu_only_without_memory_pressure() {
        assert_eq!(ranking(&["cpu"]), "cpu");
        assert_eq!(ranking(&["io"]), "cpu");
        assert_eq!(ranking(&["memory", "cpu"]), "memory");
        assert_eq!(ranking(&["disk"]), "memory");
    }

    #[test]
    fn parses_ps_rss_and_cpu() {
        assert_eq!(
            parse_ps_usage("  20480  153.4\n"),
            (20480 * 1024, Some(1.5))
        );
        assert_eq!(parse_ps_usage("1024"), (1024 * 1024, None));
    }

    #[test]
    fn parses_df_free_bytes() {
        let out = "Filesystem 1024-blocks Used Available Capacity iused ifree %iused Mounted on\n/dev/disk3s5 971350180 800000000 120000000 87% 1 2 0% /System/Volumes/Data\n";
        assert_eq!(parse_df_free(out), Some(120_000_000 * 1024));
        assert_eq!(parse_df_free("header only"), None);
    }
}
