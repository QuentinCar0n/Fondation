//! Resource monitor.
//!
//! `GET /api/diagnostics/telemetry` returns a snapshot of the daemon and its descendants with
//! native counters (CPU time, resident memory, disk reads and writes from `proc_pid_rusage` on
//! macOS), throughput since the previous snapshot, process starts and exits, host power state
//! (`pmset`, `ioreg`) and collection health. `POST /api/diagnostics/telemetry/restart` resets the
//! collector.

use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;
use std::time::Instant;

use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use parking_lot::Mutex;
use serde::Serialize;
use serde_json::{Value, json};

use crate::now_ms;
use crate::settings_extras::{ProcessRow, descendants, ps_snapshot};

/// Native counters of one process.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize)]
pub struct Counters {
    pub cpu_time_ms: u64,
    pub read_bytes: u64,
    pub write_bytes: u64,
}

#[cfg(target_os = "macos")]
mod native {
    use super::Counters;

    /// `struct rusage_info_v2` (sys/resource.h).
    #[repr(C)]
    #[derive(Default)]
    struct RUsageInfoV2 {
        uuid: [u8; 16],
        user_time: u64,
        system_time: u64,
        pkg_idle_wkups: u64,
        interrupt_wkups: u64,
        pageins: u64,
        wired_size: u64,
        resident_size: u64,
        phys_footprint: u64,
        proc_start_abstime: u64,
        proc_exit_abstime: u64,
        child_user_time: u64,
        child_system_time: u64,
        child_pkg_idle_wkups: u64,
        child_interrupt_wkups: u64,
        child_pageins: u64,
        child_elapsed_abstime: u64,
        diskio_bytesread: u64,
        diskio_byteswritten: u64,
    }

    #[repr(C)]
    #[derive(Default)]
    struct TimebaseInfo {
        numer: u32,
        denom: u32,
    }

    unsafe extern "C" {
        fn proc_pid_rusage(pid: i32, flavor: i32, buffer: *mut RUsageInfoV2) -> i32;
        fn mach_timebase_info(info: *mut TimebaseInfo) -> i32;
    }

    /// None: the process is gone or not readable (counted as inaccessible).
    pub fn counters(pid: u32) -> Option<Counters> {
        let mut r = RUsageInfoV2::default();
        // SAFETY: the buffer is a correctly sized rusage_info_v2; flavor 2 = RUSAGE_INFO_V2.
        let rc = unsafe { proc_pid_rusage(pid as i32, 2, &mut r) };
        if rc != 0 {
            return None;
        }
        let mut tb = TimebaseInfo::default();
        // SAFETY: plain out-parameter.
        unsafe { mach_timebase_info(&mut tb) };
        let (n, d) = if tb.denom == 0 {
            (1, 1)
        } else {
            (tb.numer as u128, tb.denom as u128)
        };
        let ns = (r.user_time as u128 + r.system_time as u128) * n / d;
        Some(Counters {
            cpu_time_ms: (ns / 1_000_000) as u64,
            read_bytes: r.diskio_bytesread,
            write_bytes: r.diskio_byteswritten,
        })
    }
}

#[cfg(windows)]
mod native {
    use super::Counters;
    pub fn counters(pid: u32) -> Option<Counters> {
        let u = fondation_platform::proc_list::usage(pid)?;
        Some(Counters {
            cpu_time_ms: u.cpu_ms,
            read_bytes: u.read_bytes,
            write_bytes: u.write_bytes,
        })
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
mod native {
    use super::Counters;
    pub fn counters(_pid: u32) -> Option<Counters> {
        None
    }
}

/// Host power state shows it ("Host state").
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostPower {
    /// "true" | "false" | "unknown"
    pub on_battery: String,
    pub low_power_mode: String,
    pub idle: String,
    pub idle_seconds: Option<f64>,
    pub locked: String,
    pub suspended: bool,
    /// nominal | fair | serious | critical | unknown
    pub thermal_state: String,
    pub speed_limit_percent: Option<u32>,
}

fn tri(v: Option<bool>) -> String {
    match v {
        Some(true) => "true".into(),
        Some(false) => "false".into(),
        None => "unknown".into(),
    }
}

/// `pmset -g batt` first line: "Now drawing from 'AC Power'" or "'Battery Power'".
pub fn parse_power_source(out: &str) -> Option<bool> {
    let line = out.lines().next()?;
    if line.contains("Battery Power") {
        Some(true)
    } else if line.contains("AC Power") || line.contains("UPS Power") {
        Some(false)
    } else {
        None
    }
}

/// `pmset -g` setting "lowpowermode 1".
pub fn parse_low_power(out: &str) -> Option<bool> {
    out.lines().find_map(|l| {
        let mut it = l.split_whitespace();
        (it.next()? == "lowpowermode").then(|| it.next() == Some("1"))
    })
}

/// `pmset -g therm`: "CPU_Speed_Limit = 100" (absent when nothing was recorded).
pub fn parse_speed_limit(out: &str) -> Option<u32> {
    out.lines().find_map(|l| {
        let (k, v) = l.split_once('=')?;
        (k.trim() == "CPU_Speed_Limit").then(|| v.trim().parse().ok())?
    })
}

/// `ioreg -c IOHIDSystem`: `"HIDIdleTime" = 123456789` (nanoseconds).
pub fn parse_idle_seconds(out: &str) -> Option<f64> {
    out.lines().find_map(|l| {
        let i = l.find("\"HIDIdleTime\" = ")?;
        l[i + 16..]
            .trim()
            .parse::<u64>()
            .ok()
            .map(|ns| ns as f64 / 1e9)
    })
}

fn run(cmd: &str, args: &[&str]) -> String {
    std::process::Command::new(cmd)
        .args(args)
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        .unwrap_or_default()
}

fn host_power() -> HostPower {
    if !cfg!(target_os = "macos") {
        return HostPower {
            on_battery: tri(None),
            low_power_mode: tri(None),
            idle: tri(None),
            locked: tri(None),
            thermal_state: "unknown".into(),
            ..Default::default()
        };
    }
    let idle_seconds = parse_idle_seconds(&run("ioreg", &["-c", "IOHIDSystem", "-d", "4"]));
    let speed = parse_speed_limit(&run("pmset", &["-g", "therm"]));
    let thermal = match speed {
        Some(s) if s < 50 => "critical",
        Some(s) if s < 80 => "serious",
        Some(s) if s < 100 => "fair",
        _ => "nominal",
    };
    HostPower {
        on_battery: tri(parse_power_source(&run("pmset", &["-g", "batt"]))),
        low_power_mode: tri(parse_low_power(&run("pmset", &["-g"])).or(Some(false))),
        idle: tri(idle_seconds.map(|s| s >= 300.0)),
        idle_seconds,
        locked: tri(None),
        suspended: false,
        thermal_state: thermal.into(),
        speed_limit_percent: speed.or(Some(100)),
    }
}

#[derive(Default)]
struct Collector {
    /// pid -> (start-of-process identity: ps etime start, counters, sampled at ms)
    last: HashMap<u32, (Counters, i64)>,
    peak_rss_kb: HashMap<u32, u64>,
    known: HashSet<u32>,
    starts: u64,
    exits: u64,
    restarts: u64,
    last_read_ms: Option<i64>,
}

fn collector() -> &'static Mutex<Collector> {
    static C: OnceLock<Mutex<Collector>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(Collector::default()))
}

fn category(row: &ProcessRow, root: u32) -> &'static str {
    let c = row.command.to_ascii_lowercase();
    let shells: &[&str] = if cfg!(windows) {
        &["powershell", "pwsh", "cmd.exe", "bash"]
    } else {
        &["zsh", "bash", "/fish", "login"]
    };
    if row.pid == root {
        "server"
    } else if c.contains("claude")
        || c.contains("codex")
        || c.contains("opencode")
        || c.contains("acp")
    {
        "provider"
    } else if shells.iter().any(|s| c.contains(s)) {
        "terminal"
    } else {
        "backendChild"
    }
}

/// Builds one snapshot from `ps` rows and a counter reader (injected for tests).
pub fn snapshot_from(
    rows: &[ProcessRow],
    root: u32,
    read: &dyn Fn(u32) -> Option<Counters>,
    now: i64,
) -> Value {
    let started = Instant::now();
    let mut c = collector().lock();
    let mut tree: Vec<ProcessRow> = rows.iter().filter(|r| r.pid == root).cloned().collect();
    tree.extend(descendants(rows, root));
    let live: HashSet<u32> = tree.iter().map(|r| r.pid).collect();
    if !c.known.is_empty() {
        c.starts += live.difference(&c.known).count() as u64;
        c.exits += c.known.difference(&live).count() as u64;
    }
    c.known = live.clone();
    let elapsed_s = c
        .last_read_ms
        .map(|t| ((now - t) as f64 / 1000.0).max(0.001));
    let mut inaccessible = 0u64;
    let mut procs = vec![];
    let (mut cpu, mut rss, mut cpu_ms, mut rd, mut wr, mut rd_s, mut wr_s, mut peaks) =
        (0f64, 0u64, 0u64, 0u64, 0u64, 0f64, 0f64, 0u64);
    for r in &tree {
        let n = read(r.pid);
        if n.is_none() {
            inaccessible += 1;
        }
        let n = n.unwrap_or_default();
        let (rps, wps) = match (c.last.get(&r.pid), elapsed_s) {
            (Some((p, _)), Some(e)) => (
                n.read_bytes.saturating_sub(p.read_bytes) as f64 / e,
                n.write_bytes.saturating_sub(p.write_bytes) as f64 / e,
            ),
            _ => (0.0, 0.0),
        };
        let peak = c.peak_rss_kb.entry(r.pid).or_insert(0);
        *peak = (*peak).max(r.rss_kb);
        let peak = *peak;
        c.last.insert(r.pid, (n, now));
        cpu += r.cpu;
        rss += r.rss_kb;
        cpu_ms += n.cpu_time_ms;
        rd += n.read_bytes;
        wr += n.write_bytes;
        rd_s += rps;
        wr_s += wps;
        peaks += peak;
        procs.push(json!({
            "pid": r.pid, "ppid": r.ppid, "command": r.command, "elapsed": r.elapsed,
            "category": category(r, root), "cpuPercent": r.cpu, "rssBytes": r.rss_kb * 1024,
            "peakRssBytes": peak * 1024, "cpuTimeMs": n.cpu_time_ms,
            "ioReadBytes": n.read_bytes, "ioWriteBytes": n.write_bytes,
            "ioReadBytesPerSecond": rps, "ioWriteBytesPerSecond": wps,
        }));
    }
    c.last.retain(|pid, _| live.contains(pid));
    c.peak_rss_kb.retain(|pid, _| live.contains(pid));
    c.last_read_ms = Some(now);
    let native_ok = cfg!(any(target_os = "macos", windows)) && inaccessible < tree.len() as u64;
    json!({
        "readAt": now,
        "sampleIntervalMs": 0,
        "aggregate": {
            "currentCpuPercent": cpu, "currentRssBytes": rss * 1024, "peakRssBytes": peaks * 1024,
            "cpuTimeMs": cpu_ms, "processCount": tree.len(), "processStarts": c.starts,
            "processExits": c.exits, "ioReadBytes": rd, "ioWriteBytes": wr,
            "ioReadBytesPerSecond": rd_s, "ioWriteBytesPerSecond": wr_s,
        },
        "processes": procs,
        "health": {
            "native": { "status": if native_ok { "ok" } else { "unavailable" } },
            "collectionDurationMicros": started.elapsed().as_micros() as u64,
            "scannedProcessCount": rows.len(),
            "retainedProcessCount": tree.len(),
            "inaccessibleProcessCount": inaccessible,
            "restartCount": c.restarts,
        },
    })
}

async fn api_snapshot() -> Result<Json<Value>, (StatusCode, String)> {
    let v = tokio::task::spawn_blocking(|| {
        let rows = ps_snapshot()?;
        let mut snap = snapshot_from(&rows, std::process::id(), &native::counters, now_ms());
        let power = host_power();
        snap["speedLimitPercent"] = json!(power.speed_limit_percent);
        snap["power"] = serde_json::to_value(&power).unwrap_or(Value::Null);
        Ok(snap)
    })
    .await
    .unwrap_or(Ok(Value::Null))
    .map_err(|e: String| (StatusCode::SERVICE_UNAVAILABLE, e))?;
    Ok(Json(v))
}

/// "Retry monitor": drops the collector state and counts the restart.
pub fn restart() -> u64 {
    let mut c = collector().lock();
    let restarts = c.restarts + 1;
    *c = Collector {
        restarts,
        ..Collector::default()
    };
    restarts
}

async fn api_restart() -> Json<Value> {
    Json(json!({ "restartCount": restart() }))
}

pub fn router() -> Router {
    Router::new()
        .route("/api/diagnostics/telemetry", get(api_snapshot))
        .route("/api/diagnostics/telemetry/restart", post(api_restart))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(pid: u32, ppid: u32, cmd: &str, rss: u64) -> ProcessRow {
        ProcessRow {
            pid,
            ppid,
            cpu: 1.5,
            rss_kb: rss,
            elapsed: "00:10".into(),
            command: cmd.into(),
        }
    }

    #[test]
    fn parses_host_power_tools() {
        assert_eq!(
            parse_power_source("Now drawing from 'Battery Power'\n -InternalBattery-0"),
            Some(true)
        );
        assert_eq!(
            parse_power_source("Now drawing from 'AC Power'"),
            Some(false)
        );
        assert_eq!(parse_low_power(" lowpowermode         1\n"), Some(true));
        assert_eq!(parse_low_power(" sleep 1\n"), None);
        assert_eq!(parse_speed_limit("CPU_Speed_Limit \t= 72\n"), Some(72));
        assert_eq!(
            parse_idle_seconds("    |   \"HIDIdleTime\" = 2500000000\n"),
            Some(2.5)
        );
    }

    #[test]
    fn snapshot_counts_tree_throughput_starts_and_exits() {
        restart();
        let rows = vec![
            row(10, 1, "fondationd", 1000),
            row(11, 10, "/usr/bin/claude", 500),
            row(99, 1, "other", 9999),
        ];
        let read = |pid: u32| match pid {
            10 => Some(Counters {
                cpu_time_ms: 100,
                read_bytes: 1000,
                write_bytes: 0,
            }),
            11 => None,
            _ => Some(Counters::default()),
        };
        let a = snapshot_from(&rows, 10, &read, 1_000);
        assert_eq!(a["aggregate"]["processCount"], 2);
        assert_eq!(a["health"]["inaccessibleProcessCount"], 1);
        assert_eq!(a["health"]["scannedProcessCount"], 3);
        assert_eq!(a["processes"][1]["category"], "provider");
        let rows2 = vec![row(10, 1, "fondationd", 2000), row(12, 10, "zsh", 10)];
        let read2 = |pid: u32| match pid {
            10 => Some(Counters {
                cpu_time_ms: 300,
                read_bytes: 3000,
                write_bytes: 500,
            }),
            _ => Some(Counters::default()),
        };
        let b = snapshot_from(&rows2, 10, &read2, 3_000);
        assert_eq!(b["aggregate"]["processStarts"], 1);
        assert_eq!(b["aggregate"]["processExits"], 1);
        assert_eq!(b["aggregate"]["ioReadBytesPerSecond"], 1000.0);
        assert_eq!(b["aggregate"]["peakRssBytes"], (2000 + 10) * 1024);
        assert_eq!(restart(), b["health"]["restartCount"].as_u64().unwrap() + 1);
    }

    #[cfg(any(target_os = "macos", windows))]
    #[test]
    fn reads_own_native_counters() {
        let n = native::counters(std::process::id()).expect("own process readable");
        assert!(n.cpu_time_ms < 10_000_000);
    }
}
