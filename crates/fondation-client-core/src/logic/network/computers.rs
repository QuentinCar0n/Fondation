//! ENV: what the page of the computers says: why a machine does not answer, what kind it is, the
//! machines linked to it, how short of memory it is, its own update
//! (`MobileScreensConnection.swift`, `MobileHostPressure.swift`, `MobileSettingsEnvUpdate.swift`).

use std::collections::HashMap;

use serde::Deserialize;

use crate::logic::error::LogicError;
use crate::logic::plan::read;
use crate::logic::swift;

/// One line of a diagnosis: `This device`, then the machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiagnosisHop {
    /// With its mark: `✕  Fondation on Studio · Failed`.
    pub text: String,
    pub failed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MachineDiagnosis {
    pub headline: String,
    pub hops: Vec<DiagnosisHop>,
    pub steps: Vec<String>,
    /// One fact a line, `HTTP status: 502`.
    pub facts: String,
    /// All of it, for "Copy diagnostics".
    pub copy: String,
}

/// A `GET /api/health` that failed.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MachineProbe {
    /// Name of the machine.
    pub host: String,
    /// The device has no network at all.
    pub offline: bool,
    /// None: no answer.
    pub status: Option<u16>,
    pub detail: Option<String>,
    pub attempts: u32,
    pub trace_id: String,
    /// `Direct` or `Fondation Connect`.
    pub route: String,
    pub app_version: String,
    pub host_version: Option<String>,
}

#[uniffi::export]
pub fn machine_diagnosis(probe: MachineProbe) -> MachineDiagnosis {
    let host = &probe.host;
    let check = format!("On {host}, check Settings > Sharing & access or run `fondationd status`.");
    let (headline, steps, cause) = match probe.status {
        _ if probe.offline => (
            "This device is offline".to_string(),
            vec!["Connect this device to the internet. Fondation reconnects on its own.".into()],
            "offline",
        ),
        Some(401 | 403) => (
            format!("This device does not have permission to access {host}"),
            vec![
                format!(
                    "This device's sign-in to {host} expired or was revoked. Pair it again with a new pairing link from {host}."
                ),
                "Retry. If it keeps failing, copy the diagnostics.".into(),
            ],
            "invalid_response",
        ),
        Some(_) => (
            format!("Fondation on {host} sent an unexpected answer"),
            vec![format!("Open or restart Fondation on {host}."), check],
            "invalid_response",
        ),
        None => (
            format!("Fondation on {host} did not answer"),
            vec![format!("Make sure {host} is awake and online."), check],
            "timeout",
        ),
    };
    let machine = format!("Fondation on {host}");
    let hop = |text: String, failed| DiagnosisHop { text, failed };
    let (hops, plain) = if probe.offline {
        (
            vec![
                hop("✕  This device · Failed".into(), true),
                hop(format!("–  {machine} · Not checked"), false),
            ],
            [
                "This device: FAILED".into(),
                format!("{machine}: not checked"),
            ],
        )
    } else {
        (
            vec![
                hop("✓  This device".into(), false),
                hop(format!("✕  {machine} · Failed"), true),
            ],
            ["This device: ok".into(), format!("{machine}: FAILED")],
        )
    };
    let facts = [
        ("Cause", Some(cause.to_string())),
        ("HTTP status", probe.status.map(|s| s.to_string())),
        (
            "Attempts",
            (probe.attempts > 0).then(|| probe.attempts.to_string()),
        ),
        ("Route", Some(probe.route.clone())),
        ("App version", Some(probe.app_version.clone())),
        ("Host version", probe.host_version.clone()),
        ("Error", probe.detail.clone()),
        ("Trace ID", Some(probe.trace_id.clone())),
    ]
    .into_iter()
    .filter_map(|(k, v)| v.map(|v| format!("{k}: {v}")))
    .collect::<Vec<_>>()
    .join("\n");
    let mut copy = vec![host.clone(), headline.clone()];
    copy.extend(plain);
    copy.extend(
        steps
            .iter()
            .enumerate()
            .map(|(i, s): (usize, &String)| format!("{}. {s}", i + 1)),
    );
    copy.push(facts.clone());
    MachineDiagnosis {
        headline,
        hops,
        steps,
        facts,
        copy: copy.join("\n"),
    }
}

/// The kind of a machine, from what it says of itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ComputerKind {
    Server,
    Cloud,
    Linux,
    Desktop,
    Laptop,
    MiniPc,
    Workstation,
}

#[uniffi::export]
pub fn computer_kind(hostname: String, os: String, always_on: bool) -> ComputerKind {
    let (host, os) = (hostname.to_lowercase(), os.to_lowercase());
    let has = |words: &[&str]| words.iter().any(|w| host.contains(w));
    if has(&["cloud", "vps", "ec2", "droplet"]) {
        ComputerKind::Cloud
    } else if os.contains("linux") {
        if always_on {
            ComputerKind::Server
        } else {
            ComputerKind::Linux
        }
    } else if has(&["mini"]) {
        ComputerKind::MiniPc
    } else if has(&["studio"]) {
        ComputerKind::Workstation
    } else if has(&["macbook", "laptop"]) {
        ComputerKind::Laptop
    } else {
        ComputerKind::Desktop
    }
}

#[uniffi::export]
pub fn computer_kind_label(kind: ComputerKind) -> String {
    match kind {
        ComputerKind::Server => "Server",
        ComputerKind::Cloud => "Cloud VM",
        ComputerKind::Linux => "Linux/WSL",
        ComputerKind::Desktop => "Desktop",
        ComputerKind::Laptop => "Laptop",
        ComputerKind::MiniPc => "Mini PC",
        ComputerKind::Workstation => "Workstation",
    }
    .into()
}

/// A machine the connected one is linked to.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkedMachine {
    pub environment_id: String,
    pub name: String,
    /// `http(s)://...`: where its health is asked, and what "Add computer" is filled with.
    pub address: String,
    /// The link has to be made again.
    pub expired: bool,
}

/// `GET /api/peers`, 8 s.
#[uniffi::export]
pub fn linked_machines(json: String) -> Result<Vec<LinkedMachine>, LogicError> {
    #[derive(Deserialize)]
    struct Peer {
        environment_id: String,
        name: String,
        endpoint: String,
        status: String,
    }
    let address = |e: String| {
        for (ws, http) in [("wss://", "https://"), ("ws://", "http://")] {
            if let Some(rest) = e.strip_prefix(ws) {
                return format!("{http}{rest}");
            }
        }
        e
    };
    Ok(read::<Vec<Peer>>(&json)?
        .into_iter()
        .map(|p| LinkedMachine {
            environment_id: p.environment_id,
            name: p.name,
            address: address(p.endpoint),
            expired: p.status == "expired",
        })
        .collect())
}

/// Memory, disk or processors running short on a machine: `GET /api/host-pressure`, every 20 s
/// while the list of the chats is on screen.
#[derive(Debug, Clone, PartialEq, uniffi::Record, Deserialize)]
pub struct HostPressureSample {
    /// `memory`, `disk`, `cpu`, `io`.
    pub kinds: Vec<String>,
    pub disk_free_bytes: Option<u64>,
    #[serde(default)]
    pub heaviest_agents: Vec<HeavyAgent>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record, Deserialize)]
pub struct HeavyAgent {
    pub thread_id: Option<String>,
    pub agent: String,
    pub memory_bytes: u64,
}

#[uniffi::export]
pub fn host_pressure(json: String) -> Result<HostPressureSample, LogicError> {
    read(&json)
}

/// The warning of a chat row.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadPressure {
    pub title: String,
    pub detail: String,
}

/// `None`: the machine is fine, or the agent of this thread is not among the heaviest.
#[uniffi::export]
pub fn thread_pressure(sample: HostPressureSample, thread_id: String) -> Option<ThreadPressure> {
    let has = |k: &str| sample.kinds.iter().any(|x| x == k);
    if !(has("memory") || has("cpu") || has("io")) {
        return None;
    }
    let agent = sample
        .heaviest_agents
        .iter()
        .find(|a| a.thread_id.as_deref() == Some(&thread_id))?;
    let memory = has("memory") || has("disk");
    let (title, state) = if memory {
        ("Low on memory", "low on memory")
    } else {
        ("Machine overloaded", "overloaded")
    };
    Some(ThreadPressure {
        title: title.into(),
        detail: format!(
            "Using {} while this machine is {state}. Stopping it helps the rest.",
            decimal_size(agent.memory_bytes)
        ),
    })
}

/// `1.5 GB`, in powers of 1000 as the system of the phone writes it.
fn decimal_size(bytes: u64) -> String {
    let b = bytes as f64;
    let (value, unit, digits) = match bytes {
        0..1_000_000 => (b / 1e3, "KB", 0),
        1_000_000..1_000_000_000 => (b / 1e6, "MB", 1),
        1_000_000_000..1_000_000_000_000 => (b / 1e9, "GB", 2),
        _ => (b / 1e12, "TB", 2),
    };
    let text = format!("{value:.digits$}");
    let text = if digits > 0 {
        text.trim_end_matches('0').trim_end_matches('.')
    } else {
        &text
    };
    format!("{text} {unit}")
}

/// A newer version for a machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MachineRelease {
    pub from_version: String,
    /// None: up to date.
    pub target_version: Option<String>,
    /// The version of the machine is below the oldest one this app works with.
    pub required: bool,
}

/// `GET /api/server/update`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MachineUpdate {
    pub version: String,
    /// The machine knows where to look for a newer version.
    pub can_check: bool,
    pub can_update_itself: bool,
    /// The desktop app owns the service: it closes and opens again.
    pub by_the_app: bool,
    /// `downloading`, `installing`, `resuming`: an update runs.
    pub stage: Option<String>,
    /// Why the last update failed.
    pub failure: Option<String>,
    pub release: Option<MachineRelease>,
    /// By provider: what its update says, nothing when idle.
    pub provider_states: HashMap<String, String>,
    pub busy_providers: Vec<String>,
    pub updatable_providers: Vec<String>,
}

const ACTION_FAILED: &str = "The action could not be completed. Try again.";

#[uniffi::export]
pub fn machine_update(json: String) -> Result<MachineUpdate, LogicError> {
    #[derive(Deserialize)]
    struct State {
        status: String,
        stage: Option<String>,
        message: Option<String>,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Status {
        server_version: String,
        channel_configured: bool,
        server_self_update: Option<String>,
        state: State,
        release: Option<MachineRelease>,
        providers: HashMap<String, State>,
        updatable_providers: Option<Vec<String>>,
    }
    let s: Status = read(&json)?;
    let running = |p: &State| matches!(p.status.as_str(), "queued" | "running");
    let mut busy: Vec<String> = s
        .providers
        .iter()
        .filter(|(_, p)| running(p))
        .map(|(id, _)| id.clone())
        .collect();
    busy.sort();
    Ok(MachineUpdate {
        can_check: s.channel_configured,
        can_update_itself: s.server_self_update.is_some(),
        by_the_app: s.server_self_update.as_deref() == Some("app"),
        stage: (s.state.status == "running")
            .then(|| s.state.stage.clone().unwrap_or("downloading".into())),
        failure: (s.state.status == "failed").then(|| {
            let text = s.state.message.clone().filter(|m| !m.is_empty());
            text.unwrap_or(ACTION_FAILED.into())
        }),
        release: s.release.filter(|r| r.from_version == s.server_version),
        provider_states: s
            .providers
            .iter()
            .filter(|(_, p)| p.status != "idle")
            .map(|(id, p)| {
                let known = match p.status.as_str() {
                    "queued" => "Update queued",
                    "running" => "Update running",
                    "succeeded" => "Update succeeded",
                    "failed" => "Update failed",
                    "unchanged" => "Update unchanged",
                    other => other,
                };
                (id.clone(), p.message.clone().unwrap_or(known.into()))
            })
            .collect(),
        busy_providers: busy,
        updatable_providers: s.updatable_providers.unwrap_or_default(),
        version: s.server_version,
    })
}

/// The answer of `POST /api/server/update/check`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum UpdateCheck {
    Checked { release: MachineRelease },
    Refused { text: String },
}

/// `status` 0: no answer. `timed_out`: it took too long.
#[uniffi::export]
pub fn machine_update_check(status: u16, body: String, timed_out: bool) -> UpdateCheck {
    let text = match status {
        200 => match read::<MachineRelease>(&body) {
            Ok(release) => return UpdateCheck::Checked { release },
            Err(_) => "Could not check for updates.".into(),
        },
        0 if timed_out => "Checking for updates timed out. Try again.".into(),
        403 => "This connection does not have permission to manage the environment.".into(),
        _ => daemon_error(&body).unwrap_or("Could not check for updates.".into()),
    };
    UpdateCheck::Refused { text }
}

/// Why `POST /api/server/update` or an update of a provider was refused. None: accepted (202).
#[uniffi::export]
pub fn machine_update_refusal(status: u16, body: String) -> Option<String> {
    (status != 202).then(|| daemon_error(&body).unwrap_or(ACTION_FAILED.into()))
}

fn daemon_error(body: &str) -> Option<String> {
    let o = swift::json_object(body)?;
    let text = o.get("error")?.as_str()?;
    (!text.is_empty()).then(|| text.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn probe(status: Option<u16>, offline: bool) -> MachineDiagnosis {
        machine_diagnosis(MachineProbe {
            host: "Studio".into(),
            offline,
            status,
            detail: status.map(|s| format!("HTTP {s}")),
            attempts: 3,
            trace_id: "ab12cd34".into(),
            route: "Direct".into(),
            app_version: "1.0".into(),
            host_version: None,
        })
    }

    #[test]
    fn a_diagnosis_names_the_side_that_failed_and_what_to_try() {
        let d = probe(None, false);
        assert_eq!(d.headline, "Fondation on Studio did not answer");
        assert_eq!(d.hops[1].text, "✕  Fondation on Studio · Failed");
        assert!(!d.hops[0].failed && d.hops[1].failed);
        assert_eq!(d.steps[0], "Make sure Studio is awake and online.");
        assert_eq!(
            d.facts,
            "Cause: timeout\nAttempts: 3\nRoute: Direct\nApp version: 1.0\nTrace ID: ab12cd34"
        );
        assert!(d.copy.starts_with(
            "Studio\nFondation on Studio did not answer\nThis device: ok\nFondation on Studio: FAILED\n1. Make"
        ));
        let refused = probe(Some(403), false);
        assert!(refused.headline.contains("permission to access Studio"));
        assert!(refused.facts.contains("HTTP status: 403\n"));
        assert!(probe(Some(500), false).headline.contains("unexpected"));
        let off = probe(None, true);
        assert_eq!(off.headline, "This device is offline");
        assert_eq!(off.hops[1].text, "–  Fondation on Studio · Not checked");
        assert_eq!(off.steps.len(), 1);
    }

    #[test]
    fn a_machine_says_its_kind() {
        let kind =
            |h: &str, os: &str, on| computer_kind_label(computer_kind(h.into(), os.into(), on));
        assert_eq!(kind("my-vps", "linux", true), "Cloud VM");
        assert_eq!(kind("box", "Linux", true), "Server");
        assert_eq!(kind("box", "Linux", false), "Linux/WSL");
        assert_eq!(kind("Mac-mini", "macos", false), "Mini PC");
        assert_eq!(kind("Studio", "macos", false), "Workstation");
        assert_eq!(kind("MacBook-Pro", "macos", false), "Laptop");
        assert_eq!(kind("tower", "windows", false), "Desktop");
    }

    #[test]
    fn linked_machines_get_an_http_address() {
        let list = linked_machines(
            r#"[{"environment_id":"e","name":"Mini","endpoint":"wss://mini:1","status":"expired","linked_at_ms":1}]"#.into(),
        )
        .unwrap();
        assert_eq!(list[0].address, "https://mini:1");
        assert!(list[0].expired);
        assert!(linked_machines("{}".into()).is_err());
    }

    #[test]
    fn a_heavy_agent_warns_while_the_machine_is_short() {
        let sample = |kinds: &str| {
            host_pressure(format!(
                r#"{{"kinds":{kinds},"disk_free_bytes":null,"ranked_by":"memory","heaviest_agents":[{{"thread_id":"t","agent":"claude","memory_bytes":1500000000}}]}}"#
            ))
            .unwrap()
        };
        let p = thread_pressure(sample(r#"["memory"]"#), "t".into()).unwrap();
        assert_eq!(p.title, "Low on memory");
        assert_eq!(
            p.detail,
            "Using 1.5 GB while this machine is low on memory. Stopping it helps the rest."
        );
        let cpu = thread_pressure(sample(r#"["cpu"]"#), "t".into()).unwrap();
        assert_eq!(cpu.title, "Machine overloaded");
        assert!(thread_pressure(sample(r#"["disk"]"#), "t".into()).is_none());
        assert!(thread_pressure(sample(r#"["memory"]"#), "other".into()).is_none());
        assert_eq!(decimal_size(812_000), "812 KB");
        assert_eq!(decimal_size(20_000_000), "20 MB");
    }

    #[test]
    fn the_update_of_a_machine() {
        let json = |state: &str| {
            format!(
                r#"{{"serverVersion":"1.0.0","channelConfigured":true,"serverSelfUpdate":"app","state":{state},
                "release":{{"fromVersion":"0.9.0","targetVersion":"1.0.0","required":false}},
                "providers":{{"a":{{"status":"idle"}},"b":{{"status":"queued"}},"c":{{"status":"failed","message":"No npm"}}}}}}"#
            )
        };
        let u = machine_update(json(r#"{"status":"running","stage":"installing"}"#)).unwrap();
        assert_eq!(u.stage.as_deref(), Some("installing"));
        assert!(u.by_the_app && u.can_update_itself && u.failure.is_none());
        assert_eq!(u.release, None, "checked for an older version");
        assert_eq!(u.busy_providers, ["b"]);
        assert_eq!(u.provider_states["c"], "No npm");
        assert!(!u.provider_states.contains_key("a"));
        let failed = machine_update(json(r#"{"status":"failed","message":""}"#)).unwrap();
        assert_eq!(failed.failure.as_deref(), Some(ACTION_FAILED));

        let text = |s, b: &str, t| match machine_update_check(s, b.into(), t) {
            UpdateCheck::Refused { text } => text,
            UpdateCheck::Checked { release } => release.target_version.unwrap_or("none".into()),
        };
        let release = r#"{"fromVersion":"1","targetVersion":"2","required":true}"#;
        assert_eq!(text(200, release, false), "2");
        assert_eq!(text(502, r#"{"error":"No channel"}"#, false), "No channel");
        assert_eq!(text(500, "oops", false), "Could not check for updates.");
        assert!(text(0, "", true).contains("timed out"));
        assert!(text(403, "", false).contains("permission"));
        assert_eq!(machine_update_refusal(202, String::new()), None);
        assert_eq!(
            machine_update_refusal(500, String::new()).as_deref(),
            Some(ACTION_FAILED)
        );
    }
}
