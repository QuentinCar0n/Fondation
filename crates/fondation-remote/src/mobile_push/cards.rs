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

/// Every other approval: "Open" and "Not now". A push does not hold the whole request, so it is
/// allowed in the app, where all of it shows.
pub const OPEN_CATEGORY: &str = "fondation.approval.open";

pub(super) fn secret_category(request_id: &str) -> Option<&'static str> {
    let card = request_id.strip_prefix(SECRET_APPROVAL_PREFIX)?;
    Some(if card.starts_with("unlock_") {
        UNLOCK_CATEGORY
    } else {
        SECRET_CATEGORY
    })
}

/// Gives an approval alert its category: "Open", or the one of a secret card. The card is the one the alert
/// names, else `open`, the newest open card of the thread (a card outside any turn).
pub(super) fn shape_category(req: &mut Value, open: Option<&str>) {
    if req["kind"] != PushKind::Approval.wire() {
        return;
    }
    req["category"] = json!(OPEN_CATEGORY);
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
/// does not know it yet). An approval becomes a notice without buttons: the shared category
/// offers "Allow".
pub(super) fn without_category(req: &mut Value) {
    let approval = req["kind"] == PushKind::Approval.wire();
    if let Some(o) = req.as_object_mut() {
        o.remove("category");
        if approval {
            o.insert("kind".into(), json!("info"));
        }
    }
}
