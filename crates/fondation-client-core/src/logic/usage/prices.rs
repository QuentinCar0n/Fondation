//! "Custom model prices" (`UsagePricesDialog` of `UsageExtras.swift`). The machine refuses doubles,
//! negative prices and loops of mappings, and says so.

use serde::{Deserialize, Serialize};

use crate::logic::plan::{CallPlan, is_ok, refusal};
use crate::logic::swift;
use crate::request::RequestMethod;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Price {
    model_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    map_to: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    input: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    output: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cache_read: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cache_write: Option<f64>,
}

/// A row being edited.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PriceDraft {
    /// Its own as long as the window is open.
    pub id: String,
    pub model: String,
    pub is_new: bool,
    pub map_to: String,
    /// Input, output, cache read, cache write; empty: automatic.
    pub rates: Vec<String>,
    /// Back to the automatic price once saved.
    pub removed: bool,
}

/// `%g`: six digits at most, no zero at the end.
fn short(n: f64) -> String {
    if n == 0.0 {
        return "0".into();
    }
    let digits = (5 - n.abs().log10().floor() as i32).clamp(0, 17) as usize;
    let text = format!("{n:.digits$}");
    if text.contains('.') {
        text.trim_end_matches('0').trim_end_matches('.').into()
    } else {
        text
    }
}

/// A price of a field; `inf` and `nan` are none.
fn number(text: &str) -> Option<f64> {
    text.parse().ok().filter(|n: &f64| n.is_finite())
}

fn prices(drafts: &[PriceDraft]) -> Vec<Price> {
    // A new row without a name goes too: the machine asks for one.
    let kept = |d: &&PriceDraft| d.is_new || !d.removed && !swift::trim_spaces(&d.model).is_empty();
    let rate = |d: &PriceDraft, i: usize| d.rates.get(i).and_then(|r| number(r));
    drafts
        .iter()
        .filter(kept)
        .map(|d| Price {
            model_id: swift::trim_spaces(&d.model).into(),
            map_to: Some(d.map_to.clone()).filter(|m| !m.is_empty()),
            input: rate(d, 0),
            output: rate(d, 1),
            cache_read: rate(d, 2),
            cache_write: rate(d, 3),
        })
        .collect()
}

#[uniffi::export]
pub fn usage_prices_plan() -> CallPlan {
    CallPlan::get("/api/usage/prices")
}

/// The rows, from the answer of `usage_prices_plan` or of a save.
#[uniffi::export]
pub fn usage_price_drafts(saved: &str) -> Option<Vec<PriceDraft>> {
    let saved: Vec<Price> = serde_json::from_str(saved).ok()?;
    let text = |v: Option<f64>| v.map(short).unwrap_or_default();
    let draft = |p: Price| PriceDraft {
        id: p.model_id.clone(),
        model: p.model_id,
        is_new: false,
        map_to: p.map_to.unwrap_or_default(),
        rates: [p.input, p.output, p.cache_read, p.cache_write]
            .map(text)
            .into(),
        removed: false,
    };
    Some(saved.into_iter().map(draft).collect())
}

/// Whether the rows say something else than what is saved.
#[uniffi::export]
pub fn usage_prices_changed(drafts: Vec<PriceDraft>, saved: &str) -> bool {
    let saved: Vec<Price> = serde_json::from_str(saved).unwrap_or_default();
    prices(&drafts) != saved
}

/// Whether a field of a price takes this text.
#[uniffi::export]
pub fn usage_rate_allowed(text: &str) -> bool {
    text.is_empty() || text == "." || number(text).is_some()
}

/// Why a row cannot go: another one counts as its model. None: it can.
#[uniffi::export]
pub fn usage_price_kept_by(drafts: Vec<PriceDraft>, id: &str) -> Option<String> {
    let own = drafts.iter().find(|d| d.id == id)?;
    if own.removed || own.model.is_empty() {
        return None;
    }
    let maps = |d: &&PriceDraft| !d.removed && d.id != id && d.map_to == own.model;
    let mapper = drafts.iter().find(maps)?;
    Some(format!(
        "{} maps this model. Remove it from \"Apply to\" or clear its mapping first.",
        mapper.model
    ))
}

/// Saves all the rows. Its answer goes to `usage_prices_saved`.
#[uniffi::export]
pub fn usage_prices_save_plan(drafts: Vec<PriceDraft>) -> CallPlan {
    let body = serde_json::to_value(prices(&drafts)).unwrap_or_default();
    CallPlan::new(RequestMethod::Put, "/api/usage/prices").body(body)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PricesSaved {
    /// The body is the new list.
    Saved,
    /// The machine says why.
    Refused { message: String },
    /// "Could not save. Try again."
    NoAnswer,
}

#[uniffi::export]
pub fn usage_prices_saved(status: u16, body: &str) -> PricesSaved {
    match status {
        s if is_ok(s) && usage_price_drafts(body).is_some() => PricesSaved::Saved,
        s if s == 0 || is_ok(s) => PricesSaved::NoAnswer,
        s => PricesSaved::Refused {
            message: refusal(body, &format!("HTTP {s}")),
        },
    }
}
