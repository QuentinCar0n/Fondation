//! Page /usage, section "Model prices" de T3 : prix personnalisés par modèle (USD par million
//! de tokens) et renvois vers un autre modèle ("Map to"). Stockés dans la base (clé kv
//! `usage.model_prices`) et appliqués au coût estimé des journaux d'agents.

use std::sync::Arc;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use fondation_store::FondationStore;
use fondation_store::usage::{MODEL_PRICES_KEY, ModelPrice, load_model_prices};

use crate::{FondationRuntime, now_ms};

/// Prix enregistrés (liste vide si rien n'est enregistré ou si la valeur est illisible).
pub fn load_prices(store: &FondationStore) -> Vec<ModelPrice> {
    load_model_prices(store)
}

/// Règles de T3 : identifiant requis, pas de doublon, prix positifs ou nuls, pas de boucle de renvois.
pub fn validate_prices(prices: &[ModelPrice]) -> Result<(), String> {
    let mut seen = std::collections::HashSet::new();
    for p in prices {
        let id = p.model_id.trim();
        if id.is_empty() {
            return Err("Enter a model ID.".into());
        }
        if !seen.insert(id.to_string()) {
            return Err("This model already has a row. Edit its prices there.".into());
        }
        for v in [p.input, p.output, p.cache_read, p.cache_write]
            .into_iter()
            .flatten()
        {
            if !(v.is_finite() && v >= 0.0) {
                return Err("Use non-negative numbers for prices.".into());
            }
        }
    }
    for p in prices {
        let mut cur = p.model_id.clone();
        let mut hops = 0;
        while let Some(next) = prices
            .iter()
            .find(|q| q.model_id == cur)
            .and_then(|q| q.map_to.clone())
            .filter(|m| !m.is_empty())
        {
            hops += 1;
            if next == p.model_id || hops > prices.len() {
                return Err(format!(
                    "Model mappings cannot form a cycle on {}.",
                    p.model_id
                ));
            }
            cur = next;
        }
    }
    Ok(())
}

async fn get_prices(State(rt): State<Arc<FondationRuntime>>) -> Json<Vec<ModelPrice>> {
    Json(load_prices(&rt.store))
}

/// Prices set what a native bot's turn costs against its daily cap: a local request needs the
/// API token, like the bot writes that widen a bot (`bots_glue::price_write_refused`).
async fn put_prices(
    State(rt): State<Arc<FondationRuntime>>,
    Json(prices): Json<Vec<ModelPrice>>,
) -> Result<Json<Vec<ModelPrice>>, (StatusCode, String)> {
    if let Some(reason) = crate::bots_glue::price_write_refused(&rt) {
        return Err((StatusCode::UNAUTHORIZED, reason.into()));
    }
    validate_prices(&prices).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    let v = serde_json::to_value(&prices)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    rt.store
        .put_kv(MODEL_PRICES_KEY, &v, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(prices))
}

pub fn usage_prices_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/usage/prices", get(get_prices).put(put_prices))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(id: &str, map: Option<&str>) -> ModelPrice {
        ModelPrice {
            model_id: id.into(),
            map_to: map.map(Into::into),
            ..Default::default()
        }
    }

    #[test]
    fn validation_matches_t3_messages() {
        assert!(validate_prices(&[p("a", None), p("b", Some("a"))]).is_ok());
        assert_eq!(
            validate_prices(&[p(" ", None)]).unwrap_err(),
            "Enter a model ID."
        );
        assert!(
            validate_prices(&[p("a", None), p("a", None)])
                .unwrap_err()
                .contains("already has a row")
        );
        assert!(
            validate_prices(&[p("a", Some("b")), p("b", Some("a"))])
                .unwrap_err()
                .contains("cycle")
        );
        let mut neg = p("a", None);
        neg.input = Some(-1.0);
        assert_eq!(
            validate_prices(&[neg]).unwrap_err(),
            "Use non-negative numbers for prices."
        );
    }
}
