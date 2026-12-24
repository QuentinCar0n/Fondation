//! Virtual machines for the bots, on a Mac with Apple silicon (`FondationAPI+BotsVM.swift`).

use crate::logic::machine_words::{machine_word, words};
use serde_json::{Value, json};

use super::calls::{error_code, is_short_id};
use super::engine::NativeRefusal;
use super::model::BotWorkspace;
use super::team::is_team_bot_id;
use super::wire::{Obj, list, object};
use crate::logic::plan::{CallPlan, is_ok};
use crate::logic::swift;
use crate::request::RequestMethod;

const GIB: u64 = 1 << 30;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotVmState {
    Created,
    Downloading,
    Installing,
    Stopped,
    Starting,
    Running,
    Stopping,
    Failed,
    /// Of a newer machine: the row shows, without an action.
    Unknown,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BotVm {
    pub id: String,
    pub name: String,
    pub state: BotVmState,
    pub phase: Option<String>,
    /// 0 to 1.
    pub progress: Option<f64>,
    pub cpu_count: i64,
    pub memory_bytes: u64,
    pub disk_bytes: u64,
    pub ipsw_build: Option<String>,
    pub installed: bool,
    pub guest_connected: bool,
    pub guest_ready: bool,
    pub guest_outdated: bool,
    pub accessibility: Option<bool>,
    pub screen_recording: Option<bool>,
    pub input_monitoring: Option<bool>,
    pub error: Option<String>,
    pub bound_bot_id: Option<String>,
    /// "Installing macOS 63%". Computed by the core.
    pub status_text: String,
    pub allows_actions: bool,
    /// Installed, and the helper inside still needs its guided setup.
    pub needs_setup: bool,
}

fn vm(o: Obj) -> Option<BotVm> {
    let bytes = |key: &str| o.get(key)?.as_u64();
    let state = match o.str("state")?.as_str() {
        "created" => BotVmState::Created,
        "downloading" => BotVmState::Downloading,
        "installing" => BotVmState::Installing,
        "stopped" => BotVmState::Stopped,
        "starting" => BotVmState::Starting,
        "running" => BotVmState::Running,
        "stopping" => BotVmState::Stopping,
        "failed" => BotVmState::Failed,
        _ => BotVmState::Unknown,
    };
    let progress = o.number("progress");
    let error = o.str("error");
    let connected = o.bool("guestConnected")?;
    let (installed, guest_ready) = (o.bool("installed")?, o.bool("guestReady")?);
    let percent = progress.map_or(String::new(), |p| {
        format!(" {}%", (p.clamp(0.0, 1.0) * 100.0).round() as i64)
    });
    let status_text = match state {
        BotVmState::Created => "Created".into(),
        BotVmState::Downloading => format!("Downloading macOS{percent}"),
        BotVmState::Installing => format!("Installing macOS{percent}"),
        BotVmState::Stopped => "Stopped".into(),
        BotVmState::Starting => "Starting".into(),
        BotVmState::Running if connected => "Running".into(),
        BotVmState::Running => "Running, guest not connected".into(),
        BotVmState::Stopping => "Stopping".into(),
        BotVmState::Failed => match error.as_deref() {
            None | Some("") => "Failed".into(),
            Some(e) => format!("Failed: {e}"),
        },
        BotVmState::Unknown => "Unknown state".into(),
    };
    Some(BotVm {
        id: o.str("id")?,
        name: o.str("name")?,
        phase: o.str("phase"),
        progress,
        cpu_count: o.int("cpuCount")?,
        memory_bytes: bytes("memoryBytes")?,
        disk_bytes: bytes("diskBytes")?,
        ipsw_build: o.str("ipswBuild"),
        installed,
        guest_connected: connected,
        guest_ready,
        guest_outdated: o.bool("guestOutdated")?,
        accessibility: o.bool("accessibility"),
        screen_recording: o.bool("screenRecording"),
        input_monitoring: o.bool("inputMonitoring"),
        error,
        bound_bot_id: o.str("boundBotId"),
        status_text,
        allows_actions: state != BotVmState::Unknown,
        needs_setup: installed && !guest_ready,
        state,
    })
}

/// `GET /api/bots/vms`; what cannot be read is left out.
#[uniffi::export]
pub fn bot_vms(json: String) -> Vec<BotVm> {
    list(&json, vm).unwrap_or_default()
}

/// One virtual machine, as the other calls answer it.
#[uniffi::export]
pub fn bot_vm(json: String) -> Option<BotVm> {
    object(&json, vm)
}

/// What the Mac can run.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotVmHost {
    pub supported: bool,
    /// Why not.
    pub reason: Option<String>,
    pub max_cpu: i64,
    pub default_cpu: i64,
    pub default_memory_bytes: u64,
    pub default_disk_bytes: u64,
    /// From 4, by 2.
    pub memory_choices_gb: Vec<u32>,
    pub disk_choices_gb: Vec<u32>,
    pub default_name: String,
}

/// `GET /api/bots/vms/host`.
#[uniffi::export]
pub fn bot_vm_host(json: String) -> Option<BotVmHost> {
    object(&json, |o| {
        let bytes = |key: &str| o.get(key)?.as_u64();
        let max_gb = (bytes("maxMemoryBytes")? / GIB) as u32;
        let min_disk = bytes("minDiskBytes")?.div_ceil(GIB) as u32;
        let mut disks: Vec<u32> = [64, 80, 128, 256]
            .into_iter()
            .filter(|gb| *gb >= min_disk)
            .collect();
        if min_disk > 0 && disks.first() != Some(&min_disk) {
            disks.insert(0, min_disk);
        }
        Some(BotVmHost {
            supported: o.bool("supported")?,
            reason: o.str("reason"),
            max_cpu: o.int("maxCpu")?,
            default_cpu: o.int("defaultCpu")?,
            default_memory_bytes: bytes("defaultMemoryBytes")?,
            default_disk_bytes: bytes("defaultDiskBytes")?,
            memory_choices_gb: (4..=max_gb).step_by(2).collect(),
            disk_choices_gb: disks,
            default_name: "Bot VM".into(),
        })
    })
}

/// The macOS to install.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotVmImage {
    Latest,
    /// An `.ipsw` file on the Mac.
    File {
        path: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotVmCall {
    Host,
    ReadAll,
    Read {
        id: String,
    },
    Create {
        name: String,
        cpu_count: i64,
        memory_bytes: u64,
        disk_bytes: u64,
    },
    /// Only what changes.
    Update {
        id: String,
        name: Option<String>,
        cpu_count: Option<i64>,
        memory_bytes: Option<u64>,
    },
    Install {
        id: String,
        image: BotVmImage,
    },
    Start {
        id: String,
    },
    Stop {
        id: String,
    },
    Remove {
        id: String,
    },
    /// Opens its window on the Mac.
    Show {
        id: String,
    },
    /// Where a bot works: the Mac itself, or a virtual machine. Answers the bot.
    SetWorkspace {
        bot_id: String,
        vm_id: Option<String>,
    },
}

/// None for an id that is not valid: "This id is not valid.", and nothing is sent. 70 s: the
/// daemon waits up to 60 s for the helper. When the machine changed meanwhile, say "The Mac
/// changed during the request. Try again."
#[uniffi::export]
pub fn bot_vm_plan(call: BotVmCall) -> Option<CallPlan> {
    use BotVmCall::*;
    let one =
        |id: String, what: &str| is_short_id(&id).then(|| format!("/api/bots/vms/{id}{what}"));
    let act = |path: Option<String>| path.map(|p| CallPlan::new(RequestMethod::Post, p));
    let plan = match call {
        Host => CallPlan::get("/api/bots/vms/host"),
        ReadAll => CallPlan::get("/api/bots/vms"),
        Read { id } => CallPlan::get(one(id, "")?),
        Create {
            name,
            cpu_count,
            memory_bytes,
            disk_bytes,
        } => CallPlan::post(
            "/api/bots/vms",
            json!({ "name": name, "cpuCount": cpu_count, "memoryBytes": memory_bytes,
                "diskBytes": disk_bytes }),
        ),
        Update {
            id,
            name,
            cpu_count,
            memory_bytes,
        } => {
            let mut body = json!({});
            for (key, value) in [
                ("name", name.map(Value::from)),
                ("cpuCount", cpu_count.map(Value::from)),
                ("memoryBytes", memory_bytes.map(Value::from)),
            ] {
                if let Some(v) = value {
                    body[key] = v;
                }
            }
            CallPlan::new(RequestMethod::Patch, one(id, "")?).body(body)
        }
        Install { id, image } => act(one(id, "/install"))?.body(match image {
            BotVmImage::Latest => json!({ "kind": "latest" }),
            BotVmImage::File { path } => json!({ "kind": "file", "path": path }),
        }),
        Start { id } => act(one(id, "/start"))?,
        Stop { id } => act(one(id, "/stop"))?,
        Remove { id } => CallPlan::new(RequestMethod::Delete, one(id, "")?),
        Show { id } => act(one(id, "/show"))?,
        SetWorkspace { bot_id, vm_id } => {
            let safe = is_team_bot_id(bot_id.clone()) && vm_id.as_deref().is_none_or(is_short_id);
            let workspace = match vm_id {
                Some(id) => json!({ "kind": "vm", "vmId": id }),
                None => json!({ "kind": "session" }),
            };
            safe.then(|| CallPlan::new(RequestMethod::Patch, format!("/api/bots/{bot_id}")))?
                .body(json!({ "workspace": workspace }))
        }
    };
    Some(plan.seconds(70))
}

/// The virtual machine a bot works in; none for the Mac itself, or a workspace this version does
/// not know.
#[uniffi::export]
pub fn bot_workspace_vm(workspace: BotWorkspace) -> Option<String> {
    workspace.vm_id.filter(|_| workspace.kind == "vm")
}

/// Why a call was refused; none for 2xx. A body that is not the JSON of these routes never shows.
#[uniffi::export]
pub fn bot_vm_error_text(status: u16, body: String) -> Option<String> {
    if is_ok(status) {
        return None;
    }
    let o = swift::json_object(&body).unwrap_or_default();
    let said = swift::str_of(&o, "error").filter(|e| !e.is_empty());
    let Some(code) = error_code(&body).filter(|_| status != 0) else {
        return Some(match status {
            0 => words("Could not reach the Mac."),
            404 | 405 => words(
                "This Mac runs an older Fondation without virtual machines. Update Fondation.",
            ),
            _ => format!(
                "The {mac} refused the request ({status}).",
                mac = machine_word(None)
            ),
        });
    };
    let mac = machine_word(None);
    let refused = format!("The {mac} refused the request.");
    let text = match code.as_str() {
        "local_token_required" => &NativeRefusal::LocalTokenRequired.message(),
        "operate_required" => "This connection cannot change bots.",
        "not_found" => "This bot no longer exists.",
        "invalid_bot_id" => "This bot id is not valid.",
        "helper_unavailable" => "The Fondation Computer Helper is not responding.",
        "vm_not_found" => "This virtual machine no longer exists.",
        "vm_in_use" => "This virtual machine is a bot's workspace.",
        "vm_not_ready" => "The virtual machine is not installed.",
        "vm_not_running" => "The virtual machine is not running.",
        "vm_busy" => "The virtual machine is busy. Try again when it is done.",
        "vm_limit" => &format!("Two virtual machines already run on this {mac}. Stop one first."),
        "unsupported_host" => "Virtual machines need a Mac with Apple silicon.",
        "guest_outdated" => {
            "The guest helper in the virtual machine is outdated. Run the setup in the VM again."
        }
        "guest_unavailable" => {
            said.unwrap_or("The guest helper in the virtual machine does not answer.")
        }
        "too_large" => "The request is too large.",
        "internal" => &format!("The {mac} failed to do it. See the daemon log."),
        _ => said.unwrap_or(&refused),
    };
    Some(text.into())
}
