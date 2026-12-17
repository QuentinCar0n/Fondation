//! Claude Code hook lifecycle (`--include-hook-events`).
//!
//! The CLI runs the user's hooks inside the turn: SessionStart hooks before the first request,
//! Stop hooks after the final text and before the `result` event. A slow hook used to look like
//! a dead turn (pilot 2026-12-16: a 105 s SessionStart hook tripped the 60 s first-event
//! watchdog) or like a turn that never ends (an 11 s Stop hook kept "Working" after the reply).
//!
//! With `--include-hook-events` the CLI writes `system` `hook_started` and `hook_response` lines.
//! [`HookTracker`] turns them into a provider status under [`HOOK_STATUS_KEY`]: "Running Stop
//! hook" while one runs, an empty text once none does. The daemon's watchdog reads the same key
//! to wait while a hook runs, and clients can show it instead of a bare "Working".

use std::collections::BTreeMap;

use serde_json::Value;

/// Status key of the running hook ([`crate::ProviderEvent::ExtensionStatus`]).
pub const HOOK_STATUS_KEY: &str = "claude_hook";

/// What one stream-json line changed in the running hooks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HookChange {
    /// A hook started. `event` is its hook event ("Stop", "SessionStart").
    Started { event: String, status: String },
    /// A hook ended. `status` is the text to show now (empty: no hook runs).
    Ended { status: String },
}

/// Hooks the CLI runs right now, by hook id.
#[derive(Debug, Default)]
pub struct HookTracker {
    running: BTreeMap<String, String>,
}

impl HookTracker {
    /// Follows one stream-json line. `None` when the line is not a hook lifecycle event.
    pub fn observe(&mut self, val: &Value) -> Option<HookChange> {
        if val.get("type").and_then(Value::as_str) != Some("system") {
            return None;
        }
        let subtype = val.get("subtype").and_then(Value::as_str)?;
        let id = val
            .get("hook_id")
            .and_then(Value::as_str)
            .unwrap_or("hook")
            .to_string();
        match subtype {
            "hook_started" => {
                let event = val
                    .get("hook_event")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                self.running.insert(id, event.clone());
                Some(HookChange::Started {
                    event,
                    status: self.status(),
                })
            }
            "hook_response" => {
                self.running.remove(&id);
                Some(HookChange::Ended {
                    status: self.status(),
                })
            }
            _ => None,
        }
    }

    /// A hook runs now.
    pub fn any_running(&self) -> bool {
        !self.running.is_empty()
    }

    /// "Running Stop hook", or empty when no hook runs.
    pub fn status(&self) -> String {
        let mut events: Vec<&str> = self
            .running
            .values()
            .map(|e| if e.is_empty() { "a" } else { e.as_str() })
            .collect();
        events.sort_unstable();
        events.dedup();
        match events.as_slice() {
            [] => String::new(),
            [one] => format!("Running {one} hook"),
            _ => format!("Running {} hooks", events.join(", ")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn started_and_response_give_and_clear_the_status() {
        let mut t = HookTracker::default();
        let started =
            json!({"type":"system","subtype":"hook_started","hook_id":"h1","hook_event":"Stop"});
        assert_eq!(
            t.observe(&started),
            Some(HookChange::Started {
                event: "Stop".into(),
                status: "Running Stop hook".into()
            })
        );
        assert!(t.any_running());
        let done =
            json!({"type":"system","subtype":"hook_response","hook_id":"h1","hook_event":"Stop"});
        assert_eq!(
            t.observe(&done),
            Some(HookChange::Ended {
                status: String::new()
            })
        );
        assert!(!t.any_running());
    }

    #[test]
    fn other_lines_are_not_hook_events() {
        let mut t = HookTracker::default();
        assert_eq!(t.observe(&json!({"type":"system","subtype":"init"})), None);
        assert_eq!(t.observe(&json!({"type":"assistant"})), None);
    }

    #[test]
    fn parallel_hooks_keep_the_status_until_the_last_ends() {
        let mut t = HookTracker::default();
        for id in ["a", "b"] {
            t.observe(&json!({"type":"system","subtype":"hook_started","hook_id":id,"hook_event":"SessionStart"}));
        }
        assert_eq!(t.status(), "Running SessionStart hook");
        t.observe(&json!({"type":"system","subtype":"hook_response","hook_id":"a"}));
        assert_eq!(t.status(), "Running SessionStart hook");
        t.observe(&json!({"type":"system","subtype":"hook_response","hook_id":"b"}));
        assert_eq!(t.status(), "");
    }
}
