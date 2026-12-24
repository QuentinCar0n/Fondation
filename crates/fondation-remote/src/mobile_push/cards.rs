//! The request cards an alert is about: which ones are open, and the category of a card that asks
//! for a saved secret.

use fondation_protocol::{SECRET_APPROVAL_PREFIX, TurnItemKind};
use serde_json::{Value, json};

use super::PushKind;

/// What a card asks, and its id, while nobody answered it.
pub(super) fn open_request(card: &TurnItemKind) -> Option<(PushKind, &str)> {
    match card {
        TurnItemKind::ApprovalRequest {
            request_id,
            decision: None,
            ..
        }
        | TurnItemKind::SecretRequest {
            request_id,
            answered: false,
            ..
        } => Some((PushKind::Approval, request_id)),
        TurnItemKind::UserInputRequest {
            request_id,
            answer: None,
            ..
        } => Some((PushKind::Question, request_id)),
        _ => None,
    }
}

/// Notification category of the approval of a saved secret, with "Allow once" and "Not now": no
/// session button, because many of these cards do not offer it. The same strings as in
/// `MobileSettingsNotifications.swift`.
pub const SECRET_CATEGORY: &str = "fondation.approval.secret";
/// The card that asks to unlock a password manager, with "Not now": the unlock needs the Mac.
pub const UNLOCK_CATEGORY: &str = "fondation.approval.unlock";

pub(super) fn secret_category(request_id: &str) -> Option<&'static str> {
    let card = request_id.strip_prefix(SECRET_APPROVAL_PREFIX)?;
    Some(if card.starts_with("unlock_") {
        UNLOCK_CATEGORY
    } else {
        SECRET_CATEGORY
    })
}

/// Gives the approval alert of a secret card its own category. The card is the one the alert
/// names, else `open`, the newest open card of the thread (a card outside any turn).
pub(super) fn shape_secret(req: &mut Value, open: Option<&str>) {
    if req["kind"] != PushKind::Approval.wire() {
        return;
    }
    let named = req["occurrence"]
        .as_str()
        .and_then(|o| o.strip_prefix("approval:").or(o.strip_prefix("card:")))
        .map(String::from);
    let Some(request_id) = named.as_deref().or(open) else {
        return;
    };
    let Some(category) = secret_category(request_id) else {
        return;
    };
    req["category"] = json!(category);
    if named.is_none() {
        req["occurrence"] = json!(format!("approval:{request_id}"));
    }
}

/// The request to send after the account service refused the category of `req` (a service that
/// does not know it yet). A bot's card takes the shared approval category, which answers the same
/// card. A secret card takes none with buttons: the shared one offers the session.
pub(super) fn without_category(req: &mut Value) {
    let secret =
        [SECRET_CATEGORY, UNLOCK_CATEGORY].contains(&req["category"].as_str().unwrap_or(""));
    if let Some(o) = req.as_object_mut() {
        o.remove("category");
        if secret {
            o.insert("kind".into(), json!("info"));
        }
    }
}
