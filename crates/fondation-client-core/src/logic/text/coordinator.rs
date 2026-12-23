//! Coordinator chats (`CoordinatorMode.swift`): the chat stays free and starts sub-agents for
//! real work. One level only.

use crate::logic::models::ProviderInfo;

pub const COORDINATOR_TITLE: &str = "Coordinator Mode";
/// Titles of the banner when the machine refuses `set_thread_mode` and `promote_subagent`.
pub const MODE_FAILURE: &str = "Couldn't change coordinator mode";
pub const PROMOTE_FAILURE: &str = "Couldn't open the agent as a chat";

/// Limits of Settings > Agents.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct CoordinatorLimits {
    /// Sub-agents of one chat that run at once, when the machine gives none.
    pub default_children: u32,
    /// Turns one provider account runs at once.
    pub default_turns_per_account: u32,
    pub min: u32,
    pub max: u32,
}

#[uniffi::export]
pub fn coordinator_limits() -> CoordinatorLimits {
    CoordinatorLimits {
        default_children: 4,
        default_turns_per_account: 6,
        min: 1,
        max: 12,
    }
}

/// What the rules read of a thread.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct CoordinatorThread {
    pub id: String,
    pub provider_instance_id: String,
    pub parent_thread_id: Option<String>,
    /// `delegate` for a sub-agent.
    pub link_origin: Option<String>,
    pub is_side_chat: bool,
    /// `mode` is `coordinator`.
    pub is_coordinator: bool,
}

#[uniffi::export]
pub fn coordinator_title() -> String {
    COORDINATOR_TITLE.into()
}

/// Toast after the switch.
#[uniffi::export]
pub fn coordinator_confirmation(on: bool) -> String {
    if on {
        "Coordinator mode on: real work goes to background agents".into()
    } else {
        "Coordinator mode off".into()
    }
}

/// Whether the menu of a thread has the switch: not for a sub-agent nor a side chat.
#[uniffi::export]
pub fn can_switch_coordinator(thread: CoordinatorThread) -> bool {
    thread.link_origin.as_deref() != Some("delegate") && !thread.is_side_chat
}

/// Why the switch is off for this chat's provider: an agent that takes no tools cannot start
/// sub-agents.
#[uniffi::export]
pub fn coordinator_unavailable_reason(
    thread: CoordinatorThread,
    providers: Vec<ProviderInfo>,
) -> Option<String> {
    let p = providers
        .iter()
        .find(|p| p.instance_id == thread.provider_instance_id)?;
    let takes_tools = p.capabilities.as_ref().and_then(|c| c.can_inject_mcp) == Some(true);
    (!thread.is_coordinator && p.driver_kind == "acp" && !takes_tools).then(|| {
        format!(
            "{} can't run sub-agents: it can't use Fondation's tools.",
            p.label
        )
    })
}

/// The chat a notification opens: a coordinator's sub-agent opens its coordinator, where its
/// card and its question are.
#[uniffi::export]
pub fn notification_open_target(thread_id: String, threads: Vec<CoordinatorThread>) -> String {
    let find = |id: &str| threads.iter().find(|t| t.id == id);
    find(&thread_id)
        .filter(|t| t.link_origin.as_deref() == Some("delegate"))
        .and_then(|t| find(t.parent_thread_id.as_deref()?))
        .filter(|p| p.is_coordinator)
        .map(|p| p.id.clone())
        .unwrap_or(thread_id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::models::small::tests::providers;

    fn thread(id: &str) -> CoordinatorThread {
        CoordinatorThread {
            id: id.into(),
            provider_instance_id: "opencode-acp".into(),
            ..Default::default()
        }
    }
    fn child(id: &str, parent: &str) -> CoordinatorThread {
        CoordinatorThread {
            parent_thread_id: Some(parent.into()),
            link_origin: Some("delegate".into()),
            ..thread(id)
        }
    }

    /// Written from `CoordinatorMode.swift`.
    #[test]
    fn only_a_top_chat_switches() {
        assert!(can_switch_coordinator(thread("a")));
        assert!(!can_switch_coordinator(child("b", "a")));
        assert!(!can_switch_coordinator(CoordinatorThread {
            is_side_chat: true,
            ..thread("a")
        }));
    }

    #[test]
    fn an_agent_without_tools_says_why() {
        let why = |t: CoordinatorThread, p| coordinator_unavailable_reason(t, p);
        let text = "Work can't run sub-agents: it can't use Fondation's tools.";
        assert_eq!(why(thread("a"), providers()).as_deref(), Some(text));
        let mut on = thread("a");
        on.is_coordinator = true;
        assert_eq!(why(on, providers()), None);
        let mut able = providers();
        able[0].capabilities = Some(crate::logic::models::ProviderCapabilities {
            can_inject_mcp: Some(true),
        });
        assert_eq!(why(thread("a"), able), None);
        let mut claude = thread("a");
        claude.provider_instance_id = "claude-default".into();
        assert_eq!(why(claude, providers()), None);
    }

    #[test]
    fn a_sub_agent_opens_its_coordinator() {
        let mut lead = thread("lead");
        lead.is_coordinator = true;
        let all = vec![
            lead,
            thread("plain"),
            child("c1", "lead"),
            child("c2", "plain"),
        ];
        let open = |id: &str| notification_open_target(id.into(), all.clone());
        assert_eq!(
            [open("c1"), open("c2"), open("plain"), open("gone")],
            ["lead", "c2", "plain", "gone"]
        );
    }
}
