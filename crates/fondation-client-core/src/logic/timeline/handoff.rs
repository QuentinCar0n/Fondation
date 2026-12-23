//! Changes of account or model in the feed (`TimelineHandoffRow.swift`).

use super::item::Item;
use crate::logic::swift_text::trim;

/// An account (provider instance) as the timeline names it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineProvider {
    pub instance_id: String,
    pub label: String,
    pub driver_kind: String,
    /// The user gave the account a color.
    pub has_color: bool,
    pub models: Vec<TimelineProviderModel>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineProviderModel {
    pub id: String,
    pub label: String,
}

/// One side of a handoff.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineHandoffEndpoint {
    pub instance_id: String,
    pub driver_kind: String,
    /// The model, else the account.
    pub label: String,
    pub account_name: String,
    /// The account follows the model: two accounts have the same model.
    pub shows_account: bool,
    /// The mark of the provider carries the badge of the account.
    pub shows_badge: bool,
    /// Color of the label, none for the color of the text.
    pub color: Option<u32>,
    /// "<account> <model>", or the account alone.
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineHandoff {
    /// Same account, another model: a quiet note under the message, `note`, instead of a row.
    pub is_model_switch: bool,
    /// "Opus 5.5 → Sonnet 5.5".
    pub note: String,
    /// "Context handoff", or "Context handoff pending" at the end of the feed.
    pub title: String,
    pub sources: Vec<TimelineHandoffEndpoint>,
    pub destination: TimelineHandoffEndpoint,
    pub accessibility_label: String,
}

/// An account and its model, as an item or the composer gives them.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineHandoffSide {
    pub instance_id: String,
    pub model: Option<String>,
}

struct Labels<'a>(&'a [TimelineProvider]);

impl Labels<'_> {
    fn provider(&self, id: &str) -> Option<&TimelineProvider> {
        self.0.iter().find(|p| p.instance_id == id)
    }

    fn account(&self, id: &str) -> String {
        self.provider(id).map_or(id, |p| &p.label).to_string()
    }

    /// "Opus 5.5" rather than "Claude Opus 5.5".
    fn model(&self, side: &TimelineHandoffSide) -> Option<String> {
        let raw = trim(side.model.as_deref()?);
        if raw.is_empty() || raw == "Default" {
            return None;
        }
        let id = raw.rsplit('|').find(|p| !p.is_empty()).unwrap_or(raw);
        let models = self.provider(&side.instance_id).map(|p| &p.models);
        let known = models.and_then(|m| m.iter().find(|m| m.id == id));
        let label = known.map_or(id, |m| &m.label);
        Some(label.strip_prefix("Claude ").unwrap_or(label).to_string())
    }

    fn label(&self, side: &TimelineHandoffSide) -> String {
        self.model(side)
            .unwrap_or_else(|| self.account(&side.instance_id))
    }

    fn endpoint(
        &self,
        side: &TimelineHandoffSide,
        all: &[TimelineHandoffSide],
    ) -> TimelineHandoffEndpoint {
        let id = &side.instance_id;
        let provider = self.provider(id);
        let model = self.model(side);
        let label = self.label(side);
        let account_name = self.account(id);
        let driver_kind = provider.map_or(id, |p| &p.driver_kind).to_string();
        let same_driver = self.0.iter().filter(|p| p.driver_kind == driver_kind);
        let twin = |o: &TimelineHandoffSide| o.instance_id != *id && self.label(o) == label;
        TimelineHandoffEndpoint {
            shows_account: model.is_some() && all.iter().any(twin),
            shows_badge: provider.is_some_and(|p| p.has_color || same_driver.count() > 1),
            color: provider_color(&driver_kind),
            spoken: match &model {
                Some(model) => format!("{account_name} {model}"),
                None => account_name.clone(),
            },
            instance_id: id.clone(),
            driver_kind,
            label,
            account_name,
        }
    }
}

/// `providerTextColor`.
fn provider_color(driver: &str) -> Option<u32> {
    let d = driver.to_lowercase();
    if d.contains("claude") {
        Some(0xD97757)
    } else if d.contains("antigravity") {
        Some(0x5B87BF)
    } else {
        None
    }
}

/// The row of a handoff that waits for the next message, or of any pair of accounts.
#[uniffi::export]
pub fn timeline_handoff(
    sources: Vec<TimelineHandoffSide>,
    destination: TimelineHandoffSide,
    pending: bool,
    providers: Vec<TimelineProvider>,
) -> TimelineHandoff {
    handoff(&sources, &destination, pending, false, &providers)
}

pub(crate) fn item_handoff(item: &Item, providers: &[TimelineProvider]) -> TimelineHandoff {
    let side = |id: &Option<String>, model: &Option<String>| TimelineHandoffSide {
        instance_id: id.clone().unwrap_or_default(),
        model: model.clone(),
    };
    let k = &item.kind;
    let from = side(&k.from_provider, &k.from_model);
    let to = side(&k.to_provider, &k.to_model);
    handoff(&[from], &to, false, item.is_model_switch(), providers)
}

fn handoff(
    sources: &[TimelineHandoffSide],
    destination: &TimelineHandoffSide,
    pending: bool,
    is_model_switch: bool,
    providers: &[TimelineProvider],
) -> TimelineHandoff {
    let labels = Labels(providers);
    let all: Vec<_> = sources.iter().chain([destination]).cloned().collect();
    let sources: Vec<_> = sources.iter().map(|s| labels.endpoint(s, &all)).collect();
    let destination = labels.endpoint(destination, &all);
    let from: Vec<&str> = sources.iter().map(|s| s.label.as_str()).collect();
    let from = from.join(", ");
    let title = if pending {
        "Context handoff pending"
    } else {
        "Context handoff"
    };
    let spoken: Vec<&str> = sources.iter().map(|s| s.spoken.as_str()).collect();
    let accessibility_label = if is_model_switch {
        format!("Model changed: {from} to {}", destination.label)
    } else if sources.is_empty() {
        format!("{title}, {}", destination.spoken)
    } else {
        format!("{title}, {} to {}", spoken.join(", "), destination.spoken)
    };
    TimelineHandoff {
        is_model_switch,
        note: format!("{from} → {}", destination.label),
        title: title.into(),
        sources,
        destination,
        accessibility_label,
    }
}
