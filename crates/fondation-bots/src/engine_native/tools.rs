//! Tool catalog of the native engine and the routing of model tool calls.
//!
//! OpenAI and xAI get the twelve `fondation-computer` tools as functions. Anthropic gets its
//! `computer_toolset_20260801` (members like `left_click`, translated here to the P1 tools)
//! plus the accessibility and app tools that have no member. Every vendor also gets the three
//! local tools `shell`, `read_file` and `write_file`, then the team tools `bot_list` and
//! `bot_send` (P4: not computer actions, no policy, card or journal row).

use std::time::Duration;

use serde_json::{Map, Value, json};

use super::wire::ToolCall;
use crate::computer::mcp::COMPUTER_USE_SUPPORTED;
use crate::computer::{ToolSpec, computer_tool_specs};
use crate::model::NativeVendor;
use crate::team::{is_team_tool, team_tool_specs};

/// Tools sent with every request of a turn.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolCatalog {
    /// Tools declared one by one (functions for OpenAI and xAI, custom tools for Anthropic).
    pub custom: Vec<ToolSpec>,
    /// Anthropic only: declare the `computer_toolset_20260801` entry too.
    pub anthropic_toolset: bool,
}

/// Type of Anthropic's computer toolset entry (GA, no beta header).
pub const ANTHROPIC_TOOLSET_TYPE: &str = "computer_toolset_20260801";
/// `toolset_name` of every member call and of every result sent back.
pub const TOOLSET_NAME: &str = "computer";
/// Members the native engine maps onto `fondation-computer` (the tests check the mapping).
#[cfg(test)]
const TOOLSET_ENABLED: [&str; 9] = [
    "screenshot",
    "left_click",
    "right_click",
    "double_click",
    "left_click_drag",
    "scroll",
    "type",
    "key",
    "wait",
];
/// Members disabled in `configs` (no `fondation-computer` equivalent).
pub const TOOLSET_DISABLED: [&str; 8] = [
    "zoom",
    "middle_click",
    "triple_click",
    "mouse_move",
    "left_mouse_down",
    "left_mouse_up",
    "cursor_position",
    "hold_key",
];
/// Result text of every later call of a batch (computer or local) once a computer call of the
/// batch failed (Anthropic's batch rule, run in order). A failed local call does not stop it.
pub const NOT_EXECUTED_TEXT: &str = "Not executed: an earlier computer action in this turn failed.";

/// Answer to a computer, Mail or calendar call where computer use does not exist (Windows),
/// starting with the error the MCP server returns there.
pub const UNSUPPORTED_TEXT: &str =
    "unsupported_on_platform: Computer use is not available on this platform.";
/// `fondation-computer` tools Anthropic gets as custom tools (no toolset member does them).
const ANTHROPIC_CUSTOM_COMPUTER: [&str; 6] = [
    "ax_tree",
    "app_list",
    "ax_press",
    "ax_set_value",
    "app_open",
    "window_focus",
];
/// Shell timeout when the model gives none (plan decision 4).
pub const SHELL_DEFAULT_TIMEOUT_SECS: u64 = 120;
/// Longest shell timeout the model may ask for.
pub const SHELL_MAX_TIMEOUT_SECS: u64 = 600;
/// Longest `wait` member.
pub const MAX_WAIT: Duration = Duration::from_secs(300);
/// Largest `scroll_amount` (lines): the helper's own limit.
pub const MAX_SCROLL_AMOUNT: u64 = 200;
/// Most repeats of one `key` member.
pub const MAX_KEY_REPEAT: u64 = 100;
/// Key of the input an OpenAI-compatible client gives a call whose `arguments` string is not
/// JSON (the raw text is its value); [`route`] refuses such a call before any tool runs.
pub const INVALID_JSON_KEY: &str = "__invalid_json";

/// The shell a command runs in, for the tool's description and its `command`.
#[cfg(not(windows))]
fn shell_run() -> [String; 2] {
    shell_run_with(fondation_platform::shell::posix_shell().program)
}
#[cfg(windows)]
fn shell_run() -> [String; 2] {
    [
        "Run a command in Windows PowerShell 5.1. Write PowerShell 5.1: `;` between commands (`&&` and `||` do not exist there), `$env:NAME` for an environment variable, `$null` instead of `/dev/null`.".into(),
        "Script run in Windows PowerShell 5.1.".into(),
    ]
}

/// The two texts for the shell `program`; sh has less than the others, which a model must know.
#[cfg(any(unix, test))]
fn shell_run_with(program: &str) -> [String; 2] {
    let syntax = if program.ends_with("/sh") {
        " Write POSIX sh: no `[[ ]]`, no arrays, no `{1..9}`, no `pipefail`."
    } else {
        ""
    };
    [
        format!("Run a command with {program} -c.{syntax}"),
        format!("Command line run with {program} -c."),
    ]
}
/// Windows: how the exit code comes back.
#[cfg(not(windows))]
const SHELL_EXIT: &str = "";
#[cfg(windows)]
const SHELL_EXIT: &str = fondation_platform::shell::WINDOWS_EXIT_RULE;

const SHELL_DESC: &str = "It starts in the bot's work/ folder, or in `cwd` (a relative `cwd` starts at the bot's folder). Returns the exit code and the last 32 KiB of output. Stopped after `timeout_secs` (120 by default, 600 at most). Subject to the bot's mode: in Supervised the user approves each command.";
const READ_FILE_DESC: &str = "Read a UTF-8 text file, 256 KiB at most. A relative path starts at the bot's folder, which holds MEMORY.md and work/.";
const WRITE_FILE_DESC: &str = "Write a UTF-8 text file, replacing its content (created if missing). A relative path starts at the bot's folder; keep MEMORY.md up to date with it.";

/// The three local tools of the native engine, in this order: `shell`, `read_file`,
/// `write_file` (the names `native_policy::NativeToolCall` judges).
pub fn local_tool_specs() -> Vec<ToolSpec> {
    let string = |d: &str| json!({ "type": "string", "description": d });
    static SHELL: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
        let [run, _] = shell_run();
        let mut text = format!("{run} {SHELL_DESC}");
        if !SHELL_EXIT.is_empty() {
            text = format!("{text} {SHELL_EXIT}");
        }
        text
    });
    let [_, command_line] = shell_run();
    vec![
        ToolSpec {
            name: "shell",
            description: &SHELL,
            input_schema: json!({
                "type": "object",
                "properties": {
                    "command": string(&command_line),
                    "cwd": string("Folder to run in."),
                    "timeout_secs": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": SHELL_MAX_TIMEOUT_SECS,
                        "description": "Seconds before the command is stopped."
                    }
                },
                "required": ["command"],
                "additionalProperties": false
            }),
            is_action: true,
        },
        ToolSpec {
            name: "read_file",
            description: READ_FILE_DESC,
            input_schema: json!({
                "type": "object",
                "properties": { "path": string("File to read.") },
                "required": ["path"],
                "additionalProperties": false
            }),
            is_action: false,
        },
        ToolSpec {
            name: "write_file",
            description: WRITE_FILE_DESC,
            input_schema: json!({
                "type": "object",
                "properties": {
                    "path": string("File to write."),
                    "content": string("Whole new content.")
                },
                "required": ["path", "content"],
                "additionalProperties": false
            }),
            is_action: true,
        },
    ]
}

/// Tools of a vendor: OpenAI and xAI get the twelve computer tools plus the local ones;
/// Anthropic gets the toolset, the six computer tools no member covers and the local ones.
/// Every vendor then gets the five proactive tools (open loops, memory suggestions).
/// Windows, as the MCP server there: no computer tool, no toolset, no Mail and calendar tools.
pub fn catalog_for(vendor: NativeVendor) -> ToolCatalog {
    let mut catalog = full_catalog_for(vendor);
    if !COMPUTER_USE_SUPPORTED {
        let computer = computer_tool_specs();
        catalog.custom.retain(|s| {
            !computer.iter().any(|c| c.name == s.name) && !crate::local_data::is_local_tool(s.name)
        });
        catalog.anthropic_toolset = false;
    }
    catalog
}

fn full_catalog_for(vendor: NativeVendor) -> ToolCatalog {
    let computer = computer_tool_specs();
    let (custom, anthropic_toolset) = match vendor {
        NativeVendor::Anthropic => (
            computer
                .into_iter()
                .filter(|s| ANTHROPIC_CUSTOM_COMPUTER.contains(&s.name))
                .collect::<Vec<_>>(),
            true,
        ),
        NativeVendor::Openai | NativeVendor::Xai => (computer, false),
    };
    let mut custom = custom;
    custom.extend(local_tool_specs());
    custom.extend(team_tool_specs());
    custom.extend(crate::proactive::tools::tool_specs());
    custom.extend(crate::local_data::tool_specs());
    ToolCatalog {
        custom,
        anthropic_toolset,
    }
}

/// Anthropic custom tool entry.
pub fn to_anthropic_tool(spec: &ToolSpec) -> Value {
    json!({
        "name": spec.name,
        "description": spec.description,
        "input_schema": spec.input_schema,
    })
}

/// OpenAI-compatible function entry (OpenAI and xAI).
pub fn to_openai_tool(spec: &ToolSpec) -> Value {
    json!({
        "type": "function",
        "function": {
            "name": spec.name,
            "description": spec.description,
            "parameters": spec.input_schema,
        }
    })
}

/// Anthropic's toolset entry: no `name`, no screen size, the disabled members in `configs`.
pub fn anthropic_toolset_entry() -> Value {
    let configs: Map<String, Value> = TOOLSET_DISABLED
        .iter()
        .map(|m| ((*m).to_string(), json!({ "enabled": false })))
        .collect();
    json!({ "type": ANTHROPIC_TOOLSET_TYPE, "configs": configs })
}

/// What a tool call does once validated. `Debug` shows the variant, tool, argument keys and
/// sizes only (never typed text, commands, paths or file content).
#[derive(Clone, PartialEq)]
pub enum Routed {
    /// A `fondation-computer` tool with arguments in its P1 schema, run `repeat` times.
    Computer {
        tool: String,
        args: Value,
        repeat: u32,
    },
    /// The `wait` member, already capped at [`MAX_WAIT`].
    Wait(Duration),
    Shell {
        command: String,
        cwd: Option<String>,
        timeout: Duration,
    },
    ReadFile {
        path: String,
    },
    WriteFile {
        path: String,
        content: String,
    },
    /// `bot_list` or `bot_send` (P4), run by the team, not the computer chain.
    Team {
        tool: String,
        args: Value,
    },
    /// A proactive tool (`loop_add`...), its arguments as the model sent them.
    Proactive {
        tool: String,
        args: Value,
    },
    /// A Mail, calendar or reminders tool (`mail_list`...), its arguments as sent.
    LocalData {
        tool: String,
        args: Value,
    },
    /// Refused before running; the text goes back to the model as an error result.
    Invalid(String),
}

impl std::fmt::Debug for Routed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        use super::wire::{chars, keys};
        match self {
            Routed::Computer { tool, args, repeat } => f
                .debug_struct("Computer")
                .field("tool", tool)
                .field("arg_keys", &keys(args))
                .field("repeat", repeat)
                .finish(),
            Routed::Wait(d) => f.debug_tuple("Wait").field(d).finish(),
            Routed::Shell {
                command,
                cwd,
                timeout,
            } => f
                .debug_struct("Shell")
                .field("command", &chars(command))
                .field("cwd", &cwd.as_deref().map(chars))
                .field("timeout", timeout)
                .finish(),
            Routed::ReadFile { path } => f
                .debug_struct("ReadFile")
                .field("path", &chars(path))
                .finish(),
            Routed::WriteFile { path, content } => f
                .debug_struct("WriteFile")
                .field("path", &chars(path))
                .field("content", &chars(content))
                .finish(),
            Routed::Team { tool, args } => f
                .debug_struct("Team")
                .field("tool", tool)
                .field("arg_keys", &keys(args))
                .finish(),
            Routed::Proactive { tool, args } => f
                .debug_struct("Proactive")
                .field("tool", tool)
                .field("arg_keys", &keys(args))
                .finish(),
            Routed::LocalData { tool, args } => f
                .debug_struct("LocalData")
                .field("tool", tool)
                .field("arg_keys", &keys(args))
                .finish(),
            Routed::Invalid(m) => f.debug_tuple("Invalid").field(&chars(m)).finish(),
        }
    }
}

/// Validates a tool call and turns it into what the engine runs.
pub fn route(call: &ToolCall) -> Routed {
    if call.input.get(INVALID_JSON_KEY).is_some() {
        return Routed::Invalid(format!(
            "{}: the arguments are not valid JSON; send a JSON object",
            call.name
        ));
    }
    let result = match call.toolset.as_deref() {
        Some(TOOLSET_NAME) => route_member(&call.name, &call.input),
        Some(other) => Err(format!("unknown toolset {other}")),
        None => route_custom(&call.name, &call.input),
    };
    result.unwrap_or_else(Routed::Invalid)
}

fn computer(tool: &str, args: Value) -> Routed {
    Routed::Computer {
        tool: tool.to_string(),
        args,
        repeat: 1,
    }
}

fn object<'a>(name: &str, input: &'a Value) -> Result<&'a Map<String, Value>, String> {
    input
        .as_object()
        .ok_or_else(|| format!("{name}: the input must be a JSON object"))
}

/// `[x, y]` of non-negative finite numbers, kept as the model wrote them.
fn point(name: &str, input: &Map<String, Value>, key: &str) -> Result<(Value, Value), String> {
    let bad = || format!("{name}: `{key}` must be [x, y] with non-negative numbers");
    let arr = input.get(key).and_then(Value::as_array).ok_or_else(bad)?;
    if arr.len() != 2 {
        return Err(bad());
    }
    for v in arr {
        match v.as_f64() {
            Some(f) if f.is_finite() && f >= 0.0 => {}
            _ => return Err(bad()),
        }
    }
    Ok((arr[0].clone(), arr[1].clone()))
}

/// Modifier keys held during a click or scroll have no `fondation-computer` equivalent.
fn no_modifiers(name: &str, input: &Map<String, Value>) -> Result<(), String> {
    match input.get("text").and_then(Value::as_str) {
        Some(t) if !t.trim().is_empty() => Err(format!(
            "{name}: holding modifier keys is not supported; use key for shortcuts or ax_press"
        )),
        _ => Ok(()),
    }
}

fn route_member(name: &str, input: &Value) -> Result<Routed, String> {
    if TOOLSET_DISABLED.contains(&name) {
        return Err(format!("{name} is disabled for this bot"));
    }
    let o = object(name, input)?;
    match name {
        "screenshot" => Ok(computer("screenshot", json!({}))),
        "left_click" | "right_click" | "double_click" => {
            no_modifiers(name, o)?;
            let (x, y) = point(name, o, "coordinate")?;
            let button = if name == "right_click" {
                "right"
            } else {
                "left"
            };
            let count = if name == "double_click" { 2 } else { 1 };
            Ok(computer(
                "click",
                json!({ "x": x, "y": y, "button": button, "count": count }),
            ))
        }
        "left_click_drag" => {
            let (fx, fy) = point(name, o, "start_coordinate")?;
            let (tx, ty) = point(name, o, "coordinate")?;
            Ok(computer(
                "drag",
                json!({ "fromX": fx, "fromY": fy, "toX": tx, "toY": ty }),
            ))
        }
        "scroll" => {
            no_modifiers(name, o)?;
            let (x, y) = point(name, o, "coordinate")?;
            let amount = o
                .get("scroll_amount")
                .and_then(Value::as_u64)
                .filter(|a| *a <= MAX_SCROLL_AMOUNT)
                .ok_or("scroll: `scroll_amount` must be an integer from 0 to 200")?
                as i64;
            let (dx, dy) = match o.get("scroll_direction").and_then(Value::as_str) {
                Some("down") => (0, amount),
                Some("up") => (0, -amount),
                Some("right") => (amount, 0),
                Some("left") => (-amount, 0),
                _ => {
                    return Err("scroll: `scroll_direction` must be up, down, left or right".into());
                }
            };
            Ok(computer(
                "scroll",
                json!({ "x": x, "y": y, "dx": dx, "dy": dy }),
            ))
        }
        "type" => {
            let text = o
                .get("text")
                .and_then(Value::as_str)
                .ok_or("type: `text` must be a string")?;
            Ok(computer("type", json!({ "text": text })))
        }
        "key" => {
            let raw = o
                .get("text")
                .and_then(Value::as_str)
                .ok_or("key: `text` must be a string")?;
            let keys = xdotool_to_mac_keys(raw);
            if keys.is_empty() {
                return Err("key: `text` names no key".into());
            }
            let repeat = match o.get("repeat") {
                None | Some(Value::Null) => 1,
                Some(v) => v
                    .as_u64()
                    .filter(|r| (1..=MAX_KEY_REPEAT).contains(r))
                    .ok_or("key: `repeat` must be an integer from 1 to 100")?,
            };
            // The loop runs `key` `repeat` times through the gate: every repeat is judged and
            // counted as one action; stop and cancel are checked between repeats, and the first
            // error ends the batch (`agent_loop`).
            Ok(Routed::Computer {
                tool: "key".into(),
                args: json!({ "keys": keys }),
                repeat: repeat as u32,
            })
        }
        "wait" => {
            let secs = o
                .get("duration")
                .and_then(Value::as_f64)
                .filter(|d| d.is_finite() && *d >= 0.0)
                .ok_or("wait: `duration` must be a non-negative number of seconds")?;
            Ok(Routed::Wait(Duration::from_secs_f64(
                secs.min(MAX_WAIT.as_secs_f64()),
            )))
        }
        other => Err(format!("unknown computer action {other}")),
    }
}

/// Only these keys, and the required ones present.
fn exact_keys(name: &str, o: &Map<String, Value>, allowed: &[&str]) -> Result<(), String> {
    match o.keys().find(|k| !allowed.contains(&k.as_str())) {
        Some(k) => Err(format!("{name}: unknown argument `{k}`")),
        None => Ok(()),
    }
}

fn string_arg(name: &str, o: &Map<String, Value>, key: &str) -> Result<String, String> {
    o.get(key)
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| format!("{name}: `{key}` must be a string"))
}

fn route_custom(name: &str, input: &Value) -> Result<Routed, String> {
    match name {
        "shell" => {
            let o = object(name, input)?;
            exact_keys(name, o, &["command", "cwd", "timeout_secs"])?;
            let command = string_arg(name, o, "command")?;
            if command.trim().is_empty() {
                return Err("shell: `command` is empty".into());
            }
            let cwd = match o.get("cwd") {
                None | Some(Value::Null) => None,
                Some(_) => Some(string_arg(name, o, "cwd")?),
            };
            let secs = match o.get("timeout_secs") {
                None | Some(Value::Null) => SHELL_DEFAULT_TIMEOUT_SECS,
                Some(v) => v
                    .as_u64()
                    .filter(|s| (1..=SHELL_MAX_TIMEOUT_SECS).contains(s))
                    .ok_or("shell: `timeout_secs` must be an integer from 1 to 600")?,
            };
            Ok(Routed::Shell {
                command,
                cwd,
                timeout: Duration::from_secs(secs),
            })
        }
        "read_file" => {
            let o = object(name, input)?;
            exact_keys(name, o, &["path"])?;
            Ok(Routed::ReadFile {
                path: string_arg(name, o, "path")?,
            })
        }
        "write_file" => {
            let o = object(name, input)?;
            exact_keys(name, o, &["path", "content"])?;
            Ok(Routed::WriteFile {
                path: string_arg(name, o, "path")?,
                content: string_arg(name, o, "content")?,
            })
        }
        n if crate::proactive::tools::is_proactive_tool(n) => {
            object(name, input)?;
            Ok(Routed::Proactive {
                tool: n.to_string(),
                args: input.clone(),
            })
        }
        n if crate::local_data::is_local_tool(n) => {
            object(name, input)?;
            Ok(Routed::LocalData {
                tool: n.to_string(),
                args: input.clone(),
            })
        }
        n if computer_tool_specs().iter().any(|s| s.name == n) => {
            object(name, input)?;
            Ok(computer(n, input.clone()))
        }
        n if is_team_tool(n) => {
            object(name, input)?;
            Ok(Routed::Team {
                tool: n.to_string(),
                args: input.clone(),
            })
        }
        other => Err(format!("unknown tool {other}")),
    }
}

/// xdotool key names (Anthropic's `key` member) to the `fondation-computer` form. Steps of a
/// sequence are separated by spaces (`super+a super+c` gives `cmd+a cmd+c`); in each step keys
/// are lower case, joined with `+`, `super`/`command`/`meta` as `cmd`, `control` as `ctrl`,
/// `alt` as `option`, `Return`/`KP_Enter` as `return`, `BackSpace` as `delete`, `Delete` as
/// `forwarddelete`, `Escape` as `escape`, `Page_Up`/`Page_Down` as `pageup`/`pagedown`. An
/// upper-case letter alone (xdotool keysym `S`) adds `shift`.
pub fn xdotool_to_mac_keys(s: &str) -> String {
    s.split_whitespace()
        .map(translate_step)
        .filter(|step| !step.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

fn translate_step(step: &str) -> String {
    let mut keys: Vec<String> = Vec::new();
    let mut shifted = false;
    for k in step.split('+').map(str::trim).filter(|k| !k.is_empty()) {
        if k.len() == 1 && k.chars().all(|c| c.is_ascii_uppercase()) {
            shifted = true;
        }
        let lower = k.to_ascii_lowercase();
        keys.push(
            match lower.as_str() {
                "super" | "command" | "meta" | "cmd" => "cmd",
                "control" | "ctrl" => "ctrl",
                "alt" | "option" => "option",
                "return" | "kp_enter" | "enter" => "return",
                "backspace" => "delete",
                "delete" => "forwarddelete",
                "escape" | "esc" => "escape",
                "page_up" | "prior" => "pageup",
                "page_down" | "next" => "pagedown",
                other => other,
            }
            .to_string(),
        );
    }
    if shifted && !keys.iter().any(|k| k == "shift") {
        let at = keys.len().saturating_sub(1);
        keys.insert(at, "shift".into());
    }
    keys.join("+")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine_native::wire::ToolOutput;

    /// The model is told the shell its commands really run in.
    #[test]
    fn the_shell_tool_names_the_shell_of_this_system() {
        for vendor in [
            NativeVendor::Anthropic,
            NativeVendor::Openai,
            NativeVendor::Xai,
        ] {
            let catalog = catalog_for(vendor);
            let shell = catalog.custom.iter().find(|s| s.name == "shell").unwrap();
            let text = format!("{} {}", shell.description, shell.input_schema);
            #[cfg(unix)]
            {
                let program = fondation_platform::shell::posix_shell().program;
                assert_eq!(text.matches(program).count(), 2, "{program}: {text}");
            }
            #[cfg(windows)]
            assert!(!text.contains("/bin/"), "{text}");
            for word in ["PowerShell 5.1", "$env:NAME", "`;`", "$LASTEXITCODE"] {
                assert_eq!(text.contains(word), cfg!(windows), "{word}: {text}");
            }
            assert!(text.contains("Returns the exit code"));
        }
    }

    /// zsh keeps its text; bash and sh are named, sh with what it does not have.
    #[test]
    fn the_shell_text_names_the_given_shell() {
        let text = |program: &str| shell_run_with(program).join(" ");
        assert_eq!(
            text("/bin/zsh"),
            "Run a command with /bin/zsh -c. Command line run with /bin/zsh -c."
        );
        assert!(!text("/bin/bash").contains("zsh") && !text("/bin/bash").contains("POSIX"));
        assert!(text("/bin/sh").contains("/bin/sh -c. Write POSIX sh"));
    }

    /// Result of a member call skipped because an earlier one of the batch failed.
    fn not_executed(call: &ToolCall) -> ToolOutput {
        ToolOutput {
            call_id: call.id.clone(),
            toolset: call.toolset.clone(),
            text: NOT_EXECUTED_TEXT.to_string(),
            image_jpeg_b64: None,
            is_error: true,
        }
    }

    fn member(n: &str, i: Value) -> Routed {
        route(&ToolCall {
            id: "t".into(),
            name: n.into(),
            input: i,
            toolset: Some("computer".into()),
        })
    }

    fn custom(n: &str, i: Value) -> Routed {
        route(&ToolCall {
            id: "t".into(),
            name: n.into(),
            input: i,
            toolset: None,
        })
    }

    fn args_of(r: Routed) -> (String, Value, u32) {
        match r {
            Routed::Computer { tool, args, repeat } => (tool, args, repeat),
            other => panic!("not a computer call: {other:?}"),
        }
    }

    #[test]
    fn anthropic_catalog_has_no_member_name_clash() {
        let c = full_catalog_for(NativeVendor::Anthropic);
        assert!(c.anthropic_toolset);
        for s in &c.custom {
            assert!(!TOOLSET_ENABLED.contains(&s.name), "{}", s.name);
            assert!(!TOOLSET_DISABLED.contains(&s.name), "{}", s.name);
        }
        let names: Vec<_> = c.custom.iter().map(|s| s.name).collect();
        assert_eq!(
            names,
            [
                "ax_tree",
                "app_list",
                "ax_press",
                "ax_set_value",
                "app_open",
                "window_focus",
                "shell",
                "read_file",
                "write_file",
                "bot_list",
                "bot_send",
                "loop_add",
                "loop_list",
                "loop_done",
                "loop_snooze",
                "memory_suggest",
                "mail_list",
                "mail_read",
                "calendar_events",
                "reminders_list"
            ]
        );
    }

    #[test]
    fn team_tools_route_to_the_team() {
        let call = ToolCall {
            id: "c1".into(),
            name: "bot_send".into(),
            toolset: None,
            input: json!({"botId": "bot_b", "message": "hi"}),
        };
        assert_eq!(
            route(&call),
            Routed::Team {
                tool: "bot_send".into(),
                args: json!({"botId": "bot_b", "message": "hi"}),
            }
        );
    }

    #[test]
    fn openai_catalog_has_all_twelve_plus_local() {
        for v in [NativeVendor::Openai, NativeVendor::Xai] {
            let c = full_catalog_for(v);
            assert!(!c.anthropic_toolset);
            assert_eq!(
                c.custom.len(),
                17 + crate::proactive::tools::TOOL_NAMES.len()
                    + crate::local_data::TOOL_NAMES.len()
            );
            let names: Vec<_> = c.custom.iter().map(|s| s.name).collect();
            for s in computer_tool_specs() {
                assert!(names.contains(&s.name), "{}", s.name);
            }
            for n in ["shell", "read_file", "write_file"] {
                assert!(names.contains(&n), "{n}");
            }
        }
    }

    /// Windows: the native engine offers what the MCP server there lists: no computer tool, no
    /// Anthropic toolset, no Mail and calendar; the local, team and proactive tools stay.
    #[cfg(windows)]
    #[test]
    fn windows_catalog_has_no_computer_tools() {
        for v in [
            NativeVendor::Anthropic,
            NativeVendor::Openai,
            NativeVendor::Xai,
        ] {
            let c = catalog_for(v);
            assert!(!c.anthropic_toolset);
            let names: Vec<_> = c.custom.iter().map(|s| s.name).collect();
            for s in computer_tool_specs() {
                assert!(!names.contains(&s.name), "{}", s.name);
            }
            for l in crate::local_data::TOOL_NAMES {
                assert!(!names.contains(&l), "{l}");
            }
            for n in ["shell", "read_file", "write_file", "bot_list", "bot_send"] {
                assert!(names.contains(&n), "{n}");
            }
            for p in crate::proactive::tools::TOOL_NAMES {
                assert!(names.contains(&p), "{p}");
            }
        }
    }

    #[test]
    fn local_tools_match_native_policy_names_and_schemas() {
        let specs = local_tool_specs();
        let names: Vec<_> = specs.iter().map(|s| s.name).collect();
        assert_eq!(names, ["shell", "read_file", "write_file"]);
        for s in &specs {
            assert_eq!(s.input_schema["type"], "object");
            assert_eq!(s.input_schema["additionalProperties"], false, "{}", s.name);
        }
        assert_eq!(specs[0].input_schema["required"], json!(["command"]));
        assert_eq!(
            specs[0].input_schema["properties"]["timeout_secs"]["maximum"],
            600
        );
        assert_eq!(
            specs[0].input_schema["properties"]["timeout_secs"]["minimum"],
            1
        );
        assert_eq!(specs[1].input_schema["required"], json!(["path"]));
        assert_eq!(
            specs[2].input_schema["required"],
            json!(["path", "content"])
        );
        assert!(specs[0].is_action && specs[2].is_action && !specs[1].is_action);
    }

    #[test]
    fn member_args_match_p1_schemas() {
        let specs = computer_tool_specs();
        let inputs = [
            ("screenshot", json!({})),
            ("left_click", json!({"coordinate": [10, 20]})),
            ("right_click", json!({"coordinate": [10, 20]})),
            ("double_click", json!({"coordinate": [10, 20]})),
            (
                "left_click_drag",
                json!({"start_coordinate": [1, 2], "coordinate": [3, 4]}),
            ),
            (
                "scroll",
                json!({"coordinate": [5, 6], "scroll_direction": "down", "scroll_amount": 3}),
            ),
            ("type", json!({"text": "hello"})),
            ("key", json!({"text": "super+s"})),
        ];
        for (name, input) in inputs.clone() {
            let (tool, args, _) = args_of(member(name, input));
            let spec = specs
                .iter()
                .find(|s| s.name == tool)
                .unwrap_or_else(|| panic!("{name} routed to unknown {tool}"));
            let props = spec.input_schema["properties"].as_object().unwrap();
            for k in args.as_object().unwrap().keys() {
                assert!(props.contains_key(k), "{name} -> {tool}: {k} not in schema");
            }
            for r in spec.input_schema["required"].as_array().unwrap() {
                assert!(
                    args.get(r.as_str().unwrap()).is_some(),
                    "{name}: {r} missing"
                );
            }
        }
        assert!(
            TOOLSET_ENABLED
                .iter()
                .all(|m| inputs.iter().any(|(n, _)| n == m) || *m == "wait")
        );
    }

    #[test]
    fn routes_members() {
        assert!(matches!(
            member("double_click", json!({"coordinate":[10,20]})),
            Routed::Computer { ref tool, .. } if tool == "click"
        ));
        assert!(matches!(
            member("key", json!({"text":"super+s","repeat":3})),
            Routed::Computer { repeat: 3, .. }
        ));
        assert!(matches!(
            member("wait", json!({"duration": 900})),
            Routed::Wait(d) if d == Duration::from_secs(300)
        ));
        assert!(matches!(
            member("wait", json!({"duration": 1.5})),
            Routed::Wait(d) if d == Duration::from_millis(1500)
        ));
        assert!(matches!(
            member("zoom", json!({"region":[0,0,1,1]})),
            Routed::Invalid(_)
        ));
        assert!(matches!(
            member("left_click", json!({})),
            Routed::Invalid(_)
        ));
        for m in TOOLSET_DISABLED {
            assert!(matches!(member(m, json!({})), Routed::Invalid(_)), "{m}");
        }
        assert!(matches!(member("teleport", json!({})), Routed::Invalid(_)));
        let other = route(&ToolCall {
            id: "t".into(),
            name: "left_click".into(),
            input: json!({"coordinate": [1, 2]}),
            toolset: Some("browser".into()),
        });
        assert!(matches!(other, Routed::Invalid(_)));
    }

    #[test]
    fn member_arguments_are_translated() {
        assert_eq!(
            args_of(member("left_click", json!({"coordinate": [10, 20]}))),
            (
                "click".into(),
                json!({"x": 10, "y": 20, "button": "left", "count": 1}),
                1
            )
        );
        assert_eq!(
            args_of(member("right_click", json!({"coordinate": [1.5, 2]}))).1,
            json!({"x": 1.5, "y": 2, "button": "right", "count": 1})
        );
        assert_eq!(
            args_of(member("double_click", json!({"coordinate": [3, 4]}))).1,
            json!({"x": 3, "y": 4, "button": "left", "count": 2})
        );
        assert_eq!(
            args_of(member(
                "left_click_drag",
                json!({"start_coordinate": [1, 2], "coordinate": [3, 4]})
            )),
            (
                "drag".into(),
                json!({"fromX": 1, "fromY": 2, "toX": 3, "toY": 4}),
                1
            )
        );
        for (dir, dx, dy) in [
            ("down", 0, 4),
            ("up", 0, -4),
            ("right", 4, 0),
            ("left", -4, 0),
        ] {
            assert_eq!(
                args_of(member(
                    "scroll",
                    json!({"coordinate": [5, 6], "scroll_direction": dir, "scroll_amount": 4})
                )),
                (
                    "scroll".into(),
                    json!({"x": 5, "y": 6, "dx": dx, "dy": dy}),
                    1
                ),
                "{dir}"
            );
        }
        assert!(matches!(
            member(
                "scroll",
                json!({"coordinate": [5, 6], "scroll_direction": "sideways", "scroll_amount": 1})
            ),
            Routed::Invalid(_)
        ));
        assert_eq!(
            args_of(member("type", json!({"text": "hi"}))),
            ("type".into(), json!({"text": "hi"}), 1)
        );
        assert_eq!(
            args_of(member("key", json!({"text": "ctrl+alt+BackSpace"}))),
            ("key".into(), json!({"keys": "ctrl+option+delete"}), 1)
        );
        assert_eq!(
            args_of(member("screenshot", json!({}))),
            ("screenshot".into(), json!({}), 1)
        );
        // Bad shapes.
        for (n, i) in [
            ("left_click", json!({"coordinate": [10]})),
            ("left_click", json!({"coordinate": [-1, 2]})),
            ("left_click", json!({"coordinate": ["a", 2]})),
            ("left_click", json!({"coordinate": [1, 2], "text": "shift"})),
            ("type", json!({})),
            ("key", json!({"text": ""})),
            ("key", json!({"text": "a", "repeat": 0})),
            ("key", json!({"text": "a", "repeat": 101})),
            ("wait", json!({})),
            ("wait", json!({"duration": -1})),
            ("left_click_drag", json!({"coordinate": [3, 4]})),
        ] {
            assert!(
                matches!(member(n, i.clone()), Routed::Invalid(_)),
                "{n} {i}"
            );
        }
    }

    #[test]
    fn key_translation() {
        assert_eq!(xdotool_to_mac_keys("super+s"), "cmd+s");
        assert_eq!(xdotool_to_mac_keys("Return"), "return");
        assert_eq!(
            xdotool_to_mac_keys("ctrl+alt+BackSpace"),
            "ctrl+option+delete"
        );
        assert_eq!(xdotool_to_mac_keys("command+shift+Z"), "cmd+shift+z");
        assert_eq!(
            xdotool_to_mac_keys("meta+control+KP_Enter"),
            "cmd+ctrl+return"
        );
        assert_eq!(xdotool_to_mac_keys("Delete"), "forwarddelete");
        assert_eq!(xdotool_to_mac_keys("Escape"), "escape");
        assert_eq!(xdotool_to_mac_keys("Page_Up"), "pageup");
        assert_eq!(xdotool_to_mac_keys("Page_Down"), "pagedown");
        assert_eq!(xdotool_to_mac_keys("Up"), "up");
        assert_eq!(xdotool_to_mac_keys("shift+Left"), "shift+left");
        assert_eq!(xdotool_to_mac_keys(" cmd+Tab "), "cmd+tab");
    }

    #[test]
    fn unreadable_arguments_are_refused_for_every_tool() {
        for name in ["screenshot", "click", "type", "shell", "read_file"] {
            let r = custom(name, json!({ INVALID_JSON_KEY: "{oops" }));
            match r {
                Routed::Invalid(m) => assert!(m.contains("not valid JSON"), "{name}: {m}"),
                other => panic!("{name}: {other:?}"),
            }
        }
    }

    #[test]
    fn routes_local_tools_and_rejects_bad_input() {
        assert!(matches!(custom("shell", json!({})), Routed::Invalid(_)));
        assert!(matches!(
            custom("shell", json!({"command": ""})),
            Routed::Invalid(_)
        ));
        assert!(matches!(
            custom("shell", json!({"command": "ls", "timeout_secs": 9999})),
            Routed::Invalid(_)
        ));
        assert!(matches!(
            custom("shell", json!({"command": "ls", "timeout_secs": 0})),
            Routed::Invalid(_)
        ));
        assert!(matches!(
            custom("shell", json!({"command": "ls", "sudo": true})),
            Routed::Invalid(_)
        ));
        assert_eq!(
            custom("shell", json!({"command": "ls -la"})),
            Routed::Shell {
                command: "ls -la".into(),
                cwd: None,
                timeout: Duration::from_secs(SHELL_DEFAULT_TIMEOUT_SECS)
            }
        );
        assert_eq!(
            custom(
                "shell",
                json!({"command": "ls", "cwd": "work", "timeout_secs": 600})
            ),
            Routed::Shell {
                command: "ls".into(),
                cwd: Some("work".into()),
                timeout: Duration::from_secs(600)
            }
        );
        assert_eq!(
            custom("read_file", json!({"path": "MEMORY.md"})),
            Routed::ReadFile {
                path: "MEMORY.md".into()
            }
        );
        assert!(matches!(custom("read_file", json!({})), Routed::Invalid(_)));
        assert_eq!(
            custom("loop_add", json!({"title": "Renew passport"})),
            Routed::Proactive {
                tool: "loop_add".into(),
                args: json!({"title": "Renew passport"})
            }
        );
        assert!(matches!(
            custom("loop_list", json!("all")),
            Routed::Invalid(_)
        ));
        assert_eq!(
            custom("write_file", json!({"path": "MEMORY.md", "content": ""})),
            Routed::WriteFile {
                path: "MEMORY.md".into(),
                content: String::new()
            }
        );
        assert!(matches!(
            custom("write_file", json!({"path": "MEMORY.md"})),
            Routed::Invalid(_)
        ));
        assert!(matches!(
            custom("write_file", json!("x")),
            Routed::Invalid(_)
        ));
        assert!(matches!(custom("rm_rf", json!({})), Routed::Invalid(_)));
    }

    #[test]
    fn custom_computer_tools_pass_through() {
        assert_eq!(
            args_of(custom("ax_press", json!({"elementId": "e1"}))),
            ("ax_press".into(), json!({"elementId": "e1"}), 1)
        );
        assert_eq!(
            args_of(custom("click", json!({"x": 1, "y": 2}))),
            ("click".into(), json!({"x": 1, "y": 2}), 1)
        );
        assert!(matches!(custom("ax_press", json!([1])), Routed::Invalid(_)));
    }

    #[test]
    fn anthropic_toolset_entry_follows_the_plan() {
        let t = anthropic_toolset_entry();
        assert_eq!(t["type"], ANTHROPIC_TOOLSET_TYPE);
        assert_eq!(ANTHROPIC_TOOLSET_TYPE, "computer_toolset_20260801");
        assert!(t.get("name").is_none());
        assert!(t.get("display_width_px").is_none());
        let configs = t["configs"].as_object().unwrap();
        assert_eq!(configs.len(), TOOLSET_DISABLED.len());
        for m in TOOLSET_DISABLED {
            assert_eq!(configs[m], json!({"enabled": false}), "{m}");
        }
        for m in TOOLSET_ENABLED {
            assert!(!configs.contains_key(m), "{m}");
        }
        assert_eq!(TOOLSET_NAME, "computer");
    }

    #[test]
    fn vendor_tool_shapes() {
        let spec = &local_tool_specs()[1];
        assert_eq!(
            to_anthropic_tool(spec),
            json!({"name": "read_file", "description": spec.description, "input_schema": spec.input_schema})
        );
        assert_eq!(
            to_openai_tool(spec),
            json!({"type": "function", "function": {"name": "read_file", "description": spec.description, "parameters": spec.input_schema}})
        );
    }

    #[test]
    fn key_sequences_translate_each_step() {
        assert_eq!(xdotool_to_mac_keys("super+a super+c"), "cmd+a cmd+c");
        assert_eq!(
            xdotool_to_mac_keys("  ctrl+a   BackSpace "),
            "ctrl+a delete"
        );
        assert_eq!(
            args_of(member("key", json!({"text": "super+a super+c"}))).1,
            json!({"keys": "cmd+a cmd+c"})
        );
        // An upper-case letter alone means shift (xdotool keysym).
        assert_eq!(xdotool_to_mac_keys("S"), "shift+s");
        assert_eq!(xdotool_to_mac_keys("ctrl+S"), "ctrl+shift+s");
        assert_eq!(xdotool_to_mac_keys("shift+S"), "shift+s");
        assert_eq!(xdotool_to_mac_keys("F5"), "f5");
    }

    #[test]
    fn scroll_amount_is_capped_at_the_helper_limit() {
        let s = |n: u64| {
            member(
                "scroll",
                json!({"coordinate": [1, 1], "scroll_direction": "down", "scroll_amount": n}),
            )
        };
        assert_eq!(args_of(s(200)).1["dy"], 200);
        match s(201) {
            Routed::Invalid(m) => assert!(m.contains("200"), "{m}"),
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn tool_names_fit_every_vendor() {
        for v in [
            NativeVendor::Anthropic,
            NativeVendor::Openai,
            NativeVendor::Xai,
        ] {
            for s in catalog_for(v).custom {
                assert!(
                    !s.name.is_empty()
                        && s.name.len() <= 64
                        && s.name
                            .chars()
                            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-'),
                    "{}",
                    s.name
                );
            }
        }
    }

    #[test]
    fn routed_debug_shows_no_content() {
        let cases = [
            Routed::Computer {
                tool: "type".into(),
                args: json!({"text": "hunter2-secret"}),
                repeat: 1,
            },
            Routed::Shell {
                command: "echo hunter2-secret".into(),
                cwd: Some("work".into()),
                timeout: Duration::from_secs(5),
            },
            Routed::ReadFile {
                path: "notes/hunter2-secret.txt".into(),
            },
            Routed::WriteFile {
                path: "MEMORY.md".into(),
                content: "hunter2-secret".into(),
            },
            Routed::Invalid("type: hunter2-secret".into()),
            Routed::Wait(Duration::from_secs(2)),
        ];
        for r in cases {
            let shown = format!("{r:?}");
            assert!(!shown.contains("hunter2"), "{shown}");
        }
        let shown = format!(
            "{:?}",
            Routed::Computer {
                tool: "type".into(),
                args: json!({"text": "hunter2-secret"}),
                repeat: 3
            }
        );
        assert!(
            shown.contains("type") && shown.contains("text") && shown.contains('3'),
            "{shown}"
        );
    }

    #[test]
    fn later_blocks_of_a_failed_batch_are_not_executed() {
        assert_eq!(
            NOT_EXECUTED_TEXT,
            "Not executed: an earlier computer action in this turn failed."
        );
        let call = ToolCall {
            id: "toolu_2".into(),
            name: "left_click".into(),
            input: json!({"coordinate": [1, 2]}),
            toolset: Some("computer".into()),
        };
        assert_eq!(
            not_executed(&call),
            ToolOutput {
                call_id: "toolu_2".into(),
                toolset: Some("computer".into()),
                text: NOT_EXECUTED_TEXT.into(),
                image_jpeg_b64: None,
                is_error: true,
            }
        );
    }
}
