//! "Machine load" of the card "Thread details" (`EnvMachineLoadBlock` of `PanelExtras.swift`): what
//! the app measured, as three meters.

/// What the app reads from the system.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct MachineLoad {
    /// Part of the time the processors worked since the last measure, 0 to 1; none the first time.
    pub cpu: Option<f64>,
    pub cpu_count: u32,
    pub memory_used: u64,
    pub memory_total: u64,
    pub disk_free: u64,
    pub disk_total: u64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MachineMeter {
    pub label: String,
    pub value: String,
    /// 0 to 1.
    pub fill: Option<f64>,
    pub note: Option<String>,
    /// Drawn in the color of a warning: agents wait for it.
    pub hot: bool,
}

/// `ByteCountFormatter` with the style of the memory: 1024 to a kilobyte, "9.3 GB".
fn memory_size(bytes: u64) -> String {
    const UNITS: [(u64, &str, usize); 4] =
        [(40, "TB", 2), (30, "GB", 2), (20, "MB", 1), (10, "KB", 0)];
    if bytes == 0 {
        return "Zero KB".into();
    }
    let (value, unit, digits) = UNITS
        .iter()
        .find(|(shift, ..)| bytes >> shift > 0)
        .map_or((bytes as f64, "bytes", 0), |(shift, unit, digits)| {
            (bytes as f64 / (1u64 << shift) as f64, *unit, *digits)
        });
    let text = format!("{value:.digits$}");
    let text = if text.contains('.') {
        text.trim_end_matches('0').trim_end_matches('.')
    } else {
        &text
    };
    format!("{text} {unit}")
}

fn part(of: u64, all: u64) -> Option<f64> {
    (all > 0).then(|| of as f64 / all as f64)
}

/// CPU, memory and disk, in this order.
#[uniffi::export]
pub fn machine_load_meters(load: MachineLoad) -> Vec<MachineMeter> {
    let busy = load.cpu.is_some_and(|c| c > 0.9);
    let memory = part(load.memory_used, load.memory_total);
    let full = memory.is_some_and(|m| m > 0.9);
    let free = load.memory_total.saturating_sub(load.memory_used);
    vec![
        MachineMeter {
            label: "CPU".into(),
            value: load.cpu.map_or("Unavailable".into(), |c| {
                format!("{}%", (c * 100.0).round() as i64)
            }),
            fill: load.cpu,
            note: Some(if busy {
                "Work waits for a free CPU or for the disk, so agents run slowly.".into()
            } else {
                format!("{} CPUs", load.cpu_count)
            }),
            hot: busy,
        },
        MachineMeter {
            label: "Memory".into(),
            value: format!(
                "{} of {} used, {} free",
                memory_size(load.memory_used),
                memory_size(load.memory_total),
                memory_size(free)
            ),
            fill: memory,
            note: full.then(|| "Agents keep waiting while the system frees up memory.".into()),
            hot: full,
        },
        MachineMeter {
            label: "Disk".into(),
            value: format!("{} available", memory_size(load.disk_free)),
            fill: part(load.disk_free, load.disk_total).map(|free| 1.0 - free),
            note: None,
            hot: false,
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    const GB: u64 = 1 << 30;

    #[test]
    fn a_quiet_machine() {
        let all = machine_load_meters(MachineLoad {
            cpu: Some(0.126),
            cpu_count: 8,
            memory_used: GB * 93 / 10,
            memory_total: 16 * GB,
            disk_free: 100 * GB,
            disk_total: 400 * GB,
        });
        let said: Vec<_> = all.iter().map(|m| m.value.as_str()).collect();
        assert_eq!(
            said,
            [
                "13%",
                "9.3 GB of 16 GB used, 6.7 GB free",
                "100 GB available"
            ]
        );
        assert_eq!(all[0].note.as_deref(), Some("8 CPUs"));
        assert_eq!((all[1].note.as_deref(), all[2].fill), (None, Some(0.75)));
        assert!(all.iter().all(|m| !m.hot));
    }

    #[test]
    fn a_machine_that_holds_the_agents_back() {
        let all = machine_load_meters(MachineLoad {
            cpu: Some(0.97),
            cpu_count: 4,
            memory_used: 95,
            memory_total: 100,
            disk_free: 0,
            disk_total: 0,
        });
        assert!(all[0].hot && all[1].hot && !all[2].hot);
        assert_eq!(all[2].fill, None);
        assert!(all[0].note.as_ref().unwrap().contains("free CPU"));
    }

    #[test]
    fn nothing_measured_yet() {
        let load = MachineLoad {
            cpu: None,
            cpu_count: 4,
            memory_used: 0,
            memory_total: 0,
            disk_free: 3 << 20,
            disk_total: 0,
        };
        let all = machine_load_meters(load);
        assert_eq!(
            (all[0].value.as_str(), all[2].value.as_str()),
            ("Unavailable", "3 MB available")
        );
    }
}
