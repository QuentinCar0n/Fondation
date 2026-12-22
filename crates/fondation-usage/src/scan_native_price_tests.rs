//! Native bot prices of `scan.rs` against the providers' pricing pages.

use super::*;

#[test]
fn native_bot_model_prices() {
    assert_eq!(price_per_mtok("claude-opus-5-6"), (4.0, 20.0, 0.2, 5.0));
    assert_eq!(price_per_mtok("claude-sonnet-5-6"), (2.0, 10.0, 0.1, 2.5));
    assert_eq!(price_per_mtok("claude-opus-5-5"), (4.0, 20.0, 0.2, 5.0));
    assert_eq!(price_per_mtok("claude-sonnet-5-5"), (2.0, 10.0, 0.1, 2.5));
    assert_eq!(price_per_mtok("claude-haiku-5-5"), (0.1, 0.5, 0.01, 0.125));
    assert_eq!(price_per_mtok("grok-4.7"), (2.0, 6.0, 0.5, 2.0));
    assert_eq!(price_per_mtok("grok-4.3"), (1.25, 2.5, 0.2, 1.25));
    assert_eq!(price_per_mtok("gpt-6.2-sol"), (2.0, 10.0, 0.1, 2.0));
    assert_eq!(price_per_mtok("gpt-6.3-astra"), (8.0, 40.0, 0.4, 8.0));
    assert_eq!(price_per_mtok("gpt-6.1-terra"), (1.0, 5.0, 0.05, 1.0));
    // Existing rows do not move.
    assert_eq!(price_per_mtok("claude-sonnet-4-6"), (3.0, 15.0, 0.3, 3.75));
    assert_eq!(price_per_mtok("gpt-5.5"), (1.75, 14.0, 0.175, 1.75));
}

#[test]
fn native_prices_match_exactly() {
    let opus = native_model_price("claude-opus-5-5").unwrap();
    assert_eq!(
        (opus.input, opus.output, opus.cache_read, opus.cache_write),
        (Some(4.0), Some(20.0), Some(0.2), Some(5.0))
    );
    assert_eq!(opus.model_id, "claude-opus-5-5");
    assert!(opus.map_to.is_none());
    let opus56 = native_model_price("claude-opus-5-6").unwrap();
    assert_eq!(
        (
            opus56.input,
            opus56.output,
            opus56.cache_read,
            opus56.cache_write
        ),
        (Some(4.0), Some(20.0), Some(0.2), Some(5.0))
    );
    assert_eq!(opus56.model_id, "claude-opus-5-6");
    for (id, (i, o, cr, cw)) in NATIVE_PRICES {
        let p = native_model_price(id).unwrap();
        assert_eq!(
            (p.input, p.output, p.cache_read, p.cache_write),
            (Some(i), Some(o), Some(cr), Some(cw)),
            "{id}"
        );
    }
    for id in [
        "gpt-6.3-astra-pro",
        "gpt-6.1-terra-pro",
        "gpt-6.2-sol-pro",
        "claude-opus-5-5-fast",
        "claude-opus-5-50",
        "Claude-Opus-5-5",
        "claude-opus-5-6-fast",
        "claude-opus-5-60",
        "Claude-Opus-5-6",
        "claude-opus-5.6",
        "grok-4.7-fast",
        "grok-4.70",
        "grok-5",
        "grok-4-codex",
        "claude-sonnet-4-6",
        "",
    ] {
        assert_eq!(native_model_price(id), None, "{id}");
    }
}

#[test]
fn neighbours_of_native_ids_keep_their_family_price() {
    // Display pricing: a neighbour is not priced like the native row.
    assert_eq!(
        price_per_mtok("claude-opus-5-5-fast"),
        (5.0, 25.0, 0.5, 6.25)
    );
    assert_eq!(
        price_per_mtok("claude-opus-5-6-fast"),
        (5.0, 25.0, 0.5, 6.25)
    );
    assert_eq!(price_per_mtok("claude-opus-5-60"), (5.0, 25.0, 0.5, 6.25));
    assert_eq!(price_per_mtok("gpt-6.3-astra-pro"), (0.0, 0.0, 0.0, 0.0));
    assert_eq!(price_per_mtok("grok-4.7-fast"), (0.0, 0.0, 0.0, 0.0));
    // An unknown Grok never falls into the OpenAI table ("codex").
    assert_eq!(price_per_mtok("grok-4-codex"), (0.0, 0.0, 0.0, 0.0));
}

#[test]
fn native_overrides_match_exactly() {
    let row = |id: &str, map: Option<&str>, input: Option<f64>| ModelPrice {
        model_id: id.into(),
        map_to: map.map(Into::into),
        input,
        ..Default::default()
    };
    // Exact override of one field; the others keep the catalog price.
    let p = native_model_price_with("grok-4.7", &[row("grok-4.7", None, Some(3.0))])
        .unwrap()
        .price;
    assert_eq!(
        (p.input, p.output, p.cache_read, p.cache_write),
        (Some(3.0), Some(6.0), Some(0.5), Some(2.0))
    );
    // No prefix or case match on the override id.
    let p = native_model_price_with("grok-4.7", &[row("grok-4", None, Some(3.0))])
        .unwrap()
        .price;
    assert_eq!(p.input, Some(2.0));
    let p = native_model_price_with("grok-4.7", &[row("GROK-4.7", None, Some(3.0))])
        .unwrap()
        .price;
    assert_eq!(p.input, Some(2.0));
    // A mapping to a catalog id prices an unknown model; to an unknown id it does not.
    let p = native_model_price_with(
        "gpt-6.3-astra-pro",
        &[row("gpt-6.3-astra-pro", Some("gpt-6.3-astra"), None)],
    )
    .unwrap();
    assert_eq!(p.price.model_id, "gpt-6.3-astra-pro");
    assert_eq!(p.resolved_model, "gpt-6.3-astra");
    assert_eq!(p.long_context, Some(GPT_6_TIER));
    assert_eq!((p.price.input, p.price.output), (Some(8.0), Some(40.0)));
    assert_eq!(
        native_model_price_with("x", &[row("x", Some("gpt-6.3"), None)]),
        None
    );
    // Prices alone do not make an unknown model known.
    assert_eq!(
        native_model_price_with("grok-9", &[row("grok-9", None, Some(1.0))]),
        None
    );
    // A mapping cycle ends in None.
    assert_eq!(
        native_model_price_with("a", &[row("a", Some("b"), None), row("b", Some("a"), None)]),
        None
    );
    // A zero override never disables the cap: the catalog price stays.
    let p = native_model_price_with("gpt-6.2-sol", &[row("gpt-6.2-sol", None, Some(0.0))]).unwrap();
    assert_eq!(p.price.input, Some(2.0));
    assert_eq!(p.resolved_model, "gpt-6.2-sol");
}

/// Paliers des pages lues le 16 décembre 2026 : Haiku 5.5 x5 au-delà de 100 000 tokens,
/// GPT-6 x2 (entrée, cache) et x1,5 (sortie) au-delà de 272 000, Grok x2 dès 200 000.
#[test]
fn native_long_context_tiers_follow_the_pricing_pages() {
    let t = native_long_context("claude-haiku-5-5").unwrap();
    assert_eq!(t.threshold_tokens, 100_000);
    assert_eq!(t.multipliers(), (5.0, 5.0, 5.0, 5.0));
    assert!(!t.applies(100_000) && t.applies(100_001));
    for m in ["gpt-6.2-sol", "gpt-6.3-astra", "gpt-6.1-terra"] {
        let t = native_long_context(m).unwrap();
        assert_eq!(t.threshold_tokens, 272_000, "{m}");
        assert_eq!(t.multipliers(), (2.0, 1.5, 2.0, 2.0), "{m}");
        assert!(!t.applies(272_000) && t.applies(272_001), "{m}");
    }
    for m in ["grok-4.7", "grok-4.3"] {
        let t = native_long_context(m).unwrap();
        assert_eq!(t.multipliers(), (2.0, 2.0, 2.0, 2.0), "{m}");
        // "Reaches" 200 000: the tier starts at 200 000 exactly.
        assert!(!t.applies(199_999) && t.applies(200_000), "{m}");
    }
    // No tier on the pages for Opus 5.6, Opus 5.5 and Sonnet 5.5 (1M context at standard price).
    assert_eq!(native_long_context("claude-opus-5-6"), None);
    assert_eq!(native_long_context("claude-sonnet-5-6"), None);
    assert_eq!(native_long_context("claude-opus-5-5"), None);
    assert_eq!(native_long_context("claude-sonnet-5-5"), None);
    // Exact ids only, and every tier has its catalog price.
    assert_eq!(native_long_context("claude-haiku-5-5-fast"), None);
    assert_eq!(native_long_context("grok-4.7-fast"), None);
    for (id, _) in NATIVE_TIERS {
        assert!(native_rates(id).is_some(), "{id}");
    }
    // A user row over a catalog model keeps the catalog tier.
    let rows = [ModelPrice {
        model_id: "claude-haiku-5-5".into(),
        input: Some(0.2),
        ..Default::default()
    }];
    let p = native_model_price_with("claude-haiku-5-5", &rows).unwrap();
    assert_eq!(p.price.input, Some(0.2));
    assert_eq!(p.long_context, Some(HAIKU_5_5_TIER));
}
