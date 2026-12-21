//! Cost of one native model request and the per-bot, per-day cost ledger.
//!
//! Prices come only from `native_model_price_with` (exact ids of the native catalog, plus the
//! user's exact overrides): a model without a price refuses the turn. The ledger keeps integer
//! micro-dollars (1 USD = 1 000 000), never a running `f64`; the bot's cap is in cents.
//!
//! The ledger fails closed: a day it cannot read counts as "cap reached", and a value it cannot
//! parse is never overwritten. Each increment is one SQLite transaction
//! (`FondationStore::update_kv`), so several ledgers on one database never lose an update.

#[allow(unused_imports)]
use crate::BotTables;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use chrono::{Local, TimeZone};
use fondation_store::{FondationStore, StoreError};
use fondation_usage::scan::{
    LongContextTier, ModelPrice, local_day_from_ms, native_model_price_with,
};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

use crate::model::{Bot, BotEngine, NativeVendor};

/// Input, output, cache read, cache write, in USD per million tokens.
pub type Rates = (f64, f64, f64, f64);

/// Rates of one native model, with its long prompt tier.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ModelRates {
    pub rates: Rates,
    /// Higher prices for a request whose prompt (input plus cache read and write) passes the
    /// tier's threshold (Haiku 5.5, GPT-6, Grok). `None`: one price at any size.
    pub long_context: Option<LongContextTier>,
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

/// Tokens as billed by the vendor (see [`Usage::billed`]): the only usage the ledger takes, so
/// raw usage (OpenAI reasoning counted twice) cannot reach it.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct BilledUsage(Usage);

impl BilledUsage {
    /// The billed tokens; `reasoning` is always 0 here.
    pub fn tokens(&self) -> &Usage {
        &self.0
    }
}

impl Usage {
    /// Tokens as billed: for xAI, reasoning folded into output; for OpenAI and Anthropic,
    /// reasoning dropped (already in output).
    pub fn billed(self, vendor: NativeVendor) -> BilledUsage {
        let output = match vendor {
            NativeVendor::Xai => self.output.saturating_add(self.reasoning),
            NativeVendor::Anthropic | NativeVendor::Openai => self.output,
        };
        BilledUsage(Usage {
            output,
            reasoning: 0,
            ..self
        })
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
        long_context: p.long_context,
    })
}

/// Cost in USD of one request, as the vendor bills it: when the request's prompt passes the
/// model's long tier, the tier's multipliers apply to the whole request.
pub fn request_cost_usd(vendor: NativeVendor, rates: ModelRates, usage: &Usage) -> f64 {
    cost_usd(vendor, rates, usage, false)
}

// Output estimates. The vendor bills output tokens we cannot always count; three cases, three
// values, each chosen for what is known at that point:
//
// - 0 for a request cut by a cancel (`agent_loop::bill_cancelled`, plan Task 9). A Stop usually
//   lands while the model is still reading the prompt or early in its answer; counting the
//   full output would charge a stopped turn far more than its usual bill. The prompt is still
//   billed, at the long tier, so stops cannot dodge the cap.
// - min(max_tokens, 4096) for a request lost after it went out (`ModelError::MaybeBilled`)
//   and for the check before each request (`agent_loop::estimated_output_tokens`). The vendor
//   may have produced a whole answer, so some output is counted, but 4 096 is a typical long
//   tool-use reply: the pre-check must not refuse a request that a real reply would fit, and a
//   lost reply should cost about what a real one does.
// - max_tokens (16 000) for a reply whose `usage` lacks a count (`client_common::
//   estimated_usage`). The reply arrived and was billed, but its size is unknown: the highest
//   output it could have is charged, so a reply without usage is never billed under its cost.

/// Cost in USD of a request whose prompt size is only estimated (cut by a cancel, or lost after
/// it went out): the long tier always applies, so an estimated prompt is never billed under its
/// tier. The token counts are the caller's estimate: a cancelled request counts no output
/// (plan Task 9), so the total can still be under what the vendor bills.
pub fn estimated_request_cost_usd(vendor: NativeVendor, rates: ModelRates, usage: &Usage) -> f64 {
    cost_usd(vendor, rates, usage, true)
}

fn cost_usd(vendor: NativeVendor, rates: ModelRates, usage: &Usage, assume_long: bool) -> f64 {
    let billed = usage.billed(vendor);
    let u = billed.tokens();
    let (i, o, cr, cw) = rates.rates;
    let (mi, mo, mcr, mcw) = match rates.long_context {
        Some(t) if assume_long || t.applies(u.prompt_tokens()) => t.multipliers(),
        _ => (1.0, 1.0, 1.0, 1.0),
    };
    (u.input as f64 * i * mi
        + u.output as f64 * o * mo
        + u.cache_read as f64 * cr * mcr
        + u.cache_write as f64 * cw * mcw)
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

/// Highest daily cost cap, in dollars: the apps' field goes from $1 to $1000 (0 stops all
/// spend), and the API refuses more.
pub const MAX_COST_USD_PER_DAY: f64 = 1000.0;

/// A bot's cap in whole cents (P2 granularity), from the USD value of `BotLimits`, rounded to the
/// nearest cent (5.004 gives 500). Zero, negative, NaN or infinite gives 0: every request is
/// refused. Above [`MAX_COST_USD_PER_DAY`] (a bot stored before the API checked it) the cap is
/// that maximum, so a huge value never saturates into "no cap".
pub fn limit_cents(max_cost_usd_per_day: f64) -> u64 {
    if !max_cost_usd_per_day.is_finite() || max_cost_usd_per_day <= 0.0 {
        return 0;
    }
    (max_cost_usd_per_day.min(MAX_COST_USD_PER_DAY) * 100.0).round() as u64
}

/// Spend of one bot on one local day. A stored day without `microUsd` does not parse (the
/// ledger reads it as unreadable, never as 0); the other counters default to 0.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DayCost {
    #[serde(default)]
    pub day: String,
    /// Cost in micro-dollars (integer, summed exactly). Required.
    pub micro_usd: u64,
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default)]
    pub cache_read_tokens: u64,
    #[serde(default)]
    pub cache_write_tokens: u64,
    #[serde(default)]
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

    /// Sum of two amounts, every counter saturating; the day is `self`'s.
    fn plus(&self, other: &DayCost) -> DayCost {
        DayCost {
            day: self.day.clone(),
            micro_usd: self.micro_usd.saturating_add(other.micro_usd),
            input_tokens: self.input_tokens.saturating_add(other.input_tokens),
            output_tokens: self.output_tokens.saturating_add(other.output_tokens),
            cache_read_tokens: self
                .cache_read_tokens
                .saturating_add(other.cache_read_tokens),
            cache_write_tokens: self
                .cache_write_tokens
                .saturating_add(other.cache_write_tokens),
            requests: self.requests.saturating_add(other.requests),
        }
    }
}

/// Why the ledger cannot vouch for a day. Either way the turn stops: the cap counts as reached.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum CostError {
    /// The stored day could not be read or parsed (it is left as is).
    #[error("cost ledger unreadable")]
    Unreadable,
    /// The new total could not be written; it is kept in memory and written with the next one.
    #[error("cost ledger write failed: {0}")]
    Write(String),
}

impl CostError {
    /// Report line of the stopped turn ("Limit reached: daily cost (...)").
    pub fn limit_report(&self) -> &'static str {
        match self {
            CostError::Unreadable => "Limit reached: daily cost (unreadable ledger)",
            CostError::Write(_) => "Limit reached: daily cost (ledger write failed)",
        }
    }
}

/// Error inside the ledger transaction.
enum TxError {
    Corrupt,
    Store(StoreError),
}

impl From<StoreError> for TxError {
    fn from(e: StoreError) -> Self {
        TxError::Store(e)
    }
}

impl From<TxError> for CostError {
    fn from(e: TxError) -> Self {
        match e {
            TxError::Corrupt | TxError::Store(StoreError::Json(_)) => CostError::Unreadable,
            TxError::Store(e) => CostError::Write(e.to_string()),
        }
    }
}

/// Key of a bot's day in `kv_settings`.
pub fn cost_key(bot_id: &str, day: &str) -> String {
    format!("bots.cost.{bot_id}.{day}")
}

/// Local civil day ("AAAA-MM-JJ") of the Mac at `now_ms` (its zone's offset at that instant).
pub fn local_day(now_ms: i64) -> String {
    local_day_in(&Local, now_ms)
}

/// Civil day at `now_ms` in the zone `tz`, with the offset in force at that instant.
pub fn local_day_in<Tz: TimeZone>(tz: &Tz, now_ms: i64) -> String {
    let offset_min = tz
        .timestamp_millis_opt(now_ms)
        .single()
        .map(|d| d.fixed_offset().offset().local_minus_utc() / 60)
        .unwrap_or(0);
    local_day_from_ms(now_ms, offset_min)
}

const DAY_MS: i64 = 86_400_000;

/// First instant (ms) of the Mac's next local civil day after `now_ms`: when today's spend
/// starts again from 0. Follows daylight saving (a day can last 23 or 25 hours).
pub fn next_local_midnight_ms(now_ms: i64) -> i64 {
    next_local_midnight_in(&Local, now_ms)
}

/// [`next_local_midnight_ms`] in the zone `tz`. A zone whose clocks jump forward at midnight
/// has no 00:00 that day: the day starts at its first local time that exists.
pub fn next_local_midnight_in<Tz: TimeZone>(tz: &Tz, now_ms: i64) -> i64 {
    let Some(next_day) = tz
        .timestamp_millis_opt(now_ms)
        .single()
        .and_then(|now| now.date_naive().succ_opt())
    else {
        return now_ms.saturating_add(DAY_MS);
    };
    let midnight = next_day.and_time(chrono::NaiveTime::MIN);
    (0..=24 * 4)
        .map(|q| midnight + chrono::TimeDelta::minutes(15 * q))
        .find_map(|t| tz.from_local_datetime(&t).earliest())
        .map_or(now_ms.saturating_add(DAY_MS), |d| d.timestamp_millis())
}

/// Per-bot, per-day cost ledger in `kv_settings` (`bots.cost.<bot_id>.<day>`).
///
/// Each `add` is one `BEGIN IMMEDIATE` transaction (read, add, write), so any number of ledgers
/// on the same database stay exact. An amount whose write failed stays in this ledger's memory
/// (`pending`): `get` adds it, so the cap still applies in this process, and the next `add`
/// writes it. Build one ledger per daemon so that memory is shared by every turn.
pub struct CostLedger {
    store: Arc<FondationStore>,
    /// Amounts not yet written, by kv key.
    pending: Mutex<HashMap<String, DayCost>>,
    /// Bots deleted in this process (read and written under the `pending` lock): a turn still
    /// running for one of them writes nothing more. Bot ids are never reused (`bot_<uuid v7>`).
    forgotten: Mutex<HashSet<String>>,
}

impl CostLedger {
    pub fn new(store: Arc<FondationStore>) -> Self {
        Self {
            store,
            pending: Mutex::new(HashMap::new()),
            forgotten: Mutex::new(HashSet::new()),
        }
    }

    /// The day's total (stored plus not yet written). `Err` when the stored day cannot be read:
    /// the caller treats the cap as reached.
    pub fn get(&self, bot_id: &str, day: &str) -> Result<DayCost, CostError> {
        let key = cost_key(bot_id, day);
        let stored = match self.store.get_kv(&key) {
            Ok(None) => DayCost::default(),
            Ok(Some(v)) => serde_json::from_value::<DayCost>(v).map_err(|_| {
                tracing::warn!(bot_id, key = %key, "bot_cost_read_failed");
                CostError::Unreadable
            })?,
            Err(_) => {
                tracing::warn!(bot_id, key = %key, "bot_cost_read_failed");
                return Err(CostError::Unreadable);
            }
        };
        let mut d = match self.pending.lock().get(&key) {
            Some(p) => stored.plus(p),
            None => stored,
        };
        d.day = day.to_string();
        Ok(d)
    }

    /// Removes every day of `bot_id` (stored, unreadable or not yet written), at the bot's
    /// deletion, and refuses its later amounts: a turn still running cannot bring a row back.
    /// Another bot whose id starts the same is untouched (the key prefix ends with the dot).
    pub fn forget_bot(&self, bot_id: &str) {
        let prefix = format!("bots.cost.{bot_id}.");
        let mut pending = self.pending.lock();
        self.forgotten.lock().insert(bot_id.to_string());
        pending.retain(|key, _| !key.starts_with(&prefix));
        if self.store.delete_kv_prefix(&prefix).is_err() {
            tracing::warn!(bot_id, "bot_cost_purge_failed");
        }
    }

    /// Adds one request (`usd` rounded up to the micro-dollar) in one transaction and returns
    /// the new day total. On `Err` nothing is overwritten, the amount stays in memory and the
    /// caller stops the turn ([`CostError::limit_report`]).
    pub fn add(
        &self,
        bot_id: &str,
        day: &str,
        usage: &BilledUsage,
        usd: f64,
        now_ms: i64,
    ) -> Result<DayCost, CostError> {
        let key = cost_key(bot_id, day);
        let u = usage.tokens();
        let this = DayCost {
            day: day.to_string(),
            micro_usd: usd_to_micro(usd),
            input_tokens: u.input,
            output_tokens: u.output,
            cache_read_tokens: u.cache_read,
            cache_write_tokens: u.cache_write,
            requests: 1,
        };
        let mut pending = self.pending.lock();
        if self.forgotten.lock().contains(bot_id) {
            // The bot was deleted while this turn ran: nothing is kept for it.
            tracing::debug!(bot_id, "bot_cost_add_after_delete");
            return Ok(this);
        }
        let delta = match pending.get(&key) {
            Some(p) => p.plus(&this),
            None => this,
        };
        let written = self.store.update_kv(&key, now_ms, |cur| {
            let stored = match cur {
                None => DayCost::default(),
                Some(v) => serde_json::from_value::<DayCost>(v).map_err(|_| TxError::Corrupt)?,
            };
            let mut total = stored.plus(&delta);
            total.day = day.to_string();
            let v = serde_json::to_value(&total).map_err(StoreError::from)?;
            Ok::<_, TxError>((v, total))
        });
        match written {
            Ok(total) => {
                pending.remove(&key);
                Ok(total)
            }
            Err(e) => {
                let e = CostError::from(e);
                match e {
                    CostError::Unreadable => {
                        tracing::warn!(bot_id, key = %key, "bot_cost_read_failed")
                    }
                    CostError::Write(_) => {
                        tracing::warn!(bot_id, key = %key, "bot_cost_write_failed")
                    }
                }
                pending.insert(key, delta);
                Err(e)
            }
        }
    }
}

/// Today's spend of one native bot, for the usage limits page.
#[derive(Debug, Clone, PartialEq)]
pub struct BotSpend {
    pub bot_id: String,
    pub bot_name: String,
    /// Today's total; zero when `ledger_error` is set.
    pub today: DayCost,
    pub limit_usd: f64,
    pub limit_cents: u64,
    /// The day could not be read: shown as such (the bot's turns are refused).
    pub ledger_error: Option<CostError>,
}

/// Today's spend of every native bot (provider bots are left out).
pub fn native_bot_spend(ledger: &CostLedger, bots: &[Bot], now_ms: i64) -> Vec<BotSpend> {
    let day = local_day(now_ms);
    bots.iter()
        .filter(|b| matches!(b.engine, BotEngine::Native { .. }))
        .map(|b| {
            let (today, ledger_error) = match ledger.get(&b.id, &day) {
                Ok(d) => (d, None),
                Err(e) => (
                    DayCost {
                        day: day.clone(),
                        ..DayCost::default()
                    },
                    Some(e),
                ),
            };
            BotSpend {
                bot_id: b.id.clone(),
                bot_name: b.name.clone(),
                today,
                limit_usd: b.limits.max_cost_usd_per_day,
                limit_cents: limit_cents(b.limits.max_cost_usd_per_day),
                ledger_error,
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_usage::scan::load_model_prices;

    /// [`rates_for`] with the price rows saved in the store (`usage.model_prices`).
    fn rates_for_store(model: &str, store: &FondationStore) -> Option<ModelRates> {
        rates_for(model, &load_model_prices(store))
    }

    #[test]
    fn limit_cents_never_turns_into_no_cap() {
        for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, -1.0, 0.0] {
            assert_eq!(limit_cents(bad), 0, "{bad}");
        }
        // A huge stored cap is the highest cap, not a saturated "unlimited".
        for huge in [1e300, f64::MAX, 1_000.01, 1e20] {
            assert_eq!(limit_cents(huge), 100_000, "{huge}");
        }
        assert_eq!(limit_cents(1_000.0), 100_000);
        assert_eq!(limit_cents(5.0), 500);
        assert_eq!(limit_cents(0.01), 1);
        let spent_max = DayCost {
            micro_usd: 1_000_000_000,
            ..DayCost::default()
        };
        assert!(spent_max.cap_reached(limit_cents(1e300)));
    }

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
        // Opus 5.6 is priced like Opus 5.5.
        let r = rates_for("claude-opus-5-6", &[]).unwrap();
        let usd = request_cost_usd(NativeVendor::Anthropic, r, &u);
        assert!(close(usd, 4.0 + 2.0 + 0.4 + 1.0), "{usd}");
        assert_eq!(r.long_context, None);
    }

    #[test]
    fn xai_long_context_doubles() {
        let r = rates_for("grok-4.7", &[]).unwrap();
        assert!(
            r.long_context
                .is_some_and(|t| !t.applies(199_999) && t.applies(200_000))
        );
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

    /// Haiku 5.5: a prompt over 100 000 tokens (cache included) pays 5 times every price.
    #[test]
    fn haiku_5_5_tier_starts_just_above_100k() {
        let r = rates_for("claude-haiku-5-5", &[]).unwrap();
        let below = Usage {
            input: 60_000,
            cache_read: 40_000,
            output: 1_000,
            ..Default::default()
        };
        let above = Usage {
            input: 60_001,
            ..below
        };
        let b = request_cost_usd(NativeVendor::Anthropic, r, &below);
        let a = request_cost_usd(NativeVendor::Anthropic, r, &above);
        // 60 000 x 0.10 + 40 000 x 0.01 + 1 000 x 0.50, per million.
        assert!(close(b, 0.006 + 0.0004 + 0.0005), "{b}");
        // 60 001 x 0.50 + 40 000 x 0.05 + 1 000 x 2.50, per million.
        assert!(close(a, 0.0300005 + 0.002 + 0.0025), "{a}");
        assert_eq!(usd_to_micro(b), 6_900);
        assert_eq!(usd_to_micro(a), 34_501);
        let write = Usage {
            input: 1,
            cache_write: 100_000,
            ..Default::default()
        };
        // 100 001 prompt tokens: the 5-minute write costs 0.625 per million.
        let w = request_cost_usd(NativeVendor::Anthropic, r, &write);
        assert!(close(w, 0.0000005 + 0.0625), "{w}");
    }

    /// GPT-6: above 272 000 prompt tokens, input and cache x2, output x1.5.
    #[test]
    fn gpt_6_tier_starts_just_above_272k() {
        for (model, input_rate, cached_rate, output_rate) in [
            ("gpt-6.2-sol", 2.0, 0.1, 10.0),
            ("gpt-6.3-astra", 8.0, 0.4, 40.0),
            ("gpt-6.1-terra", 1.0, 0.05, 5.0),
        ] {
            let r = rates_for(model, &[]).unwrap();
            let below = Usage {
                input: 172_000,
                cache_read: 100_000,
                output: 10_000,
                ..Default::default()
            };
            let above = Usage {
                input: 172_001,
                ..below
            };
            let base = |u: &Usage, mi: f64, mo: f64| {
                (u.input as f64 * input_rate * mi
                    + u.cache_read as f64 * cached_rate * mi
                    + u.output as f64 * output_rate * mo)
                    / 1_000_000.0
            };
            let b = request_cost_usd(NativeVendor::Openai, r, &below);
            let a = request_cost_usd(NativeVendor::Openai, r, &above);
            assert!(close(b, base(&below, 1.0, 1.0)), "{model} {b}");
            assert!(close(a, base(&above, 2.0, 1.5)), "{model} {a}");
        }
    }

    /// Grok: from 200 000 prompt tokens, every price doubles (cache and output included).
    #[test]
    fn grok_tier_starts_at_200k() {
        let r = rates_for("grok-4.3", &[]).unwrap();
        let below = Usage {
            input: 150_000,
            cache_read: 49_999,
            output: 1_000,
            ..Default::default()
        };
        let at = Usage {
            cache_read: 50_000,
            ..below
        };
        let b = request_cost_usd(NativeVendor::Xai, r, &below);
        let a = request_cost_usd(NativeVendor::Xai, r, &at);
        assert!(
            close(b, (150_000.0 * 1.25 + 49_999.0 * 0.2 + 1_000.0 * 2.5) / 1e6),
            "{b}"
        );
        assert!(
            close(
                a,
                2.0 * (150_000.0 * 1.25 + 50_000.0 * 0.2 + 1_000.0 * 2.5) / 1e6
            ),
            "{a}"
        );
    }

    /// An estimated prompt (cut request) is billed at the long tier whatever its size.
    #[test]
    fn estimates_assume_the_long_tier() {
        let r = rates_for("claude-haiku-5-5", &[]).unwrap();
        let u = Usage {
            input: 10_000,
            ..Default::default()
        };
        assert!(close(
            request_cost_usd(NativeVendor::Anthropic, r, &u),
            0.001
        ));
        assert!(close(
            estimated_request_cost_usd(NativeVendor::Anthropic, r, &u),
            0.005
        ));
        // A model without a tier keeps its one price.
        let r = rates_for("claude-opus-5-5", &[]).unwrap();
        assert!(close(
            estimated_request_cost_usd(NativeVendor::Anthropic, r, &u),
            0.04
        ));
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
        assert_eq!(u.billed(NativeVendor::Xai).tokens().output, 2_000_000);
        // OpenAI and Anthropic already count reasoning in the output tokens.
        let r = rates_for("gpt-6.2-sol", &[]).unwrap();
        assert!(close(request_cost_usd(NativeVendor::Openai, r, &u), 10.0));
        assert_eq!(u.billed(NativeVendor::Openai).tokens().output, 1_000_000);
        assert_eq!(u.billed(NativeVendor::Openai).tokens().reasoning, 0);
    }

    #[test]
    fn unknown_model_is_unpriced() {
        assert_eq!(rates_for("mystery-1", &[]), None);
        // Display pricing knows the family; the native engine does not.
        assert_eq!(rates_for("claude-opus-5-5-fast", &[]), None);
        // No `-fast` row for Opus 5.6 (Fast mode only on Google Cloud), no prefix match either.
        assert_eq!(rates_for("claude-opus-5-6-fast", &[]), None);
        assert_eq!(rates_for("claude-opus-5-60", &[]), None);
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
                fondation_usage::scan::MODEL_PRICES_KEY,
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

    fn billed(input: u64, output: u64) -> BilledUsage {
        Usage {
            input,
            output,
            ..Default::default()
        }
        .billed(NativeVendor::Anthropic)
    }

    #[test]
    fn ledger_accumulates_per_bot_and_day() {
        let (_d, store) = test_store();
        let ledger = CostLedger::new(store.clone());
        let u = billed(10, 5);
        ledger.add("bot_a", "2026-12-15", &u, 1.25, 1).unwrap();
        let d = ledger.add("bot_a", "2026-12-15", &u, 2.0, 2).unwrap();
        assert_eq!(d.micro_usd, 3_250_000);
        assert!(close(d.usd(), 3.25));
        assert_eq!((d.requests, d.input_tokens, d.output_tokens), (2, 20, 10));
        assert_eq!(d.day, "2026-12-15");
        let next = ledger.get("bot_a", "2026-12-16").unwrap();
        assert_eq!((next.micro_usd, next.day.as_str()), (0, "2026-12-16"));
        assert_eq!(ledger.get("bot_b", "2026-12-15").unwrap().micro_usd, 0);
        // Persisted under the documented key, read back by a fresh ledger.
        assert!(
            store
                .get_kv(&cost_key("bot_a", "2026-12-15"))
                .unwrap()
                .is_some()
        );
        assert_eq!(
            CostLedger::new(store).get("bot_a", "2026-12-15").unwrap(),
            d
        );
    }

    #[test]
    fn ledger_sums_many_small_requests_exactly() {
        let (_d, store) = test_store();
        let ledger = CostLedger::new(store);
        let mut d = DayCost::default();
        for i in 0..1000 {
            d = ledger
                .add("bot_a", "2026-12-15", &billed(0, 0), 0.001, i)
                .unwrap();
        }
        assert_eq!(d.micro_usd, 1_000_000);
        assert_eq!(d.requests, 1000);
    }

    #[test]
    fn two_ledgers_in_parallel_lose_nothing() {
        let (_d, store) = test_store();
        let ledgers = [
            Arc::new(CostLedger::new(store.clone())),
            Arc::new(CostLedger::new(store.clone())),
        ];
        let threads: Vec<_> = (0..8)
            .map(|t| {
                let l = ledgers[t % 2].clone();
                std::thread::spawn(move || {
                    for i in 0..100 {
                        l.add("bot_a", "2026-12-15", &billed(1, 1), 0.01, i)
                            .unwrap();
                    }
                })
            })
            .collect();
        for t in threads {
            t.join().unwrap();
        }
        let d = CostLedger::new(store).get("bot_a", "2026-12-15").unwrap();
        assert_eq!(d.micro_usd, 8_000_000);
        assert_eq!(
            (d.requests, d.input_tokens, d.output_tokens),
            (800, 800, 800)
        );
    }

    fn raw_db(dir: &tempfile::TempDir) -> rusqlite::Connection {
        let c = rusqlite::Connection::open(dir.path().join("state.sqlite")).unwrap();
        c.busy_timeout(std::time::Duration::from_secs(5)).unwrap();
        c
    }

    #[test]
    fn corrupt_value_fails_closed_and_is_never_overwritten() {
        let (dir, store) = test_store();
        let ledger = CostLedger::new(store.clone());
        let key = cost_key("bot_a", "2026-12-15");
        // Valid JSON of another shape.
        store.put_kv(&key, &serde_json::json!("junk"), 1).unwrap();
        assert_eq!(
            ledger.get("bot_a", "2026-12-15"),
            Err(CostError::Unreadable)
        );
        assert_eq!(
            ledger.add("bot_a", "2026-12-15", &billed(1, 1), 0.5, 2),
            Err(CostError::Unreadable)
        );
        assert_eq!(store.get_kv(&key).unwrap(), Some(serde_json::json!("junk")));
        // Text that is not JSON at all.
        raw_db(&dir)
            .execute(
                "UPDATE kv_settings SET json = 'not json{' WHERE key = ?1",
                [format!("kv:{key}")],
            )
            .unwrap();
        assert_eq!(
            ledger.get("bot_a", "2026-12-15"),
            Err(CostError::Unreadable)
        );
        assert_eq!(
            ledger.add("bot_a", "2026-12-15", &billed(1, 1), 0.5, 3),
            Err(CostError::Unreadable)
        );
        let raw: String = raw_db(&dir)
            .query_row(
                "SELECT json FROM kv_settings WHERE key = ?1",
                [format!("kv:{key}")],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(raw, "not json{");
        // Another day and another bot are not affected.
        assert_eq!(ledger.get("bot_a", "2026-12-16").unwrap().micro_usd, 0);
        assert_eq!(
            CostError::Unreadable.limit_report(),
            "Limit reached: daily cost (unreadable ledger)"
        );
    }

    #[test]
    fn value_without_the_amount_is_unreadable() {
        let (_d, store) = test_store();
        let ledger = CostLedger::new(store.clone());
        let key = cost_key("bot_a", "2026-12-15");
        for v in [
            serde_json::json!({}),
            serde_json::json!({"requests": 3}),
            serde_json::json!({"microUsd": null}),
            serde_json::json!({"microUsd": -1}),
        ] {
            store.put_kv(&key, &v, 1).unwrap();
            assert_eq!(
                ledger.get("bot_a", "2026-12-15"),
                Err(CostError::Unreadable),
                "{v}"
            );
            assert_eq!(
                ledger.add("bot_a", "2026-12-15", &billed(1, 1), 0.5, 2),
                Err(CostError::Unreadable),
                "{v}"
            );
            assert_eq!(store.get_kv(&key).unwrap(), Some(v));
        }
        // The amount alone is enough: the other counters default to 0.
        store
            .put_kv(&key, &serde_json::json!({"microUsd": 7}), 3)
            .unwrap();
        let fresh = CostLedger::new(store);
        let d = fresh.get("bot_a", "2026-12-15").unwrap();
        assert_eq!((d.micro_usd, d.requests), (7, 0));
    }

    #[test]
    fn get_adds_pending_amounts_to_the_stored_day() {
        let (_d, store) = test_store();
        let ledger = CostLedger::new(store.clone());
        ledger
            .add("bot_a", "2026-12-15", &billed(2, 1), 1.0, 1)
            .unwrap();
        ledger.pending.lock().insert(
            cost_key("bot_a", "2026-12-15"),
            DayCost {
                micro_usd: 250_000,
                input_tokens: 5,
                requests: 1,
                ..DayCost::default()
            },
        );
        let d = ledger.get("bot_a", "2026-12-15").unwrap();
        assert_eq!((d.micro_usd, d.input_tokens, d.requests), (1_250_000, 7, 2));
        assert_eq!(d.day, "2026-12-15");
        // Only this bot and day carry the pending amount.
        assert_eq!(ledger.get("bot_a", "2026-12-16").unwrap().micro_usd, 0);
        assert_eq!(ledger.get("bot_b", "2026-12-15").unwrap().micro_usd, 0);
        // Another ledger sees only what was written.
        assert_eq!(
            CostLedger::new(store)
                .get("bot_a", "2026-12-15")
                .unwrap()
                .micro_usd,
            1_000_000
        );
    }

    #[test]
    fn failed_writes_keep_the_total_in_memory() {
        let (dir, store) = test_store();
        let ledger = CostLedger::new(store.clone());
        ledger
            .add("bot_a", "2026-12-15", &billed(1, 0), 1.0, 1)
            .unwrap();
        let db = raw_db(&dir);
        db.execute_batch(
            "CREATE TRIGGER no_cost_insert BEFORE INSERT ON kv_settings
               WHEN NEW.key LIKE 'kv:bots.cost.%' BEGIN SELECT RAISE(ABORT, 'disk full'); END;
             CREATE TRIGGER no_cost_update BEFORE UPDATE ON kv_settings
               WHEN NEW.key LIKE 'kv:bots.cost.%' BEGIN SELECT RAISE(ABORT, 'disk full'); END;",
        )
        .unwrap();
        for i in 0..3 {
            let r = ledger.add("bot_a", "2026-12-15", &billed(1, 0), 1.0, 10 + i);
            assert!(matches!(r, Err(CostError::Write(_))), "{r:?}");
        }
        // The cap still sees all four requests in this process.
        let d = ledger.get("bot_a", "2026-12-15").unwrap();
        assert_eq!((d.micro_usd, d.requests, d.input_tokens), (4_000_000, 4, 4));
        assert!(d.cap_reached(400));
        // Once the disk is back, the pending amount is written with the next request.
        db.execute_batch("DROP TRIGGER no_cost_insert; DROP TRIGGER no_cost_update;")
            .unwrap();
        let d = ledger
            .add("bot_a", "2026-12-15", &billed(1, 0), 1.0, 20)
            .unwrap();
        assert_eq!((d.micro_usd, d.requests), (5_000_000, 5));
        let fresh = CostLedger::new(store).get("bot_a", "2026-12-15").unwrap();
        assert_eq!(fresh, d);
        assert_eq!(ledger.get("bot_a", "2026-12-15").unwrap(), d);
        assert_eq!(
            CostError::Write("x".into()).limit_report(),
            "Limit reached: daily cost (ledger write failed)"
        );
    }

    #[test]
    fn ledger_saturates_near_the_top() {
        let (_d, store) = test_store();
        let ledger = CostLedger::new(store);
        ledger
            .add(
                "bot_a",
                "2026-12-15",
                &billed(u64::MAX, 0),
                f64::INFINITY,
                1,
            )
            .unwrap();
        let d = ledger
            .add("bot_a", "2026-12-15", &billed(5, 0), 1.0, 2)
            .unwrap();
        assert_eq!((d.micro_usd, d.input_tokens), (u64::MAX, u64::MAX));
        assert!(d.cap_reached(u64::MAX));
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
    fn local_day_follows_the_offset_at_midnight() {
        let la_winter = chrono::FixedOffset::west_opt(8 * 3600).unwrap();
        let paris = chrono::FixedOffset::east_opt(3600).unwrap();
        // 2026-12-16 08:00 UTC is midnight in Los Angeles (UTC-8).
        assert_eq!(local_day_in(&la_winter, 1_797_407_999_000), "2026-12-15");
        assert_eq!(local_day_in(&la_winter, 1_797_408_000_000), "2026-12-16");
        // 2026-12-15 23:00 UTC is midnight in Paris (UTC+1).
        assert_eq!(local_day_in(&paris, 1_797_375_599_000), "2026-12-15");
        assert_eq!(local_day_in(&paris, 1_797_375_600_000), "2026-12-16");
    }

    /// Runs `dst_child` in a child process with `TZ=America/Los_Angeles`, so `chrono::Local`
    /// really follows the daylight saving change (the parent's zone is left alone).
    // Unix only: chrono::Local reads TZ there, not on Windows.
    #[cfg(unix)]
    #[test]
    fn local_day_follows_daylight_saving_in_los_angeles() {
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "engine_native::cost::tests::dst_child",
                "--nocapture",
                "--test-threads=1",
            ])
            .env("TZ", "America/Los_Angeles")
            .env("FONDATION_COST_DST_CHILD", "1")
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(out.status.success(), "{text}");
        assert!(text.contains("dst_child_checked"), "{text}");
    }

    #[test]
    fn dst_child() {
        if std::env::var("FONDATION_COST_DST_CHILD").is_err() {
            return;
        }
        // 2026-03-08: midnight is still PST (08:00 UTC); the next midnight is PDT (07:00 UTC).
        assert_eq!(local_day(1_772_956_799_000), "2026-03-07");
        assert_eq!(local_day(1_772_956_800_000), "2026-03-08");
        assert_eq!(local_day(1_773_039_599_000), "2026-03-08");
        assert_eq!(local_day(1_773_039_600_000), "2026-03-09");
        // Summer (PDT) and winter (PST) midnights.
        assert_eq!(local_day(1_782_889_199_000), "2026-06-30");
        assert_eq!(local_day(1_782_889_200_000), "2026-07-01");
        assert_eq!(local_day(1_797_407_999_000), "2026-12-15");
        assert_eq!(local_day(1_797_408_000_000), "2026-12-16");
        println!("dst_child_checked");
    }

    #[test]
    fn next_midnight_is_the_start_of_the_next_local_day() {
        let la_winter = chrono::FixedOffset::west_opt(8 * 3600).unwrap();
        // 2026-12-15 20:00 UTC is noon in Los Angeles; the next midnight is 08:00 UTC.
        assert_eq!(
            next_local_midnight_in(&la_winter, 1_797_364_800_000),
            1_797_408_000_000
        );
        // Exactly at midnight, the next one is a full day later.
        assert_eq!(
            next_local_midnight_in(&la_winter, 1_797_408_000_000),
            1_797_408_000_000 + 86_400_000
        );
    }

    /// A zone whose clocks jump from 00:00 to 01:00 on 2026-09-06 (UTC-4 to UTC-3): that day
    /// has no local midnight.
    #[derive(Clone, Copy)]
    struct NoMidnight;

    impl NoMidnight {
        fn jump_local() -> chrono::NaiveDateTime {
            chrono::NaiveDate::from_ymd_opt(2026, 9, 6)
                .unwrap()
                .and_time(chrono::NaiveTime::MIN)
        }
    }

    impl TimeZone for NoMidnight {
        type Offset = chrono::FixedOffset;
        fn from_offset(_: &chrono::FixedOffset) -> Self {
            NoMidnight
        }
        fn offset_from_local_date(
            &self,
            _: &chrono::NaiveDate,
        ) -> chrono::LocalResult<chrono::FixedOffset> {
            chrono::LocalResult::None
        }
        fn offset_from_local_datetime(
            &self,
            local: &chrono::NaiveDateTime,
        ) -> chrono::LocalResult<chrono::FixedOffset> {
            let jump = Self::jump_local();
            if *local < jump {
                chrono::LocalResult::Single(chrono::FixedOffset::west_opt(4 * 3600).unwrap())
            } else if *local < jump + chrono::TimeDelta::hours(1) {
                chrono::LocalResult::None
            } else {
                chrono::LocalResult::Single(chrono::FixedOffset::west_opt(3 * 3600).unwrap())
            }
        }
        fn offset_from_utc_date(&self, _: &chrono::NaiveDate) -> chrono::FixedOffset {
            chrono::FixedOffset::west_opt(4 * 3600).unwrap()
        }
        fn offset_from_utc_datetime(&self, utc: &chrono::NaiveDateTime) -> chrono::FixedOffset {
            // The jump is 2026-09-06 04:00 UTC.
            if *utc < Self::jump_local() + chrono::TimeDelta::hours(4) {
                chrono::FixedOffset::west_opt(4 * 3600).unwrap()
            } else {
                chrono::FixedOffset::west_opt(3 * 3600).unwrap()
            }
        }
    }

    #[test]
    fn a_day_without_midnight_starts_at_its_first_local_time() {
        // 2026-09-05 12:00 local (16:00 UTC): the next day starts at 01:00 local, 04:00 UTC.
        assert_eq!(
            next_local_midnight_in(&NoMidnight, 1_788_624_000_000),
            1_788_667_200_000
        );
        assert_eq!(
            local_day_in(&NoMidnight, 1_788_667_200_000 - 1),
            "2026-09-05"
        );
        assert_eq!(local_day_in(&NoMidnight, 1_788_667_200_000), "2026-09-06");
    }

    /// Runs `midnight_child` in a child process per zone (`TZ`), so `chrono::Local` follows the
    /// zone's daylight saving changes (the parent's zone is left alone). Santiago changes its
    /// clocks at midnight.
    // Unix only: chrono::Local reads TZ there, not on Windows.
    #[cfg(unix)]
    #[test]
    fn next_midnight_follows_daylight_saving() {
        for tz in ["America/Los_Angeles", "America/Santiago", "Europe/Paris"] {
            let out = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "engine_native::cost::tests::midnight_child",
                    "--nocapture",
                    "--test-threads=1",
                ])
                .env("TZ", tz)
                .env("FONDATION_COST_MIDNIGHT_CHILD", tz)
                .output()
                .unwrap();
            let text = String::from_utf8_lossy(&out.stdout);
            assert!(out.status.success(), "{tz}: {text}");
            assert!(text.contains("midnight_child_checked"), "{tz}: {text}");
        }
    }

    #[test]
    fn midnight_child() {
        let Ok(tz) = std::env::var("FONDATION_COST_MIDNIGHT_CHILD") else {
            return;
        };
        if tz == "America/Los_Angeles" {
            // 2026-03-08 is 23 hours long, 2026-11-01 is 25 hours long.
            assert_eq!(next_local_midnight_ms(1_772_956_800_000), 1_773_039_600_000);
            assert_eq!(next_local_midnight_ms(1_793_516_400_000), 1_793_606_400_000);
        }
        // Every hour of 2026: the next midnight is the first instant of the next local day.
        let start = 1_767_225_600_000_i64; // 2026-01-01 00:00 UTC
        for h in 0..(366 * 24) {
            let now = start + h * 3_600_000;
            let m = next_local_midnight_ms(now);
            assert!(m > now && m - now <= 25 * 3_600_000, "{now} -> {m}");
            assert_eq!(local_day(m - 1), local_day(now), "{now} -> {m}");
            assert_ne!(local_day(m), local_day(now), "{now} -> {m}");
        }
        println!("midnight_child_checked");
    }

    /// Review T13 m3, m4: deleting a bot removes even a row whose JSON does not parse, and a
    /// turn still running for it writes nothing afterwards.
    #[test]
    fn forgotten_bot_leaves_no_row_behind() {
        let (_d, store) = test_store();
        let ledger = CostLedger::new(store.clone());
        store
            .with_bot_tables(|tx| {
                tx.execute(
                    "INSERT INTO kv_settings(key, json, updated_at) VALUES(?1, '{not json', 1)",
                    [format!("kv:{}", cost_key("bot_a", "2026-12-14"))],
                )
            })
            .unwrap();
        ledger
            .add("bot_a", "2026-12-15", &billed(1, 1), 0.5, 1)
            .unwrap();
        ledger
            .add("bot_ab", "2026-12-15", &billed(1, 1), 0.5, 1)
            .unwrap();
        let rows = |prefix: &str| {
            store
                .with_bot_tables(|tx| {
                    tx.query_row(
                        "SELECT count(*) FROM kv_settings WHERE substr(key, 1, ?2) = ?1",
                        rusqlite::params![format!("kv:{prefix}"), prefix.len() as i64 + 3],
                        |r| r.get::<_, i64>(0),
                    )
                })
                .unwrap()
        };
        assert_eq!(rows("bots.cost.bot_a."), 2);
        ledger.forget_bot("bot_a");
        assert_eq!(rows("bots.cost.bot_a."), 0);
        assert_eq!(rows("bots.cost.bot_ab."), 1);
        ledger
            .add("bot_a", "2026-12-15", &billed(1, 1), 0.5, 2)
            .unwrap();
        assert_eq!(rows("bots.cost.bot_a."), 0);
        assert_eq!(ledger.get("bot_a", "2026-12-15").unwrap().micro_usd, 0);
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
        ledger
            .add("bot_n", &local_day(now), &billed(3, 0), 0.5, now)
            .unwrap();
        let bots = [provider, native];
        let spend = native_bot_spend(&ledger, &bots, now);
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
        assert_eq!(s.ledger_error, None);
        // An unreadable day shows as such, never as zero spent.
        ledger
            .store
            .put_kv(
                &cost_key("bot_n", &local_day(now)),
                &serde_json::json!(7),
                1,
            )
            .unwrap();
        let s = &native_bot_spend(&ledger, &bots, now)[0];
        assert_eq!(s.ledger_error, Some(CostError::Unreadable));
    }
}
