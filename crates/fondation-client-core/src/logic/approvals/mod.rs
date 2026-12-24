//! APPROVALS: what an approval asks in plain words, how it is answered, the questions of an agent,
//! and the answers sent from a notification.
//!
//! Cards are built from the raw JSON of the item's `kind`, as the machine sends it.

pub mod card;
pub mod child;
pub mod feedback;
pub mod notification;
pub mod outbox;
pub mod plan_file;
pub mod question;
pub mod request;
pub mod summary;
pub mod verbs;
mod windows_risk;

use serde_json::{Map, Value};

use super::swift;

/// The `kind` of a timeline item. Another type than expected reads as absent.
pub(crate) struct ItemKind(Map<String, Value>);

impl ItemKind {
    pub(crate) fn parse(json: &str) -> Option<Self> {
        swift::json_object(json).map(ItemKind)
    }

    pub(crate) fn of(v: &Value) -> Option<Self> {
        v.as_object().cloned().map(ItemKind)
    }

    pub(crate) fn get(&self, key: &str) -> Option<&Value> {
        self.0.get(key).filter(|v| !v.is_null())
    }

    pub(crate) fn str(&self, key: &str) -> Option<&str> {
        self.get(key)?.as_str()
    }

    pub(crate) fn string(&self, key: &str) -> Option<String> {
        self.str(key).map(Into::into)
    }

    pub(crate) fn is(&self, kind: &str) -> bool {
        self.str("type") == Some(kind)
    }

    pub(crate) fn list(&self, key: &str) -> &[Value] {
        self.get(key)
            .and_then(Value::as_array)
            .map_or(&[], Vec::as_slice)
    }

    pub(crate) fn decision(&self) -> Option<verbs::ApprovalDecisionValue> {
        verbs::ApprovalDecisionValue::of(self.get("decision")?)
    }

    /// `[x, y, width, height]` in fractions of the capture; another shape is nothing.
    pub(crate) fn preview_target(&self) -> Option<Vec<f64>> {
        let t: Vec<f64> = self
            .get("preview_target")?
            .as_array()?
            .iter()
            .map(Value::as_f64)
            .collect::<Option<_>>()?;
        (t.len() == 4).then_some(t)
    }
}
