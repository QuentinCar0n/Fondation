//! Order of the provider list, chosen by the user and shared by every device.
//!
//! - KV `provider-order`: instance ids, first shown first. Settings > Providers writes it when a
//!   row is dragged (`PUT /api/kv/provider-order`); a provider added from the apps goes first.
//! - `GET /api/providers` and `POST /api/providers/refresh` return the list in this order, so the
//!   Mac and iPhone settings lists and the model pickers follow it without their own sorting.
//! - Without a saved order, OpenCode comes first (the owner's choice), then the daemon order.

use fondation_protocol::ProviderInstanceStatus;
use fondation_store::FondationStore;
use serde_json::Value;

/// KV key of the saved order.
pub const ORDER_KEY: &str = "provider-order";

fn saved(store: &FondationStore) -> Option<Vec<String>> {
    store
        .get_kv(ORDER_KEY)
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
}

/// Sorts `list` by the saved order. Ids missing from it keep their daemon order after the known
/// ones; without a saved order, OpenCode instances come first.
pub fn sort(list: &mut [ProviderInstanceStatus], order: Option<&[String]>) {
    match order {
        Some(order) => {
            let rank = |p: &ProviderInstanceStatus| {
                order
                    .iter()
                    .position(|id| id == &p.instance_id)
                    .unwrap_or(usize::MAX)
            };
            list.sort_by_key(rank);
        }
        None => list.sort_by_key(|p| p.brand.as_deref() != Some("opencode")),
    }
}

/// Sorts `list` by the order saved in `store`.
pub fn apply(store: &FondationStore, list: &mut [ProviderInstanceStatus]) {
    sort(list, saved(store).as_deref());
}

/// Puts `instance_id` first in the saved order (a provider just added), keeping the others.
/// `current` is the list order shown now, used when no order is saved yet.
pub fn put_first(store: &FondationStore, instance_id: &str, current: &[String], now_ms: i64) {
    let id = instance_id.to_string();
    let current = current.to_vec();
    let _ = store.update_kv::<(), fondation_store::StoreError>(ORDER_KEY, now_ms, move |v| {
        let mut order: Vec<String> = v
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or(current);
        order.retain(|x| x != &id);
        order.insert(0, id);
        Ok((Value::from(order), ()))
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn st(id: &str, brand: Option<&str>) -> ProviderInstanceStatus {
        ProviderInstanceStatus {
            instance_id: id.into(),
            label: id.into(),
            driver_kind: "acp".into(),
            available: true,
            version: None,
            default_model: None,
            models: vec![],
            capabilities: Default::default(),
            auth_required: None,
            subscription_sharing: false,
            auth_email: None,
            appearance: Default::default(),
            badge_text: None,
            config_dir: None,
            brand: brand.map(String::from),
            binary: None,
            model_source: None,
            models_refreshed_at: None,
        }
    }

    fn ids(l: &[ProviderInstanceStatus]) -> Vec<&str> {
        l.iter().map(|p| p.instance_id.as_str()).collect()
    }

    #[test]
    fn saved_order_wins_and_unknown_ids_follow() {
        let mut l = vec![
            st("claude-default", None),
            st("codex-default", None),
            st("gemini-acp", Some("gemini")),
            st("opencode-acp", Some("opencode")),
        ];
        sort(&mut l, None);
        assert_eq!(
            ids(&l)[0],
            "opencode-acp",
            "OpenCode first without a saved order"
        );
        assert_eq!(
            ids(&l)[1..],
            ["claude-default", "codex-default", "gemini-acp"]
        );
        let order = vec!["gemini-acp".to_string(), "claude-default".to_string()];
        sort(&mut l, Some(&order));
        assert_eq!(
            ids(&l),
            [
                "gemini-acp",
                "claude-default",
                "opencode-acp",
                "codex-default"
            ]
        );
    }

    #[test]
    fn a_new_provider_goes_first() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(&dir.path().join("db")).unwrap();
        let current = vec!["a".to_string(), "b".to_string()];
        put_first(&store, "new", &current, 1);
        assert_eq!(saved(&store).unwrap(), ["new", "a", "b"]);
        put_first(&store, "b", &current, 2);
        assert_eq!(saved(&store).unwrap(), ["b", "new", "a"]);
    }
}
