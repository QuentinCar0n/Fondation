//! Answers to an approval card, and the inputs of a secret card.

use serde::{Deserialize, Serialize};

/// One input of a multi-value secret card.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SecretRequestField {
    pub name: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    /// `false` shows what the user types, such as an email.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ApprovalDecision {
    ApproveOnce,
    ApproveSession,
    /// Secret cards only (request id [`SECRET_APPROVAL_PREFIX`]): this item, for this requester
    /// and this destination, until the user revokes it. Any other card reads it as once.
    ApproveAlways,
    Deny {
        feedback: Option<String>,
    },
}

/// `text` of the `ResolveProviderRequest` effect for [`ApprovalDecision::ApproveSession`]
/// (`approved` is true for every approval): adapters that can remember a tool for the session
/// (Claude Code `updatedPermissions`) read it, the others ignore it.
pub const APPROVE_SESSION_TEXT: &str = "approve_session";

/// The same for [`ApprovalDecision::ApproveAlways`], read by the secret cards.
pub const APPROVE_ALWAYS_TEXT: &str = "approve_always";

/// Request ids of the cards that ask to use a saved secret. Only the user answers them, never
/// an agent for its sub-agent.
pub const SECRET_APPROVAL_PREFIX: &str = "secapr_";

/// Request ids of the cards that ask to send an email.
pub const MAIL_APPROVAL_PREFIX: &str = "mailreq_";

/// Request ids of the cards that ask to run the commands of a widget.
pub const WIDGET_APPROVAL_PREFIX: &str = "wdgreq_";

impl ApprovalDecision {
    /// `(approved, text)` of the `ResolveProviderRequest` effect this answer produces.
    pub fn resolution(&self) -> (bool, Option<String>) {
        match self {
            Self::ApproveOnce => (true, None),
            Self::ApproveSession => (true, Some(APPROVE_SESSION_TEXT.into())),
            Self::ApproveAlways => (true, Some(APPROVE_ALWAYS_TEXT.into())),
            Self::Deny { feedback } => (false, feedback.clone()),
        }
    }

    /// The answer behind a `ResolveProviderRequest` effect.
    pub fn from_resolution(approved: bool, text: Option<&str>) -> Self {
        match (approved, text) {
            (true, Some(APPROVE_SESSION_TEXT)) => Self::ApproveSession,
            (true, Some(APPROVE_ALWAYS_TEXT)) => Self::ApproveAlways,
            (true, _) => Self::ApproveOnce,
            (false, text) => Self::Deny {
                feedback: text.map(String::from),
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn answers_keep_their_wire_names() {
        let wire = |d: &ApprovalDecision| serde_json::to_value(d).unwrap();
        assert_eq!(wire(&ApprovalDecision::ApproveOnce), "approve_once");
        assert_eq!(wire(&ApprovalDecision::ApproveSession), "approve_session");
        assert_eq!(wire(&ApprovalDecision::ApproveAlways), "approve_always");
        assert_eq!(
            ApprovalDecision::ApproveAlways.resolution(),
            (true, Some(APPROVE_ALWAYS_TEXT.to_string()))
        );
        let deny = ApprovalDecision::Deny {
            feedback: Some("no".into()),
        };
        for d in [
            ApprovalDecision::ApproveOnce,
            ApprovalDecision::ApproveSession,
            ApprovalDecision::ApproveAlways,
            deny.clone(),
        ] {
            let (approved, text) = d.resolution();
            assert_eq!(
                ApprovalDecision::from_resolution(approved, text.as_deref()),
                d
            );
        }
        assert_eq!(deny.resolution(), (false, Some("no".to_string())));
    }
}
