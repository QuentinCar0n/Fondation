//! Windows: the process rows of the diagnostics pages and of the host pressure, from the system
//! itself (`fondation_platform::proc_list`), where the other systems read `ps`.

use std::collections::HashMap;
use std::sync::{Mutex, OnceLock, PoisonError};

use fondation_platform::proc_list::{self, Usage};

use crate::now_ms;
use crate::settings_extras::{ProcessRow, descendants};

/// Two readings closer than this give no useful share: the last one is kept.
const MIN_INTERVAL_MS: i64 = 500;

/// Last reading of a process, under its pid and start time.
#[derive(Clone, Copy)]
struct Reading {
    cpu_ms: u64,
    at_ms: i64,
    percent: f64,
}

type Readings = HashMap<(u32, i64), Reading>;

fn readings() -> &'static Mutex<Readings> {
    static R: OnceLock<Mutex<Readings>> = OnceLock::new();
    R.get_or_init(Default::default)
}

/// Processor share of a process (100 is one core), since the last reading, else since it started.
fn cpu_percent(last: &mut Readings, pid: u32, u: &Usage, now: i64) -> f64 {
    let share = |cpu_ms: u64, over_ms: i64| cpu_ms as f64 * 100.0 / over_ms.max(1) as f64;
    let key = (pid, u.started_ms);
    let percent = match last.get(&key) {
        Some(r) if now - r.at_ms < MIN_INTERVAL_MS => return r.percent,
        Some(r) => share(u.cpu_ms.saturating_sub(r.cpu_ms), now - r.at_ms),
        None => share(u.cpu_ms, now - u.started_ms),
    };
    let percent = (percent * 10.0).round() / 10.0;
    last.insert(
        key,
        Reading {
            cpu_ms: u.cpu_ms,
            at_ms: now,
            percent,
        },
    );
    percent
}

/// `[[dd-]hh:]mm:ss`, as `ps` writes an elapsed time.
fn elapsed(ms: i64) -> String {
    let s = ms.max(0) / 1000;
    let (d, h, m, s) = (s / 86_400, s / 3600 % 24, s / 60 % 60, s % 60);
    match (d, h) {
        (0, 0) => format!("{m:02}:{s:02}"),
        (0, _) => format!("{h:02}:{m:02}:{s:02}"),
        _ => format!("{d}-{h:02}:{m:02}:{s:02}"),
    }
}

/// Every process this user may read, the ones below `root` with their command line. A process
/// that may not be read is left out, never listed with zeros.
pub(crate) fn rows(root: u32) -> std::io::Result<Vec<ProcessRow>> {
    let list = proc_list::list()?;
    let now = now_ms();
    let mut last = readings().lock().unwrap_or_else(PoisonError::into_inner);
    let live: std::collections::HashSet<(u32, i64)> = list
        .iter()
        .filter_map(|p| Some((p.pid, p.usage?.started_ms)))
        .collect();
    last.retain(|k, _| live.contains(k));
    let mut rows: Vec<ProcessRow> = list
        .into_iter()
        .filter_map(|p| {
            let u = p.usage?;
            Some(ProcessRow {
                pid: p.pid,
                ppid: p.ppid,
                cpu: cpu_percent(&mut last, p.pid, &u, now),
                rss_kb: u.memory_bytes / 1024,
                elapsed: elapsed(now - u.started_ms),
                command: p.exe,
            })
        })
        .collect();
    drop(last);
    let ours: Vec<u32> = descendants(&rows, root).iter().map(|r| r.pid).collect();
    for r in rows.iter_mut().filter(|r| ours.contains(&r.pid)) {
        if let Some(line) = proc_list::command_line(r.pid) {
            r.command = line;
        }
    }
    Ok(rows)
}

/// Memory in bytes and processor use in cores of process `pid`; `None` when it cannot be read.
pub(crate) fn usage_of(pid: u32) -> Option<(u64, f64)> {
    let u = proc_list::usage(pid)?;
    let mut last = readings().lock().unwrap_or_else(PoisonError::into_inner);
    let percent = cpu_percent(&mut last, pid, &u, now_ms());
    Some((u.memory_bytes, (percent / 10.0).round() / 10.0))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_processor_share_is_the_one_since_the_last_reading() {
        let mut last = Readings::new();
        let u = |cpu_ms| Usage {
            started_ms: 1_000,
            cpu_ms,
            memory_bytes: 1,
            read_bytes: 0,
            write_bytes: 0,
        };
        // 1 s of processor over 10 s of life, then 2 s over the next second (two cores).
        assert_eq!(cpu_percent(&mut last, 7, &u(1_000), 11_000), 10.0);
        assert_eq!(cpu_percent(&mut last, 7, &u(1_100), 11_100), 10.0);
        assert_eq!(cpu_percent(&mut last, 7, &u(3_000), 12_000), 200.0);
    }

    #[test]
    fn elapsed_reads_as_ps_writes_it() {
        assert_eq!(elapsed(65_000), "01:05");
        assert_eq!(elapsed(3_600_000 + 5_000), "01:00:05");
        assert_eq!(elapsed(2 * 86_400_000 + 3_600_000), "2-01:00:00");
    }

    #[test]
    fn a_child_is_a_row_with_its_command_and_its_memory() {
        let mut child = std::process::Command::new("ping.exe")
            .args(["-n", "60", "127.0.0.1"])
            .stdout(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let rows = rows(std::process::id()).unwrap();
        let _ = child.kill();
        let _ = child.wait();
        let row = descendants(&rows, std::process::id())
            .into_iter()
            .find(|r| r.pid == child.id())
            .expect("listed");
        assert!(row.rss_kb > 0);
        assert!(row.command.ends_with("-n 60 127.0.0.1"), "{}", row.command);
        assert!(rows.iter().any(|r| r.pid == std::process::id()));
    }
}
