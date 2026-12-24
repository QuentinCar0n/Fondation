//! A row of Settings > Extensions, in plain words (`ExtensionRowModel.swift`).

use super::catalog::ExtensionInfo;
use crate::logic::machine_words;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ExtensionRow {
    /// For a screen reader: "enabled", "disabled".
    pub state_value: String,
    /// "Record the screen", "Local network"; in a fixed order.
    pub permissions: Vec<String>,
    /// All of them, or "No special permissions".
    pub permissions_line: String,
    /// The organization holds the switch, and `policy_reason` says it under it.
    pub locked: bool,
    pub policy_reason: Option<String>,
    /// "Stopped after repeated crashes".
    pub state_line: Option<String>,
    /// From another device than the machine. Turning off never grants anything: it stays allowed.
    pub remote_can_turn_on: bool,
    pub remote_can_turn_off: bool,
    /// In the place of the switch on another device.
    pub remote_locked_text: Option<String>,
}

#[uniffi::export]
pub fn extension_row(info: ExtensionInfo) -> ExtensionRow {
    let p = &info.permissions;
    let has = |n: &str| p.network.iter().any(|x| x == n);
    let mut words: Vec<String> = Vec::new();
    if p.screen_capture {
        words.push("Record the screen".into());
    }
    if p.input_injection {
        words.push("Control the mouse and keyboard".into());
    }
    match (has("lan"), has("relay")) {
        (true, true) => words.push("Local network and Connect relay".into()),
        (true, false) => words.push("Local network".into()),
        (false, true) => words.push("Connect relay".into()),
        _ => {}
    }
    let others = p.network.iter().filter(|n| *n != "lan" && *n != "relay");
    let others: Vec<&str> = others.map(String::as_str).collect();
    if !others.is_empty() {
        words.push(format!("Network: {}", others.join(", ")));
    }
    let sensitive = p.touches_screen_or_input();
    let policy_reason = match info.policy.as_str() {
        "forced_on" => Some("Kept on by your organization."),
        "forced_off" => Some("Turned off by your organization."),
        _ => None,
    };
    let locked = policy_reason.is_some();
    let remote_locked_text = policy_reason.or(match (info.can_toggle, sensitive) {
        (true, _) => None,
        (false, false) => Some("Change this on the Mac."),
        (false, true) if !info.enabled => Some("Turn this on from the Mac."),
        _ => None,
    });
    ExtensionRow {
        state_value: if info.enabled { "enabled" } else { "disabled" }.into(),
        permissions_line: if words.is_empty() {
            "No special permissions".into()
        } else {
            words.join(", ")
        },
        permissions: words,
        locked,
        policy_reason: policy_reason.map(Into::into),
        state_line: (info.state == "tripped").then(|| "Stopped after repeated crashes".into()),
        remote_can_turn_on: !locked && info.can_toggle,
        remote_can_turn_off: !locked && (info.can_toggle || info.enabled && sensitive),
        remote_locked_text: remote_locked_text.map(machine_words::words),
    }
}
