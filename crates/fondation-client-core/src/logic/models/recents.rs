//! The models picked last (`ModelRecents.swift`), shared by every device through the machine's
//! KV, with a copy on the device to show offline.

use serde_json::{Value, json};

use crate::logic::state::{DeviceState, StateError};

/// `/api/kv` key: JSON array of picker keys, newest first.
pub const RECENTS_KV_KEY: &str = "pref.models.recent";
const CACHE: &str = "fondation.modelRecents";
/// Former key of the phone app: ids separated by commas.
const LEGACY: &str = "fondation.mobile.recentModels";
const LIMIT: usize = 8;

fn strings(v: &Value) -> Option<Vec<String>> {
    v.as_array()?
        .iter()
        .map(|s| s.as_str().map(Into::into))
        .collect()
}

#[uniffi::export]
pub fn recent_models(state: &DeviceState) -> Vec<String> {
    state
        .pref(CACHE)
        .and_then(|v| strings(&v))
        .unwrap_or_else(|| {
            let old = state.pref_str(LEGACY).unwrap_or_default();
            old.split(',')
                .filter(|s| !s.is_empty())
                .take(LIMIT)
                .map(Into::into)
                .collect()
        })
}

fn set(state: &DeviceState, list: &[String]) -> Result<(), StateError> {
    if recent_models(state) == list {
        return Ok(());
    }
    state.set_pref(CACHE, json!(list))
}

fn pushed(id: &str, list: Vec<String>) -> Vec<String> {
    std::iter::once(id.to_string())
        .chain(list.into_iter().filter(|x| x != id))
        .take(LIMIT)
        .collect()
}

/// A model was confirmed in the picker. Answers the JSON to write to the machine under
/// `pref.models.recent`; `None` for an empty id.
#[uniffi::export]
pub fn record_recent_model(state: &DeviceState, id: String) -> Result<Option<String>, StateError> {
    if id.is_empty() {
        return Ok(None);
    }
    let list = pushed(&id, recent_models(state));
    set(state, &list)?;
    Ok(Some(json!(list).to_string()))
}

/// The answer of a read of `pref.models.recent`: the machine's list wins. Without one there (404)
/// it takes the device's: write the JSON answered here. Another status changes nothing.
#[uniffi::export]
pub fn sync_recent_models(
    state: &DeviceState,
    status: u16,
    body: String,
) -> Result<Option<String>, StateError> {
    if (200..300).contains(&status) {
        if let Some(mut list) = serde_json::from_str(&body).ok().and_then(|v| strings(&v)) {
            list.truncate(LIMIT);
            set(state, &list)?;
        }
        return Ok(None);
    }
    let mine = recent_models(state);
    Ok((status == 404 && !mine.is_empty()).then(|| json!(mine).to_string()))
}

/// The recents a picker shows: those in `available` and not in `excluding` (favorites, hidden),
/// `count` at most (3 by default).
#[uniffi::export(default(count = 3))]
pub fn visible_recent_models(
    recents: Vec<String>,
    available: Vec<String>,
    excluding: Vec<String>,
    count: u32,
) -> Vec<String> {
    recents
        .into_iter()
        .filter(|id| available.contains(id) && !excluding.contains(id))
        .take(count as usize)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(d: &DeviceState, id: &str) {
        record_recent_model(d, id.into()).unwrap();
    }

    #[test]
    fn push_keeps_order_without_duplicates_and_caps() {
        let d = DeviceState::in_memory();
        for id in ["a", "b", "c", "a", ""] {
            record(&d, id);
        }
        assert_eq!(recent_models(&d), ["a", "c", "b"]);
        for i in 0..20 {
            record(&d, &format!("m{i}"));
        }
        assert_eq!(recent_models(&d).len(), LIMIT);
        assert_eq!(recent_models(&d)[0], "m19");
    }

    #[test]
    fn visible_skips_favorites_and_missing_models() {
        let d = DeviceState::in_memory();
        for id in [
            "opencode-acp|azure/kimi-k3",
            "claude-opus-5-5",
            "gone",
            "gpt-6-luna",
        ] {
            record(&d, id);
        }
        let s = |l: &[&str]| l.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        let available = s(&[
            "claude-opus-5-5",
            "gpt-6-luna",
            "opencode-acp|azure/kimi-k3",
        ]);
        let shown = visible_recent_models(recent_models(&d), available, s(&["gpt-6-luna"]), 3);
        assert_eq!(shown, ["claude-opus-5-5", "opencode-acp|azure/kimi-k3"]);
    }

    #[test]
    fn legacy_mobile_list_is_taken_once() {
        let d = DeviceState::in_memory();
        d.set_pref(LEGACY, "x,y".into()).unwrap();
        assert_eq!(recent_models(&d), ["x", "y"]);
        record(&d, "z");
        assert_eq!(recent_models(&d), ["z", "x", "y"]);
    }

    /// Written from `ModelRecents.sync`.
    #[test]
    fn the_machine_list_wins_or_takes_ours() {
        let d = DeviceState::in_memory();
        assert_eq!(sync_recent_models(&d, 404, String::new()).unwrap(), None);
        record(&d, "a");
        assert_eq!(
            sync_recent_models(&d, 404, String::new())
                .unwrap()
                .as_deref(),
            Some(r#"["a"]"#)
        );
        assert_eq!(sync_recent_models(&d, 0, String::new()).unwrap(), None);
        assert_eq!(sync_recent_models(&d, 200, "{}".into()).unwrap(), None);
        assert_eq!(recent_models(&d), ["a"]);
        sync_recent_models(&d, 200, r#"["b","c"]"#.into()).unwrap();
        assert_eq!(recent_models(&d), ["b", "c"]);
    }
}
