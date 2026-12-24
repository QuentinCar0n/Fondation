//! `ContinueWithAccount`: a thread paused on a usage limit goes on with another account.
//!
//! The decision is the `SendTurn` provider switch ("Continue" on the new instance) with a notice
//! line. When both accounts share the history folder the provider session is kept: no context
//! handoff, the next turn resumes the same session on the other account.

use fondation_protocol::{
    DomainEvent, OrchestrationCommand, OutboxEffect, QueuedSender, RunState, TurnItem, TurnItemKind,
};

use crate::{Decision, OrchestratorError, OrchestratorState, decide};

/// Label of the "Continue" Fondation sends after a usage limit.
pub const LIMIT_RESUME_LABEL: &str = "Resumed after the usage limit";

/// The sender of that message: Fondation, not the person.
pub fn limit_resume_sender() -> QueuedSender {
    QueuedSender {
        attribution: "app".into(),
        label: Some(LIMIT_RESUME_LABEL.into()),
        thread_id: None,
        task_id: None,
    }
}

pub(crate) struct ContinueWith {
    pub thread_id: String,
    pub run_id: String,
    pub provider_instance_id: String,
    pub keep_session: bool,
    pub note: String,
}

pub(crate) fn decide_continue_with(
    state: &OrchestratorState,
    c: ContinueWith,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    let thread = state
        .threads
        .get(&c.thread_id)
        .ok_or_else(|| OrchestratorError::ThreadNotFound(c.thread_id.clone()))?;
    if !matches!(thread.run_state, RunState::PausedUsageLimit { .. }) {
        return Err(OrchestratorError::NotLimited);
    }
    let session = thread.provider_session_id.clone();
    let switches = c.provider_instance_id != thread.provider_instance_id;
    let mut d = decide(
        state,
        OrchestrationCommand::SendTurn {
            thread_id: c.thread_id.clone(),
            run_id: c.run_id.clone(),
            text: "Continue".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: Some(c.provider_instance_id.clone()),
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: Some(limit_resume_sender()),
        },
        now_ms,
    )?;
    let notice = TurnItemKind::SystemNotice {
        level: "info".into(),
        message: c.note,
    };
    if switches && c.keep_session {
        d.events
            .retain(|e| !matches!(e, DomainEvent::ContextHandoffCreated { .. }));
        let mut placed = false;
        for e in &mut d.events {
            match e {
                // The handoff row becomes the notice, at the same place in the timeline.
                DomainEvent::TurnItemUpserted(item)
                    if !placed && matches!(item.kind, TurnItemKind::Handoff { .. }) =>
                {
                    item.kind = notice.clone();
                    placed = true;
                }
                DomainEvent::ThreadUpserted(t) => t.provider_session_id = session.clone(),
                _ => {}
            }
        }
        for e in &mut d.effects {
            if let OutboxEffect::StartProviderTurn {
                provider_session_id,
                handoff_context,
                ..
            } = e
            {
                *provider_session_id = session.clone();
                *handoff_context = None;
            }
        }
        if placed {
            return Ok(d);
        }
    }
    let ordinal = d
        .events
        .iter()
        .filter_map(|e| match e {
            DomainEvent::TurnItemUpserted(i) => Some(i.ordinal + 1),
            _ => None,
        })
        .max()
        .unwrap_or_else(|| *state.next_ordinal.get(&c.thread_id).unwrap_or(&2));
    d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: c.thread_id,
        run_id: c.run_id,
        ordinal,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
        kind: notice,
    }));
    Ok(d)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decide;
    use crate::tests::base_state;

    fn paused_with_session(session: Option<&str>) -> OrchestratorState {
        let mut s = base_state();
        let t = s.threads.get_mut("t1").unwrap();
        t.provider_session_id = session.map(String::from);
        t.run_state = RunState::PausedUsageLimit {
            run_id: "run_1".into(),
            reset_at_ms: 99_000,
            auto_resume: true,
            snoozed: false,
            delivered_steers: vec![],
        };
        s.next_ordinal.insert("t1".into(), 5);
        s
    }

    fn cmd(to: &str, keep_session: bool, note: &str) -> OrchestrationCommand {
        OrchestrationCommand::ContinueWithAccount {
            thread_id: "t1".into(),
            run_id: "run_2".into(),
            provider_instance_id: to.into(),
            keep_session,
            note: note.into(),
        }
    }

    fn notice(d: &Decision) -> Option<String> {
        d.events.iter().find_map(|e| match e {
            DomainEvent::TurnItemUpserted(TurnItem {
                kind: TurnItemKind::SystemNotice { message, .. },
                ..
            }) => Some(message.clone()),
            _ => None,
        })
    }

    fn has_handoff_item(d: &Decision) -> bool {
        d.events.iter().any(|e| {
            matches!(
                e,
                DomainEvent::TurnItemUpserted(TurnItem {
                    kind: TurnItemKind::Handoff { .. },
                    ..
                })
            )
        })
    }

    #[test]
    fn continue_with_keeps_the_session_when_history_is_shared() {
        let s = paused_with_session(Some("sess-1"));
        let d = decide(
            &s,
            cmd("acc_b", true, "Continued with B (Main reached its limit)"),
            10,
        )
        .unwrap();
        assert!(
            d.effects
                .iter()
                .any(|e| matches!(e, OutboxEffect::StartProviderTurn {
            provider_instance_id, provider_session_id: Some(sid), handoff_context: None, .. }
            if provider_instance_id == "acc_b" && sid == "sess-1"))
        );
        assert!(
            !d.events
                .iter()
                .any(|e| matches!(e, DomainEvent::ContextHandoffCreated { .. }))
        );
        assert!(!has_handoff_item(&d));
        let thread = d
            .events
            .iter()
            .find_map(|e| match e {
                DomainEvent::ThreadUpserted(t) => Some(t.clone()),
                _ => None,
            })
            .unwrap();
        assert_eq!(thread.provider_instance_id, "acc_b");
        assert_eq!(thread.provider_session_id.as_deref(), Some("sess-1"));
        assert_eq!(
            notice(&d).as_deref(),
            Some("Continued with B (Main reached its limit)")
        );
    }

    #[test]
    fn continue_with_starts_fresh_with_the_handoff_when_history_is_not_shared() {
        let s = paused_with_session(Some("sess-1"));
        let d = decide(
            &s,
            cmd("acc_b", false, "Continued with B in a new session"),
            10,
        )
        .unwrap();
        assert!(
            d.effects
                .iter()
                .any(|e| matches!(e, OutboxEffect::StartProviderTurn {
            provider_instance_id, provider_session_id: None, handoff_context: Some(_), .. }
            if provider_instance_id == "acc_b"))
        );
        assert!(has_handoff_item(&d));
        assert_eq!(
            notice(&d).as_deref(),
            Some("Continued with B in a new session")
        );
    }

    #[test]
    fn continue_with_on_the_same_account_is_a_plain_resume() {
        let s = paused_with_session(Some("sess-1"));
        let d = decide(&s, cmd("claude-default", true, "Continued"), 10).unwrap();
        assert!(
            d.effects
                .iter()
                .any(|e| matches!(e, OutboxEffect::StartProviderTurn {
            provider_session_id: Some(sid), handoff_context: None, .. } if sid == "sess-1"))
        );
        assert!(!has_handoff_item(&d));
    }

    #[test]
    fn continue_with_is_refused_unless_paused_on_a_limit() {
        assert_eq!(
            decide(&base_state(), cmd("acc_b", true, "x"), 10).unwrap_err(),
            OrchestratorError::NotLimited
        );
    }
}
