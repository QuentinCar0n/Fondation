//! Cost of one native model request and the per-bot, per-day cost ledger.
//!
//! Prices come only from `native_model_price_with` (exact ids of the native catalog, plus the
//! user's exact overrides): a model without a price refuses the turn. The ledger keeps integer
//! micro-dollars (1 USD = 1 000 000), never a running `f64`; the bot's cap is in cents.

use std::sync::Arc;

use chrono::{Local, TimeZone};
use fondation_store::FondationStore;
use fondation_store::usage::{
    ModelPrice, load_model_prices, local_day_from_ms, native_model_price_with,
};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

use crate::model::{Bot, BotEngine, NativeVendor};

/// Input, output, cache read, cache write, in USD per million tokens.
pub type Rates = (f64, f64, f64, f64);

/// Rates of one native model, with the prompt size from which the vendor doubles them.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ModelRates {
    pub rates: Rates,
    /// Prompt tokens (input plus cache read and write) from which every rate doubles (Grok).
    pub long_context_tokens: Option<u64>,
}

/// Tokens of one model request, as the vendor reports them.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Usage {
    /// Uncached prompt tokens (cache reads and writes excluded).
    pub input: u64,
    pub output: u64,
    pub cache_read: u64,
    pub cache_write: u64,
    /// Reasoning tokens the vendor reports apart from `output`. Billed as output for xAI
    /// (plan decision 6: the docs do not say they are included, so overestimate); OpenAI and
    /// Anthropic already count them in `output`.
    pub reasoning: u64,
}

impl Usage {
    /// Tokens as billed: for xAI, reasoning folded into output. `reasoning` is 0 afterwards.
    pub fn billed(self, vendor: NativeVendor) -> Usage {
        let output = match vendor {
            NativeVendor::Xai => self.output.saturating_add(self.reasoning),
            NativeVendor::Anthropic | NativeVendor::Openai => self.output,
        };
        Usage {
            output,
            reasoning: 0,
            ..self
        }
    }

    /// Prompt size of the request: input plus cache read and cache write.
    pub fn prompt_tokens(&self) -> u64 {
        self.input
            .saturating_add(self.cache_read)
            .saturating_add(self.cache_write)
    }
}

/// Rates of a native model with the user's price rows, exact ids only. `None` refuses the turn.
pub fn rates_for(model: &str, prices: &[ModelPrice]) -> Option<ModelRates> {
    let p = native_model_price_with(model, prices)?;
    Some(ModelRates {
        rates: (
            p.price.input?,
            p.price.output?,
            p.price.cache_read?,
            p.price.cache_write?,
        ),
        long_context_tokens: p.long_context_tokens,
    })
}

/// [`rates_for`] with the price rows saved in the store (`usage.model_prices`).
pub fn rates_for_store(model: &str, store: &FondationStore) -> Option<ModelRates> {
    rates_for(model, &load_model_prices(store))
}

/// Cost in USD of one request. Every rate doubles when the prompt reaches the model's
/// long-context threshold.
pub fn request_cost_usd(vendor: NativeVendor, rates: ModelRates, usage: &Usage) -> f64 {
    let u = usage.billed(vendor);
    let (i, o, cr, cw) = rates.rates;
    let factor = match rates.long_context_tokens {
        Some(t) if u.prompt_tokens() >= t => 2.0,
        _ => 1.0,
    };
    factor
        * (u.input as f64 * i
            + u.output as f64 * o
            + u.cache_read as f64 * cr
            + u.cache_write as f64 * cw)
        / 1_000_000.0
}

/// USD to micro-dollars, rounded up (a cost is never underestimated); negative or NaN is 0.
pub fn usd_to_micro(usd: f64) -> u64 {
    if usd.is_nan() || usd <= 0.0 {
        return 0;
    }
    let m = usd * 1_000_000.0;
    let r = m.round();
    // Float noise (0.65 * 1e6 = 650000.0000000001) is not an extra micro-dollar.
    if (m - r).abs() < 1e-6 {
        r as u64
    } else {
        m.ceil() as u64
    }
}

/// A bot's cap in whole cents (P2 granularity), from the USD value of `BotLimits`.
pub fn limit_cents(max_cost_usd_per_day: f64) -> u64 {
    if max_cost_usd_per_day.is_nan() || max_cost_usd_per_day <= 0.0 {
        return 0;
    }
    (max_cost_usd_per_day * 100.0).round() as u64
}

/// Spend of one bot on one local day.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DayCost {
    pub day: String,
    /// Cost in micro-dollars (integer, summed exactly).
    pub micro_usd: u64,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub requests: u32,
}

impl DayCost {
    pub fn usd(&self) -> f64 {
        self.micro_usd as f64 / 1_000_000.0
    }

    /// True once the day's spend reaches the cap (cents).
    pub fn cap_reached(&self, limit_cents: u64) -> bool {
        self.micro_usd >= limit_cents.saturating_mul(10_000)
    }
}

/// Key of a bot's day in `kv_settings`.
pub fn cost_key(bot_id: &str, day: &str) -> String {
    format!("bots.cost.{bot_id}.{day}")
}

/// Local civil day ("AAAA-MM-JJ") of the Mac at `now_ms`.
pub fn local_day(now_ms: i64) -> String {
    let offset_min = Local
        .timestamp_millis_opt(now_ms)
        .single()
        .map(|d| d.offset().local_minus_utc() / 60)
        .unwrap_or(0);
    local_day_from_ms(now_ms, offset_min)
}

/// Per-bot, per-day cost ledger in `kv_settings` (`bots.cost.<bot_id>.<day>`).
pub struct CostLedger {
    store: Arc<FondationStore>,
    /// Serializes read, add and write so two requests never lose one another.
    lock: Mutex<()>,
}

impl CostLedger {
    pub fn new(store: Arc<FondationStore>) -> Self {
        Self {
            store,
            lock: Mutex::new(()),
        }
    }

    pub fn get(&self, bot_id: &str, day: &str) -> DayCost {
        let mut d = self
            .store
            .get_kv(&cost_key(bot_id, day))
            .ok()
            .flatten()
            .and_then(|v| serde_json::from_value::<DayCost>(v).ok())
            .unwrap_or_default();
        d.day = day.to_string();
        d
    }

    /// Adds one request (`usd` rounded up to the micro-dollar) and returns the new day total.
    /// Pass the billed usage (`Usage::billed`) so xAI reasoning shows in the output tokens.
    pub fn add(&self, bot_id: &str, day: &str, usage: &Usage, usd: f64, now_ms: i64) -> DayCost {
        let _guard = self.lock.lock();
        let mut d = self.get(bot_id, day);
        d.micro_usd = d.micro_usd.saturating_add(usd_to_micro(usd));
        d.input_tokens = d.input_tokens.saturating_add(usage.input);
        d.output_tokens = d
            .output_tokens
            .saturating_add(usage.output.saturating_add(usage.reasoning));
        d.cache_read_tokens = d.cache_read_tokens.saturating_add(usage.cache_read);
        d.cache_write_tokens = d.cache_write_tokens.saturating_add(usage.cache_write);
        d.requests = d.requests.saturating_add(1);
        let written = serde_json::to_value(&d)
            .map_err(|e| e.to_string())
            .and_then(|v| {
                self.store
                    .put_kv(&cost_key(bot_id, day), &v, now_ms)
                    .map_err(|e| e.to_string())
            });
        if let Err(error) = written {
            tracing::warn!(bot_id, %error, "bot_cost_write_failed");
        }
        d
    }
}

/// Today's spend of one native bot, for the usage limits page.
#[derive(Debug, Clone, PartialEq)]
pub struct BotSpend {
    pub bot_id: String,
    pub bot_name: String,
    pub today: DayCost,
    pub limit_usd: f64,
    pub limit_cents: u64,
}

/// Today's spend of every native bot (provider bots are left out).
pub fn native_bot_spend(ledger: &CostLedger, bots: &[Bot], now_ms: i64) -> Vec<BotSpend> {
    let day = local_day(now_ms);
    bots.iter()
        .filter(|b| matches!(b.engine, BotEngine::Native { .. }))
        .map(|b| BotSpend {
            bot_id: b.id.clone(),
            bot_name: b.name.clone(),
            today: ledger.get(&b.id, &day),
            limit_usd: b.limits.max_cost_usd_per_day,
            limit_cents: limit_cents(b.limits.max_cost_usd_per_day),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_store() -> (tempfile::TempDir, Arc<FondationStore>) {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        (dir, store)
    }

    fn close(a: f64, b: f64) -> bool {
        (a - b).abs() < 1e-9
    }

    #[test]
    fn anthropic_cost_counts_cache() {
        let r = rates_for("claude-opus-5-5", &[]).unwrap();
        let u = Usage {
            input: 1_000_000,
            output: 100_000,
            cache_read: 2_000_000,
            cache_write: 200_000,
            ..Default::default()
        };
        let usd = request_cost_usd(NativeVendor::Anthropic, r, &u);
        assert!(close(usd, 4.0 + 2.0 + 0.4 + 1.0), "{usd}");
    }

    #[test]
    fn xai_long_context_doubles() {
        let r = rates_for("grok-4.7", &[]).unwrap();
        assert_eq!(r.long_context_tokens, Some(200_000));
        let short = Usage {
            input: 199_999,
            ..Default::default()
        };
        let long = Usage {
            input: 150_000,
            cache_read: 50_000,
            ..Default::default()
        };
        let s = request_cost_usd(NativeVendor::Xai, r, &short);
        let l = request_cost_usd(NativeVendor::Xai, r, &long);
        assert!(close(s, 0.399998), "{s}");
        // 200 000 prompt tokens reach the threshold: every rate doubles, output included.
        assert!(close(l, 0.6 + 0.05), "{l}");
        let long_out = Usage {
            input: 200_000,
            output: 1_000,
            ..Default::default()
        };
        let lo = request_cost_usd(NativeVendor::Xai, r, &long_out);
        assert!(close(lo, 0.8 + 0.012), "{lo}");
    }

    #[test]
    fn mapped_grok_keeps_the_doubling() {
        let p = vec![ModelPrice {
            model_id: "grok-9".into(),
            map_to: Some("grok-4.7".into()),
            ..Default::default()
        }];
        let r = rates_for("grok-9", &p).unwrap();
        let u = Usage {
            input: 200_000,
            ..Default::default()
        };
        assert!(close(request_cost_usd(NativeVendor::Xai, r, &u), 0.8));
    }

    #[test]
    fn claude_never_doubles() {
        let r = rates_for("claude-sonnet-5-5", &[]).unwrap();
        let u = Usage {
            input: 1_000_000,
            ..Default::default()
        };
        assert!(close(request_cost_usd(NativeVendor::Anthropic, r, &u), 2.0));
    }

    #[test]
    fn xai_reasoning_counts_as_output() {
        let r = rates_for("grok-4.3", &[]).unwrap();
        let u = Usage {
            output: 1_000_000,
            reasoning: 1_000_000,
            ..Default::default()
        };
        assert!(close(request_cost_usd(NativeVendor::Xai, r, &u), 5.0));
        assert_eq!(u.billed(NativeVendor::Xai).output, 2_000_000);
        // OpenAI and Anthropic already count reasoning in the output tokens.
        let r = rates_for("gpt-6.2-sol", &[]).unwrap();
        assert!(close(request_cost_usd(NativeVendor::Openai, r, &u), 10.0));
        assert_eq!(u.billed(NativeVendor::Openai).output, 1_000_000);
        assert_eq!(u.billed(NativeVendor::Openai).reasoning, 0);
    }

    #[test]
    fn unknown_model_is_unpriced() {
        assert_eq!(rates_for("mystery-1", &[]), None);
        // Display pricing knows the family; the native engine does not.
        assert_eq!(rates_for("claude-opus-5-5-fast", &[]), None);
        assert_eq!(rates_for("grok-4-codex", &[]), None);
    }

    #[test]
    fn custom_price_wins() {
        let p = vec![ModelPrice {
            model_id: "grok-4.7".into(),
            input: Some(1.0),
            ..Default::default()
        }];
        assert_eq!(rates_for("grok-4.7", &p).unwrap().rates.0, 1.0);
    }

    #[test]
    fn rates_for_store_reads_the_saved_prices() {
        let (_d, store) = test_store();
        let p = vec![ModelPrice {
            model_id: "gpt-6.2-sol".into(),
            output: Some(12.0),
            ..Default::default()
        }];
        store
            .put_kv(
                fondation_store::usage::MODEL_PRICES_KEY,
                &serde_json::to_value(&p).unwrap(),
                1,
            )
            .unwrap();
        assert_eq!(
            rates_for_store("gpt-6.2-sol", &store).unwrap().rates.1,
            12.0
        );
        assert_eq!(rates_for_store("mystery-1", &store), None);
    }

    #[test]
    fn usd_to_micro_rounds_up_and_ignores_garbage() {
        assert_eq!(usd_to_micro(1.25), 1_250_000);
        assert_eq!(usd_to_micro(0.65), 650_000);
        assert_eq!(usd_to_micro(0.000_000_1), 1);
        assert_eq!(usd_to_micro(-1.0), 0);
        assert_eq!(usd_to_micro(f64::NAN), 0);
        assert_eq!(usd_to_micro(f64::INFINITY), u64::MAX);
    }

    #[test]
    fn ledger_accumulates_per_bot_and_day() {
        let (_d, store) = test_store();
        let ledger = CostLedger::new(store.clone());
        let u = Usage {
            input: 10,
            output: 5,
            ..Default::default()
        };
        ledger.add("bot_a", "2026-12-15", &u, 1.25, 1);
        let d = ledger.add("bot_a", "2026-12-15", &u, 2.0, 2);
        assert_eq!(d.micro_usd, 3_250_000);
        assert!(close(d.usd(), 3.25));
        assert_eq!((d.requests, d.input_tokens, d.output_tokens), (2, 20, 10));
        assert_eq!(d.day, "2026-12-15");
        assert_eq!(ledger.get("bot_a", "2026-12-16").micro_usd, 0);
        assert_eq!(ledger.get("bot_a", "2026-12-16").day, "2026-12-16");
        assert_eq!(ledger.get("bot_b", "2026-12-15").micro_usd, 0);
        // Persisted under the documented key, read back by a fresh ledger.
        assert!(
            store
                .get_kv(&cost_key("bot_a", "2026-12-15"))
                .unwrap()
                .is_some()
        );
        assert_eq!(CostLedger::new(store).get("bot_a", "2026-12-15"), d);
    }

    #[test]
    fn ledger_sums_many_small_requests_exactly() {
        let (_d, store) = test_store();
        let ledger = CostLedger::new(store);
        let mut d = DayCost::default();
        for i in 0..1000 {
            d = ledger.add("bot_a", "2026-12-15", &Usage::default(), 0.001, i);
        }
        assert_eq!(d.micro_usd, 1_000_000);
        assert_eq!(d.requests, 1000);
    }

    #[test]
    fn cap_in_cents() {
        let d = DayCost {
            micro_usd: 4_990_000,
            ..Default::default()
        };
        assert!(!d.cap_reached(500));
        let d = DayCost {
            micro_usd: 5_000_000,
            ..Default::default()
        };
        assert!(d.cap_reached(500));
        assert_eq!(limit_cents(5.0), 500);
        assert_eq!(limit_cents(12.34), 1234);
        assert_eq!(limit_cents(-3.0), 0);
    }

    #[test]
    fn cost_key_format() {
        assert_eq!(
            cost_key("bot_a", "2026-12-15"),
            "bots.cost.bot_a.2026-12-15"
        );
    }

    #[test]
    fn local_day_is_a_civil_day() {
        let d = local_day(1_765_843_200_000);
        assert_eq!(d.len(), 10);
        assert!(d.starts_with("2025-12-1"), "{d}");
    }

    #[test]
    fn spend_lists_native_bots_only() {
        let (_d, store) = test_store();
        let ledger = CostLedger::new(store);
        let provider = crate::test_support::test_bot("bot_p", "t1");
        let mut native = crate::test_support::test_bot("bot_n", "t2");
        native.name = "Native".into();
        native.engine = BotEngine::Native {
            vendor: NativeVendor::Xai,
            model: "grok-4.7".into(),
            secret_id: "BOT_XAI_API_KEY".into(),
        };
        let now = 1_765_843_200_000;
        ledger.add(
            "bot_n",
            &local_day(now),
            &Usage {
                input: 3,
                ..Default::default()
            },
            0.5,
            now,
        );
        let spend = native_bot_spend(&ledger, &[provider, native], now);
        assert_eq!(spend.len(), 1);
        let s = &spend[0];
        assert_eq!(
            (s.bot_id.as_str(), s.bot_name.as_str()),
            ("bot_n", "Native")
        );
        assert_eq!(s.limit_usd, 5.0);
        assert_eq!(s.limit_cents, 500);
        assert_eq!(s.today.micro_usd, 500_000);
        assert_eq!(s.today.day, local_day(now));
    }
}
