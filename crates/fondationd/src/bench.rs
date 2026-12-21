//! `fondationd bench`: measures the daemon on a throwaway data directory and, with
//! `--budgets`, fails when a measure is over its budget in `perf-budgets.toml`.
//!
//! The workload is fixed: one project, `--threads` threads each with one turn on the replay
//! provider, then `--idle-secs` of quiet. Nothing touches the user's data directory.
//! `--history-threads` adds the long-history scenario of [`history`] after the quiet window.

mod history;

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_protocol::{
    CommandEnvelope, FramePayload, InteractionMode, OrchestrationCommand, PROTOCOL_VERSION,
    RunState, RuntimeMode, WireFrame,
};
use fondation_remote::FondationRuntime;

/// One measure: key in `perf-budgets.toml`, value, unit.
struct Measure {
    key: &'static str,
    value: f64,
    unit: &'static str,
}

/// Long-history scenario: threads, and items per thread. `None` skips it.
pub(crate) type History = Option<(usize, usize)>;

pub(crate) async fn run(
    threads: usize,
    idle_secs: u64,
    budgets: Option<&Path>,
    long_history: History,
) -> i32 {
    let budgets = match budgets.map(read_budgets).transpose() {
        Ok(b) => b,
        Err(e) => {
            eprintln!("fondationd bench: {e}");
            return 2;
        }
    };
    // Central memory stays in the foreground: no embedding model download (135 MB, a one-time
    // network fetch) and no extraction pass per turn with the titles model CLI. Both ran late
    // into the quiet window and were counted as idle CPU.
    fondation_remote::disable_memory_background_work();
    let tmp = tempfile::tempdir().expect("tempdir");
    let b0 = Instant::now();
    // The bench never imports this Mac's Claude accounts: with them, any provider work a turn
    // starts would run on the owner's real account. `init_runtime` would seed them.
    let rt = crate::try_init_runtime(tmp.path(), 0).unwrap_or_else(|e| {
        eprintln!("fondationd bench: {e}");
        std::process::exit(1);
    });
    if let Err(e) = rt.store.rebuild_search_if_pending() {
        tracing::warn!(error = %e, "search_index_rebuild_failed");
    }
    let boot_ms = ms(b0.elapsed());

    dispatch(
        &rt,
        "bench_proj",
        OrchestrationCommand::CreateProject {
            project_id: "p_bench".into(),
            name: "Fondation Bench".into(),
            root_path: tmp.path().display().to_string(),
        },
    );
    let run_start = Instant::now();
    for i in 0..threads {
        let tid = format!("t_{i}");
        dispatch(
            &rt,
            &format!("ct_{i}"),
            OrchestrationCommand::CreateThread {
                thread_id: tid.clone(),
                project_id: "p_bench".into(),
                title: format!("Bench thread {i}"),
                provider_instance_id: "replay".into(),
                model_id: Some("replay-v1".into()),
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        );
        dispatch(
            &rt,
            &format!("st_{i}"),
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: tid,
                run_id: format!("r_{i}"),
                text: format!("Run benchmark workload #{i} and report metrics"),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        );
    }
    tokio::time::sleep(Duration::from_millis(120)).await;
    let scale_ms = ms(run_start.elapsed());

    // Full rebuild from SQLite, as after a restart: best of 3 to keep the measure steady.
    let state_load_ms = (0..3)
        .map(|_| {
            let t = Instant::now();
            rt.store.rebuild_orchestrator_state().expect("state load");
            ms(t.elapsed())
        })
        .fold(f64::INFINITY, f64::min);

    let shell = rt.store.get_shell_snapshot(rt.descriptor()).expect("shell");
    let json_bytes = serde_json::to_vec(&shell).map(|v| v.len()).unwrap_or(0);
    let wire_bytes = WireFrame {
        protocol_version: PROTOCOL_VERSION,
        request_id: Some(1),
        payload: FramePayload::Shell { snapshot: shell },
    }
    .encode()
    .map(|v| v.len())
    .unwrap_or(0);

    // Quiet window: nothing is sent; the daemon should sleep. It opens once the last turns of the
    // workload are over: on a fast runner their tail was counted as idle CPU.
    let settle_ms = wait_for_turns(&rt).await;
    let cpu0 = cpu_time();
    let w0 = Instant::now();
    tokio::time::sleep(Duration::from_secs(idle_secs)).await;
    let idle_cpu_pct = match (cpu0, cpu_time()) {
        (Some(a), Some(b)) if idle_secs > 0 => {
            (b.saturating_sub(a)).as_secs_f64() / w0.elapsed().as_secs_f64() * 100.0
        }
        _ => 0.0,
    };
    let binary_mib = std::env::current_exe()
        .and_then(std::fs::metadata)
        .map(|m| m.len() as f64 / 1_048_576.0)
        .unwrap_or(0.0);

    let mut measures = vec![
        Measure {
            key: "boot_ms",
            value: boot_ms,
            unit: "ms",
        },
        Measure {
            key: "state_load_ms",
            value: state_load_ms,
            unit: "ms",
        },
        Measure {
            key: "idle_rss_mib",
            value: current_rss_mib(),
            unit: "MiB",
        },
        Measure {
            key: "idle_cpu_pct",
            value: idle_cpu_pct,
            unit: "%",
        },
        Measure {
            key: "binary_mib",
            value: binary_mib,
            unit: "MiB",
        },
    ];

    println!("=== Fondation Benchmark ({threads} threads, {idle_secs} s idle) ===");
    println!("  {threads} threads created + turns : {scale_ms:.2} ms");
    println!("  Last turns over after     : {settle_ms:.0} ms");
    println!("  Shell snapshot wire       : {wire_bytes} B (rmp+zstd) vs {json_bytes} B (JSON)");
    if let Some((h_threads, h_items)) = long_history {
        measures.extend(history::run(&rt, h_threads, h_items));
    }

    let mut over = 0;
    for m in &measures {
        let budget = budgets.as_ref().and_then(|b| b.get(m.key)).copied();
        let verdict = match budget {
            Some(b) if m.value > b => {
                over += 1;
                format!("OVER budget {b} {}", m.unit)
            }
            Some(b) => format!("ok (budget {b} {})", m.unit),
            None => String::new(),
        };
        println!("  {:<26}: {:>10.2} {:<3} {verdict}", m.key, m.value, m.unit);
    }
    if let Some(b) = &budgets {
        for key in b.keys() {
            if !measures.iter().any(|m| m.key == key) {
                eprintln!("fondationd bench: unknown budget `{key}`");
                over += 1;
            }
        }
    }
    // The workload stays offline: a model folder means something started a download.
    if fondation_remote::memory_model_dir(tmp.path()).exists() {
        eprintln!("fondationd bench: the memory embedding model was downloaded during the run");
        over += 1;
    }
    if over > 0 {
        eprintln!(
            "fondationd bench: {over} budget(s) exceeded. Fix the regression, or raise the budget \
             in perf-budgets.toml in its own commit with the reason."
        );
        return 1;
    }
    0
}

/// Waits until no turn runs any more, then one more second for its last writes. 20 s at most: a
/// turn that never ends must not hide in the wait, it stays in the measure. Returns the wait.
async fn wait_for_turns(rt: &Arc<FondationRuntime>) -> f64 {
    let t = Instant::now();
    while t.elapsed() < Duration::from_secs(20) {
        let shell = rt.store.get_shell_snapshot(rt.descriptor()).expect("shell");
        let busy = |s: &RunState| matches!(s, RunState::Starting { .. } | RunState::Running { .. });
        if !shell.active_threads.iter().any(|th| busy(&th.run_state)) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    ms(t.elapsed())
}

fn dispatch(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .expect("bench command");
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}

/// User + system CPU time of this process.
#[cfg(windows)]
fn cpu_time() -> Option<Duration> {
    use windows_sys::Win32::Foundation::FILETIME;
    use windows_sys::Win32::System::Threading::{GetCurrentProcess, GetProcessTimes};
    let zero = FILETIME {
        dwLowDateTime: 0,
        dwHighDateTime: 0,
    };
    let (mut create, mut exit, mut kernel, mut user) = (zero, zero, zero, zero);
    // SAFETY: the pseudo handle is always valid; the four out-pointers are live.
    if unsafe {
        GetProcessTimes(
            GetCurrentProcess(),
            &mut create,
            &mut exit,
            &mut kernel,
            &mut user,
        )
    } == 0
    {
        return None;
    }
    // 100 ns units.
    let t = |f: FILETIME| (u64::from(f.dwHighDateTime) << 32 | u64::from(f.dwLowDateTime)) * 100;
    Some(Duration::from_nanos(t(kernel) + t(user)))
}

/// User + system CPU time of this process.
#[cfg(unix)]
fn cpu_time() -> Option<Duration> {
    let mut ru = std::mem::MaybeUninit::<libc::rusage>::zeroed();
    // SAFETY: `getrusage` fills the struct it is given; RUSAGE_SELF is always valid.
    if unsafe { libc::getrusage(libc::RUSAGE_SELF, ru.as_mut_ptr()) } != 0 {
        return None;
    }
    // SAFETY: the call succeeded, so the struct is initialized.
    let ru = unsafe { ru.assume_init() };
    let tv = |t: libc::timeval| {
        Duration::from_secs(t.tv_sec as u64) + Duration::from_micros(t.tv_usec as u64)
    };
    Some(tv(ru.ru_utime) + tv(ru.ru_stime))
}

/// Resident memory now (not the peak). Read in-process: spawning `ps` here could hang, its
/// pipe being inherited by the `caffeinate` children the daemon starts at the same time.
#[cfg(target_os = "macos")]
fn current_rss_mib() -> f64 {
    let mut r = std::mem::MaybeUninit::<libc::rusage_info_v2>::zeroed();
    // SAFETY: the buffer is a correctly sized `rusage_info_v2` for flavor RUSAGE_INFO_V2.
    let rc = unsafe {
        libc::proc_pid_rusage(
            std::process::id() as i32,
            libc::RUSAGE_INFO_V2,
            r.as_mut_ptr().cast(),
        )
    };
    if rc != 0 {
        return 0.0;
    }
    // SAFETY: the call succeeded, so the struct is initialized.
    unsafe { r.assume_init() }.ri_resident_size as f64 / 1_048_576.0
}

/// Working set now (not the peak).
#[cfg(windows)]
fn current_rss_mib() -> f64 {
    use windows_sys::Win32::System::ProcessStatus::{
        GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS,
    };
    use windows_sys::Win32::System::Threading::GetCurrentProcess;
    // SAFETY: zeroed is a valid value for this plain struct.
    let mut c: PROCESS_MEMORY_COUNTERS = unsafe { std::mem::zeroed() };
    c.cb = std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
    // SAFETY: `c` is a live, correctly sized buffer; the pseudo handle is always valid.
    if unsafe { GetProcessMemoryInfo(GetCurrentProcess(), &mut c, c.cb) } == 0 {
        return 0.0;
    }
    c.WorkingSetSize as f64 / 1_048_576.0
}

#[cfg(all(unix, not(target_os = "macos")))]
fn current_rss_mib() -> f64 {
    // `/proc/self/statm`: size and resident pages.
    let pages = std::fs::read_to_string("/proc/self/statm")
        .ok()
        .and_then(|s| s.split_whitespace().nth(1)?.parse::<f64>().ok())
        .unwrap_or(0.0);
    // SAFETY: sysconf has no preconditions.
    let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) }.max(0) as f64;
    pages * page / 1_048_576.0
}

/// Reads the `[budgets]` table of `perf-budgets.toml`: `key = number` lines, `#` comments.
/// Other tables are for other checks and are skipped.
fn read_budgets(path: &Path) -> Result<BTreeMap<String, f64>, String> {
    let text = std::fs::read_to_string(path)
        .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    parse_budgets(&text).map_err(|e| format!("{}: {e}", path.display()))
}

fn parse_budgets(text: &str) -> Result<BTreeMap<String, f64>, String> {
    let mut out = BTreeMap::new();
    let mut in_budgets = false;
    for (n, raw) in text.lines().enumerate() {
        let line = raw.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') {
            in_budgets = line == "[budgets]";
            continue;
        }
        if !in_budgets {
            continue;
        }
        let (k, v) = line
            .split_once('=')
            .ok_or_else(|| format!("line {}: expected `key = number`", n + 1))?;
        let v: f64 = v
            .trim()
            .replace('_', "")
            .parse()
            .map_err(|_| format!("line {}: `{}` is not a number", n + 1, v.trim()))?;
        out.insert(k.trim().to_string(), v);
    }
    if out.is_empty() {
        return Err("no `[budgets]` table".into());
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_only_the_budgets_table() {
        let b = parse_budgets(
            "# header\n[budgets]\nboot_ms = 1_200 # note\nidle_cpu_pct = 0.5\n\n[core]\nx = [\"a\"]\n",
        )
        .unwrap();
        assert_eq!(b.len(), 2);
        assert_eq!(b["boot_ms"], 1200.0);
        assert_eq!(b["idle_cpu_pct"], 0.5);
    }

    #[test]
    fn rejects_a_non_number_and_a_missing_table() {
        assert!(parse_budgets("[budgets]\nboot_ms = fast\n").is_err());
        assert!(parse_budgets("[core]\nx = 1\n").is_err());
    }

    #[test]
    fn repository_budgets_file_parses() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../perf-budgets.toml");
        assert!(read_budgets(&path).unwrap().contains_key("state_load_ms"));
    }
}
